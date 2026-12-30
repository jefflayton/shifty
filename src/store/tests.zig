const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const io = testing.io;

const core = @import("core");
const Stamp = core.local.Stamp;

const store = @import("root.zig");
const Store = store.Store;
const sheet = store.sheet;

fn at(ts: i64) Stamp {
    return .{ .ts = ts, .utc_offset_secs = -5 * 3600, .tz = "America/Chicago" };
}

/// A file-backed store in a fresh tmp dir; the WAL tests need a real file.
const TmpDb = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !TmpDb {
        const tmp = testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/data/shifty.db", .{tmp.sub_path}, 0);
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TmpDb) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

test "open - creates parent dirs, migrates once, keeps replica id" {
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    var a: Store = try .open(io, tmp.path);
    const replica = try a.replicaId();
    a.deinit();

    var b: Store = try .open(io, tmp.path);
    defer b.deinit();
    try testing.expect(replica.eql(try b.replicaId()));
    var stmt = try b.db.prepare("PRAGMA user_version");
    defer stmt.deinit();
    try testing.expect(try stmt.step());
    try testing.expectEqual(14, stmt.int(0));
}

test "open - lunch alarms migration keeps existing rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    // A database as the first schema left it, with a rule in it.
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(tmp.path).?) catch {};
    const db: store.sqlite.Db = try .open(tmp.path);
    try db.execScript(@embedFile("migrations/0001_init.sql"));
    try db.execScript("PRAGMA user_version = 1");
    try db.execScript(
        \\INSERT INTO alarm_rules (id, kind, minutes, enabled, created_ts, updated_ts)
        \\VALUES (x'0102030405060708090a0b0c0d0e0f10', 'before_clock_out', 15, 0, 1, 1)
    );
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    const rules = try s.alarmRules(arena.allocator());
    try testing.expectEqual(1, rules.len);
    try testing.expectEqual(15, rules[0].trigger.before_clock_out);
    try testing.expect(!rules[0].enabled);
    _ = try s.addAlarmRule(.{ .before_break = 5 }, 2);
}

test "open - shared links migration keeps links, removed ones too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    // A database as migration 0005 left it, with a link and a removed one.
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(tmp.path).?) catch {};
    const db: store.sqlite.Db = try .open(tmp.path);
    inline for (.{ "0001_init", "0002_lunch_alarms", "0003_break_presets", "0004_link_deletes", "0005_break_icons" }) |m|
        try db.execScript(@embedFile("migrations/" ++ m ++ ".sql"));
    try db.execScript("PRAGMA user_version = 5");
    try db.execScript(
        \\INSERT INTO projects (id, name, created_ts, updated_ts)
        \\VALUES (x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 'web', 1, 1),
        \\       (x'0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b', 'api', 1, 1);
        \\INSERT INTO links (id, provider, kind, external_id, project_id, created_ts, updated_ts, deleted_ts)
        \\VALUES (x'01010101010101010101010101010101', 'git', 'remote', 'github.com/o/web',
        \\        x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 2, 2, NULL),
        \\       (x'02020202020202020202020202020202', 'app', 'bundle', 'com.example.old',
        \\        x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 3, 4, 4);
    );
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    const web: core.Uuid = .{ .bytes = @splat(0x0a) };
    const api: core.Uuid = .{ .bytes = @splat(0x0b) };
    try testing.expectEqual(1, (try s.links(a)).len);
    try testing.expect((try s.resolveLink("git", "remote", "github.com/o/web")).?.project_id.eql(web));
    try testing.expectEqual(null, try s.resolveLink("app", "bundle", "com.example.old"));
    // And a second project can link to the repo now.
    try s.link("git", "remote", "github.com/o/web", .{ .project_id = api }, 5);
    try testing.expectEqual(2, (try s.resolveLinks(a, "git", "remote", "github.com/o/web")).len);
}

/// A database as migration 0002 left it.
fn v2Db(path: [:0]const u8) !store.sqlite.Db {
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?) catch {};
    const db: store.sqlite.Db = try .open(path);
    try db.execScript(@embedFile("migrations/0001_init.sql"));
    try db.execScript(@embedFile("migrations/0002_lunch_alarms.sql"));
    try db.execScript("PRAGMA user_version = 2");
    return db;
}

test "open - break presets migration moves lunch into a window preset" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    const db = try v2Db(tmp.path);
    try db.execScript(
        \\INSERT INTO settings (key, value, updated_ts)
        \\VALUES ('lunch', '{"enabled":true,"earliest_mins":120,"latest_mins":240,"minimum_mins":45}', 7);
        \\INSERT INTO alarm_rules (id, kind, minutes, enabled, created_ts, updated_ts)
        \\VALUES (x'01010101010101010101010101010101', 'before_clock_out', 15, 1, 1, 1),
        \\       (x'02020202020202020202020202020202', 'lunch_opens', NULL, 1, 2, 2),
        \\       (x'03030303030303030303030303030303', 'before_lunch_closes', 10, 0, 3, 3);
    );
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    const presets = try s.breakPresets(a);
    try testing.expectEqual(1, presets.len);
    const lunch = presets[0];
    try testing.expectEqualStrings("Lunch", lunch.name);
    try testing.expect(lunch.enabled);
    try testing.expectEqual(store.BreakPreset.all_days, lunch.weekdays);
    try testing.expectEqual(2 * h, lunch.rule.window.earliest_secs);
    try testing.expectEqual(4 * h, lunch.rule.window.latest_secs);
    try testing.expectEqual(45 * 60, lunch.rule.window.minimum_secs);
    try testing.expectEqual(null, try s.setting(a, "lunch"));
    // Lunch is clocked out for, with the default icon.
    try testing.expectEqual(true, lunch.clock_link);
    try testing.expectEqual(null, lunch.icon);

    const rules = try s.alarmRules(a);
    try testing.expectEqual(3, rules.len);
    try testing.expectEqual(15, rules[0].trigger.before_clock_out);
    try testing.expect(rules[1].trigger.window_opens.eql(lunch.id));
    try testing.expectEqual(10, rules[2].trigger.before_window_closes.minutes);
    try testing.expect(rules[2].trigger.before_window_closes.preset_id.eql(lunch.id));
    try testing.expect(!rules[2].enabled);
}

test "open - break presets migration without a lunch setting adds lunch, off" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    const db = try v2Db(tmp.path);
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    const presets = try s.breakPresets(arena.allocator());
    try testing.expectEqual(1, presets.len);
    try testing.expect(!presets[0].enabled);
    try testing.expectEqual(3 * h, presets[0].rule.window.earliest_secs);
    try testing.expectEqual(5 * h, presets[0].rule.window.latest_secs);
    try testing.expectEqual(30 * 60, presets[0].rule.window.minimum_secs);
}

test "open - refuses a database from a newer Shifty" {
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    var a: Store = try .open(io, tmp.path);
    try a.db.execScript("PRAGMA user_version = 99");
    a.deinit();

    try testing.expectError(error.SchemaTooNew, Store.open(io, tmp.path));
}

test "organization - clients, projects, workspaces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const acme = try s.createClient("Acme", 100);
    const web = try s.createProject(.{ .name = "web", .client_id = acme, .color = "#ff8800" }, 100);
    _ = try s.createProject(.{ .name = "Admin" }, 100);
    _ = try s.createWorkspace(web, "main", 100);
    _ = try s.createWorkspace(web, "billing", 100);

    const cs = try s.clients(arena.allocator());
    try testing.expectEqual(1, cs.len);
    try testing.expectEqualStrings("Acme", cs[0].name);

    const ps = try s.projects(arena.allocator());
    try testing.expectEqual(2, ps.len);
    try testing.expectEqualStrings("Admin", ps[0].name);
    try testing.expectEqual(null, ps[0].client_id);
    try testing.expectEqualStrings("web", ps[1].name);
    try testing.expect(ps[1].client_id.?.eql(acme));
    try testing.expectEqualStrings("#ff8800", ps[1].color.?);

    const ws = try s.workspaces(arena.allocator(), web);
    try testing.expectEqual(2, ws.len);
    try testing.expectEqualStrings("billing", ws[0].name);
}

test "organization - dangling client is rejected" {
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const ghost: core.Uuid = .v7(io);
    try testing.expectError(error.Conflict, s.createProject(.{ .name = "x", .client_id = ghost }, 100));
}

test "entries - start stops the running one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const p = try s.createProject(.{ .name = "web" }, 0);
    const first = try s.startEntry(.{ .project_id = p, .source = .tui }, at(1000));
    const second = try s.startEntry(.{ .source = .menubar, .note = "standup" }, at(1600));

    const running = (try s.runningEntry(arena.allocator())).?;
    try testing.expect(running.id.eql(second));
    try testing.expectEqual(null, running.project_id);
    try testing.expectEqual(.menubar, running.source);
    try testing.expectEqualStrings("standup", running.note.?);
    try testing.expectEqualStrings("America/Chicago", running.tz.?);
    try testing.expectEqual(-5 * 3600, running.utc_offset_secs);

    try testing.expect((try s.stopEntry(2000)).?.eql(second));
    try testing.expectEqual(null, try s.runningEntry(arena.allocator()));
    try testing.expectEqual(null, try s.stopEntry(2100));

    const day = try s.entriesBetween(arena.allocator(), 0, 10_000);
    try testing.expectEqual(2, day.len);
    try testing.expect(day[0].id.eql(first));
    try testing.expectEqual(1600, day[0].out_ts.?);
    try testing.expect(day[0].project_id.?.eql(p));
    try testing.expectEqual(2000, day[1].out_ts.?);
}

test "entries - workspace implies its project" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const web = try s.createProject(.{ .name = "web" }, 0);
    const other = try s.createProject(.{ .name = "other" }, 0);
    const main = try s.createWorkspace(web, "main", 0);

    _ = try s.startEntry(.{ .workspace_id = main, .source = .cli }, at(100));
    const e = (try s.runningEntry(arena.allocator())).?;
    try testing.expect(e.project_id.?.eql(web));
    try testing.expect(e.workspace_id.?.eql(main));

    try testing.expectError(error.Mismatch, s.startEntry(.{ .project_id = other, .workspace_id = main, .source = .cli }, at(200)));
    // The failed start rolled back: the first entry is still running.
    try testing.expect((try s.runningEntry(arena.allocator())).?.id.eql(e.id));
}

test "entries - stopped the second it started is dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    _ = try s.startEntry(.{ .source = .tui }, at(500));
    try testing.expectEqual(null, try s.stopEntry(500));
    try testing.expectEqual(0, (try s.entriesBetween(arena.allocator(), 0, 1000)).len);
}

