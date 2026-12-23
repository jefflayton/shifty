//! Where you're working, and which project that means: a directory (a Situ
//! repo, a git repo, or any folder), the app it's open in, and the title of
//! that app's window. Every frontend asks this, so `shifty start` in a repo
//! and the menu bar's auto-switch agree. Places nothing links to mean
//! nothing: no project, no change.
//!
//! One place can link to several projects (a repo two projects work in).
//! Then a keyword in the window's title picks, else the one you tracked
//! most recently, a running timer first.
//!
//! A ticket number in the title, like ABC-123 for a Rex session named for
//! its Jira ticket, beats them all when a project has its prefix (ABC).
//! The ticket is the label the work takes, prefix or not.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const store = @import("store");
const situ = @import("situ.zig");
const git = @import("git.zig");

/// What linked a place to its project. Keep the order: the C API passes it
/// as a number.
pub const Via = enum { situ, git, folder, app, keyword, ticket };

pub const folder_provider = "folder";
pub const folder_kind = "path";
pub const app_provider = "app";
pub const app_kind = "bundle";
pub const keyword_provider = "keyword";
pub const keyword_kind = "word";
pub const ticket_provider = "ticket";
pub const ticket_kind = "prefix";

/// Keywords longer than this aren't names.
pub const max_keyword = 64;
/// Ticket prefixes longer than this aren't Jira's.
pub const max_prefix = 16;

pub const Place = struct {
    /// The Situ repo or git repo `dir` is in, if any.
    marker: ?situ.Marker = null,
    repo: ?git.Repo = null,
    /// The repo's top, else null: what to name it by.
    root: ?[]const u8 = null,
    /// What it's linked to, and how.
    target: ?store.Target = null,
    via: ?Via = null,
    /// The folder link that matched, when it was a folder's.
    folder: ?[]const u8 = null,
    /// The keyword in the title that picked `target`, when `via` is
    /// `keyword`.
    keyword: ?[]const u8 = null,
    /// How many projects it could have been: more than one when a place
    /// links to several.
    choices: usize = 0,
    /// The ticket number in the title, like ABC-123, uppercase, when
    /// tickets are looked for; whether or not a project has its prefix.
    /// `via` is `ticket` when its prefix picked `target`.
    ticket: ?[]const u8 = null,
};

