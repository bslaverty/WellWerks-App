import Flutter
import ImageIO
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {
  private func image(width: Int, height: Int, color: UIColor) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let size = CGSize(width: CGFloat(width), height: CGFloat(height))
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      color.setFill()
      context.cgContext.fill(CGRect(origin: .zero, size: size))
    }
  }

  func testPhotoConversionAndExactPayloadLimit() throws {
    let image = image(width: 640, height: 480, color: .red)
    for data in [try XCTUnwrap(image.jpegData(compressionQuality: 0.9)),
                 try XCTUnwrap(image.pngData())] {
      var diagnostics: [String: String] = [:]
      let body = try FlywheelImagePreparer.prepare([data], diagnostics: &diagnostics)
      XCTAssertLessThanOrEqual(body.count, 8 * 1024 * 1024)
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
      XCTAssertEqual(payload["includeEvidence"] as? Bool, true)
      XCTAssertEqual(payload["includeTemperatures"] as? Bool, true)
      XCTAssertEqual(payload["includeInjectionFlow"] as? Bool, true)
      let photos = try XCTUnwrap(payload["photos"] as? [String])
      XCTAssertEqual(photos.count, 1)
      XCTAssertTrue(photos[0].hasPrefix("data:image/jpeg;base64,"))
      let encoded = String(photos[0].dropFirst("data:image/jpeg;base64,".count))
      XCTAssertNotNil(UIImage(data: try XCTUnwrap(Data(base64Encoded: encoded))))
      XCTAssertEqual(diagnostics["processedDimensions"], "640x480")
      XCTAssertEqual(diagnostics["payloadBytes"], String(body.count))
    }
  }

  func testImageFailuresAreSpecific() throws {
    var diagnostics: [String: String] = [:]
    XCTAssertThrowsError(try FlywheelImagePreparer.prepare([], diagnostics: &diagnostics)) {
      XCTAssertEqual($0 as? FlywheelImageError, .image_count)
    }
    XCTAssertThrowsError(try FlywheelImagePreparer.prepare([Data([1, 2])], diagnostics: &diagnostics)) {
      XCTAssertEqual($0 as? FlywheelImageError, .image_decode)
    }
    let image = image(width: 200, height: 200, color: .white)
    let data = try XCTUnwrap(image.pngData())
    XCTAssertThrowsError(try FlywheelImagePreparer.prepare([data], diagnostics: &diagnostics, limit: 100)) {
      XCTAssertEqual($0 as? FlywheelImageError, .payload_too_large)
    }
    XCTAssertNotNil(diagnostics["payloadBytes"])
  }

  func testHeicConversionWhenAvailable() throws {
    let image = image(width: 320, height: 240, color: .blue)
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, "public.heic" as CFString, 1, nil),
          let cgImage = image.cgImage else {
      throw XCTSkip("HEIC encoding is unavailable on this device")
    }
    CGImageDestinationAddImage(destination, cgImage, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw XCTSkip("HEIC encoding is unavailable on this device")
    }
    var diagnostics: [String: String] = [:]
    let body = try FlywheelImagePreparer.prepare([output as Data], diagnostics: &diagnostics)
    XCTAssertFalse(body.isEmpty)
    XCTAssertEqual(diagnostics["imagePreparation"], "ready")
  }

  func testLargePhotoIsResizedWithoutUpscaling() throws {
    let original = image(width: 3600, height: 2400, color: .green)
    var diagnostics: [String: String] = [:]
    let body = try FlywheelImagePreparer.prepare(
      [try XCTUnwrap(original.jpegData(compressionQuality: 0.9))], diagnostics: &diagnostics)
    XCTAssertFalse(body.isEmpty)
    XCTAssertEqual(diagnostics["originalDimensions"], "3600x2400")
    XCTAssertEqual(diagnostics["processedDimensions"], "3072x2048")
  }

}
