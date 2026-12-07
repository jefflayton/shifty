import Foundation
import Observation

/// What the menu bar item shows beside its icon.
enum MenuBarDisplay: String, CaseIterable, Identifiable {
  case iconOnly
  case clockOut
  /// The clock-out time until you pass it, then how far over you are.
  case clockOutThenOver
  case timeLeft
  case untilBreak

  var id: Self { self }

  var label: String {
    switch self {
    case .iconOnly: "Icon Only"
    case .clockOut: "Clock-Out Time"
    case .clockOutThenOver: "Clock-Out Time, Then Time Over"
    case .timeLeft: "Time Left"
    case .untilBreak: "Time Until Break"
    }
  }

  /// The text beside the icon, or nil for none. `nextBreak` is when the next
  /// break starts, or the one you're on ends; without one, time until break
  /// shows the time left. Past clock out, a shift you're clocked in to counts
  /// up ("+25m"), except plain clock-out time, which stays; a draft shows
  /// nothing.
  func title(clockOut: Date, now: Date, nextBreak: Date? = nil, isClockedIn: Bool = false)
    -> String?
  {
    guard clockOut > now else {
      guard isClockedIn else { return nil }
      switch self {
      case .iconOnly: return nil
      case .clockOut: return clockOut.formatted(date: .omitted, time: .shortened)
      case .clockOutThenOver, .timeLeft, .untilBreak:
        return "+" + Self.compact(now.timeIntervalSince(clockOut))
      }
    }
    switch self {
    case .iconOnly:
      return nil
    case .clockOut, .clockOutThenOver:
      return clockOut.formatted(date: .omitted, time: .shortened)
    case .timeLeft:
      return Self.compact(clockOut.timeIntervalSince(now))
    case .untilBreak:
      let next = nextBreak.flatMap { $0 > now ? $0 : nil } ?? clockOut
      return Self.compact(next.timeIntervalSince(now))
    }
  }

