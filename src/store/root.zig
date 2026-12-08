//! The local database every frontend shares: the TUI, CLI, and macOS app
//! can all have it open at once (WAL mode, busy timeout). Running state
//! (the current shift, break, entry) lives here too, so starting a timer in
//! one shows up in the others.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("core");
const Uuid = core.Uuid;
const Stamp = core.local.Stamp;

pub const sqlite = @import("sqlite.zig");
pub const report = @import("report.zig");
pub const sheet = @import("sheet.zig");
pub const focus = @import("focus.zig");
pub const ffi = @import("ffi.zig");
const Blob = sqlite.Blob;

pub const Error = error{
    /// Another connection held the lock past the busy timeout.
    Busy,
    /// A constraint failed: e.g. a second running entry, or a dangling id.
    Conflict,
    /// A workspace was given with a project it doesn't belong to.
    Mismatch,
    NotFound,
    Corrupt,
    /// The database was written by a newer Shifty.
    SchemaTooNew,
    OutOfMemory,
    Io,
};

pub const Source = enum { manual, menubar, tui, cli, editor, calendar };

/// What an entry's time is. A meeting is worked time on its project like
/// any other, but kept apart so it can be listed; its note is its title.
pub const EntryKind = enum { work, meeting };

pub const Client = struct {
    id: Uuid,
    name: []const u8,
};

/// How an organization's time is tracked.
pub const Tracking = enum {
    /// On the clock: every shift organization shares the one shift, its
    /// breaks, its length, and the weekly goal.
    shift,
    /// No shift: time tracks itself from where you work, and never counts
    /// as worked time. Your own projects.
    auto,
};

/// Who the time is for: a company you work for, or yourself. Every project
/// belongs to one. Each will be its own account in a synced Shifty.
pub const Organization = struct {
    id: Uuid,
    name: []const u8,
    tracking: Tracking,
    color: ?[]const u8,
};

pub const Project = struct {
    id: Uuid,
    client_id: ?Uuid,
    name: []const u8,
    color: ?[]const u8,
    /// Null only on a row SQLite added the column to and nothing filled;
    /// read as the first shift organization.
    organization_id: ?Uuid = null,
};

pub const Workspace = struct {
    id: Uuid,
    project_id: Uuid,
    name: []const u8,
};

pub const Entry = struct {
    id: Uuid,
    project_id: ?Uuid,
    workspace_id: ?Uuid,
    in_ts: i64,
    utc_offset_secs: i64,
    tz: ?[]const u8,
    /// null while running.
    out_ts: ?i64,
    source: Source,
    note: ?[]const u8,
    kind: EntryKind = .work,
    /// On work: the meeting it ran during, as a layer over it (you worked
    /// through the call). On a meeting: the call's first entry, which this
    /// one continues after work layered over it.
    meeting_id: ?Uuid = null,
    /// On a meeting: it needs your attention, so nothing layers over it.
    focus: bool = false,
    /// The focus whose note is its label, if one filled it. A label typed
    /// by hand has none.
    focus_id: ?Uuid = null,
};

pub const Shift = struct {
    id: Uuid,
    in_ts: i64,
    utc_offset_secs: i64,
    tz: ?[]const u8,
    /// Worked time the shift is for, e.g. 8h; breaks push clock out later.
    target_secs: i64,
    /// When you actually clocked out; null while on shift.
    out_ts: ?i64,
};

pub const Break = struct {
    id: Uuid,
    shift_id: Uuid,
    in_ts: i64,
    /// null while on it.
    out_ts: ?i64,
};

pub const AlarmRule = struct {
    id: Uuid,
    trigger: Trigger,
    enabled: bool,

    pub const Trigger = union(enum) {
        /// Rings this many minutes before clock out; 0 rings at clock out.
        before_clock_out: i64,
        /// Rings at this local time of day, in seconds since midnight.
        at_time: i64,
        /// Rings when a window preset (like lunch) opens, until you've taken
        /// that break.
        window_opens: Uuid,
        /// Rings this many minutes before a window preset closes, until
        /// you've taken that break.
        before_window_closes: struct { minutes: i64, preset_id: Uuid },
        /// Rings this many minutes before each break on the shift starts.
        before_break: i64,
        /// Rings this many minutes before each break on the shift ends; 0
        /// rings when it's over.
        before_break_ends: i64,
    };

    /// The row's `minutes`, `time_of_day_secs`, and `preset_id`.
    fn columns(trigger: *const Trigger) struct { ?i64, ?i64, ?Blob } {
        return switch (trigger.*) {
            .before_clock_out, .before_break, .before_break_ends => |m| .{ m, null, null },
            .at_time => |t| .{ null, t, null },
            .window_opens => |*p| .{ null, null, blob(p) },
            .before_window_closes => |*w| .{ w.minutes, null, blob(&w.preset_id) },
        };
    }
};

/// A break you plan once, for every shift it applies to.
pub const BreakPreset = struct {
    id: Uuid,
    name: []const u8,
    /// ISO weekdays it applies on: bit 0 is Monday, bit 6 Sunday.
    weekdays: u7 = all_days,
    enabled: bool = true,
    /// An SF Symbol name, like "fork.knife"; null for the frontend's default.
    icon: ?[]const u8 = null,
    /// Whether starting and ending the break offers the clock links, as
    /// clocking out and in does. On for lunch, off otherwise, by default.
    clock_link: ?bool = null,
    rule: Rule,

    pub const all_days: u7 = 0b1111111;

    /// Whether the break offers the clock links: as set, else for a window
    /// (lunch) and not for a scheduled break.
    pub fn clockLink(p: BreakPreset) bool {
        return p.clock_link orelse (p.rule == .window);
    }

    pub const Rule = union(enum) {
        /// A break at set local times, seconds since midnight, put on the
        /// shift when you clock in.
        scheduled: struct { start_secs: i64, end_secs: i64 },
        /// A break of at least `minimum_secs` that has to start between
        /// `earliest_secs` and `latest_secs` of time worked, like lunch. It
        /// adds no break; alarms and the timesheet check against it.
        window: struct { earliest_secs: i64, latest_secs: i64, minimum_secs: i64 },
    };

    /// Whether it applies on an ISO weekday (1 is Monday, 7 Sunday).
    pub fn appliesOn(p: BreakPreset, iso_weekday: u3) bool {
        return p.weekdays & (@as(u7, 1) << (iso_weekday - 1)) != 0;
    }
};

/// A break on one day only, like the dentist on Thursday from 2 to 3. It
/// goes on that day's shift when you clock in, or straight away when you're
/// on that day's shift and it's still to come.
pub const OneOffBreak = struct {
    id: Uuid,
    name: []const u8,
    /// An SF Symbol name, as for presets; null is the default.
    icon: ?[]const u8 = null,
    in_ts: i64,
    out_ts: i64,
    /// Whether starting and ending it offers the clock links.
    clock_link: bool = false,
};

/// What a link (or an entry) points at.
pub const Target = struct {
    project_id: Uuid,
    workspace_id: ?Uuid = null,
};

/// A shift's expected clock out: `target_secs` of work after clock in, pushed
/// later by breaks. A break in progress counts as ending at `now`.
pub fn clockOut(shift: Shift, brks: []const Break, now: i64) i64 {
    // A shift with more breaks than this isn't a shift.
    var buf: [64]core.shift.Interval = undefined;
    var n: usize = 0;
    for (brks) |b| {
        if (n == buf.len) break;
        buf[n] = .{ .in_ts = b.in_ts, .out_ts = b.out_ts orelse @max(now, b.in_ts) };
        n += 1;
    }
    return core.shift.clockIn(shift.target_secs, shift.in_ts, buf[0..n]);
}

/// A one-off break runs at most this long, as any break.
pub const max_one_off_secs = 12 * std.time.s_per_hour;

/// A break shorter than this was a mis-click, not a break.
pub const min_break_secs = 60;

/// A shift whose clock out is this far past is over, and a break running
/// this long was forgotten.
pub const stale_after_secs = 12 * std.time.s_per_hour;

pub const NewProject = struct {
    name: []const u8,
    client_id: ?Uuid = null,
    color: ?[]const u8 = null,
    /// The first shift organization when null. `editProject` leaves a
    /// project's organization alone; `moveProject` changes it.
    organization_id: ?Uuid = null,
};

pub const NewOrganization = struct {
    name: []const u8,
    tracking: Tracking = .shift,
    color: ?[]const u8 = null,
};

pub const NewEntry = struct {
    /// Implied by `workspace_id` when null.
    project_id: ?Uuid = null,
    workspace_id: ?Uuid = null,
    source: Source,
    note: ?[]const u8 = null,
    kind: EntryKind = .work,
    /// See `Entry.meeting_id`.
    meeting_id: ?Uuid = null,
};

const migrations = [_][:0]const u8{
    @embedFile("migrations/0001_init.sql"),
    @embedFile("migrations/0002_lunch_alarms.sql"),
    @embedFile("migrations/0003_break_presets.sql"),
    @embedFile("migrations/0004_link_deletes.sql"),
    @embedFile("migrations/0005_break_icons.sql"),
    @embedFile("migrations/0006_shared_links.sql"),
    @embedFile("migrations/0007_meetings.sql"),
    @embedFile("migrations/0008_break_days.sql"),
    @embedFile("migrations/0009_organizations.sql"),
    @embedFile("migrations/0010_focus.sql"),
    @embedFile("migrations/0011_meeting_layers.sql"),
    @embedFile("migrations/0012_focus_labels.sql"),
};

