import AppKit
import SwiftUI

/// The main window: the timesheet, meetings, breaks, projects, and focus, picked
/// in a sidebar.
/// Shifty lives in the menu bar; while this is open it's also a regular app
/// with a Dock icon and menus (see `AppWindows`). It needs the store;
/// settings have their own window.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
  private let timesheet: TimesheetModel
  private let projects: ProjectsModel
  private let oneOffs: OneOffBreaksModel
  private let preferences: Preferences
  private let shift: ShiftModel?
  private let autoSwitch: AutoSwitchModel?
  private let focus: FocusModel?
  private let navigation = MainNavigation()
  private var window: NSWindow?
  /// The window's undo: timesheet changes, and typing in its fields.
  private let undoManager = UndoManager()

  init(
    store: ShiftStore, preferences: Preferences, shift: ShiftModel? = nil,
    autoSwitch: AutoSwitchModel? = nil, focus: FocusModel? = nil
  ) {
    timesheet = TimesheetModel(store: store, preferences: preferences)
    projects = ProjectsModel(store: store)
    oneOffs = OneOffBreaksModel(store: store)
    self.preferences = preferences
    self.shift = shift
    self.autoSwitch = autoSwitch
    self.focus = focus
    super.init()
    timesheet.undoManager = undoManager
    // A one-off break for today goes on the shift straight away: the
    // timesheet and the menu bar read it.
    oneOffs.didChange = { [weak self] in
      self?.timesheet.reload()
      self?.timesheet.didChange?()
    }
  }

  /// Called after the timesheet writes, e.g. moving a clock in.
  var didChange: (() -> Void)? {
    get { timesheet.didChange }
    set { timesheet.didChange = newValue }
  }

  var isVisible: Bool { window?.isVisible ?? false }

  /// Shows the window, on `screen` if given.
  func show(_ screen: MainScreen? = nil) {
    if let screen { navigation.screen = screen }
    let window = self.window ?? makeWindow()
    self.window = window
    reload()
    AppWindows.present(window)
  }

  /// Runs `body` once the window is on the desktop you're looking at: at
  /// once if it's there, or after macOS switches to it. If no switch comes
  /// (the window is closed, say), in a second anyway.
  func onActiveSpace(_ body: @escaping @MainActor () -> Void) {
    guard let window, window.isVisible, !window.isOnActiveSpace else {
      body()
      return
    }
    let once = Once()
    let center = NSWorkspace.shared.notificationCenter
    once.observer = center.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { once.run(body) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      MainActor.assumeIsolated { once.run(body) }
    }
  }

  /// What `onActiveSpace` waits with: runs the first time only.
  @MainActor
  private final class Once {
    var observer: NSObjectProtocol?
    private var done = false

    func run(_ body: @MainActor () -> Void) {
      guard !done else { return }
      done = true
      if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
      observer = nil
      body()
    }
  }

  private func makeWindow() -> NSWindow {
    let size = Self.defaultSize()
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.title = appName
    window.isReleasedWhenClosed = false
    let host = NSHostingController(
      rootView: MainView(
        timesheet: timesheet, projects: projects, oneOffs: oneOffs, preferences: preferences, shift: shift,
        autoSwitch: autoSwitch, focus: focus, navigation: navigation))
    // Let the views' .toolbar and titles fill the window's.
    host.sceneBridgingOptions = [.toolbars, .title]
    // Only hold the window to the content's minimum. By default SwiftUI
    // also sizes it to the content's ideal size, shrinking it.
    host.sizingOptions = [.minSize]
    window.contentViewController = host
    window.toolbarStyle = .unified
    window.delegate = self
    window.setContentSize(size)
    window.center()
    // A new name for the bigger default; a size you set after it is kept.
    window.setFrameAutosaveName("MainWindow.v3")
    return window
  }

  /// Roomy, but within the screen: up to 1440×900, at most 90% of it.
  static func defaultSize(screen: NSScreen? = .main) -> NSSize {
    let visible = screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
    return NSSize(
      width: min(1440, max(940, visible.width * 0.9)),
      height: min(900, max(520, visible.height * 0.9)))
  }

  /// Every screen is cheap to read, so all stay current.
  func reload() {
    timesheet.reload()
    projects.reload()
    oneOffs.reload(week: timesheet.week)
    preferences.pull()
  }

  func windowDidBecomeKey(_ notification: Notification) {
    // Pick up time the popover's breaks stopped, which the store watcher
    // doesn't see (it only notices other processes).
    reload()
  }

  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undoManager }

  func windowWillClose(_ notification: Notification) {
    AppWindows.didClose(window)
  }
}

/// Shifty is a menu bar app until one of its windows opens: then it's a
/// regular app with a Dock icon and menus, until the last one closes.
@MainActor
enum AppWindows {
  /// The window shown last, which stays in front: Settings opens right
  /// after the timesheet, before the timesheet's `claimMenuBar` is done.
  private static weak var front: NSWindow?

  static func present(_ window: NSWindow) {
    let wasAccessory = NSApp.activationPolicy() != .regular
    NSApp.setActivationPolicy(.regular)
    front = window
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
    if wasAccessory { claimMenuBar(window) }
  }

  /// Back to the menu bar alone once no other window is open.
  static func didClose(_ window: NSWindow?) {
    let others = NSApp.windows.contains {
      $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
    }
    if !others { NSApp.setActivationPolicy(.accessory) }
  }

  /// An app that turns regular while it's already active (as it is after a
  /// click in the popover) gets a menu bar that ignores clicks until it's
  /// activated again. So hand activation to the Dock and take it back.
  private static func claimMenuBar(_ window: NSWindow) {
    guard
      let dock = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.apple.dock"
      ).first
    else { return }
    NSApp.yieldActivation(to: dock)
    dock.activate()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
      NSApp.activate(ignoringOtherApps: true)
      (front ?? window).makeKeyAndOrderFront(nil)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        // macOS can keep another app active instead. Keep the window on
        // top anyway: clicking it activates Shifty, menu bar and all.
        if !NSApp.isActive { (front ?? window).orderFrontRegardless() }
      }
    }
  }
}
