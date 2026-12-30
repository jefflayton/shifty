#ifndef SHIFTY_H
#define SHIFTY_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
  int64_t in_ts;
  int64_t out_ts;
} ShiftInterval;

int64_t clockIn(int64_t shift, int64_t in_ts, const ShiftInterval *breaks,
                size_t breaks_len);

// ── Store ───────────────────────────────────────────────────────────────────
// The shared database (src/store/ffi.zig). Times are unix seconds. Not
// thread-safe: use a handle from one thread at a time.

typedef enum {
  SHIFTY_OK = 0,
  SHIFTY_NONE = 1, // a read found nothing
  SHIFTY_BUSY = -1,
  SHIFTY_CONFLICT = -2,
  SHIFTY_NOT_FOUND = -3,
  SHIFTY_MISMATCH = -4,
  SHIFTY_CORRUPT = -5,
  SHIFTY_TOO_NEW = -6, // written by a newer Shifty
  SHIFTY_NO_MEMORY = -7,
  SHIFTY_IO = -8,
} ShiftyResult;

typedef struct ShiftyStore ShiftyStore;

typedef struct {
  uint8_t bytes[16];
} ShiftyId;

typedef struct {
  ShiftyId id;
  int64_t in_ts;
  int64_t target_secs;
} ShiftyShift;

typedef struct {
  ShiftyId id;
  int64_t in_ts;
  int64_t out_ts; // meaningless while running
  int32_t running;
} ShiftyBreak;

typedef enum {
  SHIFTY_ALARM_BEFORE_CLOCK_OUT = 0,     // value: minutes before clock out
  SHIFTY_ALARM_AT_TIME = 1,              // value: seconds since local midnight
  SHIFTY_ALARM_WINDOW_OPENS = 2,         // value: unused; preset_id: the window
  SHIFTY_ALARM_BEFORE_WINDOW_CLOSES = 3, // value: minutes before it closes; preset_id
  SHIFTY_ALARM_BEFORE_BREAK = 4,         // value: minutes before each break starts
  SHIFTY_ALARM_BEFORE_BREAK_ENDS = 5,    // value: minutes before each break ends
} ShiftyAlarmKind;

typedef struct {
  ShiftyId id;
  int32_t kind; // ShiftyAlarmKind
  int32_t enabled;
  int64_t value;
  ShiftyId preset_id; // window alarms only; zeros otherwise
} ShiftyAlarmRule;

typedef enum {
  SHIFTY_PRESET_SCHEDULED = 0, // a break at set local times
  SHIFTY_PRESET_WINDOW = 1,    // a break that has to start within time worked, like lunch
} ShiftyPresetKind;

typedef struct {
  ShiftyId id;
  int32_t kind; // ShiftyPresetKind
  int32_t enabled;
  int32_t weekdays; // ISO weekdays: bit 0 is Monday, bit 6 Sunday
  int32_t clock_link; // nonzero: starting and ending it offers the clock links
  int64_t start_secs, end_secs; // scheduled: local seconds since midnight
  int64_t earliest_secs, latest_secs, minimum_secs; // window: time worked
} ShiftyBreakPreset;

// A NULL path opens the shared default ($SHIFTY_DB, else
// ~/Library/Application Support/Shifty/shifty.db).
ShiftyResult shifty_store_open(const char *path, ShiftyStore **out);
void shifty_store_close(ShiftyStore *store);
// Changes when another process writes.
ShiftyResult shifty_data_version(ShiftyStore *store, int64_t *out);

ShiftyResult shifty_current_shift(ShiftyStore *store, ShiftyShift *out);
// `presets` nonzero puts the day's scheduled break presets on the shift.
ShiftyResult shifty_start_shift(ShiftyStore *store, int64_t in_ts, int64_t target_secs,
                                int32_t presets, ShiftyId *out);
// The breaks the scheduled presets would put on a shift clocking in at
// `in_ts`. Fills up to `cap`; `count` gets the total.
ShiftyResult shifty_scheduled_breaks(ShiftyStore *store, int64_t in_ts, int64_t target_secs,
                                     ShiftInterval *out, size_t cap, size_t *count);
ShiftyResult shifty_edit_shift(ShiftyStore *store, ShiftyId shift_id, int64_t in_ts,
                               int64_t target_secs, int64_t now);
