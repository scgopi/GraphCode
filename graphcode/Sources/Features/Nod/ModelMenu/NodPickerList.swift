import GraphcodeKit
import SwiftUI

struct NodPickerHeading: View {
  let title: String
  let detail: String
  var inset: CGFloat = 10

  var body: some View {
    HStack(spacing: 8) {
      Text(title).font(.nod(size: 12, weight: .semibold)).foregroundStyle(NodStyle.body)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 0)
      Text(detail).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
    }
    .lineLimit(1)
    .padding(.horizontal, inset)
    .frame(minHeight: 28)
  }
}

struct NodPickerRow: View {
  static let height: CGFloat = 30

  let row: NodModelPicker.Row
  let model: NodPickerModel

  @State private var isHovering = false

  private var isMarked: Bool { model.picker.marked == row.choice && row.isEnabled }

  var body: some View {
    Button {
      model.pick(row.choice)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "checkmark").font(.nod(size: 11, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .opacity(row.isInUse ? 1 : 0)
          .frame(width: 14)
        Self.marked(row.name, model.picker.query)
          .font(.nod(size: 13, weight: row.isInUse ? .semibold : .regular))
          .foregroundStyle(row.isEnabled ? NodStyle.ink : NodStyle.muted)
          .layoutPriority(1)
        if row.isNew {
          Text("New").font(.nod(size: 11.5, weight: .semibold))
            .foregroundStyle(isMarked ? NodStyle.body : NodStyle.secondary)
        }
        Text(row.provider ?? "")
          .font(.nod(size: 12))
          .foregroundStyle(isMarked ? NodStyle.body : NodStyle.secondary)
        Spacer(minLength: 0)
        Color.clear.frame(width: 15)
        number.foregroundStyle(isMarked ? NodStyle.body : NodStyle.muted)
      }
      .lineLimit(1)
      .padding(.horizontal, 8)
      .frame(minHeight: Self.height)
    }
    .buttonStyle(
      NodPickerFill(
        normal: isMarked ? NodTokens.Palette.surfaceSelected : .clear,
        hover: isMarked ? NodTokens.Palette.surfaceSelected : NodTokens.Palette.surfaceControl)
    )
    .disabled(!row.isEnabled)
    .overlay(alignment: .trailing) {
      HStack(spacing: 4) {
        star
        number.hidden()
      }
      .padding(.trailing, 8)
    }
    .onHover { isHovering = $0 }
    .id(row.choice)
    .accessibilityLabel(row.words)
    .accessibilityAddTraits(isMarked ? .isSelected : [])
    .accessibilityActions {
      if row.isEnabled || row.isFavorite { Button(starWords) { model.star(row.choice) } }
    }
  }

  private var number: some View {
    Text(row.number.map { "⌘\($0)" } ?? "").font(.nod(size: 12)).fixedSize()
  }

  @ViewBuilder
  private var star: some View {
    if row.isFavorite || (row.isEnabled && (isHovering || isMarked)) {
      NodPickerStar(isOn: row.isFavorite, isBright: isMarked) { model.star(row.choice) }
        .help(starWords)
        .accessibilityHidden(true)
    }
  }

  private var starWords: String {
    row.isFavorite ? "Remove \(row.name) from Favorites" : "Add \(row.name) to Favorites"
  }

  /// The letters that were typed, underlined as well as bold.
  static func marked(_ name: String, _ query: String) -> Text {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty, let range = name.range(of: query, options: .caseInsensitive) else {
      return Text(name)
    }
    let hit = Text(name[range]).fontWeight(.bold).underline(color: NodStyle.secondary)
    return Text("\(Text(name[..<range.lowerBound]))\(hit)\(Text(name[range.upperBound...]))")
  }
}

private struct NodPickerStar: View {
  let isOn: Bool
  let isBright: Bool
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: isOn ? "star.fill" : "star").font(.nod(size: 12))
        .foregroundStyle(isBright || isHovering ? NodStyle.ink : NodStyle.secondary)
        .frame(width: 23, height: 30)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
  }
}

/// Favorites, which can be dragged into another order.
struct NodPickerFavorites: View {
  let model: NodPickerModel

  @State private var dragged: NodModelChoice?
  @State private var distance: CGFloat = 0
  @State private var rowHeight: CGFloat = 30

