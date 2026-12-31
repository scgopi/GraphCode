import ComposableArchitecture
import Foundation

/// A file that is open as a page ends with whatever showed it: another file, its tab, its loop.
struct SideFilePageEnd<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    let live = state.openLoop?.sideFiles?.page?.livePage
    let effect = base.reduce(into: &state, action: action)
    if let live, live != state.openLoop?.sideFiles?.page?.livePage {
      @Dependency(\.sideBrowserClient) var sideBrowserClient
      sideBrowserClient.retire([live])
    }
    return effect
  }
}