  /// The menu bar's text with the focus shown: the focus first, cut to
  /// `limit` characters, then `time` if there is one ("Billing export ·
  /// 5:00 PM"). Just `time` with no focus.
  static func withFocus(_ focus: String?, time: String?, limit: Int = focusLimit) -> String? {
    guard let focus = focus?.trimmingCharacters(in: .whitespacesAndNewlines), !focus.isEmpty
    else { return time }
    let short =
      focus.count > limit
      ? focus.prefix(max(1, limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : focus
    guard let time else { return short }
    return "\(short) · \(time)"
  }

  /// How much of the focus the menu bar shows, so it keeps its room.
  static let focusLimit = 24

  /// "2h 15m", "45m". Rounds up, and never reads "0m", before clock out or
  /// past it.
  static func compact(_ seconds: TimeInterval) -> String {
    let minutes = max(1, Int((seconds / 60).rounded(.up)))
    let (h, m) = (minutes / 60, minutes % 60)
    return h == 0 ? "\(m)m" : "\(h)h \(m)m"
  }
}

/// App settings, as opposed to the shift itself.
@Observable final class Preferences {
  var menuBarDisplay: MenuBarDisplay {
    didSet { defaults.set(menuBarDisplay.rawValue, forKey: Self.menuBarDisplayKey) }
  }

  /// Where you clock out, like a timeclock page. Alarms show a button that
  /// opens it. Shared through the store, so the TUI and CLI can use it too.
  var clockOutLink: URL? {
    didSet {
      if let store {
        do {
          try store.setSetting(Self.clockOutLinkSetting, clockOutLink?.absoluteString)
        } catch {
          log("save clock-out link:", error)
        }
      } else {
        defaults.set(clockOutLink?.absoluteString, forKey: Self.clockOutLinkKey)
      }
    }
  }

  /// Where you clock in, if it isn't the clock-out link. Shared through the
  /// store like that one.
  var separateClockInLink: URL? {
    didSet { if !loading { save(Self.clockInLinkSetting, separateClockInLink?.absoluteString) } }
  }

  /// What Clock In in the menu bar opens: its own link, else the clock-out
  /// link.
  var clockInLink: URL? { separateClockInLink ?? clockOutLink }

  /// Whether Clock In and Clock Out in the menu bar open the link too. Kept
  /// on this Mac.
  var clockLinkMode: ClockLinkMode {
    didSet { defaults.set(clockLinkMode.rawValue, forKey: Self.clockLinkModeKey) }
  }

  /// What to do with the link after `event` in the menu bar.
  func clockLinkAction(for event: ClockEvent) -> ClockLinkAction {
    event.isLunch
      ? lunchLinkAction(clockingIn: event.clockingIn)
      : clockLinkAction(clockingIn: event.clockingIn)
  }

  /// What to do with the link after starting (clocking out for) or ending
  /// (clocking back in from) lunch in the menu bar: as for clocking in or
  /// out, if lunch is on and offers the clock links.
  func lunchLinkAction(clockingIn: Bool) -> ClockLinkAction {
    guard lunch.active?.clockLink == true else { return .none }
    return clockLinkAction(clockingIn: clockingIn)
  }

  /// What to do with the link after clocking in or out from the menu bar.
  func clockLinkAction(clockingIn: Bool) -> ClockLinkAction {
    guard let link = clockingIn ? clockInLink : clockOutLink else { return .none }
    switch clockLinkMode {
    case .ask: return .ask(link)
    case .always: return .open(link)
    case .never: return .none
    }
  }

  /// The days you work, as ISO weekdays (1 is Monday, 7 Sunday). The
  /// timesheet hides the others unless there's time on them.
  var workDays: Set<Int> {
    didSet { save(Self.workDaysSetting, Self.format(workDays)) }
  }

  /// Hours to work each week, or nil for no goal. The menu bar and the
  /// timesheet show the week against it. Shared through the store, like
  /// `shifty goal`.
  var weeklyGoal: TimeInterval? {
    didSet {
      if weeklyGoal != oldValue && !loading { save(Self.weeklyGoalSetting, Self.format(goal: weeklyGoal)) }
    }
  }

  /// Time away from the focus shorter than this is a detour; longer is
  /// off focus. Shared through the store, like `shifty focus detour`.
  var focusDetour: TimeInterval {
    didSet {
      if focusDetour != oldValue && !loading {
        save(Self.focusDetourSetting, Self.format(detour: focusDetour))
      }
    }
  }

  /// Whether to ask, once you've been away from the focus longer than a
  /// detour, whether you've switched.
  var focusNudge: Bool {
    didSet { defaults.set(focusNudge, forKey: Self.focusNudgeKey) }
  }

  /// Whether to offer to go back to the focus when a meeting ends.
  var focusBackAfterMeeting: Bool {
    didSet { defaults.set(focusBackAfterMeeting, forKey: Self.focusBackKey) }
  }

  /// Whether the menu bar shows the focus, before its time. Kept on this
  /// Mac.
  var menuBarFocus: Bool {
    didSet { defaults.set(menuBarFocus, forKey: Self.menuBarFocusKey) }
  }

  /// When to take lunch. Off until it's turned on. With the store, it's the
  /// window break preset; without, a setting.
  var lunch: LunchRule {
    didSet { if lunch != oldValue && !loading { saveLunch() } }
  }

  /// An SF Symbol for breaks you start from the menu bar, and scheduled ones
  /// with none of their own; nil for the cup. Shared through the store.
  var breakIcon: String? {
    didSet { if breakIcon != oldValue && !loading { save(Self.breakIconSetting, breakIcon) } }
  }

  /// The symbol a break you start yourself shows.
  var breakSymbol: String { BreakIcon.symbol(breakIcon, or: BreakIcon.rest) }

  /// The scheduled break a break on the clock is on its day, if any.
  func scheduledBreak(start: Date, end: Date?, calendar: Calendar = .current) -> ScheduledBreak? {
    scheduledBreaks.first { $0.matches(start: start, end: end, calendar: calendar) }
  }

  /// Breaks at set times on set days, put on each new day's shift. They
  /// need the store.
  var scheduledBreaks: [ScheduledBreak] = [] {
    didSet {
      if scheduledBreaks != oldValue && !loading { saveScheduled(was: oldValue) }
    }
  }

  /// How long Snooze puts off a ringing alarm. Shared through the store, so
  /// it follows the database rather than this Mac.
  var snoozeLength: TimeInterval {
    didSet { save(Self.snoozeSetting, Self.format(snooze: snoozeLength)) }
  }

  /// Whether there's a store to keep scheduled breaks in.
  var hasStore: Bool { store != nil }

  /// Whether the running timer follows the project linked to the repo,
  /// folder, or app you're working in. Kept on this Mac.
  var autoSwitch: Bool {
    didSet { defaults.set(autoSwitch, forKey: Self.autoSwitchKey) }
  }

  /// How long you stay somewhere linked to another project before Shifty
  /// offers to switch, so a quick look elsewhere doesn't.
  var autoSwitchDelay: TimeInterval {
    didSet { defaults.set(autoSwitchDelay, forKey: Self.autoSwitchDelayKey) }
  }

  /// How long the offer counts down before it switches.
  var autoSwitchCountdown: TimeInterval {
    didSet { defaults.set(autoSwitchCountdown, forKey: Self.autoSwitchCountdownKey) }
  }

  /// Whether a Teams call brings up an offer to log it as a meeting: on
  /// the project a keyword in its title names, else the running timer's.
  /// The meeting ends with the call, back to what ran before. Kept on this
  /// Mac.
  var meetingSwitch: Bool {
    didSet { defaults.set(meetingSwitch, forKey: Self.meetingSwitchKey) }
  }

  /// Whether a call is logged as a meeting at once, with Undo, rather
  /// than waiting for you. Off by default, since a call can name a project
  /// without being for it. Kept on this Mac.
  var meetingAutoLog: Bool {
    didSet { defaults.set(meetingAutoLog, forKey: Self.meetingAutoLogKey) }
  }

  /// Whether work on another project during a logged call goes over the
  /// meeting as a layer: that project gets the time, and the meeting still
  /// shows as attended. On by default; a focus meeting never layers. Kept
  /// on this Mac.
  var meetingLayers: Bool {
    didSet { defaults.set(meetingLayers, forKey: Self.meetingLayersKey) }
  }

  /// Whether a call is named for the Calendar event going on when it
  /// began, which also tells a call (no event) from a meeting. Off by
  /// default, since it needs Calendar access. Kept on this Mac.
  var meetingCalendar: Bool {
    didSet { defaults.set(meetingCalendar, forKey: Self.meetingCalendarKey) }
  }

  /// Whether Shifty runs Rex's `rex do` script (`RexFollow`) so auto
  /// switch follows the Rex tab and session you're on, remote ones too.
  /// Kept on this Mac.
  var followRex: Bool {
    didSet { defaults.set(followRex, forKey: Self.followRexKey) }
  }

  /// Rex hosts to follow besides this Mac's server: their labels from
  /// `rex hosts`, separated by commas or spaces. Kept on this Mac.
  var rexHosts: String {
    didSet { defaults.set(rexHosts, forKey: Self.rexHostsKey) }
  }

  /// Whether your own projects track themselves: off the clock, staying in
  /// a project of an organization with no shift (a personal one) starts its
  /// timer, from when you got there, and moves it as you go between them.
  /// It stops when you go idle, the Mac sleeps or locks, you clock in, or
  /// you work in a project on the shift. Kept on this Mac.
  var personalTracking: Bool {
    didSet { defaults.set(personalTracking, forKey: Self.personalTrackingKey) }
  }

  /// How long without a key or the mouse stops personal time, at when you
  /// last touched them.
  var personalIdle: TimeInterval {
    didSet { defaults.set(personalIdle, forKey: Self.personalIdleKey) }
  }

  /// Whether Shifty sets your Teams status while you're on a break, and
  /// puts it back after. Off by default. Kept on this Mac.
  var teamsStatus: Bool {
    didSet { defaults.set(teamsStatus, forKey: Self.teamsStatusKey) }
  }

  /// The status a break sets.
  var teamsBreakStatus: TeamsBreakStatus {
    didSet { defaults.set(teamsBreakStatus.rawValue, forKey: Self.teamsBreakStatusKey) }
  }

  /// How Shifty sets it: in the Teams app, or through Microsoft 365.
  var teamsStatusMethod: TeamsStatusMethod {
    didSet { defaults.set(teamsStatusMethod.rawValue, forKey: Self.teamsStatusMethodKey) }
  }

  /// The Microsoft Entra app (client) ID to sign in with, for the
  /// Microsoft 365 way. Shifty has none of its own.
  var graphClientID: String {
    didSet { defaults.set(graphClientID, forKey: Self.graphClientIDKey) }
  }

  /// The tenant to sign in to: your organization's domain or id, or blank
  /// for any work account.
  var graphTenant: String {
    didSet { defaults.set(graphTenant, forKey: Self.graphTenantKey) }
  }

  static let personalIdles: [TimeInterval] = [120, 300, 600, 900, 1800]

  static let autoSwitchDelays: [TimeInterval] = [10, 30, 60, 120, 300]
  static let autoSwitchCountdowns: [TimeInterval] = [5, 10, 15, 30]

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let store: ShiftStore?
  /// The lunch window's preset in the store.
  @ObservationIgnored private var lunchID: UUID?
  /// Set while reading the store, so what was read isn't written back.
  @ObservationIgnored private var loading = false
  static let menuBarDisplayKey = "menuBarDisplay"
  static let menuBarFocusKey = "menuBarFocus"
  static let clockOutLinkKey = "clockOutLink"
  static let clockOutLinkSetting = "clock_out_link"
  static let clockInLinkSetting = "clock_in_link"
  static let clockLinkModeKey = "clockLinkMode"
  static let breakIconSetting = "break_icon"
  static let migratedKey = "clockOutLink.migratedToStore"
  static let autoSwitchKey = "autoSwitch"
  static let autoSwitchDelayKey = "autoSwitch.delay"
  static let autoSwitchCountdownKey = "autoSwitch.countdown"
  static let meetingSwitchKey = "autoSwitch.meetings"
  static let meetingAutoLogKey = "autoSwitch.meetings.auto"
  static let meetingCalendarKey = "autoSwitch.meetings.calendar"
  static let meetingLayersKey = "autoSwitch.meetings.layers"
  static let followRexKey = "autoSwitch.rex"
  static let rexHostsKey = "autoSwitch.rexHosts"
  static let personalTrackingKey = "personal.tracking"
  static let personalIdleKey = "personal.idle"
  static let teamsStatusKey = "teams.status"
  static let teamsBreakStatusKey = "teams.status.break"
  static let teamsStatusMethodKey = "teams.status.method"
  static let graphClientIDKey = "teams.graph.clientID"
  static let graphTenantKey = "teams.graph.tenant"
  static let workDaysSetting = "work_days"
  static let lunchSetting = "lunch"
  static let snoozeSetting = "snooze_secs"
  static let weeklyGoalSetting = "weekly_goal_secs"
  /// As the core and CLI read it.
  static let focusDetourSetting = "focus_detour_secs"
  static let focusNudgeKey = "focus.nudge"
  static let focusBackKey = "focus.backAfterMeeting"
  static let defaultFocusDetour: TimeInterval = 15 * 60
  /// A minute to two hours, as the CLI allows.
  static let focusDetourRange: ClosedRange<TimeInterval> = 60...(2 * 60 * 60)
  /// What a goal starts at when it's turned on.
  static let defaultWeeklyGoal: TimeInterval = 40 * 60 * 60
  /// Half an hour to a whole week.
  static let weeklyGoalRange: ClosedRange<TimeInterval> = (30 * 60)...(7 * 24 * 60 * 60)
  static let defaultSnooze: TimeInterval = 5 * 60
  /// One minute to an hour.
  static let snoozeRange: ClosedRange<TimeInterval> = 60...(60 * 60)
  static let everyDay = Set(1...7)

  init(defaults: UserDefaults = .standard, store: ShiftStore? = nil) {
    self.defaults = defaults
    self.store = store
    workDays = Self.load(Self.workDaysSetting, store: store, defaults: defaults)
      .flatMap(Self.workDays(from:)) ?? Self.everyDay
    lunch = LunchRule()
    snoozeLength = Self.load(Self.snoozeSetting, store: store, defaults: defaults)
      .flatMap(Self.snooze(from:)) ?? Self.defaultSnooze
    weeklyGoal = Self.load(Self.weeklyGoalSetting, store: store, defaults: defaults)
      .flatMap(Self.goal(from:))
    focusDetour = Self.load(Self.focusDetourSetting, store: store, defaults: defaults)
      .flatMap(Self.detour(from:)) ?? Self.defaultFocusDetour
    focusNudge = defaults.object(forKey: Self.focusNudgeKey) as? Bool ?? true
    focusBackAfterMeeting = defaults.object(forKey: Self.focusBackKey) as? Bool ?? true
    menuBarDisplay =
      defaults.string(forKey: Self.menuBarDisplayKey).flatMap(MenuBarDisplay.init) ?? .clockOut
    menuBarFocus = defaults.bool(forKey: Self.menuBarFocusKey)
    clockLinkMode =
      defaults.string(forKey: Self.clockLinkModeKey).flatMap(ClockLinkMode.init) ?? .ask
    separateClockInLink = Self.load(Self.clockInLinkSetting, store: store, defaults: defaults)
      .flatMap(Self.link(from:))
    autoSwitch = defaults.bool(forKey: Self.autoSwitchKey)
    autoSwitchDelay = defaults.object(forKey: Self.autoSwitchDelayKey) as? TimeInterval ?? 30
    autoSwitchCountdown =
      defaults.object(forKey: Self.autoSwitchCountdownKey) as? TimeInterval ?? 10
    meetingSwitch = defaults.object(forKey: Self.meetingSwitchKey) as? Bool ?? true
    meetingAutoLog = defaults.bool(forKey: Self.meetingAutoLogKey)
    meetingCalendar = defaults.bool(forKey: Self.meetingCalendarKey)
    meetingLayers = defaults.object(forKey: Self.meetingLayersKey) as? Bool ?? true
    followRex = defaults.bool(forKey: Self.followRexKey)
    rexHosts = defaults.string(forKey: Self.rexHostsKey) ?? ""
    personalTracking = defaults.object(forKey: Self.personalTrackingKey) as? Bool ?? true
    personalIdle = defaults.object(forKey: Self.personalIdleKey) as? TimeInterval ?? 300
    teamsStatus = defaults.bool(forKey: Self.teamsStatusKey)
    teamsBreakStatus =
      defaults.string(forKey: Self.teamsBreakStatusKey).flatMap(TeamsBreakStatus.init) ?? .away
    teamsStatusMethod =
      defaults.string(forKey: Self.teamsStatusMethodKey).flatMap(TeamsStatusMethod.init)
      ?? .teamsApp
    graphClientID = defaults.string(forKey: Self.graphClientIDKey) ?? ""
    graphTenant = defaults.string(forKey: Self.graphTenantKey) ?? ""
    breakIcon = Self.load(Self.breakIconSetting, store: store, defaults: defaults)
      .flatMap { $0.isEmpty ? nil : $0 }

    let saved = defaults.string(forKey: Self.clockOutLinkKey)
    guard let store else {
      lunch = defaults.string(forKey: Self.lunchSetting).flatMap(Self.lunch(from:)) ?? LunchRule()
      clockOutLink = saved.flatMap(Self.link(from:))
      return
    }
    do {
      // A link saved before the store moves into it once.
      if !defaults.bool(forKey: Self.migratedKey) {
        if let saved, try store.setting(Self.clockOutLinkSetting) == nil {
          try store.setSetting(Self.clockOutLinkSetting, saved)
        }
        defaults.set(true, forKey: Self.migratedKey)
      }
      clockOutLink = try store.setting(Self.clockOutLinkSetting).flatMap(Self.link(from:))
    } catch {
      log("load clock-out link:", error)
      clockOutLink = saved.flatMap(Self.link(from:))
    }
    loadPresets()
  }

  /// Picks up settings changed from the TUI or CLI.
  func pull() {
    guard let store else { return }
    let days = Self.load(Self.workDaysSetting, store: store, defaults: defaults)
      .flatMap(Self.workDays(from:)) ?? Self.everyDay
    if days != workDays { workDays = days }
    let snooze = Self.load(Self.snoozeSetting, store: store, defaults: defaults)
      .flatMap(Self.snooze(from:)) ?? Self.defaultSnooze
    if snooze != snoozeLength { snoozeLength = snooze }
    let goal = Self.load(Self.weeklyGoalSetting, store: store, defaults: defaults)
      .flatMap(Self.goal(from:))
    if goal != weeklyGoal {
      loading = true
      weeklyGoal = goal
      loading = false
    }
    let detour = Self.load(Self.focusDetourSetting, store: store, defaults: defaults)
      .flatMap(Self.detour(from:)) ?? Self.defaultFocusDetour
    if detour != focusDetour {
      loading = true
      focusDetour = detour
      loading = false
    }
    let inLink = Self.load(Self.clockInLinkSetting, store: store, defaults: defaults)
      .flatMap(Self.link(from:))
    if inLink != separateClockInLink {
      loading = true
      separateClockInLink = inLink
      loading = false
    }
    let icon = Self.load(Self.breakIconSetting, store: store, defaults: defaults)
      .flatMap { $0.isEmpty ? nil : $0 }
    if icon != breakIcon {
      loading = true
      breakIcon = icon
      loading = false
    }
    loadPresets()
    do {
      let link = try store.setting(Self.clockOutLinkSetting).flatMap(Self.link(from:))
      if link != clockOutLink { clockOutLink = link }
    } catch {
      log("load clock-out link:", error)
    }
  }

  /// Reads the lunch window and scheduled breaks from the store, assigning
  /// only real changes.
  private func loadPresets() {
    guard let store else { return }
    loading = true
    defer { loading = false }
    do {
      let presets = try store.breakPresets()
      let window = presets.first { $0.kind == "window" }
      lunchID = window?.id
      let rule = window.flatMap(BreakPresets.lunch) ?? LunchRule()
      if rule != lunch { lunch = rule }
      // Ones still being typed in (not valid yet) aren't in the store.
      let stored = presets.compactMap(BreakPresets.scheduled)
      let pending = scheduledBreaks.filter { !$0.isValid }
      if stored + pending != scheduledBreaks { scheduledBreaks = stored + pending }
    } catch {
      log("load break presets:", error)
    }
  }

  private func saveLunch() {
    guard let store else {
      return defaults.set(Self.format(lunch), forKey: Self.lunchSetting)
    }
    let id = lunchID ?? UUID()
    do {
      try store.putBreakPreset(BreakPresets.row(lunch, id: id), name: "Lunch", icon: lunch.icon)
      lunchID = id
    } catch {
      log("save lunch:", error)
    }
  }

  private func saveScheduled(was old: [ScheduledBreak]) {
    guard let store else { return }
    let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    do {
      for brk in scheduledBreaks where brk.isValid && before[brk.id] != brk {
        try store.putBreakPreset(BreakPresets.row(brk), name: brk.name, icon: brk.icon)
      }
      let ids = Set(scheduledBreaks.filter(\.isValid).map(\.id))
      for brk in old where brk.isValid && !ids.contains(brk.id) {
        try store.deleteBreakPreset(brk.id)
      }
    } catch {
      log("save scheduled breaks:", error)
    }
  }

  /// Whether `day` is one you work.
  func isWorkDay(_ day: Date, calendar: Calendar = .current) -> Bool {
    workDays.contains(Self.isoWeekday(day, calendar: calendar))
  }

  /// 1 for Monday through 7 for Sunday, whatever day the calendar's week
  /// starts on.
  static func isoWeekday(_ day: Date, calendar: Calendar = .current) -> Int {
    (calendar.component(.weekday, from: day) + 5) % 7 + 1
  }

  /// ISO weekdays starting at the calendar's first day of the week.
  static func weekOrder(_ calendar: Calendar = .current) -> [Int] {
    let first = (calendar.firstWeekday + 5) % 7 + 1
    return (0..<7).map { (first - 1 + $0) % 7 + 1 }
  }

  /// "1,2,3,4,5"; nil for every day, the default.
  static func format(_ days: Set<Int>) -> String? {
    days == everyDay ? nil : days.sorted().map(String.init).joined(separator: ",")
  }

  static func workDays(from text: String) -> Set<Int>? {
    let days = text.split(separator: ",").compactMap {
      Int($0.trimmingCharacters(in: .whitespaces))
    }
    let valid = Set(days.filter { (1...7).contains($0) })
    return valid.isEmpty && !text.isEmpty ? nil : valid
  }

  /// Whole seconds, or nil for the default, so the setting is only stored
  /// once it's changed.
  static func format(snooze: TimeInterval) -> String? {
    snooze == defaultSnooze ? nil : String(Int(snooze.rounded()))
  }

  /// A snooze length in seconds, kept within `snoozeRange`; nil if it isn't
  /// a number.
  static func snooze(from text: String) -> TimeInterval? {
    guard let secs = Int(text.trimmingCharacters(in: .whitespaces)) else { return nil }
    return min(max(TimeInterval(secs), snoozeRange.lowerBound), snoozeRange.upperBound)
  }

  /// Whole seconds, or nil for no goal.
  static func format(goal: TimeInterval?) -> String? {
    goal.map { String(Int($0.rounded())) }
  }

  /// A weekly goal in seconds, up to a week; nil unless it's a positive
  /// number, as the CLI reads it.
  static func goal(from text: String) -> TimeInterval? {
    guard let secs = Int(text.trimmingCharacters(in: .whitespaces)), secs > 0 else { return nil }
    return min(TimeInterval(secs), weeklyGoalRange.upperBound)
  }

  /// Whole seconds, or nil for the default.
  static func format(detour: TimeInterval) -> String? {
    detour == defaultFocusDetour ? nil : String(Int(detour.rounded()))
  }

  /// A detour cutoff in seconds, as the CLI reads it: nil under a minute,
  /// at most two hours.
  static func detour(from text: String) -> TimeInterval? {
    guard let secs = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
      TimeInterval(secs) >= focusDetourRange.lowerBound
    else { return nil }
    return min(TimeInterval(secs), focusDetourRange.upperBound)
  }

  static func format(_ rule: LunchRule) -> String? {
    guard rule != LunchRule(), let data = try? JSONEncoder().encode(rule) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  static func lunch(from text: String) -> LunchRule? {
    try? JSONDecoder().decode(LunchRule.self, from: Data(text.utf8))
  }

  /// A setting from the store, or UserDefaults without one.
  private static func load(_ key: String, store: ShiftStore?, defaults: UserDefaults) -> String? {
    guard let store else { return defaults.string(forKey: key) }
    do {
      return try store.setting(key)
    } catch {
      log("load \(key):", error)
      return nil
    }
  }

  /// Saves a setting to the store, or UserDefaults without one. nil
  /// removes it.
  private func save(_ key: String, _ value: String?) {
    guard let store else { return defaults.set(value, forKey: key) }
    do {
      try store.setSetting(key, value)
    } catch {
      log("save \(key):", error)
    }
  }

  /// The link typed into settings, or nil if it isn't one. A bare
  /// "example.com/clock" gets https.
  static func link(from text: String) -> URL? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
    let full = text.contains("://") || text.hasPrefix("mailto:") ? text : "https://\(text)"
    guard let url = URL(string: full), let scheme = url.scheme, !scheme.isEmpty else { return nil }
    if ["http", "https"].contains(scheme.lowercased()), url.host()?.isEmpty ?? true {
      return nil
    }
    return url
  }
}

/// Whether clocking in or out from the menu bar opens the clock link.
enum ClockLinkMode: String, CaseIterable, Identifiable {
  case ask, always, never

  var id: Self { self }

  var label: String {
    switch self {
    case .ask: "Ask first"
    case .always: "Always"
    case .never: "Never"
    }
  }
}

enum ClockLinkAction: Equatable {
  case none
  case ask(URL)
  case open(URL)
}
