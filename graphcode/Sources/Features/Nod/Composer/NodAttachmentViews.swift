import AppKit
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

extension NodAttachment {
  init(file url: URL) {
    let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
    self.init(kind: isImage ? .image : .file, reference: url.path, label: nil)
  }

  var name: String {
    label ?? (kind == .loopTranscript ? "Loop" : (reference as NSString).lastPathComponent)
  }

  var symbol: String {
    switch kind {
    case .file: return "doc"
    case .image: return "photo"
    case .loopTranscript: return "bubble.left"
    }
  }
}

/// Files and pictures on the pasteboard. A picture that is not a file yet becomes one, since
/// Nod is given paths.
enum NodPastedFiles {
  enum Content: Equatable {
    case files, picture
  }

  /// Asked each time a menu opens, so it looks at the types and reads no picture.
  static func content(of pasteboard: NSPasteboard) -> Content? {
    if pasteboard.canReadObject(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    {
      return .files
    }
    // A spreadsheet and a browser put a picture beside the text; the text is what was copied.
    guard pasteboard.string(forType: .string)?.isEmpty != false,
      NSImage.canInit(with: pasteboard)
    else { return nil }
    return .picture
  }

  /// Empty when the picture could not be read or saved.
  static func read(
    _ content: Content, on pasteboard: NSPasteboard, savingImagesIn directory: URL
  ) -> [URL] {
    switch content {
    case .files:
      return pasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    case .picture:
      return NSImage(pasteboard: pasteboard).flatMap { save($0, in: directory) }.map { [$0] } ?? []
    }
  }

  static func save(_ image: NSImage, in directory: URL) -> URL? {
    guard let tiff = image.tiffRepresentation,
      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
    else { return nil }
    let url = newImage(in: directory)
    do {
      try png.write(to: url)
      return url
    } catch {
      return nil
    }
  }

  static func newImage(in directory: URL) -> URL {
    let folder = directory.appendingPathComponent("attachments")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent("Image \(UUID().uuidString.prefix(8)).png")
  }

  /// The person points at the window. Nothing is attached when they press Escape.
  static func captureWindow(in directory: URL) async -> URL? {
    let url = newImage(in: directory)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-i", "-W", "-o", url.path]
    let (exits, exited) = AsyncStream<Void>.makeStream()
    process.terminationHandler = { _ in exited.finish() }
    guard (try? process.run()) != nil else { return nil }
    for await _ in exits {}
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }
}

/// One thing that goes with the message: a picture of the picture, or a file's name and size.
struct NodAttachmentCard: View {
  let attachment: NodAttachment
  let isSelected: Bool
  /// Only then is the file read, for its picture and size.
  var isOnThisMac = true
  let onSelect: () -> Void
  let onRemove: () -> Void

  @State private var picture: NSImage?
  @State private var size: String?

  var body: some View {
    Button(action: onSelect) { card }
      .buttonStyle(.plain)
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .stroke(
            isSelected ? NodStyle.action : NodTokens.Palette.lineStrong,
            lineWidth: isSelected ? 2 : picture == nil ? 0 : 1)
      )
      .overlay(alignment: .topTrailing) {
        Button(action: onRemove) {
          Image(systemName: "xmark").font(.nod(size: 8, weight: .bold))
            .foregroundStyle(NodStyle.ink)
            .frame(width: 20, height: 20)
            .background(Circle().fill(NodTokens.Palette.surfaceControl))
            .overlay(Circle().stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .offset(x: 6, y: -6)
        .accessibilityLabel("Remove \(attachment.name)")
      }
      .help(attachment.kind == .loopTranscript ? attachment.name : attachment.reference)
      .task(id: attachment.reference) { await read() }
  }

  @ViewBuilder
  private var card: some View {
    if let picture {
      Image(nsImage: picture)
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(width: 96, height: 64, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.button))
        .accessibilityLabel(attachment.name)
    } else {
      HStack(spacing: 10) {
        Image(systemName: attachment.symbol).font(.nod(size: 14))
          .foregroundStyle(NodStyle.secondary)
        VStack(alignment: .leading, spacing: 0) {
          Text(attachment.name).font(.nod(size: 13)).foregroundStyle(NodStyle.ink).lineLimit(1)
          if let detail = attachment.kind == .loopTranscript ? "Transcript" : size {
            Text(detail).font(.nod(size: 12)).foregroundStyle(NodStyle.muted)
          }
        }
      }
      .padding(.horizontal, 14)
      .frame(maxWidth: 260)
      .frame(height: 64)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .fill(NodTokens.Palette.surfaceMenu)
      )
      .fixedSize()
    }
  }

  private func read() async {
    guard attachment.kind != .loopTranscript, isOnThisMac else { return }
    let path = attachment.reference
    let isImage = attachment.kind == .image
    let found = await Task.detached { () -> (CGImage?, Int?) in
      let bytes = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int
      return (isImage ? Self.thumbnail(path) : nil, bytes)
    }.value
    picture = found.0.map {
      NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2))
    }
    size = found.1.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
  }

  private nonisolated static func thumbnail(_ path: String) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 256,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}

/// The whole pane takes a drop; the message box says so while a file is over it.
struct NodFileDrop: DropDelegate {
  @Binding var count: Int
  let onDrop: ([URL]) -> Void

  func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

  func dropEntered(info: DropInfo) { count = info.itemProviders(for: [.fileURL]).count }

  func dropExited(info: DropInfo) { count = 0 }

  func performDrop(info: DropInfo) -> Bool {
    count = 0
    let providers = info.itemProviders(for: [.fileURL])
    for provider in providers {
      _ = provider.loadObject(ofClass: URL.self) { url, _ in
        guard let url else { return }
        DispatchQueue.main.async { onDrop([url]) }
      }
    }
    return !providers.isEmpty
  }
}

struct NodDropTarget: View {
  let count: Int

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "plus").font(.nod(size: 13))
      Text("Drop to attach \(count) file\(count == 1 ? "" : "s")")
    }
    .font(.nod(size: 15))
    .foregroundStyle(NodStyle.ink)
    .frame(maxWidth: .infinity)
    .frame(height: 86)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.messageBox)
        .fill(NodTokens.Palette.surfaceTinted)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.messageBox)
        .stroke(NodStyle.action, lineWidth: 2))
  }
}
