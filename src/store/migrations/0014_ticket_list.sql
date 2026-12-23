-- Tickets you're working on, like ABC-123: short-lived, unlike keywords
-- and repos. One typed in the menu bar labels the work from then on; one
-- from the Rex tab or session you're on joins the list when it labels
-- work. Completing a ticket (done_ts) ends its label and keeps Rex from
-- bringing it back; setting it again reopens it.

create table tickets (
    number      text primary key,
    created_ts  integer not null,
    done_ts     integer,
    updated_ts  integer not null
);
create index tickets_by_done on tickets (done_ts) where done_ts is not null;
create index entries_by_ticket on entries (ticket) where ticket is not null;

-- Tickets that already labeled work: open if used in the last week, else
-- done when their last entry ended.
insert or ignore into tickets (number, created_ts, done_ts, updated_ts)
select ticket, min(in_ts),
       case when max(in_ts) >= cast(strftime('%s', 'now') as integer) - 7 * 86400 then null
            else max(coalesce(out_ts, in_ts)) end,
       max(updated_ts)
from entries
where ticket is not null and deleted_ts is null
group by ticket;