ShiftyResult shifty_end_shift(ShiftyStore *store, int64_t now);
// An ended shift recorded after the fact; its length is out - in.
ShiftyResult shifty_add_shift(ShiftyStore *store, int64_t in_ts, int64_t out_ts, ShiftyId *out);
// Moves an ended shift's clock in and out. SHIFTY_NOT_FOUND for the open shift.
ShiftyResult shifty_set_shift_times(ShiftyStore *store, ShiftyId shift_id, int64_t in_ts,
                                    int64_t out_ts, int64_t now);
// Deletes a shift and its breaks; time tracked during it stays.
ShiftyResult shifty_delete_shift(ShiftyStore *store, ShiftyId shift_id, int64_t now);
// Brings back a deleted shift and the breaks deleted with it. SHIFTY_NOT_FOUND
// unless it's deleted; SHIFTY_CONFLICT if it was open and another shift is.
ShiftyResult shifty_restore_shift(ShiftyStore *store, ShiftyId shift_id, int64_t now);
// Stops the running entry where a planned break on the open shift began after
// it started. SHIFTY_OK if one was stopped, SHIFTY_NONE otherwise.
ShiftyResult shifty_stop_for_breaks(ShiftyStore *store, int64_t now);
// SHIFTY_OK if a forgotten shift was closed, SHIFTY_NONE otherwise.
ShiftyResult shifty_close_stale_shift(ShiftyStore *store, int64_t now);

// Fills up to `cap` breaks; `count` gets the total, which may exceed `cap`.
ShiftyResult shifty_breaks(ShiftyStore *store, ShiftyId shift_id, ShiftyBreak *out, size_t cap,
                           size_t *count);
// SHIFTY_CONFLICT if `break_id` is another shift's: a break stays on its day.
ShiftyResult shifty_put_break(ShiftyStore *store, ShiftyId break_id, ShiftyId shift_id,
                              int64_t in_ts, int64_t out_ts, int32_t running, int64_t now);
ShiftyResult shifty_delete_break(ShiftyStore *store, ShiftyId break_id, int64_t now);

ShiftyResult shifty_alarm_rules(ShiftyStore *store, ShiftyAlarmRule *out, size_t cap,
                                size_t *count);
ShiftyResult shifty_put_alarm_rule(ShiftyStore *store, ShiftyAlarmRule rule, int64_t now);
ShiftyResult shifty_delete_alarm_rule(ShiftyStore *store, ShiftyId rule_id, int64_t now);

// Break presets, windows first, as a UTF-8 JSON array of {"id","name","kind",
// "enabled","weekdays","icon","clock_link","start_secs","end_secs",
// "earliest_secs","latest_secs","minimum_secs"} (times null where they don't
// apply; icon null for the default). Release with shifty_free.
ShiftyResult shifty_break_presets_json(ShiftyStore *store, char **out, size_t *len);
// `icon` is an SF Symbol name, or NULL (or "") for the default.
ShiftyResult shifty_put_break_preset(ShiftyStore *store, ShiftyBreakPreset preset,
                                     const char *name, const char *icon, int64_t now);
// Deletes a break preset and its alarms; breaks it put on shifts stay.
ShiftyResult shifty_delete_break_preset(ShiftyStore *store, ShiftyId preset_id, int64_t now);

// One-off breaks overlapping [from, to), oldest first, as a UTF-8 JSON array
// of {"id","name","icon","in_ts","out_ts","clock_link"} (icon null for the
// default). Release with shifty_free.
ShiftyResult shifty_one_off_breaks_json(ShiftyStore *store, int64_t from, int64_t to, char **out,
                                        size_t *len);
// Creates or replaces a one-off break, a break on one day only. On the open
// shift too when it's for that shift's day, still to come, and clear of its
// breaks; a changed one moves there until it starts. `icon` NULL (or "") is
// the default. SHIFTY_CONFLICT if it ends first or runs over 12 hours.
ShiftyResult shifty_put_one_off_break(ShiftyStore *store, ShiftyId break_id, const char *name,
                                      const char *icon, int64_t in_ts, int64_t out_ts,
                                      int32_t clock_link, int64_t now);
// Deletes a one-off break, and takes it off the open shift if it hasn't
// started yet.
ShiftyResult shifty_delete_one_off_break(ShiftyStore *store, ShiftyId break_id, int64_t now);

