import AppKit
import Testing
import Defaults
@testable import Maccy

extension SharedStateTests {
  @MainActor
  final class HistoryItemDecoratorTests {
    let savedHighlightMatch = Defaults[.highlightMatch]
    let savedImageMaxHeight = Defaults[.imageMaxHeight]

    var firstCopiedAt: Date! {
      let formatter = DateFormatter()
      formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
      return formatter.date(from: "2020/07/10 12:31:34")
    }

    var lastCopiedAt: Date! {
      let formatter = DateFormatter()
      formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
      return formatter.date(from: "2020/07/10 12:41:34")
    }

    init() {
      Defaults[.highlightMatch] = .bold
      Defaults[.imageMaxHeight] = 40
    }

    deinit {
      Defaults[.imageMaxHeight] = savedImageMaxHeight
      Defaults[.highlightMatch] = savedHighlightMatch
    }

    @Test("String")
    func string() {
      let title = "foo"
      let itemDecorator = historyItemDecorator(title)
      #expect(itemDecorator.title == title)
      #expect(!itemDecorator.hasImage)
      itemDecorator.ensureThumbnailImage()
      #expect(itemDecorator.thumbnailImageGenerationTask == nil)
      #expect(itemDecorator.previewImage == nil)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("RTF")
    func rtf() {
      let rtf = NSAttributedString(string: "foo").rtf(
        from: NSRange(0...2),
        documentAttributes: [:]
      )
      let itemDecorator = historyItemDecorator(rtf, .rtf)
      #expect(itemDecorator.title == "foo")
      #expect(!itemDecorator.hasImage)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("HTML")
    func html() {
      let html = "<a href='#'>foo</a>".data(using: .utf8)
      let itemDecorator = historyItemDecorator(html, .html)
      #expect(itemDecorator.title == "foo")
      #expect(!itemDecorator.hasImage)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("Image")
    func image() async throws {
      let image = try #require(NSImage(named: "StatusBarMenuImage"))
      let itemDecorator = historyItemDecorator(image)
      #expect(itemDecorator.title == "")
      itemDecorator.ensureThumbnailImage()
      await itemDecorator.thumbnailImageGenerationTask?.value
      #expect(try #require(itemDecorator.previewImage).size == image.size)
      #expect(try #require(itemDecorator.thumbnailImage).size == image.size)
    }

    @Test("Image with height bigger than max height")
    func imageWithHeightBiggerThanMaxHeight() async throws {
      let image = try #require(NSImage(named: "NSApplicationIcon"))
      let itemDecorator = historyItemDecorator(image)
      itemDecorator.ensureThumbnailImage()
      await itemDecorator.thumbnailImageGenerationTask?.value
      #expect(try #require(itemDecorator.thumbnailImage).size == NSSize(width: 40, height: 40))
    }

    @Test(
      "Large images reuse bounded previews and keep their original dimensions and data",
      arguments: [NSSize(width: 4096, height: 256), NSSize(width: 256, height: 4096)]
    )
    func largeImage(size: NSSize) async throws {
      let image = NSImage(size: size, flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        return true
      }
      let original = try #require(image.tiffRepresentation)
      let bitmap = try #require(NSBitmapImageRep(data: original))
      let item = historyItemDecorator(original, .tiff)

      item.ensureThumbnailImage()
      let pending = item.thumbnailImageGenerationTask
      item.cleanupImages()
      await pending?.value
      #expect(item.thumbnailImage == nil)
      #expect(item.previewImage == nil)
      item.ensureThumbnailImage()
      await item.thumbnailImageGenerationTask?.value

      let thumbnail = try #require(item.thumbnailImage)
      if size.width > size.height {
        #expect(thumbnail.size.width == 340)
      } else {
        #expect(thumbnail.size.height == 40)
      }
      let thumbnailBitmap = try #require(thumbnail.representations.first)
      #expect(thumbnailBitmap.pixelsWide <= 680)
      #expect(thumbnailBitmap.pixelsHigh <= 80)
      let preview = try #require(item.previewImage)
      let previewBitmap = try #require(preview.representations.first)
      #expect(previewBitmap.pixelsWide <= 1024)
      #expect(previewBitmap.pixelsHigh <= 1024)
      #expect(
        max(previewBitmap.pixelsWide, previewBitmap.pixelsHigh) >
        max(thumbnailBitmap.pixelsWide, thumbnailBitmap.pixelsHigh)
      )
      for _ in 0..<3 {
        item.ensureThumbnailImage()
        #expect(item.previewImage === preview)
        #expect(item.thumbnailImage === thumbnail)
        #expect(item.thumbnailImageGenerationTask == nil)
      }
      #expect(item.imagePixelSize == NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
      #expect(item.item.imageData == original)
    }

    @Test("File", arguments: ["/tmp/foo.bar", "/tmp/产品培训/产品培训.txt"])
    func file(path: String) {
      let url = URL(fileURLWithPath: path)
      let itemDecorator = historyItemDecorator(url)
      #expect(itemDecorator.title == "file://\(path)")
      #expect(!itemDecorator.hasImage)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("Item without data")
    func itemWithoutData() {
      let itemDecorator = historyItemDecorator(nil)
      #expect(itemDecorator.title == "")
      #expect(!itemDecorator.hasImage)
      #expect(itemDecorator.thumbnailImage == nil)
    }

    @Test("An invalid UTF-8 suffix never turns an alias or preview into editable content")
    func invalidTextSuffix() {
      var data = Data(String(repeating: "a\n", count: SizedString.previewMaxBytes).utf8)
      data.append(0xFF)
      let decorator = historyItemDecorator(data, .string)
      decorator.item.title = "alias"
      #expect(decorator.previewText.isTruncated)
      #expect(decorator.editorText == nil)
    }

    @Test("An invalid image representation falls back to the accompanying text")
    func invalidImageWithText() async {
      let item = HistoryItem()
      Storage.shared.context.insert(item)
      item.contents = [
        HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: Data([1, 2, 3])),
        HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("fallback".utf8))
      ]
      let decorator = HistoryItemDecorator(item)
      #expect(decorator.hasImage)
      decorator.ensureThumbnailImage()
      await decorator.thumbnailImageGenerationTask?.value
      #expect(decorator.previewImage == nil)
      #expect(!decorator.hasImage)
      #expect(decorator.editorText?.string == "fallback")
    }

    @Test("Unpinned by default")
    func unpinnedByDefault() {
      let itemDecorator = historyItemDecorator("foo")
      #expect(itemDecorator.item.pin == nil)
      #expect(!itemDecorator.isPinned)
    }

    @Test("Deallocates when no longer referenced")
    func deallocatesWhenNoLongerReferenced() {
      weak var weakDecorator: HistoryItemDecorator?

      autoreleasepool {
        let itemDecorator = historyItemDecorator("foo")
        weakDecorator = itemDecorator
        #expect(weakDecorator != nil)
      }

      #expect(weakDecorator == nil)
    }

    @Test("Highlight")
    func highlight() throws {
      let itemDecorator = historyItemDecorator("foo bar baz")
      itemDecorator.highlight("random", [
        range(from: 1, to: 2, in: itemDecorator),
        range(from: 8, to: 10, in: itemDecorator)
      ])
      var expectedTitle = AttributedString("foo bar baz")
      expectedTitle[try #require(expectedTitle.range(of: "oo"))].font = .bold(.body)()
      expectedTitle[try #require(expectedTitle.range(of: "baz"))].font = .bold(.body)()
      #expect(itemDecorator.attributedTitle == expectedTitle)
      itemDecorator.highlight("", [])
      #expect(itemDecorator.attributedTitle == nil)
    }

    private func historyItemDecorator(
      _ value: String?,
      application: String? = "com.apple.finder"
    ) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.string.rawValue,
          value: value?.data(using: .utf8)
        )
      ]
      let item = HistoryItem()
      Storage.shared.context.insert(item)
      item.contents = contents
      item.title = item.generateTitle()
      item.application = application
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt

      return HistoryItemDecorator(item)
    }

