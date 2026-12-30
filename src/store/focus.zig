//! Focus, worked out from the time you track: the ticket you're on is what
//! you meant to work on, so nothing is set or ended by hand. A day's
//! figures say how much went to tickets, how often you switched between
//! tickets or projects, how many of those were short detours, how many
//! meetings cut in, and your longest unbroken stretch on one thing.
//!
//! A stretch is work on one thing: a ticket, or a project when the work has
//! no ticket. It runs on across gaps up to `gap_secs` (a coffee, a slow
//! build) but not across a meeting or a switch. A stretch shorter than
//! `detour_secs` between two on the same thing is a detour, like a quick
//! support question.

const std = @import("std");
const Allocator = std.mem.Allocator;

const core = @import("core");
const Uuid = core.Uuid;

const store = @import("root.zig");
const sheet = @import("sheet.zig");

/// Untracked time up to this long doesn't end a stretch.
pub const gap_secs = 5 * std.time.s_per_min;
/// A stretch shorter than this, between two on the same thing, is a detour.
pub const detour_secs = 15 * std.time.s_per_min;

/// What a piece of work is on: its ticket, else its project.
pub const Key = struct {
    ticket: ?[]const u8 = null,
    project_id: ?Uuid = null,

    pub fn of(e: store.Entry) Key {
        return .{ .ticket = ticketOf(e), .project_id = e.project_id };
    }

    pub fn eql(a: Key, b: Key) bool {
        if (a.ticket != null or b.ticket != null) {
            const x = a.ticket orelse return false;
            const y = b.ticket orelse return false;
            return std.mem.eql(u8, x, y);
        }
        const x = a.project_id orelse return b.project_id == null;
        const y = b.project_id orelse return false;
        return x.eql(y);
    }
};

/// The ticket labeling `e`: one filled its label and the label still reads
/// as it. Work only.
pub fn ticketOf(e: store.Entry) ?[]const u8 {
    if (e.kind != .work) return null;
    const t = e.ticket orelse return null;
    const note = e.note orelse return null;
    return if (std.mem.eql(u8, t, note)) t else null;
}

pub const Stretch = struct {
    key: Key,
    start: i64,
    end: i64,
    /// Tracked seconds in it; gaps don't count.
    secs: i64,
};

pub const Day = struct {
    /// Work tracked (meetings apart).
    work_secs: i64 = 0,
    /// Work labeled with a ticket.
    ticket_secs: i64 = 0,
    /// Different tickets worked on.
    tickets: u32 = 0,
    /// Moves from one ticket or project to another.
    switches: u32 = 0,
    /// Switches away and back within `detour_secs`.
    detours: u32 = 0,
    /// Meetings that began between work.
    meetings: u32 = 0,
    /// The longest stretch, and what it was on.
    longest_secs: i64 = 0,
    longest_ticket: ?[]const u8 = null,
    longest_project_id: ?Uuid = null,
};

/// The stretches of `entries` (any order; meetings among them) inside
/// `[from, to)`, a running entry counted up to `now`, in order. Allocated
/// in `arena`.
pub fn stretches(arena: Allocator, entries: []const store.Entry, from: i64, to: i64, now: i64) Allocator.Error![]Stretch {
    const end_of_day = @min(to, now);
    var work: std.ArrayList(store.Entry) = .empty;
    var meetings: std.ArrayList(i64) = .empty;
    for (entries) |e| {
        if (e.in_ts >= end_of_day or (e.out_ts orelse now) <= from) continue;
        switch (e.kind) {
            .work => try work.append(arena, e),
            // A meeting's continuation after work layered over it is the
            // same meeting.
            .meeting => if (e.meeting_id == null) try meetings.append(arena, e.in_ts),
        }
    }
    std.mem.sort(store.Entry, work.items, {}, byStart);

    var out: std.ArrayList(Stretch) = .empty;
    for (work.items) |e| {
        const start = @max(e.in_ts, from);
        const end = @max(start, @min(e.out_ts orelse now, end_of_day));
        const key: Key = .of(e);
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.key.eql(key) and start - last.end <= gap_secs and !meetingIn(meetings.items, last.end, start)) {
                last.end = @max(last.end, end);
                last.secs += end - start;
                continue;
            }
        }
        try out.append(arena, .{ .key = key, .start = start, .end = end, .secs = end - start });
    }
    return out.items;
}

/// A day's figures for `entries` inside `[from, to)` (see `stretches`).
pub fn day(arena: Allocator, entries: []const store.Entry, from: i64, to: i64, now: i64) Allocator.Error!Day {
    const list = try stretches(arena, entries, from, to, now);
    var d: Day = .{};
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (list, 0..) |s, i| {
        d.work_secs += s.secs;
        if (s.key.ticket) |t| {
            d.ticket_secs += s.secs;
            if (!seen.contains(t)) {
                try seen.put(arena, t, {});
                d.tickets += 1;
            }
        }
        if (s.secs > d.longest_secs) {
            d.longest_secs = s.secs;
            d.longest_ticket = s.key.ticket;
            d.longest_project_id = s.key.project_id;
        }
        if (i == 0) continue;
        const prev = list[i - 1];
        if (!prev.key.eql(s.key)) d.switches += 1;
        if (i + 1 < list.len and s.secs < detour_secs and !prev.key.eql(s.key) and prev.key.eql(list[i + 1].key))
            d.detours += 1;
    }
    if (list.len > 0) {
        const first = list[0].start;
        const last = list[list.len - 1].end;
        for (entries) |e| {
            if (e.kind == .meeting and e.meeting_id == null and e.in_ts > first and e.in_ts < last) d.meetings += 1;
        }
    }
    return d;
}