// Copies up to `cap` bytes (no NUL); `len` gets the full length.
ShiftyResult shifty_setting(ShiftyStore *store, const char *key, char *buf, size_t cap,
                            size_t *len);
// A NULL value removes the setting.
ShiftyResult shifty_set_setting(ShiftyStore *store, const char *key, const char *value,
                                int64_t now);

// ── Timesheet ───────────────────────────────────────────────────────────────

// The entries and shifts (with their breaks) overlapping [from, to) plus every
// active client, project, workspace, and organization, as UTF-8 JSON:
// {"entries":[...],"shifts":[...],"clients":[...],"projects":[...],
// "workspaces":[...],"organizations":[...]}. Ids are UUID strings. Release
// with shifty_free.
ShiftyResult shifty_timesheet_json(ShiftyStore *store, int64_t from, int64_t to, char **out,
                                   size_t *len);
void shifty_free(char *ptr, size_t len);

// How the week starting at local midnight `from` stands against the weekly
// goal (the weekly_goal_secs setting), as UTF-8 JSON: {"goal_secs":72000,
// "worked_secs":...,"left_secs":...,"over_secs":...,"at_clock_out_secs":...,
// "meets_at":...}. at_clock_out_secs is what the week comes to once the open
// shift reaches its clock out, and meets_at when the open shift reaches the
// goal; both null off shift or for a week that isn't now, and meets_at null
// once it's met. SHIFTY_NONE without a goal. Release with shifty_free.
ShiftyResult shifty_week_goal_json(ShiftyStore *store, int64_t from, int64_t now, char **out,
                                   size_t *len);

// ── Entries ─────────────────────────────────────────────────────────────────

// Time recorded after the fact. NULL ids leave it unassigned; a workspace
// implies its project.
ShiftyResult shifty_add_entry(ShiftyStore *store, const ShiftyId *project_id,
                              const ShiftyId *workspace_id, int64_t in_ts, int64_t out_ts,
                              const char *note, ShiftyId *out);
// Replaces an entry's project, times, and note. `running` nonzero keeps a
// running entry running.
ShiftyResult shifty_edit_entry(ShiftyStore *store, ShiftyId entry_id, const ShiftyId *project_id,
                               const ShiftyId *workspace_id, int64_t in_ts, int64_t out_ts,
                               int32_t running, const char *note, int64_t now);
// A meeting recorded after the fact, titled `title` (its note). Meetings are
// worked time on their project like any other entry; the timesheet's entries
// say "kind":"meeting" for them and "work" for the rest.
ShiftyResult shifty_add_meeting(ShiftyStore *store, const ShiftyId *project_id,
                                const ShiftyId *workspace_id, int64_t in_ts, int64_t out_ts,
                                const char *title, ShiftyId *out);
// Makes an entry a meeting (`meeting` nonzero) or plain work.
ShiftyResult shifty_set_entry_kind(ShiftyStore *store, ShiftyId entry_id, int32_t meeting,
                                   int64_t now);
ShiftyResult shifty_delete_entry(ShiftyStore *store, ShiftyId entry_id, int64_t now);
// Brings back a deleted entry as it was. SHIFTY_NOT_FOUND unless it's deleted;
// SHIFTY_CONFLICT if it was running and another entry runs now.
ShiftyResult shifty_restore_entry(ShiftyStore *store, ShiftyId entry_id, int64_t now);
// Creates a project in `organization_id`, or the default organization (the
// first shift one) when it's NULL. SHIFTY_NOT_FOUND for an organization
// that's gone.
ShiftyResult shifty_create_project(ShiftyStore *store, const char *name,
                                   const ShiftyId *client_id, const char *color,
                                   const ShiftyId *organization_id, int64_t now, ShiftyId *out);

// Starts tracking now: stops the running entry and ends a break in progress.
// NULL ids leave it unassigned; a workspace implies its project.
ShiftyResult shifty_start_entry(ShiftyStore *store, const ShiftyId *project_id,
                                const ShiftyId *workspace_id, const char *note, int64_t now,
                                ShiftyId *out);
// The same at `in_ts`, labeled with `ticket` (like ABC-123, from where you
// work) when `note` is NULL or empty, and the entry remembers it filled the
// label.
ShiftyResult shifty_start_ticket(ShiftyStore *store, const ShiftyId *project_id,
                                 const ShiftyId *workspace_id, const char *note,
                                 const char *ticket, int64_t in_ts, ShiftyId *out);
