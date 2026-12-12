import AppKit.NSWorkspace
import Defaults
import Foundation
import Observation
import Sauce

@Observable
class HistoryItemDecorator: Identifiable, Hashable, HasVisibility {
  static func == (lhs: HistoryItemDecorator, rhs: HistoryItemDecorator) -> Bool {
    return lhs.id == rhs.id
  }

  static var previewImageSize: NSSize { NSScreen.forPopup?.visibleFrame.size ?? NSSize(width: 2048, height: 1536) }
  static var thumbnailImageSize: NSSize { NSSize(width: 340, height: Defaults[.imageMaxHeight]) }

  let id = UUID()

  var title: String = ""
  var attributedTitle: AttributedString?

  var isVisible: Bool = true
  var selectionIndex: Int = -1
  var isSelected: Bool {
    return selectionIndex != -1
  }
  var shortcuts: [KeyShortcut] = []

  var application: String? {
    if item.universalClipboard {
      return "iCloud"
    }

    guard let bundle = item.application,
      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    else {
      return nil
    }

    return url.deletingPathExtension().lastPathComponent
  }

  private var imageDecodingFailed = false
  var hasImage: Bool { !imageDecodingFailed && item.imageSource != nil }
  var hasPlainText: Bool { item.textData != nil }
  var hasRichText: Bool { item.rtfData != nil || item.htmlData != nil }

  @ObservationIgnored private(set) var thumbnailImageGenerationTask: Task<Void, Never>?
  private(set) var imagePixelSize: NSSize?
  private(set) var imageSize: String?
  private(set) var previewText = SizedString("")
  var editorText: SizedString? {
    guard !hasImage, !item.hasFileURLs else { return nil }
    return item.textContent(forEditing: true)
  }
  private(set) var thumbnailImage: NSImage?
  var applicationImage: ApplicationImage

  // 10k characters seems to be more than enough on large displays
  var text: String { previewText.string.shortened(to: 10_000) }

  var isPinned: Bool { item.pin != nil }
  var isUnpinned: Bool { item.pin == nil }

  func hash(into hasher: inout Hasher) {
    // We need to hash title and attributedTitle, so SwiftUI knows it needs to update the view if they chage
    hasher.combine(id)
    hasher.combine(title)
    hasher.combine(attributedTitle)
  }

  private(set) var item: HistoryItem

  var multiSelectionIndex: Int? {
    guard selectionIndex >= 0, AppState.shared.navigator.isMultiSelectInProgress else {
      return nil
    }
    return selectionIndex
  }

  // Describe the complete item independently of its potentially truncated visual content.
  var accessibilityLabel: String {
    var parts: [String] = []
    if let size = imagePixelSize {
      parts.append(
        String(
          format: NSLocalizedString("history_item_image_accessibility_label_no_app", comment: ""),
          Int(size.width),
          Int(size.height)
        )
      )
    } else if hasImage {
      parts.append(NSLocalizedString("history_item_image_accessibility_generic", comment: ""))
    } else {
      parts.append(title)
    }
    if let application = application {
      parts.append(application)
    }
    if isPinned {
      parts.append(NSLocalizedString("history_item_pinned_accessibility_value", comment: ""))
    }
    if let index = multiSelectionIndex {
      parts.append(
        String(
          format: NSLocalizedString("history_item_selected_accessibility_value", comment: ""),
          index + 1,
          AppState.shared.navigator.selection.count
        )
      )
    }
    return parts.joined(separator: ", ")
  }

  init(_ item: HistoryItem, shortcuts: [KeyShortcut] = []) {
    self.item = item
    self.shortcuts = shortcuts
    self.title = item.title
    self.applicationImage = ApplicationImageCache.shared.getImage(item: item)

    synchronizeItemPin()
    synchronizeItemTitle()
    synchronizeItemText()
  }

  @MainActor
  func ensureThumbnailImage() {
    guard !imageDecodingFailed, thumbnailImage == nil, thumbnailImageGenerationTask == nil,
          let source = item.imageSource else { return }
    let size = Self.thumbnailImageSize
    thumbnailImageGenerationTask = Task(priority: .utility) { [weak self] in
      let sample = await ClipboardImageDecoder.shared.decode(source, fitting: size)
      guard !Task.isCancelled, let self else { return }
      self.thumbnailImageGenerationTask = nil
      self.thumbnailImage = self.makeImage(sample)
    }
  }

  @MainActor
  func asyncGetPreviewImage() async -> NSImage? {
    // Only the visible AsyncView owns a full preview. Its task is cancelled
    // when the selection changes or the preview closes.
    guard !Task.isCancelled, let source = item.imageSource else { return nil }
    let sample = await ClipboardImageDecoder.shared.decode(source, fitting: Self.previewImageSize)
    guard !Task.isCancelled else { return nil }
    return makeImage(sample)
  }

  @MainActor
  func cleanupImages() {
    thumbnailImageGenerationTask?.cancel()
    thumbnailImageGenerationTask = nil
    thumbnailImage = nil
    imageDecodingFailed = false
    item.clearDecodedImageCache()
  }

  @MainActor
  private func makeImage(_ sample: ClipboardImageDecoder.Sample?) -> NSImage? {
    guard let sample else {
      // A malformed image representation should not hide usable text or file URLs.
      if imagePixelSize == nil && (hasPlainText || hasRichText || item.hasFileURLs) {
        imageDecodingFailed = true
      }
      return nil
    }
    imageDecodingFailed = false
    imagePixelSize = sample.pixelSize
    imageSize = sample.byteCount.map {
      ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
    }
    return NSImage(cgImage: sample.image, size: sample.displaySize)
  }

  func highlight(_ query: String, _ ranges: [Range<String.Index>]) {
    guard !query.isEmpty, !title.isEmpty else {
      attributedTitle = nil
      return
    }

    var attributedString = AttributedString(title.shortened(to: 500))
    for range in ranges {
      if let lowerBound = AttributedString.Index(range.lowerBound, within: attributedString),
         let upperBound = AttributedString.Index(range.upperBound, within: attributedString) {
        switch Defaults[.highlightMatch] {
        case .bold:
          attributedString[lowerBound..<upperBound].font = .bold(.body)()
        case .italic:
          attributedString[lowerBound..<upperBound].font = .italic(.body)()
        case .underline:
          attributedString[lowerBound..<upperBound].underlineStyle = .single
        default:
          attributedString[lowerBound..<upperBound].backgroundColor = .findHighlightColor
          attributedString[lowerBound..<upperBound].foregroundColor = .black
        }
      }
    }

    attributedTitle = attributedString
  }

  private func synchronizeItemPin() {
    _ = withObservationTracking {
      item.pin
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        if let pin = self.item.pin {
          self.shortcuts = KeyShortcut.create(character: pin)
        }
        // History assigns numeric shortcuts when unpinning. Preserve them when
        // this observation callback runs after the history has been updated.
        self.synchronizeItemPin()
      }
    }
  }

  private func synchronizeItemTitle() {
    _ = withObservationTracking {
      item.title
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        self.title = self.item.title
        self.synchronizeItemTitle()
      }
    }
  }

  private func synchronizeItemText() {
    previewText = withObservationTracking {
      hasImage ? SizedString(item.title) : item.previewText
    } onChange: { [weak self] in
      DispatchQueue.main.async { [weak self] in
        self?.synchronizeItemText()
      }
    }
  }
}
