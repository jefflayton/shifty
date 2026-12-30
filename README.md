# Shifty

Work-in-progress time tracker and shift calculator for macOS that lives in your menu bar.

The backend logic and builds are done with Zig 0.16. The UI is built with Swift and SwiftUI.

## AI disclosure

AI was used to help build Shifty. Parts of the code, tests, and CI were written with
[Claude Code](https://claude.com/claude-code), and commits it helped write carry a
`Co-Authored-By: Claude` trailer. All changes go through pull requests and CI before they are
merged.

## Installation

Download `Shifty.dmg` from the latest release in [Releases](https://github.com/jefflayton/shifty/releases).

The application is currently not properly signed. 

Go to `System Settings -> Privacy & Security -> Security` and click allow for `Shifty.app`.

Or, in your terminal run: 
```sh
xattr -dr com.apple.quarantine /Applications/Shifty.app
```

## Development
### Requirements

- [mise](https://mise.jdx.dev/) (manages Zig, ZLS, watchexec)
- macOS (only platform supported right now)

### Getting started

Trust the mise config, then build and run whichever frontend you're working on:

```sh
mise trust mise.toml
mise run run:macos   # menu bar app (alias: rm)
mise run run:tui     # terminal UI, shifty tui (alias: rt)
mise run run:cli -- -s 9am -b 12pm 1pm   # CLI (alias: rc)
mise run test        # unit tests   (alias: t)
```

### Building

```sh
zig build macos             # zig-out/Shifty.app
zig build macos -Dbundle    # also zig-out/Shifty.dmg
zig build cli               # zig-out/bin/shifty, the CLI with the TUI inside
zig build tui               # the same; zig build run-tui runs shifty tui
zig build all               # tests + every frontend for this platform
zig build test-macos        # menu bar app model tests (macOS only)
```

Builds are dev builds unless you pass `-Drelease`, so you can test a branch next to the installed
app without touching its data:

- The TUI, CLI, and app share `~/Library/Application Support/Shifty Dev/shifty.db` instead of the
  real database. A branch's migration can't upgrade the database the installed app reads.
- The app is "Shifty Dev" (`com.jeffreylayton.shifty.dev`), with its own settings, login item,
  notifications, and log (`~/Library/Logs/Shifty Dev`), and no update feed.

Set `SHIFTY_DB` to use another database. `-Drelease` builds use the real one and the real bundle
id; the release workflow builds with it.

Set `SHIFTY_OPEN_ON_LAUNCH=1` to open the menu bar popover at launch, e.g.
`open --env SHIFTY_OPEN_ON_LAUNCH=1 zig-out/Shifty.app`, or `SHIFTY_OPEN_TIMESHEET=1` to open the
timesheet window.

## Menu bar

Set your shift length, clock-in time (**Now** sets it to the current time), and breaks; Shifty shows
when to clock out. Your shift and alarms are saved. Off the clock, yesterday's shift rolls over to
today once it's over (a shift you're clocked in to, once it ended more than 12 hours ago), with
today's [scheduled](#scheduled-breaks) and [one-off breaks](#one-off-breaks) instead of
yesterday's. Each day's breaks stay on that day's shift; clocking in starts the new shift with
today's.

Click **Clock In** to start tracking the shift for real. Once you're clocked in, from the menu
bar, the TUI, or `shifty in`, the popover shows that shift, and changes from any of them show
up in the others within a couple of seconds. **Clock Out** ends it. Until you clock in, the
popover is just a calculator. Alarm rules and the clock links are shared the same way.

With a [clock link](#alarms) set, **Clock In** and **Clock Out** also offer to open it, so you can
punch your timeclock too. Choose **Always** or **Never** in Settings, or tick **Don't ask again**
in the prompt.

Under **Tracking**, pick the project you're working on to start a timer. Picking one while the
timer has no project assigns it, time so far included; picking a different project stops the
timer and starts a new one, so earlier time stays with its project. **Stop** stops it. It's the
same timer as `shifty start` and the TUI's, and a break or clock out stops it. A planned break,
like a [scheduled one](#scheduled-breaks), stops it where the break begins, even if no Shifty was
open then; a timer you start during the break keeps running.

For a break you didn't plan, click **Start Break** when you leave and **End Break** when you're back.
Until then, the menu bar icon turns into the break's icon (a cup, unless you pick another under
*Other Breaks* on the Breaks page) and clock out moves later as the break goes on.

The menu bar shows your clock-out time next to the icon. **Settings…** in the menu bar panel, or
**Shifty → Settings…** (⌘,) while the timesheet is open, opens the Settings window, with the
timesheet and on its desktop; drag it to make it bigger. **General**: the days you work, what the menu bar shows (clock-out time, time left, time
until your next break, or just the icon), and whether Shifty opens at login. **Clock Links**: the
links Clock In and Clock Out open. The lunch window, scheduled breaks, and break icons are on the
[**Breaks** page](#timesheet-and-projects) of Shifty's window.

Stay past clock out while you're clocked in, and Shifty counts the time over: **Time Left** (and
**Time Until Break**, with no break left) reads `+25m`, and the popover shows how far over you
are, with the time past the end on the shift bar. **Clock-Out Time** keeps showing the time; pick
**Clock-Out Time, Then Time Over** to see the clock-out time until you pass it and `+25m` after.

### Scheduled breaks

For a break at the same time on the same days, like a class on Tuesdays and Thursdays from 11 to
2, add it under **Scheduled Breaks** on the Breaks page: a name, the days, and the times. When a new day's
shift starts (the popover rolling over to today, the TUI's clock in, or `shifty in`), it goes on
the shift as an ordinary break and pushes clock out later. To skip or move it for one day, edit or
remove that break in the popover or on the timesheet. A break that would start after clock out
isn't added, and one already underway when you clock in counts from clock in. Changes apply from
the next day's shift; to put one on today's shift too, click **Add to Today** beside it (shown
while it fits: it's for today, isn't over, and doesn't overlap a break you already have).

### One-off breaks

For a break on one day only, like the dentist on Thursday from 2 to 3, click **+** on the Breaks
page (or **Add One-Off Break** under *One-Off Breaks*) and pick the day, the times, a name, and an
icon; or run `shifty break plan 2pm 3pm -d thu -n Dentist`. It goes on that day's shift when you
clock in, or straight away if you're on that day's shift and it's still to come, and pushes clock
out later. Edit or remove one from the list, or `shifty break unplan 2pm -d thu`: until it starts,
that takes it off your shift too. It shows by its name and icon on the timesheet, the Breaks page,
the TUI, and `shifty sheet` and `shifty breaks`. A one-off isn't lunch unless it starts inside the
[lunch window](#lunch-window), so a dentist's appointment later in the day still leaves lunch to
take.

With **Time Until Break** in the menu bar, Shifty counts down to the next break, then to the end
of the one you're on; with no break left, it shows the time left. During a planned break the icon
turns into the break's, as it does for one you start yourself. Each scheduled break can have its
own icon, picked from the button beside its name; without one it uses the break icon.

### Teams status during breaks

Turn on **Set your Teams status during breaks** under *Teams Status* on the Breaks page, and pick a
status: Away, Be Right Back, Appear Offline, Busy, or Do Not Disturb. When a break starts (one you
start from the menu bar, or a planned one), Shifty sets it; when the break ends, you clock out, or
you turn it off, it puts it back. Out of Office isn't a Teams status (it comes from Outlook's
automatic replies), so it isn't offered. Two ways to set it:

- **Teams App** types Teams' own command, like `/away`, into its search box, then goes back to the
  app you were in. It needs Accessibility access and Teams open, and only types while the search
  box has focus, so a command can't land in a chat. It ends the break with `/available`, since
  Teams' `/reset` only works in a message box.
- **Microsoft 365 Sign-In** sets it quietly through Microsoft Graph and puts Teams back on
  automatic. Shifty has no app of its own with Microsoft: register one in Microsoft Entra with a
  *Mobile and desktop* redirect URI of `shifty://auth` and the delegated Graph permission
  `Presence.ReadWrite`, paste its client ID (and your tenant, or leave it blank), and sign in. Your
  organization may need to approve the app. A status Shifty sets this way ends by itself after
  four hours.

### Lunch window

Some jobs require lunch within a window of work. In California, for example, a 30-minute meal
break has to start before the end of the fifth hour. The lunch window is a break preset like a
scheduled break, kept in the shared database, but it adds no break: it's what Shifty checks your
breaks against. Turn on **Lunch window** on the Breaks page and set
when it opens and closes, counted in time worked (3h and 5h by default), and how long a break has
to be to count as lunch (30 min). Shorter breaks before lunch push the window later.

Lunch is the first break that long starting inside the window, including one planned ahead. A long
break before the window opens is a rest, and pushes the window later like any other. One you start
after the window closed is a late lunch, but a [one-off break](#one-off-breaks) there (or still to
come) never is: lunch is still owed until you take it.

On a shift long enough to need lunch, clock out counts lunch before you take it: the popover, menu
bar, and clock-out alarms add the minimum lunch length to the shift until you go on lunch. On
lunch, clock out holds until that much has passed, then moves with the clock; once lunch ends it
counts the lunch you took. The TUI and CLI count it the same way.

On a shift long enough to need lunch, the popover's shift bar highlights the window until you
take it, then tints the break that was lunch. Add lunch alarms from the **+** next to *Alarms*:
**When lunch opens**, or **N min before lunch closes**. Adding one turns the lunch window on. They
ring until you've had lunch: going on a break quiets them, and a break shorter than lunch brings
them back. The timesheet shows the window on each day
and flags a lunch that started late or never happened.

Lunch shows a fork and knife; pick another **Icon** for it on the Breaks page, and the menu bar, popover,
alarms, and timesheet use it. With **Clock out for lunch** on (it is unless you turn it off),
**Start Break** on the break that counts as lunch offers the [clock link](#alarms) as **Clock Out**
does, and **End Lunch** offers the clock-in link as **Clock In** does, following the same
**Ask first**, **Always**, or **Never** setting. It needs the lunch window on and a clocked-in
shift long enough to need lunch. The icon and the setting are stored with the lunch window
(`icon` and `clock_link` on the break preset), and the break icon in the `break_icon` setting, so
the TUI and CLI can read them.

### Alarms

Add alarms from the **+** next to *Alarms*:

- **At clock out**, or **N min before clock out**: these follow your clock-out time, so adding an
  unexpected break moves them later, even re-arming one that already rang.
- **At a set time**: a fixed time of day during your shift.
- **N min before a break**, or **When a break ends** (or N min before): these ring for each
  planned break on your shift, like a [scheduled one](#scheduled-breaks), so you leave for class
  on time and know when you're due back.
- **When lunch opens**, or **N min before lunch closes**: see [Lunch window](#lunch-window).

Alarms only ring while you're clocked in. On a day you don't clock in, like a holiday, none ring,
even with the Mac kept awake, and clocking out stops any still to come.

During a break, alarms that follow clock out wait for it to end, since clock out isn't known
until then. Set-time alarms still ring, so one can remind you when to come back.

When an alarm rings, Shifty plays its alarm sound and shows a window with **Snooze** and
**Stop**. Snooze waits 5 minutes unless you change it under **Alarms** in **Settings…** (1 to 60
minutes, kept in the `snooze_secs` setting). A notification is scheduled as a backup in case
Shifty isn't running.

To clock out from the alarm, set the clock link in **Settings…** to your timeclock page. Alarms
then show a **Clock Out** button that opens it and stops the alarm. If you clock in somewhere else,
turn on **Separate clock-in link**; the TUI and CLI read it from the `clock_in_link` setting, and
without it clocking in uses the clock-out link (`clock_out_link`).

### Weekly goal

For a set number of hours a week, like 20 for a part-time job, turn on **Weekly goal** in
Settings (General) and set the hours (40 when you first turn it on). The popover shows what you've
worked this week against it under clock out, and what's left: when you're clocked in, when
today's shift gets you there (**Met at 3:40 PM**), or how much is still to go after today's clock
out. The timesheet's inspector shows the goal and what's left for the week shown. It's off until
you turn it on, and kept in the shared database (`weekly_goal_secs`), so `shifty goal`, the TUI,
and the app use the same goal. The app's weeks follow your Mac's calendar; the TUI and CLI's,
the `week_start` setting.

### Timesheet and projects

**Open Timesheet…** in the popover (or the Dock icon while it's open) opens Shifty's window. Pick
Timesheet, Meetings, Breaks, or Projects in its sidebar (⌘1 to ⌘4).

- **Timesheet**: a week of shifts and tracked time. The strip at the top shows each day's hours
  by project inside the time you were on shift; click a day to jump to it. A day's shift sits
  on top: clock in and out and time worked (and how far past the shift's length, like `+25m`),
  over a timeline where project time is laid on the shift, so time on shift that no project has
  shows as bare shift. Below it, the day's entries and breaks are rows in the order they started.
  Page weeks with the toolbar's arrows (⌘← ⌘→) and **Today** (⌘T); the week's totals by shift,
  project, and client are in the inspector (⌥⌘I). **Clock Out** ends the shift you're on.
  - **Edit in place**: click an hour or minute and type, or use the arrow keys. Every change,
    deletes included, can be undone (⌘Z) and redone (⇧⌘Z).
  - **Keyboard**: click a row to select it, then ↑/↓ moves between rows, Return edits its start
    time, Delete deletes it, ⌘C copies it, and Esc clears the selection.
  - **Add** time, a meeting, a forgotten shift, or a break with the toolbar's **+** (on the selected row's
    day, else today) or the **+** that shows on a day's header when you point at it.
  - Click a day's header to open it or fold it down to its total (Option-click folds or opens
    every day); every day but today starts folded, and clicking a day in the strip opens it.
  - **Meetings** show a camera beside their title, which is the row's note. Right-click a row
    and choose **Mark as Meeting** or **Not a Meeting** to change which it is.
  - **Tickets**: right-click a row and pick a [ticket](#ticket-numbers) from **Ticket**, type
    another, or choose **No Ticket**, to fix past time. The inspector lists the week's tickets
    with their time (open ones with none too): right-click one to complete, reopen, rename (for a
    typo; renaming into a ticket you have makes them one), or take it off the list (its time keeps
    the label as plain text).
  - **Focus**: under each day's header, a line like `2h 10m on 3 tickets · 6 switches · 2
    detours · 1 meeting · longest 1h 20m on ABC-123` (see [Focus](#ticket-numbers)), and the
    week's switches, detours, and longest stretch are in the inspector.
- **Days you work**: pick them from the toolbar's calendar menu, or in Settings. Other days are
  hidden unless they have time on them.
- **Meetings**: the week's meetings by day, with how long each day's ran, editable like the
  timesheet's rows (the note is the title). **+** adds one you didn't log. Below them are the
  [Teams](#teams-meetings) switches and the window titles Teams showed during your last call, each
  with **Add Keyword** to link its name to a project.
- **Breaks**: the week's breaks by day, each named (lunch, a one-off or scheduled break) with
  its times and length, and each day's time on break. A day whose lunch window closed with no
  lunch says **No lunch**; a late one, **Lunch was late**. Below them are the
  [one-off breaks](#one-off-breaks) still to come, then the lunch window, scheduled breaks, and the
  icon for other breaks. It shares the timesheet's week (⌘← and ⌘→). Without the shared database
  (Shifty as a calculator only) the settings are in Settings instead.
- **Projects**: grouped by [organization](#organizations-and-personal-projects). Add one with the toolbar's **+** (⌘N), or from an organization's menu, rename a project by editing its name, click
  its color to pick another, and delete it from the trash button, its right-click menu, or Delete. Deleting a project keeps its time, with no
  project. The link button (or right-click) links repos, folders, an app, keywords, or a
  [ticket prefix](#ticket-numbers) to it for auto-switch, and **Move To** moves it, with its time, to another organization.
  **Link Repos or Folders…** takes several at once (⌘-click them), and **Link Repos in a Folder…**
  lists the repos in a folder like `~/code` to tick the ones that are the project's.
  **Edit Keywords…** shows the project's keywords one a line: add lines, or delete one to unlink
  it. **Unlink** removes one link, all of its keywords, or **Choose Several…** to pick any number.

### Organizations and personal projects

Organizations sit above projects: who the time is for. Shifty starts with two, **Work** (every
project you had goes here) and **Personal**. Add one per company you work for with the Projects
window's **New Organization** button or `shifty org add`; new projects go to the first one on the
shift unless you pick another.

An organization tracks one of two ways:

- **On the shift**: every such organization shares the one shift. Two companies you clock in and
  out for once, with one lunch, one 8-hour day, and one weekly goal, still keep their own projects,
  and the timesheet's inspector and `shifty sheet` total the week by organization.
- **Tracks itself** (personal): no shift and no clocking in. Off the clock, stay a while (the
  auto-switch delay, 30 seconds by default) in a repo, folder, app, or keyword linked to one of
  its projects and its timer starts, from when you got there; move to another of its projects and
  the timer moves. It stops when you go idle (5 minutes by default, at when you last touched a key
  or the mouse), when the Mac sleeps or locks, when you clock in, or when you stay in a project
  on the shift. Places nothing links, like a browser, keep it running. This time is personal: it
  never counts as worked, toward the day's length, or toward the weekly goal, and it's totaled on
  its own. Turn it off, or change the idle time, in **Settings… → Auto-Switch → Personal
  Projects**. It doesn't need auto-switch turned on.

The timesheet's toolbar picks one organization's time, or all of it (`shifty sheet --org` and
`shifty log --org` do the same). Deleting an organization moves its projects and their time to
another. Each organization is meant to become its own account once Shifty syncs, several signed in
at once.

### Auto-switch

Turn on **Settings… → Auto-Switch** and the running timer follows what you're working on. Link
repos, folders, and apps to projects from the Projects window, the popover's **Link to …** (shown
while you're somewhere nothing links), or `shifty link`. While a timer runs, stay a while (30
seconds by default) in a place linked to another project and a banner at the top of the screen
chimes and counts down to switching. When it runs out, the timer switches from when you got there; **Switch
Now** and **Keep …** decide sooner, and **Undo** puts it back. Clocked in with no timer running
(and not on a break), it offers to start one the same way. Places nothing links, like a browser,
change nothing.

Shifty knows where you are by:

- **Terminals**: a prompt hook records each shell's folder. Settings shows the line to add for
  zsh, fish, bash, or Neovim (Neovim reports the folder of the file you're in). It runs the CLI
  bundled in the app, so it works whether or not you've installed the `shifty` command. In a
  terminal with tabs, like Rex, the shell whose folder the window's title names wins over the
  last one to show a prompt.
- **Editors** like VS Code and Zed: the folder the front window has open, which needs the
  Accessibility permission.
- **Apps**: the app in front, for apps linked as a whole.
- **Keywords**: words or phrases you give a project (**Edit Keywords…** in the link menu, or
  `shifty keyword add`). Paste a list to add several at once, one a line or split at commas. A front window whose title has one, as a whole word in any case, is that
  project's (spaces and dashes inside it don't matter: `stand up` matches Standup and Stand-up), whatever repo it's in. Name a Rex session or tab for the project, or give the project
  the session's name. Reading titles needs the Accessibility permission.
- **Rex tabs and sessions**: turn on **Follow Rex tabs and sessions** (Settings… → Auto-Switch →
  Rex) and list any remote hosts you connect to, by their names from `rex hosts`. Shifty then runs
  a small Lua script with `rex do` on your Mac, one for this Mac's Rex server and one for each
  host. Rex runs a `rex do` script where the `rex` command is, so it hears which tab and session
  you switch to even when the session lives on a remote host, where the prompt hook can't reach
  your Mac and side tabs show no prompt. It listens only to the Rex app on your Mac: tabs that
  agents or the `rex` command change in other sessions, and Rex on an iPhone or iPad, don't
  count, since they aren't what you're looking at. While Rex is in front, a keyword in the tab
  you're on picks the project, else one in its session's name, and the shell that last showed a
  prompt no longer stands in for it. `shifty hook rex` prints the script, to run it yourself:
  `rex -S <host> do shifty.lua --all server=<host>`.

A repo links by its Situ ids if it has a `situ.toml`, else its git remote (so every clone
matches), else its path.

#### Ticket numbers

Name a Rex session or tab for its Jira ticket, like `ABC-123`, and the ticket labels your time:

- **Labels**: a timer auto-switch starts or switches to takes the ticket in the Rex tab or session
  you're on as its timesheet label (the tab's ticket before its session's). Stay a while (the
  auto-switch delay) on another ticket's tab or session and the running time splits where you
  got there and takes the new ticket, without asking. A tab with no ticket keeps the label. A label
  you typed is never replaced, and a meeting keeps its title.
- **Ticket prefixes**: give a project its tickets' prefix (**Add Ticket Prefix…** in the link menu,
  or `shifty ticket add`), and a ticket like `ABC-123` in the tab or session you're on tracks that
  project, ahead of keywords. Where two projects share a prefix, a keyword picks between them, else
  the repo. A prefix written in lowercase in a session name (`abc-123`) still counts; any other
  ticket counts in capitals, as Jira writes them.
- **In the menu bar**: type a ticket under Tracking and press **Start** (or Return): it labels
  the work from then on, over a label you typed too. With no timer running it starts one; a
  ticket whose prefix a project has switches the timer to that project. **Done** completes it:
  the label ends there and the timer keeps going. The list button switches to another open
  ticket, completes one, or reopens one you completed. While you stay on the Rex tab you were on
  when you set a ticket, Rex leaves your ticket alone; moving to another tab with a ticket labels
  the work as usual.
- **Open tickets**: a ticket joins the list when it labels work, typed or from Rex, with its
  time so far. Completing one keeps Rex from bringing it back; setting it again reopens it.
  `shifty ticket start`, `shifty ticket done`, and `shifty tickets` do the same from the CLI.
- **Focus**: the ticket you're on is what you meant to work on, so there's nothing else to set or
  end. Under the ticket, the popover shows today so far, like `Today: 3h 10m on tickets · 6
  switches · longest 1h 20m`, and the [timesheet](#timesheet-and-projects) shows each day's and
  the week's. Shifty works it out from the time you track: a switch is a move from one ticket (or,
  for work with no ticket, one project) to another; a detour is away under 15 minutes and back,
  like a quick question on another ticket; a stretch on one thing runs on across gaps up to 5
  minutes, but a switch or a meeting ends it.
- Tickets count only in Rex: a browser page about a ticket isn't working on it. Shifty doesn't
  talk to Jira.

A repo (or folder, or app) can link to several projects, like a library two projects work in.
There, a ticket prefix or a keyword in the window's title picks; else the project you tracked most recently, so a
running timer on one of them stays put; else the one linked first.

### Teams meetings

A meeting is time worked on a project, kept as an entry of its own with the meeting's title as its
note, not a break: it counts toward the shift and the project like other time. When a Microsoft
Teams call starts, the banner asks whether to **Log Meeting**, from when the call began: on the
project whose keyword is in the call's name, else on the running timer's. It doesn't
count down, since a meeting can name a project without being for it, and it works with Teams
behind other windows. **Not Now** or **Keep …** hold for the rest of the call; turn on **Log them
without asking** to log every call at once, with **Undo**. When the call ends, so does the meeting,
and what ran before picks up again (or the timer stops, if none ran), with **Undo** to keep the
meeting going. Both switches are on the Meetings page and in Settings → Auto-Switch.

#### Working through a meeting

Once a meeting is logged, working somewhere linked to another project during the call offers, after
the usual delay and countdown, to **work through** the meeting: that project gets the time from
when you got there, and the meeting still shows as attended. Back on the meeting's project, or in
Teams, it offers to pick the meeting up again. Choosing another project from the menu during the
call does the same, and choosing the meeting's project goes back to it. When the call ends while
you work over it, that work just goes on. The time is split, never doubled: each minute counts once,
for the meeting or for the project you worked on during it. The Meetings page shows each meeting's
whole span and what you worked on during it; on the timesheet that time has a layers icon.

Some meetings need your attention. Tick **Focus Meeting** (in the menu bar while it runs, on the
Meetings page, or right-click it on the timesheet) and nothing layers over it: turned on while you
work over it, the meeting picks up again then. Later meetings with the same title, like a daily
stand-up, are focus meetings too. To never work through meetings, turn off **Work through meetings
that aren't focus meetings** on the Meetings page; then, as before, where you work switches nothing
while a call is on.

A meeting is named for the Calendar event going on when the call began (or starting within 15
minutes, for joining early), preferring one with a Teams link and skipping all-day and declined
events, once you turn on **Name meetings from Calendar** (Meetings page or Settings → Auto-Switch).
That asks for Calendar access, only reads, and sees the calendars macOS Calendar has, so add a work
account in System Settings → Internet Accounts. Without an event, it's named for what Teams shows:
its windows' titles and, since new Teams often titles them just "Microsoft Teams", the titles and
headings of the pages inside them, without Teams' own parts (its sections, your address and
organization, the call's clock). A call with no Calendar event, or one Teams calls a call, is
logged as **Call with** whoever Teams names, like "Call with Bo Lee". Nothing named is "Teams
meeting", renamed once something names it.

A call is on while Teams has the microphone, which Core Audio tells without any permission, and
for a minute after, in case muting lets go of it. Reading Teams needs the Accessibility
permission. Shifty logs what it sees during a call (`meeting: calendar: … Teams windows: …
inside: …`), and the Meetings page shows the last call's, to check what Teams puts in them: a
keyword has to be in one of them.

## CLI

The app comes with the CLI. To run it from any terminal, choose **Shifty → Install Command Line
Tool…** (or **Install…** in Settings → General). That links `/usr/local/bin/shifty` to the copy
inside `Shifty.app`, asking for your password if needed, so updates keep it current. Dev builds
install it as `shifty-dev`. To build it on its own, `zig build cli` puts it in `zig-out/bin/shifty`.
The [TUI](#tui) is inside it: `shifty tui` opens it.

```
Usage: shifty [options]

  -s, --start <time>         Clock-in time (default: now)
                             e.g. 9:00, 9am, 21:30, "9:30 PM"
  -l, --length <duration>    Shift length (default: 8h)
                             e.g. 8, 7.5, 7:30, 7h30m
  -b, --break <start> <end>  Add a break; repeatable
                             e.g. -b 12pm 12:30pm
```

```sh
$ shifty -s 9am -b 12pm 12:30pm
Clock Out: 05:30 PM
```

### Tracking time

Commands record shifts, breaks, and time per project in a local database that every Shifty
frontend shares: `~/Library/Application Support/Shifty/shifty.db` on macOS,
`$XDG_DATA_HOME/shifty/shifty.db` elsewhere, or `$SHIFTY_DB` if set.

```
tui                        Open the terminal UI
status                     What's running: shift, break, lunch, timer
in [-s <time>] [-l <len>] [--open]
                           Clock in (default: now, 8h), with the
                           day's scheduled breaks. --open opens
                           the clock link
out [--open]               Clock out
break [--open]             Start or end a break; --open opens the
                           clock link for lunch
break plan <start> <end> [-d <day>] [-n <name>]
                           Plan a one-off break, like the dentist:
                           it goes on that day's shift. Days:
                           today, tomorrow, mon...sun (the next
                           one), or 2026-11-14
break unplan <start> [-d <day>]
                           Drop the one-off break starting then
breaks [<day>] [--last]    The week's breaks by day, lunch marked,
                           and the one-off breaks still to come
sheet [<day>] [--last] [--org <name>]
                           The week's timesheet: shifts, breaks,
                           lunch, and time, with totals. --org
                           shows one organization's
add <start> <end> [<project>[/<workspace>]] [-n <note>] [-d <day>]
                           Record time after the fact
add <start> <end> [<project>[/<workspace>]] -m <title> [-d <day>]
                           Record a meeting: worked time on the
                           project, kept apart and titled
add --shift <start> <end> [-d <day>]
                           Record a shift you forgot to clock
add --break <start> <end> [-d <day>]
                           Add a break to that day's shift
                           Days: today, yesterday, mon...sun (the
                           last one), or 2026-11-09
start [<project>[/<workspace>]] [-n <note>]
                           Track time. With no project, use the
                           project linked to the repo or folder
                           you're in, if any
start [<project>[/<workspace>]] -m <title>
                           Track a meeting until the next start
                           or stop
meetings [<day>] [--last]  The week's meetings, by day
stop                       Stop tracking
log [--week] [--org <name>]
                           Time by project, today or the last 7
                           days, personal time apart
orgs                       List organizations: who the time is for
org add <name> [--auto] [--color <#rrggbb>]
                           Add one. It's on the shift you share
                           with the others, or with --auto it has
                           none: the menu bar tracks its projects
                           from the window you're in, and its time
                           is personal, never worked
org rename <name> <new name>
org tracking <name> <shift|auto>
org color <name> <#rrggbb|none>
org delete <name> [--to <org>]
                           Its projects and their time move to
                           <org> (default: the first on the shift)
projects                   List projects by organization, and
                           their workspaces
project add <name> [--org <name>] [--client <name>] [--color <#rrggbb>]
project move <name> <org>  Move a project, with its time
project rename <name> <new name>
project color <name> <#rrggbb|none>
project delete <name>     Its time stays, unassigned
workspace add <project> <name>
clients                    List clients
client add <name>
link <project>[/<workspace>] [<dir>...]
                           Link the repo or folder you're in (or
                           each <dir>, like ~/code/api-*) to a
                           project: by its Situ ids, else its git
                           remote, else its path. A repo can link
                           to several projects
link --app <bundle id> <project>[/<workspace>]
                           Link a macOS app, for the menu bar's
                           auto-switch
unlink [<project>]         Remove here's link to <project>, or all
                           of here's links
unlink --app <bundle id> [<project>]
                           The same for an app
keyword add <project>[/<workspace>] <word>...
                           A window titled with <word> (a Rex
                           session or tab, say) is <project>'s.
                           Several at once: split them at commas,
                           or one a line in quotes
keyword remove <word>... [--from <project>]
                           Stop matching <word> (commas too), for
                           every project or just <project>
keyword clear <project>    Remove all of <project>'s keywords
keywords                   List keywords and their projects
ticket start <ticket> [<project>[/<workspace>]]
                           Label the work with a ticket, like
                           ABC-123, from now until it's done or
                           another starts. Starts tracking if
                           nothing runs; its prefix's project
                           (or <project>) switches the timer
ticket done [<ticket>]     Complete it (default: the running
                           work's): its label ends now, and Rex
                           won't bring it back
ticket reopen <ticket>     Open a completed ticket again
ticket rename <ticket> <new>
                           Fix a ticket's number; its work reads
                           as <new>. Into a ticket you have, the
                           two become one
ticket forget <ticket>     Take it off the list; its work keeps
                           the label as plain text
ticket add <project>[/<workspace>] <prefix>
                           A Rex tab or session with a ticket
                           like ABC-123 is <project>'s, for
                           prefix ABC. Any ticket number labels
                           the work it's on
ticket remove <prefix> [<project>]
                           Stop matching <prefix>
tickets [--all]            Open tickets (--all: completed too),
                           then ticket prefixes and their projects
focus [<day>] [--last] [--org <name>]
                           The week's focus: each day's time on
                           tickets, switches between tickets or
                           projects, detours (away under 15m and
                           back), meetings that cut in, and the
                           longest stretch; then the week's
                           tickets
hook <fish|zsh|bash|nvim>  Print a prompt hook that tells the menu
                           bar which folder your terminal is in
hook rex                   Print a Lua script for `rex do` that
                           tells the menu bar which Rex tab and
                           session you're on, remote hosts too
here [<dir>] [--pid <pid>]  What the hook runs: record <dir>
                           (default: this one) for the shell <pid>
rex --session <label> [--window <label>] [--server <host>]
                           What the Rex script runs: record the
                           Rex tab and session you're on
```

```sh
$ shifty client add Acme
$ shifty project add web --client Acme
$ shifty workspace add web main
$ shifty in -s 9am
Clocked in at 09:00 AM. Clock out at 05:00 PM.
$ shifty start web/main -n "API review"
Tracking web/main since 10:55 AM.
$ shifty log
Fri Oct 30
  10:55 AM – 12:40 PM   1h 45m  web/main  API review
  12:40 PM –      now   3h 15m  internal

By project
   1h 45m  web  (Acme)
   3h 15m  internal

By client
   1h 45m  Acme
   3h 15m  (no client)

   5h 00m  total
```

`shifty sheet` prints the week as the [timesheet](#timesheet-and-projects) shows it: each day's
shift (worked, past its length, and how lunch went), its breaks and tracked time, then the week's
totals. `shifty sheet mon` shows the week holding that day; `--last`, the week before. `add` without
`-d` puts the time on today, or yesterday if it starts later than now. With the lunch window on,
`status`, `in`, and `break` count lunch in clock out and say where lunch stands. `shifty breaks`
lists the week's breaks the way the Breaks page does, and the one-off breaks still to come.

`shifty goal 20h` sets a [weekly goal](#weekly-goal) (`20`, `20h`, and `37:30` all work), `shifty
goal` shows the week against it, and `shifty goal off` turns it off. With a goal, `status` adds a
line like `This week: 14h 30m of your 20h 00m goal, 5h 30m left; 1h 30m after today's clock out.`,
and `sheet` lists the goal with the week's totals.

`shifty keyword add docs "docs, api-docs, api-documents"` adds three keywords at once, and
`shifty ticket add docs RD` sends Rex sessions and tabs named for RD tickets to docs. `shifty
projects` shows each project's ticket prefix. `shifty ticket start RD-12` labels your work RD-12
(on docs, from its prefix) until `shifty ticket done`. `shifty link docs ~/code/api-*` links every
repo the glob matches.

`shifty focus` shows the week's [focus](#ticket-numbers) by day, like `2h 10m on 3 tickets of 5h
00m · 6 switches · 2 detours · 1 meeting · longest 1h 20m on RD-12`, then each ticket's time this
week. `shifty ticket rename RD-21 RD-12` fixes a typo, and `shifty ticket forget RD-12` takes a
ticket off the list.

Weeks start on Sunday unless the `week_start` setting is an ISO weekday (`1` for Monday). Days you
don't work (the `work_days` setting) are hidden unless they have time on them.

Starting with no project inside a linked repo or folder tracks whatever `shifty link` pointed it
at. A git repo links by its origin remote, so every clone matches; a Situ repo (one with a
`situ.toml`) by its Situ ids.

## TUI

`shifty tui` opens the terminal UI. It's part of the CLI, so installing the command line tool from
the app (or `zig build cli`) gets you both; a dev build's is `shifty-dev tui`.

It opens on your day: the shift and its clock out, a bar of the shift (work done in
green, breaks, the lunch window, time over in yellow), where lunch stands, what you're tracking,
today's entries, and totals by project and client. With a [weekly goal](#weekly-goal), a Week line
shows this week against it and when today's shift meets it. It reads the same database as the CLI and
reloads every second, so a `shifty start` in another terminal shows up right away. Clock out counts
lunch still to come, as the menu bar does.

| Key | Action |
| --- | --- |
| `s` | Start tracking: type to filter projects and workspaces, `↑`/`↓` to choose, `enter` to start. Inside a linked repo or folder, its project comes first |
| `x` | Stop tracking |
| `n` | Add or edit the running entry's note |
| `b` | Start or end a break (or lunch) |
| `i` / `o` | Clock in now / clock out (asks first) |
| `e` | Edit the shift you're on: clock in and length |
| `t` | Open the timesheet; `esc` comes back |
| `l` | Open the clock link. After clocking in or out, or lunch with **Clock out for lunch** on, it's the one that fits |
| `c` | Open the calculator; `esc` comes back |
| `q` / `ctrl+c` | Quit |

### Timesheet

`t` opens the week as the menu bar app's timesheet shows it: a strip of each day's hours, the
week's time worked, tracked, untracked, and on break (and the weekly goal, with one), then each day with its shift, breaks, and
tracked time in the order they started. A shift shows how far it ran past its length and how lunch
went. Today starts open and other days folded. Every change goes straight to the database and can
be undone.

| Key | Action |
| --- | --- |
| `↑`/`↓`, `j`/`k` | Move between days and rows (`g`/`G`: first, last) |
| `tab`/`shift+tab`, `J`/`K` | Next or previous day |
| `←`/`→`, `h`/`l`, `[`/`]` | Previous or next week; `t` this week |
| `space`, `z` | Fold or open the day; `Z` every day |
| `enter`, `e` | Edit the row's times: start and end, or the open shift's clock in and length. `tab` switches fields |
| `a` | Add time on the day (after its last entry, or the hour before now), edit its times, then pick its project |
| `A` | Add a shift you forgot to clock |
| `b` | Add a half-hour break to the day's shift, at the lunch window if lunch is still to come |
| `p` / `n` | Change the time's project or note |
| `x` | Stop the running time, or end the break you're on |
| `d`, `delete` | Delete; a shift goes with its breaks |
| `u` / `U`, `ctrl+r` | Undo / redo |
| `y` | Copy the row |
| `w` | The week's totals by project and client |
| `?` | Every key |

The calculator works out a clock-out time live as you type, starting from the current shift.

| Key | Action |
| --- | --- |
| `tab` / `enter` / `↓` / `ctrl+n` | Next field |
| `shift+tab` / `↑` / `ctrl+p` | Previous field |
| `ctrl+t` | Add a break |
| `ctrl+x` | Remove the focused break |
| `ctrl+c` | Quit |

Invalid fields are outlined in red.