// Labels the running work with `ticket` from `at`: it splits there, unless
// it began within a minute of then. A typed label (one no ticket filled) and
// a meeting's title stay. SHIFTY_NONE if nothing changed; SHIFTY_CONFLICT for
// an empty ticket.
ShiftyResult shifty_label_running(ShiftyStore *store, const char *ticket, int64_t at,
                                  int64_t now);
// Sets the ticket you're on, typed in: it labels the running work from
// `at` (splitting there unless the work began within a minute), over a
// typed label too, and reopens the ticket if it was completed. With nothing
// running it starts tracking `project_id` (or no project); with another
// project than the running work's, it switches to it. Writes the labeled
// entry. SHIFTY_CONFLICT for an empty ticket, one with a space or over 32
// characters, or during a meeting.
ShiftyResult shifty_set_ticket(ShiftyStore *store, const char *ticket,
                               const ShiftyId *project_id, const ShiftyId *workspace_id,
                               int64_t at, int64_t now, ShiftyId *out);
// Completes a ticket: it leaves the open list, the running work it labels
// loses the label from `at`, and Rex no longer brings it back until it's
// set again. SHIFTY_NOT_FOUND if it isn't a ticket you've had.
ShiftyResult shifty_complete_ticket(ShiftyStore *store, const char *ticket, int64_t at,
                                    int64_t now);
// Opens a completed ticket again, labeling nothing.
ShiftyResult shifty_reopen_ticket(ShiftyStore *store, const char *ticket, int64_t now);
// Writes the open tickets, last worked on first, then up to `done` of the
// completed ones, last completed first, as UTF-8 JSON: [{"number", "created_ts",
// "done_ts" (null while open), "seconds" (work labeled with it), "last_ts"
// (null if none)}]. Release with shifty_free.
ShiftyResult shifty_tickets_json(ShiftyStore *store, int64_t now, int32_t done, char **out,
                                 size_t *len);
// Renames a ticket, for a typo: its work reads as `new_ticket`. Into a ticket
// you have, the two become one, open if either was. SHIFTY_NOT_FOUND if `old`
// isn't a ticket you've had; SHIFTY_CONFLICT if `new_ticket` can't be one.
ShiftyResult shifty_rename_ticket(ShiftyStore *store, const char *old, const char *new_ticket,
                                  int64_t now);
// Takes a ticket off the list, open or completed; its work keeps the label as
// plain text. SHIFTY_NOT_FOUND if it isn't a ticket you've had.
ShiftyResult shifty_forget_ticket(ShiftyStore *store, const char *ticket, int64_t now);
// Labels an entry with `ticket` (it joins the list), or with NULL takes its
// ticket off, and its label if the ticket filled it. SHIFTY_CONFLICT for a
// meeting or a ticket that can't be one.
ShiftyResult shifty_set_entry_ticket(ShiftyStore *store, ShiftyId entry_id, const char *ticket,
                                     int64_t now);
// Writes focus for the week starting at local midnight `from`, for one
// organization (NULL: all), as UTF-8 JSON: {"days": seven of {"work_secs",
// "ticket_secs", "tickets", "switches", "detours", "meetings", "longest_secs",
// "longest_ticket", "longest_project_id"}, "tickets": [{"number", "done_ts",
// "days" (seven seconds), "week_secs", "total_secs", "last_ts"}]}: tickets
// with time this week, most first, then open ones with none. Release with
// shifty_free.
ShiftyResult shifty_week_focus_json(ShiftyStore *store, int64_t from,
                                    const ShiftyId *organization_id, int64_t now, char **out,
                                    size_t *len);
// Starts a meeting titled `title` at `in_ts`, when the call began (at or
// before now): the running entry stops there, and a break in progress ends.
ShiftyResult shifty_start_meeting(ShiftyStore *store, const ShiftyId *project_id,
                                  const ShiftyId *workspace_id, const char *title, int64_t in_ts,
                                  ShiftyId *out);
