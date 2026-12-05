//! Focus: what you mean to work on, against what you did. A focus is a
//! short note, set and ended by hand, optionally on a project. While it's
//! open, time tracked on its project is on focus; a stretch on other
//! projects shorter than the detour cutoff is a detour, a longer one is
//! time off focus. A meeting pauses the focus: it's neither, and counts
//! apart. With no project every tracked minute is on focus.
//!
//! These are pure: the store reads the rows, this works out what they add
//! up to, for the menu bar, the TUI, and the CLI alike.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("core");
const Uuid = core.Uuid;
const fmt = core.fmt;

const store = @import("root.zig");

/// How a focus ended.
pub const Outcome = enum {
    /// You finished what it was for.
    done,
    /// You moved on to something else first.
    switched,
};

pub const Focus = struct {
    id: Uuid,
    note: []const u8,
    /// Time on this project is on focus; null counts every project.
    project_id: ?Uuid,
    in_ts: i64,
    /// null while it's the focus.
    out_ts: ?i64,
    /// null while it's the focus.
    outcome: ?Outcome,
};

/// The shared setting for the detour cutoff, in seconds.
pub const detour_setting = "focus_detour_secs";
/// A stretch away shorter than this is a detour, like a quick support
/// ticket; longer, it's time off focus.
pub const default_detour_secs = 15 * 60;
/// The cutoff stays between a minute and two hours.
pub const min_detour_secs = 60;
pub const max_detour_secs = 2 * std.time.s_per_hour;

/// The cutoff a setting's text gives, or null if it isn't one.
pub fn parseDetour(text: []const u8) ?i64 {
    const secs = std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t\n"), 10) catch return null;
    if (secs < min_detour_secs) return null;
    return @min(secs, max_detour_secs);
}

/// What tracked time while focused adds up to.
pub const Stats = struct {
    /// On focus, detours, and off focus: meetings aren't in it.
    focus_secs: i64 = 0,
    on_secs: i64 = 0,
    /// Stretches away shorter than the cutoff.
    detours: u32 = 0,
    detour_secs: i64 = 0,
    /// Stretches away at least as long as the cutoff.
    drifts: u32 = 0,
    off_secs: i64 = 0,
    /// Meetings pause the focus: counted here, and nowhere else.
    meetings: u32 = 0,
    meeting_secs: i64 = 0,
    /// When the stretch away that runs now began, if the timer is on
    /// another project now. Only for a focus that's still open.
    away_since: ?i64 = null,

    pub fn add(s: *Stats, o: Stats) void {
        s.focus_secs += o.focus_secs;
        s.on_secs += o.on_secs;
        s.detours += o.detours;
        s.detour_secs += o.detour_secs;
        s.drifts += o.drifts;
        s.off_secs += o.off_secs;
        s.meetings += o.meetings;
        s.meeting_secs += o.meeting_secs;
    }
};

/// Whether time on `project_id` is on `f`'s focus.
pub fn isOn(f: Focus, project_id: ?Uuid) bool {
    const want = f.project_id orelse return true;
    const got = project_id orelse return false;
    return want.eql(got);
}

/// `f` against `entries` (oldest first, as the store lists them), within
/// `[from, to)` and not past `now`. `detour_secs` is the cutoff.
pub fn stats(f: Focus, entries: []const store.Entry, detour_secs: i64, from: i64, to: i64, now: i64) Stats {
    var s: Stats = .{};
    const start = @max(f.in_ts, from);
    const end = @min(@min(f.out_ts orelse now, to), now);
    if (end <= start) return s;

    var away: ?struct { start: i64, secs: i64 } = null;
    for (entries) |e| {
        const in = @max(e.in_ts, start);
        const out = @min(e.out_ts orelse now, end);
        if (out <= in) continue;
        const secs = out - in;
        if (e.kind == .meeting) {
            // A pause: it neither ends a stretch away nor adds to it.
            s.meetings += 1;
            s.meeting_secs += secs;
            continue;
        }
        if (isOn(f, e.project_id)) {
            if (away) |a| close(&s, a.secs, detour_secs);
            away = null;
            s.on_secs += secs;
            continue;
        }
        if (away) |*a| a.secs += secs else away = .{ .start = in, .secs = secs };
        // Away right now: the timer runs on another project.
        if (f.out_ts == null and e.out_ts == null and end == now) s.away_since = away.?.start;
    }
    if (away) |a| close(&s, a.secs, detour_secs);
    s.focus_secs = s.on_secs + s.detour_secs + s.off_secs;
    return s;
}

