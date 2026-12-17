import Flutter
import UIKit
import Vision
import ImageIO
import CoreImage
import DeviceCheck
import CryptoKit

private struct FlywheelClientError: Error {
  let code: String
  let diagnostics: [String: String]
}

enum FlywheelImageError: String, Error, Equatable {
  case image_count, image_decode, image_encode, payload_too_large
}

enum FlywheelImagePreparer {
  static func prepare(_ photos: [Data], diagnostics: inout [String: String],
                      limit: Int = 8 * 1024 * 1024) throws -> Data {
    guard photos.count == 1 else { throw FlywheelImageError.image_count }
    guard let image = UIImage(data: photos[0]), image.size.width > 0, image.size.height > 0 else {
      throw FlywheelImageError.image_decode
    }
    diagnostics["originalDimensions"] = "\(Int(image.size.width))x\(Int(image.size.height))"
    let longest = max(image.size.width, image.size.height)
    var dimension = min(longest, 3072)
    let minimum = min(longest, 1600)
    repeat {
      let scale = dimension / longest
      let size = CGSize(width: max(1, (image.size.width * scale).rounded()),
                        height: max(1, (image.size.height * scale).rounded()))
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.opaque = true
      let normalized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
      }
      for quality in [CGFloat(0.96), 0.90, 0.85] {
        guard let jpeg = normalized.jpegData(compressionQuality: quality) else {
          throw FlywheelImageError.image_encode
        }
        let payload: [String: Any] = [
          "photos": ["data:image/jpeg;base64," + jpeg.base64EncodedString()],
          "includeTemperatures": true, "includeEvidence": true, "includeInjectionFlow": true
        ]
        guard let candidate = try? JSONSerialization.data(withJSONObject: payload) else {
          throw FlywheelImageError.image_encode
        }
        diagnostics["processedDimensions"] = "\(Int(size.width))x\(Int(size.height))"
        diagnostics["imageBytes"] = String(jpeg.count)
        diagnostics["payloadBytes"] = String(candidate.count)
        if candidate.count <= limit {
          diagnostics["imagePreparation"] = "ready"
          return candidate
        }
      }
      if dimension <= minimum { break }
      dimension = max(minimum, dimension * 0.8)
    } while true
    throw FlywheelImageError.payload_too_large
  }
}

