-- Meetings you work through. In a call you only listen to, work on another
-- project runs as a layer over the meeting: the meeting's entry ends there
-- and the work's entry points back at it with meeting_id. Every minute
-- still counts once, for the project you worked on, and the meeting still
-- shows as attended from its start to the call's end. Back in the call, a
-- meeting entry with the same meeting_id picks it up again.
--
--   meeting_id  on work: the meeting it ran during. On a meeting: the
--               first entry of the same call, which this one continues.
--   focus       on a meeting: it needs your attention, so nothing layers
--               over it. A new meeting takes the focus of the last one
--               with its title, so a recurring meeting keeps it.

alter table entries add column meeting_id blob references entries (id);

alter table entries add column focus integer not null default 0 check (focus in (0, 1));

create index entries_by_meeting on entries (meeting_id)
where meeting_id is not null and deleted_ts is null;