test "entries - entriesBetween is an overlap query" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    _ = try s.startEntry(.{ .source = .tui }, at(100));
    _ = try s.startEntry(.{ .source = .tui }, at(200));
    _ = try s.startEntry(.{ .source = .tui }, at(300)); // still running

    const a = arena.allocator();
    try testing.expectEqual(3, (try s.entriesBetween(a, 0, 1000)).len);
    try testing.expectEqual(2, (try s.entriesBetween(a, 150, 250)).len);
    try testing.expectEqual(1, (try s.entriesBetween(a, 250, 260)).len);
    try testing.expectEqual(1, (try s.entriesBetween(a, 5000, 6000)).len); // running
    try testing.expectEqual(0, (try s.entriesBetween(a, 0, 100)).len);
}

test "schema - only one running entry, even bypassing startEntry" {
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    _ = try s.startEntry(.{ .source = .tui }, at(100));
    const id: core.Uuid = .v7(io);
    const insert = s.db.exec(
        \\INSERT INTO entries (id, in_ts, utc_offset_secs, source, created_ts, updated_ts)
        \\VALUES (?, 200, 0, 'cli', 200, 200)
    , .{store.sqlite.Blob{ .bytes = &id.bytes }});
    try testing.expectError(error.Conflict, insert);
}

test "shared file - a second connection sees the running entry" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    var tui: Store = try .open(io, tmp.path);
    defer tui.deinit();
    var app: Store = try .open(io, tmp.path);
    defer app.deinit();

    const id = try tui.startEntry(.{ .source = .tui }, at(100));
    try testing.expect((try app.runningEntry(arena.allocator())).?.id.eql(id));

    _ = try app.stopEntry(200);
    try testing.expectEqual(null, try tui.runningEntry(arena.allocator()));
}

test "defaultPath" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const gpa = testing.allocator;

    try testing.expectError(error.NoHome, store.pathFor(gpa, &env, .release));

    try env.put("HOME", "/home/jeff");
    const home = try store.pathFor(gpa, &env, .release);
    defer gpa.free(home);
    const want = if (builtin.os.tag == .macos)
        "/home/jeff/Library/Application Support/Shifty/shifty.db"
    else
        "/home/jeff/.local/share/shifty/shifty.db";
    try testing.expectEqualStrings(want, home);

    // Builds that aren't releases keep off the real database.
    const dev = try store.pathFor(gpa, &env, .dev);
    defer gpa.free(dev);
    const want_dev = if (builtin.os.tag == .macos)
        "/home/jeff/Library/Application Support/Shifty Dev/shifty.db"
    else
        "/home/jeff/.local/share/shifty-dev/shifty.db";
    try testing.expectEqualStrings(want_dev, dev);

    try env.put("SHIFTY_DB", "/tmp/dev.db");
    const override = try store.pathFor(gpa, &env, .release);
    defer gpa.free(override);
    try testing.expectEqualStrings("/tmp/dev.db", override);
}

// ── Shifts and breaks ───────────────────────────────────────────────────────

const h = std.time.s_per_hour;

test "shifts - clock in, break, clock out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift_id = try s.startShift(8 * h, at(0));
    try testing.expectError(error.Conflict, s.startShift(8 * h, at(10)));

    const shift = (try s.currentShift(a)).?;
    try testing.expect(shift.id.eql(shift_id));
    try testing.expectEqualStrings("America/Chicago", shift.tz.?);
    try testing.expectEqual(8 * h, store.clockOut(shift, &.{}, 0));

    // A running break pushes clock out as it goes.
    _ = try s.startBreak(4 * h);
    try testing.expectError(error.Conflict, s.startBreak(4 * h + 10));
    try testing.expectEqual(8 * h + 600, store.clockOut(shift, try s.breaks(a, shift_id), 4 * h + 600));
    _ = (try s.endBreak(5 * h)).?;
    try testing.expectEqual(9 * h, store.clockOut(shift, try s.breaks(a, shift_id), 6 * h));

    try testing.expect((try s.endShift(9 * h)).?.eql(shift_id));
    try testing.expectEqual(null, try s.currentShift(a));
    try testing.expectError(error.NotFound, s.startBreak(10 * h));

    // Clocked out, so a new shift can start.
    _ = try s.startShift(8 * h, at(24 * h));
}

test "shifts - break shorter than a minute is dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift_id = try s.startShift(8 * h, at(0));
    _ = try s.startBreak(100);
    try testing.expectEqual(null, try s.endBreak(159));
    try testing.expectEqual(0, (try s.breaks(arena.allocator(), shift_id)).len);
}

test "shifts - break and clock out stop the running entry" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    _ = try s.startShift(8 * h, at(0));
    _ = try s.startEntry(.{ .source = .tui }, at(0));
    _ = try s.startBreak(2 * h);
    try testing.expectEqual(null, try s.runningEntry(a));
    _ = try s.endBreak(3 * h);

    _ = try s.startEntry(.{ .source = .tui }, at(3 * h));
    _ = try s.startBreak(5 * h); // left running
    _ = try s.endShift(9 * h);
    try testing.expectEqual(null, try s.runningEntry(a));

    const entries = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(2, entries.len);
    try testing.expectEqual(2 * h, entries[0].out_ts.?);
    try testing.expectEqual(5 * h, entries[1].out_ts.?);
}

test "shifts - edit, planned breaks, delete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift_id = try s.startShift(8 * h, at(9 * h));
    try s.editShift(shift_id, .{ .in_ts = 8 * h }, 9 * h);
    try s.editShift(shift_id, .{ .target_secs = 7 * h }, 9 * h);
    const shift = (try s.currentShift(a)).?;
    try testing.expectEqual(8 * h, shift.in_ts);
    try testing.expectEqual(7 * h, shift.target_secs);
    try testing.expectError(error.NotFound, s.editShift(.v7(io), .{ .target_secs = h }, 0));

    const lunch = try s.addBreak(shift_id, 12 * h, 13 * h, 9 * h);
    try testing.expectError(error.Conflict, s.addBreak(shift_id, 14 * h, 13 * h, 9 * h));
    try testing.expectEqual(16 * h, store.clockOut(shift, try s.breaks(a, shift_id), 9 * h));

    try s.editBreak(lunch, 12 * h, 12 * h + 1800, 9 * h);
    try testing.expectEqual(15 * h + 1800, store.clockOut(shift, try s.breaks(a, shift_id), 9 * h));

    try s.deleteBreak(lunch, 9 * h);
    try testing.expectError(error.NotFound, s.deleteBreak(lunch, 9 * h));
    try testing.expectEqual(0, (try s.breaks(a, shift_id)).len);
}

test "shifts - add after the fact, move, delete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    try testing.expectError(error.Conflict, s.addShift(at(17 * h), 9 * h));
    const past = try s.addShift(at(9 * h), 17 * h);
    _ = try s.addBreak(past, 12 * h, 12 * h + 1800, 18 * h);
    var shifts = try s.shiftsBetween(a, 0, 24 * h);
    try testing.expectEqual(1, shifts.len);
    try testing.expectEqual(8 * h, shifts[0].target_secs);
    try testing.expectEqual(17 * h, shifts[0].out_ts.?);
    // Adding one doesn't clock you in.
    try testing.expectEqual(null, try s.currentShift(a));

    try s.setShiftTimes(past, 8 * h, 16 * h, 18 * h);
    shifts = try s.shiftsBetween(a, 0, 24 * h);
    try testing.expectEqual(8 * h, shifts[0].in_ts);
    try testing.expectEqual(16 * h, shifts[0].out_ts.?);
    try testing.expectError(error.Conflict, s.setShiftTimes(past, 16 * h, 8 * h, 18 * h));

    // The open shift's clock out isn't known, so it can't be moved.
    const open = try s.startShift(8 * h, at(30 * h));
    try testing.expectError(error.NotFound, s.setShiftTimes(open, 30 * h, 31 * h, 31 * h));

    try s.deleteShift(past, 18 * h);
    try testing.expectError(error.NotFound, s.deleteShift(past, 18 * h));
    try testing.expectEqual(0, (try s.shiftsBetween(a, 0, 24 * h)).len);
    try testing.expectEqual(0, (try s.breaks(a, past)).len);

    try s.deleteShift(open, 31 * h);
    try testing.expectEqual(null, try s.currentShift(a));
}

test "shifts - restore brings back a deleted shift and its breaks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const past = try s.addShift(at(8 * h), 17 * h);
    const lunch: core.Uuid = .v7At(5, @splat(3));
    const coffee: core.Uuid = .v7At(6, @splat(3));
    try s.putBreak(lunch, past, 12 * h, 12 * h + 1800, 18 * h);
    try s.putBreak(coffee, past, 15 * h, 15 * h + 600, 18 * h);
    // Deleted on its own first, so it stays deleted.
    try s.deleteBreak(coffee, 19 * h);
    try s.deleteShift(past, 20 * h);

    try s.restoreShift(past, 21 * h);
    try testing.expectError(error.NotFound, s.restoreShift(past, 21 * h));
    const shifts = try s.shiftsBetween(a, 0, 24 * h);
    try testing.expectEqual(1, shifts.len);
    try testing.expectEqual(17 * h, shifts[0].out_ts.?);
    const breaks = try s.breaks(a, past);
    try testing.expectEqual(1, breaks.len);
    try testing.expect(breaks[0].id.eql(lunch));

    // An open shift comes back open, unless another is open by then.
    const open = try s.startShift(8 * h, at(30 * h));
    try s.deleteShift(open, 31 * h);
    const other = try s.startShift(8 * h, at(32 * h));
    try testing.expectError(error.Conflict, s.restoreShift(open, 33 * h));
    try s.deleteShift(other, 33 * h);
    try s.restoreShift(open, 34 * h);
    try testing.expect((try s.currentShift(a)).?.id.eql(open));
}

test "shifts - a forgotten shift closes at its clock out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift_id = try s.startShift(8 * h, at(0));
    _ = try s.startBreak(4 * h); // forgotten

    // Not stale yet: the running break still counts, so clock out is "now".
    try testing.expect(!try s.closeStaleShift(a, 10 * h));
    try testing.expect((try s.currentShift(a)) != null);

    // 12h after the forgotten break started it's dropped, but the shift's
    // plain 8h clock out isn't 12h past yet.
    try testing.expect(!try s.closeStaleShift(a, 16 * h + 1));
    try testing.expectEqual(0, (try s.breaks(a, shift_id)).len);
    try testing.expect((try s.currentShift(a)) != null);

    try testing.expect(try s.closeStaleShift(a, 20 * h + 1));
    try testing.expectEqual(null, try s.currentShift(a));
    const ended = try s.shiftsBetween(a, 0, 24 * h);
    try testing.expectEqual(1, ended.len);
    try testing.expectEqual(8 * h, ended[0].out_ts.?);

    try testing.expect(!try s.closeStaleShift(a, 40 * h));
}

// ── Break presets ──────────────────────────────────────────────────────────

