import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI

@main
struct GraphcodeApp: App {
  static let store = Store(initialState: AppFeature.State()) {
    AppFeature()
  }

  /// The app and the daemon can each start first, so both prepare the support directory.
  /// It migrates at most once and is safe to call repeatedly — see `SupportDirectory`.
  /// Doing it here rather than in `AppFeature.task` matters: `TerminalLayoutStore`'s
  /// `liveValue` resolves its directory the first time a dependency is read, which can
  /// happen before any reducer runs.
  init() {
    // Launched from a terminal that is itself inside a `zmx` session — `open` from a
    // graphcode loop's own shell, say — the app inherits that session's `ZMX_SESSION`.
    // Every terminal surface then inherits it in turn, and `zmx attach` reads it as
    // "you are already inside a session": instead of attaching, it tries to *switch*
    // the inherited session, and every pane in the app dies with `session "…" does not
    // exist`. The app is never meaningfully inside a session, however it was launched,
    // so the variable is scrubbed before anything can pass it on.
    unsetenv("ZMX_SESSION")
    AgentEnvironment.scrubInheritedAgentIdentity()
    SupportDirectory.prepare()
    AppFeature.start(Self.store, settings: .shared) {
      // From the cached ramp, so a fresh install need not wait on the network fetch. Not as a
      // test host: the suite shares ~/.graphcode with whatever Nod this Mac has installed, and
      // its hosting assertions must not depend on that.
      if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
        FeatureRamps.publishNodFlag(enabled: FeatureRamps.isEnabled(.nod))
        FeatureRamps.publishNodEngineFlags()
        NodRuntimeLocator.installAvailability()
        if NodRuntimeLocator.binaryURL() != nil { NodLoginVariables.shared.renew() }
        NodRuntimeLocator.loadModelLists()
        NodModelDiscovery.refresh()
      }
    }
    let nodCards = NodLiveCardState()
    NodCardWiring.provider = nodCards
    NodCardWiring.answerer = nodCards
    // Records this instance as the one holding this workspace, so opening the same
    // workspace again raises this window instead of starting a second app over one set
    // of graphs and `zmx` session names. Released on the way out; a crash leaves a pid
    // nothing is running under, which reads the same as no claim at all.
    WorkspaceLock.claim()
    NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { _ in
      DaemonBootstrap.replacement.waitUntilFinished()
      WorkspaceLock.release()
    }
    // A packaged app carries `graphcoded` and `zmx` inside it, so dragging it to
    // /Applications is the whole installation — this is what puts them in place and starts
    // the daemon. No-op for a build run from Xcode, which has no bundled helpers, so a
    // developer's own `make daemon-install` setup is left alone. The helpers are in place
    // when it returns; the daemon is replaced beside the window, which connects after that.
    //
    // A failure is said to the human's face. Discarding it was how a machine whose
    // helper install went wrong presented as "the app is corrupted": no daemon, no
    // sessions, and not one word about why. The alert is deferred to the next runloop
    // turn because `NSAlert` needs the app to have finished launching.
    if case .failed(let reason) = DaemonBootstrap.installIfNeeded() {
      DispatchQueue.main.async {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "GraphCode couldn't install its background helpers"
        alert.informativeText =
          "\(reason)\n\nLoops can't run until this succeeds. Relaunching the app retries; "
          + "details are in ~/.graphcode/bootstrap.err.log."
        alert.runModal()
      }
    }
  }

  var body: some Scene {
    WindowGroup {
      AppView(store: Self.store)
    }
    // No titlebar: it only ever said "graphcode", which the Dock, the menu bar and the
    // app icon all already say, and it cost a strip of height across the full window
    // width — real estate the canvas and the terminal workspaces both want. The toolbar
    // items survive (they move inline above the sidebar and the detail pane), and with
    // the sidebar collapsed AppKit still reserves room for the window controls rather
    // than letting them land on content.
    .windowStyle(.hiddenTitleBar)
    // Reopens the first-launch terminology primer — its whole audience is someone who
    // dismissed it before the words had anything on screen to stick to. In Help rather
    // than the sidebar toolbar, where a second item overflowed the column into a » menu.
    .commands {
      if RemoteDaemons.isServing {
        CommandGroup(replacing: .appInfo) {
          Button("About GraphCode") {
            NSApp.orderFrontStandardAboutPanel(options: AboutPanel.options(note: AboutPanel.note()))
          }
        }
      }
      // Right under About, where every Mac app that can update itself puts it.
      CommandGroup(after: .appInfo) {
        Button("Check for Updates…") {
          Self.store.send(.checkForUpdatesTapped)
        }
        // Disabled outside the default workspace, the only one that updates the app —
        // see `AppFeature.WorkspacesState.managesUpdates`.
        .disabled(
          !Self.store.workspaces.managesUpdates || Self.store.isCheckingForUpdates
            || Self.store.updateInstallProgress != nil)
      }
      // Replacing rather than appending: the default "GraphCode Help" item asks AppKit
      // for a help book the app doesn't bundle, so it only ever showed "Help isn't
      // available". The docs site is the help, and ⌘? goes there instead.
      CommandGroup(replacing: .help) {
        Link("GraphCode Help", destination: URL(string: "https://graphcode.app")!)
          .keyboardShortcut("?", modifiers: .command)
        Link(
          "Keyboard Shortcuts",
          destination: URL(string: "https://graphcode.app/shortcuts")!)
        Button("GraphCode Basics") {
          Self.store.send(.onboardingRequested)
        }
        Divider()
        Link(
          "Report an Issue…",
          destination: URL(string: "https://github.com/scgopi/GraphCode/issues/new")!)
      }
      // The Loop and Terminal menus. Every shortcut in them already worked as an
      // invisible zero-size button; a menu item is the half that tells anyone so.
      GraphcodeCommands(store: Self.store)
    }

    // ⌘, — the native home for the handful of things that were hardcoded until someone
    // reasonably wanted them different. See `SettingsView`.
    Settings {
      SettingsView()
    }
    // Settings scenes default to `.contentSize`, which pins the window to its content
    // and leaves it un-resizable. Min-size keeps the form's own minimum as the floor
    // while letting anyone drag it larger.
    .windowResizability(.contentMinSize)
  }
}
