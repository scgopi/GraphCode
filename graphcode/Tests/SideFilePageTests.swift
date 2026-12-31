import AppKit
import ComposableArchitecture
import Foundation
import Testing
import WebKit

@testable import graphcode

/// A file of this Mac opened as a page, in a real web view.
@MainActor
@Suite(.serialized)
struct SideFilePageTests {
  /// `root/site` is the page's folder, everything else in `root` is outside it.
  /// Links go to a port that browsers may use: WebKit of macOS 26 drops a press on a link to a
  /// blocked one, such as 9, before the app is asked.
  struct Site {
    let root: URL
    var folder: URL { root.appendingPathComponent("site") }
    var page: String { folder.appendingPathComponent("index.html").path }

    init() throws {
      root = FileManager.default.temporaryDirectory
        .appendingPathComponent("side-file-\(UUID())", isDirectory: true)
      let files = [
        "site/near.js": "window.near = 1", "site/sub/deep.js": "window.deep = 1",
        "site/style.css": "body { color: rgb(1, 2, 3) }",
        "site/other.html": "<p id=other>other</p>",
        "site/.env": "KEY=\"private\"", "site/sub/.env": "KEY=\"private\"",
        "site/sub/.Keys/a.js": "window.hiddenFolder = 1",
        "site/.keys/a.js": "window.hiddenFolder = 1",
        "above.js": "window.above = 1", "outside/linked.js": "window.linked = 1",
        "site/index.html": """
        <!doctype html><title>Report</title><link rel=stylesheet href=style.css>
        <script>
        const seen = [];
        for (const type of ['mousedown', 'mouseup', 'keydown', 'click'])
          addEventListener(type, e => seen.push([type, e.isTrusted ? 'person' : 'script',
            e.target.id, Math.round(performance.now() - e.timeStamp) + ' ms'].join(' ')), true);
        </script>
        <script src=near.js></script><script src=sub/deep.js></script>
        <script src=../above.js></script><script src=link.js></script>
        <script src=folder/linked.js></script><script src=.env></script>
        <script src="%2Eenv" onload="window.spelled = 1"></script>
        <script src="sub/.env" onload="window.below = 1"></script>
        <script src="sub%2F.env" onload="window.slash = 1"></script>
        <script src="sub%2f%2eenv" onload="window.bothSpelled = 1"></script>
        <script src=".%45NV" onload="window.otherCase = 1"></script>
        <script src="sub/.Keys/a.js" onload="window.folderBelow = 1"></script><script src=.keys/a.js></script>
        <img id=picture src=picture.png>
        <a id=web href="http://localhost:3999/x"
          style="position:absolute;left:0;top:0;width:200px;height:100px">web</a>
        <a id=file href=other.html>file</a><a id=place href="#end">place</a><p id=end>caf\u{e9}</p>
        """,
      ]
      for (name, text) in files {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
      }
      let picture = try #require(
        NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 7, pixelsHigh: 5, bitsPerSample: 8,
          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .png, properties: [:]))
      try picture.write(to: folder.appendingPathComponent("picture.png"))
      try link("site/link.js", to: "outside/linked.js")
      try link("site/folder", to: "outside")
    }

    func link(_ name: String, to target: String) throws {
      try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent(name),
        withDestinationURL: root.appendingPathComponent(target))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  private func until(_ what: String, _ holds: () async -> Bool) async throws {
    for _ in 0..<200 {
      if await holds() { return }
      try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("timed out: \(what)")
  }

  private func open(_ path: String) async throws -> (SideBrowserPage, NSWindow) {
    let page = SideBrowserPage(
      dataStore: .nonPersistent(), pictures: FileManager.default.temporaryDirectory)
    let window = NSWindow(
      contentRect: CGRect(x: -3000, y: -3000, width: 400, height: 300), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // The closing animation holds a thread for as long as the display is off.
    window.animationBehavior = .none
    page.webView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    window.contentView?.addSubview(page.webView)
    window.orderFrontRegardless()
    page.openFile(path)
    try await loaded(page)
    let asked = Asked(page)
    Self.asked = asked
    page.webView.navigationDelegate = asked
    return (page, window)
  }

  private func loaded(_ page: SideBrowserPage) async throws {
    try await until("loaded") {
      await ask(page, "document.readyState === 'complete' && !!document.querySelector('[id]')")
        == "1"
    }
  }

  /// Hands every question on to the page and remembers it, for a report of what went wrong.
  private final class Asked: NSObject, WKNavigationDelegate {
    let page: SideBrowserPage
    var questions: [String] = []
    init(_ page: SideBrowserPage) { self.page = page }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async
      -> WKNavigationActionPolicy
    {
      let policy = await page.webView(view, decidePolicyFor: action)
      questions.append(
        "\(action.request.url?.absoluteString ?? "") type \(action.navigationType.rawValue) "
          + "policy \(policy.rawValue)")
      return policy
    }

    override func responds(to selector: Selector!) -> Bool {
      super.responds(to: selector) || page.responds(to: selector)
    }

    override func forwardingTarget(for _: Selector!) -> Any? { page }
  }

  /// The web view does not hold its delegate.
  private static var asked: Asked?

  private func untilPressed(
    _ what: String, _ page: SideBrowserPage, _ holds: () async -> Bool
  ) async throws {
    for _ in 0..<200 {
      if await holds() { return }
      try await Task.sleep(for: .milliseconds(50))
    }
    let seen = await ask(page, "seen.join(', ')")
    let asked = (page.webView.navigationDelegate as? Asked)?.questions.joined(separator: ", ") ?? ""
    Issue.record(
      """
      timed out: \(what); the page got: \(seen); the app was asked: \(asked); \
      it says: \(page.error ?? "nothing")
      """)
  }

  private func ask(_ page: SideBrowserPage, _ script: String) async -> String {
    let answer = try? await page.webView.evaluateJavaScript(script)
    return answer.map { "\($0)" } ?? "nothing"
  }

  private static let found = """
    ['near', 'deep', 'above', 'linked', 'KEY', 'spelled', 'hiddenFolder',
      'below', 'slash', 'bothSpelled', 'otherCase', 'folderBelow']
      .filter(n => n in window).join(' ') + ' ' + document.getElementById('picture').naturalWidth
      + ' ' + getComputedStyle(document.body).color
    """

  private func press(_ page: SideBrowserPage, in window: NSWindow) throws {
    let place = page.webView.convert(NSPoint(x: 50, y: 50), to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: type, location: place, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
      if type == .leftMouseDown {
        page.webView.mouseDown(with: event)
      } else {
        page.webView.mouseUp(with: event)
      }
    }
  }

  @Test
  func whatLiesInItsFolderLoadsAndNothingElseDoes() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    #expect(page.file?.readsFolder == true)
    #expect(await ask(page, Self.found) == "near deep 7 rgb(1, 2, 3)")
    #expect(page.address == "index.html")
    #expect(page.title == "Report")

    try Data("window.near = 1; window.again = 1".utf8)
      .write(to: site.folder.appendingPathComponent("near.js"))
    page.reload()
    try await until("reloaded") { await ask(page, "window.again") == "1" }
    #expect(await ask(page, Self.found) == "near deep 7 rgb(1, 2, 3)")
    #expect(page.address == "index.html")
  }

  @Test
  func aPageFromAPrivateFolderIsOnlyItself() async throws {
    let site = try Site()
    defer { site.remove() }
    let hidden = site.root.appendingPathComponent(".notes")
    try FileManager.default.moveItem(at: site.folder, to: hidden)
    let file = hidden.appendingPathComponent("index.html")
    let (page, window) = try await open(file.path)
    defer { window.close() }
    #expect(page.file?.readsFolder == false)
    #expect(await ask(page, Self.found) == " 0 rgb(0, 0, 0)")
    #expect(page.address == "index.html")
    _ = await ask(page, "document.getElementById('place').click()")
    try await until("the place in it") { await ask(page, "location.hash") == "#end" }

    let text = try String(contentsOf: file, encoding: .utf8)
    try Data(text.replacingOccurrences(of: "Report", with: "Second").utf8).write(to: file)
    page.reload()
    try await until("read again") { page.title == "Second" }
  }

  @Test
  func onlyAPersonsClickLeadsToTheWebAndNothingToOtherFiles() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }

    for script in [
      "document.getElementById('web').click()", "document.getElementById('file').click()",
      "document.getElementById('web').dispatchEvent(new MouseEvent('click', {button: 0}))",
      "document.body.insertAdjacentHTML('beforeend', '<label id=l>l<input type=checkbox></label>'); "
        + "document.getElementById('l').click(); document.getElementById('web').click()",
      "try { webkit.messageHandlers.pressed.postMessage('http://localhost:3999/x') } catch {}; "
        + "document.getElementById('web').click()",
      "location.href = 'http://localhost:3999/y'", "location.href = '../above.js'",
      "window.open('http://localhost:3999/z')",
    ] {
      _ = await ask(page, script + "; 1")
      try await Task.sleep(for: .milliseconds(150))
    }
    #expect(opened.isEmpty)
    #expect(await ask(page, "document.title") == "Report")

    try press(page, in: window)
    try await untilPressed("opened beside it", page) { !opened.isEmpty }
    #expect(opened == ["http://localhost:3999/x"])
    #expect(await ask(page, "document.title") == "Report")

    _ = await ask(
      page,
      "document.getElementById('web').onclick = e => { e.preventDefault(); "
        + "document.getElementById('file').click() }; 1")
    try press(page, in: window)
    try await Task.sleep(for: .milliseconds(300))
    #expect(opened.count == 1)
    #expect(page.error != Self.refused)

    _ = await ask(
      page,
      "document.getElementById('web').remove(); document.getElementById('file').style = "
        + "'position:absolute;left:0;top:0;width:200px;height:100px'; 1")
    try press(page, in: window)
    try await untilPressed("told why not", page) { page.error == Self.refused }
    #expect(await ask(page, "document.title") == "Report")
    #expect(opened.count == 1)
  }
}

