import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Real synthetic rasters for tests that cross the static-photo preparation boundary. The fill
/// follows `seed` unless `color` names one; `filled: false` leaves the raster transparent.
enum SyntheticPhotoFixture {
  static func write(
    to file: URL, type: UTType = .png, seed: Int = 1,
    width: Int = 16, height: Int = 8, metadata: Bool = false,
    color: CGColor? = nil, filled: Bool = true
  ) throws {
    let image = try raster(
      seed: seed, width: width, height: height, color: color, filled: filled)
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil))
    try finish(destination, image: image, metadata: metadata)
  }

  private static func raster(
    seed: Int, width: Int, height: Int, color: CGColor?, filled: Bool
  ) throws -> CGImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    if filled {
      context.setFillColor(
        color ?? CGColor(red: CGFloat(seed % 7) / 7, green: 0.5, blue: 0.75, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    return try #require(context.makeImage())
  }

  private static func finish(
    _ destination: CGImageDestination, image: CGImage, metadata: Bool
  ) throws {
    let properties: [CFString: Any] =
      metadata
      ? [
        kCGImagePropertyGPSDictionary: [
          kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
        ],
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2000:01:01 00:00:00"
        ],
      ] : [:]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
  }
}
