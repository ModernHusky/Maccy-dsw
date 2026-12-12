import CoreGraphics
import Foundation
import ImageIO

nonisolated enum ClipboardImageSource: Sendable {
  case data(Data)
  case file(URL)
}

// Serialize decoding so scrolling through large screenshots cannot start an
// unbounded number of simultaneous ImageIO operations.
actor ClipboardImageDecoder {
  static let shared = ClipboardImageDecoder()

  nonisolated struct Sample: Sendable {
    let image: CGImage
    let displaySize: CGSize
    let pixelSize: CGSize
    let byteCount: Int?
  }

  func decode(_ input: ClipboardImageSource, fitting bounds: CGSize) -> Sample? {
    guard !Task.isCancelled, bounds.width > 0, bounds.height > 0 else { return nil }

    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    let source: CGImageSource?
    let byteCount: Int?
    switch input {
    case .data(let data):
      source = CGImageSourceCreateWithData(data as CFData, options)
      byteCount = data.count
    case .file(let url):
      source = CGImageSourceCreateWithURL(url as CFURL, options)
      byteCount = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    guard let source,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
          let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }

    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    let pixels = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    // Preserve small Retina images' point size. ImageIO dimensions are in pixels.
    let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? 72
    let pointsPerPixel = dpi.isFinite && dpi > 0 ? 72 / CGFloat(dpi) : 1
    let ratio = min(pointsPerPixel, bounds.width / pixels.width, bounds.height / pixels.height)
    let size = CGSize(width: pixels.width * ratio, height: pixels.height * ratio)
    // Allow 2x rendering while bounding memory even on very large displays.
    let maxPixels = min(2_048, max(pixels.width, pixels.height), max(size.width, size.height) * 2)
    let thumbnailOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: Int(maxPixels.rounded(.up)),
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard !Task.isCancelled,
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    else { return nil }
    return Sample(image: image, displaySize: size, pixelSize: pixels, byteCount: byteCount)
  }
}
