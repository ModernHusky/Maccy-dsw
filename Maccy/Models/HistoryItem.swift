import AppKit
import Defaults
import Sauce
import SwiftData
import Vision

@Model
class HistoryItem {
  @MainActor
  static var supportedPins: Set<String> {
    // "a" reserved for select all
    // "q" reserved for quit
    // "v" reserved for paste
    // "w" reserved for close window
    // "z" reserved for undo/redo
    // "," reserved for preferences
    // "`" reserved for cycling through windows
    var keys = Set([
      "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l",
      "m", "n", "o", "p", "r", "s", "t", "u", "x", "y",
      "[", "]", ";", "'", ".", "/", "-", "=", "\\"
    ])

    if let deleteKey = KeyChord.deleteKey,
       let character = Sauce.shared.character(for: Int(deleteKey.QWERTYKeyCode), modifiers: .cocoa([])) {
      keys.remove(character)
    }

    if let pinKey = KeyChord.pinKey,
       let character = Sauce.shared.character(for: Int(pinKey.QWERTYKeyCode), modifiers: .cocoa([])) {
      keys.remove(character)
    }
    if let previewKey = KeyChord.previewKey,
       let character = Sauce.shared.character(for: Int(previewKey.QWERTYKeyCode), modifiers: .cocoa([])) {
      keys.remove(character)
    }

    return keys
  }

  // Letters first, then symbols.
  static func sortedPins(_ pins: some Sequence<String>) -> [String] {
    pins.sorted { lhs, rhs in
      let lhsIsLetter = lhs.first?.isLetter ?? false
      let rhsIsLetter = rhs.first?.isLetter ?? false
      return lhsIsLetter == rhsIsLetter ? lhs < rhs : lhsIsLetter
    }
  }

  @MainActor
  static var availablePins: [String] {
    History.shared.availablePins
  }

  @MainActor
  static func availablePins(in items: [HistoryItem]) -> [String] {
    let assignedPins = Set(items.compactMap(\.pin))
    return Array(supportedPins.subtracting(assignedPins))
  }

  @MainActor
  static var randomAvailablePin: String { availablePins.randomElement() ?? "" }

  private static let transientTypes: [String] = [
    NSPasteboard.PasteboardType.modified.rawValue,
    NSPasteboard.PasteboardType.fromMaccy.rawValue,
    NSPasteboard.PasteboardType.linkPresentationMetadata.rawValue,
    NSPasteboard.PasteboardType.customWebKitPasteboardData.rawValue,
    NSPasteboard.PasteboardType.source.rawValue,
    NSPasteboard.PasteboardType.customChromiumWebData.rawValue,
    NSPasteboard.PasteboardType.chromiumSourceUrl.rawValue,
    NSPasteboard.PasteboardType.chromiumSourceToken.rawValue,
    NSPasteboard.PasteboardType.notesRichText.rawValue
  ]
  private static let imageTypes: [NSPasteboard.PasteboardType] = StorageType.images.types
  // Rich text importers need a complete document and can block the main thread.
  static let richTextPreviewMaxBytes = 256 * 1024

  var application: String?
  var firstCopiedAt: Date = Date.now
  var lastCopiedAt: Date = Date.now
  var numberOfCopies: Int = 1
  var pin: String?
  var title = ""

  @Relationship(deleteRule: .cascade, inverse: \HistoryItemContent.item)
  var contents: [HistoryItemContent] = []

  @Transient private var cachedDecodedImage: NSImage?

  init(contents: [HistoryItemContent] = []) {
    self.firstCopiedAt = firstCopiedAt
    self.lastCopiedAt = lastCopiedAt
    self.contents = contents
  }

  func supersedes(_ item: HistoryItem) -> Bool {
    return item.contents
      .filter { content in
        !Self.transientTypes.contains(content.type)
      }
      .allSatisfy { content in
        contents.contains(where: { $0.type == content.type && $0.value == content.value })
      }
  }