/// Local midnight starting Tuesday, 6 January 1970, in `at`'s zone (UTC-5).
const tue = 5 * 24 * h + 5 * h;
const tue_thu = 0b0001010;

fn class(id: core.Uuid, weekdays: u7, start: i64, end: i64) store.BreakPreset {
    return .{
        .id = id,
        .name = "Class",
        .weekdays = weekdays,
        .rule = .{ .scheduled = .{ .start_secs = start, .end_secs = end } },
    };
}

test "break presets - put, list, edit, delete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    // A new store has the lunch window, off.
    var presets = try s.breakPresets(a);
    try testing.expectEqual(1, presets.len);
    try testing.expectEqualStrings("Lunch", presets[0].name);
    try testing.expect(!presets[0].enabled);
    const lunch_id = presets[0].id;

    const id: core.Uuid = .v7(io);
    try s.putBreakPreset(class(id, tue_thu, 11 * h, 14 * h), 1);
    var lunch = presets[0];
    lunch.enabled = true;
    lunch.rule.window.latest_secs = 6 * h;
    try s.putBreakPreset(lunch, 1);

    presets = try s.breakPresets(a);
    try testing.expectEqual(2, presets.len);
    try testing.expect(presets[0].id.eql(lunch_id));
    try testing.expect(presets[0].enabled);
    try testing.expectEqual(6 * h, presets[0].rule.window.latest_secs);
    try testing.expectEqualStrings("Class", presets[1].name);
    try testing.expectEqual(tue_thu, presets[1].weekdays);
    try testing.expectEqual(11 * h, presets[1].rule.scheduled.start_secs);
    try testing.expectEqual(14 * h, presets[1].rule.scheduled.end_secs);

    // Ends before it starts; a window that closes before it opens.
    try testing.expectError(error.Conflict, s.putBreakPreset(class(.v7(io), tue_thu, 14 * h, 11 * h), 2));
    lunch.rule.window.latest_secs = h;
    try testing.expectError(error.Conflict, s.putBreakPreset(lunch, 2));

    // Deleting a window deletes its alarms.
    const alarm = try s.addAlarmRule(.{ .window_opens = lunch_id }, 2);
    try s.deleteBreakPreset(lunch_id, 3);
    try testing.expectError(error.NotFound, s.deleteBreakPreset(lunch_id, 3));
    try testing.expectError(error.NotFound, s.setAlarmEnabled(alarm, false, 3));
    try s.deleteBreakPreset(id, 3);
    try testing.expectEqual(0, (try s.breakPresets(a)).len);
}

test "break presets - icons and clock links" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    // A new store's lunch offers the clock links, with the default icon.
    var lunch = (try s.breakPresets(a))[0];
    try testing.expectEqual(true, lunch.clock_link);
    try testing.expect(lunch.clockLink());
    try testing.expectEqual(null, lunch.icon);

    // Unset, a scheduled break doesn't; a window does.
    var c = class(.v7(io), tue_thu, 11 * h, 14 * h);
    try testing.expect(!c.clockLink());
    try testing.expect((store.BreakPreset{
        .id = .v7(io),
        .name = "Lunch",
        .rule = .{ .window = .{ .earliest_secs = 0, .latest_secs = h, .minimum_secs = 60 } },
    }).clockLink());

    c.icon = "graduationcap";
    c.clock_link = true;
    try s.putBreakPreset(c, 1);
    lunch.icon = "takeoutbag.and.cup.and.straw";
    lunch.clock_link = false;
    try s.putBreakPreset(lunch, 1);

    var presets = try s.breakPresets(a);
    try testing.expectEqualStrings("takeoutbag.and.cup.and.straw", presets[0].icon.?);
    try testing.expectEqual(false, presets[0].clock_link);
    try testing.expectEqualStrings("graduationcap", presets[1].icon.?);
    try testing.expectEqual(true, presets[1].clock_link);

    // Back to the default: none, or empty.
    lunch.icon = null;
    try s.putBreakPreset(lunch, 2);
    c.icon = "";
    try s.putBreakPreset(c, 2);
    presets = try s.breakPresets(a);
    try testing.expectEqual(null, presets[0].icon);
    try testing.expectEqual(null, presets[1].icon);
    // Editing other fields keeps the clock link as set.
    try testing.expectEqual(true, presets[1].clock_link);
}

test "break presets - clocking in adds the day's scheduled breaks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    try s.putBreakPreset(class(.v7(io), tue_thu, 11 * h, 14 * h), 0);
    var off = class(.v7(io), tue_thu, 15 * h, 15 * h + 900);
    off.enabled = false;
    try s.putBreakPreset(off, 0);
    // Turned on, but a window adds no break.
    var lunch = (try s.breakPresets(a))[0];
    lunch.enabled = true;
    try s.putBreakPreset(lunch, 0);

    // Tuesday at 9: class goes on the shift, and clock out moves to 8pm.
    const tuesday = try s.startShift(8 * h, at(tue + 9 * h));
    const brks = try s.breaks(a, tuesday);
    try testing.expectEqual(1, brks.len);
    try testing.expectEqual(tue + 11 * h, brks[0].in_ts);
    try testing.expectEqual(tue + 14 * h, brks[0].out_ts.?);
    const shift = (try s.currentShift(a)).?;
    try testing.expectEqual(tue + 20 * h, store.clockOut(shift, brks, tue + 9 * h));
    _ = try s.endShift(tue + 20 * h);

    // Wednesday: no class.
    const wednesday = try s.startShift(8 * h, at(tue + 24 * h + 9 * h));
    try testing.expectEqual(0, (try s.breaks(a, wednesday)).len);
    _ = try s.endShift(tue + 24 * h + 17 * h);

    // An empty shift, for a frontend that brings its own breaks.
    const bare = try s.startEmptyShift(8 * h, at(tue + 2 * 24 * h + 9 * h));
    try testing.expectEqual(0, (try s.breaks(a, bare)).len);
}

test "shifts - clocking back in the same day resumes the shift" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    // Tuesday 9 to 8, with class 11 to 2. Clocked out at 11 for class and
    // back at 2:05: the same shift, with the five minutes late as a break.
    try s.putBreakPreset(class(.v7(io), tue_thu, 11 * h, 14 * h), 0);
    const tuesday = try s.startShift(8 * h, at(tue + 9 * h));
    _ = try s.endShift(tue + 11 * h);
    try testing.expect((try s.startShift(8 * h, at(tue + 14 * h + 300))).eql(tuesday));
    var shift = (try s.currentShift(a)).?;
    try testing.expectEqual(tue + 9 * h, shift.in_ts);
    try testing.expectEqual(null, shift.out_ts);
    var brks = try s.breaks(a, tuesday);
    try testing.expectEqual(2, brks.len);
    try testing.expectEqual(tue + 11 * h, brks[0].in_ts);
    try testing.expectEqual(tue + 14 * h, brks[0].out_ts.?);
    try testing.expectEqual(tue + 14 * h, brks[1].in_ts);
    try testing.expectEqual(tue + 14 * h + 300, brks[1].out_ts.?);
    try testing.expectEqual(tue + 20 * h + 300, store.clockOut(shift, brks, tue + 15 * h));

    // Out before class and back after it: the gap around class is break
    // too, and class isn't counted twice. The menu bar's empty clock in
    // resumes as well.
    _ = try s.endShift(tue + 15 * h);
    try testing.expect((try s.startEmptyShift(8 * h, at(tue + 16 * h))).eql(tuesday));
    shift = (try s.currentShift(a)).?;
    brks = try s.breaks(a, tuesday);
    try testing.expectEqual(3, brks.len);
    try testing.expectEqual(tue + 21 * h + 300, store.clockOut(shift, brks, tue + 16 * h));

    // Back within a minute: nothing to record.
    _ = try s.endShift(tue + 17 * h);
    _ = try s.startShift(8 * h, at(tue + 17 * h + 30));
    try testing.expectEqual(3, (try s.breaks(a, tuesday)).len);

    // A shift worked in full, or one from another day, isn't resumed.
    _ = try s.endShift(tue + 21 * h + 300);
    const overtime = try s.startShift(h, at(tue + 22 * h));
    try testing.expect(!overtime.eql(tuesday));
    _ = try s.endShift(tue + 22 * h + 1800);
    const wednesday = try s.startShift(8 * h, at(tue + 33 * h));
    try testing.expect(!wednesday.eql(overtime));
    try testing.expectEqual(tue + 33 * h, (try s.currentShift(a)).?.in_ts);
}

test "break presets - the day's breaks are cut to the shift" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    try s.putBreakPreset(class(.v7(io), tue_thu, 11 * h, 14 * h), 0);
    try s.putBreakPreset(class(.v7(io), tue_thu, 8 * h, 9 * h), 0);
    // After a 4h shift starting at noon (with the rest of class) ends.
    try s.putBreakPreset(class(.v7(io), tue_thu, 19 * h, 20 * h), 0);

    // Clocking in at noon: class counts from noon, the 8am one is over.
    const planned = try s.scheduledBreaks(a, at(tue + 12 * h), 4 * h);
    try testing.expectEqual(1, planned.len);
    try testing.expectEqual(tue + 12 * h, planned[0].in_ts);
    try testing.expectEqual(tue + 14 * h, planned[0].out_ts);
}

test "break presets - a planned break stops the timer where it starts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    try s.putBreakPreset(class(.v7(io), tue_thu, 11 * h, 14 * h), 0);
    _ = try s.startShift(8 * h, at(tue + 9 * h));
    const work = try s.startEntry(.{ .source = .tui }, at(tue + 9 * h));

    // Before class nothing happens.
    try testing.expectEqual(null, try s.stopForBreaks(a, tue + 10 * h));
    // Looked at again mid-class, it ended when class began.
    try testing.expect((try s.stopForBreaks(a, tue + 12 * h)).?.eql(work));
    try testing.expectEqual(null, try s.runningEntry(a));
    try testing.expectEqual(tue + 11 * h, (try s.entriesBetween(a, tue, tue + 24 * h))[0].out_ts.?);

    // Started during class: you're working anyway, so it keeps running.
    _ = try s.startEntry(.{ .source = .tui }, at(tue + 12 * h));
    try testing.expectEqual(null, try s.stopForBreaks(a, tue + 13 * h));

    // Housekeeping does it too, for the CLI and TUI.
    _ = try s.stopEntry(tue + 13 * h);
    _ = try s.startEntry(.{ .source = .tui }, at(tue + 14 * h));
    _ = try s.addBreak((try s.currentShift(a)).?.id, tue + 15 * h, tue + 15 * h + 900, tue + 14 * h);
    _ = try s.closeStaleShift(a, tue + 15 * h + 60);
    try testing.expectEqual(null, try s.runningEntry(a));
}

// ── Alarms, settings, links ─────────────────────────────────────────────────