extension SideFilePageTests {
  @Test
  func aPressCountsFromWhenThePageGetsIt() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }

    _ = await ask(
      page,
      "document.getElementById('web').onclick = e => e.stopPropagation(); "
        + "setTimeout(() => { \(Self.busy) }, 20); 1")
    try await Task.sleep(for: .milliseconds(100))
    try press(page, in: window)
    try await untilPressed("opened late", page) { !opened.isEmpty }
    #expect(opened == ["http://localhost:3999/x"])
  }

  @Test
  func aLinkInADrawingOpensToo() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }
    _ = await ask(
      page,
      "document.getElementById('web').outerHTML = '<svg width=200 height=100 style="
        + "position:absolute;left:0;top:0><a href=\"http://localhost:3999/a b?q=\u{e9}\">"
        + "<rect width=200 height=100 /></a></svg>'; 1")
    try press(page, in: window)
    try await untilPressed("opened from the drawing", page) { !opened.isEmpty }
    #expect(opened == ["http://localhost:3999/a%20b?q=%E9"])
  }

  @Test
  func onlyALinkThatWasPressedOpens() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }
    _ = await ask(
      page,
      "document.getElementById('web').outerHTML = '<p id=text style=\"position:absolute;left:0;top:0;"
        + "width:200px;height:100px\">text</p><a id=href href=\"http://localhost:3999/x\">x</a>'; "
        + "document.getElementById('text').onclick = () => document.getElementById('href').click(); 1"
    )
    try press(page, in: window)
    try await Task.sleep(for: .milliseconds(400))
    #expect(await ask(page, "seen.some(e => e.startsWith('click person text'))") == "1")
    #expect(opened.isEmpty)
  }

  @Test
  func anAreaOfAPictureOpens() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }
    _ = await ask(
      page,
      "document.getElementById('web').outerHTML = '<img src=picture.png usemap=\"#m\" width=200 "
        + "height=100 style=\"position:absolute;left:0;top:0\"><map name=m><area shape=rect "
        + "coords=\"0,0,200,100\" href=\"http://localhost:3999/area\"></map>'; 1")
    try await Task.sleep(for: .milliseconds(200))
    try press(page, in: window)
    try await untilPressed("opened from the picture", page) { !opened.isEmpty }
    #expect(opened == ["http://localhost:3999/area"])
  }

  @Test
  func aPressIsGoodForOneLinkAndNotForLong() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened = 0
    page.onWebLink = { _ in opened += 1 }
    let follow = "document.getElementById('link').click()"
    _ = await ask(
      page,
      "document.getElementById('web').id = 'link'; document.getElementById('link').onclick = e => { "
        + "if (!e.isTrusted) return; e.preventDefault(); \(follow); \(follow) }; 1")
    try press(page, in: window)
    try await Task.sleep(for: .milliseconds(400))
    #expect(opened == 1)

    _ = await ask(
      page,
      "document.getElementById('link').onclick = e => { "
        + "if (!e.isTrusted) return; e.preventDefault(); setTimeout(() => \(follow), 1300) }; 1")
    try press(page, in: window)
    try await Task.sleep(for: .milliseconds(1700))
    #expect(opened == 1)
  }

  @Test
  func theLinkThatWasPressedOpensAndNoOther() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }

    _ = await ask(
      page,
      "setTimeout(() => { const end = Date.now() + 500; while (Date.now() < end) {}; "
        + "document.getElementById('file').click() }, 20); 1")
    try await Task.sleep(for: .milliseconds(100))
    try press(page, in: window)
    try await untilPressed("opened", page) { !opened.isEmpty || page.error == Self.refused }
    #expect(opened == ["http://localhost:3999/x"])
    #expect(page.error != Self.refused)
  }

  @Test
  func returnOnALinkIsAPressAndAnotherKeyIsNot() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    var opened: [String] = []
    page.onWebLink = { opened.append($0.absoluteString) }
    window.makeFirstResponder(page.webView)
    _ = await ask(
      page,
      "document.getElementById('web').focus(); addEventListener('keydown', e => { "
        + "if (e.key === 'a') document.getElementById('web').click() }); 1")
    try type("a", code: 0, page, in: window)
    try await Task.sleep(for: .milliseconds(300))
    #expect(opened.isEmpty)
    try type("\r", code: 36, page, in: window)
    try await untilPressed("opened by Return", page) { !opened.isEmpty }
    #expect(opened == ["http://localhost:3999/x"])
  }

  private static let refused =
    "A page from this Mac cannot open other files. Open them from Files."
  private static let busy = "const end = Date.now() + 1500; while (Date.now() < end) {}"

  private func type(
    _ letter: String, code: UInt16, _ page: SideBrowserPage, in window: NSWindow
  ) throws {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      let event = try #require(
        NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: letter, charactersIgnoringModifiers: letter,
          isARepeat: false, keyCode: code))
      if type == .keyDown {
        page.webView.keyDown(with: event)
      } else {
        page.webView.keyUp(with: event)
      }
    }
  }

  @Test
  func eachFileHasAViewAndCookiesOfItsOwn() async throws {
    let site = try Site()
    defer { site.remove() }
    let store = SideBrowserStore()
    let ids = [UUID(), UUID(), UUID()]
    let pictures = FileManager.default.temporaryDirectory
    let web = store.page(for: ids[0], projectPath: "/a", url: nil, pictures: pictures)
    let first = store.page(for: ids[1], file: site.page, pictures: pictures)
    try await loaded(first)
    #expect(store.page(for: ids[1], file: site.page, pictures: pictures) === first)
    let second = store.page(for: ids[2], file: site.page, pictures: pictures)
    #expect(first.webView !== second.webView)
    let cookies = [web, first, second].map {
      ObjectIdentifier($0.webView.configuration.websiteDataStore)
    }
    #expect(Set(cookies).count == 3)
    #expect(!second.webView.configuration.websiteDataStore.isPersistent)
    store.retire(ids)
  }

}

