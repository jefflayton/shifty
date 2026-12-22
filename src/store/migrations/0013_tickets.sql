-- Focus is gone: auto-tracking and ticket labels do its job. Labels a
-- focus filled stay as they read, now like any other label, and the
-- focuses table stays for the history in it (SQLite can't drop a column
-- that references it).
--
-- A ticket number like ABC-123 in the Rex tab or session you're on labels
-- the work it's on. `ticket` says which ticket filled the label: while
-- the note still reads as that ticket, a new ticket can replace it; a
-- label typed by hand has no ticket, or no longer matches it, and is never
-- replaced.

drop index if exists entries_by_focus;
update entries set focus_id = null where focus_id is not null;
delete from settings where key = 'focus_detour_secs';

alter table entries add column ticket text;
