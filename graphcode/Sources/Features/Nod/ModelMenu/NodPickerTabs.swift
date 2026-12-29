import GraphcodeKit
import SwiftUI

/// Favorites, the providers and the plus. The names go when they do not all fit.
struct NodPickerTabs: View {
  let model: NodPickerModel
  let isNarrow: Bool

  private var picker: NodModelPicker { model.picker }

  var body: some View {
    HStack(spacing: 3) {
      if isNarrow {
        crowded
      } else {
        ViewThatFits(in: .horizontal) {
          tabs(names: true)
          crowded
        }
      }
      Spacer(minLength: 0)
      tab(.connect) { _ in
        Image(systemName: "plus").font(.nod(size: 14)).frame(width: 32, height: 32)
      }
    }
    .padding(.horizontal, 7)
    .frame(height: 45)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Providers")
  }

  private var crowded: some View {
    ViewThatFits(in: .horizontal) {
      tabs(names: false)
      ScrollViewReader { proxy in
        ScrollView(.horizontal, showsIndicators: false) { tabs(names: false) }
          .onAppear { proxy.scrollTo(picker.tab) }
          .onChange(of: picker.tab) { _, tab in proxy.scrollTo(tab) }
      }
    }
  }

  private func tabs(names: Bool) -> some View {
    HStack(spacing: 3) {
      tab(.favorites) { isOpen in
        Image(systemName: isOpen ? "star.fill" : "star").font(.nod(size: 13))
          .frame(width: 32, height: 32)
      }
      ForEach(picker.facts.offers) { offer in
        tab(.provider(offer.engine)) { isOpen in
          provider(offer.engine, showsName: names || isOpen, isOpen: isOpen)
        }
      }
    }
  }

  private func tab<Label: View>(
    _ tab: NodModelPicker.Tab, @ViewBuilder _ label: (Bool) -> Label
  ) -> some View {
    let isOpen = !picker.isSearching && picker.tab == tab
    let words = NodPickerWords.tab(tab, in: picker)
    return Button {
      model.open(tab)
    } label: {
      label(isOpen).foregroundStyle(isOpen ? NodStyle.ink : NodStyle.secondary)
    }
    .buttonStyle(
      NodPickerFill(
        normal: isOpen ? NodTokens.Palette.lineStrong : .clear,
        hover: isOpen ? NodTokens.Palette.lineStrong : NodTokens.Palette.surfaceControl,
        radius: 8, hasRing: model.stop == .tab(tab))
    )
    .id(tab)
    .help(words)
    .accessibilityLabel(words)
    .accessibilityAddTraits(isOpen ? .isSelected : [])
  }

  @ViewBuilder
  private func provider(_ engine: NodEngine, showsName: Bool, isOpen: Bool) -> some View {
    let sign = picker.sign(of: engine)
    if showsName {
      HStack(spacing: 6) {
        NodProviderLogo(engine: engine)
        Text(engine.tabName).font(.nod(size: 12.5, weight: isOpen ? .semibold : .regular))
        if let sign { NodPickerSign(sign: sign).padding(.leading, -1) }
      }
      .fixedSize()
      .padding(.horizontal, 9)
      .frame(height: 32)
    } else {
      NodProviderLogo(engine: engine)
        .frame(width: 32, height: 32)
        .overlay(alignment: .bottomTrailing) {
          if let sign {
            NodPickerSign(sign: sign)
              .padding(2)
              .background(Circle().fill(NodTokens.Palette.surfaceMenu))
              .offset(x: 2, y: 2)
          }
        }
    }
  }
}

/// Each has its own shape, so none depends on its color.
struct NodPickerSign: View {
  let sign: NodModelPicker.Sign

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 8, weight: .heavy))
      .foregroundStyle(
        sign == .attention ? NodTokens.Palette.attentionOnFill : NodStyle.ink
      )
      .frame(width: 14, height: 14)
      .background(
        Circle().fill(
          sign == .attention ? NodStyle.attention : NodTokens.Palette.lineStrong)
      )
      .accessibilityHidden(true)
  }

  private var symbol: String {
    switch sign {
    case .plus: return "plus"
    case .attention: return "exclamationmark"
    case .cross: return "xmark"
    }
  }
}
