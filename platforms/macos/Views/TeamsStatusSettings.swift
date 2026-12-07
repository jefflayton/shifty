import SwiftUI

/// Settings > Breaks > Teams Status: whether a break sets your Teams
/// status, which one, and how.
struct TeamsStatusSettings: View {
  @Bindable var preferences: Preferences
  @AppStorage(GraphPresence.accountKey) private var account: String?
  @AppStorage(TeamsStatusController.problemKey) private var problem: String?
  @State private var signingIn = false
  @State private var signInError: String?

  private var on: Bool { preferences.teamsStatus }

  var body: some View {
    Section {
      Toggle("Set your Teams status during breaks", isOn: $preferences.teamsStatus)
      Picker("Status", selection: $preferences.teamsBreakStatus) {
        ForEach(TeamsBreakStatus.allCases) { Text($0.label).tag($0) }
      }
      .disabled(!on)
      Picker("Set it with", selection: $preferences.teamsStatusMethod) {
        ForEach(TeamsStatusMethod.allCases) { Text($0.label).tag($0) }
      }
      .disabled(!on)

      switch preferences.teamsStatusMethod {
      case .teamsApp: accessRow
      case .microsoft365: microsoft365
      }

      if on, let problem {
        Label(problem, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    } header: {
      Text("Teams Status")
    } footer: {
      Text(footer)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var accessRow: some View {
    TimelineView(.periodic(from: .now, by: 2)) { _ in
      LabeledContent("Use Teams") {
        if FocusWatcher.canReadWindows {
          Label("Allowed", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
        } else {
          Button("Allow…") { FocusWatcher.askToReadWindows() }
        }
      }
    }
    .disabled(!on)
  }

  @ViewBuilder private var microsoft365: some View {
    TextField(
      "App (client) ID", text: $preferences.graphClientID,
      prompt: Text("00000000-0000-0000-0000-000000000000"))
      .disabled(!on || account != nil)
    TextField("Tenant", text: $preferences.graphTenant, prompt: Text("contoso.com"))
      .disabled(!on || account != nil)
    LabeledContent("Microsoft 365") {
      if let account {
        HStack {
          Text(account).foregroundStyle(.secondary)
          Button("Sign Out") {
            GraphPresence.shared.signOut()
          }
        }
      } else {
        Button(signingIn ? "Signing In…" : "Sign In…") { signIn() }
          .disabled(!on || signingIn || preferences.graphClientID.isEmpty)
      }
    }
    if let signInError {
      Label(signInError, systemImage: "exclamationmark.triangle")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func signIn() {
    signingIn = true
    signInError = nil
    Task {
      defer { signingIn = false }
      do {
        try await GraphPresence.shared.signIn(
          clientID: preferences.graphClientID, tenant: preferences.graphTenant)
      } catch GraphPresence.Failure.cancelled {
        // Closing the sheet isn't a problem.
      } catch {
        signInError = error.localizedDescription
      }
    }
  }

  private var footer: String {
    let common =
      "When a break starts, from the menu bar or a planned one, Shifty sets your Teams status; when it ends or you clock out, it puts it back. Out of Office isn't a status: Teams shows it from Outlook's automatic replies, which email whoever writes to you."
    switch preferences.teamsStatusMethod {
    case .teamsApp:
      return common
        + "\n\nThe Teams app way types Teams' own command, like /away, into its search box, then goes back to what you were in. Teams has to be open, and it comes forward for a moment. Shifty only types while the search box has focus. It puts you back with /available, which keeps you Available until you change it."
    case .microsoft365:
      return common
        + "\n\nThe Microsoft 365 way sets it quietly and puts Teams back on automatic. Shifty has no app of its own with Microsoft, so register one in Microsoft Entra (App registrations): a Mobile and desktop redirect URI of \(GraphAuth.redirect) and the delegated Microsoft Graph permission Presence.ReadWrite. Your organization may have to approve it. A status Shifty sets ends by itself after 4 hours."
    }
  }
}