/// The project for working in `dir` (an absolute path) in the app with
/// bundle id `app`, whose window is titled `title`; any may be unknown.
///
/// The place's links, most specific first: the Situ repo's, the git
/// remote's, the nearest linked folder at or above `dir`, then the app's.
/// A keyword in `title` beats them all, and where both a keyword and the
/// place link to several projects, the ones both name win. With `tickets`,
/// a ticket number in `title` whose prefix a project has beats even a
/// keyword, which only picks among projects sharing the prefix.
pub fn resolve(db: *store.Store, io: Io, arena: Allocator, dir: ?[]const u8, app: ?[]const u8, title: ?[]const u8, tickets: bool) store.Error!Place {
    var p: Place = .{};
    var links: []const store.Target = &.{};
    var via: ?Via = null;
    if (dir) |d| found: {
        p.marker = try situ.find(io, arena, d);
        p.repo = try git.find(io, arena, d);
        p.root = if (p.marker) |m| m.root else if (p.repo) |r| r.root else null;

        if (p.marker) |m| {
            links = try situ.linked(db, arena, m);
            if (links.len > 0) {
                via = .situ;
                break :found;
            }
        }
        if (p.repo) |r| if (r.remote) |remote| {
            links = try db.resolveLinks(arena, git.provider, git.kind_remote, remote);
            if (links.len > 0) {
                via = .git;
                break :found;
            }
        };
        var cur: ?[]const u8 = std.mem.trimEnd(u8, d, "/");
        while (cur) |c| : (cur = std.fs.path.dirname(c)) {
            const key = if (c.len == 0) "/" else c;
            links = try db.resolveLinks(arena, folder_provider, folder_kind, key);
            if (links.len > 0) {
                p.folder = key;
                via = .folder;
                break :found;
            }
            if (c.len == 0) break;
        }
    }
    if (via == null) if (app) |a| if (a.len > 0) {
        links = try db.resolveLinks(arena, app_provider, app_kind, a);
        if (links.len > 0) via = .app;
    };

    if (title) |t| if (t.len > 0) {
        const named = try keywordsIn(db, arena, t);
        if (tickets) {
            const prefixes = try prefixLinks(db, arena);
            var words = try arena.alloc([]const u8, prefixes.len);
            for (prefixes, 0..) |l, i| words[i] = l.external_id;
            if (try ticketIn(arena, t, words)) |ticket| {
                p.ticket = ticket;
                const pre = ticket[0..std.mem.lastIndexOfScalar(u8, ticket, '-').?];
                var claimed: std.ArrayList(store.Target) = .empty;
                for (prefixes) |l| if (std.mem.eql(u8, l.external_id, pre) and !has(claimed.items, l.target))
                    try claimed.append(arena, l.target);
                if (claimed.items.len > 0) {
                    // A keyword, else the place, picks among projects that
                    // share the prefix.
                    var narrowed: std.ArrayList(store.Target) = .empty;
                    for (claimed.items) |c| for (named) |n| if (eql(n.target, c) and !has(narrowed.items, c))
                        try narrowed.append(arena, c);
                    if (narrowed.items.len == 0) for (claimed.items) |c| if (has(links, c))
                        try narrowed.append(arena, c);
                    return choose(db, p, if (narrowed.items.len > 0) narrowed.items else claimed.items, .ticket);
                }
            }
        }
        if (named.len > 0) {
            var both: std.ArrayList(Named) = .empty;
            for (named) |n| if (has(links, n.target)) try both.append(arena, n);
            const pick = if (both.items.len > 0) both.items else named;
            const targets = try arena.alloc(store.Target, pick.len);
            for (pick, targets) |n, *out| out.* = n.target;
            var out = try choose(db, p, targets, .keyword);
            for (pick) |n| if (eql(n.target, out.target.?)) {
                out.keyword = n.word;
                break;
            };
            return out;
        }
    };
    if (via) |v| return choose(db, p, links, v);
    return p;
}

/// A keyword in a title, and the project it names.
const Named = struct { word: []const u8, target: store.Target };

/// The keywords `title` has, each with what it links to, longest first.
fn keywordsIn(db: *store.Store, arena: Allocator, title: []const u8) store.Error![]Named {
    var out: std.ArrayList(Named) = .empty;
    for (try db.links(arena)) |l| {
        if (!std.mem.eql(u8, l.provider, keyword_provider) or !std.mem.eql(u8, l.kind, keyword_kind)) continue;
        if (!titleHas(title, l.external_id)) continue;
        const dup = for (out.items) |n| {
            if (eql(n.target, l.target)) break true;
        } else false;
        if (dup) continue;
        try out.append(arena, .{ .word = l.external_id, .target = l.target });
    }
    std.mem.sort(Named, out.items, {}, struct {
        fn lessThan(_: void, a: Named, b: Named) bool {
            return a.word.len > b.word.len;
        }
    }.lessThan);
    return out.items;
}

/// Every ticket prefix link.
fn prefixLinks(db: *store.Store, arena: Allocator) store.Error![]const store.Link {
    var out: std.ArrayList(store.Link) = .empty;
    for (try db.links(arena)) |l| {
        if (std.mem.eql(u8, l.provider, ticket_provider) and std.mem.eql(u8, l.kind, ticket_kind))
            try out.append(arena, l);
    }
    return out.items;
}