/// A ticket's time over a week.
pub const WeekTicket = struct {
    number: []const u8,
    /// When it was completed; null while open.
    done_ts: ?i64,
    /// Seconds on it each day of the week.
    days: [7]i64,
    /// The week's total.
    week_secs: i64,
    /// All the time on it, any week.
    total_secs: i64,
    /// When work on it last started; null if none has.
    last_ts: ?i64,
};

/// The tickets with time in week `w`, then the open ones with none,
/// each as `store.Store.tickets` lists them. Tickets with time come most
/// time first. Allocated in `arena`.
pub fn weekTickets(arena: Allocator, w: sheet.Week, all: []const store.Store.Ticket, now: i64) Allocator.Error![]WeekTicket {
    var out: std.ArrayList(WeekTicket) = .empty;
    for (all) |t| {
        var days: [7]i64 = @splat(0);
        var sum: i64 = 0;
        for (w.entries) |e| {
            const n = ticketOf(e) orelse continue;
            if (!std.mem.eql(u8, n, t.number)) continue;
            const d = w.dayOf(e.in_ts) orelse continue;
            const secs = w.seconds(e, now);
            days[d] += secs;
            sum += secs;
        }
        if (sum == 0 and t.done_ts != null) continue;
        try out.append(arena, .{
            .number = t.number,
            .done_ts = t.done_ts,
            .days = days,
            .week_secs = sum,
            .total_secs = t.seconds,
            .last_ts = t.last_ts,
        });
    }
    std.mem.sort(WeekTicket, out.items, {}, struct {
        fn lessThan(_: void, a: WeekTicket, b: WeekTicket) bool {
            if (a.week_secs != b.week_secs) return a.week_secs > b.week_secs;
            if ((a.done_ts == null) != (b.done_ts == null)) return a.done_ts == null;
            return std.mem.lessThan(u8, a.number, b.number);
        }
    }.lessThan);
    return out.items;
}

/// Each day of week `w` (see `day`).
pub fn weekDays(arena: Allocator, w: sheet.Week, now: i64) Allocator.Error![7]Day {
    var out: [7]Day = undefined;
    for (&out, 0..) |*d, i| d.* = try day(arena, w.entries, w.days[i], w.days[i + 1], now);
    return out;
}

fn byStart(_: void, a: store.Entry, b: store.Entry) bool {
    return a.in_ts < b.in_ts;
}

fn meetingIn(meetings: []const i64, after: i64, until: i64) bool {
    for (meetings) |m| if (m >= after and m <= until) return true;
    return false;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

fn piece(in_ts: i64, out_ts: ?i64, project: ?Uuid, ticket: ?[]const u8) store.Entry {
    return .{
        .id = .{ .bytes = @splat(0) },
        .project_id = project,
        .workspace_id = null,
        .in_ts = in_ts,
        .utc_offset_secs = 0,
        .tz = null,
        .out_ts = out_ts,
        .source = .manual,
        .note = ticket,
        .ticket = ticket,
    };
}

fn call(in_ts: i64, out_ts: i64) store.Entry {
    var e = piece(in_ts, out_ts, null, null);
    e.kind = .meeting;
    e.note = "Stand-up";
    return e;
}

const min = std.time.s_per_min;

test "switches, a detour, and the longest stretch" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: Uuid = .{ .bytes = @splat(1) };
    const entries = [_]store.Entry{
        piece(0, 60 * min, p, "ABC-1"),
        // Two minutes off, then back: the same stretch.
        piece(62 * min, 90 * min, p, "ABC-1"),
        // A quick look at another ticket, then back: a detour.
        piece(90 * min, 95 * min, p, "ABC-2"),
        piece(95 * min, 120 * min, p, "ABC-1"),
        // A meeting ends the stretch, even on the same ticket.
        call(120 * min, 150 * min),
        piece(150 * min, 160 * min, p, "ABC-1"),
        // Work on the project with no ticket is another thing.
        piece(160 * min, 200 * min, p, null),
    };
    const d = try day(a, &entries, 0, 24 * 60 * min, 24 * 60 * min);
    try testing.expectEqual(@as(i64, 168 * min), d.work_secs);
    try testing.expectEqual(@as(i64, 128 * min), d.ticket_secs);
    try testing.expectEqual(@as(u32, 2), d.tickets);
    try testing.expectEqual(@as(u32, 3), d.switches);
    try testing.expectEqual(@as(u32, 1), d.detours);
    try testing.expectEqual(@as(u32, 1), d.meetings);
    try testing.expectEqual(@as(i64, 88 * min), d.longest_secs);
    try testing.expectEqualStrings("ABC-1", d.longest_ticket.?);
}

test "a label typed over a ticket isn't the ticket" {
    var e = piece(0, 10, null, "ABC-1");
    e.note = "Code review";
    try testing.expect(ticketOf(e) == null);
    const p: Uuid = .{ .bytes = @splat(1) };
    try testing.expect(Key.eql(.{ .project_id = p }, .{ .project_id = p }));
    try testing.expect(!Key.eql(.{ .project_id = p }, .{ .project_id = null }));
    try testing.expect(!Key.eql(.{ .ticket = "A-1", .project_id = p }, .{ .project_id = p }));
}

test "a running entry counts up to now and the day clips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]store.Entry{
        // Began before the day.
        piece(-30 * min, 30 * min, null, null),
        piece(30 * min, null, null, "ABC-1"),
    };
    const d = try day(a, &entries, 0, 24 * 60 * min, 90 * min);
    try testing.expectEqual(@as(i64, 90 * min), d.work_secs);
    try testing.expectEqual(@as(i64, 60 * min), d.ticket_secs);
    try testing.expectEqual(@as(u32, 1), d.switches);
    try testing.expectEqual(@as(u32, 0), d.detours);
}
