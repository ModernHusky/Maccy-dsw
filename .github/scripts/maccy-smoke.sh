#!/bin/bash
# Invoke from the scratch checkout AFTER packaging the pristine app.
# bash maccy-smoke.sh "$DD" "${xcodebuild_args[@]}" build
set -eu
python3 - "$@" <<'PY'
from pathlib import Path
import os, subprocess, sys, tempfile

dd = Path(sys.argv[1]).resolve()
app = Path(os.environ.get('MACCY_SMOKE_APP', dd / 'Build/Products/Release/Maccy.app'))
sources = ['Maccy/AppDelegate.swift', 'Maccy/Storage.swift', 'Maccy/Views/PreviewItemView.swift']
delegate, storage, preview = map(Path, sources)
decorator = Path('Maccy/Observables/HistoryItemDecorator.swift')
saved = {p: p.read_text() for p in (delegate, storage, preview, decorator)}
def replace(path, old, new):
    text = path.read_text()
    assert text.count(old) == 1, f'Unexpected smoke test insertion point in {path}'
    path.write_text(text.replace(old, new))

probe = r"""
import Darwin
import SwiftData

@MainActor
enum PreviewSmoke {
  static var rendered = Set<UUID>()
  static var events = 0
  static var maxGap = 0.0
  static var ticks = 0
  static var attempts = 0
  static var completed = 0

  static func saw(_ id: UUID) { rendered.insert(id); events += 1 }
  static func log(_ message: String) {
    FileHandle.standardError.write(Data(("SMOKE " + message + "\n").utf8))
  }

  static func diagram(_ width: Int, _ height: Int, _ format: NSBitmapImageRep.FileType) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for i in 0..<48 {
      ctx.setFillColor(gray: i.isMultiple(of: 2) ? 0.25 : 0.55, alpha: 1)
      ctx.fill(CGRect(x: i * width / 49, y: i * height / 49, width: width / 28, height: height / 28))
    }
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: format, properties: [:])!
  }

  static func run() async {
    log("starting")
    let s = AppState.shared
    let db = Storage.shared.context
    s.popup.open(height: 600, at: .center)
    try? await Task.sleep(for: .seconds(1))
    let inputs: [(NSPasteboard.PasteboardType, Data)] = [
      (.png, diagram(8192, 1024, .png)), (.tiff, diagram(1024, 8192, .tiff)),
      (.string, Data(String(repeating: "log entry 你好\n", count: 12000).utf8))
    ]
    for (index, input) in inputs.enumerated() {
      let item = HistoryItem(contents: [HistoryItemContent(type: input.0.rawValue, value: input.1)])
      item.title = "Fixture-\(index)"
      db.insert(item)
    }
    try! db.save()
    try! await s.history.load()
    let rows = inputs.indices.map { i in s.history.items.first { $0.title == "Fixture-\(i)" }! }
    let images = Array(rows.prefix(2))
    for row in images { row.ensureThumbnailImage() }
    for _ in 0..<250 {
      if images.allSatisfy({ $0.thumbnailImage != nil }) { break }
      try? await Task.sleep(for: .milliseconds(80))
    }
    for (i, row) in images.enumerated() {
      let size = row.imagePixelSize ?? .zero
      log("ready \(i) \(size) thumbnail=\(row.thumbnailImage != nil)")
      precondition(row.thumbnailImage != nil)
      precondition(size == (i == 0 ? CGSize(width: 8192, height: 1024) : CGSize(width: 1024, height: 8192)))
    }

    attempts = 0
    completed = 0
    let heartbeat = Task { @MainActor in
      var last = ProcessInfo.processInfo.systemUptime
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(50))
        let now = ProcessInfo.processInfo.systemUptime
        maxGap = max(maxGap, now - last)
        ticks += 1
        last = now
      }
    }
    await Task.yield()
    Defaults[.openPreviewAutomatically] = true
    Defaults[.previewDelay] = 200
    rendered.removeAll()
    for n in 0..<36 {
      if s.popup.isClosed() { s.popup.open(height: 600, at: .center) }
      s.preview.disableAutoOpen()
      let row = rows[n % rows.count]
      if n.isMultiple(of: 2) { s.navigator.selectWithoutScrolling(id: row.id) }
      else { s.navigator.select(item: row) }
      precondition(s.navigator.leadHistoryItem?.id == row.id)
      if n == 0 {
        s.preview.enableAutoOpen()
        s.preview.resetAutoOpenSuppression()
        s.preview.startAutoOpen()
        try? await Task.sleep(for: .seconds(2))
        log("after hover: preview open=\(s.preview.state.isOpen) requests=\(attempts) completions=\(completed)")
        precondition(s.preview.state.isOpen)
      } else if !s.preview.state.isOpen { s.preview.togglePreview() }
      if n < 3 || n >= 33 { log("selection \(n)") }
      try? await Task.sleep(for: .milliseconds(n < 3 || n >= 33 ? 650 : 55))
    }
    heartbeat.cancel()
    log("rendered=\(rendered.count) bodyEvaluations=\(events) heartbeat=\(ticks) maxGapMs=\(Int(maxGap * 1000))")
    precondition(rows.allSatisfy { rendered.contains($0.id) })
    log("preview requests=\(attempts) completions=\(completed)")
    precondition(ticks > 10 && maxGap < 3)
    log("PASS")
    exit(0)
  }
}
"""
try:
    # No system clipboard, synthetic history only. Leave production packaging untouched.
    replace(decorator, '  func asyncGetPreviewImage() async -> NSImage? {', '  func asyncGetPreviewImage() async -> NSImage? {\n    PreviewSmoke.attempts += 1')
    replace(decorator, '    return makeImage(sample)', '    PreviewSmoke.completed += 1\n    return makeImage(sample)')
    replace(storage, 'ModelConfiguration(url: url)', 'ModelConfiguration(isStoredInMemoryOnly: true)')
    replace(delegate, '    Clipboard.shared.start()', '    // No clipboard polling in the smoke build.')
    replace(delegate, '      ContentView()\n    }', '      ContentView()\n    }\n    Task { @MainActor in await PreviewSmoke.run() }')
    with delegate.open('a') as f: f.write(probe)
    preview.write_text(preview.read_text().replace('  var body: some View {', '  var body: some View {\n    let _ = PreviewSmoke.saw(item.id)', 1))
    assert 'PreviewSmoke.saw(item.id)' in preview.read_text()
    subprocess.run(['xcodebuild', *sys.argv[2:]], check=True)
finally:
    for path, text in saved.items(): path.write_text(text)

with tempfile.TemporaryFile() as log:
    p = subprocess.Popen([str(app / 'Contents/MacOS/Maccy')], stdout=log, stderr=subprocess.STDOUT)
    try:
        p.wait(timeout=60)
    except subprocess.TimeoutExpired:
        print('Smoke watchdog timed out', flush=True)
        try:
            subprocess.run(['/usr/bin/sample', str(p.pid), '2', '-file', '/tmp/maccy-smoke-sample.txt'], timeout=8)
        finally:
            p.kill()
            p.wait()
    finally:
        log.seek(0)
        lines = [s for s in log.read().decode(errors='replace').splitlines() if s.startswith('SMOKE ')]
        print('\n'.join(lines), flush=True)
    if p.returncode != 0 or 'SMOKE PASS' not in lines:
        sys.exit(f'Maccy smoke failed (exit {p.returncode})')
PY