/// The first ticket number in `title`, like ABC-123, uppercase: a prefix of
/// at least two letters and digits (a letter first), a dash, and a number,
/// as a whole word. It counts written in capitals, as Jira writes them, or
/// in any case when its prefix is one of `prefixes` (uppercase), so
/// "abc-123" names a project with prefix ABC but "utf-8" names nothing.
pub fn ticketIn(arena: Allocator, title: []const u8, prefixes: []const []const u8) Allocator.Error!?[]const u8 {
    var i: usize = 0;
    while (i < title.len) : (i += 1) {
        if (i > 0 and isWordByte(title[i - 1])) continue;
        if (!std.ascii.isAlphabetic(title[i])) continue;
        var j = i;
        while (j < title.len and (std.ascii.isAlphanumeric(title[j]) or title[j] == '_')) j += 1;
        if (j - i < 2 or j - i > max_prefix or j >= title.len or title[j] != '-') continue;
        var k = j + 1;
        while (k < title.len and std.ascii.isDigit(title[k])) k += 1;
        if (k == j + 1) continue;
        if (k < title.len and isWordByte(title[k])) continue;
        const pre = title[i..j];
        var upper = true;
        for (pre) |c| if (std.ascii.isLower(c)) {
            upper = false;
        };
        const ticket = try std.ascii.allocUpperString(arena, title[i..k]);
        if (upper) return ticket;
        for (prefixes) |known| if (std.mem.eql(u8, known, ticket[0 .. j - i])) return ticket;
    }
    return null;
}

/// `raw` as a ticket prefix is kept: trimmed, uppercase, without a dash at
/// the end ("abc-" is ABC). Null if it can't be one: a letter, then 1 to 15
/// letters, digits, or underscores.
pub fn ticketPrefix(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    const word = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "-");
    if (word.len < 2 or word.len > max_prefix or !std.ascii.isAlphabetic(word[0])) return null;
    for (word) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    return try std.ascii.allocUpperString(arena, word);
}

fn has(set: []const store.Target, t: store.Target) bool {
    for (set) |s| if (eql(s, t)) return true;
    return false;
}

fn eql(a: store.Target, b: store.Target) bool {
    if (!a.project_id.eql(b.project_id)) return false;
    if (a.workspace_id) |aw| return if (b.workspace_id) |bw| aw.eql(bw) else false;
    return b.workspace_id == null;
}

/// Of `choices` (at least one), the one tracked most recently, a running
/// timer's first; never-tracked ones go by which was linked first.
fn choose(db: *store.Store, p: Place, choices: []const store.Target, via: Via) store.Error!Place {
    var out = p;
    out.via = via;
    out.choices = choices.len;
    var best = choices[0];
    var best_ts: ?i64 = null;
    if (choices.len > 1) for (choices) |c| {
        const ts = try db.lastTracked(c) orelse continue;
        if (best_ts == null or ts > best_ts.?) {
            best = c;
            best_ts = ts;
        }
    };
    out.target = best;
    return out;
}

/// Whether `title` has `word` (lowercase) in it, as a whole word or
/// phrase: not inside a longer word. Case doesn't matter, and neither do
/// the spaces and dashes between words: "stand up" finds "Standup",
/// "Stand-up", and "Stand  up", and "standup" finds "Stand up", since
/// meeting and session names spell them every way.
pub fn titleHas(title: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var i: usize = 0;
    while (i < title.len) : (i += 1) {
        if (i > 0 and isWordByte(title[i - 1])) continue;
        const end = matchAt(title, i, word) orelse continue;
        if (end == title.len or !isWordByte(title[end])) return true;
    }
    return false;
}

/// Where `word` ends if it starts at `title[at]`, skipping separators on
/// either side between its letters; null if it isn't there. It never
/// starts or ends on a separator.
fn matchAt(title: []const u8, at: usize, word: []const u8) ?usize {
    var t = at;
    var w: usize = 0;
    while (w < word.len) {
        if (sepLen(word, w)) |n| {
            w += n;
            continue;
        }
        // Separators between two of the word's letters, not before the
        // first.
        if (w > 0) {
            while (sepLen(title, t)) |n| t += n;
        }
        if (t >= title.len or std.ascii.toLower(title[t]) != std.ascii.toLower(word[w])) return null;
        t += 1;
        w += 1;
    }
    return t;
}

