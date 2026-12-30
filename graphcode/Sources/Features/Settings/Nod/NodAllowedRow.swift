import SwiftUI

/// One entry of the lists of allowed commands.
struct NodAllowedRow: View {
  let pattern: String
  var project: String?
  let onRemove: () -> Void

  @State private var isOpen = false

  private var line: String? { NodAlwaysRule.line(pattern) }
  private var script: String? { line.flatMap(NodAlwaysRule.script) }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        if let script {
          Text(script.prefix(1).uppercased() + script.dropFirst())
          Button(isOpen ? "Hide" : "Show") { isOpen.toggle() }.buttonStyle(NodLinkButtonStyle())
        } else {
          Text(line ?? pattern).font(.system(.body, design: .monospaced))
            .lineLimit(2).truncationMode(.middle).help(line ?? pattern)
          if line != nil { Text("only this").foregroundStyle(.secondary) }
        }
        if let project {
          Text("in \((project as NSString).lastPathComponent)")
            .foregroundStyle(.secondary)
            .help(project)
        }
        Spacer()
        Button(action: onRemove) { Image(systemName: "minus.circle") }
          .buttonStyle(.borderless)
          .help("Remove \(script ?? line ?? pattern)")
      }
      if script != nil, isOpen, let line {
        Text(line).font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
