import AppKit
import SwiftUI

/// Settings, in a window of their own with toolbar tabs, like any Mac app's.
/// Settings… in the menu bar panel and Shifty → Settings… (⌘,) open it,
/// with the timesheet when there's a store.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
  private let preferences: Preferences
  private let loginItem: LoginItem
  /// The menu bar's shift, for adding a scheduled break to it today.
  private let shift: ShiftModel?
  private var window: NSWindow?

  init(preferences: Preferences, loginItem: LoginItem, shift: ShiftModel?) {
    self.preferences = preferences
    self.loginItem = loginItem
    self.shift = shift
  }

  func show() {
    preferences.pull()
    // Login items can also be changed in System Settings.
    loginItem.refresh()
    let window = self.window ?? makeWindow()
    self.window = window
    AppWindows.present(window)
  }

  private func makeWindow() -> NSWindow {
    let tabs = SettingsTabsController()
    tabs.tabStyle = .toolbar
    // Breaks have a page of their own in the main window, which needs the
    // store; without it they stay here.
    for tab in SettingsTab.allCases where tab != .breaks || !preferences.hasStore {
      let host = NSHostingController(
        rootView: SettingsPane(
          tab: tab, preferences: preferences, loginItem: loginItem, shift: shift))
      // Every pane fills the window, which you can make bigger.
      host.sizingOptions = .minSize
      // Becomes the window's title while its tab is picked.
      host.title = tab.title
      let item = NSTabViewItem(viewController: host)
      item.label = tab.title
      item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
      tabs.addTabViewItem(item)
    }

    let window = NSWindow(contentViewController: tabs)
    window.styleMask = [.titled, .closable, .resizable]
    window.toolbarStyle = .preference
    // Open on the desktop you're on, where the timesheet is (see
    // AppDelegate.showSettings), not the one it was last on.
    window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.contentMinSize = SettingsPane.size
    window.setContentSize(SettingsPane.size)
    window.center()
    // A size you drag it to is kept.
    window.setFrameAutosaveName("SettingsWindow")
    return window
  }

  func windowWillClose(_ notification: Notification) {
    AppWindows.didClose(window)
  }
}

/// Settings tabs that switch at once, without NSTabViewController's
/// transition. Every pane fills the window, so it keeps its size.
final class SettingsTabsController: NSTabViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    transitionOptions = []
  }
}

