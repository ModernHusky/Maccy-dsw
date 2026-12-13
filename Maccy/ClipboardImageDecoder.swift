import CoreGraphics
import Foundation
import ImageIO

nonisolated enum ClipboardImageSource: Sendable {
  case data(Data)
  case file(URL)
}

// Serialize list decodes. Generate both images from one ImageIO read so
// changing the selection never needs to open the original a second time.
actor ClipboardImageDecoder {
  static let shared = ClipboardImageDecoder()

  nonisolated struct Sample: Sendable {
    let image: CGImage
    let displaySize: CGSize
    let pixelSize: CGSize
    let byteCount: Int?
  }

  nonisolated struct Images: Sendable {
    let preview: Sample
    let thumbnail: CGImage
    let thumbnailSize: CGSize
  }

  func decode(_ input: ClipboardImageSource, fitting bounds: CGSize) -> Images? {
    guard bounds.width > 0, bounds.height > 0,
          let preview = Self.sample(input, maxDimension: 1_024), !Task.isCancelled else { return nil }

    let size = preview.displaySize
    let ratio = min(1, bounds.width / size.width, bounds.height / size.height)
    let points = CGSize(width: size.width * ratio, height: size.height * ratio)
    let image = preview.image
    let width = max(1, Int((points.width * 2).rounded(.up)))
    let height = max(1, Int((points.height * 2).rounded(.up)))
    if width >= image.width && height >= image.height {
      return Images(preview: preview, thumbnail: image, thumbnailSize: points)
    }

    // Keep the row's bitmap independent of the larger, evictable preview.
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let thumbnail = context.makeImage() else { return nil }
    return Images(preview: preview, thumbnail: thumbnail, thumbnailSize: points)
  }

  // Also used by Vision on its dedicated serial queue. Never call on the main actor.
  nonisolated static func sample(_ input: ClipboardImageSource, maxDimension: Int) -> Sample? {
    guard !Task.isCancelled else { return nil }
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
    let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? 72
    let pointsPerPixel = dpi.isFinite && dpi > 0 ? 72 / CGFloat(dpi) : 1
    let ratio = min(pointsPerPixel, CGFloat(maxDimension) / 2 / max(pixels.width, pixels.height))
    let size = CGSize(width: pixels.width * ratio, height: pixels.height * ratio)
    let thumbnailOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: min(maxDimension, max(width, height)),
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard !Task.isCancelled,
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    else { return nil }
    return Sample(image: image, displaySize: size, pixelSize: pixels, byteCount: byteCount)
  }
}