pub const Store = struct {
    db: sqlite.Db,
    io: Io,

    /// Opens (creating if needed) the database at `path` and migrates it.
    /// `:memory:` gives a private in-memory database, for tests.
    pub fn open(io: Io, path: [:0]const u8) Error!Store {
        const memory = std.mem.eql(u8, path, ":memory:");
        if (!memory) {
            if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch return error.Io;
        }

        const db: sqlite.Db = try .open(path);
        errdefer db.close();
        var self: Store = .{ .db = db, .io = io };

        // The TUI and the app may write at the same moment; wait, don't fail.
        try db.execScript("PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = on;");
        if (!memory) {
            try db.execScript("PRAGMA journal_mode = wal; PRAGMA synchronous = normal;");
            var stmt = try db.prepare("PRAGMA journal_mode");
            defer stmt.deinit();
            if (!try stmt.step() or !std.mem.eql(u8, stmt.bytes(0), "wal")) return error.Io;
        }

        try self.migrate();
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.db.close();
    }

    /// SQLite's message for the last failed call, for logs.
    pub fn errmsg(self: *Store) []const u8 {
        return self.db.errmsg();
    }

    fn migrate(self: *Store) Error!void {
        try self.begin();
        errdefer self.rollback();

        const current: usize = @intCast(try self.oneInt("PRAGMA user_version", .{}) orelse 0);
        if (current > migrations.len) return error.SchemaTooNew;
        for (migrations[current..], current + 1..) |sql, version| {
            try self.db.execScript(sql);
            var buf: [32]u8 = undefined;
            const set = std.fmt.bufPrintSentinel(&buf, "PRAGMA user_version = {d}", .{version}, 0) catch unreachable;
            try self.db.execScript(set);
        }

        const replica: Uuid = .v7(self.io);
        try self.db.exec("INSERT OR IGNORE INTO meta (id, replica_id) VALUES (1, ?)", .{blob(&replica)});

        try self.commit();
    }

    // IMMEDIATE takes the write lock up front, so a read-then-write
    // transaction can't deadlock against another process doing the same.
    fn begin(self: *Store) Error!void {
        try self.db.execScript("BEGIN IMMEDIATE");
    }

    fn commit(self: *Store) Error!void {
        try self.db.execScript("COMMIT");
    }

    fn rollback(self: *Store) void {
        self.db.execScript("ROLLBACK") catch {};
    }

    fn oneInt(self: *Store, sql: []const u8, values: anytype) Error!?i64 {
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindAll(values);
        return if (try stmt.step()) stmt.optInt(0) else null;
    }

    fn oneId(self: *Store, sql: []const u8, values: anytype) Error!?Uuid {
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindAll(values);
        return if (try stmt.step()) try optId(stmt, 0) else null;
    }

    /// Changes when another connection commits, not this one: poll it to
    /// notice the TUI or CLI writing while an app keeps the store open.
    pub fn dataVersion(self: *Store) Error!i64 {
        return try self.oneInt("PRAGMA data_version", .{}) orelse 0;
    }

    pub fn replicaId(self: *Store) Error!Uuid {
        return try self.oneId("SELECT replica_id FROM meta WHERE id = 1", .{}) orelse error.Corrupt;
    }

    // ── Organizations ─────────────────────────────────────────────────────

    pub fn createOrganization(self: *Store, o: NewOrganization, now: i64) Error!Uuid {
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO organizations (id, name, tracking, color, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?5)
        , .{ blob(&new), o.name, @tagName(o.tracking), o.color, now });
        return new;
    }

    /// Organizations not archived or deleted, oldest first. Allocated in
    /// `arena`.
    pub fn organizations(self: *Store, arena: Allocator) Error![]Organization {
        var stmt = try self.db.prepare(
            \\SELECT id, name, tracking, color FROM organizations
            \\WHERE archived_ts IS NULL AND deleted_ts IS NULL
            \\ORDER BY rowid
        );
        defer stmt.deinit();
        var out: std.ArrayList(Organization) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .name = try stmt.text(arena, 1),
            .tracking = std.meta.stringToEnum(Tracking, stmt.bytes(2)) orelse return error.Corrupt,
            .color = try stmt.optText(arena, 3),
        });
        return out.items;
    }

    /// Renames an organization, changes how it tracks, or its color.
    pub fn editOrganization(self: *Store, org_id: Uuid, edit: NewOrganization, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE organizations SET name = ?, tracking = ?, color = ?, updated_ts = ?
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{ edit.name, @tagName(edit.tracking), edit.color, now, blob(&org_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// Deletes an organization, moving its projects (and their time) to
    /// `move_to`. `Conflict` for the last one, or to move them to itself.
    pub fn deleteOrganization(self: *Store, org_id: Uuid, move_to: Uuid, now: i64) Error!void {
        if (org_id.eql(move_to)) return error.Conflict;
        try self.begin();
        errdefer self.rollback();
        _ = try self.oneInt(
            \\SELECT 1 FROM organizations WHERE id = ? AND deleted_ts IS NULL
        , .{blob(&move_to)}) orelse return error.NotFound;
        // Projects with none are the default organization's.
        const was_default = if (try self.defaultOrgId()) |d| d.eql(org_id) else false;
        try self.db.exec(
            \\UPDATE organizations SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&org_id) });
        if (self.db.changes() == 0) return error.NotFound;
        try self.db.exec(
            \\UPDATE projects SET organization_id = ?, updated_ts = ?
            \\WHERE (organization_id = ? OR (? AND organization_id IS NULL)) AND deleted_ts IS NULL
        , .{ blob(&move_to), now, blob(&org_id), was_default });
        try self.commit();
    }

    /// The organization a new project goes to when none is given, and that a
    /// project without one belongs to: the first shift organization, else
    /// the first. Null only with none at all.
    pub fn defaultOrganization(self: *Store) Error!?Uuid {
        return self.defaultOrgId();
    }

    fn defaultOrgId(self: *Store) Error!?Uuid {
        return self.oneId(
            \\SELECT id FROM organizations WHERE archived_ts IS NULL AND deleted_ts IS NULL
            \\ORDER BY tracking <> 'shift', rowid LIMIT 1
        , .{});
    }

    /// Moves a project to another organization, with all its time.
    pub fn moveProject(self: *Store, project_id: Uuid, org_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        _ = try self.oneInt(
            \\SELECT 1 FROM organizations WHERE id = ? AND deleted_ts IS NULL
        , .{blob(&org_id)}) orelse return error.NotFound;
        try self.db.exec(
            \\UPDATE projects SET organization_id = ?, updated_ts = ? WHERE id = ? AND deleted_ts IS NULL
        , .{ blob(&org_id), now, blob(&project_id) });
        if (self.db.changes() == 0) return error.NotFound;
        try self.commit();
    }

    // ── Clients, projects, workspaces ─────────────────────────────────────

    pub fn createClient(self: *Store, name: []const u8, now: i64) Error!Uuid {
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO clients (id, name, created_ts, updated_ts) VALUES (?, ?, ?, ?)
        , .{ blob(&new), name, now, now });
        return new;
    }

    /// Clients not archived or deleted, by name. Allocated in `arena`.
    pub fn clients(self: *Store, arena: Allocator) Error![]Client {
        var stmt = try self.db.prepare(
            \\SELECT id, name FROM clients
            \\WHERE archived_ts IS NULL AND deleted_ts IS NULL
            \\ORDER BY name COLLATE NOCASE
        );
        defer stmt.deinit();
        var out: std.ArrayList(Client) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .name = try stmt.text(arena, 1),
        });
        return out.items;
    }

    /// Creates a project in `p.organization_id`, else the default
    /// organization (see `defaultOrganization`). `NotFound` for an
    /// organization that's gone.
    pub fn createProject(self: *Store, p: NewProject, now: i64) Error!Uuid {
        const org = if (p.organization_id) |o| o else try self.defaultOrgId();
        if (p.organization_id) |o| {
            _ = try self.oneInt(
                \\SELECT 1 FROM organizations WHERE id = ? AND deleted_ts IS NULL
            , .{blob(&o)}) orelse return error.NotFound;
        }
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO projects (id, client_id, name, color, organization_id, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?)
        , .{ blob(&new), optBlob(&p.client_id), p.name, p.color, optBlob(&org), now, now });
        return new;
    }

    /// Projects not archived or deleted, by name, each with its
    /// organization (the default one for a project without). Allocated in
    /// `arena`.
    pub fn projects(self: *Store, arena: Allocator) Error![]Project {
        const fallback = try self.defaultOrgId();
        var stmt = try self.db.prepare(
            \\SELECT id, client_id, name, color, coalesce(organization_id, ?) FROM projects
            \\WHERE archived_ts IS NULL AND deleted_ts IS NULL
            \\ORDER BY name COLLATE NOCASE
        );
        defer stmt.deinit();
        try stmt.bindAll(.{optBlob(&fallback)});
        var out: std.ArrayList(Project) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .client_id = try optId(stmt, 1),
            .name = try stmt.text(arena, 2),
            .color = try stmt.optText(arena, 3),
            .organization_id = try optId(stmt, 4),
        });
        return out.items;
    }

    pub fn createWorkspace(self: *Store, project_id: Uuid, name: []const u8, now: i64) Error!Uuid {
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO workspaces (id, project_id, name, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?)
        , .{ blob(&new), blob(&project_id), name, now, now });
        return new;
    }

    /// A project's workspaces not archived or deleted, by name. Allocated in
    /// `arena`.
    pub fn workspaces(self: *Store, arena: Allocator, project_id: Uuid) Error![]Workspace {
        var stmt = try self.db.prepare(
            \\SELECT id, name FROM workspaces
            \\WHERE project_id = ? AND archived_ts IS NULL AND deleted_ts IS NULL
            \\ORDER BY name COLLATE NOCASE
        );
        defer stmt.deinit();
        try stmt.bindAll(.{blob(&project_id)});
        var out: std.ArrayList(Workspace) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .project_id = project_id,
            .name = try stmt.text(arena, 1),
        });
        return out.items;
    }

    /// Every active workspace, by project then name. Allocated in `arena`.
    pub fn allWorkspaces(self: *Store, arena: Allocator) Error![]Workspace {
        var stmt = try self.db.prepare(
            \\SELECT id, project_id, name FROM workspaces
            \\WHERE archived_ts IS NULL AND deleted_ts IS NULL
            \\ORDER BY project_id, name COLLATE NOCASE
        );
        defer stmt.deinit();
        var out: std.ArrayList(Workspace) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .project_id = try id(stmt, 1),
            .name = try stmt.text(arena, 2),
        });
        return out.items;
    }

    /// Renames a project, moves it to another client, or changes its color
    /// (`#rrggbb`; null for none). Its organization stays (`moveProject`).
    pub fn editProject(self: *Store, project_id: Uuid, edit: NewProject, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE projects SET name = ?, client_id = ?, color = ?, updated_ts = ?
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{ edit.name, optBlob(&edit.client_id), edit.color, now, blob(&project_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// Deletes a project and its workspaces. Its time stays, unassigned, so
    /// deleting a project never loses hours.
    pub fn deleteProject(self: *Store, project_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        try self.db.exec(
            \\UPDATE projects SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&project_id) });
        if (self.db.changes() == 0) return error.NotFound;
        try self.db.exec(
            \\UPDATE workspaces SET deleted_ts = ?, updated_ts = ?1
            \\WHERE project_id = ? AND deleted_ts IS NULL
        , .{ now, blob(&project_id) });
        try self.db.exec(
            \\UPDATE entries SET project_id = NULL, workspace_id = NULL, updated_ts = ?
            \\WHERE project_id = ? AND deleted_ts IS NULL
        , .{ now, blob(&project_id) });
        try self.commit();
    }

    pub const ProjectUsage = struct {
        project_id: Uuid,
        entries: i64,
        /// All time, a running entry counted up to `now`.
        seconds: i64,
        /// When its latest entry started.
        last_ts: i64,
    };

    /// How much each active project has been used, for projects with any
    /// time. Allocated in `arena`.
    pub fn projectUsage(self: *Store, arena: Allocator, now: i64) Error![]ProjectUsage {
        var stmt = try self.db.prepare(
            \\SELECT e.project_id, count(*), sum(max(0, coalesce(e.out_ts, ?) - e.in_ts)), max(e.in_ts)
            \\FROM entries e JOIN projects p ON p.id = e.project_id
            \\WHERE e.deleted_ts IS NULL AND p.deleted_ts IS NULL
            \\GROUP BY e.project_id
        );
        defer stmt.deinit();
        try stmt.bindAll(.{now});
        var out: std.ArrayList(ProjectUsage) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .project_id = try id(stmt, 0),
            .entries = stmt.int(1),
            .seconds = stmt.int(2),
            .last_ts = stmt.int(3),
        });
        return out.items;
    }

    // ── Entries ───────────────────────────────────────────────────────────

    /// Stops the running entry, if any, and starts a new one at `at`.
    /// Starting work ends a break in progress.
    pub fn startEntry(self: *Store, e: NewEntry, at: Stamp) Error!Uuid {
        try self.begin();
        errdefer self.rollback();

        const project_id = try self.projectFor(e.project_id, e.workspace_id);
        _ = try self.closeRunning(at.ts);
        _ = try self.closeBreak(at.ts);

        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO entries (id, project_id, workspace_id, in_ts, utc_offset_secs, tz,
            \\                     source, note, kind, meeting_id, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        , .{
            blob(&new),         optBlob(&project_id), optBlob(&e.workspace_id),
            at.ts,              at.utc_offset_secs,   at.tz,
            @tagName(e.source), e.note,               @tagName(e.kind),
            optBlob(&e.meeting_id), at.ts,            at.ts,
        });
        try self.inheritFocus(new);
        try self.labelFromFocus(new);

        try self.commit();
        return new;
    }

    /// Starts work on `e`'s project at `at` as a layer over the meeting
    /// `meeting_id` (the call's first entry): you're working through the
    /// call. The running entry stops there, as `startEntry` stops it. With
    /// `e.kind` a meeting, it picks the call up again instead: same
    /// project, title, and focus as `meeting_id`. `NotFound` if that isn't
    /// a meeting; `Conflict` if it needs your attention (focus) and `e` is
    /// work.
    pub fn startInMeeting(self: *Store, e: NewEntry, meeting_id: Uuid, at: Stamp) Error!Uuid {
        const meeting_focus = try self.oneInt(
            \\SELECT focus FROM entries WHERE id = ? AND kind = 'meeting' AND deleted_ts IS NULL
        , .{blob(&meeting_id)}) orelse return error.NotFound;
        var layered = e;
        layered.meeting_id = meeting_id;
        if (e.kind == .meeting) {
            var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena.deinit();
            const first = (try self.entryById(arena.allocator(), meeting_id)) orelse return error.NotFound;
            layered.project_id = first.project_id;
            layered.workspace_id = first.workspace_id;
            layered.note = first.note;
            return self.startEntry(layered, at);
        }
        if (meeting_focus != 0) return error.Conflict;
        return self.startEntry(layered, at);
    }

    /// Gives a meeting `entry_id` the focus of the meeting it continues,
    /// else of the last other meeting with its title (case and spaces at
    /// the ends aside), so a recurring meeting keeps it. Work is left
    /// alone.
    fn inheritFocus(self: *Store, entry_id: Uuid) Error!void {
        try self.db.exec(
            \\UPDATE entries SET focus = coalesce(
            \\    (SELECT p.focus FROM entries p WHERE p.id = entries.meeting_id),
            \\    (SELECT p.focus FROM entries p
            \\     WHERE p.kind = 'meeting' AND p.deleted_ts IS NULL AND p.meeting_id IS NULL
            \\       AND p.id <> entries.id AND p.note IS NOT NULL
            \\       AND lower(trim(p.note)) = lower(trim(entries.note))
            \\     ORDER BY p.in_ts DESC, p.rowid DESC LIMIT 1),
            \\    focus)
            \\WHERE id = ? AND kind = 'meeting'
        , .{blob(&entry_id)});
    }

    /// Marks a meeting as needing your attention (`focus`), or as one you
    /// can work through: the call's first entry and every entry that
    /// continues it, given any of them. Later meetings with its title take
    /// it on. `NotFound` unless `entry_id` is a meeting.
    pub fn setMeetingFocus(self: *Store, entry_id: Uuid, on: bool, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        const first = try self.oneId(
            \\SELECT coalesce(meeting_id, id) FROM entries
            \\WHERE id = ? AND kind = 'meeting' AND deleted_ts IS NULL
        , .{blob(&entry_id)}) orelse return error.NotFound;
        try self.db.exec(
            \\UPDATE entries SET focus = ?, updated_ts = ?
            \\WHERE kind = 'meeting' AND deleted_ts IS NULL AND (id = ?3 OR meeting_id = ?3)
        , .{ @as(i64, @intFromBool(on)), now, blob(&first) });
        try self.commit();
    }

    /// Records time after the fact, like a meeting: an entry with both ends,
    /// which leaves the running entry alone. `at` is when it started.
    pub fn addEntry(self: *Store, e: NewEntry, at: Stamp, out_ts: i64) Error!Uuid {
        try self.begin();
        errdefer self.rollback();
        const project_id = try self.projectFor(e.project_id, e.workspace_id);
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO entries (id, project_id, workspace_id, in_ts, utc_offset_secs, tz, out_ts,
            \\                     source, note, kind, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?11, ?11)
        , .{
            blob(&new),       optBlob(&project_id), optBlob(&e.workspace_id),
            at.ts,            at.utc_offset_secs,   at.tz,
            out_ts,           @tagName(e.source),   e.note,
            @tagName(e.kind), self.nowTs(),
        });
        try self.inheritFocus(new);
        try self.commit();
        return new;
    }

    /// Everything about an entry a timesheet can change.
    pub const EntryEdit = struct {
        /// Implied by `workspace_id` when null.
        project_id: ?Uuid,
        workspace_id: ?Uuid,
        in_ts: i64,
        /// null keeps a running entry running; a running entry given an end
        /// stops.
        out_ts: ?i64,
        note: ?[]const u8,
    };

    /// Replaces an entry's project, times, and note. `Conflict` if it would
    /// end before it starts.
    pub fn editEntry(self: *Store, entry_id: Uuid, edit: EntryEdit, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        const project_id = try self.projectFor(edit.project_id, edit.workspace_id);
        // A running meeting renamed once its call's name is known takes the
        // focus of the last meeting with that name.
        const renamed = try self.oneInt(
            \\SELECT 1 FROM entries
            \\WHERE id = ? AND kind = 'meeting' AND out_ts IS NULL AND meeting_id IS NULL
            \\  AND note IS NOT ?
        , .{ blob(&entry_id), edit.note }) != null;
        // A running timer moved to another project, as an unassigned one
        // given a project is, takes the focus's label if it's on it.
        const moved = edit.out_ts == null and try self.oneInt(
            \\SELECT 1 FROM entries WHERE id = ? AND out_ts IS NULL AND project_id IS NOT ?
        , .{ blob(&entry_id), optBlob(&project_id) }) != null;
        try self.db.exec(
            \\UPDATE entries SET project_id = ?, workspace_id = ?, in_ts = ?, out_ts = ?, note = ?,
            \\                   updated_ts = ?
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{ optBlob(&project_id), optBlob(&edit.workspace_id), edit.in_ts, edit.out_ts, edit.note, now, blob(&entry_id) });
        if (self.db.changes() == 0) return error.NotFound;
        if (renamed) try self.inheritFocus(entry_id);
        if (moved) try self.labelFromFocus(entry_id);
        try self.commit();
    }

    /// A running entry that began this close to a focus change takes the
    /// change whole, rather than leaving a sliver before it.
    pub const label_grace_secs = 60;

    /// Labels work `entry_id` with the set focus's note, if the focus is on
    /// its project (any work, for a focus with no project). A label typed
    /// by hand stays; one that's the focus's note already is taken as the
    /// focus's, as when work picks up again after a meeting.
    fn labelFromFocus(self: *Store, entry_id: Uuid) Error!void {
        try self.db.exec(
            \\UPDATE entries SET (note, focus_id) = (
            \\    SELECT f.note, f.id FROM focuses f
            \\    WHERE f.out_ts IS NULL AND f.deleted_ts IS NULL
            \\      AND (f.project_id IS NULL OR f.project_id = entries.project_id))
            \\WHERE id = ? AND kind = 'work'
            \\  AND EXISTS (
            \\    SELECT 1 FROM focuses f
            \\    WHERE f.out_ts IS NULL AND f.deleted_ts IS NULL
            \\      AND (f.project_id IS NULL OR f.project_id = entries.project_id)
            \\      AND (entries.note IS NULL OR trim(entries.note) = '' OR entries.note = f.note))
        , .{blob(&entry_id)});
    }

    /// After the focus changes at `at`: running work takes the set focus's
    /// label if it's on the focus's project, and drops one a focus that
    /// ended or moved gave it. A label typed by hand stays. The entry
    /// splits at `at`, so the time before keeps its label, unless it began
    /// within `label_grace_secs` of then.
    fn relabelRunning(self: *Store, at: i64, now: i64) Error!void {
        var stmt = try self.db.prepare(
            \\SELECT e.id, e.in_ts, e.focus_id,
            \\       e.note IS NULL OR trim(e.note) = ''
            \\         OR (e.focus_id IS NOT NULL
            \\             AND e.note IS (SELECT note FROM focuses WHERE id = e.focus_id)),
            \\       (SELECT f.id FROM focuses f
            \\        WHERE f.out_ts IS NULL AND f.deleted_ts IS NULL
            \\          AND (f.project_id IS NULL OR f.project_id = e.project_id))
            \\FROM entries e WHERE e.out_ts IS NULL AND e.deleted_ts IS NULL AND e.kind = 'work'
        );
        defer stmt.deinit();
        if (!try stmt.step()) return;
        const running = try id(stmt, 0);
        const in_ts = stmt.int(1);
        const has = try optId(stmt, 2);
        const ours = stmt.int(3) != 0;
        const want = try optId(stmt, 4);
        if (!ours) return;
        if (has == null and want == null) return;
        if (has != null and want != null and has.?.eql(want.?)) return;

        if (at <= in_ts + label_grace_secs) {
            try self.db.exec(
                \\UPDATE entries SET note = (SELECT note FROM focuses WHERE id = ?1), focus_id = ?1,
                \\                   updated_ts = ?2
                \\WHERE id = ?3
            , .{ optBlob(&want), now, blob(&running) });
            return;
        }
        try self.db.exec("UPDATE entries SET out_ts = ?, updated_ts = ? WHERE id = ?", .{ at, now, blob(&running) });
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO entries (id, project_id, workspace_id, in_ts, utc_offset_secs, tz, source,
            \\                     note, kind, meeting_id, focus_id, created_ts, updated_ts)
            \\SELECT ?1, project_id, workspace_id, ?2, utc_offset_secs, tz, source,
            \\       (SELECT note FROM focuses WHERE id = ?3), kind, meeting_id, ?3, ?4, ?4
            \\FROM entries WHERE id = ?5
        , .{ blob(&new), at, optBlob(&want), now, blob(&running) });
    }

    pub fn deleteEntry(self: *Store, entry_id: Uuid, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE entries SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&entry_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    fn nowTs(self: *Store) i64 {
        return Io.Clock.real.now(self.io).toSeconds();
    }

    /// Brings back a deleted entry as it was, e.g. to undo deleting it.
    /// `NotFound` unless it's deleted; `Conflict` if it was running and
    /// another entry runs now.
    pub fn restoreEntry(self: *Store, entry_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        const running = try self.oneInt(
            \\SELECT out_ts IS NULL FROM entries WHERE id = ? AND deleted_ts IS NOT NULL
        , .{blob(&entry_id)}) orelse return error.NotFound;
        if (running != 0 and try self.oneInt(
            \\SELECT 1 FROM entries WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{}) != null) return error.Conflict;
        try self.db.exec(
            \\UPDATE entries SET deleted_ts = NULL, updated_ts = ? WHERE id = ?
        , .{ now, blob(&entry_id) });
        try self.commit();
    }

    /// Makes an entry a meeting, or plain work again. A meeting's note is
    /// its title.
    pub fn setEntryKind(self: *Store, entry_id: Uuid, kind: EntryKind, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE entries SET kind = ?, updated_ts = ? WHERE id = ? AND deleted_ts IS NULL
        , .{ @tagName(kind), now, blob(&entry_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// Replaces an entry's note; null clears it.
    pub fn setEntryNote(self: *Store, entry_id: Uuid, note: ?[]const u8, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE entries SET note = ?, updated_ts = ? WHERE id = ? AND deleted_ts IS NULL
        , .{ note, now, blob(&entry_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// The project `workspace_id` belongs to, checked against `project_id`
    /// if both are given.
    fn projectFor(self: *Store, project_id: ?Uuid, workspace_id: ?Uuid) Error!?Uuid {
        const ws = workspace_id orelse return project_id;
        const owner = try self.oneId("SELECT project_id FROM workspaces WHERE id = ?", .{blob(&ws)}) orelse
            return error.NotFound;
        if (project_id) |p| if (!p.eql(owner)) return error.Mismatch;
        return owner;
    }

    /// Stops the running entry at `now`. Returns its id, or null if nothing
    /// was running or it was dropped for ending the second it started.
    pub fn stopEntry(self: *Store, now: i64) Error!?Uuid {
        try self.begin();
        errdefer self.rollback();
        const stopped = try self.closeRunning(now);
        try self.commit();
        return stopped;
    }

    /// An entry that would end at or before it started (stopped the same
    /// second, or a clock jump) is soft-deleted rather than violating
    /// `out_ts > in_ts`.
    fn closeRunning(self: *Store, now: i64) Error!?Uuid {
        var stmt = try self.db.prepare(
            \\SELECT id, in_ts FROM entries WHERE out_ts IS NULL AND deleted_ts IS NULL
        );
        defer stmt.deinit();
        if (!try stmt.step()) return null;
        const running = try id(stmt, 0);
        const in_ts = stmt.int(1);

        if (now > in_ts) {
            try self.db.exec("UPDATE entries SET out_ts = ?, updated_ts = ? WHERE id = ?", .{ now, now, blob(&running) });
            return running;
        }
        try self.db.exec("UPDATE entries SET deleted_ts = ?, updated_ts = ? WHERE id = ?", .{ now, now, blob(&running) });
        return null;
    }

    /// The running entry, if any. Allocated in `arena`.
    pub fn runningEntry(self: *Store, arena: Allocator) Error!?Entry {
        const rows = try self.queryEntries(arena,
            \\WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{});
        return if (rows.len == 0) null else rows[0];
    }

    /// An entry that isn't deleted, by id. Allocated in `arena`.
    pub fn entryById(self: *Store, arena: Allocator, entry_id: Uuid) Error!?Entry {
        const rows = try self.queryEntries(arena,
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{blob(&entry_id)});
        return if (rows.len == 0) null else rows[0];
    }

    /// Entries overlapping `[from, to)`, running ones included, oldest first.
    /// Allocated in `arena`.
    pub fn entriesBetween(self: *Store, arena: Allocator, from: i64, to: i64) Error![]Entry {
        return self.queryEntries(arena,
            \\WHERE deleted_ts IS NULL AND in_ts < ? AND (out_ts IS NULL OR out_ts > ?)
            \\ORDER BY in_ts
        , .{ to, from });
    }

    /// Meetings overlapping `[from, to)`, a running one included, oldest
    /// first. Allocated in `arena`.
    pub fn meetingsBetween(self: *Store, arena: Allocator, from: i64, to: i64) Error![]Entry {
        return self.queryEntries(arena,
            \\WHERE kind = 'meeting' AND deleted_ts IS NULL AND in_ts < ? AND (out_ts IS NULL OR out_ts > ?)
            \\ORDER BY in_ts
        , .{ to, from });
    }

    fn queryEntries(self: *Store, arena: Allocator, comptime where: []const u8, values: anytype) Error![]Entry {
        var stmt = try self.db.prepare(
            \\SELECT id, project_id, workspace_id, in_ts, utc_offset_secs, tz, out_ts, source, note, kind,
            \\       meeting_id, focus, focus_id
            \\FROM entries
        ++ "\n" ++ where);
        defer stmt.deinit();
        try stmt.bindAll(values);
        var out: std.ArrayList(Entry) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .project_id = try optId(stmt, 1),
            .workspace_id = try optId(stmt, 2),
            .in_ts = stmt.int(3),
            .utc_offset_secs = stmt.int(4),
            .tz = try stmt.optText(arena, 5),
            .out_ts = stmt.optInt(6),
            .source = std.meta.stringToEnum(Source, stmt.bytes(7)) orelse return error.Corrupt,
            .note = try stmt.optText(arena, 8),
            .kind = std.meta.stringToEnum(EntryKind, stmt.bytes(9)) orelse return error.Corrupt,
            .meeting_id = try optId(stmt, 10),
            .focus = stmt.int(11) != 0,
            .focus_id = try optId(stmt, 12),
        });
        return out.items;
    }

    // ── Shifts and breaks ─────────────────────────────────────────────────

    /// Clocks in, with the day's scheduled break presets on the shift, or
    /// resumes the day's shift (see `resumeShift`). Fails with `Conflict` if
    /// a shift is already open.
    pub fn startShift(self: *Store, target_secs: i64, at: Stamp) Error!Uuid {
        try self.begin();
        errdefer self.rollback();
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        if (try self.resumeShift(arena.allocator(), at)) |resumed| {
            try self.commit();
            return resumed;
        }
        const new = try self.insertShift(target_secs, at);
        for (try self.scheduledBreaks(arena.allocator(), at, target_secs)) |b| {
            _ = try self.addBreak(new, b.in_ts, b.out_ts, at.ts);
        }
        try self.commit();
        return new;
    }

    /// Clocks in with no breaks, for a frontend that brings its own (the
    /// menu bar's draft already has the day's presets), or resumes the
    /// day's shift (see `resumeShift`), breaks and all. `Conflict` if a
    /// shift is already open.
    pub fn startEmptyShift(self: *Store, target_secs: i64, at: Stamp) Error!Uuid {
        try self.begin();
        errdefer self.rollback();
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const started = try self.resumeShift(arena.allocator(), at) orelse
            try self.insertShift(target_secs, at);
        try self.commit();
        return started;
    }

    /// Reopens the last shift if it ended earlier on `at`'s local day before
    /// its time was worked, like clocking out for a class and back in after:
    /// the same shift, not a fresh one. The time clocked out becomes a
    /// break, less what breaks on the shift (the class) already cover.
    /// Returns the shift, or null if there's none to resume. `Conflict` if a
    /// shift is open.
    fn resumeShift(self: *Store, arena: Allocator, at: Stamp) Error!?Uuid {
        if (try self.currentShift(arena) != null) return error.Conflict;
        const rows = try self.queryShifts(arena,
            \\WHERE deleted_ts IS NULL AND out_ts IS NOT NULL ORDER BY out_ts DESC LIMIT 1
        , .{});
        if (rows.len == 0) return null;
        const last = rows[0];
        const out_ts = last.out_ts.?;
        const midnight = at.ts - @mod(at.ts + at.utc_offset_secs, std.time.s_per_day);
        if (out_ts < midnight or out_ts > at.ts) return null;
        const brks = try self.breaks(arena, last.id);
        if (clockOut(last, brks, out_ts) <= out_ts) return null;

        // Breaks are oldest first, so one sweep finds the gaps they leave.
        var cursor = out_ts;
        for (brks) |b| {
            const end = b.out_ts orelse continue;
            if (end <= cursor) continue;
            if (b.in_ts >= at.ts) break;
            if (b.in_ts - cursor >= min_break_secs) _ = try self.addBreak(last.id, cursor, b.in_ts, at.ts);
            cursor = @max(cursor, end);
        }
        if (at.ts - cursor >= min_break_secs) _ = try self.addBreak(last.id, cursor, at.ts, at.ts);

        try self.db.exec(
            \\UPDATE shifts SET out_ts = NULL, updated_ts = ? WHERE id = ?
        , .{ at.ts, blob(&last.id) });
        return last.id;
    }

    fn insertShift(self: *Store, target_secs: i64, at: Stamp) Error!Uuid {
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO shifts (id, in_ts, utc_offset_secs, tz, target_secs, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?)
        , .{ blob(&new), at.ts, at.utc_offset_secs, at.tz, target_secs, at.ts, at.ts });
        return new;
    }

    /// The breaks the enabled scheduled presets put on a `target_secs` shift
    /// clocking in `at`, with the one-off breaks for its local day: presets
    /// for its local weekday, cut to start no earlier than clock in, and none
    /// starting after the clock out they push to. Oldest first. Allocated in
    /// `arena`.
    pub fn scheduledBreaks(self: *Store, arena: Allocator, at: Stamp, target_secs: i64) Error![]core.shift.Interval {
        const local_ts = at.ts + at.utc_offset_secs;
        const midnight = at.ts - @mod(local_ts, std.time.s_per_day);
        // 1 January 1970 was a Thursday, ISO weekday 4.
        const weekday: u3 = @intCast(@mod(@divFloor(local_ts, std.time.s_per_day) + 3, 7) + 1);

        var out: std.ArrayList(core.shift.Interval) = .empty;
        for (try self.breakPresets(arena)) |p| {
            if (!p.enabled or !p.appliesOn(weekday)) continue;
            const times = switch (p.rule) {
                .scheduled => |t| t,
                .window => continue,
            };
            const end = midnight + times.end_secs;
            if (end <= at.ts) continue;
            try out.append(arena, .{ .in_ts = @max(at.ts, midnight + times.start_secs), .out_ts = end });
        }
        // And the one-off breaks that start that day.
        for (try self.oneOffBreaks(arena, midnight, midnight + std.time.s_per_day)) |o| {
            if (o.in_ts < midnight or o.out_ts <= at.ts) continue;
            try out.append(arena, .{ .in_ts = @max(at.ts, o.in_ts), .out_ts = o.out_ts });
        }
        std.mem.sort(core.shift.Interval, out.items, {}, struct {
            fn lessThan(_: void, l: core.shift.Interval, r: core.shift.Interval) bool {
                return l.in_ts < r.in_ts;
            }
        }.lessThan);

        // Breaks after clock out don't count, so they'd only be clutter.
        const out_ts = core.shift.clockIn(target_secs, at.ts, out.items);
        var kept: usize = 0;
        for (out.items) |b| {
            if (b.in_ts >= out_ts) continue;
            out.items[kept] = b;
            kept += 1;
        }
        return out.items[0..kept];
    }

    /// The open shift, if any. Allocated in `arena`.
    pub fn currentShift(self: *Store, arena: Allocator) Error!?Shift {
        const rows = try self.queryShifts(arena,
            \\WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{});
        return if (rows.len == 0) null else rows[0];
    }

    /// A shift that isn't deleted, by id. Allocated in `arena`.
    pub fn shiftById(self: *Store, arena: Allocator, shift_id: Uuid) Error!?Shift {
        const rows = try self.queryShifts(arena,
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{blob(&shift_id)});
        return if (rows.len == 0) null else rows[0];
    }

    /// Shifts overlapping `[from, to)`, the open one included, oldest first.
    /// Allocated in `arena`.
    pub fn shiftsBetween(self: *Store, arena: Allocator, from: i64, to: i64) Error![]Shift {
        return self.queryShifts(arena,
            \\WHERE deleted_ts IS NULL AND in_ts < ? AND (out_ts IS NULL OR out_ts > ?)
            \\ORDER BY in_ts
        , .{ to, from });
    }

    fn queryShifts(self: *Store, arena: Allocator, comptime where: []const u8, values: anytype) Error![]Shift {
        var stmt = try self.db.prepare(
            \\SELECT id, in_ts, utc_offset_secs, tz, target_secs, out_ts FROM shifts
        ++ "\n" ++ where);
        defer stmt.deinit();
        try stmt.bindAll(values);
        var out: std.ArrayList(Shift) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .in_ts = stmt.int(1),
            .utc_offset_secs = stmt.int(2),
            .tz = try stmt.optText(arena, 3),
            .target_secs = stmt.int(4),
            .out_ts = stmt.optInt(5),
        });
        return out.items;
    }

    /// Edits a shift's clock in or length; null fields are left alone.
    pub fn editShift(self: *Store, shift_id: Uuid, edit: struct { in_ts: ?i64 = null, target_secs: ?i64 = null }, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE shifts SET in_ts = coalesce(?, in_ts), target_secs = coalesce(?, target_secs),
            \\                  updated_ts = ?
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{ edit.in_ts, edit.target_secs, now, blob(&shift_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// Records a shift after the fact, with both ends, e.g. a day you forgot
    /// to clock in. Its length is the time between them. `Conflict` if it
    /// ends before it starts.
    pub fn addShift(self: *Store, at: Stamp, out_ts: i64) Error!Uuid {
        if (out_ts <= at.ts) return error.Conflict;
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO shifts (id, in_ts, utc_offset_secs, tz, target_secs, out_ts, created_ts,
            \\                    updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?7, ?7)
        , .{ blob(&new), at.ts, at.utc_offset_secs, at.tz, out_ts - at.ts, out_ts, self.nowTs() });
        return new;
    }

    /// Moves an ended shift's clock in and clock out. `NotFound` for the
    /// open shift (its clock out isn't known yet) or a deleted one;
    /// `Conflict` if it would end before it starts.
    pub fn setShiftTimes(self: *Store, shift_id: Uuid, in_ts: i64, out_ts: i64, now: i64) Error!void {
        if (out_ts <= in_ts) return error.Conflict;
        try self.db.exec(
            \\UPDATE shifts SET in_ts = ?, out_ts = ?, updated_ts = ?
            \\WHERE id = ? AND out_ts IS NOT NULL AND deleted_ts IS NULL
        , .{ in_ts, out_ts, now, blob(&shift_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// Deletes a shift and its breaks. Time tracked during it stays.
    pub fn deleteShift(self: *Store, shift_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        try self.db.exec(
            \\UPDATE shifts SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&shift_id) });
        if (self.db.changes() == 0) return error.NotFound;
        try self.db.exec(
            \\UPDATE breaks SET deleted_ts = ?, updated_ts = ?1 WHERE shift_id = ? AND deleted_ts IS NULL
        , .{ now, blob(&shift_id) });
        try self.commit();
    }

    /// Brings back a deleted shift and the breaks deleted with it, e.g. to
    /// undo deleting it. `NotFound` unless it's deleted; `Conflict` if it
    /// was open and another shift is open now.
    pub fn restoreShift(self: *Store, shift_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        const deleted = try self.oneInt(
            \\SELECT deleted_ts FROM shifts WHERE id = ? AND deleted_ts IS NOT NULL
        , .{blob(&shift_id)}) orelse return error.NotFound;
        const was_open = try self.oneInt(
            \\SELECT out_ts IS NULL FROM shifts WHERE id = ?
        , .{blob(&shift_id)}) orelse 0;
        if (was_open != 0 and try self.oneInt(
            \\SELECT 1 FROM shifts WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{}) != null) return error.Conflict;
        try self.db.exec(
            \\UPDATE shifts SET deleted_ts = NULL, updated_ts = ? WHERE id = ?
        , .{ now, blob(&shift_id) });
        // Only the breaks that went with it, not ones deleted before.
        try self.db.exec(
            \\UPDATE breaks SET deleted_ts = NULL, updated_ts = ? WHERE shift_id = ? AND deleted_ts = ?
        , .{ now, blob(&shift_id), deleted });
        try self.commit();
    }

    /// Clocks out of the open shift at `now`, ending the running break and
    /// entry with it. Returns the shift's id, or null if none was open.
    pub fn endShift(self: *Store, now: i64) Error!?Uuid {
        try self.begin();
        errdefer self.rollback();
        const ended = try self.closeShift(now);
        try self.commit();
        return ended;
    }

    fn closeShift(self: *Store, out_ts: i64) Error!?Uuid {
        var stmt = try self.db.prepare(
            \\SELECT id, in_ts FROM shifts WHERE out_ts IS NULL AND deleted_ts IS NULL
        );
        defer stmt.deinit();
        if (!try stmt.step()) return null;
        const shift_id = try id(stmt, 0);
        const in_ts = stmt.int(1);

        _ = try self.closeBreak(out_ts);
        _ = try self.closeRunning(out_ts);
        // Clocked out the second it started: nothing to keep.
        const sql = if (out_ts > in_ts)
            "UPDATE shifts SET out_ts = ?, updated_ts = ?1 WHERE id = ?"
        else
            "UPDATE shifts SET deleted_ts = ?, updated_ts = ?1 WHERE id = ?";
        try self.db.exec(sql, .{ out_ts, blob(&shift_id) });
        return shift_id;
    }

    /// Stops the running entry where a planned break on the open shift
    /// began, if one began after the entry started and by `now`: a class at
    /// 11 isn't project time, even if nobody stopped the timer. An entry
    /// started during the break is work anyway and keeps running. The focus
    /// ends there the same way. Returns the entry stopped, if any.
    pub fn stopForBreaks(self: *Store, arena: Allocator, now: i64) Error!?Uuid {
        try self.begin();
        errdefer self.rollback();
        const stopped = try self.stopRunningForBreaks(arena, now);
        _ = try self.endFocusForBreaks(arena, now);
        try self.commit();
        return stopped;
    }

    fn stopRunningForBreaks(self: *Store, arena: Allocator, now: i64) Error!?Uuid {
        const entry = try self.runningEntry(arena) orelse return null;
        const shift = try self.currentShift(arena) orelse return null;
        var at: ?i64 = null;
        for (try self.breaks(arena, shift.id)) |b| {
            if (b.in_ts > entry.in_ts and b.in_ts <= now and (at == null or b.in_ts < at.?)) at = b.in_ts;
        }
        const end = at orelse return null;
        try self.db.exec("UPDATE entries SET out_ts = ?, updated_ts = ? WHERE id = ?", .{ end, now, blob(&entry.id) });
        return entry.id;
    }

    /// Housekeeping, run whenever a frontend looks at the store. A running
    /// entry stops where a planned break began (see `stopForBreaks`). A
    /// shift nobody clocked out of ends at its expected clock out once
    /// that's `stale_after_secs` past; a break running that long was
    /// forgotten, not taken, so it's dropped first. Returns whether a shift
    /// was closed.
    pub fn closeStaleShift(self: *Store, arena: Allocator, now: i64) Error!bool {
        try self.begin();
        errdefer self.rollback();
        _ = try self.stopRunningForBreaks(arena, now);
        _ = try self.endFocusForBreaks(arena, now);

        try self.db.exec(
            \\UPDATE breaks SET deleted_ts = ?1, updated_ts = ?1
            \\WHERE out_ts IS NULL AND deleted_ts IS NULL AND in_ts < ?1 - ?2
        , .{ now, stale_after_secs });

        const shift = try self.currentShift(arena) orelse {
            try self.commit();
            return false;
        };
        const out = clockOut(shift, try self.breaks(arena, shift.id), now);
        const stale = out < now - stale_after_secs;
        if (stale) _ = try self.closeShift(out);
        try self.commit();
        return stale;
    }

    /// A shift's breaks, oldest first. Allocated in `arena`.
    pub fn breaks(self: *Store, arena: Allocator, shift_id: Uuid) Error![]Break {
        var stmt = try self.db.prepare(
            \\SELECT id, in_ts, out_ts FROM breaks
            \\WHERE shift_id = ? AND deleted_ts IS NULL
            \\ORDER BY in_ts
        );
        defer stmt.deinit();
        try stmt.bindAll(.{blob(&shift_id)});
        var out: std.ArrayList(Break) = .empty;
        while (try stmt.step()) try out.append(arena, .{
            .id = try id(stmt, 0),
            .shift_id = shift_id,
            .in_ts = stmt.int(1),
            .out_ts = stmt.optInt(2),
        });
        return out.items;
    }

    /// A break that isn't deleted, by id.
    pub fn breakById(self: *Store, break_id: Uuid) Error!?Break {
        var stmt = try self.db.prepare(
            \\SELECT shift_id, in_ts, out_ts FROM breaks WHERE id = ? AND deleted_ts IS NULL
        );
        defer stmt.deinit();
        try stmt.bindAll(.{blob(&break_id)});
        if (!try stmt.step()) return null;
        return .{ .id = break_id, .shift_id = try id(stmt, 0), .in_ts = stmt.int(1), .out_ts = stmt.optInt(2) };
    }

    /// Goes on break from the open shift, stopping the running entry.
    /// `NotFound` if off shift, `Conflict` if already on break.
    pub fn startBreak(self: *Store, now: i64) Error!Uuid {
        try self.begin();
        errdefer self.rollback();

        const shift_id = try self.oneId(
            \\SELECT id FROM shifts WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{}) orelse return error.NotFound;
        _ = try self.closeRunning(now);
        _ = try self.closeFocusForBreak(now, now);

        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO breaks (id, shift_id, in_ts, created_ts, updated_ts) VALUES (?, ?, ?, ?3, ?3)
        , .{ blob(&new), blob(&shift_id), now });
        try self.commit();
        return new;
    }

    /// Ends the running break. Returns its id, or null if none was running
    /// or it was shorter than `min_break_secs` and dropped.
    pub fn endBreak(self: *Store, now: i64) Error!?Uuid {
        try self.begin();
        errdefer self.rollback();
        const ended = try self.closeBreak(now);
        try self.commit();
        return ended;
    }

    fn closeBreak(self: *Store, now: i64) Error!?Uuid {
        var stmt = try self.db.prepare(
            \\SELECT id, in_ts FROM breaks WHERE out_ts IS NULL AND deleted_ts IS NULL
        );
        defer stmt.deinit();
        if (!try stmt.step()) return null;
        const brk = try id(stmt, 0);
        const in_ts = stmt.int(1);

        if (now - in_ts >= min_break_secs) {
            try self.db.exec("UPDATE breaks SET out_ts = ?, updated_ts = ?1 WHERE id = ?", .{ now, blob(&brk) });
            return brk;
        }
        try self.db.exec("UPDATE breaks SET deleted_ts = ?, updated_ts = ?1 WHERE id = ?", .{ now, blob(&brk) });
        return null;
    }

    /// Records a break with both ends, e.g. a planned lunch. `Conflict` if
    /// it ends before it starts.
    pub fn addBreak(self: *Store, shift_id: Uuid, in_ts: i64, out_ts: i64, now: i64) Error!Uuid {
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO breaks (id, shift_id, in_ts, out_ts, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?5, ?5)
        , .{ blob(&new), blob(&shift_id), in_ts, out_ts, now });
        return new;
    }

    /// Creates or replaces a break under an id the caller chose, so a UI's
    /// own ids for breaks carry through. `out_ts` null is the running break,
    /// which stops the running entry, as `startBreak` does.
    /// A break stays on the shift it was made on: `Conflict` if `break_id`
    /// is another shift's, deleted or not, so a frontend holding on to
    /// yesterday's breaks can't move them onto today.
    pub fn putBreak(self: *Store, break_id: Uuid, shift_id: Uuid, in_ts: i64, out_ts: ?i64, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        if (try self.oneId("SELECT shift_id FROM breaks WHERE id = ?", .{blob(&break_id)})) |on| {
            if (!on.eql(shift_id)) return error.Conflict;
        }
        if (out_ts == null) {
            _ = try self.closeRunning(@max(in_ts, now));
            _ = try self.closeFocusForBreak(in_ts, now);
        }
        try self.db.exec(
            \\INSERT INTO breaks (id, shift_id, in_ts, out_ts, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?5, ?5)
            \\ON CONFLICT (id) DO UPDATE SET
            \\    in_ts = excluded.in_ts, out_ts = excluded.out_ts,
            \\    updated_ts = excluded.updated_ts, deleted_ts = NULL
        , .{ blob(&break_id), blob(&shift_id), in_ts, out_ts, now });
        try self.commit();
    }

    pub fn editBreak(self: *Store, break_id: Uuid, in_ts: i64, out_ts: i64, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE breaks SET in_ts = ?, out_ts = ?, updated_ts = ? WHERE id = ? AND deleted_ts IS NULL
        , .{ in_ts, out_ts, now, blob(&break_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    pub fn deleteBreak(self: *Store, break_id: Uuid, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE breaks SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&break_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    // ── One-off breaks ────────────────────────────────────────────────────

    /// One-off breaks not deleted that overlap `[from, to)`, oldest first.
    /// Allocated in `arena`.
    pub fn oneOffBreaks(self: *Store, arena: Allocator, from: i64, to: i64) Error![]OneOffBreak {
        var stmt = try self.db.prepare(
            \\SELECT id, name, icon, in_ts, out_ts, clock_link FROM one_off_breaks
            \\WHERE deleted_ts IS NULL AND in_ts < ? AND out_ts > ?
            \\ORDER BY in_ts, rowid
        );
        defer stmt.deinit();
        try stmt.bindAll(.{ to, from });
        var out: std.ArrayList(OneOffBreak) = .empty;
        while (try stmt.step()) try out.append(arena, try oneOffRow(arena, stmt));
        return out.items;
    }

    /// A one-off break that isn't deleted, by id. Allocated in `arena`.
    pub fn oneOffBreak(self: *Store, arena: Allocator, break_id: Uuid) Error!?OneOffBreak {
        var stmt = try self.db.prepare(
            \\SELECT id, name, icon, in_ts, out_ts, clock_link FROM one_off_breaks
            \\WHERE id = ? AND deleted_ts IS NULL
        );
        defer stmt.deinit();
        try stmt.bindAll(.{blob(&break_id)});
        return if (try stmt.step()) try oneOffRow(arena, stmt) else null;
    }

    fn oneOffRow(arena: Allocator, stmt: sqlite.Stmt) Error!OneOffBreak {
        return .{
            .id = try id(stmt, 0),
            .name = try stmt.text(arena, 1),
            .icon = if (stmt.isNull(2)) null else try stmt.text(arena, 2),
            .in_ts = stmt.int(3),
            .out_ts = stmt.int(4),
            .clock_link = stmt.int(5) != 0,
        };
    }

    /// Creates or replaces a one-off break under an id the caller chose.
    /// When you're on the shift for its day, it goes on that shift too, if
    /// it's still to come, starts before clock out, and no break there
    /// overlaps it; a changed one moves there, until it starts. `Conflict`
    /// if it ends before it starts or runs longer than `max_one_off_secs`.
    pub fn putOneOffBreak(self: *Store, o: OneOffBreak, now: i64) Error!void {
        if (o.out_ts <= o.in_ts or o.out_ts - o.in_ts > max_one_off_secs) return error.Conflict;
        // An empty icon is the default, like none.
        const icon: ?[]const u8 = if (o.icon) |i| (if (i.len == 0) null else i) else null;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        try self.begin();
        errdefer self.rollback();
        if (try self.oneOffBreak(a, o.id)) |old| try self.unplanOneOff(a, old, now);
        try self.db.exec(
            \\INSERT INTO one_off_breaks (id, name, icon, in_ts, out_ts, clock_link, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?7, ?7)
            \\ON CONFLICT (id) DO UPDATE SET
            \\    name = excluded.name, icon = excluded.icon, in_ts = excluded.in_ts,
            \\    out_ts = excluded.out_ts, clock_link = excluded.clock_link,
            \\    updated_ts = excluded.updated_ts, deleted_ts = NULL
        , .{ blob(&o.id), o.name, icon, o.in_ts, o.out_ts, o.clock_link, now });
        try self.planOneOff(a, o, now);
        try self.commit();
    }

    /// Deletes a one-off break, and takes it off the shift you're on if it
    /// hasn't started yet.
    pub fn deleteOneOffBreak(self: *Store, break_id: Uuid, now: i64) Error!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        try self.begin();
        errdefer self.rollback();
        const old = try self.oneOffBreak(arena.allocator(), break_id) orelse return error.NotFound;
        try self.unplanOneOff(arena.allocator(), old, now);
        try self.db.exec(
            \\UPDATE one_off_breaks SET deleted_ts = ?, updated_ts = ?1 WHERE id = ?
        , .{ now, blob(&break_id) });
        try self.commit();
    }

    /// Puts a one-off break on the open shift, if it's for that shift's day
    /// and fits (see `putOneOffBreak`). Clock in cuts one that started
    /// before it, as for scheduled breaks.
    fn planOneOff(self: *Store, arena: Allocator, o: OneOffBreak, now: i64) Error!void {
        const shift = try self.currentShift(arena) orelse return;
        const midnight = core.fmt.dayStart(shift.in_ts, shift.utc_offset_secs);
        if (o.in_ts < midnight or o.in_ts >= midnight + std.time.s_per_day) return;
        const start = @max(o.in_ts, shift.in_ts);
        if (o.out_ts <= now or o.out_ts <= start) return;
        const brks = try self.breaks(arena, shift.id);
        if (start >= clockOut(shift, brks, now)) return;
        for (brks) |b| {
            if (b.in_ts < o.out_ts and start < (b.out_ts orelse std.math.maxInt(i64))) return;
        }
        _ = try self.addBreak(shift.id, start, o.out_ts, now);
    }

    /// Takes a one-off break back off the open shift: the break it put
    /// there, if it hasn't started yet.
    fn unplanOneOff(self: *Store, arena: Allocator, o: OneOffBreak, now: i64) Error!void {
        const shift = try self.currentShift(arena) orelse return;
        const start = @max(o.in_ts, shift.in_ts);
        if (start <= now) return;
        try self.db.exec(
            \\UPDATE breaks SET deleted_ts = ?, updated_ts = ?1
            \\WHERE shift_id = ? AND in_ts = ? AND out_ts = ? AND deleted_ts IS NULL
        , .{ now, blob(&shift.id), start, o.out_ts });
    }

    // ── Alarms and settings ───────────────────────────────────────────────

    pub fn addAlarmRule(self: *Store, trigger: AlarmRule.Trigger, now: i64) Error!Uuid {
        const new: Uuid = .v7(self.io);
        const minutes: ?i64, const tod: ?i64, const preset: ?Blob = AlarmRule.columns(&trigger);
        try self.db.exec(
            \\INSERT INTO alarm_rules (id, kind, minutes, time_of_day_secs, preset_id, created_ts,
            \\                         updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?6, ?6)
        , .{ blob(&new), @tagName(trigger), minutes, tod, preset, now });
        return new;
    }

    /// All alarm rules, enabled or not, oldest first. Allocated in `arena`.
    pub fn alarmRules(self: *Store, arena: Allocator) Error![]AlarmRule {
        var stmt = try self.db.prepare(
            \\SELECT id, kind, minutes, time_of_day_secs, enabled, preset_id FROM alarm_rules
            \\WHERE deleted_ts IS NULL ORDER BY created_ts, rowid
        );
        defer stmt.deinit();
        var out: std.ArrayList(AlarmRule) = .empty;
        while (try stmt.step()) {
            const Kind = @typeInfo(AlarmRule.Trigger).@"union".tag_type.?;
            const kind = std.meta.stringToEnum(Kind, stmt.bytes(1)) orelse return error.Corrupt;
            try out.append(arena, .{
                .id = try id(stmt, 0),
                .trigger = switch (kind) {
                    .before_clock_out => .{ .before_clock_out = stmt.int(2) },
                    .at_time => .{ .at_time = stmt.int(3) },
                    .window_opens => .{ .window_opens = try id(stmt, 5) },
                    .before_window_closes => .{ .before_window_closes = .{
                        .minutes = stmt.int(2),
                        .preset_id = try id(stmt, 5),
                    } },
                    .before_break => .{ .before_break = stmt.int(2) },
                    .before_break_ends => .{ .before_break_ends = stmt.int(2) },
                },
                .enabled = stmt.int(4) != 0,
            });
        }
        return out.items;
    }

    /// Creates or replaces an alarm rule under an id the caller chose.
    pub fn putAlarmRule(self: *Store, rule: AlarmRule, now: i64) Error!void {
        const minutes: ?i64, const tod: ?i64, const preset: ?Blob = AlarmRule.columns(&rule.trigger);
        try self.db.exec(
            \\INSERT INTO alarm_rules (id, kind, minutes, time_of_day_secs, preset_id, enabled,
            \\                         created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?7, ?7)
            \\ON CONFLICT (id) DO UPDATE SET
            \\    kind = excluded.kind, minutes = excluded.minutes,
            \\    time_of_day_secs = excluded.time_of_day_secs, preset_id = excluded.preset_id,
            \\    enabled = excluded.enabled, updated_ts = excluded.updated_ts, deleted_ts = NULL
        , .{ blob(&rule.id), @tagName(rule.trigger), minutes, tod, preset, rule.enabled, now });
    }

    pub fn setAlarmEnabled(self: *Store, rule_id: Uuid, enabled: bool, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE alarm_rules SET enabled = ?, updated_ts = ? WHERE id = ? AND deleted_ts IS NULL
        , .{ enabled, now, blob(&rule_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    pub fn deleteAlarmRule(self: *Store, rule_id: Uuid, now: i64) Error!void {
        try self.db.exec(
            \\UPDATE alarm_rules SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&rule_id) });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// Break presets not deleted: windows (like lunch) first, then oldest
    /// first. Allocated in `arena`.
    pub fn breakPresets(self: *Store, arena: Allocator) Error![]BreakPreset {
        var stmt = try self.db.prepare(
            \\SELECT id, name, kind, weekdays, enabled, start_secs, end_secs,
            \\       earliest_secs, latest_secs, minimum_secs, icon, clock_link
            \\FROM break_presets WHERE deleted_ts IS NULL
            \\ORDER BY kind <> 'window', created_ts, rowid
        );
        defer stmt.deinit();
        var out: std.ArrayList(BreakPreset) = .empty;
        while (try stmt.step()) {
            const Kind = @typeInfo(BreakPreset.Rule).@"union".tag_type.?;
            const kind = std.meta.stringToEnum(Kind, stmt.bytes(2)) orelse return error.Corrupt;
            try out.append(arena, .{
                .id = try id(stmt, 0),
                .name = try stmt.text(arena, 1),
                .weekdays = std.math.cast(u7, stmt.int(3)) orelse return error.Corrupt,
                .enabled = stmt.int(4) != 0,
                .icon = if (stmt.isNull(10)) null else try stmt.text(arena, 10),
                .clock_link = stmt.int(11) != 0,
                .rule = switch (kind) {
                    .scheduled => .{ .scheduled = .{ .start_secs = stmt.int(5), .end_secs = stmt.int(6) } },
                    .window => .{ .window = .{
                        .earliest_secs = stmt.int(7),
                        .latest_secs = stmt.int(8),
                        .minimum_secs = stmt.int(9),
                    } },
                },
            });
        }
        return out.items;
    }

    /// Creates or replaces a break preset under an id the caller chose.
    /// `Conflict` if its times don't make sense.
    pub fn putBreakPreset(self: *Store, p: BreakPreset, now: i64) Error!void {
        const start: ?i64, const end: ?i64 = switch (p.rule) {
            .scheduled => |t| .{ t.start_secs, t.end_secs },
            .window => .{ null, null },
        };
        const earliest: ?i64, const latest: ?i64, const minimum: ?i64 = switch (p.rule) {
            .window => |w| .{ w.earliest_secs, w.latest_secs, w.minimum_secs },
            .scheduled => .{ null, null, null },
        };
        // An empty icon is the default, like none.
        const icon: ?[]const u8 = if (p.icon) |i| (if (i.len == 0) null else i) else null;
        try self.db.exec(
            \\INSERT INTO break_presets (id, name, kind, weekdays, enabled, start_secs, end_secs,
            \\                           earliest_secs, latest_secs, minimum_secs, created_ts,
            \\                           updated_ts, icon, clock_link)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?11, ?11, ?, ?)
            \\ON CONFLICT (id) DO UPDATE SET
            \\    name = excluded.name, kind = excluded.kind, weekdays = excluded.weekdays,
            \\    enabled = excluded.enabled, start_secs = excluded.start_secs,
            \\    end_secs = excluded.end_secs, earliest_secs = excluded.earliest_secs,
            \\    latest_secs = excluded.latest_secs, minimum_secs = excluded.minimum_secs,
            \\    icon = excluded.icon, clock_link = excluded.clock_link,
            \\    updated_ts = excluded.updated_ts, deleted_ts = NULL
        , .{
            blob(&p.id), p.name, @tagName(p.rule), @as(i64, p.weekdays), p.enabled,
            start,       end,    earliest,         latest,               minimum,
            now,         icon,   p.clockLink(),
        });
    }

    /// Deletes a break preset and the alarms for it. Breaks it already put
    /// on shifts stay.
    pub fn deleteBreakPreset(self: *Store, preset_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        try self.db.exec(
            \\UPDATE break_presets SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&preset_id) });
        if (self.db.changes() == 0) return error.NotFound;
        try self.db.exec(
            \\UPDATE alarm_rules SET deleted_ts = ?, updated_ts = ?1
            \\WHERE preset_id = ? AND deleted_ts IS NULL
        , .{ now, blob(&preset_id) });
        try self.commit();
    }

    /// A shared setting (`default_shift_secs`, `clock_out_link`, ...), if set.
    /// Allocated in `arena`.
    pub fn setting(self: *Store, arena: Allocator, key: []const u8) Error!?[]const u8 {
        var stmt = try self.db.prepare("SELECT value FROM settings WHERE key = ?");
        defer stmt.deinit();
        try stmt.bindAll(.{key});
        return if (try stmt.step()) try stmt.text(arena, 0) else null;
    }

    /// Sets a shared setting; null removes it.
    pub fn setSetting(self: *Store, key: []const u8, value: ?[]const u8, now: i64) Error!void {
        if (value) |v| try self.db.exec(
            \\INSERT INTO settings (key, value, updated_ts) VALUES (?, ?, ?)
            \\ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_ts = excluded.updated_ts
        , .{ key, v, now }) else try self.db.exec("DELETE FROM settings WHERE key = ?", .{key});
    }

    // ── Focus ─────────────────────────────────────────────────────────────

    /// Sets the focus: `note` (trimmed; `Conflict` if empty), on
    /// `project_id` if given. An open focus ends now as `end_previous`.
    pub fn startFocus(self: *Store, note: []const u8, project_id: ?Uuid, end_previous: focus.Outcome, now: i64) Error!Uuid {
        const text = std.mem.trim(u8, note, " \t\r\n");
        if (text.len == 0) return error.Conflict;
        try self.begin();
        errdefer self.rollback();
        _ = try self.closeFocus(end_previous, now);
        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO focuses (id, note, project_id, in_ts, created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?4, ?4)
        , .{ blob(&new), text, optBlob(&project_id), now });
        try self.relabelRunning(now, now);
        try self.commit();
        return new;
    }

    /// Ends the focus now, as `outcome`. Returns its id, or null if there
    /// was none.
    pub fn endFocus(self: *Store, outcome: focus.Outcome, now: i64) Error!?Uuid {
        try self.begin();
        errdefer self.rollback();
        const ended = try self.closeFocus(outcome, now);
        try self.relabelRunning(now, now);
        try self.commit();
        return ended;
    }

    fn closeFocus(self: *Store, outcome: focus.Outcome, now: i64) Error!?Uuid {
        const open_id = try self.oneId(
            \\SELECT id FROM focuses WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{}) orelse return null;
        // A clock that went back ends it where it began.
        try self.db.exec(
            \\UPDATE focuses SET out_ts = max(in_ts, ?), outcome = ?, updated_ts = ?1 WHERE id = ?
        , .{ now, @tagName(outcome), blob(&open_id) });
        return open_id;
    }

    /// A break that began at `at` ends a focus set before it, as switched:
    /// you stepped away before finishing. A focus set during the break
    /// stays. Returns the focus ended, if any.
    fn closeFocusForBreak(self: *Store, at: i64, now: i64) Error!?Uuid {
        const open_id = try self.oneId(
            \\SELECT id FROM focuses WHERE out_ts IS NULL AND deleted_ts IS NULL AND in_ts < ?
        , .{at}) orelse return null;
        try self.db.exec(
            \\UPDATE focuses SET out_ts = ?, outcome = 'switched', updated_ts = ? WHERE id = ?
        , .{ at, now, blob(&open_id) });
        try self.relabelRunning(at, now);
        return open_id;
    }

    /// Ends the focus where a break on the open shift began, planned or
    /// not, if one began after the focus was set and by `now`, as Start
    /// Break does. Returns the focus ended, if any.
    fn endFocusForBreaks(self: *Store, arena: Allocator, now: i64) Error!?Uuid {
        const set = try self.currentFocus(arena) orelse return null;
        const shift = try self.currentShift(arena) orelse return null;
        var at: ?i64 = null;
        for (try self.breaks(arena, shift.id)) |b| {
            if (b.in_ts > set.in_ts and b.in_ts <= now and (at == null or b.in_ts < at.?)) at = b.in_ts;
        }
        return self.closeFocusForBreak(at orelse return null, now);
    }

    /// The focus, if one is set. Allocated in `arena`.
    pub fn currentFocus(self: *Store, arena: Allocator) Error!?focus.Focus {
        const rows = try self.queryFocuses(arena,
            \\WHERE out_ts IS NULL AND deleted_ts IS NULL
        , .{});
        return if (rows.len == 0) null else rows[0];
    }

    /// Focuses open at some point in `[from, to)`, oldest first. Allocated
    /// in `arena`.
    pub fn focusesBetween(self: *Store, arena: Allocator, from: i64, to: i64) Error![]focus.Focus {
        return self.queryFocuses(arena,
            \\WHERE deleted_ts IS NULL AND in_ts < ? AND (out_ts IS NULL OR out_ts > ?)
            \\ORDER BY in_ts, rowid
        , .{ to, from });
    }

    /// The last focuses set, newest first, one per note (ignoring case),
    /// leaving out a note whose last focus was done: what you might go
    /// back to. Allocated in `arena`.
    pub fn recentFocuses(self: *Store, arena: Allocator, limit: usize) Error![]focus.Focus {
        const rows = try self.queryFocuses(arena,
            \\WHERE deleted_ts IS NULL ORDER BY in_ts DESC, rowid DESC LIMIT 100
        , .{});
        var out: std.ArrayList(focus.Focus) = .empty;
        var seen: std.ArrayList([]const u8) = .empty;
        outer: for (rows) |f| {
            for (seen.items) |n| if (std.ascii.eqlIgnoreCase(n, f.note)) continue :outer;
            try seen.append(arena, f.note);
            if (f.out_ts == null or f.outcome == .done) continue;
            try out.append(arena, f);
            if (out.items.len == limit) break;
        }
        return out.items;
    }

    /// Changes a focus's note and project, and, for one that ended, how.
    pub fn editFocus(self: *Store, focus_id: Uuid, note: []const u8, project_id: ?Uuid, outcome: ?focus.Outcome, now: i64) Error!void {
        const text = std.mem.trim(u8, note, " \t\r\n");
        if (text.len == 0) return error.Conflict;
        try self.begin();
        errdefer self.rollback();
        // The labels it filled take the new name; ones changed by hand stay.
        try self.db.exec(
            \\UPDATE entries SET note = ?1, updated_ts = ?2
            \\WHERE focus_id = ?3 AND deleted_ts IS NULL
            \\  AND note IS (SELECT note FROM focuses WHERE id = ?3)
        , .{ text, now, blob(&focus_id) });
        try self.db.exec(
            \\UPDATE focuses SET note = ?, project_id = ?,
            \\    outcome = CASE WHEN out_ts IS NULL THEN NULL ELSE coalesce(?, outcome) END,
            \\    updated_ts = ?
            \\WHERE id = ? AND deleted_ts IS NULL
        , .{ text, optBlob(&project_id), if (outcome) |o| @tagName(o) else null, now, blob(&focus_id) });
        if (self.db.changes() == 0) return error.NotFound;
        // On another project now, the running timer may be on it or off it.
        try self.relabelRunning(now, now);
        try self.commit();
    }

    /// Moves a focus's start and, for one that ended, its end. One still
    /// going keeps going: `out_ts` must be null for it, and set for one
    /// that ended. `Conflict` if it would end at or before it starts, start
    /// after `now`, or overlap another focus, since one focus is set at a
    /// time and a day's focus time would count twice.
    pub fn setFocusTimes(self: *Store, focus_id: Uuid, in_ts: i64, out_ts: ?i64, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        const running = try self.oneInt(
            \\SELECT out_ts IS NULL FROM focuses WHERE id = ? AND deleted_ts IS NULL
        , .{blob(&focus_id)}) orelse return error.NotFound;
        if ((running != 0) != (out_ts == null)) return error.Conflict;
        if (in_ts > now) return error.Conflict;
        if (out_ts) |end| if (end <= in_ts) return error.Conflict;
        if (try self.oneInt(
            \\SELECT 1 FROM focuses
            \\WHERE deleted_ts IS NULL AND id != ? AND in_ts < ? AND (out_ts IS NULL OR out_ts > ?)
        , .{ blob(&focus_id), out_ts orelse std.math.maxInt(i64), in_ts }) != null) return error.Conflict;
        try self.db.exec(
            \\UPDATE focuses SET in_ts = ?, out_ts = ?, updated_ts = ? WHERE id = ?
        , .{ in_ts, out_ts, now, blob(&focus_id) });
        try self.commit();
    }

    /// Deletes a focus, as if it was never set: the labels it filled go
    /// too, unless they were changed by hand.
    pub fn deleteFocus(self: *Store, focus_id: Uuid, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        try self.db.exec(
            \\UPDATE entries SET note = NULL, focus_id = NULL, updated_ts = ?1
            \\WHERE focus_id = ?2 AND deleted_ts IS NULL
            \\  AND note IS (SELECT note FROM focuses WHERE id = ?2)
        , .{ now, blob(&focus_id) });
        try self.db.exec(
            \\UPDATE focuses SET deleted_ts = ?, updated_ts = ?1 WHERE id = ? AND deleted_ts IS NULL
        , .{ now, blob(&focus_id) });
        if (self.db.changes() == 0) return error.NotFound;
        try self.commit();
    }

    /// The detour cutoff: the shared setting, or the default.
    pub fn detourSecs(self: *Store, arena: Allocator) Error!i64 {
        const text = try self.setting(arena, focus.detour_setting) orelse return focus.default_detour_secs;
        return focus.parseDetour(text) orelse focus.default_detour_secs;
    }

    /// The focus over `[from, to)`: each focus open then, and the day's
    /// sum. Allocated in `arena`.
    pub fn focusDay(self: *Store, arena: Allocator, from: i64, to: i64, now: i64) Error!FocusDay {
        const focuses = try self.focusesBetween(arena, from, to);
        if (focuses.len == 0) return .{ .detour_secs = try self.detourSecs(arena), .focuses = &.{}, .day = .{} };
        var first = focuses[0].in_ts;
        for (focuses) |f| first = @min(first, f.in_ts);
        const entries = try self.entriesBetween(arena, @max(first, from), @min(to, now));
        const cutoff = try self.detourSecs(arena);
        const rows = try arena.alloc(FocusRow, focuses.len);
        for (focuses, rows) |f, *r| r.* = .{ .focus = f, .stats = focus.stats(f, entries, cutoff, from, to, now) };
        return .{ .detour_secs = cutoff, .focuses = rows, .day = focus.day(focuses, entries, cutoff, from, to, now) };
    }

    /// The focus, if one is set, with everything since it was. Allocated
    /// in `arena`.
    pub fn currentFocusRow(self: *Store, arena: Allocator, now: i64) Error!?FocusRow {
        const f = try self.currentFocus(arena) orelse return null;
        const entries = try self.entriesBetween(arena, f.in_ts, @max(now, f.in_ts + 1));
        return .{ .focus = f, .stats = focus.stats(f, entries, try self.detourSecs(arena), f.in_ts, std.math.maxInt(i64), now) };
    }

    fn queryFocuses(self: *Store, arena: Allocator, comptime where: []const u8, values: anytype) Error![]focus.Focus {
        var stmt = try self.db.prepare(
            \\SELECT id, note, project_id, in_ts, out_ts, outcome FROM focuses
        ++ "\n" ++ where);
        defer stmt.deinit();
        try stmt.bindAll(values);
        var out: std.ArrayList(focus.Focus) = .empty;
        while (try stmt.step()) {
            const outcome: ?focus.Outcome = if (stmt.isNull(5)) null else std.meta.stringToEnum(focus.Outcome, stmt.bytes(5)) orelse return error.Corrupt;
            try out.append(arena, .{
                .id = try id(stmt, 0),
                .note = try stmt.text(arena, 1),
                .project_id = try optId(stmt, 2),
                .in_ts = stmt.int(3),
                .out_ts = stmt.optInt(4),
                .outcome = outcome,
            });
        }
        return out.items;
    }

    // ── Links to other tools ──────────────────────────────────────────────

    /// Points another tool's id (e.g. Situ's `project_id`) at a project. An
    /// id can point at several projects, but at each project once: linking
    /// it again to the same project moves it to `target`'s workspace.
    pub fn link(self: *Store, provider: []const u8, kind: []const u8, external_id: []const u8, target: Target, now: i64) Error!void {
        try self.begin();
        errdefer self.rollback();
        _ = try self.projectFor(target.project_id, target.workspace_id);

        const new: Uuid = .v7(self.io);
        try self.db.exec(
            \\INSERT INTO links (id, provider, kind, external_id, project_id, workspace_id,
            \\                   created_ts, updated_ts)
            \\VALUES (?, ?, ?, ?, ?, ?, ?7, ?7)
            \\ON CONFLICT (provider, kind, external_id, project_id) DO UPDATE SET
            \\    workspace_id = excluded.workspace_id,
            \\    updated_ts = excluded.updated_ts, deleted_ts = NULL
        , .{ blob(&new), provider, kind, external_id, blob(&target.project_id), optBlob(&target.workspace_id), now });
        try self.commit();
    }

    /// Everything another tool's id is linked to, oldest link first.
    /// Allocated in `arena`.
    pub fn resolveLinks(self: *Store, arena: Allocator, provider: []const u8, kind: []const u8, external_id: []const u8) Error![]Target {
        var stmt = try self.db.prepare(
            \\SELECT l.project_id, l.workspace_id FROM links l
            \\JOIN projects p ON p.id = l.project_id
            \\LEFT JOIN workspaces w ON w.id = l.workspace_id
            \\WHERE l.provider = ? AND l.kind = ? AND l.external_id = ?
            \\  AND l.deleted_ts IS NULL AND p.deleted_ts IS NULL AND w.deleted_ts IS NULL
            \\ORDER BY l.created_ts, l.rowid
        );
        defer stmt.deinit();
        try stmt.bindAll(.{ provider, kind, external_id });
        var out: std.ArrayList(Target) = .empty;
        while (try stmt.step()) try out.append(arena, .{ .project_id = try id(stmt, 0), .workspace_id = try optId(stmt, 1) });
        return out.toOwnedSlice(arena);
    }

    /// What another tool's id is linked to, if anything: its oldest link,
    /// where it has several (see `resolveLinks`).
    pub fn resolveLink(self: *Store, provider: []const u8, kind: []const u8, external_id: []const u8) Error!?Target {
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const all = try self.resolveLinks(fba.allocator(), provider, kind, external_id);
        return if (all.len > 0) all[0] else null;
    }

    /// Removes an id's link to `project_id`, or every link it has (null).
    /// NotFound if there's none.
    pub fn unlink(self: *Store, provider: []const u8, kind: []const u8, external_id: []const u8, project_id: ?Uuid, now: i64) Error!void {
        if (project_id) |p| try self.db.exec(
            \\UPDATE links SET deleted_ts = ?1, updated_ts = ?1
            \\WHERE provider = ? AND kind = ? AND external_id = ? AND project_id = ?
            \\  AND deleted_ts IS NULL
        , .{ now, provider, kind, external_id, blob(&p) }) else try self.db.exec(
            \\UPDATE links SET deleted_ts = ?1, updated_ts = ?1
            \\WHERE provider = ? AND kind = ? AND external_id = ? AND deleted_ts IS NULL
        , .{ now, provider, kind, external_id });
        if (self.db.changes() == 0) return error.NotFound;
    }

    /// When time was last tracked to `target` (its project, and its
    /// workspace if it names one): the latest entry's end. A running entry
    /// is later than any. Null if never.
    pub fn lastTracked(self: *Store, target: Target) Error!?i64 {
        return self.oneInt(
            \\SELECT max(coalesce(out_ts, 9223372036854775807)) FROM entries
            \\WHERE project_id = ? AND (?2 IS NULL OR workspace_id = ?2) AND deleted_ts IS NULL
        , .{ blob(&target.project_id), optBlob(&target.workspace_id) });
    }

    /// Every link to an active project (and workspace), oldest first.
    pub fn links(self: *Store, gpa: Allocator) Error![]Link {
        var stmt = try self.db.prepare(
            \\SELECT l.provider, l.kind, l.external_id, l.project_id, l.workspace_id FROM links l
            \\JOIN projects p ON p.id = l.project_id
            \\LEFT JOIN workspaces w ON w.id = l.workspace_id
            \\WHERE l.deleted_ts IS NULL AND p.deleted_ts IS NULL AND w.deleted_ts IS NULL
            \\ORDER BY l.created_ts, l.rowid
        );
        defer stmt.deinit();
        var out: std.ArrayList(Link) = .empty;
        while (try stmt.step()) try out.append(gpa, .{
            .provider = try gpa.dupe(u8, stmt.bytes(0)),
            .kind = try gpa.dupe(u8, stmt.bytes(1)),
            .external_id = try gpa.dupe(u8, stmt.bytes(2)),
            .target = .{ .project_id = try id(stmt, 3), .workspace_id = try optId(stmt, 4) },
        });
        return out.toOwnedSlice(gpa);
    }
};

/// A focus and what it adds up to.
pub const FocusRow = struct {
    focus: focus.Focus,
    stats: focus.Stats,
};

/// A day's focuses, each with what it adds up to that day, and the sum.
pub const FocusDay = struct {
    detour_secs: i64,
    focuses: []const FocusRow,
    day: focus.Day,
};

/// Another tool's id pointed at a project (see `Store.link`).
pub const Link = struct {
    provider: []const u8,
    kind: []const u8,
    external_id: []const u8,
    target: Target,
};

/// Which database a build uses by default. Only release builds
/// (`zig build -Drelease`) touch the real one; the rest get their own, so a
/// branch's migration can't upgrade it out from under the installed app.
pub const Flavor = enum { release, dev };
pub const flavor: Flavor = if (@import("build_options").release) .release else .dev;

/// Where the shared database lives: `$SHIFTY_DB` if set, else
/// `~/Library/Application Support/Shifty/shifty.db` on macOS and
/// `$XDG_DATA_HOME/shifty/shifty.db` elsewhere ("Shifty Dev" and
/// "shifty-dev" for dev builds).
pub fn defaultPath(gpa: Allocator, env: *const std.process.Environ.Map) error{ OutOfMemory, NoHome }![:0]u8 {
    return pathFor(gpa, env, flavor);
}

pub fn pathFor(gpa: Allocator, env: *const std.process.Environ.Map, f: Flavor) error{ OutOfMemory, NoHome }![:0]u8 {
    if (env.get("SHIFTY_DB")) |p| return gpa.dupeZ(u8, p);
    const home = env.get("HOME") orelse return error.NoHome;
    if (builtin.os.tag == .macos) {
        const dir = if (f == .release) "Shifty" else "Shifty Dev";
        return std.fmt.allocPrintSentinel(gpa, "{s}/Library/Application Support/{s}/shifty.db", .{ home, dir }, 0);
    }
    const dir = if (f == .release) "shifty" else "shifty-dev";
    if (env.get("XDG_DATA_HOME")) |data| {
        if (data.len > 0) return std.fmt.allocPrintSentinel(gpa, "{s}/{s}/shifty.db", .{ data, dir }, 0);
    }
    return std.fmt.allocPrintSentinel(gpa, "{s}/.local/share/{s}/shifty.db", .{ home, dir }, 0);
}

fn blob(u: *const Uuid) Blob {
    return .{ .bytes = &u.bytes };
}

fn optBlob(u: *const ?Uuid) ?Blob {
    return if (u.*) |*inner| blob(inner) else null;
}

fn id(stmt: sqlite.Stmt, col: c_int) Error!Uuid {
    const b = stmt.bytes(col);
    if (b.len != 16) return error.Corrupt;
    return .{ .bytes = b[0..16].* };
}

fn optId(stmt: sqlite.Stmt, col: c_int) Error!?Uuid {
    return if (stmt.isNull(col)) null else try id(stmt, col);
}

test {
    _ = @import("ffi.zig");
    _ = @import("report.zig");
    _ = @import("sheet.zig");
    _ = @import("focus.zig");
    _ = @import("tests.zig");
}