/// The length of the separator at `s[i]`: a space, tab, dash, underscore,
/// or a no-break space; null if there isn't one.
fn sepLen(s: []const u8, i: usize) ?usize {
    if (i >= s.len) return null;
    return switch (s[i]) {
        ' ', '\t', '-', '_' => 1,
        // U+00A0 no-break space, U+2011 non-breaking hyphen, U+2013 en dash
        0xC2 => if (i + 1 < s.len and s[i + 1] == 0xA0) 2 else null,
        0xE2 => if (i + 2 < s.len and s[i + 1] == 0x80 and (s[i + 2] == 0x91 or s[i + 2] == 0x93)) 3 else null,
        else => null,
    };
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// `raw` as a keyword is kept: trimmed, lowercase. Null if it can't be one:
/// empty, too long, or with a tab or line break.
pub fn keyword(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    const word = std.mem.trim(u8, raw, " \t\r\n");
    if (word.len == 0 or word.len > max_keyword) return null;
    if (std.mem.indexOfAny(u8, word, "\t\r\n") != null) return null;
    return try std.ascii.allocLowerString(arena, word);
}

/// The keywords in `raw`, a list pasted in: one a line, or split at
/// commas, each as `keyword` keeps it, once. `skipped` counts the pieces
/// that can't be one (too long, say); blank ones don't count.
pub fn keywordList(arena: Allocator, raw: []const u8, skipped: *usize) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    skipped.* = 0;
    var pieces = std.mem.tokenizeAny(u8, raw, ",\r\n");
    while (pieces.next()) |piece| {
        if (std.mem.trim(u8, piece, " \t").len == 0) continue;
        const word = try keyword(arena, piece) orelse {
            skipped.* += 1;
            continue;
        };
        const dup = for (out.items) |w| {
            if (std.mem.eql(u8, w, word)) break true;
        } else false;
        if (!dup) try out.append(arena, word);
    }
    return out.items;
}

pub const LinkError = store.Error || Allocator.Error || error{NoWorkspaceId};

/// Links the place `dir` is in to `target`, by the sturdiest id it has: its
/// Situ ids, else its git remote, else the folder (the repo's top, or `dir`
/// itself). Returns which. A place already linked to other projects stays
/// linked to them too.
pub fn linkDir(db: *store.Store, io: Io, arena: Allocator, dir: []const u8, target: store.Target, now: i64) LinkError!Via {
    if (try situ.find(io, arena, dir)) |m| if (m.project_id != null) {
        situ.link(db, m, target, now) catch |e| switch (e) {
            error.NoProjectId => unreachable,
            else => |other| return other,
        };
        return .situ;
    };
    const repo = try git.find(io, arena, dir);
    if (repo) |r| if (r.remote) |remote| {
        try db.link(git.provider, git.kind_remote, remote, target, now);
        return .git;
    };
    const path = if (repo) |r| r.root else std.mem.trimEnd(u8, dir, "/");
    try db.link(folder_provider, folder_kind, if (path.len == 0) "/" else path, target, now);
    return .folder;
}

/// Links an app, by bundle id, to `target`.
pub fn linkApp(db: *store.Store, bundle_id: []const u8, target: store.Target, now: i64) store.Error!void {
    try db.link(app_provider, app_kind, bundle_id, target, now);
}

/// Links a keyword (see `keyword`) to `target`: a window titled with it is
/// that project's. Returns the keyword as kept, or null if `raw` can't be
/// one.
pub fn linkKeyword(db: *store.Store, arena: Allocator, raw: []const u8, target: store.Target, now: i64) store.Error!?[]const u8 {
    const word = try keyword(arena, raw) orelse return null;
    try db.link(keyword_provider, keyword_kind, word, target, now);
    return word;
}

/// Links each keyword in `raw` (see `keywordList`) to `target`. Returns
/// the keywords as kept; `skipped` counts the pieces that can't be one.
pub fn linkKeywords(db: *store.Store, arena: Allocator, raw: []const u8, target: store.Target, skipped: *usize, now: i64) store.Error![]const []const u8 {
    const words = try keywordList(arena, raw, skipped);
    for (words) |w| try db.link(keyword_provider, keyword_kind, w, target, now);
    return words;
}

pub const KeywordChange = struct { added: usize = 0, removed: usize = 0, skipped: usize = 0 };

