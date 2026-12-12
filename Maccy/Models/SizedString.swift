import Foundation

nonisolated struct SizedString: Sendable {
  // TextKit lays out a paragraph at a time. Also bound the entire preview
  // so that logs with millions of short lines cannot bypass the first limit.
  static let maxParagraphBytes = 10_000
  static let previewMaxBytes = 32 * 1024

  let string: String
  let byteCount: Int
  let isTruncated: Bool

  init(_ string: String, maxBytes: Int = previewMaxBytes, truncated: Bool = false) {
    let bytes = string.utf8
    let shortenedBytes = bytes.shortened(maxParagraphBytes: Self.maxParagraphBytes, maxBytes: maxBytes)
    self.isTruncated = truncated || shortenedBytes.endIndex != bytes.endIndex
    self.byteCount = shortenedBytes.count

    if isTruncated {
      self.string = String(bytes: shortenedBytes, encoding: .utf8) ?? ""
    } else {
      self.string = string
    }
  }

  // Apply both limits before allocating or validating a potentially huge String.
  init?(utf8 data: Data, maxBytes: Int = previewMaxBytes) {
    let count = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      bytes.shortened(maxParagraphBytes: Self.maxParagraphBytes, maxBytes: maxBytes).count
    }
    guard let string = String(data: data.prefix(count), encoding: .utf8) else { return nil }
    self.string = string
    self.byteCount = count
    self.isTruncated = count != data.count
  }
}