test "alarm rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const ten = try s.addAlarmRule(.{ .before_clock_out = 10 }, 0);
    const lunch = try s.addAlarmRule(.{ .at_time = 12 * h }, 0);
    try testing.expectError(error.Conflict, s.addAlarmRule(.{ .at_time = 25 * h }, 0));
    try testing.expectError(error.Conflict, s.addAlarmRule(.{ .before_clock_out = -1 }, 0));

    try s.setAlarmEnabled(lunch, false, 1);
    var rules = try s.alarmRules(a);
    try testing.expectEqual(2, rules.len);
    try testing.expect(rules[0].id.eql(ten));
    try testing.expectEqual(10, rules[0].trigger.before_clock_out);
    try testing.expect(rules[0].enabled);
    try testing.expectEqual(12 * h, rules[1].trigger.at_time);
    try testing.expect(!rules[1].enabled);

    const lunch_id = (try s.breakPresets(a))[0].id;
    const opens = try s.addAlarmRule(.{ .window_opens = lunch_id }, 1);
    const closing = try s.addAlarmRule(.{ .before_window_closes = .{ .minutes = 30, .preset_id = lunch_id } }, 1);
    try testing.expectError(error.Conflict, s.addAlarmRule(.{ .before_window_closes = .{ .minutes = -5, .preset_id = lunch_id } }, 1));
    // A window that isn't there.
    try testing.expectError(error.Conflict, s.addAlarmRule(.{ .window_opens = .v7(io) }, 1));
    rules = try s.alarmRules(a);
    try testing.expectEqual(4, rules.len);
    try testing.expect(rules[2].id.eql(opens));
    try testing.expect(rules[2].trigger.window_opens.eql(lunch_id));
    try testing.expectEqual(30, rules[3].trigger.before_window_closes.minutes);
    try s.putAlarmRule(.{ .id = closing, .trigger = .{ .before_window_closes = .{ .minutes = 15, .preset_id = lunch_id } }, .enabled = true }, 2);
    try testing.expectEqual(15, (try s.alarmRules(a))[3].trigger.before_window_closes.minutes);
    try s.deleteAlarmRule(opens, 2);
    try s.deleteAlarmRule(closing, 2);

    const before = try s.addAlarmRule(.{ .before_break = 10 }, 2);
    const back = try s.addAlarmRule(.{ .before_break_ends = 0 }, 2);
    try testing.expectError(error.Conflict, s.addAlarmRule(.{ .before_break = -1 }, 2));
    rules = try s.alarmRules(a);
    try testing.expectEqual(10, rules[2].trigger.before_break);
    try testing.expectEqual(0, rules[3].trigger.before_break_ends);
    try s.deleteAlarmRule(before, 2);
    try s.deleteAlarmRule(back, 2);

    try s.deleteAlarmRule(ten, 2);
    rules = try s.alarmRules(a);
    try testing.expectEqual(1, rules.len);
    try testing.expectError(error.NotFound, s.setAlarmEnabled(ten, true, 3));
}

test "settings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    try testing.expectEqual(null, try s.setting(a, "clock_out_link"));
    try s.setSetting("clock_out_link", "https://example.com", 0);
    try s.setSetting("clock_out_link", "https://example.com/clock", 1);
    try testing.expectEqualStrings("https://example.com/clock", (try s.setting(a, "clock_out_link")).?);
    try s.setSetting("clock_out_link", null, 2);
    try testing.expectEqual(null, try s.setting(a, "clock_out_link"));
}

test "links - resolve, re-point, validate" {
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const web = try s.createProject(.{ .name = "web" }, 0);
    const api = try s.createProject(.{ .name = "api" }, 0);
    const main = try s.createWorkspace(web, "main", 0);
    const situ_id = "01A0F5C4929E71CA888CD75111AC0F15";

    try testing.expectEqual(null, try s.resolveLink("situ", "project", situ_id));
    try s.link("situ", "project", situ_id, .{ .project_id = web, .workspace_id = main }, 0);
    var t = (try s.resolveLink("situ", "project", situ_id)).?;
    try testing.expect(t.project_id.eql(web));
    try testing.expect(t.workspace_id.?.eql(main));

    // Linking it to the same project again moves the link to the new
    // workspace (here, none); to another project, adds a link.
    try s.link("situ", "project", situ_id, .{ .project_id = web }, 1);
    t = (try s.resolveLink("situ", "project", situ_id)).?;
    try testing.expect(t.project_id.eql(web));
    try testing.expectEqual(null, t.workspace_id);

    try s.link("situ", "project", situ_id, .{ .project_id = api }, 1);
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const both = try s.resolveLinks(fba.allocator(), "situ", "project", situ_id);
    try testing.expectEqual(2, both.len);
    try testing.expect(both[0].project_id.eql(web));
    try testing.expect(both[1].project_id.eql(api));

    try testing.expectError(error.Mismatch, s.link("situ", "workspace", "x", .{ .project_id = api, .workspace_id = main }, 2));
    try testing.expectEqual(null, try s.resolveLink("situ", "workspace", "x"));
}

test "links - list, unlink, link again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const web = try s.createProject(.{ .name = "web" }, 0);
    const gone = try s.createProject(.{ .name = "gone" }, 0);
    try s.link("git", "remote", "github.com/o/web", .{ .project_id = web }, 0);
    try s.link("app", "bundle", "com.tinyspeck.slackmacgap", .{ .project_id = web }, 1);
    try s.link("folder", "path", "/old", .{ .project_id = gone }, 2);
    try s.deleteProject(gone, 3);

    var all = try s.links(a);
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("github.com/o/web", all[0].external_id);
    try testing.expectEqualStrings("app", all[1].provider);
    try testing.expect(all[1].target.project_id.eql(web));

    try s.unlink("git", "remote", "github.com/o/web", null, 4);
    try testing.expectEqual(null, try s.resolveLink("git", "remote", "github.com/o/web"));
    try testing.expectError(error.NotFound, s.unlink("git", "remote", "github.com/o/web", null, 5));
    all = try s.links(a);
    try testing.expectEqual(1, all.len);

    try s.link("git", "remote", "github.com/o/web", .{ .project_id = web }, 6);
    try testing.expect((try s.resolveLink("git", "remote", "github.com/o/web")).?.project_id.eql(web));
}

test "entries - set and clear a note" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const e = try s.startEntry(.{ .source = .tui }, at(0));
    try s.setEntryNote(e, "pairing", 10);
    try testing.expectEqualStrings("pairing", (try s.runningEntry(a)).?.note.?);
    try s.setEntryNote(e, null, 20);
    try testing.expectEqual(null, (try s.runningEntry(a)).?.note);
    try testing.expectError(error.NotFound, s.setEntryNote(.v7(io), "x", 30));
}

test "shifts - starting an entry ends the break" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift_id = try s.startShift(8 * h, at(0));
    _ = try s.startBreak(2 * h);
    _ = try s.startEntry(.{ .source = .cli }, at(3 * h));
    const brks = try s.breaks(a, shift_id);
    try testing.expectEqual(1, brks.len);
    try testing.expectEqual(3 * h, brks[0].out_ts.?);
}

test "putBreak / putAlarmRule - caller's ids, insert then replace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift_id = try s.startShift(8 * h, at(0));
    const b: core.Uuid = .v7At(5, @splat(1));
    try s.putBreak(b, shift_id, 2 * h, null, 0);
    try testing.expect((try s.breaks(a, shift_id))[0].out_ts == null);
    try testing.expectError(error.Conflict, s.putBreak(.v7At(6, @splat(1)), shift_id, 3 * h, null, 0));
    try s.putBreak(b, shift_id, 2 * h, 3 * h, 1);
    var brks = try s.breaks(a, shift_id);
    try testing.expectEqual(1, brks.len);
    try testing.expect(brks[0].id.eql(b));
    try testing.expectEqual(3 * h, brks[0].out_ts.?);

    // A deleted break put again comes back.
    try s.deleteBreak(b, 2);
    try s.putBreak(b, shift_id, 2 * h, 4 * h, 3);
    brks = try s.breaks(a, shift_id);
    try testing.expectEqual(4 * h, brks[0].out_ts.?);

    const r: core.Uuid = .v7At(7, @splat(2));
    try s.putAlarmRule(.{ .id = r, .trigger = .{ .before_clock_out = 10 }, .enabled = true }, 0);
    try s.putAlarmRule(.{ .id = r, .trigger = .{ .at_time = 9 * h }, .enabled = false }, 1);
    const rules = try s.alarmRules(a);
    try testing.expectEqual(1, rules.len);
    try testing.expectEqual(9 * h, rules[0].trigger.at_time);
    try testing.expect(!rules[0].enabled);
}

test "dataVersion - moves when another connection commits" {
    var tmp: TmpDb = try .init();
    defer tmp.deinit();
    var app: Store = try .open(io, tmp.path);
    defer app.deinit();
    var tui: Store = try .open(io, tmp.path);
    defer tui.deinit();

    const v0 = try app.dataVersion();
    _ = try app.createClient("own write", 0);
    try testing.expectEqual(v0, try app.dataVersion());
    _ = try tui.createClient("their write", 0);
    try testing.expect(try app.dataVersion() != v0);
}

test "entries - add after the fact, edit, delete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const web = try s.createProject(.{ .name = "web" }, 0);
    const main = try s.createWorkspace(web, "main", 0);
    const other = try s.createProject(.{ .name = "other" }, 0);

    const running = try s.startEntry(.{ .source = .tui }, at(5 * h));
    const meeting = try s.addEntry(.{ .project_id = web, .source = .manual, .note = "standup" }, at(h), 2 * h);
    try testing.expect((try s.runningEntry(a)).?.id.eql(running));

    try s.editEntry(meeting, .{ .project_id = null, .workspace_id = main, .in_ts = h, .out_ts = 3 * h, .note = null }, 10);
    var day = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(2, day.len);
    try testing.expect(day[0].project_id.?.eql(web));
    try testing.expect(day[0].workspace_id.?.eql(main));
    try testing.expectEqual(3 * h, day[0].out_ts.?);
    try testing.expectEqual(null, day[0].note);
    try testing.expectEqual(.manual, day[0].source);

    try testing.expectError(error.Mismatch, s.editEntry(meeting, .{ .project_id = other, .workspace_id = main, .in_ts = h, .out_ts = 3 * h, .note = null }, 11));
    try testing.expectError(error.Conflict, s.editEntry(meeting, .{ .project_id = web, .workspace_id = null, .in_ts = 3 * h, .out_ts = 2 * h, .note = null }, 11));
    try testing.expectError(error.Conflict, s.addEntry(.{ .source = .manual }, at(4 * h), 4 * h));

    // Giving the running entry an end stops it.
    try s.editEntry(running, .{ .project_id = other, .workspace_id = null, .in_ts = 5 * h, .out_ts = 6 * h, .note = null }, 12);
    try testing.expectEqual(null, try s.runningEntry(a));

    try s.deleteEntry(meeting, 13);
    try testing.expectError(error.NotFound, s.deleteEntry(meeting, 14));
    day = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(1, day.len);

    // Restoring brings it back as it was; only a deleted one can be.
    try s.restoreEntry(meeting, 15);
    try testing.expectError(error.NotFound, s.restoreEntry(meeting, 16));
    day = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(2, day.len);
}

