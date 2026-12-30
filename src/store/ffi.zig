//! The store's C API, for the macOS app (see shifty.h). Calls return a
//! `ShiftyResult`; reads fill caller-owned structs. Not thread-safe: use a
//! handle from one thread at a time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("core");
const Uuid = core.Uuid;
const local = core.local;
const store = @import("root.zig");
const Store = store.Store;

pub const Result = enum(c_int) {
    ok = 0,
    /// A read found nothing (no open shift, no such setting).
    none = 1,
    busy = -1,
    conflict = -2,
    not_found = -3,
    mismatch = -4,
    corrupt = -5,
    too_new = -6,
    no_memory = -7,
    io = -8,
};

pub fn result(err: anyerror) Result {
    return switch (err) {
        error.Busy => .busy,
        error.Conflict => .conflict,
        error.NotFound => .not_found,
        error.Mismatch => .mismatch,
        error.Corrupt => .corrupt,
        error.SchemaTooNew => .too_new,
        error.OutOfMemory => .no_memory,
        else => .io,
    };
}

pub const Id = extern struct { bytes: [16]u8 };

pub const Shift = extern struct {
    id: Id,
    in_ts: i64,
    target_secs: i64,
};

pub const Break = extern struct {
    id: Id,
    in_ts: i64,
    out_ts: i64,
    /// Nonzero for the break in progress; `out_ts` is then meaningless.
    running: i32,
};

pub const AlarmKind = enum(i32) {
    before_clock_out = 0,
    at_time = 1,
    window_opens = 2,
    before_window_closes = 3,
    before_break = 4,
    before_break_ends = 5,
    _,
};

pub const AlarmRule = extern struct {
    id: Id,
    kind: AlarmKind,
    enabled: i32,
    /// Minutes before clock out, a window closing, or a break starting or
    /// ending; seconds since local midnight; or nothing (window opens).
    value: i64,
    /// The window preset, for window alarms; zeros otherwise.
    preset_id: Id,
};

pub const PresetKind = enum(i32) { scheduled = 0, window = 1, _ };

pub const BreakPreset = extern struct {
    id: Id,
    kind: PresetKind,
    enabled: i32,
    /// ISO weekdays: bit 0 is Monday, bit 6 Sunday.
    weekdays: i32,
    /// Nonzero: starting and ending the break offers the clock links.
    clock_link: i32,
    /// Scheduled: local seconds since midnight.
    start_secs: i64,
    end_secs: i64,
    /// Window: time worked.
    earliest_secs: i64,
    latest_secs: i64,
    minimum_secs: i64,
};

pub const Interval = extern struct { in_ts: i64, out_ts: i64 };

const no_id: Id = .{ .bytes = @splat(0) };

pub const gpa = std.heap.c_allocator;

pub const Handle = struct {
    threaded: Io.Threaded,
    store: Store,
    /// Where `store` is, for the files kept beside it.
    path: [:0]u8,
};

pub fn id(i: Id) Uuid {
    return .{ .bytes = i.bytes };
}

/// Opens the store at `path`, or the shared default (`$SHIFTY_DB`, else
/// `~/Library/Application Support/Shifty/shifty.db`) when `path` is null.
pub export fn shifty_store_open(path: ?[*:0]const u8, out: *?*Handle) Result {
    out.* = null;
    const h = gpa.create(Handle) catch return .no_memory;
    h.threaded = .init_single_threaded;
    const io = h.threaded.io();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const p: [:0]const u8 = if (path) |p| std.mem.span(p) else defaultPath(arena.allocator()) catch |e| {
        gpa.destroy(h);
        return result(e);
    };
    h.path = gpa.dupeZ(u8, p) catch {
        gpa.destroy(h);
        return .no_memory;
    };
    h.store = Store.open(io, p) catch |e| {
        gpa.free(h.path);
        gpa.destroy(h);
        return result(e);
    };
    out.* = h;
    return .ok;
}

fn defaultPath(arena: Allocator) ![:0]u8 {
    var env: std.process.Environ.Map = .init(arena);
    for ([_][:0]const u8{ "HOME", "SHIFTY_DB", "XDG_DATA_HOME" }) |key| {
        if (std.c.getenv(key)) |v| try env.put(key, std.mem.span(v));
    }
    return store.defaultPath(arena, &env);
}

pub export fn shifty_store_close(h: ?*Handle) void {
    const handle = h orelse return;
    handle.store.deinit();
    gpa.free(handle.path);
    gpa.destroy(handle);
}

/// Changes when another process writes; see `Store.dataVersion`.
export fn shifty_data_version(h: *Handle, out: *i64) Result {
    out.* = h.store.dataVersion() catch |e| return result(e);
    return .ok;
}

// ── Shifts ──────────────────────────────────────────────────────────────────

/// The open shift, or `none`.
export fn shifty_current_shift(h: *Handle, out: *Shift) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const s = (h.store.currentShift(arena.allocator()) catch |e| return result(e)) orelse return .none;
    out.* = .{ .id = .{ .bytes = s.id.bytes }, .in_ts = s.in_ts, .target_secs = s.target_secs };
    return .ok;
}

/// Clocks in at `in_ts`, recorded in the local zone. `presets` nonzero puts
/// the day's scheduled breaks on the shift; zero leaves it empty, for a
/// caller that brings its own. `conflict` if a shift is already open.
export fn shifty_start_shift(h: *Handle, in_ts: i64, target_secs: i64, presets: i32, out: *Id) Result {
    var tz_buf: local.TzBuf = undefined;
    const at = stamp(h, in_ts, &tz_buf);
    const new = (if (presets != 0)
        h.store.startShift(target_secs, at)
    else
        h.store.startEmptyShift(target_secs, at)) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

/// `ts` in the local zone, its zone name kept in `tz_buf`.
fn stamp(h: *Handle, ts: i64, tz_buf: *local.TzBuf) local.Stamp {
    const tz = local.tzName(h.threaded.io(), if (std.c.getenv("TZ")) |v| std.mem.span(v) else null, tz_buf);
    return .{ .ts = ts, .utc_offset_secs = local.utcOffset(ts), .tz = tz };
}

/// The breaks the scheduled presets would put on a `target_secs` shift
/// clocking in at `in_ts`, like `shifty_breaks`.
export fn shifty_scheduled_breaks(h: *Handle, in_ts: i64, target_secs: i64, out: [*]Interval, cap: usize, count: *usize) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tz_buf: local.TzBuf = undefined;
    const brks = h.store.scheduledBreaks(arena.allocator(), stamp(h, in_ts, &tz_buf), target_secs) catch |e| return result(e);
    count.* = brks.len;
    for (brks[0..@min(brks.len, cap)], out) |b, *o| o.* = .{ .in_ts = b.in_ts, .out_ts = b.out_ts };
    return .ok;
}

export fn shifty_edit_shift(h: *Handle, shift_id: Id, in_ts: i64, target_secs: i64, now: i64) Result {
    h.store.editShift(id(shift_id), .{ .in_ts = in_ts, .target_secs = target_secs }, now) catch |e| return result(e);
    return .ok;
}