    private func historyItemDecorator(
      _ value: Data?,
      _ type: NSPasteboard.PasteboardType
    ) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: type.rawValue,
          value: value
        )
      ]
      let item = HistoryItem()
      Storage.shared.context.insert(item)
      item.contents = contents
      item.title = item.generateTitle()
      item.application = "com.apple.finder"
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt
      item.numberOfCopies = 2

      return HistoryItemDecorator(item)
    }

    private func historyItemDecorator(_ value: NSImage) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.tiff.rawValue,
          value: value.tiffRepresentation
        )
      ]
      let item = HistoryItem()
      Storage.shared.context.insert(item)
      item.contents = contents
      item.title = item.generateTitle()
      item.application = "com.apple.finder"
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt
      item.numberOfCopies = 2

      return HistoryItemDecorator(item)
    }

    private func historyItemDecorator(_ value: URL) -> HistoryItemDecorator {
      let contents = [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.fileURL.rawValue,
          value: value.dataRepresentation
        ),
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.string.rawValue,
          value: value.lastPathComponent.data(using: .utf8)
        )
      ]
      let item = HistoryItem()
      Storage.shared.context.insert(item)
      item.contents = contents
      item.title = item.generateTitle()
      item.application = "com.apple.finder"
      item.firstCopiedAt = firstCopiedAt
      item.lastCopiedAt = lastCopiedAt
      item.numberOfCopies = 2

      return HistoryItemDecorator(item)
    }

    // swiftlint:disable:next identifier_name
    private func range(from: Int, to: Int, in item: HistoryItemDecorator) -> Range<String.Index> {
      let startIndex = item.title.startIndex
      let lowerBound = item.title.index(startIndex, offsetBy: from)
      let upperBound = item.title.index(startIndex, offsetBy: to + 1)

      return lowerBound..<upperBound
    }
  }
}
