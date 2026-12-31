import GraphcodeKit
import SwiftUI

/// The model menu: providers as tabs, their models, the thinking level and what new loops use.
struct NodModelPickerView: View {
  let model: NodPickerModel
  var isNarrow = false
  /// The list gives way first when there is less room.
  var height: CGFloat?

  /// Four rows of the list.
  static let minimumHeight: CGFloat = 390

  static func size(isNarrow: Bool, scale: CGFloat = 1) -> CGSize {
    let size = isNarrow ? CGSize(width: 348, height: 504) : CGSize(width: 480, height: 484)
    return CGSize(width: size.width * scale, height: size.height * scale)
  }

  private var picker: NodModelPicker { model.picker }
  private var size: CGSize {
    Self.size(isNarrow: isNarrow, scale: max(NodTextSize.shared.scale, 1))
  }

  var body: some View {
    VStack(spacing: 0) {
      NodPickerTabs(model: model)
      line
      search
      line
      list.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).clipped()
      levels
      contexts
      if let question = picker.question { tooLong(question) } else { foot }
    }
    .frame(width: size.width, height: height ?? size.height)
    .background(NodTokens.Palette.surfaceMenu)
    .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.card))
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.card)
        .stroke(NodTokens.Palette.lineStrong, lineWidth: 1)
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Model")
    .onAppear { model.sayNote() }
  }

  private var line: some View {
    Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
  }

  // MARK: Search

  private var search: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").font(.nod(size: 13))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 15)
        .accessibilityHidden(true)
      NodPickerSearchField(text: picker.query, onChange: model.search, onKey: model.press)
      if !picker.query.isEmpty {
        Button {
          model.search("")
        } label: {
          Image(systemName: "xmark").font(.nod(size: 11)).foregroundStyle(NodStyle.secondary)
            .frame(width: 20, height: 20)
        }
        .buttonStyle(NodPickerFill(radius: 5))
        .help("Clear the search")
        .accessibilityLabel("Clear the search")
      }
    }
    .padding(.horizontal, 9)
    .frame(height: 32)
    .nodRing(model.stop == .search, radius: 7, isTyping: true)
    .padding(6)
    .frame(height: 43)
  }

  // MARK: The list

  @ViewBuilder
  private var list: some View {
    if picker.isSearching {
      if let message = picker.message {
        NodPickerMessageView(message: message, model: model)
      } else {
        scroll {
          ForEach(picker.sections) { section in
            if let engine = section.engine {
              NodPickerHeading(title: engine.title, detail: NodPickerWords.billed(engine))
            } else if let title = section.title {
              NodPickerHeading(title: title, detail: section.detail)
            }
            rows(section.rows)
          }
        }
      }
    } else {
      switch picker.tab {
      case .favorites: favorites
      case .connect: connect
      case .provider(let engine): provider(engine)
      }
    }
  }

  @ViewBuilder
  private var favorites: some View {
    VStack(spacing: 0) {
      NodPickerHeading(
        title: "Favorites", detail: picker.rows.count > 1 ? "Drag to change the order" : "")
      if let message = picker.message {
        NodPickerMessageView(message: message, model: model).padding(.top, -2)
      } else {
        scroll { NodPickerFavorites(model: model) }
      }
    }
  }

  private func provider(_ engine: NodEngine) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      costLine(engine)
      if picker.offer(of: engine)?.status == .loading { loading(engine) }
      if let message = picker.message {
        NodPickerMessageView(message: message, model: model)
      }
      if let note = NodPickerWords.note(picker.tab, in: picker) { noteLine(note) }
      if !picker.rows.isEmpty {
        if picker.message != nil {
          line.padding(.horizontal, 10)
          Color.clear.frame(height: 6)
        }
        scroll {
          ForEach(picker.sections) { section in
            if let title = section.title {
              NodPickerHeading(title: title, detail: section.detail, inset: 14)
            }
            rows(section.rows)
          }
        }
      }
    }
  }

  private func costLine(_ engine: NodEngine) -> some View {
    let (who, left) = NodPickerWords.costLine(engine, in: picker)
    return VStack(alignment: .leading, spacing: 0) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 14) {
          Text(who).foregroundStyle(NodStyle.body).fixedSize()
          Spacer(minLength: 0)
          Text(left ?? "").fixedSize()
        }
        VStack(alignment: .leading, spacing: 0) {
          Text(who).foregroundStyle(NodStyle.body).frame(minHeight: 18)
          Text(left ?? "").frame(minHeight: 18)
        }
      }
      .frame(minHeight: 18)
      .accessibilityElement(children: .combine)
      if !model.links.isEmpty {
        HStack(spacing: 14) {
          ForEach(Array(model.links.enumerated()), id: \.offset) { index, link in
            NodPickerLink(
              title: link.title, opensPage: link.page != nil, hasRing: model.stop == .link(index)
            ) { model.follow(link) }
          }
        }
        .frame(minHeight: 18)
      }
    }
    .font(.nod(size: 12))
    .foregroundStyle(NodStyle.secondary)
    .padding(EdgeInsets(top: 7, leading: 14, bottom: 5, trailing: 14))
  }

  private func noteLine(_ words: String) -> some View {
    Text(words)
      .font(.nod(size: 12))
      .foregroundStyle(NodStyle.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .padding(EdgeInsets(top: 0, leading: 14, bottom: 7, trailing: 14))
  }

  private func loading(_ engine: NodEngine) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        NodWorkingDot()
        Text("Getting your models from \(engine == .copilotSDK ? "GitHub" : engine.title)")
          .font(.nod(size: 12.5))
          .foregroundStyle(NodStyle.body)
      }
      .frame(height: 30)
      .padding(.leading, 16)
      ForEach([92, 118, 104, 132, 86] as [CGFloat], id: \.self) { width in
        RoundedRectangle(cornerRadius: 5).fill(NodTokens.Palette.surfaceTinted)
          .frame(width: width, height: 9)
          .frame(height: 30)
          .padding(.leading, 36)
          .accessibilityHidden(true)
      }
    }
  }

  private func rows(_ rows: [NodModelPicker.Row]) -> some View {
    ForEach(rows) { row in
      NodPickerRow(row: row, model: model)
    }
    .padding(.horizontal, 6)
  }

  private func scroll<Rows: View>(@ViewBuilder _ content: () -> Rows) -> some View {
    let rows = VStack(alignment: .leading, spacing: 0) { content() }
      .padding(.bottom, picker.question == nil ? 6 : NodPickerRow.height)
      .id("top")
    return ScrollViewReader { proxy in
      ScrollView { rows }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear {
          if let marked = picker.marked { proxy.scrollTo(row(beyond: marked, from: nil)) }
        }
        .onChange(of: picker.marked) { before, marked in
          if let marked { proxy.scrollTo(row(beyond: marked, from: before)) }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
          if picker.question != nil { standOnWholeRow(proxy, height: height) }
        }
    }
    .id(picker.isSearching ? nil : picker.tab)
  }

  /// The question takes room from the list, which then ends just below the marked model.
  private func standOnWholeRow(_ proxy: ScrollViewProxy, height: CGFloat) {
    let rows = picker.rows.map(\.choice)
    guard let here = picker.marked.flatMap(rows.firstIndex(of:)) else { return }
    let fitting = Int(height / (NodPickerRow.height * max(NodTextSize.shared.scale, 1)))
    let first = here - max(fitting, 1) + 1
    if first > 0 {
      proxy.scrollTo(rows[first], anchor: .top)
    } else {
      proxy.scrollTo("top", anchor: .top)
    }
  }

  /// The neighbor in the direction of the step, so that what comes next is in sight.
  private func row(beyond marked: NodModelChoice, from before: NodModelChoice?) -> NodModelChoice {
    let rows = picker.rows.map(\.choice)
    guard let here = rows.firstIndex(of: marked) else { return marked }
    let from = before.flatMap(rows.firstIndex(of:)) ?? here - 1
    return rows[min(max(here + (here - from).signum(), 0), rows.count - 1)]
  }

  // MARK: All providers

  private var connect: some View {
    VStack(spacing: 0) {
      NodPickerHeading(title: "Connect a provider", detail: "")
      ScrollView {
        VStack(spacing: 0) {
          ForEach(Array(zip(picker.facts.offers, model.connectButtons).enumerated()), id: \.offset)
          { index, item in
            HStack(spacing: 12) {
              VStack(alignment: .leading, spacing: 0) {
                Text(item.0.title).font(.nod(size: 13)).foregroundStyle(NodStyle.ink)
                  .frame(minHeight: 18)
                Text(item.0.statusWords).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
                  .frame(minHeight: 18)
              }
              .accessibilityElement(children: .combine)
              Spacer(minLength: 0)
              NodPickerButton(
                title: item.1.title, hasRing: model.stop == .button(index)
              ) { model.perform(item.1.action) }
              .accessibilityLabel("\(item.1.title), \(item.0.title)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .frame(minHeight: 50)
          }
        }
        .padding(.horizontal, 2)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }

  // MARK: The level

  @ViewBuilder
  private var levels: some View {
    switch picker.levels {
    case .unknown: EmptyView()
    case .words(let words):
      levelSection(hint: "", isEnabled: true) {
        Text(words)
          .font(.nod(size: 12.5))
          .foregroundStyle(NodStyle.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 4)
          .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
      }
    case .strip(let levels, let selected, let hint, let isEnabled):
      levelSection(hint: hint, isEnabled: isEnabled) {
        NodPickerLevels(
          levels: levels, selected: selected, isEnabled: isEnabled,
          hasRing: model.stop == .level
        ) { model.pickLevel($0, closes: true) }
      }
    }
  }

  private func levelSection<Content: View>(
    hint: String, isEnabled: Bool, @ViewBuilder _ content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      line
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 10) {
          Text("Thinking level").font(.nod(size: 12, weight: .semibold))
            .foregroundStyle(isEnabled ? NodStyle.body : NodStyle.secondary)
            .accessibilityAddTraits(.isHeader)
          Spacer(minLength: 0)
          Text(hint).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary).lineLimit(1)
        }
        .frame(minHeight: 18)
        .padding(.horizontal, 4)
        content()
      }
      .padding(EdgeInsets(top: 9, leading: 10, bottom: 10, trailing: 10))
    }
  }
}