fn close(s: *Stats, secs: i64, detour_secs: i64) void {
    if (secs < detour_secs) {
        s.detours += 1;
        s.detour_secs += secs;
    } else {
        s.drifts += 1;
        s.off_secs += secs;
    }
}

/// A day's focus: every focus open during it, and how they ended.
pub const Day = struct {
    stats: Stats = .{},
    /// Focuses open at some point in the day.
    focuses: u32 = 0,
    /// Ended during the day, by how.
    done: u32 = 0,
    switched: u32 = 0,

    /// Whether there's anything to say: a focus was set.
    pub fn any(d: Day) bool {
        return d.focuses > 0;
    }

    /// One line, like "3h 10m of 4h 00m on focus, 2 detours, 1h 00m in
    /// meetings, 1 done". Empty parts are left out.
    pub fn format(d: Day, w: *Io.Writer) Io.Writer.Error!void {
        const s = d.stats;
        try w.print("{f} of {f} on focus", .{ fmt.dur(s.on_secs), fmt.dur(s.focus_secs) });
        if (s.detours > 0) try w.print(", {d} {s}", .{ s.detours, if (s.detours == 1) "detour" else "detours" });
        if (s.off_secs > 0) try w.print(", {f} off focus", .{fmt.dur(s.off_secs)});
        if (s.meeting_secs > 0) try w.print(", {f} in meetings", .{fmt.dur(s.meeting_secs)});
        if (d.done > 0) try w.print(", {d} done", .{d.done});
        if (d.switched > 0) try w.print(", {d} switched", .{d.switched});
    }
};