/// Makes `raw` (see `keywordList`) the whole list of `project_id`'s
/// keywords: ones not in it are unlinked from the project (other projects
/// keep theirs), new ones linked. Empty clears them all.
pub fn setKeywords(db: *store.Store, arena: Allocator, raw: []const u8, project_id: @FieldType(store.Target, "project_id"), now: i64) store.Error!KeywordChange {
    var change: KeywordChange = .{};
    const words = try keywordList(arena, raw, &change.skipped);
    var had: std.ArrayList([]const u8) = .empty;
    for (try db.links(arena)) |l| {
        if (!std.mem.eql(u8, l.provider, keyword_provider) or !l.target.project_id.eql(project_id)) continue;
        try had.append(arena, l.external_id);
        const kept = for (words) |w| {
            if (std.mem.eql(u8, w, l.external_id)) break true;
        } else false;
        if (kept) continue;
        try db.unlink(keyword_provider, keyword_kind, l.external_id, project_id, now);
        change.removed += 1;
    }
    for (words) |w| {
        const old = for (had.items) |h| {
            if (std.mem.eql(u8, h, w)) break true;
        } else false;
        if (old) continue;
        try db.link(keyword_provider, keyword_kind, w, .{ .project_id = project_id }, now);
        change.added += 1;
    }
    return change;
}

/// Links a ticket prefix (see `ticketPrefix`) to `target`: a ticket with
/// that prefix in a Rex tab or session is that project's. Returns the
/// prefix as kept, or null if `raw` can't be one.
pub fn linkTicketPrefix(db: *store.Store, arena: Allocator, raw: []const u8, target: store.Target, now: i64) store.Error!?[]const u8 {
    const pre = try ticketPrefix(arena, raw) orelse return null;
    try db.link(ticket_provider, ticket_kind, pre, target, now);
    return pre;
}

const testing = std.testing;

test "resolve / linkDir - remote, folder, app, nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var db: store.Store = try .open(io, ":memory:");
    defer db.deinit();
    const web = try db.createProject(.{ .name = "web" }, 0);
    const notes = try db.createProject(.{ .name = "notes" }, 0);
    const chat = try db.createProject(.{ .name = "chat" }, 0);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "web/.git");
    try tmp.dir.createDirPath(io, "web/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "web/.git/config", .data = "[remote \"origin\"]\n\turl = https://github.com/o/web.git\n" });
    try tmp.dir.createDirPath(io, "local/.git");
    try tmp.dir.createDirPath(io, "local/a/b");
    const base = try std.process.currentPathAlloc(io, a);
    const top = try std.fs.path.join(a, &.{ base, ".zig-cache/tmp", &tmp.sub_path });
    const web_src = try std.fs.path.join(a, &.{ top, "web/src" });
    const local_b = try std.fs.path.join(a, &.{ top, "local/a/b" });

    // Nothing linked: the repo is known, the project isn't.
    var p = try resolve(&db, io, a, web_src, "com.example.editor", null, false);
    try testing.expectEqual(null, p.target);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ top, "web" }), p.root.?);

    try testing.expectEqual(Via.git, try linkDir(&db, io, a, web_src, .{ .project_id = web }, 1));
    try testing.expectEqual(Via.folder, try linkDir(&db, io, a, local_b, .{ .project_id = notes }, 1));
    try linkApp(&db, "com.example.chat", .{ .project_id = chat }, 1);

    p = try resolve(&db, io, a, web_src, "com.example.chat", null, false);
    try testing.expectEqual(Via.git, p.via.?);
    try testing.expect(p.target.?.project_id.eql(web));

    // A repo without a remote links by its top, from anywhere inside.
    p = try resolve(&db, io, a, try std.fs.path.join(a, &.{ top, "local/a" }), null, null, false);
    try testing.expectEqual(Via.folder, p.via.?);
    try testing.expect(p.target.?.project_id.eql(notes));
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ top, "local" }), p.folder.?);

    // No directory, or one nothing links: the app decides.
    p = try resolve(&db, io, a, null, "com.example.chat", null, false);
    try testing.expectEqual(Via.app, p.via.?);
    try testing.expect(p.target.?.project_id.eql(chat));
    p = try resolve(&db, io, a, null, "com.example.browser", null, false);
    try testing.expectEqual(null, p.target);
}

