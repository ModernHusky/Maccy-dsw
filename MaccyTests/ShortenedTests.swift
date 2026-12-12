import Foundation
import Testing
@testable import Maccy

@MainActor
struct ShortenedTests {
  @Test("Shortened returns at most max length")
  func shortenedReturnsAtMostMaxLength() {
    #expect("abcdef".shortened(to: 3) == "abc")
  }

  @Test("Shortened is a no-op within the limit", arguments: ["abc", ""])
  func shortenedNoOpWhenWithinLimit(input: String) {
    #expect(input.shortened(to: 3) == input)
  }

  @Test("Shortened with a large cap is a no-op")
  func shortenedLargeCapIsNoOp() {
    #expect("abcdefghij".shortened(to: 1_000) == "abcdefghij")
  }

  @Test("Shortened result never exceeds max length", arguments: 0...8)
  func shortenedResultNeverExceedsMaxLength(length: Int) {
    let input = "abcdef"
    let result = input.shortened(to: length)
    #expect(result.count <= length)
    #expect(result.count == min(length, input.count))
  }

  @Test("The total preview limit includes line breaks and preserves exact fits")
  func multilinePreview() throws {
    let limit = SizedString.previewMaxBytes
    let full = String(repeating: "a\n", count: limit / 2)
    let exact = try #require(SizedString(utf8: Data(full.utf8)))
    #expect(exact.string == full)
    #expect(!exact.isTruncated)

    let input = String(repeating: full, count: 32)
    let preview = try #require(SizedString(utf8: Data(input.utf8)))
    #expect(preview.byteCount == limit)
    #expect(preview.string == full)
    #expect(preview.isTruncated)
    #expect(SizedString(input).string == preview.string)
  }

  @Test("A preview never splits a scalar or CRLF", arguments: ["中", "📋", "\r\n", "\u{85}", "\u{2028}", "\u{2029}"])
  func previewBoundary(scalar: String) throws {
    let input = "abc" + scalar + "end"
    for offset in 1..<scalar.utf8.count {
      let preview = try #require(SizedString(utf8: Data(input.utf8), maxBytes: 3 + offset))
      #expect(preview.string == "abc")
      #expect(preview.byteCount == 3)
      #expect(preview.isTruncated)
      #expect(SizedString(input, maxBytes: 3 + offset).string == "abc")
    }
  }

  @Test("The paragraph guard remains active even without a total limit")
  func longParagraph() throws {
    let line = String(repeating: "a", count: SizedString.maxParagraphBytes)
    let prefix = line + "\r\n" + line + "\u{2028}" + String(line.dropLast())
    let input = prefix + "📋"
    let preview = try #require(SizedString(utf8: Data(input.utf8), maxBytes: .max))
    #expect(preview.string == prefix)
    #expect(preview.isTruncated)
    #expect(SizedString(input).string == prefix)
  }

  @Test("Invalid UTF-8 in the visible prefix still allows a fallback")
  func invalidUTF8() {
    #expect(SizedString(utf8: Data([0x41, 0xFF])) == nil)
  }
}