/// Records an ended shift after the fact, in the local zone.
export fn shifty_add_shift(h: *Handle, in_ts: i64, out_ts: i64, out: *Id) Result {
    var tz_buf: local.TzBuf = undefined;
    const tz = local.tzName(h.threaded.io(), if (std.c.getenv("TZ")) |v| std.mem.span(v) else null, &tz_buf);
    const new = h.store.addShift(.{ .ts = in_ts, .utc_offset_secs = local.utcOffset(in_ts), .tz = tz }, out_ts) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

/// Moves an ended shift's clock in and out; `not_found` for the open shift.
export fn shifty_set_shift_times(h: *Handle, shift_id: Id, in_ts: i64, out_ts: i64, now: i64) Result {
    h.store.setShiftTimes(id(shift_id), in_ts, out_ts, now) catch |e| return result(e);
    return .ok;
}

/// Deletes a shift and its breaks; tracked time stays.
export fn shifty_delete_shift(h: *Handle, shift_id: Id, now: i64) Result {
    h.store.deleteShift(id(shift_id), now) catch |e| return result(e);
    return .ok;
}

/// Brings back a deleted shift and the breaks deleted with it.
export fn shifty_restore_shift(h: *Handle, shift_id: Id, now: i64) Result {
    h.store.restoreShift(id(shift_id), now) catch |e| return result(e);
    return .ok;
}

/// Clocks out at `now`; `none` if no shift was open.
export fn shifty_end_shift(h: *Handle, now: i64) Result {
    const ended = h.store.endShift(now) catch |e| return result(e);
    return if (ended == null) .none else .ok;
}

/// Stops the running entry where a planned break began; `ok` if one was
/// stopped, `none` otherwise.
export fn shifty_stop_for_breaks(h: *Handle, now: i64) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const stopped = h.store.stopForBreaks(arena.allocator(), now) catch |e| return result(e);
    return if (stopped == null) .none else .ok;
}

/// `ok` if a forgotten shift was closed, `none` if there was nothing to do.
export fn shifty_close_stale_shift(h: *Handle, now: i64) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const closed = h.store.closeStaleShift(arena.allocator(), now) catch |e| return result(e);
    return if (closed) .ok else .none;
}

// ── Breaks ──────────────────────────────────────────────────────────────────

/// Fills up to `cap` of a shift's breaks into `out`, oldest first, and sets
/// `count` to how many there are, which may be more than `cap`.
export fn shifty_breaks(h: *Handle, shift_id: Id, out: [*]Break, cap: usize, count: *usize) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const brks = h.store.breaks(arena.allocator(), id(shift_id)) catch |e| return result(e);
    count.* = brks.len;
    for (brks[0..@min(brks.len, cap)], out) |b, *o| o.* = .{
        .id = .{ .bytes = b.id.bytes },
        .in_ts = b.in_ts,
        .out_ts = b.out_ts orelse 0,
        .running = @intFromBool(b.out_ts == null),
    };
    return .ok;
}

/// Creates or replaces a break; `running` nonzero leaves it open.
/// `conflict` if `break_id` is another shift's.
export fn shifty_put_break(h: *Handle, break_id: Id, shift_id: Id, in_ts: i64, out_ts: i64, running: i32, now: i64) Result {
    h.store.putBreak(id(break_id), id(shift_id), in_ts, if (running != 0) null else out_ts, now) catch |e| return result(e);
    return .ok;
}

export fn shifty_delete_break(h: *Handle, break_id: Id, now: i64) Result {
    h.store.deleteBreak(id(break_id), now) catch |e| return result(e);
    return .ok;
}

// ── Alarms and settings ─────────────────────────────────────────────────────

/// Like `shifty_breaks`, for alarm rules.
export fn shifty_alarm_rules(h: *Handle, out: [*]AlarmRule, cap: usize, count: *usize) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const rules = h.store.alarmRules(arena.allocator()) catch |e| return result(e);
    count.* = rules.len;
    for (rules[0..@min(rules.len, cap)], out) |r, *o| {
        const kind: AlarmKind, const value: i64, const preset: Id = switch (r.trigger) {
            .before_clock_out => |m| .{ .before_clock_out, m, no_id },
            .at_time => |t| .{ .at_time, t, no_id },
            .window_opens => |p| .{ .window_opens, 0, .{ .bytes = p.bytes } },
            .before_window_closes => |w| .{ .before_window_closes, w.minutes, .{ .bytes = w.preset_id.bytes } },
            .before_break => |m| .{ .before_break, m, no_id },
            .before_break_ends => |m| .{ .before_break_ends, m, no_id },
        };
        o.* = .{
            .id = .{ .bytes = r.id.bytes },
            .kind = kind,
            .enabled = @intFromBool(r.enabled),
            .value = value,
            .preset_id = preset,
        };
    }
    return .ok;
}

export fn shifty_put_alarm_rule(h: *Handle, rule: AlarmRule, now: i64) Result {
    const trigger: store.AlarmRule.Trigger = switch (rule.kind) {
        .before_clock_out => .{ .before_clock_out = rule.value },
        .at_time => .{ .at_time = rule.value },
        .window_opens => .{ .window_opens = id(rule.preset_id) },
        .before_window_closes => .{ .before_window_closes = .{ .minutes = rule.value, .preset_id = id(rule.preset_id) } },
        .before_break => .{ .before_break = rule.value },
        .before_break_ends => .{ .before_break_ends = rule.value },
        _ => return .conflict,
    };
    h.store.putAlarmRule(.{ .id = id(rule.id), .trigger = trigger, .enabled = rule.enabled != 0 }, now) catch |e| return result(e);
    return .ok;
}

export fn shifty_delete_alarm_rule(h: *Handle, rule_id: Id, now: i64) Result {
    h.store.deleteAlarmRule(id(rule_id), now) catch |e| return result(e);
    return .ok;
}

// ── Break presets ───────────────────────────────────────────────────────────

/// A break preset in `shifty_break_presets_json`.
const PresetJson = struct {
    id: Uuid,
    name: []const u8,
    kind: PresetKind,
    enabled: bool,
    weekdays: i64,
    icon: ?[]const u8,
    clock_link: bool,
    start_secs: ?i64 = null,
    end_secs: ?i64 = null,
    earliest_secs: ?i64 = null,
    latest_secs: ?i64 = null,
    minimum_secs: ?i64 = null,
};