test "resolve - a linked Situ repo beats its git remote" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var db: store.Store = try .open(io, ":memory:");
    defer db.deinit();
    const web = try db.createProject(.{ .name = "web" }, 0);
    const other = try db.createProject(.{ .name = "other" }, 0);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "r/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "r/.git/config", .data = "[remote \"origin\"]\n\turl = git@h:o/r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "r/situ.toml", .data = "project_id = \"P\"\n" });
    const base = try std.process.currentPathAlloc(io, a);
    const r = try std.fs.path.join(a, &.{ base, ".zig-cache/tmp", &tmp.sub_path, "r" });

    try db.link(git.provider, git.kind_remote, "h/o/r", .{ .project_id = other }, 0);
    try testing.expect((try resolve(&db, io, a, r, null, null, false)).target.?.project_id.eql(other));

    try testing.expectEqual(Via.situ, try linkDir(&db, io, a, r, .{ .project_id = web }, 1));
    const p = try resolve(&db, io, a, r, null, null, false);
    try testing.expectEqual(Via.situ, p.via.?);
    try testing.expect(p.target.?.project_id.eql(web));
}

test "resolve - a repo two projects share: the last tracked, a running one first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var db: store.Store = try .open(io, ":memory:");
    defer db.deinit();
    const core = try db.createProject(.{ .name = "core" }, 0);
    const app = try db.createProject(.{ .name = "app" }, 0);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lib/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/.git/config", .data = "[remote \"origin\"]\n\turl = git@github.com:o/lib.git\n" });
    const base = try std.process.currentPathAlloc(io, a);
    const lib = try std.fs.path.join(a, &.{ base, ".zig-cache/tmp", &tmp.sub_path, "lib" });

    // Linking it to a second project keeps the first.
    try testing.expectEqual(Via.git, try linkDir(&db, io, a, lib, .{ .project_id = core }, 1));
    try testing.expectEqual(Via.git, try linkDir(&db, io, a, lib, .{ .project_id = app }, 2));
    var p = try resolve(&db, io, a, lib, null, null, false);
    try testing.expectEqual(2, p.choices);
    // Neither tracked yet: the first linked.
    try testing.expect(p.target.?.project_id.eql(core));

    _ = try db.startEntry(.{ .project_id = app, .source = .cli }, .{ .ts = 100, .utc_offset_secs = 0, .tz = null });
    _ = try db.stopEntry(200);
    p = try resolve(&db, io, a, lib, null, null, false);
    try testing.expect(p.target.?.project_id.eql(app));

    // Running beats any stopped one, however late.
    _ = try db.startEntry(.{ .project_id = core, .source = .cli }, .{ .ts = 300, .utc_offset_secs = 0, .tz = null });
    p = try resolve(&db, io, a, lib, null, null, false);
    try testing.expect(p.target.?.project_id.eql(core));

    // Unlinking one project leaves the other.
    try db.unlink(git.provider, git.kind_remote, "github.com/o/lib", core, 400);
    p = try resolve(&db, io, a, lib, null, null, false);
    try testing.expectEqual(1, p.choices);
    try testing.expect(p.target.?.project_id.eql(app));
}

test "resolve - a keyword in the title wins, and picks among a shared repo's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var db: store.Store = try .open(io, ":memory:");
    defer db.deinit();
    const core = try db.createProject(.{ .name = "core" }, 0);
    const app = try db.createProject(.{ .name = "app" }, 0);
    const notes = try db.createProject(.{ .name = "notes" }, 0);

    try db.link(folder_provider, folder_kind, "/dev/lib", .{ .project_id = core }, 0);
    try db.link(folder_provider, folder_kind, "/dev/lib", .{ .project_id = app }, 0);
    try testing.expectEqualStrings("store galore", (try linkKeyword(&db, a, "  Store Galore ", .{ .project_id = app }, 1)).?);
    _ = try linkKeyword(&db, a, "notes", .{ .project_id = notes }, 1);
    try testing.expectEqual(null, try linkKeyword(&db, a, " \t", .{ .project_id = app }, 1));
    _ = try db.startEntry(.{ .project_id = core, .source = .cli }, .{ .ts = 10, .utc_offset_secs = 0, .tz = null });

    // Without a keyword, the running project.
    var p = try resolve(&db, io, a, "/dev/lib/src", "com.superlogical.rex", "shy-orchard — zsh", false);
    try testing.expect(p.target.?.project_id.eql(core));
    try testing.expectEqual(Via.folder, p.via.?);

    // A Rex session named for the project.
    p = try resolve(&db, io, a, "/dev/lib/src", "com.superlogical.rex", "Store Galore — nvim", false);
    try testing.expectEqual(Via.keyword, p.via.?);
    try testing.expect(p.target.?.project_id.eql(app));
    try testing.expectEqualStrings("store galore", p.keyword.?);
    try testing.expectEqualStrings("/dev/lib", p.folder.?);

    // Not a word of a longer one.
    p = try resolve(&db, io, a, null, "com.superlogical.rex", "footnotes — zsh", false);
    try testing.expectEqual(null, p.target);

    // Two keywords: the one the place also links to.
    p = try resolve(&db, io, a, "/dev/lib", null, "notes for store galore", false);
    try testing.expect(p.target.?.project_id.eql(app));
    // Nowhere linked: the keyword alone.
    p = try resolve(&db, io, a, "/tmp", null, "Notes", false);
    try testing.expect(p.target.?.project_id.eql(notes));
    try testing.expectEqual(Via.keyword, p.via.?);
}