// Starts work on a project at `in_ts` as a layer over the meeting
// `meeting_id` (the call's first entry): you're working through the call.
// With `meeting` nonzero it picks the call up again instead, on the meeting's
// project and title (the ids given are ignored). The running entry stops
// there. Entries say which meeting they ran during, or continue, as
// "meeting_id", and a meeting that needs your attention has "focus":true.
// SHIFTY_NOT_FOUND unless `meeting_id` is a meeting; SHIFTY_CONFLICT for work
// over a focus meeting.
ShiftyResult shifty_start_in_meeting(ShiftyStore *store, const ShiftyId *project_id,
                                     const ShiftyId *workspace_id, ShiftyId meeting_id,
                                     int32_t meeting, int64_t in_ts, ShiftyId *out);
// Marks a meeting, the whole call, as needing your attention (`focus`
// nonzero), so nothing layers over it, or not. Later meetings with its title
// take it on. SHIFTY_NOT_FOUND unless it's a meeting.
ShiftyResult shifty_set_meeting_focus(ShiftyStore *store, ShiftyId entry_id, int32_t focus,
                                      int64_t now);
// Stops the running entry; SHIFTY_NONE if nothing was running.
ShiftyResult shifty_stop_entry(ShiftyStore *store, int64_t now);

// ── Projects ────────────────────────────────────────────────────────────────

// Every active project, client, workspace, and organization, plus each
// project's usage, as UTF-8 JSON: {"projects":[...],"clients":[...],
// "workspaces":[...],"organizations":[...],"usage":[{"project_id","entries",
// "seconds","last_ts"}]}. A running entry counts up
// to `now`. Release with shifty_free.
ShiftyResult shifty_projects_json(ShiftyStore *store, int64_t now, char **out, size_t *len);
// Replaces a project's name, client, and color ('#rrggbb', or NULL for none).
ShiftyResult shifty_edit_project(ShiftyStore *store, ShiftyId project_id, const char *name,
                                 const ShiftyId *client_id, const char *color, int64_t now);
// Deletes a project and its workspaces. Its time stays, unassigned.
ShiftyResult shifty_delete_project(ShiftyStore *store, ShiftyId project_id, int64_t now);
// Moves a project, and its time, to another organization.
ShiftyResult shifty_move_project(ShiftyStore *store, ShiftyId project_id,
                                 ShiftyId organization_id, int64_t now);

// ── Organizations ───────────────────────────────────────────────────────────
// Who the time is for, above projects: a company you work for, or yourself.
// "tracking" is "shift" (on the clock: every shift organization shares the
// one shift, its breaks, and the weekly goal) or "auto" (no shift: time
// tracks itself from where you work, and is never worked time). A project's
// "organization_id" names its organization.

// Every active organization, oldest first, as UTF-8 JSON: [{"id","name",
// "tracking","color"}]. Release with shifty_free.
ShiftyResult shifty_organizations_json(ShiftyStore *store, char **out, size_t *len);
// `tracking` is 0 for the shift, 1 for tracking itself. SHIFTY_MISMATCH for
// any other.
ShiftyResult shifty_create_organization(ShiftyStore *store, const char *name, int32_t tracking,
                                        const char *color, int64_t now, ShiftyId *out);
ShiftyResult shifty_edit_organization(ShiftyStore *store, ShiftyId organization_id,
                                      const char *name, int32_t tracking, const char *color,
                                      int64_t now);
// Deletes an organization, moving its projects (and their time) to `move_to`.
// SHIFTY_CONFLICT to move them onto itself.
ShiftyResult shifty_delete_organization(ShiftyStore *store, ShiftyId organization_id,
                                        ShiftyId move_to, int64_t now);

// ── Places and links ────────────────────────────────────────────────────────
// Where you're working, and the project it's linked to (src/integrations).
// Links point another tool's id at a project: a Situ repo's ids, a git
// remote, a folder's path, an app's bundle id, a keyword, or a ticket prefix.
// One id can link to several projects.

// What linked a place, in shifty_link_dir's `via` and the JSON's "via".
typedef enum {
  SHIFTY_VIA_SITU = 0,
  SHIFTY_VIA_GIT = 1,
  SHIFTY_VIA_FOLDER = 2,
  SHIFTY_VIA_APP = 3,
  SHIFTY_VIA_KEYWORD = 4,
  SHIFTY_VIA_TICKET = 5,
} ShiftyVia;