test "entries - meetings are kept apart, worked time on their project" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const web = try s.createProject(.{ .name = "web" }, 0);

    // A timer, then a call that started two minutes ago takes over from
    // then, titled for the meeting.
    const work = try s.startEntry(.{ .project_id = web, .source = .tui }, at(h));
    const call = try s.startEntry(.{ .project_id = web, .source = .menubar, .note = "Stand up", .kind = .meeting }, at(2 * h));
    var day = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(2, day.len);
    try testing.expectEqual(.work, day[0].kind);
    try testing.expectEqual(2 * h, day[0].out_ts.?);
    try testing.expectEqual(.meeting, day[1].kind);
    try testing.expectEqualStrings("Stand up", day[1].note.?);

    // One added after the fact, and the list of them.
    _ = try s.addEntry(.{ .project_id = web, .source = .manual, .note = "Planning", .kind = .meeting }, at(5 * h), 6 * h);
    _ = try s.stopEntry(2 * h + 900);
    var meetings = try s.meetingsBetween(a, 0, 24 * h);
    try testing.expectEqual(2, meetings.len);
    try testing.expect(meetings[0].id.eql(call));
    try testing.expectEqualStrings("Planning", meetings[1].note.?);

    // Marking time as a meeting, and back.
    try s.setEntryKind(work, .meeting, 10);
    meetings = try s.meetingsBetween(a, 0, 24 * h);
    try testing.expectEqual(3, meetings.len);
    try s.setEntryKind(work, .work, 11);
    try s.setEntryKind(call, .work, 12);
    meetings = try s.meetingsBetween(a, 0, 24 * h);
    try testing.expectEqual(1, meetings.len);
    try testing.expectError(error.NotFound, s.setEntryKind(.v7(io), .meeting, 13));

    // Rows written without a kind, by a Shifty from before meetings, are
    // work.
    const old: core.Uuid = .v7(io);
    try s.db.exec(
        \\INSERT INTO entries (id, in_ts, utc_offset_secs, out_ts, source, created_ts, updated_ts)
        \\VALUES (?, ?, 0, ?, 'cli', 0, 0)
    , .{ store.sqlite.Blob{ .bytes = &old.bytes }, 8 * h, 9 * h });
    day = try s.entriesBetween(a, 8 * h, 9 * h);
    try testing.expectEqual(.work, day[0].kind);

    // Only work and meetings.
    try testing.expectError(error.Conflict, s.db.exec("UPDATE entries SET kind = 'lunch'", .{}));
}

test "entries - a running entry comes back running unless another runs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const first = try s.startEntry(.{ .source = .manual }, at(h));
    try s.deleteEntry(first, 2 * h);
    const second = try s.startEntry(.{ .source = .manual }, at(3 * h));
    try testing.expectError(error.Conflict, s.restoreEntry(first, 4 * h));
    try s.deleteEntry(second, 4 * h);
    try s.restoreEntry(first, 5 * h);
    try testing.expect((try s.runningEntry(a)).?.id.eql(first));
}

test "projects - rename, recolor, delete keeps the time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const acme = try s.createClient("Acme", 0);
    const web = try s.createProject(.{ .name = "web" }, 0);
    const main = try s.createWorkspace(web, "main", 0);
    const other = try s.createProject(.{ .name = "other" }, 0);
    try s.link("situ", "workspace", "w1", .{ .project_id = web, .workspace_id = main }, 0);

    _ = try s.addEntry(.{ .workspace_id = main, .source = .manual }, at(h), 2 * h);
    _ = try s.addEntry(.{ .project_id = web, .source = .manual }, at(3 * h), 5 * h);
    _ = try s.startEntry(.{ .project_id = web, .source = .tui }, at(6 * h));
    _ = try s.addEntry(.{ .project_id = other, .source = .manual }, at(h), 90 * 60);

    var usage = try s.projectUsage(a, 7 * h);
    try testing.expectEqual(2, usage.len);
    const web_usage = if (usage[0].project_id.eql(web)) usage[0] else usage[1];
    try testing.expectEqual(3, web_usage.entries);
    try testing.expectEqual(4 * h, web_usage.seconds);
    try testing.expectEqual(6 * h, web_usage.last_ts);

    try s.editProject(web, .{ .name = "Website", .client_id = acme, .color = "#3b82f6" }, 10);
    var ps = try s.projects(a);
    try testing.expectEqualStrings("Website", ps[1].name);
    try testing.expectEqualStrings("#3b82f6", ps[1].color.?);
    try testing.expect(ps[1].client_id.?.eql(acme));

    try s.deleteProject(web, 20);
    try testing.expectError(error.NotFound, s.deleteProject(web, 21));
    try testing.expectError(error.NotFound, s.editProject(web, .{ .name = "x" }, 21));
    ps = try s.projects(a);
    try testing.expectEqual(1, ps.len);
    try testing.expectEqual(0, (try s.workspaces(a, web)).len);
    try testing.expectEqual(null, try s.resolveLink("situ", "workspace", "w1"));

    // Its time is still there, unassigned; the running entry keeps running.
    const day = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(4, day.len);
    var unassigned: usize = 0;
    for (day) |e| {
        if (e.project_id == null) {
            try testing.expectEqual(null, e.workspace_id);
            unassigned += 1;
        }
    }
    try testing.expectEqual(3, unassigned);
    try testing.expectEqual(null, (try s.runningEntry(a)).?.out_ts);
    usage = try s.projectUsage(a, 7 * h);
    try testing.expectEqual(1, usage.len);
}

// ── Breaks stay on their day ───────────────────────────────────────────────

test "putBreak - a break can't move to another shift" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    // Monday's lunch, under the id the menu bar gave it.
    const monday = try s.startShift(8 * h, at(tue - 24 * h + 8 * h));
    const lunch: core.Uuid = .v7At(5, @splat(3));
    try s.putBreak(lunch, monday, tue - 24 * h + 12 * h, tue - 24 * h + 12 * h + 1800, tue - 24 * h + 12 * h);
    _ = try s.endShift(tue - 24 * h + 17 * h);

    // Tuesday, the same id again: refused, and Monday keeps its lunch.
    const tuesday = try s.startShift(8 * h, at(tue + 8 * h));
    try testing.expectError(error.Conflict, s.putBreak(lunch, tuesday, tue + 12 * h, tue + 12 * h + 1800, tue + 8 * h));
    try testing.expectEqual(0, (try s.breaks(a, tuesday)).len);
    const kept = try s.breaks(a, monday);
    try testing.expectEqual(1, kept.len);
    try testing.expectEqual(tue - 24 * h + 12 * h, kept[0].in_ts);

    // Deleted, it's still Monday's.
    try s.deleteBreak(lunch, tue + 9 * h);
    try testing.expectError(error.Conflict, s.putBreak(lunch, tuesday, tue + 12 * h, tue + 13 * h, tue + 9 * h));
}

test "open - breaks moved onto a later day go back to theirs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    const mon = tue - 24 * h;
    const wed = tue + 24 * h;
    const off = -5 * h;
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(tmp.path).?) catch {};
    const db: store.sqlite.Db = try .open(tmp.path);
    inline for (.{ "0001_init", "0002_lunch_alarms", "0003_break_presets", "0004_link_deletes", "0005_break_icons", "0006_shared_links", "0007_meetings" }) |m|
        try db.execScript(@embedFile("migrations/" ++ m ++ ".sql"));
    try db.execScript("PRAGMA user_version = 7");
    // Shifts Monday to Wednesday, 8 to 5ish.
    try db.exec(
        \\INSERT INTO shifts (id, in_ts, utc_offset_secs, target_secs, out_ts, created_ts, updated_ts)
        \\VALUES (x'01010101010101010101010101010101', ?1 + 28800, ?4, 28800, ?1 + 63000, ?1 + 28800, ?1 + 28800),
        \\       (x'02020202020202020202020202020202', ?2 + 28800, ?4, 28800, ?2 + 63000, ?2 + 28800, ?2 + 28800),
        \\       (x'03030303030303030303030303030303', ?3 + 28800, ?4, 28800, NULL, ?3 + 28800, ?3 + 28800)
    , .{ mon, tue, wed, off });
    try db.exec(
        \\INSERT INTO breaks (id, shift_id, in_ts, out_ts, created_ts, updated_ts, deleted_ts) VALUES
        // Monday's lunch, taken at noon, moved to Tuesday at clock in and
        // deleted there.
        \\(x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', x'02020202020202020202020202020202',
        \\ ?2 + 43200, ?2 + 46800, ?1 + 43200, ?2 + 36000, ?2 + 36000),
        // Tuesday's lunch, moved to Wednesday and still there.
        \\(x'0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b', x'03030303030303030303030303030303',
        \\ ?3 + 45000, ?3 + 46800, ?2 + 45000, ?3 + 28800, NULL),
        // Wednesday's own break.
        \\(x'0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c', x'03030303030303030303030303030303',
        \\ ?3 + 54000, ?3 + 54600, ?3 + 54000, ?3 + 54000, NULL),
        // Moved onto Wednesday, then made Wednesday's: stays.
        \\(x'0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d', x'03030303030303030303030303030303',
        \\ ?3 + 36000, ?3 + 36600, ?2 + 36000, ?3 + 40000, NULL)
    , .{ mon, tue, wed });
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    const monday = try s.breaks(a, .{ .bytes = @splat(1) });
    try testing.expectEqual(1, monday.len);
    try testing.expectEqual(mon + 12 * h, monday[0].in_ts);
    try testing.expectEqual(mon + 13 * h, monday[0].out_ts.?);
    const tuesday = try s.breaks(a, .{ .bytes = @splat(2) });
    try testing.expectEqual(1, tuesday.len);
    try testing.expectEqual(tue + 45000, tuesday[0].in_ts);
    const wednesday = try s.breaks(a, .{ .bytes = @splat(3) });
    try testing.expectEqual(2, wednesday.len);
    try testing.expect(wednesday[0].id.eql(.{ .bytes = @splat(0x0d) }));
    try testing.expect(wednesday[1].id.eql(.{ .bytes = @splat(0x0c) }));
}

// ── One-off breaks ─────────────────────────────────────────────────────────

fn oneOff(id: core.Uuid, in_ts: i64, out_ts: i64) store.OneOffBreak {
    return .{ .id = id, .name = "Dentist", .in_ts = in_ts, .out_ts = out_ts };
}