test "resolve - a ticket's prefix picks its project, and beats a keyword" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var db: store.Store = try .open(io, ":memory:");
    defer db.deinit();
    const docs = try db.createProject(.{ .name = "documents" }, 0);
    const mover = try db.createProject(.{ .name = "tag mover" }, 0);
    const labor = try db.createProject(.{ .name = "labornet" }, 0);
    _ = try linkKeyword(&db, a, "docs", .{ .project_id = docs }, 1);
    _ = try linkKeyword(&db, a, "api-tagdd-mover", .{ .project_id = mover }, 1);
    try testing.expectEqualStrings("RD", (try linkTicketPrefix(&db, a, " rd- ", .{ .project_id = docs }, 1)).?);
    _ = try linkTicketPrefix(&db, a, "RD", .{ .project_id = mover }, 1);
    _ = try linkTicketPrefix(&db, a, "LN", .{ .project_id = labor }, 1);
    try testing.expectEqual(null, try linkTicketPrefix(&db, a, "1AB", .{ .project_id = labor }, 1));

    // A ticket whose prefix one project has: that project, over a keyword.
    var p = try resolve(&db, io, a, null, "com.superlogical.rex", "LN-42 docs", true);
    try testing.expectEqual(Via.ticket, p.via.?);
    try testing.expect(p.target.?.project_id.eql(labor));
    try testing.expectEqualStrings("LN-42", p.ticket.?);

    // Without tickets looked for, the keyword, and no ticket.
    p = try resolve(&db, io, a, null, "com.superlogical.rex", "LN-42 docs", false);
    try testing.expectEqual(Via.keyword, p.via.?);
    try testing.expectEqual(null, p.ticket);

    // A prefix two projects share: a keyword picks among them.
    p = try resolve(&db, io, a, null, "com.superlogical.rex", "api-tagdd-mover rd-7", true);
    try testing.expectEqual(Via.ticket, p.via.?);
    try testing.expect(p.target.?.project_id.eql(mover));
    try testing.expectEqualStrings("RD-7", p.ticket.?);

    // A ticket no project claims: the keyword picks, and the ticket is
    // still the label.
    p = try resolve(&db, io, a, null, "com.superlogical.rex", "ZZ-1 docs", true);
    try testing.expectEqual(Via.keyword, p.via.?);
    try testing.expect(p.target.?.project_id.eql(docs));
    try testing.expectEqualStrings("ZZ-1", p.ticket.?);
}