extension NodModelPickerView {
  // MARK: How much it holds

  @ViewBuilder
  private var contexts: some View {
    switch picker.contexts {
    case .none: EmptyView()
    case .one(let size):
      contextSection(NodPickerWords.oneSize, isEnabled: true) {
        if let size {
          Text(NodPickerWords.size(size)).font(.nod(size: 12.5)).foregroundStyle(NodStyle.body)
            .padding(.trailing, 4)
        }
      }
    case .strip(let engine, let sizes, let selected, let isEnabled):
      let note = selected.map {
        NodPickerWords.context(
          $0, on: engine,
          longCostsMore: model.picker.longCostsMore(
            model.picker.marked ?? model.picker.facts.inUse),
          isNarrow: isNarrow)
      }
      contextSection(note ?? "", isEnabled: isEnabled) {
        NodPickerContexts(
          sizes: sizes, selected: selected, isEnabled: isEnabled, isNarrow: isNarrow,
          hasRing: model.stop == .context
        ) { model.pickContext($0, closes: true) }
      }
    }
  }

  private func contextSection<Content: View>(
    _ note: String, isEnabled: Bool, @ViewBuilder _ content: () -> Content
  ) -> some View {
    VStack(spacing: 0) {
      if picker.levels == .unknown { line.padding(.bottom, 10) }
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 0) {
          Text("Context").font(.nod(size: 12, weight: .semibold))
            .foregroundStyle(isEnabled ? NodStyle.body : NodStyle.secondary)
            .frame(minHeight: 17)
            .accessibilityAddTraits(.isHeader)
          if !note.isEmpty {
            Text(note).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary).lineLimit(1)
              .frame(minHeight: 17)
          }
        }
        .padding(.leading, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        content()
      }
      .frame(minHeight: 34)
      .padding(EdgeInsets(top: 0, leading: 10, bottom: 10, trailing: 10))
    }
  }

  private func tooLong(_ question: NodModelPicker.Question) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      line
      VStack(alignment: .leading, spacing: 0) {
        Text(question.title).font(.nod(size: 13, weight: .semibold)).foregroundStyle(NodStyle.ink)
          .fixedSize(horizontal: false, vertical: true)
          .frame(minHeight: 19)
          .accessibilityAddTraits(.isHeader)
        Text(question.text).font(.nod(size: 12.5)).foregroundStyle(NodStyle.body)
          .lineSpacing(3)
          .fixedSize(horizontal: false, vertical: true)
          .frame(minHeight: 18)
          .padding(.top, 3)
        HStack(spacing: 8) {
          NodPickerButton(
            title: question.yes, isMain: true, hasRing: model.stop == .answer(isYes: true)
          ) { model.answer(isYes: true) }
          NodPickerButton(title: question.keep, hasRing: model.stop == .answer(isYes: false)) {
            model.answer(isYes: false)
          }
        }
        .padding(.top, 10)
      }
      .padding(EdgeInsets(top: 11, leading: 14, bottom: 13, trailing: 14))
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(question.title)
  }

  // MARK: The foot

  @ViewBuilder
  private var foot: some View {
    let foot = picker.foot
    if foot != NodModelPicker.Foot() {
      VStack(alignment: .leading, spacing: 0) {
        line
        VStack(alignment: .leading, spacing: 8) {
          if let words = foot.line { footLine(foot, words) }
          if let newLoops = foot.newLoops { newLoopsLine(newLoops) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
      }
    }
  }

  private func footLine(_ foot: NodModelPicker.Foot, _ words: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      if let icon = foot.icon {
        Image(systemName: icon == .chat ? "bubble.left" : "clock")
          .font(.nod(size: icon == .chat ? 11.5 : 12))
          .frame(width: 14, height: 18)
          .accessibilityHidden(true)
      }
      VStack(alignment: .leading, spacing: 8) {
        Text(words)
          .font(.nod(size: foot.icon == nil ? 12 : 12.5))
          .foregroundStyle(
            foot.newLoops == nil && foot.detail == nil ? NodStyle.body : NodStyle.ink
          )
          .fixedSize(horizontal: false, vertical: true)
          .frame(minHeight: 18)
        if let detail = foot.detail {
          Text(detail).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 18)
        }
      }
    }
    .padding(.horizontal, 2)
    .padding(.vertical, foot.newLoops == nil ? 2 : 0)
  }

  private func newLoopsLine(_ newLoops: NodModelPicker.Foot.NewLoops) -> some View {
    HStack(spacing: 10) {
      if newLoops.isDone {
        HStack(spacing: 6) {
          Image(systemName: "checkmark").font(.nod(size: 11, weight: .semibold)).frame(width: 14)
          Text(newLoops.title).font(.nod(size: 12.5, weight: .medium))
        }
        .foregroundStyle(NodStyle.ink)
        .fixedSize()
        .frame(minHeight: 28)
      } else {
        NodPickerButton(title: newLoops.title, hasRing: model.stop == .newLoops) {
          model.useForNewLoops()
        }
      }
      ViewThatFits(in: .horizontal) {
        let detail = isNarrow && !newLoops.isDone ? newLoops.shortDetail : newLoops.detail
        Text(detail).lineLimit(1)
        Text(isNarrow ? detail : newLoops.tightDetail ?? detail)
          .fixedSize(horizontal: false, vertical: true)
      }
      .font(.nod(size: 12))
      .foregroundStyle(NodStyle.secondary)
    }
  }
}
