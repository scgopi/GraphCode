import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import graphcode

/// Pasting into the message box, from a pasteboard of its own and never the person's.
@MainActor
@Suite
final class NodPasteTests {
  private let board = NSPasteboard(name: .init("nod-paste-\(Foundation.UUID().uuidString)"))
  private let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent("nod-paste-\(Foundation.UUID().uuidString)")

  isolated deinit {
    board.releaseGlobally()
    try? FileManager.default.removeItem(at: folder)
  }

  private struct Box {
    let store: StoreOf<NodChatFeature>
    let view: NodComposerTextView.ComposerTextView
    let window: NSWindow
    let host: NSView

    @MainActor
    func settle() {
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      host.layoutSubtreeIfNeeded()
    }
  }

  private func makeBox(draft: String = "", side: Bool = false, in directory: URL? = nil) throws
    -> Box
  {
    var state = NodChatFeature.State(
      nodeID: Foundation.UUID(), stateDirectory: directory ?? folder, loopTitle: "Paste",
      loopType: .sketch, goal: nil)
    state.draft = draft
    if side { state.side = NodSideContext(knowsUpTo: nil) }
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying([])
      $0.nodFiles.list = { _ in [] }
    }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 400), styleMask: [.titled],
      backing: .buffered, defer: false)
    let host = NSHostingView(rootView: NodComposerView(store: store).frame(width: 480))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let view = try #require(Self.textView(in: host))
    view.board = board
    return Box(store: store, view: view, window: window, host: host)
  }

  private static func textView(in view: NSView) -> NodComposerTextView.ComposerTextView? {
    if let view = view as? NodComposerTextView.ComposerTextView { return view }
    return view.subviews.lazy.compactMap(textView).first
  }

  private let item = NSMenuItem(
    title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")

  private func picture(_ type: UTType) throws -> Data {
    let bitmap = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 16, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    let data = NSMutableData()
    let to = try #require(
      CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(to, try #require(bitmap.cgImage), nil)
    #expect(CGImageDestinationFinalize(to))
    return data as Data
  }

  /// Paste as AppKit does it: only when the box says that it can.
  private func paste(into box: Box) -> Bool {
    guard box.view.validateUserInterfaceItem(item) else { return false }
    box.view.paste(nil)
    box.settle()
    return true
  }

  @Test(arguments: [[UTType.png, .tiff], [.png], [.tiff], [.heic], [.jpeg]], [false, true])
  func aCopiedPictureIsAttached(_ types: [UTType], isSideChat: Bool) throws {
    let box = try makeBox(side: isSideChat)
    board.clearContents()
    for type in types { board.setData(try picture(type), forType: .init(type.identifier)) }
    #expect(paste(into: box))
    let attached = box.store.attachments
    #expect(attached.map(\.kind) == [.image])
    let image = NSImage(contentsOfFile: try #require(attached.first).reference)
    #expect(image?.representations.first?.pixelsWide == 24)
    #expect(box.view.string.isEmpty)
  }

  @Test
  func theSamePictureCanBePastedTwiceBesideWords() throws {
    let box = try makeBox(draft: "Look at this")
    board.clearContents()
    board.setData(try picture(.png), forType: .png)
    #expect(paste(into: box))
    #expect(paste(into: box))
    #expect(Set(box.store.attachments.map(\.reference)).count == 2)
    #expect(box.view.string == "Look at this")
  }

  @Test
  func aPictureCopiedInABrowserIsAttachedAndBesideWordsTheWordsWin() throws {
    let box = try makeBox()
    board.clearContents()
    board.setString("<img src=\"https://x.app/a.png\">", forType: .html)
    board.setData(try picture(.tiff), forType: .tiff)
    #expect(paste(into: box))
    #expect(box.store.attachments.count == 1)

    board.clearContents()
    board.setString("words", forType: .string)
    board.setData(try picture(.png), forType: .png)
    #expect(paste(into: box))
    #expect(box.store.attachments.count == 1)
    #expect(box.view.string == "words")
    #expect(box.store.draft == "words")
    box.view.undoManager?.undo()
    #expect(box.view.string.isEmpty)
  }

  @Test
  func aFileFromFinderIsAttached() throws {
    let box = try makeBox()
    let file = URL(fileURLWithPath: "/etc/hosts")
    board.clearContents()
    board.writeObjects([file as NSURL])
    #expect(paste(into: box))
    #expect(box.store.attachments.map(\.reference) == [file.path])
  }

  @Test
  func pasteIsOffForWhatTheBoxCannotUse() throws {
    let box = try makeBox()
    board.clearContents()
    #expect(!paste(into: box))
    board.setData(Data([1, 2, 3]), forType: .init("app.graphcode.unknown"))
    #expect(!paste(into: box))
    board.clearContents()
    board.setString("words", forType: .string)
    #expect(paste(into: box))
    #expect(box.view.string == "words")
  }

  @Test
  func aPictureThatCannotBeSavedIsSaidInTheBox() throws {
    let box = try makeBox(in: URL(fileURLWithPath: "/dev/null/nod"))
    let height = box.host.fittingSize.height
    board.clearContents()
    board.setData(try picture(.png), forType: .png)
    #expect(paste(into: box))
    #expect(box.store.attachments.isEmpty)
    #expect(box.host.fittingSize.height > height, "a line in the box says it")
    board.clearContents()
    board.setString("x", forType: .string)
    #expect(paste(into: box))
    #expect(box.host.fittingSize.height == height, "and is gone once something else is done")
  }

  @Test
  func theMenuOfTheBoxOffersPasteForAPicture() throws {
    let box = try makeBox()
    board.clearContents()
    board.setData(try picture(.png), forType: .png)
    let event = try #require(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: box.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
        pressure: 1))
    let offered = box.view.menu(for: event)?.items.first {
      $0.action == #selector(NSText.paste(_:))
    }
    #expect(box.view.validateUserInterfaceItem(try #require(offered)))
  }
}