/// Writes the break presets, windows first, as a UTF-8 JSON array into a new
/// buffer; release it with `shifty_free`.
export fn shifty_break_presets_json(h: *Handle, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const presets = h.store.breakPresets(a) catch |e| return result(e);
    const rows = a.alloc(PresetJson, presets.len) catch return .no_memory;
    for (presets, rows) |p, *r| {
        r.* = .{
            .id = p.id,
            .name = p.name,
            .kind = .scheduled,
            .enabled = p.enabled,
            .weekdays = p.weekdays,
            .icon = p.icon,
            .clock_link = p.clockLink(),
        };
        switch (p.rule) {
            .scheduled => |t| {
                r.start_secs = t.start_secs;
                r.end_secs = t.end_secs;
            },
            .window => |w| {
                r.kind = .window;
                r.earliest_secs = w.earliest_secs;
                r.latest_secs = w.latest_secs;
                r.minimum_secs = w.minimum_secs;
            },
        }
    }
    const json = std.json.Stringify.valueAlloc(gpa, rows, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

/// Creates or replaces a break preset. `icon` is an SF Symbol name, or null
/// (or empty) for the default. `conflict` if its times don't make sense.
export fn shifty_put_break_preset(h: *Handle, preset: BreakPreset, name: [*:0]const u8, icon: ?[*:0]const u8, now: i64) Result {
    const rule: store.BreakPreset.Rule = switch (preset.kind) {
        .scheduled => .{ .scheduled = .{ .start_secs = preset.start_secs, .end_secs = preset.end_secs } },
        .window => .{ .window = .{
            .earliest_secs = preset.earliest_secs,
            .latest_secs = preset.latest_secs,
            .minimum_secs = preset.minimum_secs,
        } },
        _ => return .conflict,
    };
    h.store.putBreakPreset(.{
        .id = id(preset.id),
        .name = std.mem.span(name),
        .weekdays = std.math.cast(u7, preset.weekdays) orelse return .conflict,
        .enabled = preset.enabled != 0,
        .icon = if (icon) |i| std.mem.span(i) else null,
        .clock_link = preset.clock_link != 0,
        .rule = rule,
    }, now) catch |e| return result(e);
    return .ok;
}

/// Deletes a break preset and its alarms.
export fn shifty_delete_break_preset(h: *Handle, preset_id: Id, now: i64) Result {
    h.store.deleteBreakPreset(id(preset_id), now) catch |e| return result(e);
    return .ok;
}

/// Writes the one-off breaks overlapping `[from, to)`, oldest first, as a
/// UTF-8 JSON array of {"id","name","icon","in_ts","out_ts","clock_link"}
/// into a new buffer; release it with `shifty_free`.
export fn shifty_one_off_breaks_json(h: *Handle, from: i64, to: i64, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = h.store.oneOffBreaks(arena.allocator(), from, to) catch |e| return result(e);
    const json = std.json.Stringify.valueAlloc(gpa, list, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

/// Creates or replaces a one-off break; on the open shift too when it's for
/// that shift's day and still to come. `icon` null (or empty) is the
/// default. `conflict` if it ends before it starts or runs over 12 hours.
export fn shifty_put_one_off_break(h: *Handle, break_id: Id, name: [*:0]const u8, icon: ?[*:0]const u8, in_ts: i64, out_ts: i64, clock_link: i32, now: i64) Result {
    h.store.putOneOffBreak(.{
        .id = id(break_id),
        .name = std.mem.span(name),
        .icon = if (icon) |i| std.mem.span(i) else null,
        .in_ts = in_ts,
        .out_ts = out_ts,
        .clock_link = clock_link != 0,
    }, now) catch |e| return result(e);
    return .ok;
}

/// Deletes a one-off break, and takes it off the open shift if it hasn't
/// started.
export fn shifty_delete_one_off_break(h: *Handle, break_id: Id, now: i64) Result {
    h.store.deleteOneOffBreak(id(break_id), now) catch |e| return result(e);
    return .ok;
}

/// Copies a setting into `buf` (not NUL-terminated) and sets `len` to its
/// full length, which may exceed `cap`. `none` if unset.
export fn shifty_setting(h: *Handle, key: [*:0]const u8, buf: [*]u8, cap: usize, len: *usize) Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = (h.store.setting(arena.allocator(), std.mem.span(key)) catch |e| return result(e)) orelse return .none;
    len.* = v.len;
    @memcpy(buf[0..@min(v.len, cap)], v[0..@min(v.len, cap)]);
    return .ok;
}

/// Sets a setting; a null `value` removes it.
export fn shifty_set_setting(h: *Handle, key: [*:0]const u8, value: ?[*:0]const u8, now: i64) Result {
    h.store.setSetting(std.mem.span(key), if (value) |v| std.mem.span(v) else null, now) catch |e| return result(e);
    return .ok;
}

// ── Timesheet ───────────────────────────────────────────────────────────────

/// What a timesheet shows for `[from, to)`: the entries and shifts
/// overlapping it, and every active client, project, and workspace to name
/// them.
const Timesheet = struct {
    entries: []const store.Entry,
    shifts: []const TimesheetShift,
    clients: []const store.Client,
    projects: []const store.Project,
    workspaces: []const store.Workspace,
    organizations: []const store.Organization,
};

/// A shift on the timesheet, with its breaks. `out_ts` is null while on it.
const TimesheetShift = struct {
    id: Uuid,
    in_ts: i64,
    out_ts: ?i64,
    target_secs: i64,
    breaks: []const TimesheetBreak,
};

/// A break on the timesheet. `name` and `icon` are its one-off break's, if
/// a one-off put it on the shift; null otherwise.
const TimesheetBreak = struct {
    id: Uuid,
    shift_id: Uuid,
    in_ts: i64,
    out_ts: ?i64,
    name: ?[]const u8 = null,
    icon: ?[]const u8 = null,
};

/// Writes the timesheet for `[from, to)` as UTF-8 JSON into a new buffer;
/// release it with `shifty_free`.
export fn shifty_timesheet_json(h: *Handle, from: i64, to: i64, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names: store.report.Names = store.report.Names.load(&h.store, a) catch |e| return result(e);
    const shifts = h.store.shiftsBetween(a, from, to) catch |e| return result(e);
    const one_offs = h.store.oneOffBreaks(a, from, to) catch |e| return result(e);
    const with_breaks = a.alloc(TimesheetShift, shifts.len) catch return .no_memory;
    for (shifts, with_breaks) |sh, *o| {
        const brks = h.store.breaks(a, sh.id) catch |e| return result(e);
        const named = a.alloc(TimesheetBreak, brks.len) catch return .no_memory;
        for (brks, named) |b, *n| {
            const one = store.sheet.oneOffOf(one_offs, b);
            n.* = .{
                .id = b.id,
                .shift_id = b.shift_id,
                .in_ts = b.in_ts,
                .out_ts = b.out_ts,
                .name = if (one) |x| x.name else null,
                .icon = if (one) |x| x.icon else null,
            };
        }
        o.* = .{
            .id = sh.id,
            .in_ts = sh.in_ts,
            .out_ts = sh.out_ts,
            .target_secs = sh.target_secs,
            .breaks = named,
        };
    }
    const sheet: Timesheet = .{
        .entries = h.store.entriesBetween(a, from, to) catch |e| return result(e),
        .shifts = with_breaks,
        .clients = names.clients,
        .projects = names.projects,
        .workspaces = names.workspaces,
        .organizations = names.organizations,
    };
    const json = std.json.Stringify.valueAlloc(gpa, sheet, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

/// The week against the weekly goal, as `shifty_week_goal_json` writes it.
const WeekGoal = struct {
    goal_secs: i64,
    worked_secs: i64,
    left_secs: i64,
    over_secs: i64,
    at_clock_out_secs: ?i64,
    meets_at: ?i64,
};

/// Writes how the week starting at local midnight `from` stands against the
/// weekly goal as UTF-8 JSON into a new buffer; release it with
/// `shifty_free`. `none` without a goal.
export fn shifty_week_goal_json(h: *Handle, from: i64, now: i64, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const week = store.sheet.Week.load(&h.store, a, store.sheet.weekDays(from, local.utcOffset)) catch |e| return result(e);
    const g = (week.goal(a, now) catch return .no_memory) orelse return .none;
    const json = std.json.Stringify.valueAlloc(gpa, WeekGoal{
        .goal_secs = g.secs,
        .worked_secs = g.worked,
        .left_secs = g.left(),
        .over_secs = g.over(),
        .at_clock_out_secs = g.at_clock_out,
        .meets_at = g.meets_at,
    }, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

fn writeJson(value: anytype, out: *?[*]u8, len: *usize) Result {
    const json = std.json.Stringify.valueAlloc(gpa, value, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

pub export fn shifty_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| gpa.free(p[0..len]);
}

pub fn optId(i: ?*const Id) ?Uuid {
    return if (i) |p| id(p.*) else null;
}

pub fn optStr(s: ?[*:0]const u8) ?[]const u8 {
    return if (s) |p| std.mem.span(p) else null;
}

/// Records time after the fact. Null ids leave it unassigned (a workspace
/// implies its project); a null note is none.
export fn shifty_add_entry(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, in_ts: i64, out_ts: i64, note: ?[*:0]const u8, out: *Id) Result {
    return addEntry(h, project_id, workspace_id, in_ts, out_ts, note, .work, out);
}

/// A meeting recorded after the fact, titled `title`.
export fn shifty_add_meeting(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, in_ts: i64, out_ts: i64, title: ?[*:0]const u8, out: *Id) Result {
    return addEntry(h, project_id, workspace_id, in_ts, out_ts, title, .meeting, out);
}

fn addEntry(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, in_ts: i64, out_ts: i64, note: ?[*:0]const u8, kind: store.EntryKind, out: *Id) Result {
    var tz_buf: local.TzBuf = undefined;
    const tz = local.tzName(h.threaded.io(), if (std.c.getenv("TZ")) |v| std.mem.span(v) else null, &tz_buf);
    const new = h.store.addEntry(
        .{ .project_id = optId(project_id), .workspace_id = optId(workspace_id), .source = .manual, .note = optStr(note), .kind = kind },
        .{ .ts = in_ts, .utc_offset_secs = local.utcOffset(in_ts), .tz = tz },
        out_ts,
    ) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

/// Makes an entry a meeting (`meeting` nonzero) or plain work.
export fn shifty_set_entry_kind(h: *Handle, entry_id: Id, meeting: i32, now: i64) Result {
    h.store.setEntryKind(id(entry_id), if (meeting != 0) .meeting else .work, now) catch |e| return result(e);
    return .ok;
}

/// Replaces an entry's project, times, and note. `running` nonzero keeps a
/// running entry running (`out_ts` is then ignored).
export fn shifty_edit_entry(h: *Handle, entry_id: Id, project_id: ?*const Id, workspace_id: ?*const Id, in_ts: i64, out_ts: i64, running: i32, note: ?[*:0]const u8, now: i64) Result {
    h.store.editEntry(id(entry_id), .{
        .project_id = optId(project_id),
        .workspace_id = optId(workspace_id),
        .in_ts = in_ts,
        .out_ts = if (running != 0) null else out_ts,
        .note = optStr(note),
    }, now) catch |e| return result(e);
    return .ok;
}

export fn shifty_delete_entry(h: *Handle, entry_id: Id, now: i64) Result {
    h.store.deleteEntry(id(entry_id), now) catch |e| return result(e);
    return .ok;
}

/// Brings back a deleted entry as it was.
export fn shifty_restore_entry(h: *Handle, entry_id: Id, now: i64) Result {
    h.store.restoreEntry(id(entry_id), now) catch |e| return result(e);
    return .ok;
}

/// Creates a project in `organization_id`, or the default organization
/// (the first shift one) when it's null.
export fn shifty_create_project(h: *Handle, name: [*:0]const u8, client_id: ?*const Id, color: ?[*:0]const u8, organization_id: ?*const Id, now: i64, out: *Id) Result {
    const new = h.store.createProject(.{
        .name = std.mem.span(name),
        .client_id = optId(client_id),
        .color = optStr(color),
        .organization_id = optId(organization_id),
    }, now) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

/// Moves a project, and its time, to another organization.
export fn shifty_move_project(h: *Handle, project_id: Id, organization_id: Id, now: i64) Result {
    h.store.moveProject(id(project_id), id(organization_id), now) catch |e| return result(e);
    return .ok;
}

// ── Organizations ───────────────────────────────────────────────────────────

fn tracking(t: i32) ?store.Tracking {
    return switch (t) {
        0 => .shift,
        1 => .auto,
        else => null,
    };
}

/// Writes every active organization, oldest first, as UTF-8 JSON into a new
/// buffer; release it with `shifty_free`.
export fn shifty_organizations_json(h: *Handle, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const orgs = h.store.organizations(arena.allocator()) catch |e| return result(e);
    const json = std.json.Stringify.valueAlloc(gpa, orgs, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

/// `tracking` is 0 for the shift, 1 for tracking itself (no shift).
export fn shifty_create_organization(h: *Handle, name: [*:0]const u8, tracking_kind: i32, color: ?[*:0]const u8, now: i64, out: *Id) Result {
    const t = tracking(tracking_kind) orelse return .mismatch;
    const new = h.store.createOrganization(.{ .name = std.mem.span(name), .tracking = t, .color = optStr(color) }, now) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

export fn shifty_edit_organization(h: *Handle, organization_id: Id, name: [*:0]const u8, tracking_kind: i32, color: ?[*:0]const u8, now: i64) Result {
    const t = tracking(tracking_kind) orelse return .mismatch;
    h.store.editOrganization(id(organization_id), .{ .name = std.mem.span(name), .tracking = t, .color = optStr(color) }, now) catch |e| return result(e);
    return .ok;
}

/// Deletes an organization, moving its projects to `move_to`.
export fn shifty_delete_organization(h: *Handle, organization_id: Id, move_to: Id, now: i64) Result {
    h.store.deleteOrganization(id(organization_id), id(move_to), now) catch |e| return result(e);
    return .ok;
}

/// Starts tracking now, stopping the running entry and ending a break in
/// progress. Null ids leave it unassigned (a workspace implies its project).
export fn shifty_start_entry(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, note: ?[*:0]const u8, now: i64, out: *Id) Result {
    return startEntry(h, project_id, workspace_id, note, null, now, .work, out);
}

/// Starts tracking at `in_ts` like `shifty_start_entry`, labeled with
/// `ticket` (like ABC-123, from where you're working) when `note` is NULL
/// or empty.
export fn shifty_start_ticket(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, note: ?[*:0]const u8, ticket: ?[*:0]const u8, in_ts: i64, out: *Id) Result {
    return startEntry(h, project_id, workspace_id, note, ticket, in_ts, .work, out);
}

/// Labels the running work with `ticket` from `at` (see
/// `Store.labelRunning`): a typed label stays. `none` if nothing changed.
export fn shifty_label_running(h: *Handle, ticket: [*:0]const u8, at: i64, now: i64) Result {
    const changed = h.store.labelRunning(std.mem.span(ticket), at, now) catch |e| return result(e);
    return if (changed) .ok else .none;
}

/// Sets the ticket you're on (see `Store.setTicket`): labels the running
/// work from `at`, over a typed label too; starts tracking the project
/// given (or none) if nothing runs; switches to it if it's another
/// project. Writes the labeled entry's id. `conflict` for a ticket that
/// can't be one, or during a meeting.
export fn shifty_set_ticket(h: *Handle, ticket: [*:0]const u8, project_id: ?*const Id, workspace_id: ?*const Id, at: i64, now: i64, out: *Id) Result {
    var tz_buf: local.TzBuf = undefined;
    const tz = local.tzName(h.threaded.io(), if (std.c.getenv("TZ")) |v| std.mem.span(v) else null, &tz_buf);
    const target: ?store.Target = if (optId(project_id)) |p| .{ .project_id = p, .workspace_id = optId(workspace_id) } else null;
    const entry = h.store.setTicket(std.mem.span(ticket), target, .menubar, .{ .ts = at, .utc_offset_secs = local.utcOffset(at), .tz = tz }, now) catch |e| return result(e);
    out.* = .{ .bytes = entry.bytes };
    return .ok;
}

/// Completes a ticket: the running work it labels loses the label from
/// `at`. `not_found` if it isn't a ticket you've had.
export fn shifty_complete_ticket(h: *Handle, ticket: [*:0]const u8, at: i64, now: i64) Result {
    h.store.completeTicket(std.mem.span(ticket), at, now) catch |e| return result(e);
    return .ok;
}

/// Opens a completed ticket again, labeling nothing.
export fn shifty_reopen_ticket(h: *Handle, ticket: [*:0]const u8, now: i64) Result {
    h.store.reopenTicket(std.mem.span(ticket), now) catch |e| return result(e);
    return .ok;
}

/// Renames a ticket, for a typo; into one you have, the two become one.
/// `not_found` if `old` isn't a ticket you've had; `conflict` if `new`
/// can't be one.
export fn shifty_rename_ticket(h: *Handle, old: [*:0]const u8, new: [*:0]const u8, now: i64) Result {
    h.store.renameTicket(std.mem.span(old), std.mem.span(new), now) catch |e| return result(e);
    return .ok;
}

/// Takes a ticket off the list; its work keeps the label as plain text.
export fn shifty_forget_ticket(h: *Handle, ticket: [*:0]const u8, now: i64) Result {
    h.store.forgetTicket(std.mem.span(ticket), now) catch |e| return result(e);
    return .ok;
}

/// Labels an entry with `ticket`, or with null takes its ticket off.
/// `conflict` for a meeting or a ticket that can't be one.
export fn shifty_set_entry_ticket(h: *Handle, entry_id: Id, ticket: ?[*:0]const u8, now: i64) Result {
    h.store.setEntryTicket(id(entry_id), optStr(ticket), now) catch |e| return result(e);
    return .ok;
}

/// A week's focus, as `shifty_week_focus_json` writes it.
const WeekFocus = struct {
    days: [7]store.focus.Day,
    tickets: []const store.focus.WeekTicket,
};

/// Writes focus for the week starting at local midnight `from`, for one
/// organization (null: all), as UTF-8 JSON into a new buffer: each day's
/// figures and the week's tickets (see `store.focus`). Release it with
/// `shifty_free`.
export fn shifty_week_focus_json(h: *Handle, from: i64, organization_id: ?*const Id, now: i64, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const week = store.sheet.Week.loadFor(&h.store, a, store.sheet.weekDays(from, local.utcOffset), optId(organization_id)) catch |e| return result(e);
    const all = h.store.tickets(a, now, std.math.maxInt(u32)) catch |e| return result(e);
    return writeJson(WeekFocus{
        .days = store.focus.weekDays(a, week, now) catch return .no_memory,
        .tickets = store.focus.weekTickets(a, week, all, now) catch return .no_memory,
    }, out, len);
}

/// Writes the open tickets, last worked on first, then up to `done` of the
/// completed ones, last completed first, as a UTF-8 JSON array of
/// {"number","created_ts","done_ts","seconds","last_ts"} into a new buffer;
/// release it with `shifty_free`.
export fn shifty_tickets_json(h: *Handle, now: i64, done: i32, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = h.store.tickets(arena.allocator(), now, @intCast(@max(done, 0))) catch |e| return result(e);
    return writeJson(list, out, len);
}

/// Starts a meeting titled `title` at `in_ts`, when the call began: the
/// running entry stops there, as `shifty_start_entry` stops it now.
export fn shifty_start_meeting(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, title: ?[*:0]const u8, in_ts: i64, out: *Id) Result {
    return startEntry(h, project_id, workspace_id, title, null, in_ts, .meeting, out);
}

/// Starts work on a project at `in_ts` as a layer over the meeting
/// `meeting_id` (the call's first entry), or, with `meeting` nonzero, picks
/// the call up again (its project and title; the ids given are ignored).
/// The running entry stops there. `not_found` unless `meeting_id` is a
/// meeting; `conflict` for work over a meeting that needs your attention.
export fn shifty_start_in_meeting(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, meeting_id: Id, meeting: i32, in_ts: i64, out: *Id) Result {
    var tz_buf: local.TzBuf = undefined;
    const tz = local.tzName(h.threaded.io(), if (std.c.getenv("TZ")) |v| std.mem.span(v) else null, &tz_buf);
    const new = h.store.startInMeeting(
        .{ .project_id = optId(project_id), .workspace_id = optId(workspace_id), .source = .menubar, .kind = if (meeting != 0) .meeting else .work },
        id(meeting_id),
        .{ .ts = in_ts, .utc_offset_secs = local.utcOffset(in_ts), .tz = tz },
    ) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

/// Marks a meeting (the whole call) as needing your attention, so nothing
/// layers over it, or not. `not_found` unless it's a meeting.
export fn shifty_set_meeting_focus(h: *Handle, entry_id: Id, on: i32, now: i64) Result {
    h.store.setMeetingFocus(id(entry_id), on != 0, now) catch |e| return result(e);
    return .ok;
}

fn startEntry(h: *Handle, project_id: ?*const Id, workspace_id: ?*const Id, note: ?[*:0]const u8, ticket: ?[*:0]const u8, ts: i64, kind: store.EntryKind, out: *Id) Result {
    var tz_buf: local.TzBuf = undefined;
    const tz = local.tzName(h.threaded.io(), if (std.c.getenv("TZ")) |v| std.mem.span(v) else null, &tz_buf);
    const new = h.store.startEntry(
        .{ .project_id = optId(project_id), .workspace_id = optId(workspace_id), .source = .menubar, .note = optStr(note), .kind = kind, .ticket = optStr(ticket) },
        .{ .ts = ts, .utc_offset_secs = local.utcOffset(ts), .tz = tz },
    ) catch |e| return result(e);
    out.* = .{ .bytes = new.bytes };
    return .ok;
}

/// Stops the running entry; `none` if nothing was running.
export fn shifty_stop_entry(h: *Handle, now: i64) Result {
    const stopped = h.store.stopEntry(now) catch |e| return result(e);
    return if (stopped == null) .none else .ok;
}

export fn shifty_edit_project(h: *Handle, project_id: Id, name: [*:0]const u8, client_id: ?*const Id, color: ?[*:0]const u8, now: i64) Result {
    h.store.editProject(id(project_id), .{ .name = std.mem.span(name), .client_id = optId(client_id), .color = optStr(color) }, now) catch |e| return result(e);
    return .ok;
}

export fn shifty_delete_project(h: *Handle, project_id: Id, now: i64) Result {
    h.store.deleteProject(id(project_id), now) catch |e| return result(e);
    return .ok;
}

/// Every active project with what it's used for, to manage them.
const Projects = struct {
    projects: []const store.Project,
    clients: []const store.Client,
    workspaces: []const store.Workspace,
    usage: []const Store.ProjectUsage,
    organizations: []const store.Organization,
};

/// Writes every active project, client, and workspace, and each project's
/// usage, as UTF-8 JSON into a new buffer; release it with `shifty_free`.
export fn shifty_projects_json(h: *Handle, now: i64, out: *?[*]u8, len: *usize) Result {
    out.* = null;
    len.* = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names: store.report.Names = store.report.Names.load(&h.store, a) catch |e| return result(e);
    const value: Projects = .{
        .projects = names.projects,
        .clients = names.clients,
        .workspaces = names.workspaces,
        .usage = h.store.projectUsage(a, now) catch |e| return result(e),
        .organizations = names.organizations,
    };
    const json = std.json.Stringify.valueAlloc(gpa, value, .{}) catch return .no_memory;
    out.* = json.ptr;
    len.* = json.len;
    return .ok;
}

const testing = std.testing;

test "C API - shift, breaks, alarms, settings" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var shift: Shift = undefined;
    try testing.expectEqual(Result.none, shifty_current_shift(s, &shift));
    var shift_id: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_shift(s, 1000, 8 * 3600, 0, &shift_id));
    try testing.expectEqual(Result.conflict, shifty_start_shift(s, 1000, 8 * 3600, 0, &shift_id));
    try testing.expectEqual(Result.ok, shifty_edit_shift(s, shift_id, 900, 7 * 3600, 1001));
    try testing.expectEqual(Result.ok, shifty_current_shift(s, &shift));
    try testing.expectEqual(900, shift.in_ts);
    try testing.expectEqual(7 * 3600, shift.target_secs);

    const b: Id = .{ .bytes = @splat(7) };
    try testing.expectEqual(Result.ok, shifty_put_break(s, b, shift_id, 2000, 0, 1, 2000));
    var brks: [1]Break = undefined;
    var n: usize = 0;
    try testing.expectEqual(Result.ok, shifty_breaks(s, shift_id, &brks, 0, &n));
    try testing.expectEqual(1, n);
    try testing.expectEqual(Result.ok, shifty_breaks(s, shift_id, &brks, 1, &n));
    try testing.expectEqual(1, brks[0].running);

    const rule: AlarmRule = .{ .id = .{ .bytes = @splat(9) }, .kind = .at_time, .enabled = 1, .value = 3600, .preset_id = no_id };
    try testing.expectEqual(Result.ok, shifty_put_alarm_rule(s, rule, 0));
    var rules: [2]AlarmRule = undefined;
    try testing.expectEqual(Result.ok, shifty_alarm_rules(s, &rules, 2, &n));
    try testing.expectEqual(1, n);
    try testing.expectEqual(AlarmKind.at_time, rules[0].kind);
    try testing.expectEqual(Result.ok, shifty_delete_alarm_rule(s, rule.id, 1));
    try testing.expectEqual(Result.not_found, shifty_delete_alarm_rule(s, rule.id, 2));

    var buf: [4]u8 = undefined;
    try testing.expectEqual(Result.none, shifty_setting(s, "clock_out_link", &buf, buf.len, &n));
    try testing.expectEqual(Result.ok, shifty_set_setting(s, "clock_out_link", "https://x.y", 0));
    try testing.expectEqual(Result.ok, shifty_setting(s, "clock_out_link", &buf, buf.len, &n));
    try testing.expectEqual(11, n);
    try testing.expectEqualStrings("http", &buf);

    try testing.expectEqual(Result.ok, shifty_end_shift(s, 5000));
    try testing.expectEqual(Result.none, shifty_end_shift(s, 5001));
}

test "C API - timesheet JSON and entry edits" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var web: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "web", null, "#ff8800", null, 0, &web));
    var e: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_add_entry(s, &web, null, 3600, 7200, "standup", &e));
    try testing.expectEqual(Result.conflict, shifty_add_entry(s, null, null, 7200, 3600, null, &e));
    try testing.expectEqual(Result.ok, shifty_edit_entry(s, e, &web, null, 3600, 5400, 0, null, 10));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_timesheet_json(s, 0, 86400, &ptr, &len));
    defer shifty_free(ptr, len);
    const json = ptr.?[0..len];

    const Parsed = struct {
        entries: []const struct { id: []const u8, project_id: ?[]const u8, in_ts: i64, out_ts: ?i64, source: []const u8, note: ?[]const u8 },
        projects: []const struct { id: []const u8, name: []const u8, color: ?[]const u8 },
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqual(1, v.entries.len);
    try testing.expectEqual(5400, v.entries[0].out_ts.?);
    try testing.expectEqualStrings("manual", v.entries[0].source);
    try testing.expectEqual(null, v.entries[0].note);
    try testing.expectEqualStrings(&Uuid.toStr(.{ .bytes = web.bytes }), v.entries[0].project_id.?);
    try testing.expectEqualStrings("web", v.projects[0].name);
    try testing.expectEqualStrings("#ff8800", v.projects[0].color.?);

    try testing.expectEqual(Result.ok, shifty_delete_entry(s, e, 20));
    try testing.expectEqual(Result.not_found, shifty_delete_entry(s, e, 21));
}

test "C API - weekly goal JSON" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.none, shifty_week_goal_json(s, 0, 3 * 3600, &ptr, &len));
    try testing.expectEqual(null, ptr);

    try testing.expectEqual(Result.ok, shifty_set_setting(s, "weekly_goal_secs", "28800", 0));
    var open: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_shift(s, 3600, 4 * 3600, 0, &open));
    try testing.expectEqual(Result.ok, shifty_week_goal_json(s, 0, 3 * 3600, &ptr, &len));
    defer shifty_free(ptr, len);
    const parsed = try std.json.parseFromSlice(WeekGoal, testing.allocator, ptr.?[0..len], .{});
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqual(8 * 3600, v.goal_secs);
    try testing.expectEqual(2 * 3600, v.worked_secs);
    try testing.expectEqual(6 * 3600, v.left_secs);
    try testing.expectEqual(0, v.over_secs);
    try testing.expectEqual(4 * 3600, v.at_clock_out_secs.?);
    try testing.expectEqual(9 * 3600, v.meets_at.?);
}

test "C API - shifts on the timesheet" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var past: Id = undefined;
    try testing.expectEqual(Result.conflict, shifty_add_shift(s, 7200, 3600, &past));
    try testing.expectEqual(Result.ok, shifty_add_shift(s, 3600, 7 * 3600, &past));
    const lunch: Id = .{ .bytes = Uuid.v7(testing.io).bytes };
    try testing.expectEqual(Result.ok, shifty_put_break(s, lunch, past, 3 * 3600, 3 * 3600 + 1800, 0, 0));
    try testing.expectEqual(Result.ok, shifty_set_shift_times(s, past, 1800, 7 * 3600, 0));
    var open: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_shift(s, 10 * 3600, 8 * 3600, 0, &open));
    try testing.expectEqual(Result.not_found, shifty_set_shift_times(s, open, 10 * 3600, 11 * 3600, 0));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_timesheet_json(s, 0, 86400, &ptr, &len));
    defer shifty_free(ptr, len);
    const Parsed = struct {
        shifts: []const struct {
            id: []const u8,
            in_ts: i64,
            out_ts: ?i64,
            breaks: []const struct { in_ts: i64, out_ts: ?i64 },
        },
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, ptr.?[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqual(2, v.shifts.len);
    try testing.expectEqual(1800, v.shifts[0].in_ts);
    try testing.expectEqual(7 * 3600, v.shifts[0].out_ts.?);
    try testing.expectEqual(1, v.shifts[0].breaks.len);
    try testing.expectEqual(null, v.shifts[1].out_ts);

    try testing.expectEqual(Result.ok, shifty_delete_shift(s, past, 0));
    try testing.expectEqual(Result.not_found, shifty_delete_shift(s, past, 0));
}

test "C API - manage projects" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var web: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "web", null, null, null, 0, &web));
    var e: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_add_entry(s, &web, null, 3600, 7200, null, &e));
    try testing.expectEqual(Result.ok, shifty_edit_project(s, web, "Website", null, "#3b82f6", 1));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_projects_json(s, 10000, &ptr, &len));
    const Parsed = struct {
        projects: []const struct { name: []const u8, color: ?[]const u8 },
        usage: []const struct { project_id: []const u8, entries: i64, seconds: i64, last_ts: i64 },
    };
    {
        defer shifty_free(ptr, len);
        const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, ptr.?[0..len], .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testing.expectEqualStrings("Website", parsed.value.projects[0].name);
        try testing.expectEqualStrings("#3b82f6", parsed.value.projects[0].color.?);
        try testing.expectEqual(3600, parsed.value.usage[0].seconds);
        try testing.expectEqualStrings(&Uuid.toStr(.{ .bytes = web.bytes }), parsed.value.usage[0].project_id);
    }

    try testing.expectEqual(Result.ok, shifty_delete_project(s, web, 2));
    try testing.expectEqual(Result.not_found, shifty_delete_project(s, web, 3));
    try testing.expectEqual(Result.not_found, shifty_edit_project(s, web, "x", null, null, 3));
}

