import ComposableArchitecture
import SwiftUI

/// Opens the window that hands a project over to its host, for views below the app's own store.
struct HandoverAccess {
  var store: StoreOf<AppFeature>?

  /// `nil` when the project cannot be handed over now.
  @MainActor
  func open(_ path: String) -> (() -> Void)? {
    guard let store, store.state.mayHandOver(path) else { return nil }
    return { store.send(.handover(.handOverTapped(path))) }
  }
}

private struct HandoverAccessKey: EnvironmentKey {
  static let defaultValue = HandoverAccess()
}

extension EnvironmentValues {
  var handoverAccess: HandoverAccess {
    get { self[HandoverAccessKey.self] }
    set { self[HandoverAccessKey.self] = newValue }
  }
}

/// The new-loop form is a sheet, over which only its own content can show another one.
struct HandoverSheetInForm: ViewModifier {
  @Environment(\.handoverAccess) private var handover

  func body(content: Content) -> some View {
    if let store = handover.store {
      content.modifier(HandoverSheetHost(store: store, isInForm: true))
    } else {
      content
    }
  }
}