test "one-off breaks - put, list, edit, delete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const id: core.Uuid = .v7(io);
    var dentist = oneOff(id, tue + 14 * h, tue + 15 * h);
    dentist.icon = "cross.case";
    try s.putOneOffBreak(dentist, 0);
    try s.putOneOffBreak(oneOff(.v7(io), tue + 24 * h + 9 * h, tue + 24 * h + 10 * h), 0);

    var list = try s.oneOffBreaks(a, tue, tue + 24 * h);
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("Dentist", list[0].name);
    try testing.expectEqualStrings("cross.case", list[0].icon.?);
    try testing.expectEqual(2, (try s.oneOffBreaks(a, tue, tue + 7 * 24 * h)).len);

    dentist.in_ts = tue + 16 * h;
    dentist.out_ts = tue + 17 * h;
    dentist.icon = "";
    try s.putOneOffBreak(dentist, 1);
    list = try s.oneOffBreaks(a, tue, tue + 24 * h);
    try testing.expectEqual(tue + 16 * h, list[0].in_ts);
    try testing.expectEqual(null, list[0].icon);

    try testing.expectError(error.Conflict, s.putOneOffBreak(oneOff(.v7(io), tue + 15 * h, tue + 14 * h), 2));
    try testing.expectError(error.Conflict, s.putOneOffBreak(oneOff(.v7(io), tue, tue + 13 * h), 2));

    try s.deleteOneOffBreak(id, 3);
    try testing.expectError(error.NotFound, s.deleteOneOffBreak(id, 3));
    try testing.expectEqual(0, (try s.oneOffBreaks(a, tue, tue + 24 * h)).len);
    try testing.expectEqual(null, try s.oneOffBreak(a, id));
}

test "one-off breaks - clocking in that day puts them on the shift" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    try s.putOneOffBreak(oneOff(.v7(io), tue + 14 * h, tue + 15 * h), 0);
    // Monday: nothing.
    const monday = try s.startShift(8 * h, at(tue - 24 * h + 9 * h));
    try testing.expectEqual(0, (try s.breaks(a, monday)).len);
    _ = try s.endShift(tue - 24 * h + 17 * h);

    // Tuesday at 9: the dentist, pushing clock out to 6.
    try testing.expectEqual(1, (try s.scheduledBreaks(a, at(tue + 9 * h), 8 * h)).len);
    const tuesday = try s.startShift(8 * h, at(tue + 9 * h));
    const brks = try s.breaks(a, tuesday);
    try testing.expectEqual(1, brks.len);
    try testing.expectEqual(tue + 14 * h, brks[0].in_ts);
    try testing.expectEqual(tue + 15 * h, brks[0].out_ts.?);
    try testing.expectEqual(tue + 18 * h, store.clockOut((try s.currentShift(a)).?, brks, tue + 9 * h));

    // Clocking in after it's over: nothing.
    _ = try s.endShift(tue + 10 * h);
    try testing.expectEqual(0, (try s.scheduledBreaks(a, at(tue + 16 * h), 8 * h)).len);
}

test "one-off breaks - on today's shift straight away, until they start" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const shift = try s.startShift(8 * h, at(tue + 8 * h));
    const lunch = try s.addBreak(shift, tue + 12 * h, tue + 12 * h + 1800, tue + 8 * h);

    // Planned at 10 for 2 to 3: on the shift now.
    const id: core.Uuid = .v7(io);
    var dentist = oneOff(id, tue + 14 * h, tue + 15 * h);
    try s.putOneOffBreak(dentist, tue + 10 * h);
    var brks = try s.breaks(a, shift);
    try testing.expectEqual(2, brks.len);
    try testing.expectEqual(tue + 14 * h, brks[1].in_ts);

    // Moved to 3 to 4: so is the shift's.
    dentist.in_ts = tue + 15 * h;
    dentist.out_ts = tue + 16 * h;
    try s.putOneOffBreak(dentist, tue + 11 * h);
    brks = try s.breaks(a, shift);
    try testing.expectEqual(2, brks.len);
    try testing.expectEqual(tue + 15 * h, brks[1].in_ts);

    // One over lunch, one already over, and tomorrow's don't go on.
    try s.putOneOffBreak(oneOff(.v7(io), tue + 12 * h, tue + 13 * h), tue + 11 * h);
    try s.putOneOffBreak(oneOff(.v7(io), tue + 9 * h, tue + 10 * h), tue + 11 * h);
    try s.putOneOffBreak(oneOff(.v7(io), tue + 24 * h + 14 * h, tue + 24 * h + 15 * h), tue + 11 * h);
    try testing.expectEqual(2, (try s.breaks(a, shift)).len);

    // Deleted before it starts: off the shift; lunch stays.
    try s.deleteOneOffBreak(id, tue + 13 * h);
    brks = try s.breaks(a, shift);
    try testing.expectEqual(1, brks.len);
    try testing.expect(brks[0].id.eql(lunch));

    // Once it's started, deleting the plan leaves the break you took.
    const coffee: core.Uuid = .v7(io);
    try s.putOneOffBreak(oneOff(coffee, tue + 14 * h, tue + 14 * h + 900), tue + 13 * h);
    try testing.expectEqual(2, (try s.breaks(a, shift)).len);
    try s.deleteOneOffBreak(coffee, tue + 14 * h + 60);
    try testing.expectEqual(2, (try s.breaks(a, shift)).len);
}

test "one-off breaks - named on the week, and never a late lunch" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    // Lunch has to start 3 to 5 hours in, for 30 minutes.
    try s.putBreakPreset(.{
        .id = .v7(io),
        .name = "Lunch",
        .rule = .{ .window = .{ .earliest_secs = 3 * h, .latest_secs = 5 * h, .minimum_secs = 30 * 60 } },
    }, 0);
    var doctor = oneOff(.v7(io), tue + 15 * h, tue + 16 * h);
    doctor.name = "Doctor";
    try s.putOneOffBreak(doctor, 0);

    // In at 8: the doctor pushes clock out an hour, and lunch is still owed.
    const id = try s.startShift(8 * h, at(tue + 8 * h));
    const shift = (try s.currentShift(a)).?;
    var brks = try s.breaks(a, id);
    try testing.expectEqual(1, brks.len);
    const lunch = (try sheet.Lunch.load(&s, a)).?;
    try testing.expectEqual(tue + 17 * h + 30 * 60, try sheet.clockOut(a, shift, brks, lunch, tue + 9 * h));
    const plan = (try lunch.planFor(a, shift, brks, tue + 9 * h)).?;
    try testing.expectEqual(null, plan.lunch);
    try testing.expectEqual(sheet.Plan.Status.upcoming, plan.status(tue + 9 * h));

    // The timesheet calls it by its name.
    const days = sheet.weekDays(sheet.weekStart(tue + 12 * h, -5 * h, 1), struct {
        fn off(_: i64) i64 {
            return -5 * h;
        }
    }.off);
    var w: sheet.Week = try .load(&s, a, days);
    try testing.expectEqualStrings("Doctor", try w.breakName(a, w.shifts[0], brks[0], tue + 9 * h));

    // Lunch at noon: that's lunch, and the doctor's still the doctor. Clock
    // out stays put: the lunch it counted is the one you took.
    _ = try s.addBreak(id, tue + 12 * h, tue + 12 * h + 30 * 60, tue + 12 * h + 30 * 60);
    brks = try s.breaks(a, id);
    try testing.expectEqual(tue + 17 * h + 30 * 60, try sheet.clockOut(a, shift, brks, lunch, tue + 13 * h));
    try testing.expect((try lunch.planFor(a, shift, brks, tue + 13 * h)).?.isLunch(tue + 12 * h));
    w = try .load(&s, a, days);
    try testing.expectEqualStrings("Lunch", try w.breakName(a, w.shifts[0], brks[0], tue + 13 * h));
    try testing.expectEqualStrings("Doctor", try w.breakName(a, w.shifts[0], brks[1], tue + 13 * h));
}

// ── Organizations ──────────────────────────────────────────────────────────

test "open - organizations migration puts every project in Work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    // A database as migration 0008 left it, with two projects and time.
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(tmp.path).?) catch {};
    const db: store.sqlite.Db = try .open(tmp.path);
    inline for (.{ "0001_init", "0002_lunch_alarms", "0003_break_presets", "0004_link_deletes", "0005_break_icons", "0006_shared_links", "0007_meetings", "0008_break_days" }) |m|
        try db.execScript(@embedFile("migrations/" ++ m ++ ".sql"));
    try db.execScript("PRAGMA user_version = 8");
    try db.execScript(
        \\INSERT INTO projects (id, name, created_ts, updated_ts)
        \\VALUES (x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 'web', 1, 1),
        \\       (x'0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b', 'api', 1, 1);
        \\INSERT INTO entries (id, project_id, in_ts, utc_offset_secs, out_ts, source, created_ts, updated_ts)
        \\VALUES (x'01010101010101010101010101010101', x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 100, 0, 200, 'cli', 1, 1);
    );
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    const orgs = try s.organizations(a);
    try testing.expectEqual(2, orgs.len);
    try testing.expectEqualStrings("Work", orgs[0].name);
    try testing.expectEqual(store.Tracking.shift, orgs[0].tracking);
    try testing.expectEqualStrings("Personal", orgs[1].name);
    try testing.expectEqual(store.Tracking.auto, orgs[1].tracking);
    for (try s.projects(a)) |p| try testing.expect(p.organization_id.?.eql(orgs[0].id));
    try testing.expectEqual(1, (try s.entriesBetween(a, 0, 1000)).len);
    try testing.expect((try s.defaultOrganization()).?.eql(orgs[0].id));
}

test "organizations - create, edit, move a project, delete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();

    const work = (try s.organizations(a))[0].id;
    const personal = (try s.organizations(a))[1].id;
    const acme = try s.createOrganization(.{ .name = "Acme" }, 10);
    try testing.expectEqual(3, (try s.organizations(a)).len);

    // A new project goes to the first shift organization, or where it's told.
    const web = try s.createProject(.{ .name = "web" }, 10);
    const api = try s.createProject(.{ .name = "api", .organization_id = acme }, 10);
    try testing.expectError(error.NotFound, s.createProject(.{ .name = "x", .organization_id = .{ .bytes = @splat(9) } }, 10));
    const byName = struct {
        fn f(ps: []const store.Project, name: []const u8) store.Project {
            for (ps) |p| if (std.mem.eql(u8, p.name, name)) return p;
            unreachable;
        }
    }.f;
    try testing.expect(byName(try s.projects(a), "web").organization_id.?.eql(work));
    try testing.expect(byName(try s.projects(a), "api").organization_id.?.eql(acme));

    // Renaming keeps the organization; moving changes it.
    try s.editProject(web, .{ .name = "website" }, 11);
    try testing.expect(byName(try s.projects(a), "website").organization_id.?.eql(work));
    try s.moveProject(web, personal, 12);
    try testing.expect(byName(try s.projects(a), "website").organization_id.?.eql(personal));
    try testing.expectError(error.NotFound, s.moveProject(web, .{ .bytes = @splat(9) }, 12));

    try s.editOrganization(acme, .{ .name = "Acme Inc", .color = "#ff0000" }, 13);
    const edited = (try s.organizations(a))[2];
    try testing.expectEqualStrings("Acme Inc", edited.name);
    try testing.expectEqualStrings("#ff0000", edited.color.?);

    // Deleting moves its projects; never onto itself.
    try testing.expectError(error.Conflict, s.deleteOrganization(acme, acme, 14));
    try s.deleteOrganization(acme, work, 14);
    try testing.expectEqual(2, (try s.organizations(a)).len);
    try testing.expect(byName(try s.projects(a), "api").organization_id.?.eql(work));
    _ = api;

    // With the shift organization gone, Personal is the default.
    try s.deleteOrganization(work, personal, 15);
    try testing.expect((try s.defaultOrganization()).?.eql(personal));
    for (try s.projects(a)) |p| try testing.expect(p.organization_id.?.eql(personal));
}

