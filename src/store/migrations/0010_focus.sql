-- Focus: what you mean to work on, as a short note, set by hand and ended
-- by hand. It's separate from the timer: the timer follows where you are,
-- the focus says where you meant to be. A focus can name a project; time
-- on that project counts as on focus, a short hop to another is a detour,
-- and a meeting pauses it.
--
-- A focus ends one of two ways:
--   done      you finished what it was for
--   switched  you moved on to something else before finishing
--
-- At most one is open at a time, like the running entry.

create table focuses (
    id blob primary key not null check (length(id) = 16),
    note text not null,
    -- null: no project; every tracked minute counts as on focus
    project_id blob references projects (id),
    in_ts integer not null,
    out_ts integer,
    outcome text check (outcome in ('done', 'switched')),
    created_ts integer not null,
    updated_ts integer not null,
    deleted_ts integer,
    check (out_ts is null or out_ts >= in_ts),
    check ((out_ts is null) = (outcome is null))
) strict;

create unique index one_open_focus on focuses ((1))
where out_ts is null and deleted_ts is null;

create index focuses_by_time on focuses (in_ts) where deleted_ts is null;
