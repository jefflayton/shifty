import AppKit
import SwiftUI

/// The focus's questions, in a small panel at the top center of the screen
/// that floats without taking focus: after a meeting, whether to go back to
/// the focus; away from it longer than a detour, whether you've switched.
/// It sits where auto-switch's banner does, or just under it while that's
/// up.
@MainActor
final class FocusBanner {
  private let model: FocusModel
  private var panel: NSPanel?
  /// The banner's size, as last laid out.
  private var size: CGSize?
  /// Auto-switch's banner, while it's on screen, to sit under.
  var above: () -> NSRect? = { nil }

  init(model: FocusModel) {
    self.model = model
  }

  /// Shows or hides the panel for the model's prompt.
  func update() {
    guard model.prompt != nil else {
      panel?.orderOut(nil)
      return
    }
    let panel = self.panel ?? makePanel()
    self.panel = panel
    place(panel)
    panel.orderFrontRegardless()
  }

  /// Places it again, as when auto-switch's banner comes or goes.
  func reposition() {
    guard let panel, panel.isVisible else { return }
    place(panel)
  }

  private func makePanel() -> NSPanel {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 380, height: 64),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovableByWindowBackground = false
    // Kept out of screen shares: it can come up during a call.
    panel.sharingType = .none
    let host = NSHostingView(
      rootView: FocusBannerView(model: model) { [weak self] size in
        guard let self, let panel = self.panel, size != self.size else { return }
        self.size = size
        self.place(panel)
      })
    host.sizingOptions = []
    panel.contentView = host
    return panel
  }

  /// Top center of the screen you're on, just under the menu bar, or under
  /// auto-switch's banner while that's up there.
  private func place(_ panel: NSPanel) {
    let mouse = NSEvent.mouseLocation
    guard
      let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    else { return }
    let size = self.size ?? panel.contentView?.fittingSize ?? panel.frame.size
    panel.setFrame(
      Self.frame(size: size, in: screen.visibleFrame, under: above()), display: true)
  }

  /// Centered at the top of `visible`, or 8 points under `other` when it's
  /// on that screen.
  static func frame(size: CGSize, in visible: NSRect, under other: NSRect?) -> NSRect {
    var top = visible.maxY - 10
    if let other, visible.intersects(other) { top = min(top, other.minY - 8) }
    return NSRect(
      x: visible.midX - size.width / 2, y: top - size.height, width: size.width,
      height: size.height)
  }
}

struct FocusBannerView: View {
  let model: FocusModel
  /// Its size whenever it changes, for the panel to fit.
  var resized: (CGSize) -> Void = { _ in }

  var body: some View {
    Group {
      if let prompt = model.prompt {
        HStack(spacing: 12) {
          Image(systemName: prompt.kind == .afterMeeting ? "arrow.uturn.backward" : "scope")
            .font(.title3)
            .foregroundStyle(.tint)
            .frame(width: 30)
          VStack(alignment: .leading, spacing: 1) {
            switch prompt.kind {
            case .afterMeeting:
              Text("Back to \(Text(prompt.focus.note).bold())?")
              Text("The meeting's over")
                .font(.caption)
                .foregroundStyle(.secondary)
            case .drifted:
              Text("Still on \(Text(prompt.focus.note).bold())?")
              Text("Away from it since \(prompt.since.formatted(date: .omitted, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          .lineLimit(1)
          .truncationMode(.middle)
          .frame(maxWidth: 240, alignment: .leading)
          Spacer(minLength: 8)
          switch prompt.kind {
          case .afterMeeting:
            Button("Not Now") { model.keep() }
            Button("Back to It") { model.goBack() }
              .buttonStyle(.borderedProminent)
              .help("Track the focus's project again")
          case .drifted:
            Button("Done") { model.endFromPrompt(.done) }
              .help("You finished it before you went away")
            Button("Switched") { model.endFromPrompt(.switched) }
              .help("You moved on when you went away")
            Button("Still On It") { model.keep() }
              .buttonStyle(.borderedProminent)
              .help("Keep the focus, and stop asking about this time away")
          }
        }
      }
    }
    .controlSize(.regular)
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(.separator))
    .padding(8)
    .fixedSize()
    .onGeometryChange(for: CGSize.self) { $0.size } action: { resized($0) }
  }
}