test "setKeywords - the list is the project's keywords" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db: store.Store = try .open(testing.io, ":memory:");
    defer db.deinit();
    const docs = try db.createProject(.{ .name = "docs" }, 0);
    const ops = try db.createProject(.{ .name = "ops" }, 0);
    var skipped: usize = 0;
    _ = try linkKeywords(&db, a, "api-docs, swagger, shared", .{ .project_id = docs }, &skipped, 1);
    _ = try linkKeywords(&db, a, "shared", .{ .project_id = ops }, &skipped, 1);

    const change = try setKeywords(&db, a, "api-docs\nopenapi\n", docs, 2);
    try testing.expectEqual(1, change.added);
    try testing.expectEqual(2, change.removed);
    var mine: std.ArrayList([]const u8) = .empty;
    var theirs: usize = 0;
    for (try db.links(a)) |l| if (std.mem.eql(u8, l.provider, keyword_provider)) {
        if (l.target.project_id.eql(docs)) try mine.append(a, l.external_id) else theirs += 1;
    };
    try testing.expectEqual(2, mine.items.len);
    try testing.expectEqual(1, theirs);

    try testing.expectEqual(2, (try setKeywords(&db, a, "  ", docs, 3)).removed);
}

test "ticketIn - capitals, or a known prefix in any case" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ABC-123", (try ticketIn(a, "ABC-123", &.{})).?);
    try testing.expectEqualStrings("ABC-123", (try ticketIn(a, "fix: ABC-123 — zsh", &.{})).?);
    try testing.expectEqualStrings("RELO2-9", (try ticketIn(a, "[RELO2-9] docs", &.{})).?);
    try testing.expectEqualStrings("ABC-123", (try ticketIn(a, "abc-123", &.{"ABC"})).?);
    try testing.expectEqual(null, try ticketIn(a, "abc-123", &.{}));
    try testing.expectEqual(null, try ticketIn(a, "utf-8", &.{"ABC"}));
    try testing.expectEqual(null, try ticketIn(a, "api-docs", &.{}));
    try testing.expectEqual(null, try ticketIn(a, "A-1", &.{}));
    try testing.expectEqual(null, try ticketIn(a, "XABC-12x", &.{}));
    try testing.expectEqual(null, try ticketIn(a, "ABC-", &.{}));
    try testing.expectEqual(null, try ticketIn(a, "my_ABC-1", &.{}));
}

test "keywordList - one a line or split at commas, each once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var skipped: usize = 0;
    const long = "x" ** (max_keyword + 1);
    const words = try keywordList(a, "docs, API-Docs\n api-documents\r\n\n,docs, stand up," ++ long, &skipped);
    try testing.expectEqual(4, words.len);
    try testing.expectEqualStrings("docs", words[0]);
    try testing.expectEqualStrings("api-docs", words[1]);
    try testing.expectEqualStrings("api-documents", words[2]);
    try testing.expectEqualStrings("stand up", words[3]);
    try testing.expectEqual(1, skipped);
}

test "titleHas - whole words, any case" {
    try testing.expect(titleHas("Shifty — main.zig", "shifty"));
    try testing.expect(titleHas("rex: store galore", "store galore"));
    try testing.expect(titleHas("api", "api"));
    try testing.expect(!titleHas("rapid", "api"));
    try testing.expect(!titleHas("api_v2", "api"));
    try testing.expect(titleHas("api-v2", "api"));
    try testing.expect(!titleHas("", "api"));
}

test "titleHas - spaces and dashes between words don't matter" {
    // A keyword "Stand up" and a meeting spelled any way.
    try testing.expect(titleHas("Stand up | Microsoft Teams", "stand up"));
    try testing.expect(titleHas("Daily Standup | Microsoft Teams", "stand up"));
    try testing.expect(titleHas("Stand-up | Microsoft Teams", "stand up"));
    try testing.expect(titleHas("Stand  Up", "stand up"));
    try testing.expect(titleHas("Stand\u{a0}up | Microsoft Teams", "stand up"));
    try testing.expect(titleHas("Stand\u{2013}up", "stand up"));
    try testing.expect(titleHas("Stand up | Microsoft Teams", "standup"));
    try testing.expect(titleHas("Team stand-up", "standup"));
    try testing.expect(titleHas("store_galore", "store galore"));
    // Still whole words.
    try testing.expect(!titleHas("Standups", "stand up"));
    try testing.expect(!titleHas("Withstand up", "stand up"));
    try testing.expect(!titleHas("api_v2", "api"));
    try testing.expect(!titleHas("Stand by", "stand up"));
    // Not a word followed by a separator and more letters.
    try testing.expect(!titleHas("Stand-upkeep", "stand up"));
    try testing.expect(titleHas("Stand up — notes", "stand up"));
}