fn labels(s: *Store, a: std.mem.Allocator, from: i64, to: i64) ![]const []const u8 {
    const rows = try s.entriesBetween(a, from, to);
    const out = try a.alloc([]const u8, rows.len);
    for (rows, out) |e, *o| o.* = e.note orelse "-";
    return out;
}

fn expectLabels(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "tickets - label the work they're on, never a typed label" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const m = 60;

    const billing = try s.createProject(.{ .name = "Billing" }, 0);
    const ops = try s.createProject(.{ .name = "Ops" }, 0);

    // Nothing running: nothing to label.
    try testing.expect(!try s.labelRunning("ABC-1", 0, 0));

    // A timer started from a ticket's tab takes it as its label.
    _ = try s.startEntry(.{ .project_id = billing, .source = .menubar, .ticket = "ABC-1" }, at(0));
    try expectLabels(&.{"ABC-1"}, try labels(&s, a, 0, 100 * m));
    try testing.expectEqualStrings("ABC-1", (try s.runningEntry(a)).?.ticket.?);
    // The same ticket again changes nothing.
    try testing.expect(!try s.labelRunning("ABC-1", 10 * m, 10 * m));

    // Another ticket splits the work where you moved to it.
    try testing.expect(try s.labelRunning("ABC-2", 20 * m, 21 * m));
    try expectLabels(&.{ "ABC-1", "ABC-2" }, try labels(&s, a, 0, 100 * m));
    try testing.expectEqual(20 * m, (try s.entriesBetween(a, 0, 100 * m))[0].out_ts.?);

    // A label typed over the ticket stays, and the work doesn't split.
    try s.setEntryNote((try s.runningEntry(a)).?.id, "by hand", 25 * m);
    try testing.expect(!try s.labelRunning("ABC-3", 30 * m, 30 * m));
    try expectLabels(&.{ "ABC-1", "by hand" }, try labels(&s, a, 0, 100 * m));

    // A typed note beats the ticket a timer starts with.
    _ = try s.startEntry(.{ .project_id = ops, .source = .menubar, .note = "mine", .ticket = "OPS-9" }, at(40 * m));
    try expectLabels(&.{"mine"}, try labels(&s, a, 40 * m, 100 * m));
    try testing.expectEqual(null, (try s.runningEntry(a)).?.ticket);

    // No label at all: the ticket fills it. Just started: no sliver.
    _ = try s.startEntry(.{ .project_id = ops, .source = .menubar }, at(50 * m));
    try testing.expect(try s.labelRunning("OPS-9", 50 * m + 30, 51 * m));
    try expectLabels(&.{"OPS-9"}, try labels(&s, a, 50 * m, 100 * m));

    // A meeting keeps its title, and never takes a ticket.
    _ = try s.startEntry(.{ .project_id = billing, .source = .menubar, .kind = .meeting, .note = "Standup", .ticket = "ABC-4" }, at(60 * m));
    try testing.expect(!try s.labelRunning("ABC-4", 70 * m, 70 * m));
    try expectLabels(&.{"Standup"}, try labels(&s, a, 60 * m, 100 * m));

    try testing.expectError(error.Conflict, s.labelRunning("  ", 80 * m, 80 * m));
}

test "tickets - set from the menu bar, completed, and listed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const m = 60;

    const billing = try s.createProject(.{ .name = "Billing" }, 0);
    const ops = try s.createProject(.{ .name = "Ops" }, 0);

    var buf: [Store.max_ticket]u8 = undefined;
    try testing.expectEqualStrings("ABC-12", Store.ticketNumber(&buf, "  abc-12 ").?);
    try testing.expectEqual(null, Store.ticketNumber(&buf, "ABC 12"));
    try testing.expectEqual(null, Store.ticketNumber(&buf, " "));

    // Nothing running: setting a ticket starts tracking with it.
    const first = try s.setTicket("abc-1", .{ .project_id = billing }, .menubar, at(0), 0);
    var run = (try s.runningEntry(a)).?;
    try testing.expect(run.id.eql(first));
    try testing.expectEqualStrings("ABC-1", run.ticket.?);
    try testing.expect(run.project_id.?.eql(billing));

    // Another ticket on the same project splits the work there.
    _ = try s.setTicket("ABC-2", null, .menubar, at(20 * m), 20 * m);
    try expectLabels(&.{ "ABC-1", "ABC-2" }, try labels(&s, a, 0, 100 * m));

    // A typed label gives way to a ticket you set yourself, from then on.
    try s.setEntryNote((try s.runningEntry(a)).?.id, "by hand", 25 * m);
    _ = try s.setTicket("ABC-3", null, .menubar, at(30 * m), 30 * m);
    try expectLabels(&.{ "ABC-1", "by hand", "ABC-3" }, try labels(&s, a, 0, 100 * m));

    // A ticket for another project switches the timer to it.
    _ = try s.setTicket("OPS-9", .{ .project_id = ops }, .menubar, at(40 * m), 40 * m);
    run = (try s.runningEntry(a)).?;
    try testing.expect(run.project_id.?.eql(ops));
    try testing.expectEqualStrings("OPS-9", run.note.?);

    // Open tickets, last worked on first, with their time.
    var open = try s.tickets(a, 50 * m, 0);
    try testing.expectEqual(4, open.len);
    try testing.expectEqualStrings("OPS-9", open[0].number);
    try testing.expectEqual(10 * m, open[0].seconds);
    try testing.expectEqualStrings("ABC-1", open[3].number);
    try testing.expectEqual(20 * m, open[3].seconds);

    // Completing the running ticket ends its label there.
    try s.completeTicket("ops-9", 50 * m, 50 * m);
    try expectLabels(&.{ "ABC-1", "by hand", "ABC-3", "OPS-9", "-" }, try labels(&s, a, 0, 100 * m));
    run = (try s.runningEntry(a)).?;
    try testing.expect(run.project_id.?.eql(ops));
    try testing.expectEqual(null, run.ticket);
    open = try s.tickets(a, 50 * m, 0);
    try testing.expectEqual(3, open.len);
    try testing.expectEqual(4, (try s.tickets(a, 50 * m, 10)).len);

    // Rex no longer brings a completed ticket back, on running work or a
    // new timer.
    try testing.expect(!try s.labelRunning("OPS-9", 55 * m, 55 * m));
    _ = try s.startEntry(.{ .project_id = ops, .source = .menubar, .ticket = "OPS-9" }, at(56 * m));
    try testing.expectEqual(null, (try s.runningEntry(a)).?.note);
    // A ticket from Rex joins the open list when it labels work.
    try testing.expect(try s.labelRunning("OPS-10", 56 * m, 57 * m));
    try testing.expectEqualStrings("OPS-10", (try s.tickets(a, 57 * m, 0))[0].number);

    // Setting a completed ticket again reopens it.
    _ = try s.setTicket("OPS-9", null, .menubar, at(60 * m), 60 * m);
    try testing.expectEqualStrings("OPS-9", (try s.tickets(a, 60 * m, 0))[0].number);
    try s.completeTicket("OPS-10", 61 * m, 61 * m);
    try s.reopenTicket("OPS-10", 62 * m);
    try testing.expectEqual(5, (try s.tickets(a, 62 * m, 0)).len);

    // Completing a ticket that isn't running leaves the work alone.
    try s.completeTicket("ABC-1", 63 * m, 63 * m);
    try testing.expectEqualStrings("OPS-9", (try s.runningEntry(a)).?.note.?);
    try testing.expectError(error.NotFound, s.completeTicket("NOPE-1", 64 * m, 64 * m));

    // During a meeting a ticket labels nothing.
    _ = try s.startEntry(.{ .project_id = billing, .source = .menubar, .kind = .meeting, .note = "Standup" }, at(70 * m));
    try testing.expectError(error.Conflict, s.setTicket("ABC-5", null, .menubar, at(71 * m), 71 * m));
    try testing.expectError(error.Conflict, s.setTicket("A B", null, .menubar, at(71 * m), 71 * m));
}

test "tickets - renamed, forgotten, and set on past work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const m = 60;
    const billing = try s.createProject(.{ .name = "Billing" }, 0);

    _ = try s.setTicket("ABC-1", .{ .project_id = billing }, .menubar, at(0), 0);
    _ = try s.setTicket("ABV-2", null, .menubar, at(10 * m), 10 * m);
    // A label typed over the ticket.
    _ = try s.setTicket("ABC-3", null, .menubar, at(20 * m), 20 * m);
    try s.setEntryNote((try s.runningEntry(a)).?.id, "by hand", 21 * m);
    _ = try s.stopEntry(30 * m);

    // A typo renamed: its work reads as the new number.
    try s.renameTicket("abv-2", "abc-2", 31 * m);
    try expectLabels(&.{ "ABC-1", "ABC-2", "by hand" }, try labels(&s, a, 0, 100 * m));
    var list = try s.tickets(a, 31 * m, 10);
    try testing.expectEqual(3, list.len);
    for (list) |t| try testing.expect(!std.mem.eql(u8, t.number, "ABV-2"));

    // Into a ticket you have: one ticket, open since one was. A typed
    // label keeps its words.
    try s.completeTicket("ABC-1", 32 * m, 32 * m);
    try s.renameTicket("ABC-3", "ABC-1", 33 * m);
    try expectLabels(&.{ "ABC-1", "ABC-2", "by hand" }, try labels(&s, a, 0, 100 * m));
    list = try s.tickets(a, 33 * m, 0);
    try testing.expectEqual(2, list.len);
    try testing.expectError(error.NotFound, s.renameTicket("NOPE-1", "X-1", 34 * m));
    try testing.expectError(error.Conflict, s.renameTicket("ABC-2", "A B", 34 * m));

    // Past work given a ticket, then another, then none.
    const day = try s.entriesBetween(a, 0, 100 * m);
    try s.setEntryTicket(day[2].id, "abc-9", 35 * m);
    try expectLabels(&.{ "ABC-1", "ABC-2", "ABC-9" }, try labels(&s, a, 0, 100 * m));
    try testing.expectEqual(3, (try s.tickets(a, 35 * m, 0)).len);
    try s.setEntryTicket(day[2].id, null, 36 * m);
    try expectLabels(&.{ "ABC-1", "ABC-2", "-" }, try labels(&s, a, 0, 100 * m));

    // Forgotten: off the list, its work keeps the words as a typed label.
    try s.forgetTicket("ABC-2", 37 * m);
    try expectLabels(&.{ "ABC-1", "ABC-2", "-" }, try labels(&s, a, 0, 100 * m));
    try testing.expectEqual(null, (try s.entriesBetween(a, 0, 100 * m))[1].ticket);
    try testing.expectError(error.NotFound, s.forgetTicket("ABC-2", 38 * m));

    // A meeting never takes a ticket.
    const call = try s.addEntry(.{ .project_id = billing, .source = .manual, .note = "Standup", .kind = .meeting }, at(40 * m), 50 * m);
    try testing.expectError(error.Conflict, s.setEntryTicket(call, "ABC-1", 51 * m));
}

