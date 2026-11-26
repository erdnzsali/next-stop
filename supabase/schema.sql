-- Next Stop board.
-- Run this once in the Supabase SQL editor.
-- Then turn on Authentication → Providers → Anonymous sign-ins.

create table if not exists public.stations (
  id text primary key,
  name text not null
);

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  name text not null default '',
  points integer not null default 0 check (points >= 0),
  last_post_at timestamptz
);

create table if not exists public.reports (
  id text primary key,
  station_id text not null references public.stations (id),
  author text not null,
  kind text not null check (kind in (
    'delay', 'cancelled', 'platform', 'crowded', 'disruption',
    'replacement', 'access', 'on-time', 'quiet'
  )),
  line text not null default '',
  delay_min integer check (delay_min is null or (delay_min >= 0 and delay_min <= 400)),
  platform text not null default '',
  body text not null,
  created_at timestamptz not null default now(),
  user_id uuid references public.profiles (id) on delete cascade,
  sample boolean not null default false,
  check (char_length(body) between 12 and 280),
  check (char_length(line) <= 24),
  check (char_length(platform) <= 12)
);

create table if not exists public.unlocks (
  user_id uuid not null references public.profiles (id) on delete cascade,
  station_id text not null references public.stations (id),
  until timestamptz not null,
  primary key (user_id, station_id)
);

create table if not exists public.ledger (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  at timestamptz not null default now(),
  delta integer not null,
  reason text not null,
  detail text not null default ''
);

create table if not exists public.reactions (
  user_id uuid not null references public.profiles (id) on delete cascade,
  report_id text not null references public.reports (id) on delete cascade,
  reaction text not null check (reaction in ('confirm', 'resolve')),
  primary key (user_id, report_id)
);

create index if not exists reports_station_created_idx on public.reports (station_id, created_at desc);
create index if not exists ledger_user_at_idx on public.ledger (user_id, at desc);

alter table public.stations enable row level security;
alter table public.profiles enable row level security;
alter table public.reports enable row level security;
alter table public.unlocks enable row level security;
alter table public.ledger enable row level security;
alter table public.reactions enable row level security;

