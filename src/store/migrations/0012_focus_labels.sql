-- The focus labels the work it's on. While a focus is set, work on its
-- project (any work, for a focus with no project) takes the focus's note as
-- its own, so the timesheet needs no relabeling. focus_id says which focus
-- filled the label: renaming that focus renames the label, and ending it
-- stops labeling from then on. A label typed by hand has no focus_id, or no
-- longer matches its focus's note, and is never replaced.

alter table entries add column focus_id blob references focuses (id);

create index entries_by_focus on entries (focus_id)
where focus_id is not null and deleted_ts is null;
