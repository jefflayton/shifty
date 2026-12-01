import EventKit
import Foundation

/// Reads the Calendar event going on when a Teams call begins, to name the
/// meeting by it. Needs Calendar access, asked for when you turn on
/// Settings > Auto-Switch > Name meetings from Calendar. Only reads: it
/// never changes an event. Sees the calendars macOS Calendar has, so a work
/// calendar has to be added there (System Settings > Internet Accounts).
@MainActor
final class CalendarLookup {
  static let shared = CalendarLookup()
  private let store = EKEventStore()

  /// Whether Shifty may read events.
  nonisolated static var canRead: Bool {
    EKEventStore.authorizationStatus(for: .event) == .fullAccess
  }

  /// Whether macOS will still ask, rather than having been told no.
  nonisolated static var canAsk: Bool {
    EKEventStore.authorizationStatus(for: .event) == .notDetermined
  }

  /// Asks for Calendar access, if macOS hasn't been told yet, then calls
  /// `done` on the main thread with whether Shifty may read events.
  func askToRead(_ done: @escaping @MainActor (Bool) -> Void = { _ in }) {
    guard Self.canAsk else { return done(Self.canRead) }
    store.requestFullAccessToEvents { granted, error in
      if let error { log("calendar access:", error) }
      DispatchQueue.main.async {
        MainActor.assumeIsolated { done(granted) }
      }
    }
  }

  /// The events around `start`, for `Meetings.scheduled`; nil if Shifty
  /// can't read them.
  func events(around start: Date) -> [Meetings.Event]? {
    guard Self.canRead else { return nil }
    let predicate = store.predicateForEvents(
      withStart: start.addingTimeInterval(-12 * 3600),
      end: start.addingTimeInterval(Meetings.early + 60), calendars: nil)
    return store.events(matching: predicate).map { event in
      let declined =
        event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
      let invite = [event.url?.absoluteString, event.location, event.notes]
        .compactMap { $0?.lowercased() }
      return Meetings.Event(
        title: event.title ?? "", start: event.startDate, end: event.endDate,
        allDay: event.isAllDay, declined: declined,
        teams: invite.contains { $0.contains("teams.microsoft.com") || $0.contains("microsoft teams") })
    }
  }
}