private actor FlywheelAttestedClient {
  private let service = DCAppAttestService.shared
  private let base = "https://wellwerks-ai.bslaverty.workers.dev"
  private let keyName = "wellwerks.flywheel.appAttestKey"
  private var diagnostics = ["cloudflare": "unknown", "attest": "unknown", "ai": "not attempted"]
  private var supportsTemperatures = false
  private var supportsEvidence = false
  private var supportsInjectionFlow = false

  private func failure(_ code: String) -> FlywheelClientError {
    FlywheelClientError(code: code, diagnostics: diagnostics)
  }

  private func statusFailure(_ status: Int, data: Data) -> FlywheelClientError {
    let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    switch response?["error"] as? String {
    case "Daily usage limit reached": return failure("daily_limit")
    case "Service not configured": return failure("configuration")
    case "Authentication unavailable": return failure("attestation_unavailable")
    case "Photo extraction incomplete": return failure("ai_incomplete")
    case "Invalid extraction response": return failure("invalid_response")
    default: break
    }
    switch status {
    case 400, 415: return failure("request")
    case 401: return failure("attestation")
    case 413: return failure("payload_rejected")
    case 429: return failure("rate_limit")
    case 502: return failure("ai_service")
    default: return failure("service")
    }
  }

  private func post(_ path: String, body: Data, headers: [String: String] = [:]) async throws -> (Data, Int) {
    guard let url = URL(string: base + path) else { throw URLError(.badURL) }
    var request = URLRequest(url: url, timeoutInterval: 180)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    diagnostics["httpStatus"] = String(http.statusCode)
    if http.value(forHTTPHeaderField: "X-Flywheel-Worker") == "yes" {
      diagnostics["cloudflare"] = "yes"
      if http.value(forHTTPHeaderField: "X-Flywheel-Temperatures") == "yes" {
        supportsTemperatures = true
      }
      if http.value(forHTTPHeaderField: "X-Flywheel-Evidence") == "yes" {
        supportsEvidence = true
      }
      if http.value(forHTTPHeaderField: "X-Flywheel-Injection-Flow") == "yes" {
        supportsInjectionFlow = true
      }
      for (header, key) in [("X-Flywheel-Attest", "attest"), ("X-Flywheel-AI", "ai")] {
        if let value = http.value(forHTTPHeaderField: header),
           ["yes", "no", "unknown", "not attempted"].contains(value) {
          diagnostics[key] = value
        }
      }
    }
    return (data, http.statusCode)
  }

  private func challenge(_ key: String, purpose: String) async throws -> String {
    diagnostics["stage"] = purpose == "register" ? "registration challenge" : "extraction challenge"
    let body = try JSONSerialization.data(withJSONObject: ["keyId": key, "purpose": purpose])
    let (data, status) = try await post("/v1/app-attest/challenge", body: body)
    guard status == 200 else {
      if status == 401 { UserDefaults.standard.removeObject(forKey: keyName) }
      throw statusFailure(status, data: data)
    }
    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let value = json["challenge"] as? String else {
      throw failure("invalid_response")
    }
    return value
  }

  private func registeredKey() async throws -> String {
    guard service.isSupported else { throw failure("unsupported") }
    if let key = UserDefaults.standard.string(forKey: keyName) { return key }
    diagnostics["stage"] = "key generation"
    let key = try await service.generateKey()
    let nonce = try await challenge(key, purpose: "register")
    let hash = Data(SHA256.hash(data: Data(nonce.utf8)))
    diagnostics["stage"] = "device attestation"
    let attestation = try await service.attestKey(key, clientDataHash: hash)
    let body = try JSONSerialization.data(withJSONObject: [
      "keyId": key, "challenge": nonce, "attestation": attestation.base64EncodedString()
    ])
    diagnostics["stage"] = "attestation registration"
    let (data, status) = try await post("/v1/app-attest/register", body: body)
    guard status == 204 else { throw statusFailure(status, data: data) }
    UserDefaults.standard.set(key, forKey: keyName)
    return key
  }

  func extract(_ photos: [Data]) async throws -> [String: Any] {
    diagnostics = ["cloudflare": "unknown", "attest": "unknown", "ai": "not attempted",
                   "stage": "image preparation"]
    supportsTemperatures = false
    supportsEvidence = false
    supportsInjectionFlow = false
    do {
      return try await performExtraction(photos)
    } catch let error as FlywheelClientError {
      throw error
    } catch let error as URLError {
      switch error.code {
      case .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed:
        throw failure("network")
      default:
        throw failure("service")
      }
    } catch {
      throw failure("attestation")
    }
  }

  private func performExtraction(_ photos: [Data]) async throws -> [String: Any] {
    let body: Data
    do {
      body = try FlywheelImagePreparer.prepare(photos, diagnostics: &diagnostics)
    } catch let error as FlywheelImageError {
      throw failure(error.rawValue)
    }
    let key = try await registeredKey()
    let nonce = try await challenge(key, purpose: "extract")
    guard supportsEvidence && supportsTemperatures && supportsInjectionFlow else { throw failure("upgrade_required") }
    var signed = Data("wellwerks-flywheel-extract-v1\n\(nonce)\n".utf8)
    signed.append(body)
    diagnostics["stage"] = "assertion generation"
    let assertion = try await service.generateAssertion(key, clientDataHash: Data(SHA256.hash(data: signed)))
    diagnostics["stage"] = "extraction request"
    let (data, status) = try await post("/v1/flywheel/extract", body: body, headers: [
      "X-App-Attest-Key": key, "X-App-Attest-Challenge": nonce,
      "X-App-Attest-Assertion": assertion.base64EncodedString()
    ])
    guard status == 200 else {
      if status == 401 { UserDefaults.standard.removeObject(forKey: keyName) }
      throw statusFailure(status, data: data)
    }
    guard var result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      throw failure("invalid_response")
    }
    diagnostics["stage"] = "complete"
    result["diagnostics"] = diagnostics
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
        } catch let error as FlywheelClientError {
          await MainActor.run { result(FlutterError(code: error.code, message: "AI photo processing failed", details: error.diagnostics)) }
        } catch {
          await MainActor.run { result(FlutterError(code: "service", message: "AI photo processing failed", details: nil)) }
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
