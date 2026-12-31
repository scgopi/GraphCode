import GraphcodeKit
import SwiftUI

/// Favorites, the providers and the plus. Where the names do not fit with less room between
/// them either, the row scrolls.
struct NodPickerTabs: View {
  let model: NodPickerModel

  private var picker: NodModelPicker { model.picker }

  var body: some View {
    HStack(spacing: 3) {
      ViewThatFits(in: .horizontal) {
        tabs(padding: 9)
        tabs(padding: 6)
        ScrollViewReader { proxy in
          ScrollView(.horizontal, showsIndicators: false) { tabs(padding: 6) }
            .onAppear { proxy.scrollTo(picker.tab) }
            .onChange(of: picker.tab) { _, tab in proxy.scrollTo(tab) }
        }
      }
      Spacer(minLength: 0)
      if picker.tabs.contains(.connect) {
        tab(.connect) { _ in
          Image(systemName: "plus").font(.nod(size: 14)).frame(width: 32, height: 32)
        }
      }
    }
    .padding(.horizontal, 7)
    .frame(height: 45)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Providers")
  }

  private func tabs(padding: CGFloat) -> some View {
    HStack(spacing: 3) {
      tab(.favorites) { isOpen in
        Image(systemName: isOpen ? "star.fill" : "star").font(.nod(size: 13))
          .frame(width: 32, height: 32)
      }
      ForEach(picker.facts.offers) { offer in
        tab(.provider(offer.engine)) { isOpen in
          HStack(spacing: 5) {
            Text(offer.engine.tabName)
              .font(.nod(size: 12.5, weight: isOpen ? .semibold : .regular))
            if let sign = picker.sign(of: offer.engine) { NodPickerSign(sign: sign) }
          }
          .fixedSize()
          .padding(.horizontal, padding)
          .frame(height: 32)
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
        normal: isOpen ? NodTokens.Palette.surfaceTinted : .clear,
        hover: isOpen ? NodTokens.Palette.surfaceTinted : NodTokens.Palette.surfaceControl,
        radius: 8, hasRing: model.stop == .tab(tab))
    )
    .id(tab)
    .help(words)
    .accessibilityLabel(words)
    .accessibilityAddTraits(isOpen ? .isSelected : [])
  }
}

extension NodEngine {
  /// Where there is little room.
  var tabName: String { self == .copilotSDK ? "Copilot" : title }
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
