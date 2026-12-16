import Flutter
import UIKit
import Vision
import ImageIO
import CoreImage
import DeviceCheck
import CryptoKit

private actor FlywheelAttestedClient {
  private let service = DCAppAttestService.shared
  private let base = "https://wellwerks-ai.bslaverty.workers.dev"
  private let keyName = "wellwerks.flywheel.appAttestKey"

  private func post(_ path: String, body: Data, headers: [String: String] = [:]) async throws -> (Data, Int) {
    guard let url = URL(string: base + path) else { throw URLError(.badURL) }
    var request = URLRequest(url: url, timeoutInterval: 60)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (data, http.statusCode)
  }

  private func challenge(_ key: String, purpose: String) async throws -> String {
    let body = try JSONSerialization.data(withJSONObject: ["keyId": key, "purpose": purpose])
    let (data, status) = try await post("/v1/app-attest/challenge", body: body)
    guard status == 200,
          let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let value = json["challenge"] as? String else {
      if status == 401 { UserDefaults.standard.removeObject(forKey: keyName) }
      throw URLError(.userAuthenticationRequired)
    }
    return value
  }

  private func registeredKey() async throws -> String {
    guard service.isSupported else { throw URLError(.unsupportedURL) }
    if let key = UserDefaults.standard.string(forKey: keyName) { return key }
    let key = try await service.generateKey()
    let nonce = try await challenge(key, purpose: "register")
    let hash = Data(SHA256.hash(data: Data(nonce.utf8)))
    let attestation = try await service.attestKey(key, clientDataHash: hash)
    let body = try JSONSerialization.data(withJSONObject: [
      "keyId": key, "challenge": nonce, "attestation": attestation.base64EncodedString()
    ])
    let (_, status) = try await post("/v1/app-attest/register", body: body)
    guard status == 204 else { throw URLError(.userAuthenticationRequired) }
    UserDefaults.standard.set(key, forKey: keyName)
    return key
  }

  func extract(_ photos: [Data]) async throws -> [String: Any] {
    guard (1...3).contains(photos.count) else { throw URLError(.dataLengthExceedsMaximum) }
    let images = try photos.map { data -> String in
      guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
        throw URLError(.cannotDecodeContentData)
      }
      let scale = min(1.0, 2048.0 / max(image.size.width, image.size.height))
      let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      let normalized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
      }
      guard let jpeg = normalized.jpegData(compressionQuality: 0.8) else { throw URLError(.cannotDecodeContentData) }
      return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }
    let body = try JSONSerialization.data(withJSONObject: ["photos": images])
    guard body.count <= 8 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
    let key = try await registeredKey()
    let nonce = try await challenge(key, purpose: "extract")
    var signed = Data("wellwerks-flywheel-extract-v1\n\(nonce)\n".utf8)
    signed.append(body)
    let assertion = try await service.generateAssertion(key, clientDataHash: Data(SHA256.hash(data: signed)))
    let (data, status) = try await post("/v1/flywheel/extract", body: body, headers: [
      "X-App-Attest-Key": key, "X-App-Attest-Challenge": nonce,
      "X-App-Attest-Assertion": assertion.base64EncodedString()
    ])
    guard status == 200, let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      if status == 401 { UserDefaults.standard.removeObject(forKey: keyName) }
      throw URLError(.badServerResponse)
    }
    return result
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let client = FlywheelAttestedClient()
    let attestChannel = FlutterMethodChannel(name: "wellwerks/flywheel_attest", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    attestChannel.setMethodCallHandler { call, result in
      guard call.method == "extract", let arguments = call.arguments as? [String: Any],
            let photos = arguments["photos"] as? [FlutterStandardTypedData] else {
        result(FlutterError(code: "invalid_request", message: "Invalid photo request", details: nil))
        return
      }
      Task {
        do {
          let output = try await client.extract(photos.map { $0.data })
          await MainActor.run { result(output) }
        } catch {
          await MainActor.run { result(FlutterError(code: "cloud_unavailable", message: "AI photo processing unavailable", details: nil)) }
        }
      }
    }
    let channel = FlutterMethodChannel(
      name: "wellwerks/flywheel_vision",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "recognize" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let data = call.arguments as? FlutterStandardTypedData else {
        result(FlutterError(code: "invalid_image", message: "Invalid photo", details: nil))
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let source = CGImageSourceCreateWithData(data.data as CFData, nil)
          let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
          let rawOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
          let orientation = CGImagePropertyOrientation(rawValue: rawOrientation) ?? .up
          guard let original = CIImage(data: data.data)?.oriented(orientation) else {
            throw NSError(domain: "FlywheelVision", code: 1)
          }
          var display = original
          var displayCorrected = false
          let rectangles = VNDetectRectanglesRequest()
          rectangles.maximumObservations = 10
          rectangles.minimumConfidence = 0.65
          rectangles.minimumSize = 0.20
          try? VNImageRequestHandler(ciImage: original, options: [:]).perform([rectangles])
          let extent = original.extent
          func distance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
            hypot((first.x - second.x) * extent.width, (first.y - second.y) * extent.height)
          }
          let displayRectangles = (rectangles.results ?? []).filter { rectangle in
            let width = (distance(rectangle.topLeft, rectangle.topRight) + distance(rectangle.bottomLeft, rectangle.bottomRight)) / 2
            let height = (distance(rectangle.topLeft, rectangle.bottomLeft) + distance(rectangle.topRight, rectangle.bottomRight)) / 2
            return height > 0 && width / height >= 1.3 && width / height <= 1.95
          }
          let rectangle = displayRectangles.max { first, second in
            let firstArea = first.boundingBox.width * first.boundingBox.height
            let secondArea = second.boundingBox.width * second.boundingBox.height
            return firstArea < secondArea
          }
          if let rectangle = rectangle,
             let filter = CIFilter(name: "CIPerspectiveCorrection") {
            func point(_ value: CGPoint) -> CIVector {
              CIVector(x: extent.minX + value.x * extent.width, y: extent.minY + value.y * extent.height)
            }
            filter.setValue(original, forKey: kCIInputImageKey)
            filter.setValue(point(rectangle.topLeft), forKey: "inputTopLeft")
            filter.setValue(point(rectangle.topRight), forKey: "inputTopRight")
            filter.setValue(point(rectangle.bottomLeft), forKey: "inputBottomLeft")
            filter.setValue(point(rectangle.bottomRight), forKey: "inputBottomRight")
            if let corrected = filter.outputImage, !corrected.extent.isEmpty {
              display = corrected
              displayCorrected = true
            }
          }
          let monochrome = display.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
          let enhanced = monochrome.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.6])
          var passes: [[String: Any]] = []
          var errors: [String] = []
          for (name, image) in [("original", original), ("display", display), ("grayscale", monochrome), ("contrast", enhanced)] {
            do {
              let request = VNRecognizeTextRequest()
              request.recognitionLevel = .accurate
              request.minimumTextHeight = 0.005
              request.usesLanguageCorrection = false
              try VNImageRequestHandler(ciImage: image, options: [:]).perform([request])
              let lines: [[String: Any]] = (request.results ?? []).compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let box = observation.boundingBox
                return ["text": candidate.string, "left": box.minX,
                        "top": 1 - box.maxY, "width": box.width, "height": box.height,
                        "confidence": candidate.confidence]
              }
              passes.append(["lines": lines, "normalizedDisplay": name != "original" && displayCorrected])
            } catch {
              errors.append("\(name) recognition failed")
            }
          }
          if passes.isEmpty { throw NSError(domain: "FlywheelVision", code: 2) }
          DispatchQueue.main.async { result(["passes": passes, "errors": errors]) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "recognition_failed", message: "Could not read photo", details: nil))
          }
        }
      }
    }
  }
}