extension SideFilePageTests {
  @Test
  func aTypedOrLinkedFileAddressStaysClosed() throws {
    let file = try #require(URL(string: "file:///tmp/index.html"))
    #expect(!SideBrowserAddress.mayOpen(file))
    #expect(SideBrowserAddress.url(from: "file:///tmp/index.html") == nil)
    #expect(SideBrowserAddress.storable(file) == nil)
    let store = SideBrowserStore()
    let id = UUID()
    let page = store.page(
      for: id, projectPath: "/a", url: file.absoluteString,
      pictures: FileManager.default.temporaryDirectory)
    #expect(page.address.isEmpty)
    store.retire([id])
  }

  @Test
  func privateFoldersAreNotRead() throws {
    let site = try Site()
    defer { site.remove() }
    let home = site.root.appendingPathComponent("home")
    let settings = site.root.appendingPathComponent("settings")
    let names = [
      "home/a.html", "home/work/a.html", "home/work/.git/a.html", "home/.notes/deep/a.html",
      "home/Library/a.html", "home/Library/Mail/a.html", "settings/a.html",
      "settings/nod/a.html", "above.html", "home/work/.a.html",
    ]
    for name in names {
      let file = site.root.appendingPathComponent(name)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("<p id=a>a</p>".utf8).write(to: file)
    }
    try site.link("home/work/linked.html", to: "outside/linked.js")
    try site.link("home/work/beside.html", to: "home/work/a.html")
    try site.link("home/work/library", to: "home/Library")
    try site.link("ways", to: "home")
    func readsFolder(_ name: String) -> Bool {
      SideFilePage(
        path: site.root.appendingPathComponent(name).path, home: home.path,
        settings: [settings.path]
      ).readsFolder
    }
    let open = ["home/work/a.html", "home/work/beside.html", "ways/work/a.html"]
    for name in open { #expect(readsFolder(name), "\(name)") }
    let closed =
      names.filter { !open.contains($0) }
      + ["home/work/linked.html", "home/work/library/a.html", "ways/a.html", "HOME/a.html"]
    for name in closed { #expect(!readsFolder(name), "\(name)") }
    for path in [
      "/a.html", "/Volumes/a.html", "/Users/a.html", "/System/Volumes/Data/a.html",
      "/System/Volumes/VM/a.html",
    ] {
      #expect(!SideFilePage(path: path).readsFolder, "\(path)")
    }
    #expect(
      SideFilePage.settingsFolders(["CODEX_HOME": "/x/codex", "COPILOT_HOME": ""]).contains(
        "/x/codex"))
  }

  private func readsFolder(_ site: Site, limit: SideFilePage.Limit = .init()) -> Bool {
    SideFilePage(path: site.page, limit: limit).readsFolder
  }

  @Test
  func aLinkToSomethingHiddenLeavesOnlyTheFile() throws {
    for links in [
      [("site/notes.js", "site/.env")], [("site/sub/keys", "site/.keys")],
      [("site/x", "site/sub"), ("site/sub/notes", "site/.env")],
      [("site/a.js", "site/b.js"), ("site/b.js", "site/.env")],
      [("site/nowhere.js", "site/gone.js")],
    ] {
      let site = try Site()
      defer { site.remove() }
      #expect(readsFolder(site))
      for (name, target) in links { try site.link(name, to: target) }
      #expect(!readsFolder(site), "\(links)")
    }
  }

  @Test
  func ordinaryLinksAndLinksInHiddenFoldersLeaveTheFolder() throws {
    let site = try Site()
    defer { site.remove() }
    try site.link("site/plain.js", to: "site/near.js")
    try site.link("site/also", to: "site/sub")
    try site.link("site/.keys/env", to: "site/.env")
    #expect(readsFolder(site))
  }

  @Test
  func aFolderThatCannotBeSearchedLeavesOnlyTheFile() throws {
    let site = try Site()
    defer { site.remove() }
    #expect(!readsFolder(site, limit: .init(entries: 5)))
    #expect(!readsFolder(site, limit: .init(time: .zero)))
    let sub = site.folder.appendingPathComponent("sub").path
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sub)
    #expect(!readsFolder(site))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub)
    #expect(readsFolder(site))
  }