  @MainActor
  func generateTitle() -> String {
    if let source = imageSource {
      Task {
        if let recognizedText = await Self.recognizeText(source) {
          self.title = recognizedText
        }
      }
      return ""
    }

    // 1k characters is trade-off for performance
    var title = previewText.string
      .shortened(to: 1_000)
      .removingScalarsUnsafeForTitleLayout()

    if Defaults[.showSpecialSymbols] {
      if let range = title.range(of: "^ +", options: .regularExpression) {
        title = title.replacingOccurrences(of: " ", with: "·", range: range)
      }
      if let range = title.range(of: " +$", options: .regularExpression) {
        title = title.replacingOccurrences(of: " ", with: "·", range: range)
      }
      title = title
        .replacingOccurrences(of: "\n", with: "⏎")
        .replacingOccurrences(of: "\t", with: "⇥")
    } else {
      title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    return title
  }

  var previewText: SizedString {
    var paths = ""
    for url in fileURLValues {
      guard let path = url.absoluteString.removingPercentEncoding else { continue }
      if !paths.isEmpty { paths.append("\n") }
      paths.append(path)
      if paths.utf8.count > SizedString.previewMaxBytes { break }
    }
    if !paths.isEmpty { return SizedString(paths) }
    return textContent(forEditing: false) ?? SizedString(title)
  }

  // Editing must use actual content, never a preview prefix or an alias.
  func textContent(forEditing: Bool) -> SizedString? {
    let maxBytes = forEditing ? Int.max : SizedString.previewMaxBytes
    if let data = textData, !data.isEmpty, let text = SizedString(utf8: data, maxBytes: maxBytes) {
      return text
    }

    // Never feed a partial RTF/HTML document to AppKit. Prefer a smaller
    // representation when available and defer oversized imports until editing.
    let importLimit = forEditing ? Int.max : Self.richTextPreviewMaxBytes
    var skippedFormat: String?
    if let data = rtfData {
      if data.count > importLimit {
        skippedFormat = "RTF"
      } else if let text = NSAttributedString(rtf: data, documentAttributes: nil)?.string, !text.isEmpty {
        return SizedString(text, maxBytes: maxBytes)
      }
    }
    if let data = htmlData {
      if data.count > importLimit {
        skippedFormat = skippedFormat ?? "HTML"
      } else if let text = NSAttributedString(html: data, documentAttributes: nil)?.string, !text.isEmpty {
        return SizedString(text, maxBytes: maxBytes)
      }
    }
    if let skippedFormat {
      return SizedString(title.isEmpty ? skippedFormat : title, truncated: true)
    }
    return nil
  }

  private var fileURLValues: some Collection<URL> {
    let items = universalClipboardText ? [] : contents
    return items.lazy.compactMap { content -> URL? in
      guard content.type == NSPasteboard.PasteboardType.fileURL.rawValue, let data = content.value else { return nil }
      return URL(dataRepresentation: data, relativeTo: nil, isAbsolute: true)
    }
  }

  var fileURLs: [URL] { Array(fileURLValues) }
  var hasFileURLs: Bool { !fileURLValues.isEmpty }
  var htmlData: Data? { contentData([.html]) }
  var rtfData: Data? { contentData([.rtf]) }
  var textData: Data? { contentData([.string]) }

  private var universalImageURL: URL? {
    guard universalClipboard, let url = fileURLValues.first, url.pathExtension == "jpeg" else { return nil }
    return url
  }

  // Inspect the format without faulting in large SwiftData blobs for every history item.
  var hasImageRepresentation: Bool {
    contents.contains { Self.imageTypes.contains(NSPasteboard.PasteboardType($0.type)) }
      || universalImageURL != nil
  }

  var imageSource: ClipboardImageSource? {
    // Multiple pasteboard representations have no stable order. Prefer PNG to TIFF.
    for type in Self.imageTypes {
      if let data = contentData([type]), !data.isEmpty { return .data(data) }
    }
    if let url = universalImageURL { return .file(url) }
    return nil
  }

  var imageData: Data? {
    switch imageSource {
    case .data(let data): return data
    case .file(let url): return try? Data(contentsOf: url)
    case nil: return nil
    }
  }

  var image: NSImage? {
    if let img = cachedDecodedImage {
      return img
    }
    guard let data = imageData else {
      return nil
    }

    cachedDecodedImage = NSImage(data: data)
    return cachedDecodedImage
  }

  func clearDecodedImageCache() {
    cachedDecodedImage?.recache()
    cachedDecodedImage = nil
  }

  var text: String? {
    guard let data = textData else {
      return nil
    }

    return String(data: data, encoding: .utf8)
  }

  var modified: Int? {
    guard let data = contentData([.modified]),
          let modified = String(data: data, encoding: .utf8) else {
      return nil
    }

    return Int(modified)
  }

  var fromMaccy: Bool { contentData([.fromMaccy]) != nil }
  var universalClipboard: Bool { contentData([.universalClipboard]) != nil }

  private var universalClipboardText: Bool {
    universalClipboard && contentData([.html, .tiff, .png, .jpeg, .rtf, .string, .heic]) != nil
  }

  private func contentData(_ types: [NSPasteboard.PasteboardType]) -> Data? {
    let content = contents.first(where: { content in
      return types.contains(NSPasteboard.PasteboardType(content.type))
    })

    return content?.value
  }

  nonisolated private static let textRecognitionQueue = DispatchQueue(
    label: "org.p0deje.Maccy.textRecognition",
    qos: .utility
  )

  /// Runs OCR on a dedicated queue so the blocking Vision call never occupies
  /// a thread of Swift's cooperative pool or the main thread.
  nonisolated private static func recognizeText(_ source: ClipboardImageSource) async -> String? {
    await withCheckedContinuation { continuation in
      textRecognitionQueue.async {
        continuation.resume(returning: performTextRecognition(source))
      }
    }
  }

  nonisolated private static func performTextRecognition(_ source: ClipboardImageSource) -> String? {
    guard let sample = ClipboardImageDecoder.sample(source, maxDimension: 2_048) else { return nil }
    let requestHandler = VNImageRequestHandler(cgImage: sample.image)
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.automaticallyDetectsLanguage = true

    do {
      try requestHandler.perform([request])
    } catch {
      print("Unable to perform the request: \(error).")
      return nil
    }

    guard let observations = request.results else {
      return nil
    }

    return observations
      .compactMap { $0.topCandidates(1).first?.string }
      .joined(separator: "\n")
  }
}
