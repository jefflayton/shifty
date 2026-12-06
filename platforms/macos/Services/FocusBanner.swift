import AppKit
import SwiftUI

/// The focus's questions, in a small panel at the top right of the screen
/// that floats without taking focus: after a meeting, whether to go back to
/// the focus; away from it longer than a detour, whether you've switched.
/// Auto-switch's banner has the top center.
@MainActor
final class FocusBanner {
  private let model: FocusModel
  private var panel: NSPanel?
  /// The banner's size, as last laid out.
  private var size: CGSize?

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

  /// Top right of the screen you're on, just under the menu bar.
  private func place(_ panel: NSPanel) {
    let mouse = NSEvent.mouseLocation
    guard
      let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    else { return }
    let size = self.size ?? panel.contentView?.fittingSize ?? panel.frame.size
    let visible = screen.visibleFrame
    panel.setFrame(
      NSRect(
        x: visible.maxX - size.width - 10, y: visible.maxY - size.height - 10,
        width: size.width, height: size.height), display: true)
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