  var body: some View {
    let rows = model.picker.rows
    ForEach(rows) { row in
      NodPickerRow(row: row, model: model)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          rowHeight = max($0, 1)
        }
        .offset(y: dragged == row.choice ? distance : 0)
        .zIndex(dragged == row.choice ? 1 : 0)
        .highPriorityGesture(
          DragGesture(minimumDistance: 6)
            .onChanged {
              dragged = row.choice
              distance = $0.translation.height
            }
            .onEnded {
              model.moveFavorite(
                row.choice, by: Int(($0.translation.height / rowHeight).rounded()))
              dragged = nil
              distance = 0
            }
        )
        .accessibilityAction(named: "Move up") { model.moveFavorite(row.choice, by: -1) }
        .accessibilityAction(named: "Move down") { model.moveFavorite(row.choice, by: 1) }
    }
    .padding(.horizontal, 6)
  }
}

struct NodPickerMessageView: View {
  let message: NodPickerMessage
  let model: NodPickerModel

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 7) {
        if message.isAttention {
          Circle().fill(NodStyle.attention).frame(width: 6, height: 6).accessibilityHidden(true)
        }
        Text(message.title)
          .font(.nod(size: 13, weight: .semibold))
          .foregroundStyle(message.isAttention ? NodStyle.attentionInk : NodStyle.ink)
      }
      .frame(minHeight: 19)
      Text(message.text)
        .font(.nod(size: 12.5))
        .lineSpacing(3)
        .foregroundStyle(NodStyle.body)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 5.5)
        .padding(.bottom, 1.5)
      NodFlowRow(spacing: 8) {
        ForEach(Array(message.buttons.enumerated()), id: \.offset) { index, button in
          NodPickerButton(
            title: button.title, isMain: button.isMain, opensPage: button.opensPage,
            hasRing: model.stop == .button(index)
          ) { model.perform(button.action) }
        }
      }
      .padding(.top, 12)
    }
    .padding(EdgeInsets(top: 12, leading: 14, bottom: 14, trailing: 14))
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
  }
}

struct NodPickerLevels: View {
  let levels: [NodEffort]
  let selected: NodEffort?
  let isEnabled: Bool
  let hasRing: Bool
  let onPick: (NodEffort) -> Void

  var body: some View {
    NodSharedRow {
      ForEach(levels, id: \.self) { level in
        let isOn = level == selected
        Button {
          onPick(level)
        } label: {
          HStack(spacing: 4) {
            if isOn { Image(systemName: "checkmark").font(.nod(size: 10, weight: .semibold)) }
            Text(level.title).font(.nod(size: 12.5, weight: isOn ? .semibold : .regular))
          }
          .fixedSize()
          .foregroundStyle(
            isEnabled ? NodStyle.ink : isOn ? NodStyle.secondary : NodStyle.muted
          )
          .padding(.horizontal, 6)
          .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(NodPickerFill.segment(isOn: isOn, isEnabled: isEnabled, hasRing: hasRing))
        .accessibilityLabel("\(level.title), \(level.detail)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
      }
    }
    .disabled(!isEnabled)
    .padding(3)
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceGround))
    .nodRing(hasRing && selected == nil, radius: 8)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Thinking level")
  }
}

struct NodPickerContexts: View {
  let sizes: [Int]
  let selected: NodContext?
  let isEnabled: Bool
  let isNarrow: Bool
  let hasRing: Bool
  let onPick: (NodContext) -> Void

  var body: some View {
    HStack(spacing: 2) {
      ForEach(Array(zip(NodContext.allCases, sizes)), id: \.0) { context, tokens in
        let isOn = context == selected
        let size = NodPickerWords.size(tokens)
        Button {
          onPick(context)
        } label: {
          HStack(spacing: 5) {
            if isOn { Image(systemName: "checkmark").font(.nod(size: 10, weight: .semibold)) }
            Text(context.title).font(.nod(size: 12.5, weight: isOn ? .semibold : .regular))
            Text(size).font(.nod(size: 12))
              .foregroundStyle(
                !isEnabled ? NodStyle.muted : isOn ? NodStyle.body : NodStyle.secondary)
          }
          .fixedSize()
          .foregroundStyle(
            isEnabled ? NodStyle.ink : isOn ? NodStyle.secondary : NodStyle.muted
          )
          .padding(.horizontal, isNarrow ? 8 : 11)
          .frame(minHeight: 28)
        }
        .buttonStyle(NodPickerFill.segment(isOn: isOn, isEnabled: isEnabled, hasRing: hasRing))
        .accessibilityLabel("\(context.title) context, \(size)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
      }
    }
    .disabled(!isEnabled)
    .padding(3)
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceGround))
    .fixedSize()
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Context")
  }
}