test "C API - start and stop tracking" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var web: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "web", null, null, null, 0, &web));
    var first: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_entry(s, null, null, null, 1000, &first));
    var second: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_entry(s, &web, null, "api", 2000, &second));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const running = (try s.store.runningEntry(arena.allocator())).?;
    try testing.expect(running.id.eql(.{ .bytes = second.bytes }));
    try testing.expect(running.project_id.?.eql(.{ .bytes = web.bytes }));
    try testing.expectEqual(.menubar, running.source);

    try testing.expectEqual(Result.ok, shifty_stop_entry(s, 3000));
    try testing.expectEqual(Result.none, shifty_stop_entry(s, 3001));
}

test "C API - meetings" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var web: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "web", null, null, null, 0, &web));
    var work: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_entry(s, &web, null, null, 1000, &work));
    // The call began at 1500; it's noticed later.
    var call: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_meeting(s, &web, null, "Stand up", 1500, &call));
    try testing.expectEqual(Result.ok, shifty_stop_entry(s, 2400));
    var planning: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_add_meeting(s, &web, null, 3000, 3600, "Planning", &planning));
    try testing.expectEqual(Result.ok, shifty_set_entry_kind(s, work, 1, 4000));
    try testing.expectEqual(Result.ok, shifty_set_entry_kind(s, work, 0, 4001));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_timesheet_json(s, 0, 86400, &ptr, &len));
    defer shifty_free(ptr, len);
    const Parsed = struct {
        entries: []const struct { in_ts: i64, out_ts: ?i64, note: ?[]const u8, kind: []const u8 },
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, ptr.?[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const entries = parsed.value.entries;
    try testing.expectEqual(3, entries.len);
    try testing.expectEqualStrings("work", entries[0].kind);
    try testing.expectEqual(1500, entries[0].out_ts.?);
    try testing.expectEqualStrings("meeting", entries[1].kind);
    try testing.expectEqualStrings("Stand up", entries[1].note.?);
    try testing.expectEqual(2400, entries[1].out_ts.?);
    try testing.expectEqualStrings("meeting", entries[2].kind);
    try testing.expectEqualStrings("Planning", entries[2].note.?);
}

test "C API - tickets set, listed, and completed" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;
    var project: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "Billing", null, null, null, 0, &project));
    var entry: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_set_ticket(s, "abc-1", &project, null, 0, 0, &entry));
    try testing.expectEqual(Result.conflict, shifty_set_ticket(s, "a b", null, null, 10, 10, &entry));

    var out: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_tickets_json(s, 600, 0, &out, &len));
    defer shifty_free(out, len);
    const parsed = try std.json.parseFromSlice([]const struct { number: []const u8, seconds: i64, done_ts: ?i64 }, testing.allocator, out.?[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(1, parsed.value.len);
    try testing.expectEqualStrings("ABC-1", parsed.value[0].number);
    try testing.expectEqual(600, parsed.value[0].seconds);

    try testing.expectEqual(Result.ok, shifty_complete_ticket(s, "ABC-1", 600, 600));
    try testing.expectEqual(Result.not_found, shifty_complete_ticket(s, "XYZ-1", 600, 600));
    try testing.expectEqual(Result.ok, shifty_reopen_ticket(s, "ABC-1", 700));
}

test "C API - ticket labels" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var billing: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "billing", null, null, null, 0, &billing));
    try testing.expectEqual(Result.none, shifty_label_running(s, "ABC-1", 0, 0));

    var entry: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_ticket(s, &billing, null, null, "ABC-1", 0, &entry));
    try testing.expectEqual(Result.none, shifty_label_running(s, "ABC-1", 600, 600));
    try testing.expectEqual(Result.ok, shifty_label_running(s, "ABC-2", 600, 600));
    try testing.expectEqual(Result.conflict, shifty_label_running(s, " ", 700, 700));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_timesheet_json(s, 0, 86400, &ptr, &len));
    defer shifty_free(ptr, len);
    const Parsed = struct {
        entries: []const struct { note: ?[]const u8, ticket: ?[]const u8, out_ts: ?i64 },
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, ptr.?[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const entries = parsed.value.entries;
    try testing.expectEqual(2, entries.len);
    try testing.expectEqualStrings("ABC-1", entries[0].note.?);
    try testing.expectEqual(600, entries[0].out_ts.?);
    try testing.expectEqualStrings("ABC-2", entries[1].ticket.?);
}

test "C API - work over a meeting, and focus" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var company: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "company", null, null, null, 0, &company));
    var app: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "app", null, null, null, 0, &app));
    var call: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_meeting(s, &company, null, "All hands", 1000, &call));
    var layer: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_in_meeting(s, &app, null, call, 0, 1600, &layer));
    var back: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_in_meeting(s, null, null, call, 1, 2200, &back));
    try testing.expectEqual(Result.ok, shifty_set_meeting_focus(s, back, 1, 2300));
    try testing.expectEqual(Result.conflict, shifty_start_in_meeting(s, &app, null, call, 0, 2400, &layer));
    try testing.expectEqual(Result.not_found, shifty_set_meeting_focus(s, .{ .bytes = @splat(7) }, 1, 2400));
    try testing.expectEqual(Result.ok, shifty_stop_entry(s, 2800));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_timesheet_json(s, 0, 86400, &ptr, &len));
    defer shifty_free(ptr, len);
    const Parsed = struct {
        entries: []const struct { kind: []const u8, meeting_id: ?[]const u8, focus: bool },
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, ptr.?[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const entries = parsed.value.entries;
    try testing.expectEqual(3, entries.len);
    try testing.expectEqual(null, entries[0].meeting_id);
    try testing.expect(entries[0].focus);
    try testing.expectEqualStrings("work", entries[1].kind);
    const call_str = id(call).toStr();
    try testing.expectEqualStrings(&call_str, entries[1].meeting_id.?);
    try testing.expect(!entries[1].focus);
    try testing.expectEqualStrings("meeting", entries[2].kind);
    try testing.expect(entries[2].focus);
}

test "C API - break presets" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    const class: BreakPreset = .{
        .id = .{ .bytes = @splat(3) },
        .kind = .scheduled,
        .enabled = 1,
        .weekdays = 0b1111111,
        .clock_link = 0,
        .start_secs = 11 * 3600,
        .end_secs = 14 * 3600,
        .earliest_secs = 0,
        .latest_secs = 0,
        .minimum_secs = 0,
    };
    try testing.expectEqual(Result.ok, shifty_put_break_preset(s, class, "Class", "graduationcap", 0));
    var bad = class;
    bad.end_secs = 10 * 3600;
    try testing.expectEqual(Result.conflict, shifty_put_break_preset(s, bad, "Class", null, 0));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_break_presets_json(s, &ptr, &len));
    const Parsed = []const struct {
        id: []const u8,
        name: []const u8,
        kind: PresetKind,
        enabled: bool,
        weekdays: i64,
        icon: ?[]const u8,
        clock_link: bool,
        start_secs: ?i64,
        earliest_secs: ?i64,
    };
    {
        defer shifty_free(ptr, len);
        const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, ptr.?[0..len], .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testing.expectEqual(2, parsed.value.len);
        try testing.expectEqualStrings("Lunch", parsed.value[0].name);
        try testing.expectEqual(PresetKind.window, parsed.value[0].kind);
        try testing.expectEqual(3 * 3600, parsed.value[0].earliest_secs.?);
        try testing.expectEqual(null, parsed.value[0].icon);
        try testing.expect(parsed.value[0].clock_link);
        try testing.expectEqualStrings("Class", parsed.value[1].name);
        try testing.expectEqual(11 * 3600, parsed.value[1].start_secs.?);
        try testing.expectEqual(null, parsed.value[1].earliest_secs);
        try testing.expectEqualStrings("graduationcap", parsed.value[1].icon.?);
        try testing.expect(!parsed.value[1].clock_link);
    }

    // Every day, so whatever the zone, clocking in at 9 local gets class.
    var day: i64 = std.time.s_per_day * 30;
    day -= local.utcOffset(day);
    var brks: [2]Interval = undefined;
    var n: usize = 0;
    try testing.expectEqual(Result.ok, shifty_scheduled_breaks(s, day + 9 * 3600, 8 * 3600, &brks, 2, &n));
    try testing.expectEqual(1, n);
    try testing.expectEqual(day + 11 * 3600, brks[0].in_ts);

    var shift_id: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_start_shift(s, day + 9 * 3600, 8 * 3600, 1, &shift_id));
    var stored: [2]Break = undefined;
    try testing.expectEqual(Result.ok, shifty_breaks(s, shift_id, &stored, 2, &n));
    try testing.expectEqual(1, n);

    const rule: AlarmRule = .{ .id = .{ .bytes = @splat(4) }, .kind = .before_break, .enabled = 1, .value = 10, .preset_id = no_id };
    try testing.expectEqual(Result.ok, shifty_put_alarm_rule(s, rule, 0));
    var rules: [1]AlarmRule = undefined;
    try testing.expectEqual(Result.ok, shifty_alarm_rules(s, &rules, 1, &n));
    try testing.expectEqual(AlarmKind.before_break, rules[0].kind);
    try testing.expectEqual(10, rules[0].value);

    try testing.expectEqual(Result.ok, shifty_delete_break_preset(s, class.id, 1));
    try testing.expectEqual(Result.not_found, shifty_delete_break_preset(s, class.id, 1));
}