/// Every focus in `focuses` within `[from, to)`, against `entries`.
pub fn day(focuses: []const Focus, entries: []const store.Entry, detour_secs: i64, from: i64, to: i64, now: i64) Day {
    var d: Day = .{};
    for (focuses) |f| {
        if (f.in_ts >= to or (f.out_ts orelse now) <= from) continue;
        d.focuses += 1;
        d.stats.add(stats(f, entries, detour_secs, from, to, now));
        if (f.out_ts) |out| if (out >= from and out < to) switch (f.outcome orelse continue) {
            .done => d.done += 1,
            .switched => d.switched += 1,
        };
    }
    return d;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const m = 60;

fn uid(n: u8) Uuid {
    var b: [16]u8 = @splat(0);
    b[15] = n;
    return .{ .bytes = b };
}

fn entry(project: ?u8, in: i64, out: ?i64, kind: store.EntryKind) store.Entry {
    return .{
        .id = uid(200),
        .project_id = if (project) |p| uid(p) else null,
        .workspace_id = null,
        .in_ts = in,
        .utc_offset_secs = 0,
        .tz = null,
        .out_ts = out,
        .source = .menubar,
        .note = null,
        .kind = kind,
    };
}

fn focusOn(project: ?u8, in: i64, out: ?i64, outcome: ?Outcome) Focus {
    return .{
        .id = uid(100),
        .note = "billing export",
        .project_id = if (project) |p| uid(p) else null,
        .in_ts = in,
        .out_ts = out,
        .outcome = outcome,
    };
}

test "stats - short hops are detours, a long one is off focus" {
    const f = focusOn(1, 0, null, null);
    const entries = [_]store.Entry{
        entry(1, 0, 60 * m, .work),
        entry(2, 60 * m, 70 * m, .work), // a 10m support ticket
        entry(1, 70 * m, 120 * m, .work),
        entry(3, 120 * m, 150 * m, .work), // 30m elsewhere
        entry(1, 150 * m, 180 * m, .work),
    };
    const s = stats(f, &entries, 15 * m, 0, std.math.maxInt(i64), 180 * m);
    try testing.expectEqual(140 * m, s.on_secs);
    try testing.expectEqual(1, s.detours);
    try testing.expectEqual(10 * m, s.detour_secs);
    try testing.expectEqual(1, s.drifts);
    try testing.expectEqual(30 * m, s.off_secs);
    try testing.expectEqual(180 * m, s.focus_secs);
    try testing.expectEqual(null, s.away_since);
}

test "stats - hops in a row are one stretch, a meeting pauses it" {
    const f = focusOn(1, 0, null, null);
    const entries = [_]store.Entry{
        entry(1, 0, 30 * m, .work),
        entry(2, 30 * m, 40 * m, .work),
        entry(5, 40 * m, 100 * m, .meeting), // an hour's meeting on another project
        entry(3, 100 * m, 108 * m, .work),
        entry(1, 108 * m, 120 * m, .work),
    };
    const s = stats(f, &entries, 15 * m, 0, std.math.maxInt(i64), 120 * m);
    // 10m + 8m away, around the meeting: one stretch of 18m.
    try testing.expectEqual(0, s.detours);
    try testing.expectEqual(1, s.drifts);
    try testing.expectEqual(18 * m, s.off_secs);
    try testing.expectEqual(1, s.meetings);
    try testing.expectEqual(60 * m, s.meeting_secs);
    try testing.expectEqual(42 * m, s.on_secs);
    try testing.expectEqual(60 * m, s.focus_secs);
}

test "stats - a meeting on the focus project still pauses it" {
    const f = focusOn(1, 0, null, null);
    const entries = [_]store.Entry{
        entry(1, 0, 30 * m, .work),
        entry(1, 30 * m, 60 * m, .meeting),
    };
    const s = stats(f, &entries, 15 * m, 0, std.math.maxInt(i64), 60 * m);
    try testing.expectEqual(30 * m, s.on_secs);
    try testing.expectEqual(30 * m, s.meeting_secs);
}

test "stats - away now says since when; an ended focus never is" {
    const entries = [_]store.Entry{
        entry(1, 0, 30 * m, .work),
        entry(2, 30 * m, 35 * m, .work),
        entry(3, 35 * m, null, .work),
    };
    const open = stats(focusOn(1, 0, null, null), &entries, 15 * m, 0, std.math.maxInt(i64), 50 * m);
    try testing.expectEqual(30 * m, open.away_since.?);
    try testing.expectEqual(1, open.drifts);
    try testing.expectEqual(20 * m, open.off_secs);

    const ended = stats(focusOn(1, 0, 40 * m, .switched), &entries, 15 * m, 0, std.math.maxInt(i64), 50 * m);
    try testing.expectEqual(null, ended.away_since);
    try testing.expectEqual(10 * m, ended.detour_secs);
    try testing.expectEqual(40 * m, ended.focus_secs);
}

test "stats - no project: everything tracked is on focus" {
    const entries = [_]store.Entry{
        entry(1, 0, 30 * m, .work),
        entry(null, 30 * m, 40 * m, .work),
        entry(2, 40 * m, 60 * m, .work),
    };
    const s = stats(focusOn(null, 0, null, null), &entries, 15 * m, 0, std.math.maxInt(i64), 60 * m);
    try testing.expectEqual(60 * m, s.on_secs);
    try testing.expectEqual(0, s.detours + s.drifts);
}

test "stats - clipped to the focus and the window; untracked gaps don't count" {
    const entries = [_]store.Entry{
        entry(1, 0, 60 * m, .work),
        // An hour with nothing tracked.
        entry(1, 120 * m, 180 * m, .work),
    };
    const f = focusOn(1, 30 * m, 150 * m, .done);
    const s = stats(f, &entries, 15 * m, 0, 140 * m, 200 * m);
    try testing.expectEqual(30 * m + 20 * m, s.on_secs);
}

test "day - counts focuses, outcomes, and formats a line" {
    const focuses = [_]Focus{
        focusOn(1, 0, 90 * m, .done),
        focusOn(2, 90 * m, 200 * m, .switched),
        focusOn(1, 200 * m, null, null),
    };
    const entries = [_]store.Entry{
        entry(1, 0, 80 * m, .work),
        entry(3, 80 * m, 90 * m, .work),
        entry(2, 90 * m, 150 * m, .work),
        entry(4, 150 * m, 210 * m, .meeting),
        entry(1, 210 * m, null, .work),
    };
    const d = day(&focuses, &entries, 15 * m, 0, 24 * 60 * m, 240 * m);
    try testing.expectEqual(3, d.focuses);
    try testing.expectEqual(1, d.done);
    try testing.expectEqual(1, d.switched);
    try testing.expectEqual(80 * m + 60 * m + 30 * m, d.stats.on_secs);
    try testing.expectEqual(1, d.stats.detours);

    var buf: [160]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try w.print("{f}", .{d});
    try testing.expectEqualStrings("2h 50m of 3h 00m on focus, 1 detour, 1h 00m in meetings, 1 done, 1 switched", w.buffered());
}

test "parseDetour - minutes from a minute to two hours" {
    try testing.expectEqual(900, parseDetour("900").?);
    try testing.expectEqual(null, parseDetour("30"));
    try testing.expectEqual(null, parseDetour("soon"));
    try testing.expectEqual(2 * 3600, parseDetour("99999").?);
}