revoke all on table public.stations from anon, authenticated;
revoke all on table public.profiles from anon, authenticated;
revoke all on table public.reports from anon, authenticated;
revoke all on table public.unlocks from anon, authenticated;
revoke all on table public.ledger from anon, authenticated;
revoke all on table public.reactions from anon, authenticated;

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id) values (new.id) on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.trim_ledger(target uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.ledger
  where user_id = target
    and id not in (
      select id from public.ledger
      where user_id = target
      order by at desc, id desc
      limit 100
    );
end;
$$;

create or replace function public.my_board()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  profile public.profiles%rowtype;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into profile from public.profiles where id = uid;

  return jsonb_build_object(
    'ok', true,
    'name', profile.name,
    'points', profile.points,
    'lastPostAt', case
      when profile.last_post_at is null then 0
      else (extract(epoch from profile.last_post_at) * 1000)::bigint
    end,
    'ledger', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', entry.id::text,
        'at', (extract(epoch from entry.at) * 1000)::bigint,
        'delta', entry.delta,
        'reason', entry.reason,
        'detail', entry.detail
      ) order by entry.at desc, entry.id desc)
      from (
        select * from public.ledger
        where user_id = uid
        order by at desc, id desc
        limit 100
      ) entry
    ), '[]'::jsonb),
    'unlocks', coalesce((
      select jsonb_agg(jsonb_build_object(
        'stationId', unlock.station_id,
        'until', (extract(epoch from unlock.until) * 1000)::bigint
      ))
      from public.unlocks unlock
      where unlock.user_id = uid and unlock.until > now()
    ), '[]'::jsonb),
    'actions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'reportId', reaction.report_id,
        'reaction', reaction.reaction
      ))
      from public.reactions reaction
      where reaction.user_id = uid
    ), '[]'::jsonb),
    'reports', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', report.id,
        'stationId', report.station_id,
        'author', report.author,
        'createdAt', (extract(epoch from report.created_at) * 1000)::bigint,
        'own', report.user_id = uid,
        'sample', report.sample,
        'locked', not revealed.yes,
        'kind', case when revealed.yes then report.kind else null end,
        'line', case when revealed.yes then report.line else '' end,
        'delayMin', case when revealed.yes then report.delay_min else null end,
        'platform', case when revealed.yes then report.platform else '' end,
        'text', case when revealed.yes then report.body else '' end
      ) order by report.created_at desc, report.id)
      from public.reports report
      cross join lateral (
        select coalesce(report.user_id = uid, false) or exists (
          select 1 from public.unlocks unlock
          where unlock.user_id = uid
            and unlock.station_id = report.station_id
            and unlock.until > now()
        ) as yes
      ) revealed
      where report.sample or report.created_at > now() - interval '14 days'
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.post_report(
  p_station_id text,
  p_kind text,
  p_line text,
  p_delay_min text,
  p_platform text,
  p_note text,
  p_author_name text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  profile public.profiles%rowtype;
  clean_name text;
  clean_note text;
  clean_line text;
  clean_platform text;
  delay_value integer;
  earned integer := 8;
  breakdown text[] := array['A report'];
  station_name text;
  new_id text;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into profile from public.profiles where id = uid for update;

  clean_name := regexp_replace(trim(regexp_replace(coalesce(nullif(trim(p_author_name), ''), profile.name), '\s+', ' ', 'g')), '[[:cntrl:]]', '', 'g');
  if char_length(clean_name) < 2 or char_length(clean_name) > 24 then
    return jsonb_build_object('ok', false, 'error', 'Use a name between 2 and 24 characters.');
  end if;

  select stations.name into station_name from public.stations where stations.id = p_station_id;
  if station_name is null then
    return jsonb_build_object('ok', false, 'error', 'Choose a station.');
  end if;

  if p_kind not in (
    'delay', 'cancelled', 'platform', 'crowded', 'disruption',
    'replacement', 'access', 'on-time', 'quiet'
  ) then
    return jsonb_build_object('ok', false, 'error', 'Choose what you saw.');
  end if;

  clean_note := trim(coalesce(p_note, ''));
  if char_length(clean_note) < 12 then
    return jsonb_build_object('ok', false, 'error', 'Add a note of at least 12 characters.');
  end if;
  if char_length(clean_note) > 280 then
    return jsonb_build_object('ok', false, 'error', 'Keep the note under 280 characters.');
  end if;

  clean_line := trim(coalesce(p_line, ''));
  if char_length(clean_line) > 24 then
    return jsonb_build_object('ok', false, 'error', 'Keep the line name short.');
  end if;

  clean_platform := trim(coalesce(p_platform, ''));
  if char_length(clean_platform) > 12 then
    return jsonb_build_object('ok', false, 'error', 'Keep the platform short.');
  end if;

  if p_delay_min is not null and btrim(p_delay_min) <> '' then
    if p_delay_min !~ '^[0-9]+$' or p_delay_min::integer > 400 then
      return jsonb_build_object('ok', false, 'error', 'Delay minutes should be a whole number from 0 to 400.');
    end if;
    delay_value := p_delay_min::integer;
  end if;

  if profile.last_post_at is not null and profile.last_post_at > now() - interval '15 seconds' then
    return jsonb_build_object('ok', false, 'error', 'Wait a few seconds before the next report.');
  end if;

  if char_length(clean_line) >= 2 then
    earned := earned + 2;
    breakdown := breakdown || 'Line named';
  end if;
  if delay_value is not null or char_length(clean_platform) > 0 then
    earned := earned + 2;
    breakdown := breakdown || 'Delay or platform';
  end if;
  if earned > 12 then
    earned := 12;
  end if;

  new_id := gen_random_uuid()::text;
  insert into public.reports (id, station_id, author, kind, line, delay_min, platform, body, user_id, sample)
  values (new_id, p_station_id, clean_name, p_kind, clean_line, delay_value, clean_platform, clean_note, uid, false);

  update public.profiles
  set name = clean_name,
      points = points + earned,
      last_post_at = now()
  where id = uid;

  insert into public.ledger (user_id, delta, reason, detail)
  values (uid, earned, 'Reported at ' || station_name, array_to_string(breakdown, ' · '));
  perform public.trim_ledger(uid);

  return jsonb_build_object('ok', true, 'earned', earned, 'board', public.my_board());
end;
$$;

create or replace function public.unlock_station(p_station_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  profile public.profiles%rowtype;
  station_name text;
  open_until timestamptz;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into profile from public.profiles where id = uid for update;
  select stations.name into station_name from public.stations where stations.id = p_station_id;
  if station_name is null then
    return jsonb_build_object('ok', false, 'error', 'Unknown station.');
  end if;

  if exists (
    select 1 from public.unlocks
    where user_id = uid and station_id = p_station_id and until > now()
  ) then
    return jsonb_build_object('ok', false, 'error', 'This station is already open.');
  end if;

  if profile.points < 8 then
    return jsonb_build_object('ok', false, 'error', 'You need ' || (8 - profile.points) || ' more points.');
  end if;

  open_until := now() + interval '6 hours';
  insert into public.unlocks (user_id, station_id, until)
  values (uid, p_station_id, open_until)
  on conflict (user_id, station_id) do update set until = excluded.until;

  update public.profiles set points = points - 8 where id = uid;
  insert into public.ledger (user_id, delta, reason, detail)
  values (uid, -8, 'Opened ' || station_name, '6 hours of reports');
  perform public.trim_ledger(uid);

  return jsonb_build_object('ok', true, 'board', public.my_board());
end;
$$;

create or replace function public.react_to_report(p_report_id text, p_reaction text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  report public.reports%rowtype;
  station_name text;
  earned integer;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  if p_reaction not in ('confirm', 'resolve') then
    return jsonb_build_object('ok', false, 'error', 'Unknown response.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  perform 1 from public.profiles where id = uid for update;

  select * into report from public.reports where id = p_report_id;
  if not found or report.user_id = uid then
    return jsonb_build_object('ok', false, 'error', 'You can only respond to someone else''s report.');
  end if;
  if exists (select 1 from public.reactions where user_id = uid and report_id = p_report_id) then
    return jsonb_build_object('ok', false, 'error', 'You already responded to this report.');
  end if;
  if not exists (
    select 1 from public.unlocks
    where user_id = uid and station_id = report.station_id and until > now()
  ) then
    return jsonb_build_object('ok', false, 'error', 'Open this station before responding.');
  end if;

  select stations.name into station_name from public.stations where stations.id = report.station_id;
  earned := case when p_reaction = 'confirm' then 2 else 1 end;
  insert into public.reactions (user_id, report_id, reaction) values (uid, p_report_id, p_reaction);
  update public.profiles set points = points + earned where id = uid;
  insert into public.ledger (user_id, delta, reason, detail)
  values (
    uid,
    earned,
    case
      when p_reaction = 'confirm' then 'Confirmed a report at ' || coalesce(station_name, 'a station')
      else 'Marked a report resolved at ' || coalesce(station_name, 'a station')
    end,
    ''
  );
  perform public.trim_ledger(uid);

  return jsonb_build_object('ok', true, 'earned', earned, 'board', public.my_board());
end;
$$;

create or replace function public.save_name(p_author_name text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  clean_name text;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  perform 1 from public.profiles where id = uid for update;
  clean_name := regexp_replace(trim(regexp_replace(coalesce(p_author_name, ''), '\s+', ' ', 'g')), '[[:cntrl:]]', '', 'g');
  if char_length(clean_name) < 2 or char_length(clean_name) > 24 then
    return jsonb_build_object('ok', false, 'error', 'Use a name between 2 and 24 characters.');
  end if;
  update public.profiles set name = clean_name where id = uid;
  return jsonb_build_object('ok', true, 'board', public.my_board());
end;
$$;

create or replace function public.reset_account()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  perform 1 from public.profiles where id = uid for update;
  delete from public.reports where user_id = uid;
  delete from public.reactions where user_id = uid;
  delete from public.unlocks where user_id = uid;
  delete from public.ledger where user_id = uid;
  update public.profiles set name = '', points = 0, last_post_at = null where id = uid;
  return jsonb_build_object('ok', true, 'board', public.my_board());
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;
revoke all on function public.trim_ledger(uuid) from public, anon, authenticated;
revoke all on function public.my_board() from public, anon, authenticated;
revoke all on function public.post_report(text, text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.unlock_station(text) from public, anon, authenticated;
revoke all on function public.react_to_report(text, text) from public, anon, authenticated;
revoke all on function public.save_name(text) from public, anon, authenticated;
revoke all on function public.reset_account() from public, anon, authenticated;

grant execute on function public.my_board() to authenticated;
grant execute on function public.post_report(text, text, text, text, text, text, text) to authenticated;
grant execute on function public.unlock_station(text) to authenticated;
grant execute on function public.react_to_report(text, text) to authenticated;
grant execute on function public.save_name(text) to authenticated;
grant execute on function public.reset_account() to authenticated;

insert into public.stations (id, name) values
  ('berlin-hbf', 'Berlin Hbf'),
  ('berlin-ost', 'Berlin Ostbahnhof'),
  ('berlin-suedkreuz', 'Berlin Südkreuz'),
  ('berlin-alex', 'Berlin Alexanderplatz'),
  ('berlin-zoo', 'Berlin Zoologischer Garten'),
  ('hamburg-hbf', 'Hamburg Hbf'),
  ('hamburg-altona', 'Hamburg-Altona'),
  ('muenchen-hbf', 'München Hbf'),
  ('muenchen-ost', 'München Ost'),
  ('koeln-hbf', 'Köln Hbf'),
  ('koeln-deutz', 'Köln Messe/Deutz'),
  ('frankfurt-hbf', 'Frankfurt (Main) Hbf'),
  ('frankfurt-flughafen', 'Frankfurt Flughafen'),
  ('stuttgart-hbf', 'Stuttgart Hbf'),
  ('duesseldorf-hbf', 'Düsseldorf Hbf'),
  ('leipzig-hbf', 'Leipzig Hbf'),
  ('dresden-hbf', 'Dresden Hbf'),
  ('hannover-hbf', 'Hannover Hbf'),
  ('nuernberg-hbf', 'Nürnberg Hbf'),
  ('bremen-hbf', 'Bremen Hbf'),
  ('essen-hbf', 'Essen Hbf'),
  ('dortmund-hbf', 'Dortmund Hbf'),
  ('mannheim-hbf', 'Mannheim Hbf'),
  ('freiburg-hbf', 'Freiburg Hbf'),
  ('erfurt-hbf', 'Erfurt Hbf'),
  ('mainz-hbf', 'Mainz Hbf'),
  ('augsburg-hbf', 'Augsburg Hbf'),
  ('aachen-hbf', 'Aachen Hbf'),
  ('potsdam-hbf', 'Potsdam Hbf'),
  ('rostock-hbf', 'Rostock Hbf')
on conflict (id) do update set name = excluded.name;

insert into public.reports (
  id, station_id, author, kind, line, delay_min, platform, body, created_at, user_id, sample
) values
  ('seed-berlin-hbf-1', 'berlin-hbf', 'Lina K.', 'delay', 'ICE 573', 25, '13', 'Board still says +10. Conductor announced we are waiting for a late inbound set.', now() - interval '8 minutes', null, true),
  ('seed-berlin-hbf-2', 'berlin-hbf', 'Jonas M.', 'disruption', '', null, '', 'Police on the Stadtbahn. S3, S5, S7 and S9 are using the lower level only.', now() - interval '42 minutes', null, true),
  ('seed-berlin-hbf-3', 'berlin-hbf', 'Mara T.', 'access', '', null, '11', 'The lift from Europaplatz to the upper tracks is taped off.', now() - interval '140 minutes', null, true),
  ('seed-berlin-ost-1', 'berlin-ost', 'Aylin S.', 'crowded', 'S3', null, '', 'Festival crowd on the eastbound platform. The last two doors were easier.', now() - interval '22 minutes', null, true),
  ('seed-berlin-suedkreuz-1', 'berlin-suedkreuz', 'Erik B.', 'delay', 'ICE 703', 9, '4', 'Still a workable connection to the Ringbahn if you walk.', now() - interval '18 minutes', null, true),
  ('seed-berlin-alex-1', 'berlin-alex', 'Fatima R.', 'crowded', 'S5', null, '', 'The S-Bahn platforms are packed. The next S5 is holding just outside the hall.', now() - interval '15 minutes', null, true),
  ('seed-berlin-zoo-1', 'berlin-zoo', 'Leon H.', 'delay', 'RE7', 8, '', 'RE7 toward Wannsee is late. The S-Bahn side is running on time.', now() - interval '55 minutes', null, true),
  ('seed-hamburg-hbf-1', 'hamburg-hbf', 'Sofia P.', 'crowded', 'RE1', null, '12', 'First two coaches are packed. Doors at the north end were easier.', now() - interval '11 minutes', null, true),
  ('seed-hamburg-hbf-2', 'hamburg-hbf', 'Noah W.', 'delay', 'ICE 76', 40, '', 'Held south of the station. No new track on the board yet.', now() - interval '36 minutes', null, true),
  ('seed-hamburg-altona-1', 'hamburg-altona', 'Emre D.', 'on-time', 'IC 2066', null, '7', 'Boarding started on time, with seats in coach 8.', now() - interval '210 minutes', null, true),
  ('seed-muenchen-hbf-1', 'muenchen-hbf', 'Lina K.', 'platform', 'RJ 87', null, '12', 'Railjet to Venezia moved from Gleis 20 to Gleis 12.', now() - interval '14 minutes', null, true),
  ('seed-muenchen-hbf-2', 'muenchen-hbf', 'Jonas M.', 'replacement', 'S8', null, '', 'S8 toward the airport is not running. Staff are sending people to the rail replacement on Arnulfstrasse.', now() - interval '48 minutes', null, true),
  ('seed-muenchen-ost-1', 'muenchen-ost', 'Mara T.', 'on-time', 'RB 58', null, '6', 'RB to Mühldorf is sitting on time with room for bikes.', now() - interval '96 minutes', null, true),
  ('seed-koeln-hbf-1', 'koeln-hbf', 'Aylin S.', 'cancelled', 'RE5', null, '', 'RE5 to Emmerich was dropped. The next one shown is almost an hour out.', now() - interval '27 minutes', null, true),
  ('seed-koeln-hbf-2', 'koeln-hbf', 'Erik B.', 'crowded', 'S11', null, '6', 'Platform 6 is shoulder to shoulder for the S11.', now() - interval '72 minutes', null, true),
  ('seed-koeln-deutz-1', 'koeln-deutz', 'Fatima R.', 'crowded', 'S6', null, '11', 'A hall exit just emptied onto Gleis 11.', now() - interval '33 minutes', null, true),
  ('seed-frankfurt-hbf-1', 'frankfurt-hbf', 'Leon H.', 'delay', 'ICE 579', 12, '10', 'ICE toward München is posted at +12 and the doors are still closed.', now() - interval '12 minutes', null, true),
  ('seed-frankfurt-hbf-2', 'frankfurt-hbf', 'Sofia P.', 'disruption', '', null, '', 'Staff are sending people out of the B-level tunnel and up through the main hall.', now() - interval '64 minutes', null, true),
  ('seed-frankfurt-flughafen-1', 'frankfurt-flughafen', 'Noah W.', 'on-time', 'ICE 872', null, '4', 'The train is on time. The slow part is the airport queue, not the platform.', now() - interval '44 minutes', null, true),
  ('seed-stuttgart-hbf-1', 'stuttgart-hbf', 'Emre D.', 'delay', 'S1', 8, '', 'Construction between Stadtmitte and the station. The connection to the IC is tight.', now() - interval '19 minutes', null, true),
  ('seed-duesseldorf-hbf-1', 'duesseldorf-hbf', 'Lina K.', 'crowded', 'RE1', null, '16', 'Trade fair day. Letting the first train go was the only way to board.', now() - interval '26 minutes', null, true),
  ('seed-leipzig-hbf-1', 'leipzig-hbf', 'Jonas M.', 'quiet', 'IC 2035', null, '13', 'Plenty of seats in coach 7 toward Dresden.', now() - interval '110 minutes', null, true),
  ('seed-dresden-hbf-1', 'dresden-hbf', 'Mara T.', 'access', '', null, '', 'Escalator to Gleis 3 runs downward only. The lift by the Reisezentrum works.', now() - interval '75 minutes', null, true),
  ('seed-hannover-hbf-1', 'hannover-hbf', 'Aylin S.', 'disruption', '', null, '', 'Signal fault toward Göttingen. Southbound ICE trains are about 20 minutes late.', now() - interval '31 minutes', null, true),
  ('seed-nuernberg-hbf-1', 'nuernberg-hbf', 'Erik B.', 'delay', 'ICE 821', 15, '', 'ICE south is holding outside the station. The board still shows the old track.', now() - interval '95 minutes', null, true),
  ('seed-bremen-hbf-1', 'bremen-hbf', 'Fatima R.', 'delay', 'RE8', 15, '7', 'RE8 is late and the board has not changed the track.', now() - interval '52 minutes', null, true),
  ('seed-essen-hbf-1', 'essen-hbf', 'Leon H.', 'crowded', 'S1', null, '', 'S1 to Dortmund is full by the stairs. Walk to the south end.', now() - interval '41 minutes', null, true),
  ('seed-dortmund-hbf-1', 'dortmund-hbf', 'Sofia P.', 'cancelled', 'ICE 616', null, '16', 'ICE 616 disappeared from the board. Staff pointed people to the IC on Gleis 16.', now() - interval '17 minutes', null, true),
  ('seed-mannheim-hbf-1', 'mannheim-hbf', 'Noah W.', 'platform', 'ICE 511', null, '8', 'ICE 511 moved from Gleis 3 to Gleis 8.', now() - interval '23 minutes', null, true),
  ('seed-freiburg-hbf-1', 'freiburg-hbf', 'Emre D.', 'on-time', 'RE7', null, '1', 'RE toward Basel is on time. Bikes are at the front.', now() - interval '130 minutes', null, true),
  ('seed-erfurt-hbf-1', 'erfurt-hbf', 'Lina K.', 'delay', 'ICE 1503', 22, '', 'Waiting on a connection from Frankfurt. No platform change.', now() - interval '28 minutes', null, true),
  ('seed-mainz-hbf-1', 'mainz-hbf', 'Jonas M.', 'disruption', 'S8', null, '', 'S8 is ending here instead of Wiesbaden. The next through train is posted at 11 minutes.', now() - interval '60 minutes', null, true),
  ('seed-augsburg-hbf-1', 'augsburg-hbf', 'Mara T.', 'quiet', 'RB 67', null, '', 'Room for luggage and empty seats in the middle coach.', now() - interval '180 minutes', null, true),
  ('seed-aachen-hbf-1', 'aachen-hbf', 'Aylin S.', 'delay', 'ICE 14', 30, '', 'Passport check on the platform is slowing boarding toward Brussels.', now() - interval '9 minutes', null, true),
  ('seed-potsdam-hbf-1', 'potsdam-hbf', 'Erik B.', 'cancelled', 'RE1', null, '', 'RE1 was cancelled. Staff are sending people out the south entrance.', now() - interval '48 minutes', null, true),
  ('seed-rostock-hbf-1', 'rostock-hbf', 'Fatima R.', 'on-time', 'IC 2176', null, '2', 'IC to Berlin is on Gleis 2 and boarding on time.', now() - interval '240 minutes', null, true)
on conflict (id) do nothing;
