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

  private static let previewCache: NSCache<NSUUID, NSImage> = {
    let cache = NSCache<NSUUID, NSImage>()
    cache.totalCostLimit = 32 * 1_024 * 1_024
    cache.countLimit = 32
    return cache
  }()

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

  private let isUniversalClipboard: Bool
  var application: String? { isUniversalClipboard ? "iCloud" : applicationImage.applicationName }

  private(set) var imageDecodingFailed = false
  private(set) var hasImage: Bool
  private(set) var hasPlainText = false
  private(set) var hasRichText = false

  // Reading a preview must never fault in the original payload or launch work.
  // Eviction trades detail for memory without restarting a decode on hover.
  var previewImage: NSImage? {
    guard let thumbnailImage else { return nil }
    return Self.previewCache.object(forKey: id as NSUUID) ?? thumbnailImage
  }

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
    hasher.combine(id)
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
    self.hasImage = item.hasImageRepresentation
    self.isUniversalClipboard = item.universalClipboard
    self.applicationImage = ApplicationImageCache.shared.getImage(item: item)

    synchronizeItemPin()
    synchronizeItemTitle()
    synchronizeItemText()
  }

  @MainActor
  func ensureThumbnailImage() {
    guard hasImage, !imageDecodingFailed, thumbnailImage == nil, thumbnailImageGenerationTask == nil else { return }
    let size = Self.thumbnailImageSize
    thumbnailImageGenerationTask = Task(priority: .utility) { [weak self] in
      guard !Task.isCancelled else { return }
      let images: ClipboardImageDecoder.Images?
      if let source = self?.item.imageSource {
        images = await ClipboardImageDecoder.shared.decode(source, fitting: size)
      } else {
        images = nil
      }
      guard !Task.isCancelled, let self else { return }
      self.thumbnailImageGenerationTask = nil
      self.installImages(images)
    }
  }

  @MainActor
  func cleanupImages() {
    thumbnailImageGenerationTask?.cancel()
    thumbnailImageGenerationTask = nil
    Self.previewCache.removeObject(forKey: id as NSUUID)
    thumbnailImage = nil
    imageDecodingFailed = false
    item.clearDecodedImageCache()
  }

  private func installImages(_ images: ClipboardImageDecoder.Images?) {
    guard let images else {
      imageDecodingFailed = true
      if hasPlainText || hasRichText || item.hasFileURLs {
        hasImage = false
      }
      return
    }
    let preview = images.preview
    imagePixelSize = preview.pixelSize
    imageSize = preview.byteCount.map {
      ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
    }
    Self.previewCache.setObject(
      NSImage(cgImage: preview.image, size: preview.displaySize),
      forKey: id as NSUUID,
      cost: preview.image.bytesPerRow * preview.image.height
    )
    thumbnailImage = NSImage(cgImage: images.thumbnail, size: images.thumbnailSize)
  }

  func highlight(_ query: String, _ ranges: [Range<String.Index>]) {
    guard !hasImage, !query.isEmpty, !title.isEmpty else {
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
      let types = Set(item.contents.map { NSPasteboard.PasteboardType($0.type) })
      hasPlainText = types.contains(.string)
      hasRichText = types.contains(.rtf) || types.contains(.html)
      return hasImage ? SizedString(item.title) : item.previewText
    } onChange: { [weak self] in
      DispatchQueue.main.async { [weak self] in
        self?.synchronizeItemText()
      }
    }
  }
}
