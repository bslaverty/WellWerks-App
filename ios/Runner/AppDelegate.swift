import Flutter
import UIKit
import Vision
import ImageIO
import CoreImage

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
          let rectangles = VNDetectRectanglesRequest()
          rectangles.maximumObservations = 1
          rectangles.minimumConfidence = 0.8
          rectangles.minimumSize = 0.25
          try? VNImageRequestHandler(ciImage: original, options: [:]).perform([rectangles])
          if let rectangle = rectangles.results?.first,
             let filter = CIFilter(name: "CIPerspectiveCorrection") {
            let extent = original.extent
            func point(_ value: CGPoint) -> CIVector {
              CIVector(x: extent.minX + value.x * extent.width, y: extent.minY + value.y * extent.height)
            }
            filter.setValue(original, forKey: kCIInputImageKey)
            filter.setValue(point(rectangle.topLeft), forKey: "inputTopLeft")
            filter.setValue(point(rectangle.topRight), forKey: "inputTopRight")
            filter.setValue(point(rectangle.bottomLeft), forKey: "inputBottomLeft")
            filter.setValue(point(rectangle.bottomRight), forKey: "inputBottomRight")
            if let corrected = filter.outputImage, !corrected.extent.isEmpty { display = corrected }
          }
          let monochrome = display.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
          let enhanced = monochrome.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.6])
          var passes: [[[String: Any]]] = []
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
              passes.append(lines)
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