test "C API - organizations, projects in them" {
    var h: ?*Handle = null;
    try testing.expectEqual(Result.ok, shifty_store_open(":memory:", &h));
    defer shifty_store_close(h);
    const s = h.?;

    var acme: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_organization(s, "Acme", 0, null, 0, &acme));
    try testing.expectEqual(Result.mismatch, shifty_create_organization(s, "Bad", 7, null, 0, &acme));
    var web: Id = undefined;
    try testing.expectEqual(Result.ok, shifty_create_project(s, "web", null, null, &acme, 0, &web));
    try testing.expectEqual(Result.ok, shifty_edit_organization(s, acme, "Acme Inc", 1, "#123456", 1));

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Result.ok, shifty_organizations_json(s, &ptr, &len));
    const orgs = ptr.?[0..len];
    defer shifty_free(ptr, len);
    try testing.expect(std.mem.indexOf(u8, orgs, "\"name\":\"Work\",\"tracking\":\"shift\"") != null);
    try testing.expect(std.mem.indexOf(u8, orgs, "\"name\":\"Acme Inc\",\"tracking\":\"auto\",\"color\":\"#123456\"") != null);

    var pp: ?[*]u8 = null;
    var plen: usize = 0;
    try testing.expectEqual(Result.ok, shifty_projects_json(s, 0, &pp, &plen));
    defer shifty_free(pp, plen);
    const acme_str = (core.Uuid{ .bytes = acme.bytes }).toStr();
    const want = "\"organization_id\":\"" ++ acme_str ++ "\"";
    try testing.expect(std.mem.indexOf(u8, pp.?[0..plen], want) != null);
    try testing.expect(std.mem.indexOf(u8, pp.?[0..plen], "\"organizations\":[") != null);

    // Deleting moves its projects back to Work.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const work = (try s.store.organizations(arena.allocator()))[0].id;
    try testing.expectEqual(Result.conflict, shifty_delete_organization(s, acme, acme, 2));
    try testing.expectEqual(Result.ok, shifty_delete_organization(s, acme, .{ .bytes = work.bytes }, 2));
    try testing.expect((try s.store.projects(arena.allocator()))[0].organization_id.?.eql(work));
    try testing.expectEqual(Result.ok, shifty_move_project(s, web, .{ .bytes = work.bytes }, 3));
    try testing.expectEqual(Result.not_found, shifty_move_project(s, web, acme, 3));
}