// The place for absolute directory `dir` in the app `bundle_id`, whose front
// window is titled `title` (any may be NULL), as UTF-8 JSON: {"via":
// "situ"|"git"|"folder"|"app"|"keyword"|"ticket"|null, "project_id",
// "workspace_id", "root" (the repo's top), "remote", "folder" (the linked
// folder), "keyword" (the one in the title that picked the project),
// "choices" (how many projects it could have been), "situ" (a Situ repo with
// ids), "ticket" (a ticket number like ABC-123 in the title)}. `tickets`
// nonzero looks for a ticket number; one whose prefix a project has picks it.
// Release with shifty_free.
ShiftyResult shifty_place_json(ShiftyStore *store, const char *dir, const char *bundle_id,
                               const char *title, int32_t tickets, char **out, size_t *len);
// Links the repo or folder `dir` is in: by its Situ ids, else its git remote,
// else its path. SHIFTY_MISMATCH if the workspace isn't the project's, or a
// Situ repo has no workspace id to link one by.
ShiftyResult shifty_link_dir(ShiftyStore *store, const char *dir, ShiftyId project_id,
                             const ShiftyId *workspace_id, int64_t now, int32_t *via);
ShiftyResult shifty_link_app(ShiftyStore *store, const char *bundle_id, ShiftyId project_id,
                             const ShiftyId *workspace_id, int64_t now);
// Links a keyword (kept trimmed and lowercase): a window titled with it is
// the project's. SHIFTY_MISMATCH if it can't be one (empty, over 64 bytes, a
// line break).
ShiftyResult shifty_link_keyword(ShiftyStore *store, const char *word, ShiftyId project_id,
                                 const ShiftyId *workspace_id, int64_t now);
// Links every keyword in `text`, a pasted list (one a line, or split at
// commas). `added` is how many it kept, `skipped` how many couldn't be
// keywords. SHIFTY_MISMATCH if none could.
ShiftyResult shifty_link_keywords(ShiftyStore *store, const char *text, ShiftyId project_id,
                                  const ShiftyId *workspace_id, int64_t now, size_t *added,
                                  size_t *skipped);
// Makes `text` (one a line, or split at commas) the whole list of a
// project's keywords: ones left out are unlinked from it (other projects
// keep theirs), new ones linked; empty clears them. `added`, `removed`, and
// `skipped` (pieces that can't be keywords) say what changed.
ShiftyResult shifty_set_keywords(ShiftyStore *store, const char *text, ShiftyId project_id,
                                 int64_t now, size_t *added, size_t *removed, size_t *skipped);
// Links a ticket prefix (kept uppercase, like ABC): a ticket with it in a Rex
// tab or session is the project's. SHIFTY_MISMATCH if it can't be one (a
// letter, then 1 to 15 letters, digits, or underscores).
ShiftyResult shifty_link_ticket_prefix(ShiftyStore *store, const char *prefix,
                                       ShiftyId project_id, const ShiftyId *workspace_id,
                                       int64_t now);
// Removes an id's link to `project_id`, or all its links (NULL);
// SHIFTY_NOT_FOUND if there's none.
ShiftyResult shifty_unlink(ShiftyStore *store, const char *provider, const char *kind,
                           const char *external_id, const ShiftyId *project_id, int64_t now);
// Every link as UTF-8 JSON: [{"provider","kind","external_id","project_id",
// "workspace_id"}]. Release with shifty_free.
ShiftyResult shifty_links_json(ShiftyStore *store, char **out, size_t *len);

// The shell hook's record (`shifty hook`): which directory each shell is in.
// Its path, to watch, NUL-terminated in `buf`.
ShiftyResult shifty_here_path(ShiftyStore *store, char *buf, size_t cap);
// Its lines, newest first, as UTF-8 JSON: [{"ts","pid","bundle","term",
// "dir"}]. Release with shifty_free.
ShiftyResult shifty_here_json(ShiftyStore *store, char **out, size_t *len);

// The Rex tab and session you're on, as the `rex do` script from
// `shifty hook rex` last recorded them: {"ts","server","session","window",
// "title"} as UTF-8 JSON, or null if there's no record from the day before
// `now`. Release with shifty_free.
ShiftyResult shifty_rex_json(ShiftyStore *store, int64_t now, char **out, size_t *len);
// That script, calling `exe rex`, as UTF-8. Release with shifty_free.
ShiftyResult shifty_rex_script(const char *exe, char **out, size_t *len);

#endif // SHIFTY_H
