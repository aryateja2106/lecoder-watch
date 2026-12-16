#!/bin/sh
# usage-report.sh — the owner's view of the anonymous heartbeats: active installs per week, how many came back, versions, which features are used and what fails. Read-only; needs the Supabase login of the project owner.
#
#   sh scripts/usage-report.sh
set -eu
REF=zmisjteztezaqfflwbgf
command -v supabase >/dev/null 2>&1 || { echo "usage-report: needs the supabase CLI, signed in"; exit 1; }
# Anyone can insert a row with the public key, so nothing here trusts its shape: each install's
# newest counters, numbers only, and the queries below drop impossible values.
COUNTERS="with latest as materialized (
  select distinct on (install_id) install_id, case when jsonb_typeof(counters) = 'object' then counters else '{}'::jsonb end as counters
  from public.telemetry_events where ts > now() - interval '7 days' order by install_id, ts desc),
numbers as materialized (
  select install_id, key, case when jsonb_typeof(value) = 'number' then (value #>> '{}')::numeric end as n
  from latest, jsonb_each(counters))"
q() { echo; echo "== $1"; supabase db query --remote="$REF" --read-only "$2"; }

q "Active installs per week, and how many were also active the week before" "
with w as (select distinct install_id, date_trunc('week', ts)::date as week from public.telemetry_events)
select a.week, count(*) as active, count(b.install_id) as returning
from w a left join w b on b.install_id = a.install_id and b.week = a.week - 7
group by 1 order by 1 desc limit 12"

q "Versions and platforms, last 7 days" "
select daemon_version, platform, count(distinct install_id) as installs
from public.telemetry_events where ts > now() - interval '7 days' group by 1, 2 order by 3 desc"

q "Features: installs using each in the last 7 days, and average days used" "
$COUNTERS
select replace(key, 'days_7d_', '') as feature, count(*) as installs, round(avg(n), 1) as days_of_7
from numbers where key like 'days\_7d\_%' and n between 1 and 7 group by 1 order by 2 desc, 3 desc"

q "Failed app actions, last 7 days" "
$COUNTERS
select count(*) as installs_with_failures, coalesce(sum(n), 0) as failures
from numbers where key = 'failed_7d' and n between 1 and 100000"
