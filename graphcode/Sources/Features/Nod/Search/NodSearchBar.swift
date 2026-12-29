import AppKit
import SwiftUI

struct NodSearchBar: View {
  @Bindable var search: NodSearch
  let isNarrow: Bool
  let onClose: () -> Void

  @State private var isEditing = false

  var body: some View {
    HStack(spacing: 12) {
      if !isNarrow {
        Text("Finds text in folded steps too, and opens them")
          .font(.nod(size: 12.5))
          .foregroundStyle(NodStyle.secondary)
      }
      Spacer(minLength: 0)
      field
    }
    .padding(.leading, isNarrow ? 16 : 24)
    .padding(.trailing, 14)
    .frame(minHeight: 46)
    .background(NodTokens.Palette.surfaceSidebar)
    .overlay(alignment: .bottom) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Find in chat")
  }

  private var grown: CGFloat { max(NodTextSize.shared.scale, 1) }

  private var field: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").font(.nod(size: 12))
        .foregroundStyle(NodStyle.secondary)
      NodSearchField(
        text: $search.query, size: NodTextSize.shared.scaled(13),
        focusRequest: search.focusRequests, onEditing: { isEditing = $0 },
        onMove: { search.move(by: $0) }, onClose: onClose
      )
      .frame(width: 150 * grown, height: 18 * grown)
      Text(search.count)
        .font(.nod(size: 12.5))
        .monospacedDigit()
        .foregroundStyle(NodStyle.muted)
        .fixedSize()
        .frame(minWidth: 40, alignment: .trailing)
      HStack(spacing: 0) {
        button("chevron.left", "Previous match (Shift-Return)") { search.move(by: -1) }
        button("chevron.right", "Next match (Return)") { search.move(by: 1) }
        button("xmark", "Close (Escape)", action: onClose)
      }
    }
    .padding(.leading, 10)
    .padding(.trailing, 4)
    .frame(minHeight: 32)
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceMenu))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .stroke(
          isEditing ? NodStyle.action : NodTokens.Palette.lineStrong, lineWidth: isEditing ? 2 : 1))
  }

  private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.nod(size: 11, weight: .medium))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 26, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
  }
}

/// AppKit, for the same reason as the message box: SwiftUI's focus cannot take the keyboard
/// from a terminal in the same window.
private struct NodSearchField: NSViewRepresentable {
  @Binding var text: String
  let size: CGFloat
  let focusRequest: Int
  let onEditing: (Bool) -> Void
  let onMove: (Int) -> Void
  let onClose: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> Field {
    let field = Field()
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.textColor = NodInk.strong
    field.placeholderString = "Find"
    field.lineBreakMode = .byTruncatingHead
    field.cell?.usesSingleLineMode = true
    field.delegate = context.coordinator
    field.onAppear = { [weak coordinator = context.coordinator] in coordinator?.focus($0) }
    return field
  }

  func updateNSView(_ field: Field, context: Context) {
    context.coordinator.parent = self
    if field.font?.pointSize != size { field.font = .systemFont(ofSize: size) }
    if field.stringValue != text { field.stringValue = text }
    context.coordinator.focus(field)
  }

  final class Field: NSTextField {
    var onAppear: (NSTextField) -> Void = { _ in }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onAppear(self)
    }
  }

  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: NodSearchField
    private var answered: Int?

    init(_ parent: NodSearchField) { self.parent = parent }

    func focus(_ field: NSTextField) {
      guard answered != parent.focusRequest, let window = field.window else { return }
      answered = parent.focusRequest
      DispatchQueue.main.async { window.makeFirstResponder(field) }
    }

    func controlTextDidBeginEditing(_ notification: Notification) { parent.onEditing(true) }
    func controlTextDidEndEditing(_ notification: Notification) { parent.onEditing(false) }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.text = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector)
      -> Bool
    {
      switch selector {
      case #selector(NSResponder.insertNewline(_:)):
        parent.onMove(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1)
      case #selector(NSResponder.cancelOperation(_:)):
        parent.onClose()
      default:
        return false
      }
      return true
    }
  }
}