test "focus - a week's tickets and days from the store" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const m = 60;
    const billing = try s.createProject(.{ .name = "Billing" }, 0);

    const day0: i64 = 1_800_000_000;
    _ = try s.setTicket("ABC-1", .{ .project_id = billing }, .menubar, at(day0), day0);
    _ = try s.setTicket("ABC-2", null, .menubar, at(day0 + 60 * m), day0 + 60 * m);
    _ = try s.setTicket("ABC-1", null, .menubar, at(day0 + 70 * m), day0 + 70 * m);
    _ = try s.stopEntry(day0 + 100 * m);
    _ = try s.setTicket("OLD-1", null, .menubar, at(day0 + 10 * 24 * 60 * m), day0 + 10 * 24 * 60 * m);
    _ = try s.stopEntry(day0 + 10 * 24 * 60 * m + 5 * m);
    try s.completeTicket("OLD-1", day0 + 10 * 24 * 60 * m + 6 * m, day0 + 10 * 24 * 60 * m + 6 * m);

    var days: [8]i64 = undefined;
    for (&days, 0..) |*d, i| d.* = day0 - 3600 + @as(i64, @intCast(i)) * 24 * 3600;
    const now = day0 + 200 * m;
    const week = try sheet.Week.load(&s, a, days);
    const all = try s.tickets(a, now, std.math.maxInt(u32));
    const tickets = try store.focus.weekTickets(a, week, all, now);
    // OLD-1 is completed with no time this week: left out.
    try testing.expectEqual(2, tickets.len);
    try testing.expectEqualStrings("ABC-1", tickets[0].number);
    try testing.expectEqual(90 * m, tickets[0].week_secs);
    try testing.expectEqual(90 * m, tickets[0].days[0]);
    try testing.expectEqual(10 * m, tickets[1].week_secs);

    const figures = try store.focus.weekDays(a, week, now);
    try testing.expectEqual(2, figures[0].switches);
    try testing.expectEqual(1, figures[0].detours);
    try testing.expectEqual(2, figures[0].tickets);
    try testing.expectEqual(60 * m, figures[0].longest_secs);
    try testing.expectEqual(0, figures[1].switches);
}

test "open - focus labels stay as they read once focus is gone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: TmpDb = try .init();
    defer tmp.deinit();

    // A database as migration 0012 left it, with work a focus labeled.
    std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(tmp.path).?) catch {};
    const db: store.sqlite.Db = try .open(tmp.path);
    inline for (.{ "0001_init", "0002_lunch_alarms", "0003_break_presets", "0004_link_deletes", "0005_break_icons", "0006_shared_links", "0007_meetings", "0008_break_days", "0009_organizations", "0010_focus", "0011_meeting_layers", "0012_focus_labels" }) |m|
        try db.execScript(@embedFile("migrations/" ++ m ++ ".sql"));
    try db.execScript("PRAGMA user_version = 12");
    try db.execScript(
        \\INSERT INTO projects (id, name, created_ts, updated_ts)
        \\VALUES (x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 'web', 1, 1);
        \\INSERT INTO focuses (id, note, project_id, in_ts, out_ts, outcome, created_ts, updated_ts)
        \\VALUES (x'0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f', 'export', x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 100, 300, 'done', 1, 1);
        \\INSERT INTO entries (id, project_id, in_ts, utc_offset_secs, out_ts, source, note, focus_id, created_ts, updated_ts)
        \\VALUES (x'01010101010101010101010101010101', x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 100, 0, 200, 'menubar', 'export', x'0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f', 1, 1),
        \\       (x'02020202020202020202020202020202', x'0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a', 200, 0, 300, 'menubar', 'typed', NULL, 1, 1);
        \\INSERT INTO settings (key, value, updated_ts) VALUES ('focus_detour_secs', '600', 1);
    );
    db.close();

    var s: Store = try .open(io, tmp.path);
    defer s.deinit();
    try expectLabels(&.{ "export", "typed" }, try labels(&s, a, 0, 1000));
    for (try s.entriesBetween(a, 0, 1000)) |e| try testing.expectEqual(null, e.ticket);
    try testing.expectEqual(null, try s.setting(a, "focus_detour_secs"));
    // Old labels are typed labels now: a ticket never replaces them.
    _ = try s.startEntry(.{ .project_id = .{ .bytes = @splat(0x0a) }, .source = .menubar, .note = "export" }, at(400));
    try testing.expect(!try s.labelRunning("WEB-1", 500, 500));
}

test "meetings - work layers over a meeting, counted once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const company = try s.createProject(.{ .name = "company" }, 0);
    const app = try s.createProject(.{ .name = "app" }, 0);

    // A company-wide call from 1h; at 1h15 you work on the app through it,
    // back in the call at 1h45, and it ends at 2h.
    const call = try s.startEntry(.{ .project_id = company, .source = .menubar, .note = "All hands", .kind = .meeting }, at(h));
    const layer = try s.startInMeeting(.{ .project_id = app, .source = .menubar }, call, at(h + 900));
    const back = try s.startInMeeting(.{ .project_id = app, .source = .menubar, .kind = .meeting }, call, at(h + 2700));
    _ = try s.stopEntry(2 * h);

    const day = try s.entriesBetween(a, 0, 24 * h);
    try testing.expectEqual(3, day.len);
    // The call's first part, the work over it, and the call again: one
    // after another, so the hour counts once.
    try testing.expect(day[0].id.eql(call));
    try testing.expectEqual(h + 900, day[0].out_ts.?);
    try testing.expectEqual(null, day[0].meeting_id);
    try testing.expect(day[1].id.eql(layer));
    try testing.expectEqual(.work, day[1].kind);
    try testing.expect(day[1].project_id.?.eql(app));
    try testing.expect(day[1].meeting_id.?.eql(call));
    try testing.expectEqual(h + 2700, day[1].out_ts.?);
    // Back in the call: on the meeting's project and title, whatever was
    // asked for.
    try testing.expect(day[2].id.eql(back));
    try testing.expectEqual(.meeting, day[2].kind);
    try testing.expect(day[2].project_id.?.eql(company));
    try testing.expectEqualStrings("All hands", day[2].note.?);
    try testing.expect(day[2].meeting_id.?.eql(call));
    var total: i64 = 0;
    for (day) |e| total += e.out_ts.? - e.in_ts;
    try testing.expectEqual(h, total);

    // Only a meeting takes a layer.
    try testing.expectError(error.NotFound, s.startInMeeting(.{ .project_id = app, .source = .menubar }, layer, at(3 * h)));
    try testing.expectError(error.NotFound, s.startInMeeting(.{ .project_id = app, .source = .menubar }, .v7(io), at(3 * h)));
}

test "meetings - focus stops layers and stays with the meeting's name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = try .open(io, ":memory:");
    defer s.deinit();
    const company = try s.createProject(.{ .name = "company" }, 0);
    const app = try s.createProject(.{ .name = "app" }, 0);

    // Monday's stand-up needs you: nothing layers over it.
    const monday = try s.startEntry(.{ .project_id = company, .source = .menubar, .note = "Stand up", .kind = .meeting }, at(h));
    try s.setMeetingFocus(monday, true, 10);
    try testing.expect((try s.entryById(a, monday)).?.focus);
    try testing.expectError(error.Conflict, s.startInMeeting(.{ .project_id = app, .source = .menubar }, monday, at(h + 600)));
    _ = try s.stopEntry(h + 900);

    // Tuesday's, named the same give or take case and spaces, is a focus
    // meeting too; another meeting isn't.
    const tuesday = try s.startEntry(.{ .project_id = company, .source = .menubar, .note = " stand UP", .kind = .meeting }, at(25 * h));
    try testing.expect((try s.entryById(a, tuesday)).?.focus);
    _ = try s.stopEntry(25 * h + 900);
    const review = try s.startEntry(.{ .project_id = company, .source = .menubar, .note = "Review", .kind = .meeting }, at(26 * h));
    try testing.expect(!(try s.entryById(a, review)).?.focus);

    // Named once the call says what it is: it takes that name's focus.
    const later = try s.startEntry(.{ .project_id = company, .source = .menubar, .note = "Teams meeting", .kind = .meeting }, at(27 * h));
    try testing.expect(!(try s.entryById(a, later)).?.focus);
    try s.editEntry(later, .{ .project_id = company, .workspace_id = null, .in_ts = 27 * h, .out_ts = null, .note = "Stand up" }, 20);
    try testing.expect((try s.entryById(a, later)).?.focus);

    // Turned off on one, the next takes that: the last one with the name.
    try s.setMeetingFocus(later, false, 30);
    _ = try s.stopEntry(27 * h + 900);
    const thursday = try s.startEntry(.{ .project_id = company, .source = .menubar, .note = "Stand up", .kind = .meeting }, at(73 * h));
    try testing.expect(!(try s.entryById(a, thursday)).?.focus);

    // A call picked up again shares its first entry's focus, and setting
    // it on either sets the whole call.
    _ = try s.startInMeeting(.{ .project_id = app, .source = .menubar }, thursday, at(73 * h + 300));
    const again = try s.startInMeeting(.{ .project_id = null, .source = .menubar, .kind = .meeting }, thursday, at(73 * h + 600));
    try s.setMeetingFocus(again, true, 40);
    try testing.expect((try s.entryById(a, thursday)).?.focus);
    try testing.expect((try s.entryById(a, again)).?.focus);
    try testing.expectError(error.NotFound, s.setMeetingFocus(.v7(io), true, 41));
}