  @Test
  func reloadLooksAgainAndForgetsWhatThePageCouldRead() async throws {
    let site = try Site()
    defer { site.remove() }
    let (page, window) = try await open(site.page)
    defer { window.close() }
    let first = page.webView
    #expect(await ask(page, Self.found) == "near deep 7 rgb(1, 2, 3)")
    try site.link("site/notes.js", to: "site/.env")
    page.reload()
    try await until("alone") { page.file?.readsFolder == false && !page.isLoading }
    try await loaded(page)
    #expect(await ask(page, Self.found) == " 0 rgb(0, 0, 0)")
    #expect(page.webView !== first)
    #expect(page.webView.window === window && first.superview == nil)
    #expect(page.address == "index.html" && page.title == "Report")
    let picture = site.folder.appendingPathComponent("picture.png").absoluteString
    _ = await ask(page, "document.getElementById('picture').src = '\(picture)'; 1")
    try await Task.sleep(for: .milliseconds(300))
    #expect(await ask(page, "document.getElementById('picture').naturalWidth") == "0")
  }

  @Test
  func onlyTheButtonShowsAFileAsAPage() async throws {
    let store = TestStore(initialState: SideFilesFeature.State()) {
      SideFilesFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.sideFileClient = SideFileClient { _ in .text("<p>") }
    }
    store.exhaustivity = .off
    var seen: Set<UUID?> = []
    for (path, isPage) in [("/a/x.md", false), ("/a/x.HTM", true), ("/a/x.html", true)] {
      await store.send(.opened(path: path, lines: nil, section: nil))
      #expect(store.state.page?.livePage == nil, "opening a file never shows it as a page")
      await store.send(.pageOpened)
      #expect((store.state.page?.livePage != nil) == isPage, "\(path)")
      seen.insert(store.state.page?.livePage)
    }
    #expect(seen.count == 3, "each opening is a page of its own")
    await store.send(.pageClosed)
    #expect(store.state.page?.path == "/a/x.html")
    #expect(store.state.page?.livePage == nil)
  }
}
