extension String {
  func shortened(to maxLength: Int) -> String {
    guard let end = index(startIndex, offsetBy: maxLength, limitedBy: endIndex), end != endIndex else {
      return self
    }

    return String(self[startIndex..<end])
  }
}

// Scan the original pasteboard bytes or a string's UTF-8 view, whichever is available.
extension BidirectionalCollection where Element == UInt8 {
  nonisolated func shortened(maxParagraphBytes: Int, maxBytes: Int = .max) -> SubSequence {
    let limit = Swift.max(0, maxParagraphBytes)
    let end = maxBytes == .max ? endIndex :
      index(startIndex, offsetBy: Swift.max(0, maxBytes), limitedBy: endIndex) ?? endIndex
    var cursor = startIndex
    var paragraphBytes = 0

    while cursor < end {
      if let lineBreakEnd = indexAfterLineBreak(at: cursor) {
        guard lineBreakEnd <= end else { break }
        cursor = lineBreakEnd
        paragraphBytes = 0
      } else {
        guard paragraphBytes < limit else { break }
        paragraphBytes += 1
        formIndex(after: &cursor)
      }
    }

    // Either limit may land in the middle of a Unicode scalar.
    if cursor != endIndex {
      while cursor != startIndex && self[cursor] & 0xC0 == 0x80 {
        formIndex(before: &cursor)
      }
    }
    return self[startIndex..<cursor]
  }

  private nonisolated func indexAfterLineBreak(at start: Index) -> Index? {
    let next = index(after: start)
    switch self[start] {
    case 0x0A, 0x0B, 0x0C: // LF, vertical tab, form feed
      return next
    case 0x0D: // CR, including CRLF as one line break
      return next != endIndex && self[next] == 0x0A ? index(after: next) : next
    case 0xC2: // U+0085 NEXT LINE
      guard next != endIndex, self[next] == 0x85 else { return nil }
      return index(after: next)
    case 0xE2: // U+2028 LINE SEPARATOR and U+2029 PARAGRAPH SEPARATOR
      guard next != endIndex, self[next] == 0x80 else { return nil }
      let last = index(after: next)
      guard last != endIndex, self[last] == 0xA8 || self[last] == 0xA9 else { return nil }
      return index(after: last)
    default:
      return nil
    }
  }
}
