-- Next Stop board.
-- Run this whole file in the Supabase SQL editor. It is safe to run again:
-- it reloads the station list, retargets sample reports, adds report photos,
-- and keeps reading free. Points buy a discount. A misleading vote can take points away.
-- Sign-in is email and password. Leave Authentication → Providers → Email on,
-- and turn Confirm email off, or a new account cannot enter the board.
-- The first account becomes the admin. Later accounts are users and start with 30 points.

create table if not exists public.stations (
  id text primary key,
  name text not null,
  city text not null default '',
  code text not null default '',
  latitude double precision,
  longitude double precision,
  weight double precision not null default 0
);

alter table public.stations add column if not exists city text not null default '';
alter table public.stations add column if not exists code text not null default '';
alter table public.stations add column if not exists latitude double precision;
alter table public.stations add column if not exists longitude double precision;
alter table public.stations add column if not exists weight double precision not null default 0;

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  name text not null default '',
  username text not null default '',
  email text not null default '',
  role text not null default 'user',
  points integer not null default 30 check (points >= 0),
  last_post_at timestamptz
);

alter table public.profiles add column if not exists username text not null default '';
alter table public.profiles add column if not exists email text not null default '';
alter table public.profiles add column if not exists role text not null default 'user';
alter table public.profiles alter column points set default 30;
alter table public.profiles add column if not exists standing integer not null default 0;
alter table public.profiles drop constraint if exists profiles_standing_check;
alter table public.profiles add constraint profiles_standing_check check (standing >= 0);
update public.profiles
set standing = greatest(0, points - 30)
where standing = 0 and points > 30;
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('user', 'admin'));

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
  reaction text not null check (reaction in ('confirm', 'resolve', 'useful', 'misleading')),
  primary key (user_id, report_id)
);

do $$
declare
  cons record;
begin
  for cons in
    select con.conname
    from pg_constraint con
    join pg_class rel on rel.oid = con.conrelid
    join pg_namespace nsp on nsp.oid = rel.relnamespace
    where nsp.nspname = 'public'
      and rel.relname = 'reactions'
      and con.contype = 'c'
      and pg_get_constraintdef(con.oid) ilike '%reaction%'
  loop
    execute format('alter table public.reactions drop constraint %I', cons.conname);
  end loop;
end $$;

alter table public.reactions
  add constraint reactions_reaction_check
  check (reaction in ('confirm', 'resolve', 'useful', 'misleading'));

alter table public.reports add column if not exists photo_count integer not null default 0;
alter table public.reports drop constraint if exists reports_photo_count_range;
alter table public.reports add constraint reports_photo_count_range check (photo_count between 0 and 4);

create index if not exists reports_station_created_idx on public.reports (station_id, created_at desc);
create index if not exists ledger_user_at_idx on public.ledger (user_id, at desc);
create unique index if not exists profiles_username_lower_idx
  on public.profiles (lower(username))
  where username <> '';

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
declare
  handle text := lower(trim(coalesce(new.raw_user_meta_data->>'username', '')));
  chosen text;
begin
  perform pg_advisory_xact_lock(840021);
  if handle !~ '^[a-z0-9_]{3,20}$' or exists (
    select 1 from public.profiles
    where username <> '' and lower(username) = handle
  ) then
    handle := '';
  end if;

  if exists (select 1 from public.profiles where role = 'admin') then
    chosen := 'user';
  else
    chosen := 'admin';
  end if;

  insert into public.profiles (id, name, username, email, role, points)
  values (new.id, handle, handle, coalesce(new.email, ''), chosen, 30)
  on conflict (id) do update
    set email = coalesce(excluded.email, public.profiles.email)
    where public.profiles.email = '';

  insert into public.ledger (user_id, delta, reason, detail)
  select new.id, 30, 'Starting points', 'New account'
  where not exists (select 1 from public.ledger where user_id = new.id);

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
  candidate text;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into profile from public.profiles where id = uid;

  update public.profiles as profile_row
  set email = coalesce(auth_user.email, profile_row.email)
  from auth.users as auth_user
  where profile_row.id = uid
    and auth_user.id = uid
    and profile_row.email is distinct from coalesce(auth_user.email, '');

  if not exists (select 1 from public.profiles where role = 'admin') then
    perform pg_advisory_xact_lock(840021);
    if not exists (select 1 from public.profiles where role = 'admin') then
      update public.profiles set role = 'admin' where id = uid;
    end if;
  end if;

  if profile.username = '' then
    select lower(trim(coalesce(raw_user_meta_data->>'username', '')))
      into candidate
    from auth.users
    where id = uid;
    if candidate ~ '^[a-z0-9_]{3,20}$' and not exists (
      select 1 from public.profiles
      where id <> uid and username <> '' and lower(username) = candidate
    ) then
      update public.profiles
      set username = candidate, name = candidate
      where id = uid and username = '';
    end if;
  end if;

  if not exists (select 1 from public.ledger where user_id = uid) then
    perform pg_advisory_xact_lock(840022, hashtext(uid::text));
    if not exists (select 1 from public.ledger where user_id = uid) then
      if (select points from public.profiles where id = uid) < 30 then
        update public.profiles set points = 30 where id = uid;
      end if;
      insert into public.ledger (user_id, delta, reason, detail)
      values (uid, 30, 'Starting points', 'New account');
    end if;
  end if;

  select * into profile from public.profiles where id = uid;

  return jsonb_build_object(
    'ok', true,
    'name', case when profile.username <> '' then profile.username else profile.name end,
    'email', profile.email,
    'role', profile.role,
    'points', profile.points,
    'standing', profile.standing,
    'vouchers', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', redemption.id::text,
        'offerId', redemption.offer_id,
        'code', redemption.code,
        'points', redemption.points,
        'at', (extract(epoch from redemption.created_at) * 1000)::bigint
      ) order by redemption.created_at desc)
      from (
        select * from public.redemptions
        where user_id = uid
        order by created_at desc
        limit 40
      ) redemption
    ), '[]'::jsonb),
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
        'usefulCount', (
          select count(*)::int from public.reactions reaction_count
          where reaction_count.report_id = report.id and reaction_count.reaction = 'useful'
        ),
        'misleadingCount', (
          select count(*)::int from public.reactions reaction_count
          where reaction_count.report_id = report.id and reaction_count.reaction = 'misleading'
        ),
        'locked', false,
        'kind', case when revealed.yes then report.kind else null end,
        'line', case when revealed.yes then report.line else '' end,
        'delayMin', case when revealed.yes then report.delay_min else null end,
        'platform', case when revealed.yes then report.platform else '' end,
        'text', case when revealed.yes then report.body else '' end,
        'photoCount', report.photo_count,
        'photos', case
          when revealed.yes and report.photo_count > 0 and report.user_id is not null then (
            select coalesce(jsonb_agg(
              report.user_id::text || '/' || report.id || '/' || (idx - 1)::text || '.jpg'
              order by idx
            ), '[]'::jsonb)
            from generate_series(1, report.photo_count) as idx
          )
          else '[]'::jsonb
        end
      ) order by report.created_at desc, report.id)
      from public.reports report
      cross join lateral (
        select true as yes
      ) revealed
      where report.sample or report.created_at > now() - interval '14 days'
    ), '[]'::jsonb)
  );
end;
$$;

drop function if exists public.post_report(text, text, text, text, text, text, text);
drop function if exists public.post_report(text, text, text, text, text, text, text, text, text);

create or replace function public.post_report(
  p_station_id text,
  p_kind text,
  p_line text,
  p_delay_min text,
  p_platform text,
  p_note text,
  p_author_name text,
  p_report_id text default '',
  p_photo_count text default '0'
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
  photo_total integer := 0;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into profile from public.profiles where id = uid for update;

  -- The author is the account username. p_author_name is ignored.
  clean_name := lower(trim(coalesce(profile.username, '')));
  if clean_name !~ '^[a-z0-9_]{3,20}$' then
    return jsonb_build_object('ok', false, 'error', 'Choose a username before you post.');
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

  if p_photo_count is not null and btrim(p_photo_count) <> '' and btrim(p_photo_count) <> '0' then
    if p_photo_count !~ '^[1-4]$' then
      return jsonb_build_object('ok', false, 'error', 'Add up to 4 photos.');
    end if;
    photo_total := p_photo_count::integer;
  end if;

  if photo_total > 0 then
    if coalesce(p_report_id, '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      return jsonb_build_object('ok', false, 'error', 'Upload the photos again.');
    end if;
    new_id := lower(p_report_id);
    if exists (select 1 from public.reports where id = new_id) then
      return jsonb_build_object('ok', false, 'error', 'Upload the photos again.');
    end if;
    if exists (
      select 1
      from generate_series(0, photo_total - 1) as idx
      where not exists (
        select 1 from storage.objects object
        where object.bucket_id = 'report-photos'
          and object.name = uid::text || '/' || new_id || '/' || idx::text || '.jpg'
      )
    ) then
      return jsonb_build_object('ok', false, 'error', 'Upload the photos again.');
    end if;
  else
    new_id := gen_random_uuid()::text;
  end if;

  insert into public.reports (id, station_id, author, kind, line, delay_min, platform, body, user_id, sample, photo_count)
  values (new_id, p_station_id, clean_name, p_kind, clean_line, delay_value, clean_platform, clean_note, uid, false, photo_total);

  update public.profiles
  set points = points + earned,
      standing = standing + earned,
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
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  return jsonb_build_object('ok', false, 'error', 'Stations stay open. Spend points on a discount.');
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
  useful_so_far integer := 0;
  misleading_so_far integer := 0;
  author_delta integer := 0;
  voter_delta integer := 0;
  author_points integer;
  author_standing integer;
  voter_points integer;
  applied_author integer := 0;
  applied_voter integer := 0;
  first_id uuid;
  second_id uuid;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  if p_reaction not in ('useful', 'misleading') then
    return jsonb_build_object('ok', false, 'error', 'Unknown response.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into report from public.reports where id = p_report_id for update;
  if not found or report.user_id = uid then
    return jsonb_build_object('ok', false, 'error', 'You can only respond to someone else''s report.');
  end if;
  if exists (select 1 from public.reactions where user_id = uid and report_id = p_report_id) then
    return jsonb_build_object('ok', false, 'error', 'You already responded to this report.');
  end if;

  select stations.name into station_name from public.stations where stations.id = report.station_id;

  if report.sample or report.user_id is null then
    insert into public.reactions (user_id, report_id, reaction) values (uid, p_report_id, p_reaction);
    return jsonb_build_object('ok', true, 'earned', 0, 'board', public.my_board());
  end if;

  if report.user_id < uid then
    first_id := report.user_id;
    second_id := uid;
  else
    first_id := uid;
    second_id := report.user_id;
  end if;
  perform 1 from public.profiles where id = first_id for update;
  perform 1 from public.profiles where id = second_id for update;

  select count(*) into useful_so_far
  from public.reactions where report_id = p_report_id and reaction = 'useful';
  select count(*) into misleading_so_far
  from public.reactions where report_id = p_report_id and reaction = 'misleading';

  insert into public.reactions (user_id, report_id, reaction) values (uid, p_report_id, p_reaction);

  if p_reaction = 'useful' then
    voter_delta := 1;
    if useful_so_far < 10 then
      author_delta := 1;
    end if;
  elsif misleading_so_far < 10 then
    author_delta := -2;
  end if;

  if voter_delta <> 0 then
    select points into voter_points from public.profiles where id = uid;
    applied_voter := greatest(0, voter_points + voter_delta) - voter_points;
    update public.profiles
    set points = greatest(0, points + voter_delta),
        standing = greatest(0, standing + voter_delta)
    where id = uid;
    if applied_voter <> 0 then
      insert into public.ledger (user_id, delta, reason, detail)
      values (uid, applied_voter, 'Useful vote', coalesce(station_name, ''));
      perform public.trim_ledger(uid);
    end if;
  end if;

  if author_delta <> 0 then
    select points, standing into author_points, author_standing
    from public.profiles where id = report.user_id;
    applied_author := greatest(0, author_points + author_delta) - author_points;
    update public.profiles
    set points = greatest(0, points + author_delta),
        standing = greatest(0, standing + author_delta)
    where id = report.user_id;
    if applied_author <> 0 or greatest(0, author_standing + author_delta) <> author_standing then
      insert into public.ledger (user_id, delta, reason, detail)
      values (
        report.user_id,
        applied_author,
        case
          when p_reaction = 'useful' then 'A useful vote on your report'
          else 'A misleading vote on your report'
        end,
        coalesce(station_name, '')
      );
      perform public.trim_ledger(report.user_id);
    end if;
  end if;

  return jsonb_build_object('ok', true, 'earned', applied_voter, 'board', public.my_board());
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
  handle text := lower(trim(coalesce(p_author_name, '')));
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  perform 1 from public.profiles where id = uid for update;
  if handle !~ '^[a-z0-9_]{3,20}$' then
    return jsonb_build_object('ok', false, 'error', 'Use 3 to 20 letters, numbers, or underscores.');
  end if;
  if exists (
    select 1 from public.profiles
    where id <> uid and username <> '' and lower(username) = handle
  ) then
    return jsonb_build_object('ok', false, 'error', 'That username is taken.');
  end if;
  update public.profiles set username = handle, name = handle where id = uid;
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
  delete from storage.objects
  where bucket_id = 'report-photos'
    and name like uid::text || '/%';
  delete from public.reactions where user_id = uid;
  delete from public.unlocks where user_id = uid;
  delete from public.threads where author_id = uid;
  delete from public.thread_posts where user_id = uid;
  delete from public.thread_members where user_id = uid;
  delete from public.threads as thread
  where thread.scope = 'direct'
    and (select count(*) from public.thread_members member where member.thread_id = thread.id) < 2;
  delete from public.redemptions where user_id = uid;
  delete from public.ledger where user_id = uid;
  update public.profiles set points = 30, standing = 0, last_post_at = null where id = uid;
  insert into public.ledger (user_id, delta, reason, detail)
  values (uid, 30, 'Starting points', 'New account');
  return jsonb_build_object('ok', true, 'board', public.my_board());
end;
$$;

create or replace function public.account_rows()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', p.id,
        'username', p.username,
        'email', p.email,
        'role', p.role,
        'points', p.points,
        'standing', p.standing
      )
      order by case when p.role = 'admin' then 0 else 1 end, p.username, p.email
    ),
    '[]'::jsonb
  )
  from public.profiles p;
$$;

create or replace function public.list_accounts()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null or not exists (
    select 1 from public.profiles where id = uid and role = 'admin'
  ) then
    return jsonb_build_object('ok', false, 'error', 'Admins only.');
  end if;
  return jsonb_build_object('ok', true, 'accounts', public.account_rows());
end;
$$;

create or replace function public.set_account_role(p_user_id text, p_role text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  target uuid;
begin
  if uid is null or not exists (
    select 1 from public.profiles where id = uid and role = 'admin'
  ) then
    return jsonb_build_object('ok', false, 'error', 'Admins only.');
  end if;
  if p_role not in ('user', 'admin') then
    return jsonb_build_object('ok', false, 'error', 'Unknown role.');
  end if;
  begin
    target := p_user_id::uuid;
  exception when invalid_text_representation then
    return jsonb_build_object('ok', false, 'error', 'Unknown account.');
  end;
  if not exists (select 1 from public.profiles where id = target) then
    return jsonb_build_object('ok', false, 'error', 'Unknown account.');
  end if;
  if p_role = 'user'
    and exists (select 1 from public.profiles where id = target and role = 'admin')
    and (select count(*) from public.profiles where role = 'admin') <= 1
  then
    return jsonb_build_object('ok', false, 'error', 'Keep at least one admin.');
  end if;
  update public.profiles set role = p_role where id = target;
  return jsonb_build_object(
    'ok', true,
    'accounts', public.account_rows(),
    'board', public.my_board()
  );
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;
revoke all on function public.trim_ledger(uuid) from public, anon, authenticated;
revoke all on function public.my_board() from public, anon, authenticated;
revoke all on function public.post_report(text, text, text, text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.unlock_station(text) from public, anon, authenticated;
revoke all on function public.react_to_report(text, text) from public, anon, authenticated;
revoke all on function public.save_name(text) from public, anon, authenticated;
revoke all on function public.reset_account() from public, anon, authenticated;
revoke all on function public.account_rows() from public, anon, authenticated;
revoke all on function public.list_accounts() from public, anon, authenticated;
revoke all on function public.set_account_role(text, text) from public, anon, authenticated;

grant execute on function public.my_board() to authenticated;
grant execute on function public.post_report(text, text, text, text, text, text, text, text, text) to authenticated;

insert into storage.buckets (id, name, "public", file_size_limit, allowed_mime_types)
values ('report-photos', 'report-photos', false, 5242880, array['image/jpeg'])
on conflict (id) do update
set "public" = excluded."public",
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

-- Older photo policies selected public.reports inside the storage rule.
-- The signed-in role has no grant on that table, so the upload's INSERT
-- RETURNING failed with "permission denied for table reports".
do $$
declare
  pol record;
begin
  for pol in
    select policyname
    from pg_policies
    where schemaname = 'storage'
      and tablename = 'objects'
      and (
        policyname like 'report_photos_%'
        or coalesce(qual, '') ilike '%public.reports%'
        or coalesce(with_check, '') ilike '%public.reports%'
        or coalesce(qual, '') ilike '%report-photos%'
        or coalesce(with_check, '') ilike '%report-photos%'
      )
  loop
    execute format('drop policy if exists %I on storage.objects', pol.policyname);
  end loop;
end $$;

-- plpgsql is not inlined, so this keeps the owner's rights inside the storage rule.
-- A missing grant returns false instead of failing the uploader's own read.
create or replace function public.can_read_report_photo(object_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  allowed boolean := false;
begin
  select exists (
    select 1
    from public.reports report
    where report.photo_count > 0
      and report.user_id::text = split_part(object_name, '/', 1)
      and report.id = split_part(object_name, '/', 2)
  ) into allowed;
  return allowed;
exception
  when insufficient_privilege then
    return false;
end;
$$;

revoke all on function public.can_read_report_photo(text) from public, anon, authenticated;
grant execute on function public.can_read_report_photo(text) to authenticated;
do $$
begin
  execute 'alter function public.can_read_report_photo(text) owner to postgres';
exception
  when insufficient_privilege then
    null;
end $$;

create policy report_photos_insert on storage.objects
for insert to authenticated
with check (
  bucket_id = 'report-photos'
  and (storage.foldername(name))[1] = (select auth.uid()::text)
  and name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}/[0-3]\.jpg$'
);

create policy report_photos_read on storage.objects
for select to authenticated
using (
  bucket_id = 'report-photos'
  and (storage.foldername(name))[1] = (select auth.uid()::text)
);

create policy report_photos_read_unlocked on storage.objects
for select to authenticated
using (
  bucket_id = 'report-photos'
  and public.can_read_report_photo(name)
);

create policy report_photos_delete on storage.objects
for delete to authenticated
using (
  bucket_id = 'report-photos'
  and (storage.foldername(name))[1] = (select auth.uid()::text)
);
grant execute on function public.unlock_station(text) to authenticated;
grant execute on function public.react_to_report(text, text) to authenticated;
grant execute on function public.save_name(text) to authenticated;
grant execute on function public.reset_account() to authenticated;
grant execute on function public.list_accounts() to authenticated;
grant execute on function public.set_account_role(text, text) to authenticated;

create table if not exists public.redemptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  offer_id text not null,
  code text not null,
  points integer not null check (points > 0),
  created_at timestamptz not null default now()
);

create table if not exists public.threads (
  id uuid primary key default gen_random_uuid(),
  scope text not null check (scope in ('report', 'train', 'station', 'direct')),
  station_id text references public.stations (id),
  report_id text references public.reports (id) on delete cascade,
  line text not null default '',
  topic text not null default 'general' check (topic in ('delay', 'shop', 'odd', 'general', 'direct')),
  title text not null,
  author_id uuid references public.profiles (id) on delete set null,
  author text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (char_length(title) between 1 and 80),
  check (char_length(line) <= 24)
);

create table if not exists public.thread_posts (
  id uuid primary key default gen_random_uuid(),
  thread_id uuid not null references public.threads (id) on delete cascade,
  user_id uuid references public.profiles (id) on delete set null,
  author text not null,
  body text not null,
  created_at timestamptz not null default now(),
  check (char_length(body) between 1 and 500)
);

create table if not exists public.thread_members (
  thread_id uuid not null references public.threads (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  primary key (thread_id, user_id)
);

create index if not exists redemptions_user_idx on public.redemptions (user_id, created_at desc);
create index if not exists threads_station_idx on public.threads (station_id, updated_at desc);
create index if not exists threads_line_idx on public.threads (lower(line), updated_at desc);
create index if not exists threads_report_idx on public.threads (report_id);
create index if not exists thread_posts_thread_idx on public.thread_posts (thread_id, created_at);

alter table public.redemptions enable row level security;
alter table public.threads enable row level security;
alter table public.thread_posts enable row level security;
alter table public.thread_members enable row level security;

revoke all on table public.redemptions from anon, authenticated;
revoke all on table public.threads from anon, authenticated;
revoke all on table public.thread_posts from anon, authenticated;
revoke all on table public.thread_members from anon, authenticated;

create or replace function public.redeem_discount(p_offer_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  profile public.profiles%rowtype;
  cost integer;
  token text;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;

  cost := case p_offer_id
    when 'coffee' then 25
    when 'bakery' then 25
    when 'kiosk' then 25
    when 'snack' then 50
    when 'train-coffee' then 50
    when 'train-snack' then 75
    else null
  end;
  if cost is null then
    return jsonb_build_object('ok', false, 'error', 'Unknown discount.');
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into profile from public.profiles where id = uid for update;
  if profile.points < cost then
    return jsonb_build_object('ok', false, 'error', 'You need ' || (cost - profile.points) || ' more points.');
  end if;

  token := upper(substr(md5(gen_random_uuid()::text), 1, 8));
  insert into public.redemptions (user_id, offer_id, code, points)
  values (uid, p_offer_id, token, cost);
  update public.profiles set points = points - cost where id = uid;
  insert into public.ledger (user_id, delta, reason, detail)
  values (uid, -cost, 'Redeemed a discount', p_offer_id || ' · ' || token);
  perform public.trim_ledger(uid);

  return jsonb_build_object('ok', true, 'code', token, 'board', public.my_board());
end;
$$;

create or replace function public.talk_handle(uid uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  handle text;
begin
  select lower(trim(coalesce(username, ''))) into handle from public.profiles where id = uid;
  if handle !~ '^[a-z0-9_]{3,20}$' then
    return '';
  end if;
  return handle;
end;
$$;

create or replace function public.talk_wait(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.thread_posts
    where user_id = uid and created_at > now() - interval '5 seconds'
  );
$$;

create or replace function public.thread_json(thread public.threads, replies integer)
returns jsonb
language sql
stable
as $$
  select jsonb_build_object(
    'id', thread.id::text,
    'scope', thread.scope,
    'stationId', coalesce(thread.station_id, ''),
    'reportId', coalesce(thread.report_id, ''),
    'line', thread.line,
    'topic', thread.topic,
    'title', thread.title,
    'author', thread.author,
    'createdAt', (extract(epoch from thread.created_at) * 1000)::bigint,
    'updatedAt', (extract(epoch from thread.updated_at) * 1000)::bigint,
    'replies', replies
  );
$$;

create or replace function public.list_threads(
  p_scope text,
  p_station_id text,
  p_line text,
  p_topic text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  clean_line text := trim(coalesce(p_line, ''));
  clean_topic text := trim(coalesce(p_topic, ''));
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  if p_scope not in ('station', 'train') then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;
  if p_scope = 'station' and not exists (select 1 from public.stations where id = p_station_id) then
    return jsonb_build_object('ok', false, 'error', 'Unknown station.');
  end if;
  if p_scope = 'train' and (char_length(clean_line) < 2 or char_length(clean_line) > 24) then
    return jsonb_build_object('ok', false, 'error', 'Keep the line name short.');
  end if;

  return jsonb_build_object(
    'ok', true,
    'threads', coalesce((
      select jsonb_agg(public.thread_json(thread, reply_count.total) order by thread.updated_at desc)
      from public.threads thread
      cross join lateral (
        select count(*)::int as total
        from public.thread_posts post
        where post.thread_id = thread.id
      ) reply_count
      where thread.scope = p_scope
        and (p_scope <> 'station' or thread.station_id = p_station_id)
        and (p_scope <> 'train' or lower(thread.line) = lower(clean_line))
        and (clean_topic = '' or thread.topic = clean_topic)
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.thread_page(p_thread_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  thread public.threads%rowtype;
  thread_uuid uuid;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  begin
    thread_uuid := p_thread_id::uuid;
  exception when invalid_text_representation then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end;
  select * into thread from public.threads where id = thread_uuid;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;
  if thread.scope = 'direct' and not exists (
    select 1 from public.thread_members member
    where member.thread_id = thread.id and member.user_id = uid
  ) then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;

  return jsonb_build_object(
    'ok', true,
    'thread', public.thread_json(thread, (
      select count(*)::int from public.thread_posts post where post.thread_id = thread.id
    )),
    'posts', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', post.id::text,
        'author', post.author,
        'body', post.body,
        'createdAt', (extract(epoch from post.created_at) * 1000)::bigint,
        'own', post.user_id = uid
      ) order by post.created_at, post.id)
      from public.thread_posts post
      where post.thread_id = thread.id
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.open_thread(
  p_scope text,
  p_station_id text,
  p_line text,
  p_topic text,
  p_title text,
  p_body text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  handle text;
  clean_title text := trim(regexp_replace(coalesce(p_title, ''), '\s+', ' ', 'g'));
  clean_body text := trim(coalesce(p_body, ''));
  clean_line text := trim(coalesce(p_line, ''));
  clean_topic text := trim(coalesce(p_topic, ''));
  station_name text;
  found_thread uuid;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  if p_scope not in ('station', 'train') then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;
  handle := public.talk_handle(uid);
  if handle = '' then
    return jsonb_build_object('ok', false, 'error', 'Choose a username before you post.');
  end if;
  if public.talk_wait(uid) then
    return jsonb_build_object('ok', false, 'error', 'Wait a few seconds before the next reply.');
  end if;
  if char_length(clean_title) < 4 then
    return jsonb_build_object('ok', false, 'error', 'Use a title of at least 4 characters.');
  end if;
  if char_length(clean_title) > 80 then
    return jsonb_build_object('ok', false, 'error', 'Keep the title under 80 characters.');
  end if;
  if char_length(clean_body) < 2 then
    return jsonb_build_object('ok', false, 'error', 'Write at least 2 characters.');
  end if;
  if char_length(clean_body) > 500 then
    return jsonb_build_object('ok', false, 'error', 'Keep it under 500 characters.');
  end if;
  if clean_topic not in ('delay', 'shop', 'odd', 'general') then
    return jsonb_build_object('ok', false, 'error', 'Choose what you saw.');
  end if;

  if p_scope = 'station' then
    select stations.name into station_name from public.stations where stations.id = p_station_id;
    if station_name is null then
      return jsonb_build_object('ok', false, 'error', 'Unknown station.');
    end if;
    clean_line := '';
  else
    if char_length(clean_line) < 2 or char_length(clean_line) > 24 then
      return jsonb_build_object('ok', false, 'error', 'Keep the line name short.');
    end if;
    if coalesce(p_station_id, '') <> '' and not exists (select 1 from public.stations where id = p_station_id) then
      p_station_id := '';
    end if;
  end if;

  insert into public.threads (scope, station_id, line, topic, title, author_id, author)
  values (
    p_scope,
    nullif(p_station_id, ''),
    clean_line,
    clean_topic,
    clean_title,
    uid,
    handle
  )
  returning id into found_thread;

  insert into public.thread_posts (thread_id, user_id, author, body)
  values (found_thread, uid, handle, clean_body);

  return jsonb_build_object('ok', true, 'threadId', found_thread::text);
end;
$$;

create or replace function public.reply_thread(p_thread_id text, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  handle text;
  thread public.threads%rowtype;
  thread_uuid uuid;
  clean_body text := trim(coalesce(p_body, ''));
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  handle := public.talk_handle(uid);
  if handle = '' then
    return jsonb_build_object('ok', false, 'error', 'Choose a username before you post.');
  end if;
  if public.talk_wait(uid) then
    return jsonb_build_object('ok', false, 'error', 'Wait a few seconds before the next reply.');
  end if;
  if char_length(clean_body) < 2 then
    return jsonb_build_object('ok', false, 'error', 'Write at least 2 characters.');
  end if;
  if char_length(clean_body) > 500 then
    return jsonb_build_object('ok', false, 'error', 'Keep it under 500 characters.');
  end if;
  begin
    thread_uuid := p_thread_id::uuid;
  exception when invalid_text_representation then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end;
  select * into thread from public.threads where id = thread_uuid for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;
  if thread.scope = 'direct' and not exists (
    select 1 from public.thread_members member
    where member.thread_id = thread.id and member.user_id = uid
  ) then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;

  insert into public.thread_posts (thread_id, user_id, author, body)
  values (thread.id, uid, handle, clean_body);
  update public.threads set updated_at = now() where id = thread.id;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.report_replies(p_report_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  found_thread uuid;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  if not exists (select 1 from public.reports where id = p_report_id) then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;
  select threads.id into found_thread
  from public.threads
  where threads.scope = 'report' and threads.report_id = p_report_id
  order by threads.created_at
  limit 1;

  return jsonb_build_object(
    'ok', true,
    'threadId', coalesce(found_thread::text, ''),
    'posts', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', post.id::text,
        'author', post.author,
        'body', post.body,
        'createdAt', (extract(epoch from post.created_at) * 1000)::bigint,
        'own', post.user_id = uid
      ) order by post.created_at, post.id)
      from public.thread_posts post
      where post.thread_id = found_thread
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.reply_report(p_report_id text, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  handle text;
  report public.reports%rowtype;
  clean_body text := trim(coalesce(p_body, ''));
  found_thread uuid;
  note_title text;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  handle := public.talk_handle(uid);
  if handle = '' then
    return jsonb_build_object('ok', false, 'error', 'Choose a username before you post.');
  end if;
  if public.talk_wait(uid) then
    return jsonb_build_object('ok', false, 'error', 'Wait a few seconds before the next reply.');
  end if;
  if char_length(clean_body) < 2 then
    return jsonb_build_object('ok', false, 'error', 'Write at least 2 characters.');
  end if;
  if char_length(clean_body) > 500 then
    return jsonb_build_object('ok', false, 'error', 'Keep it under 500 characters.');
  end if;
  select * into report from public.reports where id = p_report_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'That thread could not be opened.');
  end if;

  select threads.id into found_thread
  from public.threads
  where threads.scope = 'report' and threads.report_id = p_report_id
  order by threads.created_at
  limit 1
  for update;

  if found_thread is null then
    note_title := case when char_length(clean_body) >= 4 then left(clean_body, 80) else 'Note' end;
    insert into public.threads (scope, station_id, report_id, line, topic, title, author_id, author)
    values ('report', report.station_id, report.id, report.line, 'general', note_title, uid, handle)
    returning id into found_thread;
  end if;

  insert into public.thread_posts (thread_id, user_id, author, body)
  values (found_thread, uid, handle, clean_body);
  update public.threads set updated_at = now() where id = found_thread;
  return jsonb_build_object('ok', true, 'threadId', found_thread::text);
end;
$$;

create or replace function public.list_messages()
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

  return jsonb_build_object(
    'ok', true,
    'threads', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', thread.id::text,
          'scope', thread.scope,
          'stationId', '',
          'reportId', '',
          'line', '',
          'topic', 'direct',
          'title', coalesce(other_profile.username, thread.title),
          'author', coalesce(other_profile.username, thread.author),
          'createdAt', (extract(epoch from thread.created_at) * 1000)::bigint,
          'updatedAt', (extract(epoch from thread.updated_at) * 1000)::bigint,
          'replies', (
            select count(*)::int from public.thread_posts post where post.thread_id = thread.id
          )
        )
        order by thread.updated_at desc
      )
      from public.threads thread
      join public.thread_members mine
        on mine.thread_id = thread.id and mine.user_id = uid
      left join public.thread_members other_member
        on other_member.thread_id = thread.id and other_member.user_id <> uid
      left join public.profiles other_profile on other_profile.id = other_member.user_id
      where thread.scope = 'direct'
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.open_direct(p_username text, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  handle text;
  other_name text := lower(trim(coalesce(p_username, '')));
  other_id uuid;
  clean_body text := trim(coalesce(p_body, ''));
  found_thread uuid;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in failed. Refresh and try again.');
  end if;
  handle := public.talk_handle(uid);
  if handle = '' then
    return jsonb_build_object('ok', false, 'error', 'Choose a username before you post.');
  end if;
  if other_name = handle then
    return jsonb_build_object('ok', false, 'error', 'You cannot message yourself.');
  end if;
  if public.talk_wait(uid) then
    return jsonb_build_object('ok', false, 'error', 'Wait a few seconds before the next reply.');
  end if;
  if char_length(clean_body) < 2 then
    return jsonb_build_object('ok', false, 'error', 'Write at least 2 characters.');
  end if;
  if char_length(clean_body) > 500 then
    return jsonb_build_object('ok', false, 'error', 'Keep it under 500 characters.');
  end if;

  select id into other_id
  from public.profiles
  where username <> '' and lower(username) = other_name;
  if other_id is null then
    return jsonb_build_object('ok', false, 'error', 'No account uses that username.');
  end if;

  select thread.id into found_thread
  from public.threads thread
  where thread.scope = 'direct'
    and exists (
      select 1 from public.thread_members member
      where member.thread_id = thread.id and member.user_id = uid
    )
    and exists (
      select 1 from public.thread_members member
      where member.thread_id = thread.id and member.user_id = other_id
    )
  order by thread.updated_at desc
  limit 1;

  if found_thread is null then
    insert into public.threads (scope, topic, title, author_id, author)
    values ('direct', 'direct', other_name, uid, handle)
    returning id into found_thread;
    insert into public.thread_members (thread_id, user_id) values (found_thread, uid), (found_thread, other_id);
  end if;

  insert into public.thread_posts (thread_id, user_id, author, body)
  values (found_thread, uid, handle, clean_body);
  update public.threads set updated_at = now() where id = found_thread;
  return jsonb_build_object('ok', true, 'threadId', found_thread::text);
end;
$$;

revoke all on function public.redeem_discount(text) from public, anon, authenticated;
revoke all on function public.talk_handle(uuid) from public, anon, authenticated;
revoke all on function public.talk_wait(uuid) from public, anon, authenticated;
revoke all on function public.thread_json(public.threads, integer) from public, anon, authenticated;
revoke all on function public.list_threads(text, text, text, text) from public, anon, authenticated;
revoke all on function public.thread_page(text) from public, anon, authenticated;
revoke all on function public.open_thread(text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.reply_thread(text, text) from public, anon, authenticated;
revoke all on function public.report_replies(text) from public, anon, authenticated;
revoke all on function public.reply_report(text, text) from public, anon, authenticated;
revoke all on function public.list_messages() from public, anon, authenticated;
revoke all on function public.open_direct(text, text) from public, anon, authenticated;

grant execute on function public.redeem_discount(text) to authenticated;
grant execute on function public.list_threads(text, text, text, text) to authenticated;
grant execute on function public.thread_page(text) to authenticated;
grant execute on function public.open_thread(text, text, text, text, text, text) to authenticated;
grant execute on function public.reply_thread(text, text) to authenticated;
grant execute on function public.report_replies(text) to authenticated;
grant execute on function public.reply_report(text, text) to authenticated;
grant execute on function public.list_messages() to authenticated;
grant execute on function public.open_direct(text, text) to authenticated;

-- STATIONS:BEGIN
-- Generated from db-stations 5.0.2. Regenerate with npm run stations.
insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8000001', 'Aachen Hbf', 'Aachen', 'KA', 50.7678, 6.091499, 387.4),
('8000002', 'Aalen Hbf', 'Aalen', 'TA', 48.841013, 10.096271, 240.85),
('8000004', 'Altenbeken', 'Altenbeken', 'HA', 51.766433, 8.943319, 111.3),
('8000007', 'Alzey', 'Alzey', 'FALZ', 49.7502, 8.109749, 98.95),
('8000009', 'Ansbach', 'Ansbach', 'NAN', 49.298032, 10.578239, 353.65),
('8000010', 'Aschaffenburg Hbf', 'Aschaffenburg', 'NAH', 49.980557, 9.143697, 540.25),
('8000011', 'Ascheberg (Holst)', 'Ascheberg (Holstein)', 'AAG', 54.148462, 10.339481, 54.55),
('8000012', 'Au (Sieg)', 'Windeck', 'KAU', 50.773765, 7.656537, 83.1),
('8000013', 'Augsburg Hbf', 'Augsburg', 'MA', 48.365441, 10.88557, 859.05),
('8000014', 'Aulendorf', 'Aulendorf', 'TAU', 47.953052, 9.644046, 84.2),
('8000015', 'Babenhausen (Hess)', 'Babenhausen', 'FBA', 49.957963, 8.957182, 114.2),
('8000016', 'Backnang', 'Backnang', 'TB', 48.942676, 9.425989, 203.1),
('8000017', 'Bad Friedrichshall Hbf', 'Bad Friedrichshall', 'TBF', 49.231571, 9.199771, 162.75),
('8000019', 'Bad Harzburg', 'Bad Harzburg', 'HBHA', 51.8883687, 10.5542189, 75.05),
('8000020', 'Bad Hersfeld', 'Bad Hersfeld', 'FBHF', 50.869632, 9.716182, 144.35),
('8000021', 'Bad Kreuznach', 'Bad Kreuznach', 'SBKN', 49.842399, 7.866435, 413.4),
('8000022', 'Bad Nenndorf', 'Bad Nenndorf', 'HNDF', 52.343735, 9.378603, 41.35),
('8000023', 'Bad Oldesloe', 'Bad Oldesloe', 'AO', 53.8053902, 10.3825414, 139.25),
('8000025', 'Bamberg', 'Bamberg', 'NBA', 49.900759, 10.899489, 369.4),
('8000027', 'Schwandorf', 'Schwandorf', 'NSCH', 49.3263803, 12.103802, 92.85),
('8000028', 'Bayreuth Hbf', 'Bayreuth', 'NBY', 49.949616, 11.579985, 285.55),
('8000029', 'Bebra', 'Bebra', 'FB', 50.969568, 9.797788, 109),
('8000030', 'Bedburg (Erft)', 'Bedburg (Erft)', 'KBE', 50.987478, 6.572615, 59.75),
('8000031', 'Bensheim', 'Bensheim', 'FBH', 49.681329, 8.616717, 271.5),
('8000032', 'Schweinfurt Hbf', 'Schweinfurt', 'NS', 50.035313, 10.212919, 291.85),
('8000033', 'Schwelm', 'Schwelm', 'KSWE', 51.290526, 7.289681, 173.1),
('8000034', 'Betzdorf (Sieg)', 'Betzdorf', 'EBZ', 50.789294, 7.87005, 113.3),
('8000036', 'Bielefeld Hbf', 'Bielefeld', 'EBIL', 52.029261, 8.532722, 543.5),
('8000037', 'Schwerte (Ruhr)', 'Schwerte', 'ESRT', 51.442281, 7.55896, 171.95),
('8000038', 'Bietigheim-Bissingen', 'Bietigheim-Bissingen', 'TBM', 48.947933, 9.137557, 289.65),
('8000039', 'Bingen (Rhein) Hbf', 'Bingen', 'FBGK', 49.968729, 7.884263, 220.05),
('8000040', 'Bocholt', 'Bocholt', 'EBCH', 51.83412, 6.620426, 78.05),
('8000041', 'Bochum Hbf', 'Bochum', 'EBO', 51.478609, 7.223275, 859.05),
('8000042', 'Seckach', 'Seckach', 'RSE', 49.441157, 9.338469, 39.4),
('8000043', 'Seesen', 'Seesen', 'HSSN', 51.8870741, 10.1735705, 68.15),
('8000044', 'Bonn Hbf', 'Bonn', 'KB', 50.732008, 7.097136, 756.95),
('8000045', 'Boppard Hbf', 'Boppard', 'KBOP', 50.231413, 7.586102, 84.5),
('8000046', 'Siegen Hbf', 'Siegen', 'ESIE', 50.875939, 8.016508, 319.2),
('8000047', 'Bottrop Hbf', 'Bottrop', 'EBTH', 51.50945, 6.936684, 249.8),
('8000048', 'Bielefeld-Brackwede', 'Bielefeld', 'EBWE', 51.997378, 8.498426, 237.85),
('8000049', 'Braunschweig Hbf', 'Braunschweig', 'HBS', 52.252218, 10.540295, 488.3),
('8000050', 'Bremen Hbf', 'Bremen', 'HB', 53.083481, 8.813834, 834.1),
('8000051', 'Bremerhaven Hbf', 'Bremerhaven', 'HBH', 53.534912, 8.599555, 157.75),
('8000053', 'Bretten', 'Bretten', 'RBT', 49.0369, 8.693448, 174.4),
('8000054', 'Brilon Wald', 'Brilon', 'EBRW', 51.349159, 8.576073, 47.25),
('8000055', 'Bruchsal', 'Bruchsal', 'RBR', 49.124622, 8.589649, 285.7),
('8000056', 'Buchholz (Nordheide)', 'Buchholz i.d.Nordheide', 'ABLZ', 53.324683, 9.876266, 143.1),
('8000057', 'Buchloe', 'Buchloe', 'MBU', 48.033723, 10.716217, 167.25),
('8000058', 'Büchen', 'Büchen', 'ABCH', 53.474972, 10.623298, 81.15),
('8000059', 'Bünde (Westf)', 'Bünde', 'HBDE', 52.202075, 8.573876, 120.95),
('8000060', 'Siershahn', 'Siershahn', 'KSIH', 50.485857, 7.77138, 17.6),
('8000061', 'Burg-und Nieder Gemünden', 'Gemünden (Felda)', 'FBNG', 50.691113, 9.047604, 27.9),
('8000062', 'Steinfurt-Burgsteinfurt', 'Steinfurt-Burgsteinfurt', 'EBFT', 52.147384, 7.32934, 60.9),
('8000063', 'Calw', 'Calw', 'TCW', 48.714682, 8.741854, 92.65),
('8000064', 'Celle Pbf', 'Celle', 'HC', 52.6204548, 10.062468, 166.5),
('8000065', 'Cölbe', 'Cölbe', 'FCOE', 50.848159, 8.787365, 78.2),
('8000066', 'Coesfeld (Westf)', 'Coesfeld', 'ECMF', 51.9398071, 7.16368675, 77),
('8000067', 'Crailsheim', 'Crailsheim', 'TC', 49.137872, 10.064326, 147.8),
('8000068', 'Darmstadt Hbf', 'Darmstadt', 'FD', 49.872503, 8.629636, 584.5),
('8000069', 'Sigmaringen', 'Sigmaringen', 'TSIG', 48.086984, 9.221851, 89.4),
('8000070', 'Delmenhorst', 'Delmenhorst', 'HD', 53.052792, 8.629758, 243.15),
('8000071', 'Derneburg (Han)', 'Holle OT Derneburg', 'HDBG', 52.096851, 10.143719, 38.55),
('8000073', 'Singen (Hohentwiel)', 'Singen', 'RSI', 47.758438, 8.840383, 253),
('8000074', 'Dillenburg', 'Dillenburg', 'FDIL', 50.734883, 8.294088, 94.85),
('8000075', 'Dillingen (Saar)', 'Dillingen (Saar)', 'SDL', 49.35271, 6.72215, 136.5),
('8000076', 'Soest', 'Soest', 'ESOT', 51.578419, 8.104589, 162.95),
('8000077', 'Donaueschingen', 'Donaueschingen', 'RDO', 47.947786, 8.498919, 121.1),
('8000078', 'Donauwörth', 'Donauwörth', 'MDT', 48.714026, 10.771443, 160.6),
('8000080', 'Dortmund Hbf', 'Dortmund', 'EDO', 51.517896, 7.45929, 873.7),
('8000081', 'Dortmund-Dorstfeld', 'Dortmund', 'EDDP', 51.509376, 7.424864, 260.15),
('8000082', 'Düsseldorf Flughafen', 'Düsseldorf', 'KDFF', 51.292009, 6.786836, 419.6),
('8000083', 'Dülmen', 'Dülmen', 'EDUL', 51.827676, 7.295765, 75.25),
('8000084', 'Düren', 'Düren', 'KDN', 50.809517, 6.482451, 232),
('8000085', 'Düsseldorf Hbf', 'Düsseldorf', 'KD', 51.219962, 6.794319, 1059.9),
('8000086', 'Duisburg Hbf', 'Duisburg', 'EDG', 51.429785, 6.775903, 870.4),
('8000087', 'Solingen Hbf', 'Solingen-Ohligs', 'KSO', 51.160766, 7.004187, 304.65),
('8000088', 'Soltau (Han)', 'Soltau', 'HSO', 52.983017, 9.831109, 47),
('8000089', 'Stade', 'Stade', 'AST', 53.596143, 9.477008, 164.2),
('8000090', 'Eichenberg', 'Neu-Eichenberg', 'HEBG', 51.374823, 9.921482, 108.6),
('8000091', 'Steinach (b Rothenburg o.d. Tauber)', 'Gallmersgarten', 'NSTN', 49.453218, 10.273535, 50.2),
('8000092', 'Elmshorn', 'Elmshorn', 'AEL', 53.754025, 9.659408, 289.5),
('8000093', 'Elze (Han)', 'Elze', 'HELZ', 52.120147, 9.746894, 68.65),
('8000094', 'Engers', 'Neuwied', 'KENR', 50.42598, 7.546827, 79.4),
('8000095', 'Straubing', 'Straubing', 'NST', 48.876978, 12.574094, 109.1),
('8000096', 'Stuttgart Hbf', 'Stuttgart', 'TS', 48.784084, 9.181635, 1009.1),
('8000098', 'Essen Hbf', 'Essen', 'EE', 51.451355, 7.014793, 997.65),
('8000099', 'Essen-Steele', 'Essen', 'EEST', 51.450684, 7.075552, 320.75),
('8000100', 'Euskirchen', 'Euskirchen', 'KEU', 50.65776, 6.792193, 273.65),
('8000101', 'Eutingen im Gäu', 'Eutingen im Gäu', 'TET', 48.479952, 8.782236, 51.1),
('8000102', 'Finnentrop', 'Finnentrop', 'EFP', 51.173048, 7.964563, 84.65),
('8000103', 'Flensburg', 'Flensburg', 'AF', 54.774039, 9.436526, 217.05),
('8000105', 'Frankfurt (Main) Hbf', 'Frankfurt am Main', 'FF', 50.107145, 8.663789, 1064.5),
('8000106', 'Frankfurt-Höchst', 'Frankfurt am Main', 'FHOE', 50.102634, 8.54237, 662.25),
('8000107', 'Freiburg (Breisgau) Hbf', 'Freiburg', 'RF', 47.997697, 7.84117, 648.5),
('8000108', 'Freilassing', 'Freilassing', 'MFL', 47.836916, 12.977193, 110),
('8000110', 'Freudenstadt Hbf', 'Freudenstadt', 'TFS', 48.460322, 8.428803, 98.9),
('8000111', 'Friedberg (Hess)', 'Friedberg (Hessen)', 'FFG', 50.332606, 8.762056, 228.7),
('8000112', 'Friedrichshafen Stadt', 'Friedrichshafen', 'TF', 47.653224, 9.4739, 268.9),
('8000113', 'Fröndenberg', 'Fröndenberg (Ruhr)', 'EFOE', 51.471254, 7.762198, 103.9),
('8000114', 'Fürth (Bay) Hbf', 'Fürth', 'NF', 49.469707, 10.989988, 597),
('8000115', 'Fulda', 'Fulda', 'FFU', 50.554723, 9.683977, 371.3),
('8000116', 'Traunstein', 'Traunstein', 'MTS', 47.869727, 12.638801, 116.85),
('8000117', 'Gelnhausen', 'Gelnhausen', 'FGEL', 50.196343, 9.189278, 121.2),
('8000118', 'Gelsenkirchen Hbf', 'Gelsenkirchen', 'EG', 51.504903, 7.102455, 539.65),
('8000119', 'Geltendorf', 'Geltendorf', 'MGE', 48.1059912, 11.0374552, 116.05),
('8000120', 'Gemünden (Main)', 'Gemünden (Main)', 'NGM', 50.050018, 9.699894, 78.05),
('8000121', 'Gensingen-Horrweiler', 'Gensingen', 'FGHO', 49.89826, 7.938188, 96.05),
('8000122', 'Treuchtlingen', 'Treuchtlingen', 'MTL', 48.961267, 10.908159, 86.8),
('8000123', 'Gerolstein', 'Gerolstein', 'SGR', 50.224006, 6.660372, 52.3),
('8000124', 'Gießen', 'Gießen', 'FG', 50.579059, 8.661462, 311.75),
('8000125', 'Gladbeck West', 'Gladbeck', 'EGBW', 51.574922, 6.976389, 202.9),
('8000126', 'Riedstadt-Goddelau', 'Riedstadt', 'FGE', 49.83323, 8.489187, 72.05),
('8000127', 'Göppingen', 'Göppingen', 'TGO', 48.700027, 9.651969, 262.55),
('8000128', 'Göttingen', 'Göttingen', 'HG', 51.536815, 9.926072, 266.4),
('8000129', 'Treysa', 'Schwalmstadt-Treysa', 'FTS', 50.910661, 9.185673, 83.3),
('8000130', 'Goslar', 'Goslar', 'HGS', 51.911573, 10.421436, 147.35),
('8000131', 'Graben-Neudorf', 'Graben-Neudorf', 'RGN', 49.161797, 8.49063, 93.3),
('8000133', 'Grevenbroich', 'Grevenbroich', 'KGRB', 51.093701, 6.580447, 121.75),
('8000134', 'Trier Hbf', 'Trier', 'STR', 49.756846, 6.652453, 412.95),
('8000135', 'Troisdorf', 'Troisdorf', 'KT', 50.813922, 7.150892, 324),
('8000136', 'Groß Gerau', 'Groß Gerau', 'FGER', 49.924934, 8.486215, 77.1),
('8000137', 'Grünstadt', 'Grünstadt', 'RGR', 49.564384, 8.167962, 77.5),
('8000138', 'Haan-Gruiten', 'Haan-Gruiten', 'KGUA', 51.214559, 7.010546, 135.1),
('8000139', 'Günzburg', 'Günzburg', 'MGZB', 48.4605626, 10.2792621, 102.65),
('8000140', 'Baunatal-Guntershausen', 'Baunatal-Guntershausen', 'FGTH', 51.229917, 9.466997, 61.8),
('8000141', 'Tübingen Hbf', 'Tübingen', 'TT', 48.515811, 9.055407, 558.2),
('8000142', 'Hagen Hbf', 'Hagen', 'EHG', 51.362747, 7.460249, 663),
('8000143', 'Weil am Rhein Gartenstadt', 'Weil am Rhein', 'RWGA', 47.588707, 7.616284, 81.25),
('8000144', 'Türkheim (Bay) Bahnhof', 'Türkheim', 'MTHB', 48.04569, 10.617439, 68.8),
('8000145', 'Haltern am See', 'Haltern am See', 'EHLT', 51.737668, 7.184366, 91.3),
('8000146', 'Weil am Rhein Pfädlistraße', 'Weil am Rhein', 'RWPF', 47.589015, 7.626493, 40.8),
('8000147', 'Hamburg-Harburg', 'Hamburg', 'AHAR', 53.455908, 9.991701, 792.3),
('8000148', 'Hameln', 'Hameln', 'HHM', 52.10185, 9.375906, 176.75),
('8000149', 'Hamm (Westf) Hbf', 'Hamm', 'EHM', 51.678078, 7.807821, 530.45),
('8000150', 'Hanau Hbf', 'Hanau', 'FH', 50.120953, 8.929, 414.25),
('8000152', 'Hannover Hbf', 'Hannover', 'HH', 52.376761, 9.741021, 861),
('8000154', 'Türkismühle', 'Nohfelden', 'STM', 49.580358, 7.114615, 47.4),
('8000155', 'Heide (Holst)', 'Heide', 'AHI', 54.193563, 9.101029, 92.15),
('8000156', 'Heidelberg Hbf', 'Heidelberg', 'RH', 49.403567, 8.675442, 770.45),
('8000157', 'Heilbronn Hbf', 'Heilbronn', 'TH', 49.143306, 9.207715, 333.55),
('8000158', 'Nidderau', 'Nidderau', 'FHWD', 50.230826, 8.880233, 76.4),
('8000159', 'Helmstedt', 'Helmstedt', 'HHLM', 52.222086, 11.010553, 87.5),
('8000160', 'Herbertingen', 'Herbertingen', 'THT', 48.063945, 9.414604, 51.45),
('8000161', 'Herborn (Dillkr)', 'Herborn', 'FHRB', 50.684405, 8.30814, 92.95),
('8000162', 'Herford', 'Herford', 'EHFD', 52.119609, 8.663643, 210.2),
('8000163', 'Tuttlingen', 'Tuttlingen', 'TTU', 47.980579, 8.798542, 172.8),
('8000164', 'Herne', 'Herne', 'EHER', 51.543652, 7.21783, 422.2),
('8000165', 'Hervest-Dorsten', 'Dorsten-Hervest Dorsten', 'EHDT', 51.67191, 6.974167, 91.9),
('8000166', 'Herzberg (Harz)', 'Herzberg am Harz', 'HHB', 51.643861, 10.329923, 50.6),
('8000167', 'Hesepe', 'Bramsche -Hesepe', 'HHES', 52.439221, 7.967599, 36),
('8000168', 'Uelzen', 'Uelzen', 'HU', 52.969781, 10.553053, 122.55),
('8000169', 'Hildesheim Hbf', 'Hildesheim', 'HHI', 52.160626, 9.953497, 301.2),
('8000170', 'Ulm Hbf', 'Ulm', 'TU', 48.399437, 9.982227, 692.8),
('8000171', 'Unna', 'Unna', 'EUN', 51.538982, 7.692858, 206.95),
('8000172', 'Höchst (Odenw)', 'Höchst', 'FHT', 49.794499, 8.988549, 48.7),
('8000173', 'Wunsiedel-Holenbrunn', 'Wunsiedel', 'NHOB', 50.051113, 12.033928, 26.4),
('8000174', 'Viersen', 'Viersen', 'KV', 51.254947, 6.403896, 148.15),
('8000175', 'Völklingen', 'Völklingen', 'SVL', 49.249091, 6.848156, 91.35),
('8000176', 'Homburg (Saar) Hbf', 'Homburg (Saar)', 'SHO', 49.328082, 7.337035, 104.25),
('8000177', 'Horb', 'Horb', 'THB', 48.441471, 8.688982, 117.65),
('8000178', 'Horrem', 'Kerpen', 'KHR', 50.916249, 6.713497, 210.4),
('8000180', 'Waiblingen', 'Waiblingen', 'TWN', 48.826124, 9.299882, 392.3),
('8000181', 'Husum', 'Husum', 'AHM', 54.472271, 9.055026, 180.8),
('8000182', 'Immendingen', 'Immendingen', 'RIM', 47.936007, 8.729536, 73.8),
('8000183', 'Ingolstadt Hbf', 'Ingolstadt', 'MIH', 48.744541, 11.437337, 300.05),
('8000185', 'Gifhorn', 'Gifhorn', 'HGI', 52.456155, 10.545284, 102.15),
('8000186', 'Iserlohn', 'Iserlohn', 'EIL', 51.373294, 7.691608, 172.3),
('8000189', 'Kaiserslautern Hbf', 'Kaiserslautern', 'SKL', 49.436137, 7.768716, 251.35),
('8000190', 'Kaldenkirchen', 'Nettetal', 'KKAK', 51.327184, 6.203225, 33.45),
('8000191', 'Karlsruhe Hbf', 'Karlsruhe', 'RK', 48.993515, 8.402181, 717.7),
('8000192', 'Wanne-Eickel Hbf', 'Herne', 'EWAN', 51.531256, 7.165783, 379.6),
('8000193', 'Kassel Hbf', 'Kassel', 'FK', 51.31826, 9.489501, 433.45),
('8000194', 'Kaufbeuren', 'Kaufbeuren', 'MKFB', 47.875432, 10.629496, 139.25),
('8000195', 'Kaufering', 'Kaufering', 'MKFG', 48.080835, 10.854595, 124.8),
('8000196', 'Warburg (Westf)', 'Warburg', 'HWAR', 51.492953, 9.163845, 59.1),
('8000197', 'Kempten (Allgäu) Hbf', 'Kempten', 'MKP', 47.711745, 10.31761, 200.65),
('8000198', 'Kettwig', 'Essen', 'EKG', 51.363375, 6.953747, 87.25),
('8000199', 'Kiel Hbf', 'Kiel', 'AK', 54.314985, 10.131976, 700.25),
('8000201', 'Kirchenlaibach', 'Speichersdorf', 'NKL', 49.869904, 11.776325, 57.15),
('8000203', 'Kißlegg', 'Kißlegg', 'TKG', 47.793533, 9.881921, 52.8),
('8000204', 'Weiden (Oberpf)', 'Weiden in der Oberpfalz', 'NWDO', 49.67049, 12.153846, 113.3),
('8000205', 'Kleve', 'Kleve', 'KKLV', 51.789734, 6.146224, 87.25),
('8000206', 'Koblenz Hbf', 'Koblenz', 'KKO', 50.350929, 7.588345, 527.95),
('8000207', 'Köln Hbf', 'Köln', 'KK', 50.94303, 6.958729, 1043.3),
('8000208', 'Köln-Ehrenfeld', 'Köln', 'KKER', 50.951533, 6.917276, 590.5),
('8000209', 'Köln-Mülheim', 'Köln-Mülheim', 'KKM', 50.957986, 7.013295, 764.6),
('8000211', 'Krefeld Hbf', 'Krefeld', 'KKR', 51.325717, 6.569885, 607.85),
('8000212', 'Krefeld-Oppum', 'Krefeld', 'KKRO', 51.329749, 6.61009, 145.35),
('8000213', 'Kreiensen', 'Kreiensen', 'HK', 51.851423, 9.967798, 59.1),
('8000214', 'Kreuztal', 'Kreuztal', 'EKT', 50.956029, 7.991696, 182.55),
('8000215', 'Lage (Lippe)', 'Lage', 'ELAG', 51.991742, 8.801199, 94.65),
('8000216', 'Landau (Pfalz) Hbf', 'Landau', 'RLA', 49.197741, 8.126204, 237.15),
('8000217', 'Landshut (Bay) Hbf', 'Landshut', 'MLA', 48.547492, 12.13593, 232.2),
('8000218', 'Weilburg', 'Weilburg', 'FWG', 50.486368, 8.267949, 74.55),
('8000220', 'Weilheim (Oberbay)', 'Weilheim', 'MWH', 47.845363, 11.14286, 143.2),
('8000221', 'Lauda', 'Lauda-Königshofen', 'TL', 49.565385, 9.709512, 95.3),
('8000222', 'Lauterbach (Hess) Nord', 'Lauterbach', 'FLAU', 50.643606, 9.408055, 52.25),
('8000225', 'Leer (Ostfriesl)', 'Leer', 'HLEE', 53.23165, 7.465283, 120.45),
('8000226', 'Lehrte', 'Lehrte', 'HLER', 52.376722, 9.974599, 153.9),
('8000227', 'Iserlohn-Letmathe', 'Iserlohn', 'ELE', 51.362838, 7.618397, 205.75),
('8000228', 'Lichtenfels', 'Lichtenfels', 'NLF', 50.146452, 11.059472, 131.55),
('8000229', 'Limburg (Lahn)', 'Limburg', 'FL', 50.384119, 8.062342, 201.4),
('8000230', 'Lindau-Insel', 'Lindau', 'MLI', 47.544341, 9.680469, 74.35),
('8000233', 'Löhne (Westf)', 'Löhne', 'HL', 52.196653, 8.7135, 109.75),
('8000234', 'Lollar', 'Lollar', 'FLOL', 50.647936, 8.70174, 69),
('8000235', 'Ludwigsburg', 'Ludwigsburg', 'TLU', 48.891862, 9.18542, 719.9),
('8000236', 'Ludwigshafen (Rhein) Hbf', 'Ludwigshafen', 'RL', 49.477987, 8.433402, 434.65),
('8000237', 'Lübeck Hbf', 'Lübeck', 'AL', 53.867547, 10.669821, 509.9),
('8000238', 'Lüneburg', 'Lüneburg', 'ALBG', 53.249656, 10.41989, 399.2),
('8000239', 'Lünen Hbf', 'Lünen', 'ELUE', 51.617129, 7.529485, 175.65),
('8000240', 'Mainz Hbf', 'Mainz', 'FMZ', 50.001117, 8.25872, 740.75),
('8000241', 'Mainz-Bischofsheim', 'Bischofsheim', 'FMB', 49.9932258, 8.35750043, 147.75),
('8000242', 'Wesel', 'Wesel', 'EWES', 51.65584, 6.627134, 133.8),
('8000243', 'Malsfeld', 'Malsfeld', 'FMFH', 51.097605, 9.534833, 34.05),
('8000244', 'Mannheim Hbf', 'Mannheim', 'RM', 49.479354, 8.468921, 775.5),
('8000245', 'Westerburg', 'Westerburg', 'FWBG', 50.557642, 7.966978, 32.7),
('8000247', 'Marktredwitz', 'Marktredwitz', 'NMR', 50.004596, 12.082583, 87.3),
('8000248', 'Mayen Ost', 'Mayen', 'KMYO', 50.329594, 7.238939, 77.75),
('8000249', 'Memmingen', 'Memmingen', 'MM', 47.985581, 10.186853, 122.35),
('8000250', 'Wiesbaden Hbf', 'Wiesbaden', 'FW', 50.070791, 8.243731, 557.45),
('8000251', 'Witten Hbf', 'Witten', 'EWIT', 51.435544, 7.329442, 306.55),
('8000252', 'Minden (Westf)', 'Minden', 'HM', 52.290138, 8.934728, 147.8),
('8000253', 'Mönchengladbach Hbf', 'Mönchengladbach', 'KM', 51.196583, 6.446111, 563.25),
('8000254', 'Wörth (Rhein)', 'Wörth', 'RWRT', 49.045678, 8.273146, 146.6),
('8000255', 'Wolfenbüttel', 'Wolfenbüttel', 'HWOH', 52.159126, 10.532306, 218.1),
('8000256', 'Rohrbach (Ilm)', 'Rohrbach an der Ilm', 'MRBI', 48.6065535, 11.5733457, 48.6),
('8000257', 'Worms Hbf', 'Worms', 'FWOR', 49.63494, 8.356448, 248.95),
('8000259', 'Mülheim (Ruhr) Hbf', 'Mülheim an der Ruhr', 'EMLR', 51.431342, 6.88651, 635.05),
('8000260', 'Würzburg Hbf', 'Würzburg', 'NWH', 49.801796, 9.93578, 611.3),
('8000261', 'München Hbf', 'München', 'MH', 48.140232, 11.558335, 1034.6),
('8000262', 'München Ost', 'München', 'MOP', 48.12744, 11.604971, 900.3),
('8000263', 'Münster (Westf) Hbf', 'Münster', 'EMST', 51.956566, 7.635715, 702.75),
('8000264', 'Mosbach-Neckarelz', 'Mosbach-Neckarelz', 'RNZ', 49.348484, 9.113093, 117.2),
('8000265', 'Neckargemünd', 'Neckargemünd', 'RNM', 49.393678, 8.788425, 175.95),
('8000266', 'Wuppertal Hbf', 'Wuppertal', 'KW', 51.254363, 7.149543, 813.05),
('8000267', 'Neuenmarkt-Wirsberg', 'Neuenmarkt', 'NNE', 50.093676, 11.581061, 65.35),
('8000268', 'Wunstorf', 'Wunstorf', 'HWUN', 52.422225, 9.450976, 173.25),
('8000269', 'Neukirchen (b Sulzbach-Rosenberg)', 'Neukirchen (b Sulzbach)', 'NNS', 49.524326, 11.61954, 54.75),
('8000271', 'Neumünster', 'Neumünster', 'AN', 54.075752, 9.979816, 315.65),
('8000272', 'Neunkirchen (Saar) Hbf', 'Neunkirchen (Saar)', 'SNK', 49.353291, 7.176655, 112.8),
('8000273', 'Muldenberg Floßplatz', 'Grünbach', 'DMBH', 50.41569, 12.399034, 22.1),
('8000274', 'Neuss Hbf', 'Neuss', 'KN', 51.204351, 6.684527, 719.75),
('8000275', 'Neustadt (Weinstr) Hbf', 'Neustadt', 'RN', 49.349553, 8.140757, 183.25),
('8000276', 'Neuwied', 'Neuwied', 'KNE', 50.431466, 7.473132, 150.35),
('8000277', 'Nidda', 'Nidda', 'FND', 50.411449, 8.998881, 54.1),
('8000278', 'Niederlahnstein', 'Lahnstein', 'KNL', 50.31639, 7.599503, 114.4),
('8000279', 'Nienburg (Weser)', 'Nienburg', 'HNBG', 52.645566, 9.217753, 150.8),
('8000280', 'Nördlingen', 'Nördlingen', 'MNL', 48.850841, 10.497863, 38.65),
('8000282', 'Nordstemmen', 'Nordstemmen', 'HNOS', 52.167549, 9.79094267, 52.4),
('8000283', 'Northeim (Han)', 'Northeim', 'HN', 51.703139, 9.986618, 120.7),
('8000284', 'Nürnberg Hbf', 'Nürnberg', 'NN', 49.445616, 11.082989, 1121.2),
('8000285', 'Rödermark-Ober Roden', 'Ober Roden / Rödermark', 'FORD', 49.973622, 8.828961, 89.15),
('8000286', 'Oberhausen Hbf', 'Oberhausen', 'EOB', 51.474878, 6.851588, 739.3),
('8000287', 'Oberkotzau', 'Oberkotzau', 'NOKP', 50.266389, 11.932204, 69.6),
('8000288', 'Wiesbaden-Biebrich', 'Wiesbaden', 'FWB', 50.048829, 8.236423, 52.4),
('8000290', 'Offenburg', 'Offenburg', 'RO', 48.476475, 7.946723, 294),
('8000291', 'Oldenburg (Oldb) Hbf', 'Oldenburg (Oldb)', 'HOLD', 53.144323, 8.222713, 679.85),
('8000294', 'Osnabrück Hbf', 'Osnabrück', 'HO', 52.272851, 8.061781, 513.25),
('8000295', 'Osterburken', 'Osterburken', 'TO', 49.429657, 9.422692, 71.3),
('8000297', 'Paderborn Hbf', 'Paderborn', 'EPD', 51.712979, 8.740505, 307.8),
('8000298', 'Passau Hbf', 'Passau', 'NPA', 48.573632, 13.450776, 344.15),
('8000299', 'Pforzheim Hbf', 'Pforzheim', 'TPH', 48.894152, 8.703099, 708),
('8000301', 'Plattling', 'Plattling', 'NPL', 48.779619, 12.86394, 85),
('8000302', 'Plochingen', 'Plochingen', 'TP', 48.71308, 9.41081, 208.8),
('8000304', 'Quakenbrück', 'Quakenbrück', 'HQ', 52.673943, 7.947819, 42.75),
('8000306', 'Rastatt', 'Rastatt', 'RRA', 48.860483, 8.215623, 187.95),
('8000307', 'Recklinghausen Hbf', 'Recklinghausen', 'ERE', 51.616359, 7.20349, 309.95),
('8000309', 'Regensburg Hbf', 'Regensburg', 'NRH', 49.011672, 12.099617, 721),
('8000310', 'Remagen', 'Remagen', 'KRE', 50.577215, 7.229779, 122.15),
('8000311', 'Remscheid-Lennep', 'Remscheid-Lennep', 'KRL', 51.190724, 7.252833, 187.25),
('8000312', 'Rendsburg', 'Rendsburg', 'AR', 54.302262, 9.671134, 171.75),
('8000313', 'Renningen', 'Renningen', 'TRX', 48.775121, 8.93235, 122.45),
('8000314', 'Reutlingen Hbf', 'Reutlingen', 'TRE', 48.496079, 9.209116, 609.9),
('8000315', 'Rheda-Wiedenbrück', 'Rheda -Wiedenbrück', 'ERDW', 51.857023, 8.28665, 89.1),
('8000316', 'Rheine', 'Rheine', 'HR', 52.276299, 7.434255, 243.1),
('8000317', 'Rheinhausen', 'Duisburg', 'KRH', 51.393507, 6.706484, 236),
('8000318', 'Rheydt Hbf', 'Mönchengladbach', 'KRY', 51.163027, 6.439564, 306),
('8000319', 'Rohrbach (Saar)', 'St. Ingbert', 'SRO', 49.276737, 7.157395, 49.8),
('8000320', 'Rosenheim', 'Rosenheim', 'MRO', 47.850018, 12.119202, 175.25),
('8000321', 'Rotenburg (Wümme)', 'Rotenburg', 'AROG', 53.112349, 9.390098, 68.35),
('8000322', 'Rottweil', 'Rottweil', 'TR', 48.165304, 8.639295, 136.55),
('8000323', 'Saarbrücken Hbf', 'Saarbrücken', 'SSH', 49.241065, 6.991021, 425.05),
('8000324', 'Boppard Süd', 'Boppard', 'KBPS', 50.230197, 7.595521, 14.4),
('8000325', 'Salzgitter-Ringelheim', 'Salzgitter -Ringelheim', 'HSRI', 52.038158, 10.31483, 63.5),
('8000326', 'Schifferstadt', 'Schifferstadt', 'RSD', 49.39291, 8.364945, 96.9),
('8000328', 'Schnabelwaid', 'Schnabelwaid', 'NSAW', 49.810453, 11.59566, 13.8),
('8000329', 'Schwäbisch Gmünd', 'Schwäbisch Gmünd', 'TSG', 48.801011, 9.787795, 212.1),
('8000330', 'Schwäbisch Hall-Hessental', 'Schwäbisch Hall', 'TSHT', 49.096732, 9.767373, 111.95),
('8000331', 'Andernach', 'Andernach', 'KAND', 50.434542, 7.404839, 151.25),
('8000332', 'Frankenthal Hbf', 'Frankenthal', 'RFT', 49.535567, 8.349702, 151.6),
('8000333', 'Hausach', 'Hausach', 'RHA', 48.284924, 8.181665, 63.25),
('8000334', 'Jübek', 'Jübek', 'AJ', 54.558782, 9.405438, 54.65),
('8000335', 'Leese-Stolzenau', 'Leese', 'HLST', 52.509469, 9.110127, 18.95),
('8000336', 'Leutkirch', 'Leutkirch', 'TLK', 47.826167, 10.015836, 51.1),
('8000337', 'Marburg (Lahn)', 'Marburg', 'FMBG', 50.819272, 8.775014, 250.25),
('8000338', 'Mindelheim', 'Mindelheim', 'MMH', 48.044917, 10.501626, 59.4),
('8000339', 'Mühlacker', 'Mühlacker', 'TM', 48.953192, 8.846101, 202.7),
('8000342', 'Weetzen', 'Ronnenberg', 'HWEZ', 52.298351, 9.635376, 99.35),
('8000343', 'Schöneck (Vogtl) Ferienpark', 'Schöneck', 'DSCF', 50.38957, 12.347044, 31.6),
('8000344', 'Wittingen', 'Wittingen', 'HWTT', 52.727291, 10.723174, 35.85),
('8000346', 'Borken (Westf)', 'Borken', 'EBK', 51.848962, 6.865279, 66.25),
('8000347', 'Glauburg-Stockheim', 'Glauburg', 'FSTM', 50.327056, 9.010123, 47.4),
('8000348', 'Stolberg (Rheinl) Hbf', 'Stolberg (Rheinl)', 'KST', 50.79448, 6.217478, 179.05),
('8000349', 'Offenbach (Main) Hbf', 'Offenbach (Main)', 'FO', 50.099264, 8.760743, 370.85),
('8000350', 'Alsfeld (Oberhess)', 'Alsfeld', 'FAFD', 50.750962, 9.264297, 50.3),
('8000351', 'Altenkirchen (Westerw)', 'Altenkirchen', 'KAK', 50.684418, 7.638257, 55.8),
('8000352', 'Bad Gandersheim', 'Bad Gandersheim', 'HBGM', 51.86737, 10.020236, 23.4),
('8000353', 'Balingen (Württ)', 'Balingen', 'TBG', 48.278469, 8.850307, 94.15),
('8000354', 'Bassum', 'Bassum', 'HBAS', 52.847388, 8.739924, 55.9),
('8000355', 'Bergheim (Erft)', 'Bergheim', 'KBEE', 50.951706, 6.646302, 111.25),
('8000356', 'Villingen-Schwenningen Eisstadion', 'Villingen-Schwenningen', 'RVLE', 48.052772, 8.528553, 67.4),
('8000357', 'Bierbach', 'Blieskastel', 'SBI', 49.26189, 7.282011, 22.2),
('8000358', 'Bochum-Langendreer', 'Bochum', 'EBLA', 51.477992, 7.323645, 173.15),
('8000359', 'Bodenheim', 'Bodenheim', 'FBOD', 49.929585, 8.312491, 45.8),
('8000360', 'Bürstadt', 'Bürstadt', 'FBUE', 49.645769, 8.458188, 110.3),
('8000362', 'Dieburg', 'Dieburg', 'FDI', 49.90369, 8.839795, 77.55),
('8000363', 'Dieringhausen', 'Gummersbach-Dieringhausen', 'KDI', 50.98542, 7.542483, 110.55),
('8000364', 'Vienenburg', 'Vienenburg', 'HVBG', 51.955034, 10.562174, 92.65),
('8000365', 'Dombühl', 'Dombühl', 'NDB', 49.25211, 10.298523, 17.25),
('8000366', 'Villingen (Schwarzw)', 'Villingen-Schwenningen', 'RVL', 48.058022, 8.465261, 185.55),
('8000367', 'Duisburg-Meiderich Süd', 'Duisburg', 'EDME', 51.468831, 6.780191, 223.75),
('8000368', 'Wabern (Bz Kassel)', 'Wabern', 'FWAB', 51.103134, 9.35804, 85.2),
('8000369', 'Eberbach', 'Eberbach', 'REA', 49.465768, 8.984152, 99.8),
('8000370', 'Ehrang', 'Trier-Ehrang', 'SEG', 49.802029, 6.685808, 103.6),
('8000371', 'Einöd (Saar)', 'Homburg-Einöd', 'SEI', 49.266663, 7.321916, 22.2),
('8000372', 'Enkenbach', 'Enkenbach', 'SENK', 49.489933, 7.899501, 47.6),
('8000374', 'Freinsheim', 'Freinsheim', 'RFHM', 49.501493, 8.205192, 53.4),
('8000375', 'Gau Algesheim', 'Gau Algesheim', 'FGAL', 49.961432, 8.016065, 110.45),
('8000376', 'Germersheim', 'Germersheim', 'RGE', 49.225402, 8.365282, 77.55),
('8000377', 'Weinheim (Bergstr)', 'Weinheim', 'RWE', 49.553302, 8.665351, 330.25),
('8000378', 'Wemmetsweiler Rathaus', 'Merchweiler', 'SWR', 49.369521, 7.085936, 33),
('8000379', 'Wittlich Hbf', 'Wittlich', 'SWIH', 49.973121, 6.943557, 106.9),
('8000380', 'Goldshöfe', 'Aalen-Goldshöfe', 'TGL', 48.894221, 10.128254, 46.2),
('8000382', 'Gronau (Westf)', 'Gronau (Westf)', 'EGRN', 52.215107, 7.022436, 63.95),
('8000383', 'Wetzlar', 'Wetzlar', 'FWR', 50.565631, 8.503819, 231.55),
('8000384', 'Groß Umstadt-Wiebelsbach', 'Groß Umstadt', 'FWH', 49.833425, 8.940854, 60.75),
('8000385', 'Gunzenhausen', 'Gunzenhausen', 'NGUN', 49.120444, 10.755463, 71.9),
('8000386', 'Haiger', 'Haiger', 'FHG', 50.741352, 8.220657, 59.65),
('8000387', 'Hergatz', 'Hergatz', 'MHGZ', 47.64681, 9.827382, 56.55),
('8000388', 'Hilden', 'Hilden', 'KHI', 51.16702, 6.922006, 151.3),
('8000389', 'Hochdorf (b Horb)', 'Eutingen im Gäu', 'THF', 48.482485, 8.724052, 56.25),
('8000390', 'Hochneukirch', 'Jüchen', 'KHOK', 51.103293, 6.466316, 61.35),
('8000391', 'Holzminden', 'Holzminden', 'HHZM', 51.820268, 9.453743, 48.9),
('8000392', 'Holzwickede', 'Holzwickede', 'EHZW', 51.504767, 7.619647, 114.65),
('8000393', 'Villingen-Schwenningen Hammerstatt', 'Villingen-Schwenningen', 'RVLH', 48.060175, 8.546922, 60.35),
('8000400', 'Hungen', 'Hungen', 'FHUG', 50.478055, 8.89279, 38.4),
('8000402', 'Karthaus', 'Konz', 'SKU', 49.71034, 6.596854, 50.4),
('8000404', 'Aachen West', 'Aachen', 'KAW', 50.78036, 6.070715, 311.4),
('8000406', 'Aachen-Rothe Erde', 'Aachen', 'KARE', 50.770202, 6.116475, 316.5),
('8000409', 'Kempen (Niederrhein)', 'Kempen', 'KKEM', 51.367564, 6.425549, 83.95),
('8000410', 'Abensberg', 'Abensberg', 'MABG', 48.819456, 11.84662, 39.8),
('8000412', 'Achern', 'Achern', 'RAH', 48.63399, 8.065324, 70.5),
('8000413', 'Achim', 'Achim', 'HACH', 53.01599, 9.030447, 93.5),
('8000414', 'Achmer', 'Bramsche-Achmer', 'HAMR', 52.390479, 7.94216, 45.05),
('8000416', 'Achterwehr', 'Achterwehr', 'AACW', 54.314913, 9.964024, 35.1),
('8000418', 'Adelebsen', 'Adelebsen', 'HADB', 51.57769, 9.760044, 51.35),
('8000419', 'Adelschlag', 'Adelschlag', 'MAD', 48.840759, 11.211443, 42.4),
('8000420', 'Adelsdorf (Mittelfr)', 'Neuhof a.d.Zenn', 'NADM', 49.474944, 10.687041, 34.7),
('8000423', 'Adelsheim Nord', 'Osterburken', 'RADN', 49.42149, 9.392754, 36.9),
('8000424', 'Adelsheim Ost', 'Adelsheim', 'TAD', 49.403123, 9.395127, 28.05),
('8000427', 'Kirchen', 'Kirchen (Sieg)', 'EKIR', 50.806576, 7.880509, 82.25),
('8000431', 'Affaltrach', 'Obersulm', 'TAF', 49.137832, 9.379012, 38.7),
('8000433', 'Agatharied', 'Hausham', 'MAGD', 47.765606, 11.824472, 35.35),
('8000434', 'Agathenburg', 'Agathenburg', 'AABG', 53.564111, 9.531244, 47.2),
('8000435', 'Kirchhain (Bz Kassel)', 'Kirchhain', 'FKIH', 50.823779, 8.921399, 90),
('8000436', 'Aha', 'Schluchsee', 'RA', 47.833224, 8.134349, 16.4),
('8000437', 'Ahaus', 'Ahaus', 'EAHS', 52.081681, 7.016453, 54.15),
('8000440', 'Schnega', 'Schnega', 'HSCG', 52.869058, 10.890386, 15.15),
('8000441', 'Ahlen (Westf)', 'Ahlen', 'EAHL', 51.761062, 7.895488, 111.55),
('8000442', 'Ahlhorn', 'Ahlhorn', 'HAHO', 52.899321, 8.209429, 34.4),
('8000443', 'Ahlten (Han)', 'Lehrte', 'HALT', 52.376062, 9.904613, 50.9),
('8000445', 'Soltendieck', 'Soltendieck', 'HSDK', 52.874209, 10.761416, 17.55),
('8000446', 'Ahrensburg', 'Ahrensburg', 'AAHR', 53.669171, 10.236206, 167.55),
('8000448', 'Ahrweiler', 'Bad Neuenahr-Ahrweiler', 'KAH', 50.546544, 7.107071, 104.95),
('8000449', 'Ahrweiler Markt', 'Bad Neuenahr-Ahrweiler', 'KAHM', 50.544228, 7.094229, 71.05),
('8000452', 'Aichach', 'Aichach', 'MAI', 48.461117, 11.122721, 52),
('8000453', 'Freiburg Messe/Universität', 'Freiburg', 'RFMU', 48.012918, 7.832668, 244.35),
('8000454', 'Aichstetten', 'Aichstetten', 'TAI', 47.887884, 10.07494, 29.9),
('8000456', 'Tuttlingen Nord', 'Tuttlingen', 'TTUN', 47.992605, 8.823737, 28.3),
('8000459', 'Ainring', 'Ainring', 'MAIN', 47.815033, 12.964501, 28.45),
('8000462', 'Münster-Albachten', 'Münster-Albachten', 'EABT', 51.914576, 7.528197, 44.1),
('8000463', 'Albbruck', 'Albbruck', 'RAL', 47.592235, 8.131774, 42.75),
('8000464', 'Albersdorf', 'Albersdorf', 'AAL', 54.14632, 9.292151, 21.45),
('8000466', 'Albersweiler (Pfalz)', 'Albersweiler', 'RAR', 49.21847, 8.024464, 34.85),
('8000468', 'Albig', 'Albig', 'FAG', 49.771375, 8.116579, 51.5),
('8000471', 'Albshausen', 'Solms', 'FALS', 50.545716, 8.434869, 37.6),
('8000473', 'Albstadt-Ebingen', 'Albstadt', 'TAE', 48.21029, 9.026962, 109.4),
('8000474', 'Albstadt-Laufen Ort', 'Albstadt', 'TALO', 48.222859, 8.917316, 26.25),
('8000475', 'Albstadt-Lautlingen', 'Albstadt', 'TALT', 48.213638, 8.95462, 25.25),
('8000477', 'Aldekerk', 'Kerken', 'KALK', 51.435759, 6.412542, 53.15),
('8000479', 'Kitzingen', 'Kitzingen', 'NKN', 49.732497, 10.155214, 65.1),
('8000480', 'Ahrensburg-Gartenholz', 'Ahrensburg', 'AAHG', 53.688482, 10.251786, 66.65),
('8000481', 'Aldingen', 'Aldingen', 'TALD', 48.095845, 8.713033, 43.25),
('8000482', 'Aletshausen', 'Aletshausen', 'MALH', 48.201313, 10.383631, 13.8),
('8000483', 'Alfeld (Leine)', 'Alfeld', 'HALF', 51.981417, 9.817779, 85.15),
('8000488', 'Algermissen', 'Algermissen', 'HALG', 52.2519634, 9.96665955, 33.7),
('8000489', 'Aligse', 'Lehrte', 'HALI', 52.403462, 9.979349, 44.75),
('8000491', 'Altenglan', 'Altenglan', 'SALG', 49.548643, 7.461841, 39.85),
('8000492', 'Allendorf (Dillkr)', 'Haiger', 'FADD', 50.743811, 8.185486, 16.85),
('8000495', 'Alfter-Impekoven', 'Alfter', 'KALI', 50.711016, 7.019831, 69.3)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8000496', 'Allensbach', 'Allensbach', 'RAB', 47.714464, 9.068852, 82.1),
('8000498', 'Allersberg (Rothsee)', 'Allersberg', 'NALB', 49.262131, 11.212573, 34.1),
('8000499', 'Allmendingen', 'Allmendingen', 'TALL', 48.327734, 9.722382, 49.6),
('8000500', 'Alpen', 'Alpen', 'KALP', 51.583392, 6.518041, 43.15),
('8000501', 'Alpirsbach', 'Alpirsbach', 'RALP', 48.343809, 8.398251, 33.95),
('8000503', 'Biblis', 'Biblis', 'FBL', 49.688881, 8.450413, 72),
('8000504', 'Altdorf West', 'Altdorf (b. Nürnberg)', 'NADW', 49.391146, 11.341467, 47.8),
('8000505', 'Alsenz', 'Alsenz', 'SAZ', 49.727495, 7.817189, 37.25),
('8000506', 'Alsheim', 'Alsheim', 'FAHM', 49.765528, 8.342462, 34.5),
('8000508', 'Altbach', 'Altbach', 'TACH', 48.720393, 9.382384, 49.95),
('8000509', 'Altdorf (b Nürnberg)', 'Altdorf (b. Nürnberg)', 'NAD', 49.390006, 11.35353, 41.35),
('8000511', 'Alte Veste', 'Fürth', 'NAVE', 49.454322, 10.972363, 47.55),
('8000512', 'Alte Wöhr', 'Hamburg', 'AAW', 53.59793, 10.035415, 412.05),
('8000513', 'Altena (Westf)', 'Altena', 'EALN', 51.301981, 7.668808, 133.35),
('8000514', 'Altenahr', 'Altenahr', 'KALT', 50.515652, 6.989707, 29.8),
('8000515', 'Altenau (Bay)', 'Saulgrub', 'MALT', 47.648365, 11.017375, 36.15),
('8000517', 'Altenbamberg', 'Altenbamberg', 'SAB', 49.786857, 7.830745, 26.45),
('8000518', 'Altenberge', 'Altenberge', 'EABG', 52.052258, 7.481303, 50.7),
('8000520', 'Felsberg-Altenbrunslar', 'Felsberg', 'FABL', 51.165227, 9.445462, 25.2),
('8000522', 'Hude', 'Hude', 'HHUD', 53.109429, 8.460956, 91.3),
('8000524', 'Altenerding', 'Erding', 'MANE', 48.293572, 11.901744, 126.3),
('8000525', 'Altenfeld (Rhön)', 'Gersfeld (Rhön)', 'FATF', 50.450898, 9.849726, 21),
('8000526', 'Altengörs', 'Neuengörs', 'AAT', 53.898696, 10.355554, 24.4),
('8000532', 'Lennestadt-Altenhundem', 'Lennestadt', 'EA', 51.104132, 8.071517, 92.35),
('8000534', 'Muhr am See', 'Muhr am See', 'NMS', 49.15436, 10.720493, 26.1),
('8000537', 'Altenseelbach', 'Neunkirchen', 'EASE', 50.783837, 7.992398, 26.55),
('8000538', 'Altenstadt (Hess)', 'Altenstadt', 'FAST', 50.283398, 8.943977, 51.75),
('8000539', 'Altenstadt (Iller)', 'Altenstadt', 'MASI', 48.161191, 10.109983, 27),
('8000540', 'Altenstadt (Waldnaab)', 'Altenstadt a. d. Waldnaab', 'NALW', 49.715679, 12.16487, 71.5),
('8000544', 'Altglashütten-Falkau', 'Feldberg-Altglashütten', 'RAT', 47.859392, 8.114113, 21.65),
('8000545', 'Althegnenberg', 'Althegnenberg', 'MAHB', 48.236374, 11.063003, 37.2),
('8000546', 'Altheim (Hess)', 'Münster', 'FAT', 49.923332, 8.890906, 38.05),
('8000547', 'Lauterecken-Grumbach', 'Lauterecken', 'SLKG', 49.653709, 7.59071, 36.75),
('8000553', 'Morschen-Altmorschen', 'Morschen', 'FAMO', 51.067275, 9.610756, 29.85),
('8000556', 'Altomünster', 'Altomünster', 'MAMT', 48.384918, 11.255133, 20.1),
('8000558', 'Alzey Süd', 'Alzey', 'FAZS', 49.738134, 8.118732, 25.8),
('8000559', 'Altshausen', 'Altshausen', 'TAT', 47.930711, 9.551478, 36.05),
('8000561', 'Altstädten (Allgäu)', 'Sonthofen', 'MATS', 47.48855, 10.280907, 38),
('8000562', 'Alttann', 'Wolfegg', 'TATN', 47.841214, 9.793037, 20.05),
('8000563', 'Lebach', 'Lebach', 'SLCH', 49.408332, 6.907231, 61.75),
('8000566', 'Amberg', 'Amberg', 'NAM', 49.447616, 11.862902, 189.4),
('8000569', 'Münster-Amelsbüren', 'Münster-Amelsbüren', 'EAML', 51.883662, 7.598897, 63.5),
('8000571', 'Lippstadt', 'Lippstadt', 'ELPP', 51.670687, 8.348785, 150.3),
('8000576', 'Ampfing', 'Ampfing', 'MAPF', 48.253949, 12.410919, 39.9),
('8000577', 'Amstetten (Württ)', 'Amstetten (Württ)', 'TAM', 48.578328, 9.872965, 44.05),
('8000578', 'Anderten-Misburg', 'Hannover-Anderten', 'HAMI', 52.369161, 9.861109, 67.2),
('8000579', 'Angermund', 'Düsseldorf', 'KANM', 51.330748, 6.781857, 87.4),
('8000580', 'Angersbach', 'Wartenberg', 'FANG', 50.63077, 9.44726, 33.65),
('8000582', 'Annweiler am Trifels', 'Annweiler am Trifels', 'RAN', 49.205386, 7.966149, 40.2),
('8000584', 'Anrath', 'Willich', 'KANR', 51.285536, 6.45023, 70),
('8000585', 'Langenlonsheim', 'Langenlonsheim', 'SLN', 49.901372, 7.899887, 37.65),
('8000586', 'Langwedel', 'Langwedel', 'HLGW', 52.977881, 9.194981, 54.55),
('8000588', 'Anwanden', 'Zirndorf', 'NAWN', 49.411692, 10.930396, 52.3),
('8000589', 'Anzefahr', 'Kirchhain', 'FAZ', 50.845731, 8.85959, 33.3),
('8000595', 'Nottuln-Appelhülsen', 'Nottuln-Appelhülsen', 'EAPH', 51.892139, 7.426334, 28.6),
('8000596', 'Appenweier', 'Appenweier', 'RAP', 48.541461, 7.97319, 102),
('8000597', 'Ardey', 'Fröndenberg (Ardey)', 'EARE', 51.481163, 7.727176, 27.95),
('8000599', 'Arfurt (Lahn)', 'Runkel', 'FAF', 50.406403, 8.211079, 26.25),
('8000601', 'Bad Münstereifel Arloff', 'Bad-Münstereifel', 'KARL', 50.597676, 6.786608, 33.95),
('8000602', 'Armsheim', 'Armsheim', 'FARM', 49.808372, 8.074113, 72.35),
('8000603', 'Arnbach', 'Schwabhausen', 'MANB', 48.34132, 11.344044, 34.65),
('8000605', 'Arnsberg (Westf)', 'Arnsberg', 'EARB', 51.405662, 8.067965, 61.75),
('8000606', 'Arnschwang', 'Arnschwang', 'NARG', 49.274608, 12.8116, 18.15),
('8000611', 'Arsbeck', 'Wegberg', 'KARS', 51.1519779, 6.20708227, 28.15),
('8000613', 'Arzberg (Oberfr)', 'Arzberg (Oberfr)', 'NAZ', 50.054633, 12.197692, 20.25),
('8000615', 'Mainz-Kastel', 'Wiesbaden', 'FMK', 50.00658, 8.283174, 358.9),
('8000618', 'Aschaffenburg Hochschule', 'Aschaffenburg', 'NAHF', 49.974445, 9.160416, 173.7),
('8000619', 'Aschaffenburg Süd', 'Aschaffenburg', 'NASU', 49.968465, 9.152586, 108.05),
('8000621', 'Aschau (Chiemgau)', 'Aschau', 'MASC', 47.779106, 12.325564, 15.9),
('8000623', 'Ascheberg (Westf)', 'Ascheberg', 'EASB', 51.782991, 7.600749, 24.6),
('8000624', 'Aschendorf', 'Papenburg', 'HASD', 53.052179, 7.337153, 26.95),
('8000625', 'Asselheim', 'Grünstadt', 'RASH', 49.57622, 8.161602, 40.65),
('8000627', 'Ashausen', 'Stelle', 'AASN', 53.368693, 10.145564, 34.7),
('8000630', 'Asperg', 'Asperg', 'TAX', 48.907359, 9.147797, 115.25),
('8000631', 'Neu-Edingen/Friedrichsfeld', 'Mannheim', 'RMF', 49.44867, 8.580125, 97.7),
('8000632', 'Assenheim (Oberhess)', 'Niddatal', 'FAS', 50.304939, 8.812462, 42.4),
('8000633', 'Aßlar', 'Aßlar', 'FAL', 50.588657, 8.462756, 37.45),
('8000634', 'Aßling (Oberbay)', 'Aßling', 'MAG', 47.989491, 11.993518, 45.05),
('8000635', 'Assmannshausen', 'Rüdesheim am Rhein', 'FAH', 49.985324, 7.867355, 37.35),
('8000638', 'Attendorn', 'Attendorn', 'EAT', 51.124644, 7.908493, 50.2),
('8000644', 'Moers', 'Moers', 'KMO', 51.451147, 6.641535, 206.2),
('8000647', 'Aue-Wingeshausen', 'Bad Berleburg', 'EAWN', 51.051785, 8.290085, 26),
('8000649', 'Auerbach (b Mosbach)', 'Elztal-Auerbach', 'RACH', 49.399563, 9.223276, 21.5),
('8000651', 'Auersmacher', 'Kleinblittersdorf', 'SAM', 49.143343, 7.044803, 20.1),
('8000653', 'Aufhausen (b Erding)', 'Erding', 'MAFE', 48.274365, 11.894375, 58.35),
('8000655', 'Aufhausen (Württ)', 'Bopfingen', 'TAUF', 48.85613, 10.317193, 33.15),
('8000657', 'Auggen', 'Auggen', 'RAUG', 47.789949, 7.586788, 30.45),
('8000658', 'Augsburg Haunstetterstraße', 'Augsburg', 'MAHA', 48.355285, 10.900985, 355.9),
('8000659', 'Augsburg Messe', 'Augsburg-Göggingen', 'MAGM', 48.338684, 10.886086, 106.75),
('8000660', 'Augsburg Morellstraße', 'Augsburg', 'MAMS', 48.355089, 10.892948, 106),
('8000661', 'Augsburg-Hochzoll', 'Augsburg', 'MAHZ', 48.352977, 10.943376, 333.85),
('8000662', 'Augsburg-Oberhausen', 'Augsburg', 'MAOB', 48.380772, 10.872533, 284.45),
('8000663', 'Monsheim', 'Monsheim', 'FMSH', 49.633666, 8.208162, 47.9),
('8000664', 'Augustfehn', 'Apen', 'HAUG', 53.22089, 7.759659, 47.05),
('8000667', 'Montabaur', 'Montabaur', 'FMT', 50.444834, 7.825333, 92.5),
('8000668', 'Aumenau', 'Villmar', 'FAUM', 50.400422, 8.249249, 28.15),
('8000669', 'Aumühle', 'Aumühle', 'AAH', 53.529853, 10.314672, 54.4),
('8000671', 'Auringen-Medenbach', 'Wiesbaden', 'FAM', 50.113608, 8.332093, 65.85),
('8000672', 'Außenried', 'Langdorf', 'NAUR', 49.015763, 13.181763, 19.1),
('8000674', 'Auw an der Kyll', 'Auw an der Kyll', 'SAUW', 49.903596, 6.614525, 27.1),
('8000675', 'Aying', 'Aying', 'MAY', 47.968762, 11.769578, 47.45),
('8000677', 'Hückelhoven-Baal', 'Hückelhoven-Baal', 'KBA', 51.0329743, 6.27280712, 69.5),
('8000678', 'Baar-Ebenhausen', 'Baar-Ebenhausen', 'MBAE', 48.6749376, 11.4600921, 35.85),
('8000681', 'Babstadt', 'Bad Rappenau', 'RBST', 49.240196, 9.060708, 25.65),
('8000683', 'Bacharach', 'Bacharach', 'FBCH', 50.056101, 7.769523, 55.25),
('8000685', 'Bachern', 'Bergkirchen', 'MBCN', 48.280159, 11.378716, 42.45),
('8000686', 'Bachheim', 'Löffingen', 'RBH', 47.862072, 8.399399, 17.55),
('8000687', 'Mülheim (Ruhr)-Styrum', 'Mülheim an der Ruhr', 'EMRY', 51.449203, 6.852636, 217.3),
('8000688', 'Neufahrn (Niederbay)', 'Neufahrn in Niederbayern', 'MNFR', 48.729884, 12.19046, 60.15),
('8000689', 'Bad Abbach', 'Bad Abbach', 'NBAB', 48.922732, 11.994322, 33.85),
('8000690', 'Bad Aibling', 'Bad Aibling', 'MBAI', 47.862028, 12.004157, 41.9),
('8000691', 'Bad Bergzabern', 'Bad Bergzabern', 'RBZB', 49.103209, 8.002787, 36.4),
('8000694', 'Bad Breisig', 'Bad Breisig', 'KBRE', 50.504218, 7.304564, 57),
('8000696', 'Bad Aibling Kurpark', 'Bad Aibling', 'MBAK', 47.857617, 12.013823, 36),
('8000697', 'Bad Driburg (Westf)', 'Bad Driburg', 'HBDG', 51.730323, 9.03081, 54.25),
('8000698', 'Bad Dürkheim', 'Bad Dürkheim', 'RBDH', 49.460633, 8.170701, 107.3),
('8000701', 'Bad Ems', 'Bad Ems', 'FEMS', 50.327652, 7.728637, 51.65),
('8000702', 'Bad Ems West', 'Bad Ems', 'FEMW', 50.330694, 7.706039, 50.85),
('8000704', 'Bad Friedrichshall-Kochendorf', 'Bad Friedrichshall', 'TBK', 49.2185642, 9.21098471, 80),
('8000706', 'Bad Wimpfen im Tal', 'Bad Wimpfen', 'TBWT', 49.229848, 9.187046, 35.2),
('8000707', 'Bad Griesbach', 'Bad Griesbach', 'RBGR', 48.448618, 8.230569, 13.5),
('8000708', 'Bad Dürkheim-Trift', 'Bad Dürkheim', 'RBDT', 49.466416, 8.193072, 40.8),
('8000711', 'Bad Hönningen', 'Bad Hönningen', 'KHGB', 50.513676, 7.310871, 54.3),
('8000712', 'Bad Homburg', 'Bad Homburg', 'FHO', 50.219904, 8.620624, 278.95),
('8000713', 'Bad Honnef (Rhein)', 'Bad Honnef', 'KHBD', 50.639772, 7.219533, 107.45),
('8000714', 'Bad Kissingen', 'Bad Kissingen', 'NBKI', 50.191547, 10.079885, 55.35),
('8000715', 'Bad König', 'Bad König', 'FKI', 49.738577, 9.001539, 45),
('8000716', 'Bad Kohlgrub', 'Bad Kohlgrub', 'MBKG', 47.668006, 11.058204, 35.4),
('8000717', 'Bad Kohlgrub Kurhaus', 'Bad Kohlgrub', 'MBKK', 47.670213, 11.039181, 42.9),
('8000718', 'Bad Krozingen', 'Bad Krozingen', 'RBKR', 47.919721, 7.697632, 116.9),
('8000721', 'Bad Liebenzell', 'Bad Liebenzell', 'TBLI', 48.772578, 8.734039, 41.8),
('8000725', 'Bad Münder (Deister)', 'Bad Münder am Deister', 'HMDD', 52.178192, 9.468062, 44.65),
('8000726', 'Bad Münster am Stein', 'Bad Münster am Stein', 'SBMS', 49.813426, 7.846989, 128.5),
('8000727', 'Bad Münstereifel', 'Bad Münstereifel', 'KMUE', 50.558914, 6.764369, 52.75),
('8000728', 'Bad Nauheim', 'Bad Nauheim', 'FBNA', 50.367904, 8.749334, 136.55),
('8000729', 'Bad Neuenahr', 'Bad Neuenahr', 'KNEB', 50.547765, 7.144304, 80),
('8000730', 'Bad Neustadt (Saale)', 'Bad Neustadt (Saale)', 'NBNE', 50.328127, 10.226134, 92.4),
('8000731', 'Bad Niedernau', 'Rottenburg', 'TBN', 48.460766, 8.896533, 34),
('8000732', 'Bad Oeynhausen', 'Bad Oeynhausen', 'HOY', 52.205398, 8.796523, 137.1),
('8000733', 'Bad Oeynhausen Süd', 'Bad Oeynhausen', 'HBOE', 52.197127, 8.801723, 36.2),
('8000734', 'Bad Peterstal', 'Bad Peterstal', 'RBPL', 48.428895, 8.201948, 20.75),
('8000735', 'Bad Pyrmont', 'Bad Pyrmont', 'HPRT', 51.974233, 9.272719, 75.15),
('8000736', 'Bad Rappenau', 'Bad Rappenau', 'RBRA', 49.237765, 9.101529, 57.5),
('8000737', 'Bad Reichenhall', 'Bad Reichenhall', 'MBRL', 47.731168, 12.881825, 67.35),
('8000738', 'Bad Reichenhall-Kirchberg', 'Bad Reichenhall', 'MBRK', 47.718538, 12.874001, 34.9),
('8000739', 'Bad Sachsa', 'Bad Sachsa', 'HSCH', 51.581944, 10.573211, 25.6),
('8000740', 'Bad Salzdetfurth', 'Bad Salzdetfurth', 'HBSA', 52.062635, 10.005595, 30.15),
('8000741', 'Bad Salzhausen', 'Nidda', 'FBSH', 50.418878, 8.980381, 31.15),
('8000742', 'Boppard-Bad Salzig', 'Boppard', 'KSAL', 50.205251, 7.635481, 29.35),
('8000743', 'Bad Salzschlirf', 'Bad Salzschlirf', 'FSF', 50.626935, 9.494484, 28.1),
('8000744', 'Bad Salzuflen', 'Bad Salzuflen', 'EBSU', 52.081628, 8.740428, 119.85),
('8000745', 'Bad Sassendorf', 'Bad Sassendorf', 'EBSA', 51.587168, 8.162439, 94.95),
('8000746', 'Bad Schussenried', 'Bad Schussenried', 'TBSC', 47.994033, 9.668497, 34.25),
('8000749', 'Bad Schwartau', 'Bad Schwartau', 'ASCH', 53.916276, 10.702722, 133.85),
('8000750', 'Bad Sebastiansweiler-Belsen', 'Mössingen', 'TBSB', 48.395566, 9.030023, 36.2),
('8000751', 'Bad Segeberg', 'Bad Segeberg', 'ASB', 53.933805, 10.308163, 106.3),
('8000752', 'Bad Soden (Taunus)', 'Bad Soden (Taunus)', 'FBSO', 50.143406, 8.504128, 89.15),
('8000753', 'Bad Sooden-Allendorf', 'Bad Soden-Allendorf', 'FBSD', 51.267974, 9.968696, 49.7),
('8000754', 'Bad St Peter Süd', 'Sankt Peter-Ording', 'APSD', 54.30501, 8.648041, 30),
('8000755', 'Bad St Peter-Ording', 'Sankt Peter-Ording', 'APO', 54.317293, 8.614736, 15.3),
('8000756', 'Bad Steben', 'Bad Steben', 'NBST', 50.365095, 11.64677, 17.8),
('8000757', 'Bad Teinach-Neubulach', 'Calw', 'TBT', 48.67847, 8.727148, 56.7),
('8000758', 'Bad Tölz', 'Bad Tölz', 'MBT', 47.760578, 11.57394, 61.85),
('8000759', 'Bad Salzdetfurth-Solebad', 'Bad Salzdetfurth-Detfurth', 'HBSK', 52.06994, 10.018916, 26.4),
('8000760', 'Bad Vilbel', 'Bad Vilbel', 'FVL', 50.188677, 8.73946, 207.85),
('8000761', 'Bad Vilbel Süd', 'Bad Vilbel', 'FVLS', 50.178696, 8.733477, 175.9),
('8000763', 'Bad Waldsee', 'Bad Waldsee', 'TBWA', 47.925244, 9.752274, 61.55),
('8000765', 'Bad Wimpfen', 'Bad Wimpfen', 'RBWF', 49.229744, 9.167297, 62.5),
('8000766', 'Bad Wimpfen-Hohenstadt', 'Bad Wimpfen', 'RBWH', 49.242537, 9.138753, 32.55),
('8000767', 'Bad Windsheim', 'Bad Windsheim', 'NBWI', 49.5066, 10.412942, 26.9),
('8000768', 'Bad Wörishofen', 'Bad Wörishofen', 'MBWH', 48.005711, 10.597875, 39.8),
('8000770', 'Bad Zwischenahn', 'Bad Zwischenahn', 'HZWI', 53.182547, 8.003123, 70.7),
('8000771', 'Baden-Baden Haueneberstein', 'Baden-Baden', 'RHEB', 48.811907, 8.209021, 32.7),
('8000772', 'Baddeckenstedt', 'Baddeckenstedt', 'HBAD', 52.08916, 10.228767, 56.05),
('8000773', 'Baden (Kr Verden)', 'Achim', 'HBDV', 53.007872, 9.081261, 45.35),
('8000774', 'Baden-Baden', 'Baden-Baden', 'RBB', 48.790327, 8.190831, 196.65),
('8000775', 'Baden-Baden Rebland', 'Baden-Baden', 'RBBL', 48.733844, 8.146572, 28.35),
('8000777', 'Bad Rappenau Kurpark', 'Bad Rappenau', 'RBPK', 49.240371, 9.113526, 31.95),
('8000778', 'Bäumenheim', 'Bäumenheim', 'MBHM', 48.680333, 10.809972, 34.2),
('8000779', 'Allermöhe', 'Hamburg', 'AALH', 53.490356, 10.158735, 174.15),
('8000780', 'Bahrenfeld', 'Hamburg', 'ABAF', 53.56006, 9.910778, 235.85),
('8000781', 'Baierbrunn', 'Baierbrunn', 'MBAB', 48.018741, 11.480027, 54.45),
('8000783', 'Baiersdorf', 'Baiersdorf', 'NBD', 49.656147, 11.036976, 58.05),
('8000784', 'Balbersdorf', 'Waffenbrunn (Balbersdorf)', 'NBAF', 49.29044, 12.683064, 12.45),
('8000785', 'Baldham', 'Vaterstetten', 'MBDH', 48.099256, 11.78678, 88.95),
('8000786', 'Balduinstein', 'Balduinstein', 'FBAD', 50.3473877, 7.96760917, 31.5),
('8000787', 'Balgheim', 'Balgheim', 'TBLH', 48.065886, 8.759892, 33.15),
('8000788', 'Balingen Süd', 'Balingen', 'TBGS', 48.269014, 8.846484, 59.05),
('8000792', 'Baltersweiler', 'Namborn', 'SBAL', 49.493785, 7.166538, 27.6),
('8000793', 'Balve', 'Balve', 'EBAV', 51.332594, 7.863071, 24.5),
('8000794', 'Bammental', 'Bammental', 'RBAM', 49.359588, 8.783685, 60.2),
('8000796', 'Banteln', 'Gronau OT Banteln', 'HBAN', 52.066264, 9.75033, 39.15),
('8000797', 'Bantorf', 'Barsinghausen', 'HBTF', 52.332253, 9.417771, 38.6),
('8000800', 'Norden', 'Norden', 'HNN', 53.588196, 7.218913, 54.7),
('8000801', 'Bardowick', 'Bardowick', 'ABAD', 53.290469, 10.371994, 38.35),
('8000802', 'Barbelroth', 'Barbelroth', 'RBRT', 49.104118, 8.070307, 21.6),
('8000804', 'Bargteheide', 'Bargteheide', 'ABAE', 53.7282, 10.269104, 122.95),
('8000805', 'Barmbek', 'Hamburg', 'ABAP', 53.587458, 10.044164, 852.9),
('8000807', 'Barnstorf (Han)', 'Barnstorf', 'HBNF', 52.707587, 8.510462, 28.6),
('8000808', 'Barnten', 'Nordstemmen OT Barnten', 'HBNT', 52.195498, 9.815279, 20.25),
('8000810', 'Barrien', 'Syke', 'HBAR', 52.946837, 8.818506, 25.1),
('8000812', 'Barsinghausen', 'Barsinghausen', 'HBGH', 52.30489, 9.467112, 97),
('8000815', 'Hemmoor', 'Hemmoor', 'AHEM', 53.684081, 9.165803, 53.1),
('8000818', 'Ochsenfurt', 'Ochsenfurt', 'NOF', 49.663043, 10.071776, 49.35),
('8000821', 'Batzenhäusle', 'Waldkirch', 'RBZE', 48.089064, 7.94108, 59.9),
('8000822', 'Batzhausen', 'Seubersdorf', 'NBH', 49.191364, 11.593033, 34.2),
('8000826', 'Baunach', 'Baunach', 'NBAU', 49.98909, 10.854115, 22.55),
('8000827', 'Bavendorf', 'Thomasburg', 'ABF', 53.187474, 10.629537, 11.55),
('8000830', 'Bayerisch Eisenstein', 'Bayerisch Eisenstein', 'NBEI', 49.12147, 13.2088017, 21.7),
('8000831', 'Bayerisch Gmain', 'Bayerisch Gmain', 'MBGM', 47.720375, 12.89507, 37.9),
('8000832', 'Leverkusen Chempark', 'Köln', 'KBAY', 51.011409, 6.996675, 175.7),
('8000834', 'Bayrischzell', 'Bayrischzell', 'MBZ', 47.6755453, 12.0111573, 13.1),
('8000840', 'Beckingen (Saar)', 'Beckingen (Saar)', 'SBE', 49.386881, 6.688021, 53.95),
('8000842', 'Bedburg-Hau', 'Bedburg-Hau', 'KBH', 51.758052, 6.173479, 57.4),
('8000846', 'Beelen', 'Beelen', 'EBEE', 51.92932, 8.116159, 33.4),
('8000850', 'Behringersdorf', 'Schwaig', 'NBEH', 49.481574, 11.198498, 36.55),
('8000851', 'Beienheim', 'Reichelsheim (Wetterau)', 'FBEI', 50.359131, 8.821022, 50.65),
('8000853', 'Opladen', 'Leverkusen', 'KOPL', 51.066175, 7.008775, 274.3),
('8000858', 'Beimerstetten', 'Beimerstetten', 'TBS', 48.480974, 9.976835, 57.05),
('8000859', 'Malsfeld-Beiseförth', 'Malsfeld-Beiseförth', 'FBEF', 51.083076, 9.55313, 29.3),
('8000860', 'Beldorf', 'Beldorf', 'ABE', 54.125266, 9.356217, 18),
('8000861', 'Bellheim Am Mühlbuckel', 'Bellheim', 'RBLN', 49.192639, 8.297626, 32.35),
('8000862', 'Bellenberg', 'Bellenberg', 'MBNB', 48.254645, 10.09039, 31.85),
('8000863', 'Bellheim', 'Bellheim', 'RBLH', 49.188303, 8.29456, 56.9),
('8000864', 'Bad Bellingen', 'Bad Bellingen', 'RBEL', 47.730804, 7.557601, 40.85),
('8000865', 'Bempflingen', 'Bempflingen', 'TBEM', 48.572364, 9.273425, 67.1),
('8000869', 'Benediktbeuern', 'Benediktbeuern', 'MBEN', 47.709121, 11.403051, 35.2),
('8000870', 'Bengel', 'Bengel', 'SBG', 50.010379, 7.05803, 28.55),
('8000871', 'Bennemühlen', 'Wedemark', 'HBML', 52.580993, 9.726836, 28.15),
('8000872', 'Bennigsen', 'Springe', 'HBEN', 52.240733, 9.666376, 58.15),
('8000873', 'Benningen (Neckar)', 'Benningen am Neckar', 'TBEN', 48.943614, 9.244504, 63.45),
('8000875', 'Ottweiler (Saar)', 'Ottweiler (Saar)', 'SOTW', 49.402337, 7.166133, 70.2),
('8000876', 'Pirmasens Nord', 'Thaleischweiler-Fröschen', 'SPSN', 49.259218, 7.604401, 63.4),
('8000877', 'Bensheim-Auerbach', 'Bensheim', 'FBAU', 49.701557, 8.613366, 68.2),
('8000879', 'Bad Bentheim', 'Bad Bentheim', 'HBTH', 52.30985, 7.158539, 57.75),
('8000880', 'Radolfzell', 'Radolfzell', 'RRZ', 47.735873, 8.968984, 169.75),
('8000882', 'Beratzhausen', 'Beratzhausen', 'NBE', 49.092846, 11.807853, 52.25),
('8000885', 'Berchtesgaden Hbf', 'Berchtesgaden', 'MBG', 47.626688, 12.999058, 38.9),
('8000887', 'Recklinghausen Süd', 'Recklinghausen-Süd', 'ERES', 51.562965, 7.195754, 72.3),
('8000888', 'Bergen (Oberbay)', 'Bergen', 'MBE', 47.82527, 12.592846, 36.15),
('8000889', 'Bergenweiler', 'Sontheim an der Brenz', 'TBER', 48.576297, 10.272879, 17.55),
('8000890', 'Berg (Pfalz)', 'Berg', 'RBRG', 48.980676, 8.212761, 23.9),
('8000891', 'Schlüchtern', 'Schlüchtern', 'FSUE', 50.341177, 9.510039, 56.9),
('8000892', 'Berghausen', 'Bad Berleburg', 'EBGA', 51.033036, 8.35001, 21.5),
('8000894', 'Berghausen (Pfalz)', 'Römerberg', 'RBGP', 49.295449, 8.406173, 46.65),
('8000899', 'Bergisch Gladbach', 'Bergisch Gladbach', 'KBGG', 50.991461, 7.124553, 222.75),
('8000902', 'Bergtheim', 'Bergtheim', 'NBHM', 49.8993, 10.076473, 31.3),
('8000904', 'Beringhausen', 'Marsberg', 'EBRH', 51.407771, 8.751414, 10.2),
('8000905', 'Beringstedt', 'Beringstedt', 'ABGS', 54.113667, 9.537501, 24.65),
('8000907', 'Bad Berleburg', 'Bad Berleburg', 'EBLB', 51.051197, 8.394109, 22.8),
('8000908', 'Berliner Tor', 'Hamburg', 'ABTS', 53.55287, 10.02463, 958.35),
('8000909', 'Bermatingen-Ahausen', 'Bermatingen', 'RBAH', 47.730488, 9.345157, 37.2),
('8000911', 'Bernau a. Chiemsee', 'Bernau a. Chiemsee', 'MBN', 47.816482, 12.380957, 30.65),
('8000913', 'Berne', 'Berne', 'HBER', 53.183779, 8.475368, 21.95),
('8000918', 'Bernried', 'Bernried', 'MBER', 47.861387, 11.283658, 35.95),
('8000919', 'Bersenbrück', 'Bersenbrück', 'HBBR', 52.551242, 7.942405, 36.2),
('8000921', 'Berzhahn', 'Berzhahn', 'FBEZ', 50.539891, 8.006031, 24.25),
('8000923', 'Besch', 'Perl-Besch', 'SBS', 49.504391, 6.372303, 22.2),
('8000925', 'Besigheim', 'Besigheim', 'TBE', 48.997723, 9.136645, 86.55),
('8000926', 'Besseringen', 'Merzig', 'SBES', 49.475974, 6.602559, 26.4),
('8000927', 'Bestwig', 'Bestwig', 'EBWG', 51.361913, 8.397839, 69.1),
('8000928', 'Bettmannsäge', 'Regen', 'NBMS', 48.997687, 13.186274, 24),
('8000932', 'Beuggen', 'Rheinfelden (Baden)', 'RBEU', 47.581906, 7.810915, 24.3),
('8000933', 'Beuron', 'Beuron', 'TBEU', 48.048791, 8.97189, 20.25),
('8000934', 'Beutelsbach', 'Weinstadt', 'TBTB', 48.810293, 9.386029, 70),
('8000935', 'Bad Bevensen', 'Bad Bevensen', 'ABVS', 53.078247, 10.574141, 45.8),
('8000941', 'Bexbach', 'Bexbach', 'SBX', 49.345698, 7.254456, 49.8),
('8000942', 'Biberach (Baden)', 'Biberach', 'RBI', 48.338388, 8.032762, 59.4),
('8000943', 'Biberach (Riß)', 'Biberach (Riß)', 'TBI', 48.101845, 9.793127, 191.4),
('8000944', 'Biberach Süd', 'Biberach (Riß)', 'TBIB', 48.087018, 9.803236, 27.9),
('8000945', 'Bichl', 'Bichl', 'MBIC', 47.723815, 11.408769, 42.95),
('8000948', 'Bickenbach (Bergstr)', 'Bickenbach', 'FBI', 49.759632, 8.603415, 79.95),
('8000951', 'Biebesheim', 'Biebesheim', 'FBBM', 49.781977, 8.473978, 49.6),
('8000953', 'Bielefeld Ost', 'Bielefeld', 'EBIO', 52.024013, 8.559416, 192.45),
('8000955', 'Bienenbüttel', 'Bienenbüttel', 'ABIL', 53.142127, 10.484714, 38.6),
('8000956', 'Bielefeld-Senne', 'Bielefeld', 'EBIS', 51.965118, 8.520335, 91.25),
('8000957', 'Bieren-Rödinghausen', 'Rödinghausen', 'HROE', 52.239275, 8.516964, 20.65),
('8000959', 'Bieringen', 'Rottenburg', 'TBIE', 48.449029, 8.860915, 33.55),
('8000961', 'Dortmund-Hörde', 'Dortmund', 'EDH', 51.487782, 7.500029, 400.3),
('8000962', 'Biessenhofen', 'Biessenhofen', 'MBIH', 47.829956, 10.640467, 61.5),
('8000963', 'Bietigheim (Baden)', 'Bietigheim', 'RBIE', 48.910587, 8.258045, 37.2),
('8000965', 'Bietingen', 'Gottmadingen', 'RBGN', 47.744017, 8.738915, 41.75),
('8000966', 'Bigge', 'Olsberg', 'EBIG', 51.358279, 8.475253, 49.45),
('8000967', 'Bildstock', 'Friedrichsthal', 'SBDS', 49.337325, 7.094341, 46.2),
('8000969', 'Billenhausen', 'Krumbach (Schwaben)', 'MBIN', 48.275562, 10.358162, 20.4),
('8000970', 'Billerbeck', 'Billerbeck', 'EBB', 51.981341, 7.297482, 41.95),
('8000971', 'Billwerder-Moorfleet', 'Hamburg', 'ABWM', 53.515589, 10.096658, 205.95),
('8000973', 'Binau', 'Binau', 'RBIN', 49.372589, 9.083631, 41.1),
('8000974', 'Bindlach', 'Bindlach', 'NBI', 49.98022, 11.603442, 38.45),
('8000975', 'Bingen-Gaulsheim', 'Bingen-Gaulsheim', 'FBGG', 49.967073, 7.950983, 92.3),
('8000976', 'Bingen (Rhein) Stadt', 'Bingen', 'FBGN', 49.969746, 7.902985, 136.8),
('8000977', 'Hagen-Vorhalle', 'Hagen', 'EHGV', 51.388224, 7.433726, 47.1),
('8000978', 'Binolen', 'Balve', 'EBIN', 51.371981, 7.859433, 21),
('8000983', 'Birkelbach', 'Erndtebrück', 'EBKB', 51.020694, 8.252865, 21.5),
('8000984', 'Birkenau', 'Birkenau', 'RBRK', 49.561039, 8.708359, 53.6),
('8000989', 'Birresborn', 'Birresborn', 'SBRB', 50.176411, 6.628884, 24),
('8000996', 'Maintal West', 'Maintal', 'FBMR', 50.140987, 8.805296, 52.95),
('8000997', 'Bischofswiesen', 'Bischofswiesen', 'MBI', 47.65189, 12.960141, 25.25),
('8000999', 'Bisingen', 'Bisingen', 'TBIS', 48.31277, 8.921035, 54.15),
('8001000', 'Bissendorf', 'Wedemark', 'HBSS', 52.522705, 9.748191, 40.95),
('8001002', 'Bittelbronn', 'Horb am Necker', 'TBIT', 48.444404, 8.589439, 23.3),
('8001003', 'Blaibach (Oberpf)', 'Blaibach', 'NBLA', 49.164028, 12.807925, 21.4),
('8001004', 'Blaichach (Allgäu)', 'Blaichach', 'MBLH', 47.543741, 10.258796, 46.3),
('8001005', 'Bitzfeld', 'Bretzfeld-Bitzfeld', 'TBIF', 49.187233, 9.453222, 39.45),
('8001006', 'Blankenberg (Sieg)', 'Hennef', 'KBLB', 50.768476, 7.348499, 31.95),
('8001007', 'Blankenese', 'Hamburg', 'AB', 53.564364, 9.814607, 322.65),
('8001008', 'Blankenheim (Wald)', 'Blankenheim', 'KBLH', 50.441871, 6.593504, 60),
('8001009', 'Blankenloch', 'Stutensee', 'RBAN', 49.066528, 8.464729, 110.65),
('8001013', 'Blaubeuren', 'Blaubeuren', 'TBL', 48.403815, 9.791979, 90.05),
('8001015', 'Blaustein', 'Blaustein', 'TBLS', 48.414596, 9.919326, 72.95),
('8001017', 'Bleibach', 'Gutach', 'RBLB', 48.124091, 8.004777, 48.9),
('8001018', 'Bleichenbach (Oberhess)', 'Ortenberg', 'FBLH', 50.320334, 9.051582, 34.45),
('8001027', 'Blieskastel-Lautzkirchen', 'Blieskastel', 'SBKL', 49.249192, 7.258191, 22.2),
('8001028', 'Blindheim', 'Blindheim', 'MBLM', 48.645095, 10.617933, 31.05),
('8001030', 'Wesel-Blumenkamp', 'Wesel', 'EBKP', 51.695217, 6.613118, 37.35),
('8001032', 'Bobenheim', 'Bobenheim', 'RBOB', 49.588139, 8.35032, 45.35),
('8001033', 'Bobingen', 'Bobingen', 'MBOB', 48.266373, 10.837891, 129.3),
('8001034', 'Bobstadt', 'Bürstadt', 'FBST', 49.663251, 8.451786, 45.2),
('8001035', 'Bochum-Riemke', 'Bochum', 'EBGZ', 51.5178, 7.205275, 46.6),
('8001038', 'Bochum-Dahlhausen', 'Bochum', 'EBDA', 51.426358, 7.140842, 83.2),
('8001039', 'Bochum-Ehrenfeld', 'Bochum', 'EBOE', 51.472117, 7.20915, 81.9),
('8001043', 'Bockenheim-Kindenheim', 'Bockenheim', 'RBOK', 49.6069522, 8.1880331, 29.7),
('8001045', 'Hamm-Bockum-Hövel', 'Hamm', 'EBCK', 51.704809, 7.774547, 69.8),
('8001046', 'Bodelsberg', 'Sulzberg', 'MBOD', 47.678113, 10.411092, 23.25),
('8001047', 'Bodelshausen', 'Bodelshausen', 'TBOD', 48.383369, 8.990601, 49.6),
('8001048', 'Bodenburg', 'Bad Salzdetfurth', 'HBBU', 52.031121, 10.00133, 20.25),
('8001049', 'Bad Bodendorf', 'Sinzig', 'KBOD', 50.556266, 7.217217, 57.6),
('8001050', 'Bodenfelde', 'Bodenfelde', 'HBOF', 51.637209, 9.561667, 37.7),
('8001051', 'Bodenmais', 'Bodenmais', 'NBMA', 49.070419, 13.101078, 24),
('8001052', 'Bad Bodenteich', 'Bad Bodenteich', 'HBOD', 52.834275, 10.673371, 30.65),
('8001054', 'Bodenwöhr Nord', 'Bodenwöhr', 'NBOE', 49.278381, 12.325948, 26.85),
('8001055', 'Böblingen', 'Böblingen', 'TBO', 48.687758, 9.004128, 352.2),
('8001057', 'Böhl-Iggelheim', 'Böhl-Iggelheim', 'RBOE', 49.379831, 8.303602, 42.45),
('8001058', 'Böhmhof', 'Bodenmais', 'NBHF', 49.052101, 13.11088, 24.1),
('8001059', 'Böhringen-Rickelshausen', 'Radolfzell', 'RBER', 47.748732, 8.926651, 57),
('8001061', 'Bönen', 'Bönen', 'EBEO', 51.598015, 7.757296, 57.35),
('8001063', 'Börßum', 'Börßum', 'HBSM', 52.060463, 10.568935, 68.9),
('8001065', 'Senden-Bösensell', 'Senden-Bösensell', 'EBSL', 51.90703, 7.487687, 28.1),
('8001066', 'Bösperde', 'Menden (Sauerland)', 'EBSP', 51.45894, 7.774233, 61.2),
('8001069', 'Bogen', 'Bogen', 'NBO', 48.910594, 12.686141, 25.25),
('8001071', 'Bohmte', 'Bohmte', 'HBOM', 52.361632, 8.307525, 33.65),
('8001072', 'Boisheim', 'Viersen', 'KBOI', 51.274323, 6.274591, 40.65),
('8001080', 'Bondorf (b Herrenberg)', 'Bondorf', 'TBD', 48.523552, 8.827662, 106.5),
('8001081', 'Bonn Helmholtzstraße', 'Bonn', 'KBHH', 50.721844, 7.052615, 106.2),
('8001082', 'Bonn-Bad Godesberg', 'Bonn', 'KBBG', 50.683927, 7.159555, 519.8),
('8001083', 'Bonn-Beuel', 'Bonn', 'KBB', 50.738476, 7.127657, 182.2),
('8001084', 'Bonn-Duisdorf', 'Bonn', 'KBD', 50.716475, 7.042548, 214.7),
('8001085', 'Bonn-Mehlem', 'Bonn', 'KBM', 50.669153, 7.181342, 199.5),
('8001086', 'Bonn-Oberkassel', 'Bonn', 'KBO', 50.715073, 7.1593, 166.65),
('8001088', 'Bonn-Endenich Nord', 'Bonn', 'KBEC', 50.73559, 7.062211, 125.55),
('8001089', 'Bookholzberg', 'Ganderkesee', 'HBHB', 53.099112, 8.532556, 44.4),
('8001090', 'Bopfingen', 'Bopfingen', 'TBP', 48.855153, 10.351707, 54.55),
('8001091', 'Bonn UN Campus', 'Bonn', 'KBUN', 50.71454, 7.11801, 223.5),
('8001092', 'Bordesholm', 'Bordesholm', 'ABRD', 54.174373, 10.043711, 81.95),
('8001093', 'Borgeln', 'Welver-Borgeln', 'EBOR', 51.598265, 8.032033, 44.4),
('8001095', 'Borgholzhausen', 'Borgholzhausen', 'EBHS', 52.085229, 8.266579, 44.35),
('8001096', 'Steinfurt-Borghorst', 'Steinfurt-Borghorst', 'EBGO', 52.118737, 7.397539, 47.6),
('8001097', 'Bork (Westf)', 'Selm (Bork)', 'EBOK', 51.66933, 7.456308, 22.2),
('8001098', 'Borken (Hess)', 'Borken (Hessen)', 'FBOK', 51.050684, 9.277, 47.25),
('8001104', 'Borsdorf (Hess)', 'Nidda', 'FBO', 50.42941, 8.975223, 26.9),
('8001106', 'Wildeck-Bosserode', 'Wildeck-Bosserode', 'FBOS', 50.945697, 9.993002, 23.35),
('8001107', 'Bottrop-Boy', 'Bottrop', 'EBTB', 51.537163, 6.967729, 120.25),
('8001108', 'Bottrop-Vonderort', 'Bottrop', 'EBTV', 51.501728, 6.912294, 48.55),
('8001110', 'Bous (Saar)', 'Bous (Saar)', 'SBO', 49.275979, 6.792639, 81.45),
('8001111', 'Boxberg-Wölchingen', 'Boxberg', 'TBOX', 49.485596, 9.640048, 33.45),
('8001112', 'Brachbach', 'Mudersbach', 'EBRB', 50.821987, 7.941492, 71),
('8001113', 'Brachelen', 'Hückelhoven', 'KBRC', 51.007824, 6.231463, 35.1),
('8001118', 'Brake (b Bielefeld)', 'Bielefeld', 'EBRA', 52.069653, 8.604914, 77.95),
('8001120', 'Brake (Unterweser)', 'Brake', 'HBKE', 53.328817, 8.48135, 36),
('8001121', 'Brakel (Kr Höxter)', 'Brakel', 'HBKH', 51.712165, 9.1832, 111.4),
('8001122', 'Bramsche', 'Bramsche', 'HBRM', 52.410879, 7.975007, 76.55),
('8001123', 'Bramstedt (b Syke)', 'Bassum', 'HBRA', 52.871611, 8.786024, 23.35),
('8001129', 'Brannenburg', 'Brannenburg', 'MBB', 47.741354, 12.106464, 29.6),
('8001130', 'Braubach', 'Braubach', 'KBRB', 50.27414, 7.643187, 42.85),
('8001131', 'Bretten-Ruit', 'Bretten', 'RBTI', 49.009462, 8.722058, 42.6),
('8001132', 'Leun/Braunfels', 'Leun', 'FBFS', 50.539915, 8.366902, 42.05),
('8001134', 'Braunschweig-Gliesmarode', 'Braunschweig', 'HGLI', 52.275721, 10.551499, 112.9),
('8001135', 'Brebach', 'Saarbrücken', 'SBA', 49.215859, 7.029176, 104.55),
('8001136', 'Bredenbek', 'Bredenbek', 'ABRB', 54.315112, 9.867004, 34.35),
('8001137', 'Bredelar', 'Marsberg', 'EBDL', 51.41917, 8.776566, 27.55),
('8001138', 'Bretten-Rechberg', 'Bretten', 'RBTN', 49.032596, 8.701614, 122.25),
('8001139', 'Bredstedt', 'Bredstedt', 'ABST', 54.621166, 8.970336, 47.1),
('8001143', 'Breisach', 'Breisach', 'RBRS', 48.026918, 7.58935, 55.6),
('8001147', 'Breitenbrunn (Schwab)', 'Breitenbrunn', 'MBRN', 48.138586, 10.408505, 13.8),
('8001149', 'Breitengüßbach', 'Breitengüßbach', 'NBG', 49.96683, 10.887135, 74.15),
('8001153', 'Breitscheidt (Kr Altenkirchen)', 'Breitscheidt', 'KBRS', 50.748435, 7.661486, 33.8),
('8001155', 'Bremen Neustadt', 'Bremen', 'HBN', 53.075782, 8.785808, 113.9),
('8001156', 'Bremen-Burg', 'Bremen', 'HBB', 53.160288, 8.704773, 214.65),
('8001157', 'Bremen-Hemelingen', 'Bremen', 'HBHM', 53.054572, 8.886759, 104.55),
('8001159', 'Bremen-Lesum', 'Bremen', 'HBL', 53.170716, 8.686152, 146.85),
('8001160', 'Bremen-Mahndorf', 'Bremen', 'HBM', 53.039762, 8.944627, 162.8),
('8001161', 'Bremen-Oberneuland', 'Bremen', 'HBON', 53.087038, 8.938511, 68.5),
('8001162', 'Bremen-Oslebshausen', 'Bremen', 'HBOS', 53.135298, 8.740801, 136.05),
('8001163', 'Bremen-Schönebeck', 'Bremen', 'HBSC', 53.1728, 8.649481, 110.05),
('8001164', 'Bremen-Sebaldsbrück', 'Bremen', 'HBHS', 53.061355, 8.887383, 256.45),
('8001165', 'Bremen-St Magnus', 'Bremen', 'HBMG', 53.17158, 8.669732, 113.5),
('8001166', 'Bremen-Vegesack', 'Bremen', 'HBV', 53.169716, 8.629968, 174.9),
('8001167', 'Bremen-Walle', 'Bremen', 'HBWA', 53.103792, 8.786241, 217.25),
('8001168', 'Bremerhaven-Lehe Pbf', 'Bremerhaven', 'HBHL', 53.566324, 8.600657, 67.75),
('8001170', 'Bremerhaven-Wulsdorf', 'Bremerhaven', 'HBWU', 53.508596, 8.611934, 89.75)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8001174', 'Wehr-Brennet', 'Wehr-Brennet', 'RBN', 47.58092, 7.910525, 40.7),
('8001176', 'Brettorf', 'Dötlingen', 'HBRT', 52.967127, 8.44697, 23.4),
('8001177', 'Bretzenheim (Nahe)', 'Bretzenheim', 'SBRH', 49.874587, 7.898692, 45.15),
('8001178', 'Bretzfeld', 'Bretzfeld', 'TBZ', 49.172741, 9.440302, 52.95),
('8001179', 'Krumbach (Schwab) Schule', 'Krumbach', 'MKRS', 48.23542, 10.361165, 14.1),
('8001180', 'Nettetal-Breyell', 'Nettetal', 'KBRY', 51.294615, 6.241174, 52.75),
('8001182', 'Brilon Stadt', 'Brilon', 'EBRS', 51.39906, 8.575287, 29.6),
('8001183', 'Ostbevern', 'Ostbevern', 'EBRO', 52.070117, 7.809287, 53.5),
('8001185', 'Brockhöfe', 'Wriedel', 'HBRO', 53.002117, 10.258499, 14.95),
('8001186', 'Brohl', 'Brohl', 'KBRO', 50.481429, 7.332639, 36.7),
('8001188', 'Lengede-Broistedt', 'Lengede', 'HBST', 52.197022, 10.320695, 39.9),
('8001190', 'Brokstedt', 'Brokstedt', 'ABRS', 53.990086, 9.823806, 27.8),
('8001191', 'Lörrach-Brombach/Hauingen', 'Lörrach', 'RBRM', 47.637611, 7.695207, 121.3),
('8001196', 'Bruchenbrücken', 'Friedberg (Hess.)', 'FBB', 50.301965, 8.788402, 46.15),
('8001198', 'Bruchhausen (b Ettlingen)', 'Ettlingen', 'RBRH', 48.923992, 8.373975, 71.65),
('8001199', 'Bruchköbel', 'Bruchköbel', 'FBK', 50.186189, 8.919293, 113.9),
('8001200', 'Bruchmühlbach-Miesau', 'Bruchmühlbach-Miesau', 'SBUM', 49.385343, 7.443979, 58.05),
('8001201', 'Bruchmühlen', 'Melle', 'HBUE', 52.204598, 8.448636, 23.4),
('8001203', 'Bruckberg', 'Bruckberg', 'MBR', 48.515979, 11.997782, 24.7),
('8001205', 'Brucken', 'Lenningen', 'TBRU', 48.573918, 9.453061, 32.3),
('8001207', 'Bruckmühl', 'Bruckmühl', 'MBRM', 47.8808225, 11.9155312, 41.75),
('8001209', 'Ahrbrück', 'Ahrbrück', 'KBRU', 50.489679, 6.972391, 20.85),
('8001212', 'Bruchsal Sportzentrum', 'Bruchsal', 'RBRP', 49.135443, 8.589941, 42.9),
('8001213', 'Lüdenscheid Brügge (Westf)', 'Lüdenscheid', 'EBRU', 51.20792, 7.571086, 75.1),
('8001214', 'Bruchsal am Mantel', 'Bruchsal', 'RBMT', 49.141181, 8.56327, 35.6),
('8001215', 'Brühl', 'Brühl', 'KBR', 50.829249, 6.912718, 151.2),
('8001221', 'Bubach', 'Eppelborn', 'SBB', 49.411024, 6.94821, 25.8),
('8001223', 'Bubenreuth', 'Bubenreuth', 'NBTH', 49.629542, 11.011994, 77.6),
('8001225', 'Buchbrunn-Mainstockheim', 'Buchbrunn-Mainstockheim', 'NBM', 49.763284, 10.145179, 34.75),
('8001229', 'Buchenau (Oberbay)', 'Fürstenfeldbruck', 'MBAU', 48.160277, 11.224497, 128.8),
('8001231', 'Buchenhain', 'Baierbrunn', 'MBHA', 48.031255, 11.497442, 53.55),
('8001234', 'Buchholz (Baden)', 'Waldkirch', 'RBU', 48.083581, 7.915166, 55.1),
('8001235', 'Boppard-Buchholz', 'Boppard', 'KBZ', 50.210802, 7.554876, 35.75),
('8001236', 'Dreieich-Buchschlag', 'Dreieich', 'FBUS', 50.0224771, 8.66115063, 139.7),
('8001237', 'Budenheim', 'Budenheim', 'FBUD', 50.026835, 8.174062, 80.85),
('8001238', 'Bübingen', 'Saarbrücken', 'SBN', 49.179636, 7.034846, 36.6),
('8001242', 'Büchenbach', 'Büchenbach', 'NBUE', 49.267766, 11.0741919, 53.65),
('8001244', 'Büches-Düdelsheim', 'Büdingen', 'FBDH', 50.29737, 9.066751, 47.8),
('8001245', 'Bückeburg', 'Bückeburg', 'HBKB', 52.2676584, 9.04753625, 56.7),
('8001248', 'Schöneck-Büdesheim', 'Schöneck', 'FBHM', 50.214951, 8.8436, 38.25),
('8001249', 'Büdingen (Westerwald)', 'Nistertal-Büdingen', 'FBDW', 50.624747, 7.895901, 15.75),
('8001250', 'Büdingen (Oberhess)', 'Büdingen (Oberhess)', 'FBDG', 50.28887, 9.102598, 60.45),
('8001252', 'Bühl (Baden)', 'Bühl', 'RBUE', 48.696676, 8.129299, 132.5),
('8001256', 'Bürgeln', 'Cölbe', 'FBRG', 50.85375, 8.817194, 36.75),
('8001258', 'Büsenbachtal', 'Handeloh-Wörme', 'ABUS', 53.269595, 9.858592, 25.8),
('8001259', 'Büsum', 'Büsum', 'ABSM', 54.133822, 8.867113, 22.1),
('8001261', 'Büttgen', 'Kaarst', 'KBUT', 51.197208, 6.605785, 63.8),
('8001262', 'Buggingen', 'Buggingen', 'RBGG', 47.855254, 7.628161, 33.6),
('8001264', 'Buir', 'Kerpen', 'KBUH', 50.862401, 6.574514, 50.3),
('8001265', 'Brunnen', 'Brunnen', 'MBRU', 48.6291594, 11.2981001, 25.6),
('8001266', 'Buldern', 'Dülmen', 'EBUD', 51.863054, 7.370479, 28.1),
('8001267', 'Bullay DB', 'Bullay', 'SBY', 50.05446, 7.134584, 92.6),
('8001268', 'Burbach (Kr Siegen)', 'Burbach', 'EBUR', 50.748965, 8.077808, 34),
('8001271', 'Burg (Dillkr) Nord', 'Herborn', 'FBUN', 50.699884, 8.307686, 28.4),
('8001273', 'Burg (Dithm)', 'Burg', 'ABR', 54.007967, 9.250087, 27.05),
('8001276', 'Burgau (Schwab)', 'Burgau', 'MBGU', 48.424797, 10.427012, 34.6),
('8001277', 'Burgbernheim', 'Burgbernheim', 'NBUM', 49.454322, 10.320221, 24.15),
('8001278', 'Burgbernheim-Wildbad', 'Burgbernheim-Wildbad', 'NBUW', 49.443294, 10.312317, 26.1),
('8001279', 'Burgdorf (Han)', 'Burgdorf', 'HBGD', 52.448708, 10.002837, 100.75),
('8001283', 'Burghaun (Kr Hünfeld)', 'Burghaun', 'FBUH', 50.70055, 9.727953, 39.7),
('8001285', 'Burgheim', 'Burgheim', 'MBGH', 48.70105, 11.026984, 28.45),
('8001287', 'Burgholzhausen v d Höhe', 'Friedrichsdorf', 'FBGH', 50.257793, 8.677106, 46.55),
('8001289', 'Burgkunstadt', 'Burgkunstadt', 'NBK', 50.137657, 11.242723, 66.05),
('8001290', 'Burglauer', 'Burglauer', 'NBUR', 50.27434, 10.184441, 23.05),
('8001293', 'Burgsinn', 'Burgsinn', 'NBN', 50.150317, 9.656067, 25.8),
('8001296', 'Burgstall (Murr)', 'Burgstetten', 'TBU', 48.928647, 9.369932, 47),
('8001297', 'Burgthann', 'Burgthann', 'NBUT', 49.342474, 11.309307, 50),
('8001298', 'Regensburg-Burgweinting', 'Regensburg', 'NBWH', 48.990425, 12.146713, 155.65),
('8001301', 'Burhafe', 'Wittmund-Burhafe', 'HBUR', 53.606557, 7.711074, 21),
('8001302', 'Burbach Mitte', 'Saarbrücken', 'SSHI', 49.243611, 6.944932, 142.45),
('8001308', 'Düsseldorf-Eller Mitte', 'Düsseldorf', 'KDEM', 51.202058, 6.838607, 281.65),
('8001310', 'Buttenheim', 'Altendorf', 'NBT', 49.7993973, 11.0137296, 27.35),
('8001312', 'Butzbach', 'Butzbach', 'FBZ', 50.431156, 8.669517, 105.55),
('8001315', 'Buxtehude', 'Buxtehude', 'ABX', 53.470491, 9.688314, 185.95),
('8001316', 'Cadenberge', 'Cadenberge', 'ACD', 53.768071, 9.058163, 29.85),
('8001317', 'Cadolzburg', 'Cadolzburg', 'NCA', 49.460649, 10.863611, 27.5),
('8001318', 'Calberlah', 'Calberlah', 'HCAL', 52.427559, 10.624914, 32.85),
('8001322', 'Bad Camberg', 'Bad Camberg', 'FCA', 50.296433, 8.255036, 64.35),
('8001323', 'Capelle (Westf)', 'Nordkirchen-Capelle', 'ECP', 51.735268, 7.61108, 39.65),
('8001327', 'Castrop-Rauxel Hbf', 'Castrop-Rauxel', 'ECA', 51.573526, 7.30398, 178.05),
('8001328', 'Castrop-Rauxel Süd', 'Castrop-Rauxel', 'ECAS', 51.5503, 7.310186, 159.6),
('8001329', 'Castrop-Rauxel-Merklinde', 'Castrop-Rauxel', 'ECME', 51.527932, 7.324314, 58.7),
('8001330', 'Cham (Oberpf)', 'Cham', 'NCH', 49.221869, 12.656832, 55.7),
('8001331', 'Chamerau', 'Chamerau', 'NCHA', 49.196718, 12.745258, 19.4),
('8001333', 'Coburg-Beiersdorf', 'Coburg', 'NCBD', 50.2865013, 10.9306991, 31.3),
('8001334', 'Coburg Nord', 'Coburg', 'NCN', 50.2714929, 10.9648704, 69.65),
('8001335', 'Clarholz', 'Clarholz', 'ECOH', 51.898454, 8.200835, 46),
('8001337', 'Cloppenburg', 'Cloppenburg', 'HCLP', 52.843996, 8.055763, 55.4),
('8001338', 'Coburg', 'Coburg', 'NC', 50.2629273, 10.9573281, 204.6),
('8001339', 'Coburg-Neuses', 'Coburg-Neuses', 'NCNS', 50.2780001, 10.951277, 48.75),
('8001340', 'Cochem (Mosel)', 'Cochem', 'SCOC', 50.153092, 7.166738, 85.85),
('8001341', 'Contwig', 'Contwig', 'SCN', 49.24528, 7.427916, 26.2),
('8001342', 'Coppenbrügge', 'Coppenbrügge', 'HCOP', 52.119521, 9.537588, 32.1),
('8001343', 'Coesfeld Schulzentrum', 'Coesfeld', 'ECFS', 51.951269, 7.165836, 34.45),
('8001347', 'Creidlitz', 'Creidlitz', 'NCR', 50.227174, 10.982246, 60.6),
('8001348', 'Creußen (Oberfr)', 'Creußen (Oberfr)', 'NCRE', 49.84947, 11.628443, 24.55),
('8001352', 'Cuxhaven', 'Cuxhaven', 'ACV', 53.8609, 8.703431, 51.45),
('8001354', 'Dachau Bahnhof', 'Dachau', 'MDA', 48.254652, 11.44426, 336.9),
('8001355', 'Dachau Stadt', 'Dachau', 'MDAS', 48.266661, 11.439761, 86.85),
('8001357', 'Dahl', 'Hagen', 'EDHL', 51.303377, 7.527898, 49.15),
('8001358', 'Dahlbruch', 'Hilchenbach', 'EDAB', 50.970432, 8.053456, 40.5),
('8001359', 'Dahlem (Eifel)', 'Dahlem', 'KDAM', 50.385752, 6.550382, 50.85),
('8001360', 'Dahlenburg', 'Dahlenburg', 'ADL', 53.169266, 10.708804, 10.2),
('8001362', 'Dahlerbrück', 'Schalksmühle', 'EDAK', 51.25186, 7.517001, 30.05),
('8001365', 'Dalheim', 'Wegberg', 'KDAL', 51.1491429, 6.17859721, 25.8),
('8001366', 'Dallau', 'Elztal-Dallau', 'RDL', 49.388078, 9.18755, 22),
('8001372', 'Dannenberg Ost', 'Dannenberg', 'ADB', 53.104997, 11.117734, 9.9),
('8001373', 'Darching', 'Valley', 'MDAR', 47.8707982, 11.7772526, 34.6),
('8001375', 'Darmstadt Nord', 'Darmstadt', 'FDN', 49.892136, 8.654311, 169.55),
('8001376', 'Darmstadt Ost', 'Darmstadt', 'FDO', 49.874743, 8.673867, 160.35),
('8001377', 'Darmstadt Süd', 'Darmstadt', 'FDS', 49.855426, 8.636586, 164.65),
('8001378', 'Darmstadt-Arheilgen', 'Darmstadt', 'FDA', 49.9134144, 8.64555359, 60.8),
('8001379', 'Darmstadt-Eberstadt', 'Darmstadt', 'FDE', 49.813922, 8.62582, 106.85),
('8001380', 'Darmstadt-Kranichstein', 'Darmstadt', 'FDK', 49.906826, 8.679359, 86),
('8001382', 'Dasing', 'Dasing', 'MDAG', 48.386243, 11.052165, 53.9),
('8001384', 'Dattenfeld (Sieg)', 'Windeck', 'KDAT', 50.80916, 7.546252, 41.7),
('8001386', 'Darmstadt-Lichtwiese', 'Darmstadt', 'FDAL', 49.861045, 8.687527, 52.1),
('8001387', 'Dauenhof', 'Westerhorn', 'ADH', 53.852459, 9.680659, 27.3),
('8001388', 'Daufenbach', 'Zemmer-Daufenbach', 'SDF', 49.875969, 6.639911, 24.6),
('8001389', 'Dausenau', 'Dausenau', 'FDSU', 50.326866, 7.758212, 28.8),
('8001390', 'Davensberg', 'Ascheberg-Davensberg', 'EDVB', 51.8179438, 7.59851575, 32.75),
('8001392', 'Dedenhausen', 'Uetze', 'HDEH', 52.432215, 10.23873, 32.65),
('8001393', 'Dedensen / Gümmer', 'Seelze', 'HDED', 52.407049, 9.521252, 56.65),
('8001394', 'Dedinghausen', 'Lippstadt (Dedinghausen)', 'EDED', 51.672359, 8.398281, 50.3),
('8001397', 'Deggendorf Hbf', 'Deggendorf', 'NDG', 48.83944, 12.949727, 81.8),
('8001399', 'Deidesheim', 'Deidesheim', 'RDM', 49.408349, 8.192634, 63.3),
('8001400', 'Deining (Oberpf)', 'Deining (Oberpf)', 'NDE', 49.203996, 11.515572, 33.3),
('8001404', 'Deisenhofen', 'Oberhaching', 'MDS', 48.019539, 11.583597, 199.85),
('8001405', 'Deißlingen Mitte', 'Deißlingen', 'TDLM', 48.108374, 8.611586, 32),
('8001406', 'Dellfeld', 'Dellfeld', 'SDE', 49.227782, 7.469169, 28.05),
('8001407', 'Dellfeld Ort', 'Dellfeld', 'SDEO', 49.238869, 7.478162, 22.95),
('8001414', 'Densborn', 'Densborn', 'SDBO', 50.123918, 6.600406, 24),
('8001415', 'Denzlingen', 'Denzlingen', 'RDZ', 48.068625, 7.881434, 122.75),
('8001416', 'Weilerswist-Derkum', 'Weilerswist', 'KDEK', 50.704964, 6.81683, 50.5),
('8001417', 'Dernau', 'Dernau', 'KDEA', 50.529648, 7.041527, 23.4),
('8001418', 'Dernbach (Westerw)', 'Dernbach', 'KDEB', 50.457225, 7.783693, 31.75),
('8001420', 'Detmold', 'Detmold', 'EDTM', 51.940745, 8.872859, 198.1),
('8001421', 'Dettelbach Bahnhof', 'Dettelbach', 'NDEB', 49.788146, 10.090359, 34.45),
('8001427', 'Dettingen (Main)', 'Karlstein am Main', 'FDET', 50.042556, 9.036807, 80.3),
('8001428', 'Dettingen (Teck)', 'Dettingen unter Teck', 'TDT', 48.616409, 9.454878, 50.65),
('8001429', 'Dettum', 'Dettum', 'HDEM', 52.156874, 10.6601286, 29.4),
('8001430', 'Deuerling', 'Deuerling', 'NDN', 49.04164, 11.914918, 45.25),
('8001432', 'Deuten', 'Dorsten-Deuten', 'EDEU', 51.713087, 6.97079, 32.1),
('8001435', 'Diebach', 'Hammelburg', 'NDIE', 50.128683, 9.83766, 18.2),
('8001438', 'Diebsteich', 'Hamburg', 'ADT', 53.568569, 9.93426, 134.75),
('8001439', 'Diedorf (Schwab)', 'Diedorf', 'MDID', 48.35609, 10.776823, 68.1),
('8001443', 'Diepholz', 'Diepholz', 'HDIP', 52.604771, 8.380334, 41.2),
('8001447', 'Dießen', 'Dießen a. Ammersee', 'MDIN', 47.950818, 11.10754, 39),
('8001448', 'Dienheim', 'Dienheim', 'FDHM', 49.841354, 8.35714, 35.55),
('8001450', 'Dietersheim', 'Dietersheim', 'NDT', 49.556882, 10.543103, 23.4),
('8001454', 'Dietmannsried', 'Dietmannsried', 'MDRD', 47.812866, 10.290481, 34.7),
('8001455', 'Dietzenbach-Mitte', 'Dietzenbach', 'FDZM', 50.017246, 8.78899, 119.9),
('8001456', 'Dietzenbach Bahnhof', 'Dietzenbach', 'FDZ', 50.008064, 8.785541, 45.15),
('8001457', 'Diez', 'Diez', 'FDIZ', 50.370127, 8.01962, 130.7),
('8001458', 'Diez Ost', 'Diez', 'FDIO', 50.376044, 8.038587, 70.35),
('8001459', 'Dietzenbach-Steinberg', 'Dietzenbach', 'FDZS', 50.02524, 8.792627, 60.65),
('8001460', 'Dillbrecht', 'Haiger', 'FDBT', 50.801821, 8.20377, 25.5),
('8001463', 'Dillingen (Donau)', 'Dillingen', 'MDIL', 48.581255, 10.489167, 69.7),
('8001465', 'Hamminkeln-Dingden', 'Hamminkeln', 'EDGD', 51.770232, 6.607872, 33.35),
('8001466', 'Dingolfing', 'Dingolfing', 'MDIF', 48.641606, 12.48687, 40.6),
('8001468', 'Dinkelscherben', 'Dinkelscherben', 'MDKS', 48.3422254, 10.5880022, 39.8),
('8001469', 'Dinslaken', 'Dinslaken', 'EDIN', 51.567458, 6.73803, 149.85),
('8001470', 'Dirmingen', 'Eppelborn', 'SDIR', 49.415386, 7.012377, 25.8),
('8001471', 'Dissen-Bad Rothenfelde', 'Dissen-Bad Rothenfelde', 'HDBR', 52.11192, 8.185298, 57.2),
('8001476', 'Ditzingen', 'Ditzingen', 'TDI', 48.823611, 9.06705, 172.3),
('8001479', 'Donaueschingen Allmendshofen', 'Donaueschingen', 'RDOA', 47.940577, 8.501819, 41.5),
('8001480', 'Döggingen', 'Bräunlingen', 'RDGN', 47.893654, 8.441107, 31.7),
('8001482', 'Donaueschingen Aufen', 'Donaueschingen', 'RDOF', 47.963356, 8.47562, 24.9),
('8001483', 'Donaueschingen Grüningen', 'Donaueschingen', 'RDOG', 47.983052, 8.471824, 24.9),
('8001484', 'Dörfles-Esbach', 'Dörfles-Esbach', 'NDOE', 50.282751, 10.997756, 42.45),
('8001485', 'Donaueschingen Mitte/Siedlung', 'Donaueschingen', 'RDOM', 47.952541, 8.488955, 44.9),
('8001486', 'Dörpen', 'Dörpen', 'HDOP', 52.970405, 7.354509, 29.25),
('8001489', 'Dörverden', 'Dörverden', 'HDVD', 52.846407, 9.246334, 35.1),
('8001491', 'Dogern', 'Dogern', 'RDRN', 47.608887, 8.167356, 37.5),
('8001492', 'Dollbergen', 'Uetze', 'HDOG', 52.417153, 10.181657, 40.05),
('8001493', 'Dollern', 'Dollern', 'ADR', 53.545425, 9.55808, 40.55),
('8001495', 'Dollnstein', 'Dollnstein', 'MDO', 48.871425, 11.079009, 30.5),
('8001499', 'Dorfen Bahnhof', 'Dorfen', 'MDFN', 48.267048, 12.159686, 46),
('8001502', 'Dorfmark', 'Bad Fallingbostel', 'HDMK', 52.899139, 9.771305, 26.1),
('8001504', 'Dorheim (Wetterau)', 'Friedberg (Hessen)', 'FDH', 50.352702, 8.79051, 41.8),
('8001505', 'Dortmund-Huckarde', 'Dortmund', 'EDOH', 51.532623, 7.402353, 70.5),
('8001506', 'Dormagen', 'Dormagen', 'KDO', 51.099495, 6.814837, 197.65),
('8001507', 'Dormagen Chempark', 'Köln', 'KDBW', 51.077045, 6.838171, 49.95),
('8001510', 'Dornstetten-Aach', 'Dornstetten', 'TDSA', 48.4733, 8.48291, 22.2),
('8001511', 'Groß Gerau-Dornheim', 'Groß-Gerau', 'FDOH', 49.877507, 8.493656, 58.2),
('8001512', 'Dornstetten-Heselwiesen', 'Dornstetten', 'TDS', 48.469635, 8.50321412, 40.85),
('8001514', 'Dortelweil', 'Bad Vilbel', 'FDW', 50.207503, 8.751145, 71.6),
('8001515', 'Dortmund-Scharnhorst', 'Dortmund', 'EDSH', 51.538373, 7.536564, 62.65),
('8001516', 'Dortmund-Lütgendortmund', 'Dortmund', 'EDLS', 51.500735, 7.334177, 298.2),
('8001517', 'Dortmund-Knappschaftskrankenhaus', 'Dortmund', 'EDKK', 51.518768, 7.537458, 240.85),
('8001518', 'Dortmund-Möllerbrücke', 'Dortmund', 'EDMB', 51.507157, 7.451706, 168.9),
('8001519', 'Dortmund-Nette/Oestrich', 'Dortmund', 'EDOO', 51.561495, 7.377731, 74.55),
('8001520', 'Dortmund-Stadthaus', 'Dortmund', 'EDST', 51.507828, 7.468764, 488.6),
('8001521', 'Dortmund-Tierpark', 'Dortmund', 'EDTP', 51.478193, 7.461995, 123),
('8001522', 'Dortmund Signal-Iduna-Park', 'Dortmund', 'EDWH', 51.490728, 7.457573, 145.65),
('8001523', 'Dortmund-Aplerbeck', 'Dortmund', 'EDAP', 51.490151, 7.553189, 280.8),
('8001524', 'Dortmund-Aplerbeck Süd', 'Dortmund', 'EDAU', 51.484437, 7.549982, 76.6),
('8001525', 'Dortmund-Westerfilde', 'Dortmund', 'EDOF', 51.548334, 7.380213, 167.2),
('8001526', 'Dortmund-Asseln Mitte', 'Dortmund', 'EDAM', 51.526219, 7.583839, 202.9),
('8001527', 'Dortmund-Barop', 'Dortmund', 'EDBA', 51.476954, 7.431298, 61.75),
('8001528', 'Dortmund-Bövinghausen', 'Dortmund', 'EDBH', 51.519036, 7.327477, 99.6),
('8001529', 'Dortmund-Brackel', 'Dortmund', 'EDBK', 51.520757, 7.550083, 143.75),
('8001530', 'Dortmund-Derne', 'Dortmund', 'EDD', 51.567716, 7.528822, 153.25),
('8001531', 'Dortmund-Wischlingen', 'Dortmund', 'EDOL', 51.51929, 7.412863, 94.35),
('8001532', 'Dortmund-Huckarde Nord', 'Dortmund', 'EDHU', 51.533667, 7.415095, 192.65),
('8001533', 'Dortmund-Kirchderne', 'Dortmund', 'EDKD', 51.547075, 7.510105, 103.9),
('8001534', 'Dortmund-Kirchhörde', 'Dortmund', 'EDKH', 51.464241, 7.457764, 88),
('8001535', 'Dortmund-Körne', 'Dortmund', 'EDKO', 51.51343, 7.51537, 58.1),
('8001536', 'Dortmund-Kruckel', 'Dortmund', 'EDKR', 51.458332, 7.415529, 43.8),
('8001537', 'Dortmund-Kurl', 'Dortmund', 'EDKU', 51.556979, 7.585291, 105.3),
('8001538', 'Dortmund-Löttringhausen', 'Dortmund', 'EDLH', 51.451655, 7.447228, 34.6),
('8001539', 'Dortmund-Lütgendortmund Nord', 'Dortmund', 'EDLN', 51.508523, 7.342401, 46.85),
('8001540', 'Dortmund-Germania', 'Dortmund', 'EDGM', 51.498124, 7.363728, 134),
('8001541', 'Dortmund-Marten', 'Dortmund', 'EDMR', 51.514462, 7.374408, 73.1),
('8001542', 'Dortmund-Marten Süd', 'Dortmund', 'EDMS', 51.507984, 7.387479, 154.15),
('8001543', 'Dortmund-Mengede', 'Dortmund', 'EDMG', 51.570345, 7.374374, 201.3),
('8001544', 'Dortmund-Rahm', 'Dortmund', 'EDRA', 51.525728, 7.395252, 107.6),
('8001545', 'Dortmund-Sölde', 'Dortmund', 'EDSO', 51.49546, 7.589205, 81.85),
('8001546', 'Dortmund-Wickede', 'Dortmund', 'EDWI', 51.53393, 7.62466, 90.65),
('8001547', 'Dorum (Kr Cuxhaven)', 'Dorum', 'ADO', 53.688743, 8.575801, 40.35),
('8001548', 'Dottenheim', 'Dietersheim', 'NDM', 49.547496, 10.522573, 23.4),
('8001549', 'Dortmund-Somborn', 'Dortmund', 'EDSM', 51.49601, 7.350084, 55.5),
('8001554', 'Dreieich-Dreieichenhain', 'Dreieich', 'FDCH', 49.998468, 8.708693, 52.35),
('8001558', 'Drensteinfurt', 'Drensteinfurt', 'EDRS', 51.799158, 7.733609, 89.95),
('8001561', 'Dreye', 'Weyhe', 'HDRY', 53.018425, 8.871103, 31.65),
('8001566', 'Duckterath', 'Bergisch Gladbach', 'KDUK', 50.984815, 7.103496, 95),
('8001567', 'Rodgau-Dudenhofen', 'Rodgau-Dudenhofen (b Offe', 'FDU', 50.010661, 8.884482, 65.85),
('8001570', 'Dudweiler', 'Saarbrücken', 'SDUW', 49.277299, 7.027351, 106.65),
('8001571', 'Viersen-Dülken', 'Viersen', 'KDUL', 51.257149, 6.33793, 39.9),
('8001578', 'Dürrnhaar', 'Aying', 'MDHR', 47.993954, 11.736607, 38.25),
('8001579', 'Düsseldorf-Friedrichstadt', 'Düsseldorf', 'KDFS', 51.2119748, 6.78905725, 233.4),
('8001580', 'Düsseldorf Flughafen Terminal', 'Düsseldorf', 'KDF', 51.278517, 6.766979, 275.2),
('8001581', 'Düsseldorf Volksgarten', 'Düsseldorf', 'KDV', 51.210138, 6.791978, 325.25),
('8001582', 'Düsseldorf Wehrhahn', 'Düsseldorf', 'KDW', 51.228447, 6.798173, 592.4),
('8001583', 'Düsseldorf Zoo', 'Düsseldorf', 'KDZ', 51.236962, 6.796924, 226.4),
('8001584', 'Düsseldorf-Benrath', 'Düsseldorf', 'KDBE', 51.162293, 6.878931, 504.2),
('8001585', 'Düsseldorf-Bilk', 'Düsseldorf', 'KDBH', 51.207994, 6.775578, 761.4),
('8001586', 'Düsseldorf-Derendorf', 'Düsseldorf', 'KDD', 51.247624, 6.794512, 356.95),
('8001587', 'Düsseldorf-Eller', 'Düsseldorf', 'KDE', 51.20267, 6.851927, 192.05),
('8001588', 'Düsseldorf-Eller Süd', 'Düsseldorf', 'KDES', 51.198072, 6.836128, 185.9),
('8001589', 'Düsseldorf-Garath', 'Düsseldorf', 'KDGA', 51.143626, 6.897675, 166.05),
('8001590', 'Düsseldorf-Gerresheim', 'Düsseldorf', 'KDGE', 51.220361, 6.863933, 270.95),
('8001591', 'Düsseldorf-Oberbilk', 'Düsseldorf', 'KDOB', 51.208047, 6.808678, 326.65),
('8001592', 'Düsseldorf-Rath', 'Düsseldorf', 'KDR', 51.264124, 6.821063, 242.4),
('8001593', 'Düsseldorf-Rath Mitte', 'Düsseldorf', 'KDRM', 51.261136, 6.808398, 259.15),
('8001594', 'Düsseldorf-Reisholz', 'Düsseldorf', 'KDRE', 51.180782, 6.860953, 267.35),
('8001595', 'Düsseldorf-Unterrath', 'Düsseldorf', 'KDU', 51.276732, 6.788783, 313.45),
('8001596', 'Duisburg Schlenk', 'Duisburg', 'EDSL', 51.401781, 6.773206, 69.15),
('8001597', 'Düsseldorf-Hamm', 'Düsseldorf', 'KDHA', 51.21077, 6.740335, 204.2),
('8001598', 'Düsseldorf-Flingern', 'Düsseldorf', 'KDFL', 51.2262413, 6.81028426, 228.95),
('8001600', 'Duisburg-Buchholz', 'Duisburg', 'EDBU', 51.382919, 6.775406, 106.45),
('8001602', 'Duisburg-Großenbaum', 'Duisburg', 'EDGR', 51.364774, 6.77747, 96.45),
('8001603', 'Düsseldorf Völklinger Straße', 'Düsseldorf', 'KDVS', 51.210208, 6.760431, 243.8),
('8001605', 'Duisburg-Hochfeld Süd', 'Duisburg', 'EDHD', 51.409, 6.753408, 122.1),
('8001607', 'Duisburg-Meiderich Ost', 'Duisburg', 'EDMO', 51.468855, 6.800789, 95.55),
('8001608', 'Duisburg-Obermeiderich', 'Duisburg', 'EDOM', 51.468792, 6.821232, 103.8),
('8001609', 'Duisburg-Rahm', 'Duisburg', 'EDRM', 51.346835, 6.779924, 64.65),
('8001611', 'Duisburg-Ruhrort', 'Duisburg', 'EDRU', 51.45728, 6.736015, 118.9),
('8001612', 'Duisburg-Wedau', 'Duisburg', 'EDWD', 51.399253, 6.803575, 42.75),
('8001614', 'Durach', 'Durach', 'MDUH', 47.696452, 10.343797, 45.35),
('8001616', 'Durmersheim', 'Durmersheim', 'RDRM', 48.928904, 8.272631, 59.75),
('8001617', 'Dußlingen', 'Dußlingen', 'TDU', 48.452408, 9.058444, 33.65),
('8001618', 'Dutenhofen (Kr Wetzlar)', 'Wetzlar', 'FDTH', 50.56445, 8.598905, 82.65),
('8001619', 'Ebelsbach-Eltmann', 'Ebelsbach', 'NEE', 49.982672, 10.669614, 39.5),
('8001620', 'Ebenhausen (Unterfr)', 'Oerlenbach', 'NEBH', 50.131305, 10.13804, 70.2),
('8001621', 'Ebenhausen-Schäftlarn', 'Schäftlarn', 'MEBS', 47.978686, 11.453608, 53.55),
('8001622', 'Ebenhofen', 'Biessenhofen', 'MEBH', 47.814818, 10.618479, 35.7),
('8001623', 'Ebensfeld', 'Ebensfeld', 'NED', 50.068731, 10.954725, 44.55),
('8001627', 'Ebermannstadt', 'Ebermannstadt', 'NEBM', 49.776801, 11.186873, 24.3),
('8001628', 'Ebermergen', 'Harburg (Schwaben)', 'MEBM', 48.75621, 10.71096, 23.3),
('8001629', 'Ebern', 'Ebern', 'NEB', 50.094163, 10.796719, 12.45),
('8001632', 'Ebersbach (Fils)', 'Ebersbach (Fils)', 'TEC', 48.71612, 9.526582, 85.65),
('8001634', 'Ebersberg (Oberbay)', 'Ebersberg (Oberbay)', 'MEG', 48.07497, 11.970243, 53.05),
('8001636', 'Ebersdorf (b Coburg)', 'Ebersdorf (b Coburg)', 'NEC', 50.224271, 11.064643, 60),
('8001638', 'Ebertsheim', 'Ebertsheim', 'RET', 49.564004, 8.108237, 30),
('8001640', 'Ebing', 'Rattelsdorf', 'NEG', 50.001535, 10.913846, 31.95),
('8001643', 'Ebringen', 'Schallstadt', 'REBR', 47.96036, 7.76818, 42.7),
('8001645', 'Ebstorf (Kr Uelzen)', 'Ebstorf', 'HEBS', 53.017192, 10.41695, 14.7),
('8001646', 'Echem', 'Echem', 'AECH', 53.337006, 10.537198, 29.45),
('8001647', 'Eching', 'Eching', 'MEC', 48.302992, 11.616754, 111.95),
('8001648', 'Echzell', 'Echzell', 'FEZL', 50.390719, 8.891312, 25.2),
('8001650', 'Echterdingen', 'Echterdingen', 'TETD', 48.692152, 9.169164, 131.25),
('8001651', 'Eckartshausen-Ilshofen', 'Eckartshausen-Ilshofen', 'TEI', 49.152317, 9.936645, 30.4),
('8001654', 'Eckernförde', 'Eckernförde', 'AEC', 54.4676, 9.835115, 104.7),
('8001655', 'Eckersmühlen', 'Roth', 'NEMN', 49.215472, 11.137947, 23.4),
('8001659', 'Eddersheim', 'Hattersheim am Main', 'FED', 50.039492, 8.456741, 61.9),
('8001663', 'Edenkoben', 'Edenkoben', 'REK', 49.282053, 8.14062, 66.65),
('8001665', 'Edesheim (Pfalz)', 'Edesheim', 'REH', 49.263736, 8.139075, 49.95),
('8001666', 'Ediger-Eller', 'Ediger-Eller', 'SEE', 50.104697, 7.139598, 29.15),
('8001668', 'Edingen (Kr Wetzlar)', 'Sinn', 'FEDI', 50.632166, 8.322823, 27.6),
('8001670', 'Effolderbach', 'Ortenberg', 'FEF', 50.338192, 9.007483, 31.05),
('8001671', 'Efringen-Kirchen', 'Efringen-Kirchen', 'REF', 47.655619, 7.563918, 38.95),
('8001672', 'Egelsbach', 'Egelsbach', 'FEGB', 49.9691127, 8.6536324, 47.85),
('8001674', 'Egersdorf', 'Cadolzburg', 'NEGE', 49.464638, 10.887385, 42.65),
('8001675', 'Egestorf (Deister)', 'Barsinghausen', 'HEGT', 52.278585, 9.514485, 45.4),
('8001679', 'Eggmühl', 'Schierling', 'MEGM', 48.836497, 12.182192, 50.3),
('8001680', 'Eggolsheim', 'Eggolsheim', 'NEO', 49.775493, 11.0361421, 33.7),
('8001682', 'Eglharting', 'Kirchseeon', 'MEGL', 48.082348, 11.864291, 66.95),
('8001683', 'Egling', 'Egling', 'MELG', 48.1908641, 10.9765041, 32.45),
('8001684', 'Ehingen (Donau)', 'Ehingen (Donau)', 'TEH', 48.285677, 9.72434, 165.65),
('8001686', 'Ehlenbruch', 'Lage', 'EELB', 51.98127, 8.741243, 27.75),
('8001687', 'Ehlershausen', 'Burgdorf', 'HELH', 52.523609, 10.029596, 38.55),
('8001688', 'Ehrang Ort', 'Trier-Ehrang', 'SEGO', 49.8093477, 6.68832421, 99.9),
('8001689', 'Ehningen (b Böblingen)', 'Ehningen', 'TEHN', 48.662682, 8.94426, 51.15),
('8001690', 'Ehr', 'Ehr Halsenbach', 'KEHR', 50.17572, 7.571324, 35.4),
('8001692', 'Ehringhausen (Kr Lippstadt)', 'Geseke', 'EERI', 51.662813, 8.44926, 48.65),
('8001693', 'Ehringshausen (Oberhess)', 'Gemünden (Felda)', 'FEHH', 50.70878, 9.101862, 24.75),
('8001694', 'Ehringshausen (Kr Wetzlar)', 'Ehringshausen', 'FEHR', 50.595066, 8.383841, 39.8),
('8001700', 'Kreuztal-Eichen', 'Kreuztal', 'EEHS', 50.973864, 7.977934, 49.4),
('8001701', 'Nidderau-Eichen', 'Nidderau', 'FECH', 50.255947, 8.917491, 44.75),
('8001702', 'Eichenau (Oberbay)', 'Eichenau (Oberbay)', 'MEIC', 48.179324, 11.328277, 119.25),
('8001704', 'Eichenzell', 'Eichenzell', 'FEIZ', 50.494012, 9.694717, 24.25),
('8001706', 'Eichhagen', 'Olpe', 'EEHG', 51.059167, 7.836871, 24.6),
('8001707', 'Eicholzheim', 'Schefflenz', 'REM', 49.432439, 9.290317, 21.15),
('8001708', 'Eichstätt Bahnhof', 'Eichstätt', 'MEB', 48.869879, 11.16365, 43.8),
('8001709', 'Eichstätt Stadt', 'Eichstätt', 'MEST', 48.893296, 11.179602, 45.5),
('8001712', 'Eilendorf', 'Aachen', 'KEIL', 50.785561, 6.154367, 175.65),
('8001713', 'Eilvese', 'Neustadt am Rübenberge', 'HEIV', 52.545215, 9.428147, 47.25),
('8001715', 'Eimeldingen', 'Eimeldingen', 'REI', 47.627948, 7.5956, 35.45),
('8001718', 'Einfeld', 'Neumünster', 'AEF', 54.129373, 9.997923, 46),
('8001720', 'Einsiedlerhof', 'Kaiserslautern', 'SEF', 49.431002, 7.662227, 37.35),
('8001727', 'Matzenbach', 'Matzenbach', 'SEMA', 49.4943784, 7.45607972, 26.25),
('8001728', 'Eisenberg (Pfalz)', 'Eisenberg', 'REIS', 49.554483, 8.070582, 37.05),
('8001729', 'Eiserfeld (Sieg)', 'Siegen', 'EEFD', 50.847299, 7.987071, 96.3),
('8001731', 'Eislingen (Fils)', 'Eislingen (Fils)', 'TEF', 48.696494, 9.705147, 95.15),
('8001732', 'Eiswoog', 'Ramsen', 'REIW', 49.516578, 7.983562, 6.15),
('8001734', 'Eitensheim', 'Eitensheim', 'MEI', 48.815979, 11.319259, 32.1),
('8001736', 'Eitorf', 'Eitorf', 'KEIT', 50.773619, 7.447326, 77.15),
('8001739', 'Elbgaustraße', 'Hamburg', 'AEGS', 53.602575, 9.893738, 345.3),
('8001741', 'Völksen-Eldagsen', 'Springe', 'HELV', 52.211875, 9.626528, 50.6),
('8001742', 'Elfershausen-Trimberg', 'Elfershausen-Trimberg', 'NELF', 50.14048, 9.969109, 22.1),
('8001745', 'Mönchengladbach-Lürrip', 'Mönchengladbach', 'KML', 51.199625, 6.472428, 71.05),
('8001746', 'Ellental', 'Bietigheim-Bissingen', 'TBME', 48.955288, 9.123744, 135.5),
('8001747', 'Ellhofen', 'Ellhofen', 'TELL', 49.149952, 9.316035, 56.35),
('8001749', 'Ellingen (Bay)', 'Ellingen (Bay)', 'NEL', 49.066228, 10.959693, 51.75),
('8001751', 'Ellwangen', 'Ellwangen', 'TEL', 48.964121, 10.129681, 83.85),
('8001752', 'Ellzee', 'Ellzee', 'MELZ', 48.34214, 10.338371, 20.1),
('8001760', 'Elsfleth', 'Elsfleth', 'HELS', 53.234103, 8.464026, 22.45),
('8001762', 'Eltersdorf', 'Erlangen', 'NEF', 49.552069, 10.9963703, 54.5),
('8001763', 'Eltville', 'Eltville', 'FELT', 50.027562, 8.12153, 63.55),
('8001764', 'Elz (Kr Limburg/Lahn)', 'Elz', 'FELZ', 50.414294, 8.038458, 47.15),
('8001765', 'Elz (Kr Limburg/Lahn) Süd', 'Elz', 'FELS', 50.408709, 8.032223, 38.5),
('8001766', 'Elzach', 'Elzach', 'RELZ', 48.171194, 8.070891, 48.95),
('8001768', 'Emden Hbf', 'Emden', 'HE', 53.369036, 7.195176, 135.1),
('8001770', 'Emmelshausen', 'Emmelshausen', 'KEMM', 50.157673, 7.560494, 41.35),
('8001771', 'Emmendingen', 'Emmendingen', 'REMM', 48.119454, 7.847511, 131.6),
('8001773', 'Emmerich', 'Emmerich', 'EEM', 51.834175, 6.25648, 57.85),
('8001775', 'Emmerke', 'Giesen', 'HEMK', 52.162365, 9.866201, 43.7),
('8001776', 'Emmerich-Elten', 'Emmerich', 'EEME', 51.8743, 6.15417, 25.95),
('8001777', 'Emmerthal', 'Emmerthal', 'HEMT', 52.046413, 9.382856, 41.15),
('8001780', 'Empel-Rees', 'Rees', 'EEMP', 51.798474, 6.416712, 41.75),
('8001781', 'Empelde', 'Ronnenberg', 'HEMP', 52.340157, 9.668982, 74.35),
('8001782', 'Emsdetten', 'Emsdetten', 'EEDT', 52.17675, 7.531528, 91.1),
('8001783', 'Emskirchen', 'Emskirchen', 'NEK', 49.55503, 10.710412, 44),
('8001785', 'Endersbach', 'Weinstadt', 'TEN', 48.813153, 9.370228, 125.1),
('8001787', 'Bad Endorf (Oberbay)', 'Bad Endorf', 'MBEF', 47.905066, 12.301558, 48),
('8001789', 'Engelskirchen', 'Engelskirchen', 'KENL', 50.986719, 7.407681, 86.4),
('8001790', 'Engen', 'Engen', 'RENG', 47.856347, 8.772786, 100.6),
('8001794', 'Engstlatt', 'Balingen', 'TENG', 48.297119, 8.875219, 30.9),
('8001795', 'Ennepetal (Gevelsberg)', 'Ennepetal', 'EENP', 51.304778, 7.343533, 92.7),
('8001799', 'Ensdorf (Saar)', 'Ensdorf (Saar)', 'SEN', 49.302874, 6.776015, 114.15),
('8001801', 'Enspel', 'Enspel', 'FENS', 50.616413, 7.882353, 15.25),
('8001803', 'Enzberg', 'Mühlacker', 'TEZ', 48.933883, 8.799804, 55.6),
('8001806', 'Enzisweiler', 'Bodolz', 'MENW', 47.564142, 9.665429, 46.4),
('8001808', 'Epe (Westf)', 'Gronau-Epe', 'EEPE', 52.183462, 7.030087, 28.25),
('8001811', 'Erbach (Odenw) Nord', 'Erbach', 'FERN', 49.669584, 8.989963, 37.9),
('8001812', 'Eppelborn', 'Eppelborn', 'SEP', 49.408657, 6.967189, 25.8),
('8001813', 'Eppelsheim (Rheinhess)', 'Eppelsheim', 'FEPP', 49.700063, 8.162882, 29.45),
('8001814', 'Eppertshausen', 'Eppertshausen', 'FER', 49.945368, 8.84236, 42.3),
('8001815', 'Eppstein', 'Eppstein', 'FEP', 50.139833, 8.387643, 61.8),
('8001816', 'Eppstein-Bremthal', 'Eppstein', 'FEPB', 50.141396, 8.364079, 62.2),
('8001817', 'Erbach (Odenw)', 'Erbach', 'FERO', 49.656712, 8.989827, 71.4),
('8001818', 'Erbach (Rheingau)', 'Erbach', 'FERB', 50.023269, 8.094646, 46.55),
('8001819', 'Nistertal-Bad Marienberg', 'Nistertal', 'FERW', 50.632114, 7.90058, 24.7),
('8001820', 'Erbach (Württ)', 'Erbach (Württ)', 'TER', 48.325902, 9.894833, 71.15),
('8001825', 'Erding', 'Erding', 'MER', 48.30346, 11.912063, 116.1),
('8001826', 'Gießen Erdkauter Weg', 'Gießen', 'FEKW', 50.571304, 8.683241, 44.1),
('8001827', 'Erdmannhausen', 'Erdmannhausen', 'TERD', 48.948229, 9.299405, 53.15),
('8001828', 'Bitburg-Erdorf', 'Bitburg', 'SED', 49.998685, 6.570958, 26.4),
('8001829', 'Erdweg', 'Erdweg', 'MEWG', 48.333744, 11.303305, 38.15),
('8001833', 'Ergenzingen', 'Rottenburg am Neckar', 'TEG', 48.489534, 8.809857, 83.5),
('8001835', 'Ergoldsbach', 'Ergoldsbach', 'MERB', 48.693868, 12.201874, 33.75),
('8001836', 'Schwerte-Ergste', 'Schwerte', 'EERG', 51.424705, 7.577534, 56.6),
('8001838', 'Eriskirch', 'Eriskirch', 'TEK', 47.628402, 9.526672, 48.8),
('8001839', 'Erkelenz', 'Erkelenz', 'KERZ', 51.076564, 6.32172, 107.9),
('8001840', 'Erkersreuth', 'Selb', 'NERK', 50.186624, 12.141494, 37.7),
('8001841', 'Erkrath', 'Erkrath', 'KER', 51.220458, 6.902412, 102.15),
('8001844', 'Erlangen', 'Erlangen', 'NER', 49.5958303, 11.0016382, 604.2),
('8001845', 'Erlangen-Bruck', 'Erlangen', 'NERB', 49.5699191, 10.9971428, 68.55),
('8001846', 'Erlangen Paul-Gossen-Straße', 'Erlangen', 'NERS', 49.579293, 10.99939, 123.05),
('8001851', 'Erndtebrück', 'Erndtebrück', 'EEK', 50.991234, 8.255317, 33.85),
('8001853', 'Ernsgaden', 'Ernsgaden', 'MERG', 48.733309, 11.573292, 31.4),
('8001858', 'Erpel (Rhein)', 'Erpel', 'KERP', 50.582064, 7.241594, 44.45),
('8001860', 'Erpolzheim', 'Erpolzheim', 'RERO', 49.488326, 8.210697, 40.8),
('8001864', 'Erzhausen', 'Erzhausen', 'FEZ', 49.9508678, 8.65099311, 59.55),
('8001865', 'Erzingen (Baden)', 'Klettgau', 'RERZ', 47.659541, 8.430123, 48.3),
('8001867', 'Ibbenbüren-Esch', 'Ibbenbüren-Esch', 'HESH', 52.299746, 7.655968, 41.15),
('8001870', 'Eschborn', 'Eschborn', 'FES', 50.143618, 8.560971, 129.5),
('8001871', 'Eschborn Süd', 'Eschborn', 'FESS', 50.133563, 8.578487, 139.15),
('8001872', 'Eschede', 'Eschede', 'HESD', 52.740784, 10.230135, 28.55)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8001874', 'Eschenau (b Heilbronn)', 'Obersulm', 'TESU', 49.143785, 9.402735, 45.9),
('8001875', 'Eschenau (Mittelfr)', 'Eckental', 'NESU', 49.575385, 11.198618, 65.35),
('8001877', 'Eschenbach (b Markt Erlbach)', 'Markt Erlbach', 'NESB', 49.482234, 10.671636, 25.7),
('8001880', 'Eschenlohe', 'Eschenlohe', 'MECH', 47.601745, 11.187945, 28.2),
('8001883', 'Eschhofen', 'Limburg a. d. Lahn', 'FEN', 50.393586, 8.10492, 74.85),
('8001886', 'Eschweiler Hbf', 'Eschweiler', 'KE', 50.813532, 6.251937, 66.65),
('8001890', 'Esens (Ostfriesl)', 'Esens', 'HESO', 53.636214, 7.616211, 21.2),
('8001894', 'Espelkamp', 'Espelkamp', 'HEKP', 52.378688, 8.613358, 38.9),
('8001896', 'Essen Stadtwald', 'Essen', 'EESA', 51.422853, 7.023296, 162.5),
('8001897', 'Essen Süd', 'Essen', 'EESD', 51.439295, 7.023098, 112.65),
('8001898', 'Essen West', 'Essen', 'EENW', 51.454497, 6.979798, 185.55),
('8001899', 'Essen (Oldb)', 'Essen', 'HESN', 52.723882, 7.945437, 36),
('8001900', 'Essen-Altenessen', 'Essen', 'EEAL', 51.48437, 7.007252, 389.95),
('8001901', 'Essen-Bergeborbeck', 'Essen', 'EEBE', 51.480396, 6.977111, 211.05),
('8001902', 'Essen-Borbeck', 'Essen', 'EEBB', 51.473103, 6.948461, 259.85),
('8001903', 'Essen-Dellwig', 'Essen', 'EEDL', 51.487923, 6.922269, 178.55),
('8001904', 'Essen-Dellwig Ost', 'Essen', 'EEDO', 51.487604, 6.927211, 178.55),
('8001905', 'Essen-Eiberg', 'Essen', 'EEIB', 51.441814, 7.109691, 134.6),
('8001906', 'Essen-Frohnhausen', 'Essen', 'EEFO', 51.455113, 6.965285, 72.75),
('8001907', 'Essen-Gerschede', 'Essen', 'EEGE', 51.483036, 6.943309, 96.9),
('8001908', 'Essen-Hügel', 'Essen', 'EEHU', 51.4045167, 7.00882137, 51.3),
('8001909', 'Essen-Zollverein Nord', 'Essen', 'EEKB', 51.493609, 7.046744, 171.6),
('8001910', 'Essen-Kray Nord', 'Essen', 'EEKN', 51.46943, 7.080476, 161.15),
('8001911', 'Essen-Kray Süd', 'Essen', 'EEKS', 51.458055, 7.074655, 106.2),
('8001912', 'Essen-Kupferdreh', 'Essen', 'EEKU', 51.390945, 7.080247, 119.35),
('8001913', 'Essen-Steele Ost', 'Essen', 'EESO', 51.444201, 7.088561, 199.2),
('8001914', 'Essen-Überruhr', 'Essen', 'EEUE', 51.428541, 7.068716, 89.55),
('8001915', 'Essen-Werden', 'Essen', 'EEWD', 51.386828, 6.997845, 151.75),
('8001919', 'Eßleben', 'Werneck', 'NEN', 49.943101, 10.085225, 28.8),
('8001920', 'Esslingen (Neckar)', 'Esslingen am Neckar', 'TE', 48.73881, 9.30008, 454.45),
('8001921', 'Esslingen-Mettingen', 'Esslingen am Neckar', 'TEME', 48.747083, 9.27583, 98.45),
('8001922', 'Vierkirchen-Esterhofen', 'Vierkirchen', 'MESH', 48.361118, 11.445108, 60.05),
('8001924', 'Etelsen', 'Langwedel', 'HETL', 52.999203, 9.123745, 31.05),
('8001925', 'Etterzhausen', 'Nittendorf', 'NET', 49.030609, 11.978031, 54.95),
('8001926', 'Ettlingen West', 'Ettlingen', 'RETL', 48.947182, 8.387878, 106.55),
('8001928', 'Etzbach', 'Etzbach', 'EEZB', 50.7813234, 7.68865943, 31),
('8001929', 'Etzelwang', 'Etzelwang', 'NEW', 49.525525, 11.586408, 54.3),
('8001932', 'Etzenricht', 'Etzenricht', 'NEZ', 49.628817, 12.098291, 3.15),
('8001933', 'Eubigheim', 'Ahorn (Baden)', 'TEU', 49.501732, 9.538015, 29.75),
('8001935', 'Euerdorf', 'Euerdorf', 'NEU', 50.149535, 10.027633, 23.1),
('8001941', 'Eutin', 'Eutin', 'AEU', 54.135343, 10.610123, 137.65),
('8001942', 'Eutingen (Baden)', 'Pforzheim', 'TEB', 48.909846, 8.743772, 85.6),
('8001943', 'Gevelsberg-Knapp', 'Gevelsberg-Knapp', 'EGVA', 51.336964, 7.377884, 43.5),
('8001944', 'Eutingen Nord', 'Eutingen/Gäu', 'TETN', 48.4847, 8.7531, 56.35),
('8001946', 'Eyach', 'Starzach', 'TEY', 48.446288, 8.783101, 37),
('8001949', 'Eystrup', 'Eystrup', 'HETR', 52.783369, 9.23139, 36.6),
('8001950', 'Fachingen (Lahn)', 'Birlenbach', 'FFAN', 50.361781, 7.992566, 29.4),
('8001953', 'Fahrenkrug', 'Fahrenkrug', 'AFK', 53.943962, 10.253159, 36.5),
('8001954', 'Fahrnau', 'Schopfheim', 'RFN', 47.66156, 7.839425, 53.75),
('8001957', 'Fallersleben', 'Wolfsburg', 'HF', 52.423496, 10.717325, 92.9),
('8001958', 'Bad Fallingbostel', 'Fallingbostel', 'HFAL', 52.862925, 9.700233, 31.5),
('8001961', 'Farchant', 'Farchant', 'MFCH', 47.53097, 11.11486, 56.35),
('8001963', 'Fasanenpark', 'Unterhaching', 'MFP', 48.079713, 11.609378, 134.75),
('8001965', 'Faurndau', 'Göppingen', 'TFAU', 48.710807, 9.616047, 98.35),
('8001966', 'Feldolling', 'Feldkirchen-Westerham', 'MFOL', 47.895336, 11.852244, 29.8),
('8001967', 'Favoritepark', 'Ludwigsburg', 'TFV', 48.909209, 9.180233, 80.35),
('8001969', 'Feilitzsch', 'Feilitzsch', 'NFZ', 50.364324, 11.934034, 23.65),
('8001970', 'Feldafing', 'Feldafing', 'MFA', 47.946938, 11.290224, 70.2),
('8001971', 'Feldberg-Bärental', 'Feldberg-Bärental', 'RFB', 47.871444, 8.098294, 24.15),
('8001972', 'Feldhausen', 'Bottrop', 'EFEL', 51.614953, 6.973216, 98.9),
('8001973', 'Feldkirchen (b München)', 'Feldkirchen', 'MFK', 48.151846, 11.732103, 125.65),
('8001974', 'Fellbach', 'Fellbach', 'TFE', 48.820049, 9.269978, 207.1),
('8001976', 'Ferndorf (Kr Siegen)', 'Kreuztal', 'EFER', 50.959453, 8.009227, 32.55),
('8001977', 'Felde', 'Felde', 'AFEB', 54.309847, 9.947018, 55.1),
('8001978', 'Feucht', 'Feucht', 'NFT', 49.381947, 11.204207, 96.2),
('8001982', 'Fichtenberg', 'Fichtenberg', 'TFI', 48.987346, 9.700763, 46.15),
('8001983', 'Filsen', 'Filsen', 'FFI', 50.238894, 7.583509, 31.95),
('8001984', 'Filderstadt', 'Filderstadt', 'TFIL', 48.676493, 9.217709, 146.7),
('8001985', 'Finningerstraße', 'Neu-Ulm', 'MFNS', 48.389993, 10.026228, 75),
('8001988', 'Feucht Ost', 'Feucht', 'NFTO', 49.376032, 11.220502, 42.75),
('8001989', 'Fischbach (b Nürnberg)', 'Nürnberg', 'NFI', 49.41334, 11.17407, 144.8),
('8001990', 'Fischbach-Camphausen', 'Quierschied', 'SFC', 49.304744, 7.031132, 31.8),
('8001991', 'Fischbach-Weierbach', 'Idar-Oberstein', 'SFWB', 49.738901, 7.404671, 61.9),
('8001992', 'Fischbachau', 'Fischbachau', 'MFBU', 47.7056536, 11.9335395, 29.5),
('8001995', 'Fischen', 'Fischen', 'MFN', 47.456591, 10.271717, 53.3),
('8001996', 'Esting', 'Esting', 'MESG', 48.212196, 11.317322, 123.45),
('8001998', 'Fischhausen-Neuhaus', 'Schliersee', 'MFIN', 47.7062601, 11.873281, 27.5),
('8002004', 'Boppard-Fleckertshöhe', 'Boppard', 'KFLH', 50.197925, 7.577889, 32.75),
('8002010', 'Flieden', 'Flieden', 'FFD', 50.421382, 9.576616, 33.7),
('8002011', 'Flintbek', 'Flintbek', 'AFT', 54.243349, 10.062913, 69.2),
('8002012', 'Flintsbach', 'Flintsbach', 'MFLI', 47.724252, 12.128024, 28.6),
('8002013', 'Flörsheim (Main)', 'Flörsheim (Main)', 'FFH', 50.017211, 8.431013, 86.5),
('8002014', 'Flomersheim', 'Frankenthal', 'RFLO', 49.513958, 8.333801, 44.35),
('8002018', 'Föhren', 'Föhren', 'SFOE', 49.857099, 6.767531, 50.25),
('8002019', 'Förbau', 'Schwarzenbach a.d.Saale', 'NFOE', 50.207519, 11.910685, 13.1),
('8002020', 'Förtschendorf', 'Pressig', 'NFDF', 50.392901, 11.350128, 14.7),
('8002023', 'Forchheim (b Karlsruhe)', 'Rheinstetten', 'RFM', 48.964785, 8.338934, 50.45),
('8002024', 'Forchheim (Oberfr)', 'Forchheim (Oberfr)', 'NFO', 49.71707, 11.069859, 195.05),
('8002025', 'Frankenthal Süd', 'Frankenthal', 'RFTS', 49.522649, 8.349558, 74.15),
('8002026', 'Fornsbach', 'Murrhardt', 'TFB', 48.975445, 9.642498, 36),
('8002027', 'Forsthaus', 'Krefeld', 'KFOS', 51.303412, 6.503498, 57.65),
('8002029', 'Forth', 'Eckental', 'NFH', 49.591698, 11.221457, 32.8),
('8002030', 'Friedrichshafen Ost', 'Friedrichshafen', 'TFOS', 47.651706, 9.502018, 36.15),
('8002034', 'Frankfurt (Main) Mühlberg', 'Frankfurt am Main', 'FMUL', 50.101609, 8.701504, 282.15),
('8002036', 'Frankenstein (Pfalz)', 'Frankenstein Pfalz', 'RFST', 49.438867, 7.969802, 34.2),
('8002038', 'Frankfurt (Main) Lokalbahnhof', 'Frankfurt am Main', 'FLBF', 50.102171, 8.693025, 653.05),
('8002039', 'Frankfurt (Main) Ost', 'Frankfurt am Main', 'FFO', 50.112574, 8.70864, 389.6),
('8002040', 'Frankfurt am Main Stadion', 'Frankfurt am Main', 'FSP', 50.068228, 8.633247, 133.05),
('8002041', 'Frankfurt (Main) Süd', 'Frankfurt am Main', 'FFS', 50.099365, 8.686457, 857.25),
('8002042', 'Frankfurt (Main) West', 'Frankfurt am Main', 'FFW', 50.118864, 8.639335, 448.35),
('8002043', 'Frankfurt-Berkersheim', 'Frankfurt am Main', 'FFBK', 50.176486, 8.697827, 106.7),
('8002044', 'Frankfurt-Frankfurter Berg', 'Frankfurt am Main', 'FFBS', 50.170266, 8.676551, 93.6),
('8002045', 'Frankfurt-Eschersheim', 'Frankfurt am Main', 'FFES', 50.158583, 8.655431, 559),
('8002046', 'Frankfurt-Griesheim', 'Frankfurt am Main', 'FGM', 50.094334, 8.606394, 251.05),
('8002047', 'Frankfurt-Louisa', 'Frankfurt am Main', 'FLS', 50.083956, 8.670369, 179),
('8002048', 'Frankfurt-Mainkur', 'Frankfurt am Main', 'FFMK', 50.134603, 8.767437, 286.6),
('8002049', 'Frankfurt-Nied', 'Frankfurt am Main', 'FFND', 50.102519, 8.570734, 209.55),
('8002050', 'Frankfurt (Main) Niederrad', 'Frankfurt am Main', 'FNI', 50.081283, 8.637075, 298.45),
('8002051', 'Frankfurt-Höchst Farbwerke', 'Frankfurt am Main', 'FFAW', 50.098558, 8.528732, 190.05),
('8002052', 'Frankfurt-Rödelheim', 'Frankfurt am Main', 'FRH', 50.124615, 8.607026, 317.75),
('8002053', 'Frankfurt-Sindlingen', 'Frankfurt am Main', 'FSIN', 50.087497, 8.512259, 166.35),
('8002054', 'Frankfurt-Sossenheim', 'Frankfurt am Main', 'FSO', 50.115074, 8.553526, 169.5),
('8002055', 'Frankfurt-Zeilsheim', 'Frankfurt am Main', 'FFZH', 50.090124, 8.506011, 168),
('8002057', 'Frauenau', 'Frauenau', 'NFU', 48.987653, 13.300048, 20.1),
('8002058', 'Frankfurt (Main) Ostendstraße', 'Frankfurt am Main', 'FOST', 50.112562, 8.696987, 492.7),
('8002059', 'Frankfurt (Main) Stresemannallee', 'Frankfurt am Main', 'FSTL', 50.094438, 8.671248, 183.95),
('8002060', 'Frankfurt am Main Gateway Gardens', 'Frankfurt (Main)', 'FFGG', 50.0565739, 8.59449506, 176.1),
('8002063', 'Freden (Leine)', 'Freden', 'HFRE', 51.927787, 9.899006, 28.2),
('8002065', 'Freiberg (Neckar)', 'Freiberg am Neckar', 'TFG', 48.930107, 9.197796, 105),
('8002066', 'Freiburg-Landwasser', 'Freiburg', 'RFLW', 48.0288, 7.81086, 152.9),
('8002067', 'Freiburg-Herdern', 'Freiburg im Breisgau', 'RFHE', 48.008237, 7.850973, 145.1),
('8002068', 'Freiburg-Littenweiler', 'Freiburg', 'RFLT', 47.981672, 7.895133, 213.2),
('8002069', 'Freiburg-St Georgen', 'Freiburg', 'RFSG', 47.975496, 7.803006, 93.5),
('8002070', 'Freiburg-Wiehre', 'Freiburg', 'RFWI', 47.982413, 7.854127, 147.7),
('8002071', 'Freiburg-Zähringen', 'Freiburg', 'RFZ', 48.024363, 7.863734, 140.45),
('8002073', 'Meschede-Freienohl', 'Meschede', 'EFRE', 51.366422, 8.169484, 55.5),
('8002074', 'Freihalden', 'Jettingen-Scheppach', 'MFHD', 48.384704, 10.5022, 27),
('8002075', 'Freihöls', 'Fensterbach', 'NFR', 49.4015378, 12.0193553, 6.15),
('8002076', 'Freihung', 'Freihung', 'NFRE', 49.627221, 11.902879, 23.45),
('8002077', 'Freiburg-Klinikum', 'Freiburg', 'RFK', 48.005562, 7.842755, 89.4),
('8002078', 'Freising', 'Freising', 'MFR', 48.395195, 11.744539, 324.95),
('8002080', 'Frellstedt', 'Frellstedt', 'HFST', 52.213749, 10.909994, 33.9),
('8002083', 'Fremersdorf', 'Merzig', 'SFF', 49.410083, 6.647867, 49.4),
('8002085', 'Freilassing-Hofham', 'Freilassing', 'MFLH', 47.831196, 12.968277, 27.6),
('8002086', 'Fresenburg', 'Bad Oldesloe', 'AFN', 53.842599, 10.390584, 23.4),
('8002092', 'Freusburg Siedlung', 'Kirchen', 'EFBU', 50.815983, 7.897253, 40.2),
('8002095', 'Frickhofen', 'Dornburg', 'FFRN', 50.504908, 8.030676, 30.8),
('8002096', 'Fridingen (b Tuttlingen)', 'Fridingen', 'TFD', 48.031822, 8.93606, 56.25),
('8002099', 'Friedberg (b Augsburg)', 'Friedberg', 'MFDB', 48.352043, 10.982487, 123.25),
('8002100', 'Friedelhausen', 'Lollar', 'FFN', 50.671607, 8.710961, 46.35),
('8002102', 'Friedland (Han)', 'Friedland', 'HFRI', 51.421562, 9.914746, 52.9),
('8002103', 'Ludwigsau-Friedlos', 'Ludwigsau-Friedlos', 'FFL', 50.896879, 9.743325, 39.8),
('8002104', 'Friedrich Wilhelmshütte', 'Troisdorf', 'KFWH', 50.802044, 7.159382, 89.15),
('8002105', 'Friedberg Süd', 'Friedberg (Hessen)', 'FGS', 50.320279, 8.747646, 51.9),
('8002106', 'Friedrichsberg', 'Hamburg', 'AFBG', 53.576328, 10.057433, 241.25),
('8002108', 'Friedrichsdorf (Taunus)', 'Friedrichsdorf (Taunus)', 'FFRI', 50.25249, 8.644776, 139.75),
('8002109', 'Friedrichsfeld (Niederrhein)', 'Voerde', 'EFFD', 51.628486, 6.645499, 81.4),
('8002110', 'Friedrichshafen Hafen', 'Friedrichshafen', 'TFH', 47.651208, 9.482819, 157.7),
('8002111', 'Friedrichshafen-Fischbach', 'Friedrichshafen', 'TFF', 47.672481, 9.417383, 74.35),
('8002114', 'Friedrichssegen', 'Lahnstein', 'KFGN', 50.3119546, 7.65073299, 34.3),
('8002115', 'Friedrichstadt', 'Friedrichstadt', 'AFD', 54.377487, 9.079258, 28.05),
('8002116', 'Friedrichstal (Baden)', 'Stutensee', 'RFTL', 49.1009702, 8.47413898, 79.8),
('8002117', 'Friedrichsthal (Saar)', 'Friedrichsthal (Saar)', 'SFI', 49.320061, 7.08913, 64.2),
('8002120', 'Friedrichshafen Flughafen', 'Meckenbeuren', 'TFFL', 47.672213, 9.523714, 52.65),
('8002122', 'Friedrichshafen Landratsamt', 'Friedrichshafen', 'TFLA', 47.657146, 9.451988, 92.8),
('8002123', 'Friesenheim (Baden)', 'Friesenheim', 'RFH', 48.381589, 7.862948, 42.35),
('8002127', 'Frimmersdorf', 'Grevenbroich', 'KFRI', 51.0461427, 6.56654119, 37.35),
('8002130', 'Fröndenberg-Frömern', 'Fröndenberg (Ruhr)', 'EFRM', 51.499263, 7.735929, 29.2),
('8002132', 'Friedrichsthal Mitte', 'Friedrichsthal (Saar)', 'SFIM', 49.32716, 7.093916, 46.2),
('8002133', 'Frommern', 'Balingen', 'TFR', 48.244034, 8.872122, 43.15),
('8002134', 'Fronhausen (Lahn)', 'Fronhausen', 'FFRL', 50.706333, 8.698651, 48.25),
('8002137', 'Fürfurt', 'Weinbach', 'FFUR', 50.430492, 8.253138, 26.1),
('8002141', 'Fürstenfeldbruck', 'Fürstenfeldbruck', 'MFB', 48.171656, 11.262148, 210.5),
('8002149', 'Fürth Westvorstadt', 'Fürth', 'NFWS', 49.4690305, 10.9714794, 41.4),
('8002150', 'Fürth (Odenw)', 'Fürth (Odenw)', 'RFUE', 49.648534, 8.781003, 62.7),
('8002152', 'Fürth-Burgfarrnbach', 'Fürth', 'NFBB', 49.491033, 10.923627, 96.9),
('8002153', 'Fürth-Dambach', 'Fürth', 'NFDB', 49.46074, 10.970196, 64),
('8002154', 'Fürth-Klinikum', 'Fürth', 'NFKL', 49.4833145, 10.9670269, 362.45),
('8002155', 'Fürth-Unterfürberg', 'Fürth-Unterfürberg', 'NFUF', 49.474914, 10.957532, 83.7),
('8002156', 'Füssen', 'Füssen', 'MFSN', 47.570497, 10.697813, 34.1),
('8002159', 'Furth im Wald', 'Furth im Wald', 'NFW', 49.309812, 12.838811, 25),
('8002161', 'Furth (b Deisenhofen)', 'Oberhaching', 'MFU', 48.035521, 11.593281, 87.6),
('8002162', 'Gablingen', 'Gablingen', 'MGAL', 48.463417, 10.850752, 39.05),
('8002165', 'Gärtringen', 'Gärtringen', 'TGT', 48.640912, 8.908993, 91.1),
('8002166', 'Gäufelden', 'Gäufelden', 'TGFD', 48.559661, 8.850308, 105.4),
('8002168', 'Gaildorf West', 'Gaildorf', 'TGAW', 49.003822, 9.753892, 93.5),
('8002171', 'Gaimersheim', 'Gaimersheim', 'MGH', 48.798789, 11.36979, 54.7),
('8002173', 'Gaißach', 'Gaißach', 'MGAI', 47.737467, 11.575401, 36.2),
('8002175', 'Galgenschanze', 'Kaiserslautern', 'SGSZ', 49.43549, 7.744124, 53.6),
('8002179', 'Ganderkesee', 'Ganderkesee', 'HGKE', 53.035251, 8.542777, 34),
('8002180', 'Garbeck', 'Balve', 'EGAR', 51.321459, 7.839903, 24.7),
('8002182', 'Garbenteich', 'Pohlheim', 'FGA', 50.540288, 8.745273, 49.25),
('8002185', 'Garding', 'Garding', 'AGD', 54.327014, 8.783783, 32.15),
('8002187', 'Garmisch-Partenkirchen', 'Garmisch-Partenkirchen', 'MGP', 47.491452, 11.097013, 96.9),
('8002191', 'Gau Bickelheim', 'Gau Bickelheim', 'FGBM', 49.840292, 8.020291, 28.6),
('8002195', 'Gaubüttelbrunn', 'Wittighausen', 'TGRN', 49.6344384, 9.85445201, 28.9),
('8002198', 'Gauting', 'Gauting', 'MGT', 48.070658, 11.376146, 104.65),
('8002203', 'Geeste', 'Geeste', 'HGEE', 52.598094, 7.312044, 31.85),
('8002205', 'Geigant', 'Waldmünchen', 'NGET', 49.323354, 12.681424, 14.8),
('8002206', 'Geilenkirchen', 'Geilenkirchen', 'KGEK', 50.961039, 6.124518, 118.15),
('8002207', 'Geilhausen', 'Windeck', 'KGEH', 50.77157, 7.638667, 24.6),
('8002209', 'Geiselhöring', 'Geiselhöring', 'MGLG', 48.822392, 12.392077, 22.8),
('8002210', 'Geisenbrunn', 'Gilching', 'MGIB', 48.109157, 11.324847, 58.5),
('8002212', 'Geisenheim', 'Geisenheim', 'FGSM', 49.985973, 7.968804, 64.75),
('8002214', 'Geisingen', 'Geisingen', 'RGSN', 47.921342, 8.653951, 47.45),
('8002217', 'Geislingen West', 'Geislingen (Steige)', 'TGW', 48.630766, 9.821909, 71.4),
('8002218', 'Geislingen (Steige)', 'Geislingen (Steige)', 'TG', 48.619358, 9.841941, 119.45),
('8002220', 'Geitau', 'Bayrischzell', 'MGEU', 47.693887, 11.966403, 25),
('8002222', 'Geldern', 'Geldern', 'KGE', 51.513289, 6.319336, 86.15),
('8002223', 'Gelsenkirchen Zoo', 'Gelsenkirchen', 'EGZO', 51.537686, 7.111104, 167.85),
('8002224', 'Gelsenkirchen-Buer Nord', 'Gelsenkirchen', 'EGBN', 51.587245, 7.050593, 233.3),
('8002225', 'Gelsenkirchen-Buer Süd', 'Gelsenkirchen', 'EGBS', 51.549085, 7.040156, 113.35),
('8002226', 'Gelsenkirchen-Hassel', 'Gelsenkirchen', 'EGHS', 51.610858, 7.066571, 72.25),
('8002227', 'Gelsenkirchen-Rotthausen', 'Gelsenkirchen', 'EGRO', 51.492642, 7.089009, 49.1),
('8002233', 'Genderkingen', 'Genderkingen', 'MGKG', 48.69584, 10.885159, 28.45),
('8002235', 'Gengenbach', 'Gengenbach', 'RGB', 48.404659, 8.010192, 56.9),
('8002236', 'Felsberg-Gensungen', 'Felsberg', 'FGEF', 51.131122, 9.43563, 37.55),
('8002237', 'Georgensgmünd', 'Georgensgmünd', 'NGE', 49.1833514, 11.0161758, 68.5),
('8002238', 'Gennweiler', 'Illingen-Gennweiler', 'SGN', 49.369979, 7.049984, 52.2),
('8002239', 'Germersheim Mitte/Rhein', 'Germersheim', 'RGEH', 49.219876, 8.379305, 69.15),
('8002240', 'Geradstetten', 'Remshalden', 'TGES', 48.805203, 9.439753, 77.05),
('8002241', 'Germersheim Süd/Nolte', 'Germersheim', 'RGES', 49.208341, 8.373755, 20.7),
('8002242', 'Gerhausen', 'Blaubeuren', 'TGEH', 48.39972, 9.806227, 33.55),
('8002243', 'Gerlachsheim', 'Lauda-Königshofen', 'TGLH', 49.580886, 9.710612, 52.2),
('8002244', 'Gerlenhofen', 'Neu-Ulm', 'MGLH', 48.351332, 10.037282, 33.95),
('8002247', 'Gernlinden', 'Maisach', 'MGLD', 48.212765, 11.300378, 96.25),
('8002249', 'Gernsheim', 'Gernsheim', 'FGHM', 49.753598, 8.4902, 46.7),
('8002251', 'Geroldshausen', 'Geroldshausen', 'TGN', 49.686941, 9.903994, 29.3),
('8002254', 'Gersfeld (Rhön)', 'Gersfeld (Rhön)', 'FGFD', 50.449413, 9.914847, 17.45),
('8002256', 'Gersthofen', 'Gersthofen', 'MGHF', 48.42302, 10.861193, 37.9),
('8002259', 'Gertenbach', 'Witzenhausen-Gertenbach', 'FGTB', 51.379732, 9.804709, 51.95),
('8002262', 'Geseke', 'Geseke', 'EGK', 51.64523, 8.510292, 58.5),
('8002263', 'Gessertshausen', 'Gessertshausen', 'MGHN', 48.333715, 10.732382, 70.4),
('8002265', 'Gettenau-Bingenheim', 'Echzell', 'FGGB', 50.379191, 8.885796, 42.45),
('8002266', 'Gettorf', 'Gettorf', 'AGF', 54.409893, 9.978678, 67.6),
('8002267', 'Gevelsberg Hbf', 'Gevelsberg', 'EGVH', 51.324399, 7.33976, 106.45),
('8002268', 'Gevelsberg West', 'Gevelsberg', 'KGVW', 51.317276, 7.313845, 61.45),
('8002269', 'Gießen Oswaldsgarten', 'Gießen', 'FGOG', 50.588355, 8.669138, 224.35),
('8002272', 'Giengen (Brenz)', 'Giengen (Brenz)', 'TGB', 48.620023, 10.236994, 57.35),
('8002274', 'Gifhorn-Stadt', 'Gifhorn', 'HGIS', 52.479774, 10.54294, 129.1),
('8002275', 'Gilching-Argelsried', 'Gilching', 'MGCH', 48.105674, 11.299598, 94.8),
('8002278', 'Gingen (Fils)', 'Gingen (Fils)', 'TGI', 48.661039, 9.787826, 67.3),
('8002280', 'Girod', 'Girod', 'FGIR', 50.454329, 7.902936, 21.85),
('8002281', 'Gittelde', 'Gittelde', 'HGT', 51.787337, 10.203025, 30.95),
('8002283', 'Gladbeck Ost', 'Gladbeck', 'EGBO', 51.575531, 6.994813, 212.7),
('8002284', 'Gladbeck-Zweckel', 'Gladbeck', 'EZK', 51.59027, 6.984424, 137.6),
('8002286', 'Glan-Münchweiler', 'Glan-Münchweiler', 'SGM', 49.470176, 7.444848, 30.9),
('8002288', 'Glauburg-Glauberg', 'Glauburg', 'FGBG', 50.313752, 8.996016, 33.75),
('8002290', 'Glesch', 'Bergheim', 'KGL', 50.971261, 6.589633, 58.95),
('8002293', 'Glückstadt', 'Glückstadt', 'AGST', 53.788606, 9.42832, 57.15),
('8002296', 'Goch', 'Goch', 'KGO', 51.681824, 6.160862, 68.1),
('8002299', 'Höxter-Godelheim', 'Höxter', 'HGOH', 51.735123, 9.356871, 41.2),
('8002300', 'Godramstein', 'Landau', 'RGOR', 49.20685, 8.076028, 31.05),
('8002301', 'Göbelnrod', 'Grünberg', 'FGOE', 50.597631, 8.921448, 24),
('8002304', 'Göhrde', 'Nahrendorf', 'AGH', 53.167749, 10.851118, 9.3),
('8002315', 'Dreieich-Götzenhain', 'Dreieich', 'FGOZ', 49.994216, 8.7322, 63.45),
('8002319', 'Gokels', 'Gokels', 'AGK', 54.118755, 9.470081, 28.9),
('8002320', 'Goldenstedt (Oldb)', 'Goldenstedt', 'HGOL', 52.800611, 8.394579, 24.75),
('8002321', 'Goldhausen', 'Ruppach-Goldhausen', 'FGDH', 50.46142, 7.873064, 23.1),
('8002329', 'Gosberg', 'Pinzberg', 'NGG', 49.7044583, 11.1092055, 20.55),
('8002333', 'Goßmannsdorf', 'Ochsenfurt', 'NGOD', 49.684959, 10.025594, 36.35),
('8002334', 'Gottenheim', 'Gottenheim', 'RGH', 48.051653, 7.727832, 63.7),
('8002335', 'Gotteszell', 'Zachenberg-Gotteszell', 'NGZ', 48.958131, 12.983435, 37.25),
('8002337', 'Gottmadingen', 'Gottmadingen', 'RG', 47.737401, 8.77543, 58.4),
('8002339', 'Gräfelfing', 'Gräfelfing', 'MGFL', 48.119774, 11.425571, 107.15),
('8002340', 'Gräfenberg', 'Gräfenberg', 'NGFG', 49.6416263, 11.2503648, 28.3),
('8002341', 'Gräfendorf', 'Gräfendorf', 'NG', 50.118279, 9.737162, 17.55),
('8002342', 'Gräveneck', 'Weinbach', 'FGRK', 50.451905, 8.250757, 38),
('8002343', 'Grafenaschau', 'Murnau', 'MGRA', 47.667029, 11.1374, 35.4),
('8002344', 'Grafenau', 'Grafenau', 'NGFU', 48.856168, 13.393327, 23.5),
('8002345', 'Graben-Neudorf Nord', 'Graben-Neudorf', 'RGNN', 49.177958, 8.494096, 37.7),
('8002346', 'Graben (Lechfeld) Gewerbepark', 'Graben', 'MGRL', 48.199148, 10.852411, 29.4),
('8002347', 'Grafing Bahnhof', 'Grafing', 'MGB', 48.043226, 11.940423, 108.55),
('8002348', 'Grafing Stadt', 'Grafing', 'MGRS', 48.047217, 11.962758, 73.9),
('8002349', 'Grafling-Arzting', 'Grafling-Arzting', 'NGFA', 48.889645, 12.973322, 28.95),
('8002351', 'Grafrath', 'Grafrath', 'MGF', 48.132096, 11.153259, 75.2),
('8002358', 'Grebenstein', 'Grebenstein', 'FGSN', 51.447238, 9.420533, 57.5),
('8002365', 'Grenzach', 'Grenzach-Wyhlen', 'RGRZ', 47.5509, 7.659506, 79.1),
('8002369', 'Greven', 'Greven', 'EGRV', 52.089829, 7.599341, 108.55),
('8002370', 'Lennestadt-Grevenbrück', 'Lennestadt', 'EGVB', 51.141781, 8.017977, 79.6),
('8002373', 'Grießen (Baden)', 'Klettgau-Grießen', 'RGSS', 47.628432, 8.396003, 9.6),
('8002374', 'Edermünde-Grifte', 'Edermünde-Grifte', 'FGRF', 51.209958, 9.448855, 48.5),
('8002377', 'Gröbenzell', 'Gröbenzell', 'MGRZ', 48.194919, 11.374107, 138.25),
('8002378', 'Bad Grönenbach', 'Bad Grönenbach', 'MGNB', 47.882468, 10.253715, 23),
('8002380', 'Grombach', 'Bad Rappenau', 'RGM', 49.226145, 8.996902, 28.05),
('8002382', 'Bad Vilbel-Gronau', 'Bad Vilbel', 'FGRN', 50.191529, 8.783203, 44.25),
('8002383', 'Gronsdorf', 'Haar', 'MGDF', 48.118401, 11.698619, 133.6),
('8002386', 'Groß Gerau-Dornberg', 'Groß Gerau-Dornberg', 'FDG', 49.912279, 8.494709, 117.55),
('8002388', 'Groß Karben', 'Karben', 'FGKA', 50.23184, 8.753528, 82.05),
('8002389', 'Frechen-Königsdorf', 'Frechen', 'KFKO', 50.936501, 6.777846, 121.95),
('8002391', 'Groß Rohrheim', 'Groß Rohrheim', 'FGRO', 49.714066, 8.476857, 35.85),
('8002393', 'Groß Umstadt Mitte', 'Groß Umstadt', 'FGRU', 49.865213, 8.924171, 90.75),
('8002399', 'Großarmschlag', 'Grafenau', 'NGRS', 48.885723, 13.375921, 21.35),
('8002400', 'Großauheim (Kr Hanau)', 'Hanau', 'FGAU', 50.107054, 8.943902, 104.55),
('8002402', 'Großbüllesheim', 'Euskirchen', 'KGBU', 50.686747, 6.816188, 41.6),
('8002403', 'Großburgwedel', 'Burgwedel', 'HGBW', 52.50682, 9.858535, 60.45),
('8002405', 'Groß Düngen', 'Bad Salzdetfurth', 'HGDN', 52.09773, 10.020077, 34.3),
('8002409', 'Großen Buseck', 'Buseck', 'FGRB', 50.60574, 8.782999, 44.15),
('8002410', 'Großen Linden', 'Linden', 'FGL', 50.527851, 8.661998, 58.7),
('8002411', 'Großenbrode', 'Großenbrode', 'AGRO', 54.36631, 11.080779, 27),
('8002412', 'Großenkneten', 'Großenkneten', 'HGRK', 52.945057, 8.241136, 32.3),
('8002413', 'Großenlüder', 'Großenlüder', 'FGLR', 50.592936, 9.550001, 32.35),
('8002416', 'Großgeschaidt', 'Heroldsberg', 'NGRG', 49.565031, 11.172204, 33.3),
('8002420', 'Großhelfendorf', 'Aying', 'MGHD', 47.94606, 11.78126, 38.2),
('8002422', 'Großhesselohe Isartalbahnhof', 'Pullach', 'MGOI', 48.071068, 11.530945, 88.25),
('8002424', 'Großkarolinenfeld', 'Großkarolinenfeld', 'MGK', 47.888827, 12.084824, 39.1),
('8002425', 'Großkrotzenburg', 'Großkrotzenburg', 'FGK', 50.087726, 8.982792, 77.15),
('8002430', 'Heddesheim/Hirschberg', 'Heddesheim', 'RGCH', 49.509408, 8.633746, 80.65),
('8002432', 'Großwalbur', 'Meeder', 'NGRW', 50.32719, 10.849282, 17.65),
('8002434', 'Grub am Forst', 'Grub am Forst', 'NGUF', 50.227523, 11.025858, 51.9),
('8002435', 'Grub (Oberbay)', 'Poing', 'MGRB', 48.164523, 11.782559, 75.7),
('8002436', 'Grub (Oberpf)', 'Waldmünchen (Grub)', 'NGRU', 49.357856, 12.681653, 11.95),
('8002439', 'Grünberg (Oberhess)', 'Grünberg', 'FGRG', 50.596589, 8.959931, 53.7),
('8002441', 'Grünebach Ort', 'Grünebach', 'EGNO', 50.777143, 7.90235, 22.2),
('8002442', 'Grünebacher Hütte', 'Grünebach', 'EGNH', 50.781656, 7.891546, 43.8),
('8002444', 'Grünstadt Nord', 'Grünstadt', 'RGRN', 49.573355, 8.170781, 29),
('8002445', 'Grüntal/Wittlensweiler', 'Freudenstadt', 'TGRW', 48.475399, 8.460747, 29.1),
('8002447', 'Grünsfeld', 'Grünsfeld', 'TGRS', 49.604933, 9.745447, 28.55),
('8002448', 'Grunbach', 'Remshalden', 'TGC', 48.81036, 9.420029, 70.2),
('8002452', 'Güdingen', 'Saarbrücken', 'SGD', 49.198242, 7.030701, 75.15),
('8002454', 'Koblenz-Güls', 'Koblenz-Güls', 'SGS', 50.3408489, 7.54900485, 45.95),
('8002457', 'Gündlkofen', 'Bruckberg', 'MGKF', 48.526159, 12.033642, 36.35),
('8002458', 'Günzach', 'Günzach', 'MGNZ', 47.819599, 10.439565, 28.5),
('8002461', 'Gütersloh Hbf', 'Gütersloh', 'EGLO', 51.906941, 8.385071, 255.45),
('8002462', 'Gummersbach', 'Gummersbach', 'KGU', 51.023632, 7.56631, 150.05),
('8002465', 'Gundelfingen', 'Gundelfingen', 'RGDN', 48.044025, 7.874185, 57.1),
('8002466', 'Gundelfingen (Bay)', 'Gundelfingen', 'MGUF', 48.548779, 10.377186, 30.3),
('8002467', 'Gundelsdorf', 'Kronach', 'NGD', 50.279917, 11.301455, 14.2),
('8002468', 'Gundelshausen', 'Kelheim', 'NGU', 48.94488, 12.003553, 21.75),
('8002470', 'Gundelsheim (Neckar)', 'Gundelsheim (Neckar)', 'RGUN', 49.282933, 9.15787, 54.55),
('8002473', 'Gundersheim (Rheinhess)', 'Gundersheim', 'FGUH', 49.690167, 8.196596, 33.95),
('8002474', 'Guntersblum', 'Guntersblum', 'FGUB', 49.79198, 8.351257, 63.5),
('8002477', 'Gustorf', 'Grevenbroich', 'KGUS', 51.067173, 6.570011, 30),
('8002478', 'Gutach (Breisgau)', 'Gutach', 'RGTA', 48.113325, 7.988493, 67.05),
('8002480', 'Gutach Freilichtmuseum', 'Gutach (Schwarzwaldbahn)', 'RGTF', 48.271677, 8.198572, 10.55),
('8002484', 'Guxhagen', 'Guxhagen', 'FGX', 51.204322, 9.482159, 63.4),
('8002489', 'Lörrach-Haagen/Messe', 'Lörrach', 'RHAG', 47.633233, 7.680893, 121.7),
('8002490', 'Haan', 'Haan', 'KHAN', 51.18812, 6.998018, 110.2),
('8002491', 'Haar', 'Haar b. München', 'MHR', 48.111413, 11.73115, 195.55),
('8002494', 'Hachenburg', 'Hachenburg', 'KHAC', 50.664001, 7.822895, 50.95),
('8002495', 'Hadamar', 'Hadamar', 'FHAD', 50.447188, 8.043453, 46.75),
('8002496', 'Hademarschen', 'Hanerau-Hademarschen', 'AHNU', 54.122809, 9.414475, 38.65),
('8002498', 'Hähnlein-Alsbach', 'Alsbach-Hähnlein', 'FHAE', 49.73935, 8.606664, 104.5),
('8002499', 'Hämelerwald', 'Lehrte', 'HHAE', 52.354704, 10.110601, 64.7),
('8002501', 'Häuserhof', 'Nidda', 'FHHF', 50.418594, 8.939159, 28.7),
('8002504', 'Haffkrug', 'Scharbeutz', 'AHAF', 54.054189, 10.742682, 51.8),
('8002506', 'Hagelstadt', 'Hagelstadt', 'NHA', 48.895859, 12.214829, 42.1),
('8002507', 'Hagen (Han)', 'Neustadt am Rübenberge', 'HHAG', 52.57369, 9.408946, 28),
('8002509', 'Gevelsberg-Kipp', 'Gevelsberg-Kipp', 'KGVK', 51.31993, 7.327172, 82.5),
('8002512', 'Hagen-Heubing', 'Hagen', 'EHGI', 51.352318, 7.423087, 106.25),
('8002514', 'Hagen-Oberhagen', 'Hagen', 'EHGO', 51.351114, 7.478792, 115.55),
('8002515', 'Hagenbach', 'Hagenbach', 'RHGB', 49.01628, 8.253223, 22.9),
('8002517', 'Hagenbüchach', 'Hagenbüchach', 'NHBH', 49.536347, 10.767799, 21.4),
('8002520', 'Feucht-Moosbach', 'Feucht', 'NFTM', 49.387913, 11.260901, 44.1),
('8002523', 'Haidenaab-Göppmannsbühl', 'Speichersdorf', 'NHAG', 49.885777, 11.820045, 20.4),
('8002524', 'Haiger Obertor', 'Haiger', 'FHGO', 50.741208, 8.201961, 41),
('8002526', 'Hailer-Meerholz', 'Gelnhausen', 'FHME', 50.189671, 9.150665, 67.85),
('8002528', 'Rodgau-Hainhausen', 'Rodgau-Hainhausen', 'FHHN', 50.04022, 8.875611, 80.85),
('8002531', 'Hainburg Hainstadt', 'Hainburg', 'FHDT', 50.078113, 8.938135, 67.65),
('8002532', 'Haitz-Höchst', 'Gelnhausen', 'FHAI', 50.208634, 9.226821, 53),
('8002533', 'Halbmeil', 'Wolfach-Halbmeil', 'RHAM', 48.290749, 8.270454, 26.7),
('8002534', 'Hallbergmoos', 'Hallbergmoos', 'MHMO', 48.309167, 11.714334, 120.85),
('8002535', 'Halver-Oberbrügge', 'Halver', 'EOBG', 51.191867, 7.574042, 53.35),
('8002536', 'Haldern (Rheinl)', 'Rees', 'EHAD', 51.772558, 6.455832, 35.25),
('8002537', 'Halen', 'Lotte-Halen', 'HHAL', 52.339122, 7.945044, 31),
('8002539', 'Halle (Westf)', 'Halle (Westf)', 'EHAL', 52.057295, 8.357729, 57.1),
('8002542', 'Hallstadt (b Bamberg)', 'Hallstadt (b Bamberg)', 'NHAH', 49.929551, 10.885454, 55.55),
('8002545', 'Halstenbek', 'Halstenbek', 'AHKS', 53.630377, 9.839092, 142.6),
('8002546', 'Haltingen', 'Weil am Rhein', 'RHL', 47.612837, 7.611683, 46.3),
('8002547', 'Hamburg Airport (Flughafen)', 'Hamburg', 'AAI', 53.63235, 10.006646, 118.4),
('8002548', 'Hamburg Dammtor', 'Hamburg', 'ADF', 53.560751, 9.989566, 854.55),
('8002549', 'Hamburg Hbf', 'Hamburg', 'AH', 53.552736, 10.006909, 889.6),
('8002550', 'Holstenstraße', 'Hamburg', 'AHST', 53.561762, 9.949741, 730.2),
('8002551', 'Elbbrücken', 'Hamburg', 'AELB', 53.534824, 10.0246596, 185.55),
('8002553', 'Hamburg-Altona', 'Hamburg', 'AA', 53.552695, 9.935175, 874.6),
('8002554', 'Hamburg-Bergedorf', 'Hamburg', 'ABG', 53.489832, 10.206171, 527.45),
('8002555', 'Eidelstedt', 'Hamburg', 'AE', 53.595887, 9.907097, 313.85),
('8002556', 'Fischbek', 'Hamburg', 'AFIB', 53.474731, 9.819561, 143.7),
('8002557', 'Hamburg-Neugraben', 'Hamburg', 'ANR', 53.474143, 9.852048, 268.9),
('8002558', 'Hamburg-Rahlstedt', 'Hamburg', 'ARAL', 53.604857, 10.154396, 331.5),
('8002559', 'Stellingen', 'Hamburg', 'ASTL', 53.589843, 9.918336, 325.45),
('8002560', 'Hamburg-Wandsbek', 'Hamburg-Marienthal', 'AWN', 53.569971, 10.077224, 151.75),
('8002561', 'Wilhelmsburg', 'Hamburg', 'AWFS', 53.498936, 10.007006, 399.8),
('8002565', 'Hammah', 'Hammah', 'AHAM', 53.612143, 9.368728, 24.6),
('8002567', 'Hammelburg', 'Hammelburg', 'NHG', 50.120041, 9.882966, 23.05),
('8002568', 'Hammelburg Ost', 'Hammelburg', 'NHGO', 50.115889, 9.902111, 20.9),
('8002570', 'Hammerau', 'Ainring', 'MHAU', 47.795883, 12.946134, 28.45),
('8002571', 'Hamminkeln', 'Hamminkeln', 'EHK', 51.735104, 6.601745, 51.9),
('8002572', 'Hanau Nord', 'Hanau', 'FHN', 50.141433, 8.925848, 211.7),
('8002573', 'Hanau West', 'Hanau', 'FHW', 50.131949, 8.908818, 181.75),
('8002574', 'Hanau-Wilhelmsbad', 'Hanau', 'FHWB', 50.143872, 8.88325, 80.35),
('8002575', 'Handeloh', 'Handeloh', 'AHAN', 53.241693, 9.844711, 25.8),
('8002578', 'Happurg', 'Happurg', 'NHAP', 49.500052, 11.468355, 24.8),
('8002580', 'Hannover Bismarckstraße', 'Hannover', 'HHBI', 52.356456, 9.769728, 237.5),
('8002581', 'Hannover-Bornum', 'Hannover', 'HHBO', 52.350246, 9.679538, 61.3),
('8002584', 'Hannover-Kleefeld', 'Hannover', 'HKL', 52.373607, 9.79061, 218.05),
('8002585', 'Hannover-Leinhausen', 'Hannover', 'HLEI', 52.396853, 9.6763, 166.5),
('8002586', 'Hannover-Linden/Fischerhof', 'Hannover', 'HLI R', 52.352636, 9.723114, 342.85),
('8002588', 'Hanweiler-Bad Rilchingen', 'Kleinblittersdorf', 'SHN', 49.118753, 7.049986, 20.1),
('8002589', 'Hannover-Flughafen', 'Langenhagen', 'HLGF', 52.458725, 9.699105, 30.65),
('8002592', 'Harblek', 'Oldenswort/ OT Harblek', 'AHA', 54.361971, 8.962646, 23.55),
('8002593', 'Harburg (Schwab)', 'Harburg (Schwaben)', 'MHRG', 48.778898, 10.698455, 25.05),
('8002594', 'Hardegsen', 'Hardegsen', 'HHRD', 51.65902, 9.826032, 18.3),
('8002596', 'Hardhof', 'Langenzenn', 'NHHF', 49.496925, 10.784726, 26.7),
('8002598', 'Haren (Ems)', 'Haren', 'HHAR', 52.785123, 7.301428, 25.95),
('8002605', 'Harsdorf', 'Harsdorf', 'NH', 50.027762, 11.566273, 26.65),
('8002607', 'Harsum', 'Harsum', 'HHRS', 52.206496, 9.965697, 38.05),
('8002609', 'Hartershofen', 'Steinsfeld', 'NHAR', 49.416762, 10.242238, 22.45),
('8002610', 'Harthaus', 'Germering', 'MHHS', 48.133502, 11.387867, 95.45),
('8002612', 'Hartmannshof', 'Pommelsbrunn', 'NHS', 49.498858, 11.554562, 59.8)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8002615', 'Hasbergen (Kr Osnabrück)', 'Hasbergen', 'HHSB', 52.241697, 7.953967, 69.25),
('8002621', 'Haslach', 'Haslach', 'RHS', 48.28004, 8.087975, 61.6),
('8002623', 'Haspelmoor', 'Hattenhofen', 'MHMR', 48.223263, 11.098784, 36),
('8002625', 'Hassel (Saar)', 'St. Ingbert', 'SHSS', 49.263323, 7.171309, 22.2),
('8002628', 'Hasselbrook', 'Hamburg', 'AHSB', 53.564711, 10.056129, 299.65),
('8002630', 'Haßfurt', 'Haßfurt', 'NHT', 50.033323, 10.509998, 58.45),
('8002632', 'Haßloch (Pfalz)', 'Haßloch', 'RHLO', 49.371956, 8.253396, 54.8),
('8002633', 'Haßmersheim', 'Haßmersheim', 'RHAS', 49.30403, 9.154129, 24.75),
('8002634', 'Haste (Han)', 'Haste', 'HHAS', 52.379656, 9.389097, 70.7),
('8002635', 'Hattenheim', 'Eltville', 'FHAT', 50.013663, 8.0568, 51.7),
('8002637', 'Hattersheim (Main)', 'Hattersheim (Main)', 'FHAS', 50.067879, 8.489638, 120.55),
('8002638', 'Hattert', 'Müschenbach', 'KHAT', 50.676034, 7.776343, 24.95),
('8002639', 'Hattingen (Ruhr)', 'Hattingen', 'EHAT', 51.400911, 7.169865, 90.8),
('8002640', 'Hattingen (Ruhr) Mitte', 'Hattingen Mitte', 'EHTM', 51.397198, 7.180538, 130.4),
('8002641', 'Hattorf', 'Hattorf am Harz', 'HHTF', 51.646223, 10.235999, 28.85),
('8002643', 'Hatzenport', 'Hatzenport', 'SHZ', 50.227678, 7.413508, 34.4),
('8002648', 'Hauenstein Mitte', 'Hauenstein', 'SHAM', 49.199169, 7.849564, 25.25),
('8002649', 'Hauenstein (Pfalz)', 'Hauenstein', 'SHAU', 49.201394, 7.830006, 25.4),
('8002651', 'Haupeltshofen', 'Aletshausen', 'MHPH', 48.180467, 10.38243, 13.8),
('8002655', 'Hauptstuhl', 'Hauptstuhl', 'SHPT', 49.401974, 7.490949, 37.2),
('8002656', 'Hausen i Tal', 'Beuron', 'THAT', 48.080408, 9.027574, 12.15),
('8002664', 'Hausen (Schwab)', 'Salgen', 'MHNS', 48.101004, 10.482517, 17.5),
('8002666', 'Hausen-Raitbach', 'Schopfheim', 'RHSN', 47.67931, 7.846041, 47.35),
('8002667', 'Hausham', 'Hausham', 'MHHM', 47.750412, 11.840257, 36.45),
('8002670', 'Havixbeck', 'Havixbeck', 'EHBK', 51.966713, 7.407711, 38.45),
('8002673', 'Hechingen', 'Hechingen', 'THCH', 48.359601, 8.968775, 215.05),
('8002674', 'Hechthausen', 'Hechthausen', 'AHEN', 53.638716, 9.228071, 36.45),
('8002677', 'Hedemünden', 'Hann.Münden-Hedemünden', 'FHED', 51.392164, 9.762144, 30.6),
('8002678', 'Hedersdorf', 'Schnaittach', 'NHED', 49.569344, 11.338705, 29.6),
('8002680', 'Hamm-Heessen', 'Hamm (Heessen)', 'EHE', 51.709195, 7.831551, 66.95),
('8002681', 'HD-Weststadt/Südstadt', 'Heidelberg', 'RHBF', 49.398324, 8.688749, 293.2),
('8002682', 'Heggen', 'Finnentrop', 'EHEG', 51.153517, 7.963238, 33.3),
('8002683', 'Hegne', 'Allensbach', 'RHGN', 47.706037, 9.099572, 53.7),
('8002684', 'Heidelberg-Orthopädie', 'Heidelberg', 'RHBO', 49.409995, 8.774913, 132.4),
('8002685', 'Heidelberg-Altstadt', 'Heidelberg', 'RHKA', 49.415237, 8.720887, 185.35),
('8002686', 'Heidelberg-Kirchheim/Rohrbach', 'Heidelberg-Kirchheim', 'RHKM', 49.379389, 8.675383, 100.65),
('8002687', 'Heidelberg-Pfaffengrund/Wieblingen', 'Heidelberg-Wieblingen', 'RHBP', 49.411929, 8.64157, 141.15),
('8002689', 'Heidenheim', 'Heidenheim', 'THD', 48.68017, 10.156642, 230.45),
('8002690', 'Heidenheim-Mergelstetten', 'Heidenheim', 'THDM', 48.653279, 10.160976, 27.3),
('8002691', 'Heidenheim-Schnaitheim', 'Heidenheim', 'THDS', 48.708281, 10.15876, 40.25),
('8002692', 'Heidesheim (Rheinhess)', 'Heidesheim', 'FHEI', 49.997023, 8.111318, 97.7),
('8002694', 'Heidkrug', 'Delmenhorst', 'HHEI', 53.057093, 8.680195, 67.1),
('8002695', 'Schortens-Heidmühle (Oldb)', 'Schortens', 'HHDM', 53.542158, 7.946367, 33.1),
('8002696', 'Heigenbrücken', 'Heigenbrücken', 'NHEI', 50.02286, 9.380805, 37.35),
('8002699', 'Heilbronn Sülmertor', 'Heilbronn', 'THST', 49.151601, 9.220598, 118.95),
('8002700', 'Heilbronn Trappensee', 'Heilbronn', 'TTPS', 49.140282, 9.25257, 53.35),
('8002704', 'Heiligenstein (Pfalz)', 'Römerberg', 'RHN', 49.28566, 8.393726, 46.65),
('8002705', 'Heilsbronn', 'Heilsbronn', 'NHE', 49.34595, 10.791053, 61.75),
('8002707', 'Heimbach (Nahe)', 'Heimbach', 'SHB', 49.617676, 7.231047, 4.2),
('8002710', 'Heimenkirch', 'Heimenkirch', 'MHMK', 47.628909, 9.9021, 37.15),
('8002711', 'Heimersheim', 'Bad Neuenahr-Ahrweiler', 'KHEH', 50.54745, 7.174409, 59),
('8002715', 'Heimstetten', 'Kirchheim', 'MHEM', 48.158755, 11.759659, 121.5),
('8002716', 'Alheim-Heinebach', 'Alheim', 'FHEB', 51.045739, 9.664423, 31.8),
('8002724', 'Heinzenhausen', 'Heinzenhausen', 'SHZH', 49.6255955, 7.60743678, 21.2),
('8002727', 'Heitersheim', 'Heitersheim', 'RHE', 47.879859, 7.646194, 73.8),
('8002733', 'Helmbrechts', 'Helmbrechts', 'NHB', 50.2338, 11.724351, 15.7),
('8002737', 'Helpup', 'Oerlinghausen', 'EHEP', 51.97738, 8.714725, 28.25),
('8002745', 'Hemmerde', 'Unna (Hemmerde)', 'EHMD', 51.553942, 7.803364, 48.65),
('8002746', 'Hemmersdorf (Saar)', 'Rehlingen-Siersburg', 'SHEM', 49.353998, 6.614569, 38.4),
('8002748', 'Hemsbach', 'Hemsbach', 'RHCH', 49.590869, 8.648722, 118.85),
('8002751', 'Henfenfeld', 'Henfenfeld', 'NHD', 49.501412, 11.38655, 47.1),
('8002753', 'Hennef (Sieg)', 'Hennef (Sieg)', 'KHEN', 50.773332, 7.284592, 229.3),
('8002754', 'Hennen', 'Iserlohn', 'EHNE', 51.437155, 7.646847, 67.05),
('8002757', 'Heppenheim (Bergstr)', 'Heppenheim', 'FHP', 49.641553, 8.633379, 158.3),
('8002760', 'Herbertingen Ort', 'Herbertingen', 'THTO', 48.05357, 9.433397, 25.9),
('8002761', 'Herbertshofen', 'Meitingen', 'MHEH', 48.529528, 10.848027, 34.7),
('8002763', 'Herbolzheim (Breisgau)', 'Herbolzheim', 'RHZ', 48.223866, 7.767638, 58.95),
('8002764', 'Herbolzheim (Jagst)', 'Neudenau', 'THZ', 49.281494, 9.259824, 25.8),
('8002766', 'Herbrechtingen', 'Herbrechtingen', 'THC', 48.625634, 10.170334, 57),
('8002768', 'Herchen', 'Windeck', 'KHEC', 50.771269, 7.521349, 67.5),
('8002769', 'Herdecke', 'Herdecke', 'EHCK', 51.404806, 7.432619, 64.6),
('8002770', 'Herdorf', 'Herdorf', 'EHF', 50.778301, 7.953074, 36.6),
('8002773', 'Hergershausen', 'Babenhausen', 'FHER', 49.936802, 8.916575, 50.15),
('8002775', 'Hennef Im Siegbogen', 'Hennef (Sieg)', 'KHES', 50.773156, 7.313288, 59.35),
('8002776', 'Hermaringen', 'Hermaringen', 'THMA', 48.594584, 10.258331, 36.65),
('8002779', 'Herne-Börnig', 'Herne', 'EHBO', 51.554789, 7.26835, 81.45),
('8002782', 'Heroldsberg', 'Heroldsberg', 'NHER', 49.5286137, 11.1499214, 37),
('8002783', 'Heroldsberg Nord', 'Heroldsberg', 'NHEN', 49.544582, 11.146804, 39.5),
('8002784', 'Herrath', 'Mönchengladbach', 'KHER', 51.104316, 6.367399, 30.85),
('8002785', 'Herrenberg', 'Herrenberg', 'THE', 48.593991, 8.862662, 246.05),
('8002789', 'Herrlingen', 'Blaustein', 'THL', 48.417731, 9.89773, 66.65),
('8002792', 'Herrsching', 'Herrsching', 'MHI', 47.998849, 11.170571, 48.5),
('8002793', 'Hersbruck (links Pegnitz)', 'Hersbruck', 'NHL', 49.500462, 11.435143, 55.85),
('8002794', 'Hersbruck (rechts Pegnitz)', 'Hersbruck', 'NHR', 49.510073, 11.423826, 193.25),
('8002797', 'Herten (Baden)', 'Rheinfelden', 'RHRT', 47.549507, 7.739663, 28.55),
('8002798', 'Herxheim am Berg', 'Herxheim', 'RHXB', 49.509491, 8.190044, 29.4),
('8002800', 'Herzberg Schloß', 'Herzberg am Harz', 'HHBS', 51.654495, 10.332804, 26.2),
('8002801', 'Herzebrock', 'Herzebrock', 'EHEZ', 51.880225, 8.236268, 32.85),
('8002806', 'Herzogenrath', 'Herzogenrath', 'KHEZ', 50.870916, 6.094486, 267.05),
('8002810', 'Hesseln', 'Halle (Westf)', 'EHLN', 52.068397, 8.311956, 22.5),
('8002812', 'Hessisch Oldendorf', 'Hessisch Oldendorf', 'HHSO', 52.1665718, 9.24387395, 40.3),
('8002813', 'Höchst-Hetschbach', 'Höchst i. Odw.', 'FHET', 49.807596, 8.983195, 24),
('8002814', 'Hettenhausen', 'Gersfeld (Rhön)', 'FHH', 50.448397, 9.814657, 21),
('8002815', 'Beerfelden-Hetzbach', 'Oberzent', 'FHZ', 49.594899, 8.992856, 20.85),
('8002817', 'Hetzerath', 'Hetzerath', 'SHR', 49.878134, 6.798385, 45),
('8002820', 'Heufeld', 'Bruckmühl', 'MHEU', 47.871195, 11.96738, 39),
('8002821', 'Heufeldmühle', 'Bruckmühl', 'MHFM', 47.877551, 11.934356, 37),
('8002822', 'Heusenstamm', 'Heusenstamm', 'FHEU', 50.060069, 8.802202, 135.9),
('8002824', 'Hiddenhausen-Schweicheln', 'Hiddenhausen', 'HHIS', 52.15844, 8.668239, 53.05),
('8002826', 'Hilchenbach', 'Hilchenbach', 'EHIB', 50.99226, 8.107146, 33.2),
('8002827', 'Hildbrandsgrün', 'Münchberg', 'NHGN', 50.210375, 11.728323, 19.1),
('8002828', 'Hilden Süd', 'Hilden', 'KHIS', 51.163682, 6.937366, 243),
('8002830', 'Hildesheim Ost', 'Hildesheim', 'HHIO', 52.146551, 9.963169, 134.65),
('8002835', 'Hillnhütten', 'Hilchenbach', 'EHIL', 50.972778, 8.071317, 32.2),
('8002838', 'Hilpoltstein', 'Hilpoltstein', 'NHP', 49.188773, 11.184146, 27.3),
('8002841', 'Münster-Hiltrup', 'Münster-Hiltrup', 'EHIT', 51.904755, 7.654281, 175.45),
('8002843', 'Himmelpforten', 'Himmelpforten', 'AHPF', 53.623301, 9.310465, 28.6),
('8002844', 'Himmelreich', 'Kirchzarten - Himmelreich', 'RHIM', 47.958616, 7.991356, 60.8),
('8002845', 'Himmelstadt', 'Himmelstadt', 'NHIS', 49.923438, 9.808214, 36.65),
('8002847', 'Hinterweidenthal', 'Hinterweidenthal', 'SHWP', 49.201538, 7.747673, 35.4),
('8002848', 'Hinterzarten', 'Hinterzarten', 'RHIZ', 47.906278, 8.106033, 62.15),
('8002850', 'Hinrichssegen', 'Bruckmühl', 'MHRS', 47.874416, 11.950658, 39),
('8002852', 'Hirsau', 'Calw', 'THI', 48.734059, 8.73679, 52.55),
('8002853', 'Hirschaid', 'Hirschaid', 'NHI', 49.8192614, 10.9914458, 81.65),
('8002856', 'Hirschfelden', 'Krumbach (Schwaben)', 'MHFN', 48.2898021, 10.3622937, 20.4),
('8002857', 'Hirschhorn (Neckar)', 'Hirschhorn (Neckar)', 'RHO', 49.442668, 8.896055, 47.1),
('8002858', 'Hirschhorn (Pfalz)', 'Hirschhorn', 'SHIH', 49.515588, 7.681008, 19.8),
('8002861', 'Boppard-Hirzenach', 'Hirzenach-Boppard', 'KHIR', 50.175075, 7.648436, 27.85),
('8002864', 'Hittfeld', 'Seevetal-Hittfeld', 'AHIF', 53.403712, 9.974525, 44.35),
('8002865', 'Hitzacker', 'Hitzacker', 'AHZ', 53.139158, 11.038199, 8),
('8002868', 'Hochdahl', 'Erkrath', 'KHO', 51.218832, 6.944419, 103.1),
('8002869', 'Hochdahl-Millrath', 'Erkrath-Hochdahl', 'KHOM', 51.216501, 6.966684, 140.75),
('8002872', 'Hochheim (Main)', 'Hochheim (Main)', 'FHM', 50.004253, 8.350398, 77.9),
('8002873', 'Hochkamp', 'Hamburg', 'AHPS', 53.56137, 9.842076, 198.6),
('8002875', 'Hochspeyer', 'Hochspeyer', 'SHY', 49.443993, 7.904244, 50.9),
('8002877', 'Maintal Ost', 'Maintal', 'FHD', 50.14234, 8.836714, 108.65),
('8002878', 'Hochstadt-Marktzeuln', 'Hochstadt-Marktzeuln', 'NHM', 50.1531325, 11.1715293, 66.6),
('8002879', 'Hochstätten (Pfalz)', 'Hochstätten', 'SHST', 49.763342, 7.829096, 25.95),
('8002880', 'Hochstetten (Nahe)', 'Hochstetten', 'SHS', 49.798662, 7.510962, 43.65),
('8002881', 'Hochwang', 'Ichenhausen', 'MHWG', 48.389121, 10.298007, 19.8),
('8002883', 'Hockenheim', 'Hockenheim', 'RHK', 49.317414, 8.537385, 74.75),
('8002884', 'Hodenhagen', 'Hodenhagen', 'HHOD', 52.766564, 9.595056, 28.5),
('8002886', 'Altenstadt-Höchst', 'Altenstadt', 'FHTN', 50.269767, 8.923418, 30.25),
('8002888', 'Höchstädt (Donau)', 'Höchstädt', 'MHDT', 48.618309, 10.566218, 33.3),
('8002892', 'Höfingen', 'Leonberg', 'THFG', 48.814986, 9.025315, 116.25),
('8002894', 'Höhenkirchen-Siegertsbrunn', 'Höhenkirchen-Siegertsbrun', 'MHSB', 48.018465, 11.719226, 76.35),
('8002895', 'Höhmühlbach', 'Rieschweiler-Mühlbach', 'SHMB', 49.243893, 7.526028, 24.45),
('8002898', 'Höllenthal', 'Naila', 'NHTL', 50.3638, 11.683818, 25.75),
('8002899', 'Höllriegelskreuth', 'Pullach', 'MHRK', 48.043452, 11.509752, 89),
('8002903', 'Wildeck-Hönebach', 'Wildeck-Hönebach', 'FHNB', 50.935432, 9.944241, 21.6),
('8002912', 'Hörlkofen', 'Wörth', 'MHLK', 48.242591, 11.942341, 30.15),
('8002915', 'Hörstel', 'Hörstel', 'HHTL', 52.295686, 7.591557, 42.75),
('8002916', 'Hörstmar (Lippe)', 'Lemgo', 'EHOM', 52.012502, 8.844978, 57.8),
('8002918', 'Hösbach', 'Hösbach', 'NHOE', 49.999713, 9.229008, 54.5),
('8002919', 'Hösel', 'Ratingen-Hösel', 'EHOS', 51.341521, 6.893231, 106.05),
('8002920', 'Hövelhof', 'Hövelhof', 'EHOV', 51.823991, 8.661685, 94.65),
('8002921', 'Hövelriege', 'Hövelhof', 'EHVR', 51.865123, 8.642067, 27.25),
('8002923', 'Höxter Rathaus', 'Höxter Rathaus', 'HHXR', 51.772604, 9.381918, 31.7),
('8002924', 'Hof Hbf', 'Hof', 'NHO', 50.307743, 11.923067, 125.2),
('8002927', 'Hof-Neuhof', 'Hof-Neuhof', 'NHON', 50.321538, 11.904711, 32.85),
('8002929', 'Hofeld', 'Namborn', 'SHFD', 49.511922, 7.159755, 27.6),
('8002930', 'Hofen (b Aalen)', 'Aalen', 'THOF', 48.872692, 10.114407, 46.95),
('8002931', 'Hoffenheim', 'Sinsheim', 'RHFF', 49.272037, 8.838411, 47.85),
('8002932', 'Hoffnungsthal', 'Rösrath', 'KHOF', 50.911363, 7.196513, 48.65),
('8002933', 'Hofgeismar', 'Hofgeismar', 'FHFG', 51.499186, 9.395461, 140.45),
('8002934', 'Hofheim (Ried)', 'Lampertheim', 'FHOR', 49.659467, 8.40897, 79.45),
('8002935', 'Hofheim (Taunus)', 'Hofheim (Taunus)', 'FHF', 50.084471, 8.443842, 190.9),
('8002939', 'Hohegrete', 'Pracht', 'KHOG', 50.76484, 7.642228, 31.1),
('8002940', 'Hohenbrunn', 'Hohenbrunn', 'MHOB', 48.046572, 11.698872, 100.1),
('8002941', 'Krefeld-Hohenbudberg Chempark', 'Krefeld', 'KHB', 51.373529, 6.66446, 52.7),
('8002943', 'Hohenecken', 'Kaiserslautern', 'SKLH', 49.4157895, 7.69929171, 32.75),
('8002944', 'Hoheneggelsen', 'Söhlde-Hoheneggelsen', 'HHEG', 52.200177, 10.19782, 30),
('8002946', 'Hoheneichen', 'Hamburg', 'AHCH', 53.635478, 10.067648, 130.5),
('8002953', 'Hohenlimburg', 'Hagen', 'EHOG', 51.348854, 7.571686, 154.65),
('8002954', 'Hohenpeißenberg', 'Hohenpeißenberg', 'MHPG', 47.788795, 10.999251, 26.9),
('8002955', 'Hohenschäftlarn', 'Schäftlarn', 'MHSL', 47.991299, 11.457513, 61.75),
('8002956', 'Hohenstadt (Mittelfr)', 'Pommelsbrunn', 'NHOH', 49.518339, 11.491465, 31.95),
('8002958', 'Hohensülzen', 'Hohensülzen', 'FHSU', 49.621788, 8.214173, 25.5),
('8002959', 'Hohenwestedt', 'Hohenwestedt', 'AHWT', 54.086589, 9.654161, 47.75),
('8002962', 'Holdorf (Oldb)', 'Holdorf', 'HHDF', 52.574971, 8.138367, 27.95),
('8002967', 'Holm-Seppensen', 'Buchholz i.d. Nordheide', 'AHES', 53.284812, 9.870008, 41.55),
('8002969', 'Holtensen / Linderte', 'Ronnenberg', 'HHOL', 52.271953, 9.653221, 34.65),
('8002972', 'Rosendahl-Holtwick', 'Rosendahl-Holtwick', 'EHW', 51.998391, 7.122568, 43),
('8002976', 'Holzhausen (Kr Siegen)', 'Burbach', 'EHOZ', 50.739322, 8.135495, 19.55),
('8002978', 'Bad Holzhausen', 'Preußisch Oldendorf', 'HHZH', 52.289097, 8.545854, 48.65),
('8002979', 'Holzheim (b Neuss)', 'Neuss', 'KHOZ', 51.165653, 6.664626, 65.9),
('8002980', 'Holzkirchen', 'Holzkirchen', 'MHO', 47.884384, 11.697234, 163.35),
('8002988', 'Honrath', 'Lohmar-Honrath', 'KHOR', 50.910589, 7.252882, 61.25),
('8002992', 'Hoppecke', 'Brilon', 'EHOP', 51.378059, 8.640059, 19.1),
('8002994', 'Hoppingen', 'Harburg (Schwaben)', 'MHOP', 48.803817, 10.653198, 23.7),
('8002995', 'Hoppstädten (Nahe)', 'Hoppstädten', 'SHPS', 49.615527, 7.195011, 21.2),
('8002998', 'Horb-Heiligenfeld', 'Horb', 'THBH', 48.467796, 8.660151, 28.95),
('8003000', 'Horn-Bad Meinberg', 'Horn-Bad Meinberg', 'EHBM', 51.881518, 8.955092, 67.85),
('8003001', 'Hornberg', 'Hornberg', 'RHBG', 48.211895, 8.23294, 37.65),
('8003002', 'Horneburg', 'Horneburg', 'AHOG', 53.508677, 9.57655, 67.55),
('8003003', 'Horst (Holst)', 'Horst', 'AHOT', 53.804596, 9.645156, 38.05),
('8003008', 'Hoykenkamp', 'Ganderkesee', 'HHOY', 53.069799, 8.598683, 40.05),
('8003010', 'Hubacker', 'Lautenbach', 'RHAR', 48.507398, 8.135691, 21.35),
('8003014', 'Hüfingen Mitte', 'Hüfingen', 'RHFM', 47.928963, 8.490065, 58.25),
('8003015', 'Hofgeismar-Hümme', 'Hofgeismar-Hümme', 'FHMM', 51.542923, 9.401965, 48.3),
('8003016', 'Hünfeld', 'Hünfeld', 'FHUE', 50.673271, 9.762453, 49.7),
('8003018', 'Siegen-Geisweid', 'Siegen', 'EHTG', 50.915581, 8.014352, 137),
('8003020', 'Siegen-Weidenau', 'Siegen', 'ESW', 50.895966, 8.029842, 236.5),
('8003021', 'Hüttingen', 'Hüttingen', 'SHT', 49.967418, 6.585008, 32.15),
('8003022', 'Hulb', 'Böblingen-Hulb', 'THUB', 48.679267, 8.982644, 82.15),
('8003024', 'Huglfing', 'Huglfing', 'MHUG', 47.776736, 11.140552, 33.65),
('8003025', 'Hugstetten', 'March', 'RHU', 48.048247, 7.783929, 115.7),
('8003030', 'Huntlosen', 'Großenkneten', 'HHUL', 52.990817, 8.26652, 29.4),
('8003032', 'Husby', 'Husby', 'AY', 54.764372, 9.575505, 49.55),
('8003033', 'Huttenheim', 'Philippsburg', 'RHTT', 49.197162, 8.472636, 30),
('8003035', 'Ibach', 'Oppenau', 'RIB', 48.455116, 8.162739, 20.75),
('8003036', 'Ibbenbüren', 'Ibbenbüren', 'HI', 52.276867, 7.721486, 83.7),
('8003038', 'Ichenhausen', 'Ichenhausen', 'MIHN', 48.370187, 10.302138, 32.1),
('8003039', 'Icking', 'Icking', 'MIC', 47.953249, 11.436647, 59.6),
('8003040', 'Idar-Oberstein', 'Idar-Oberstein', 'SIDO', 49.699368, 7.32123, 141.95),
('8003041', 'Idstein (Taunus)', 'Idstein', 'FIST', 50.21599, 8.257264, 110.15),
('8003042', 'Igel', 'Igel', 'SIG', 49.70737, 6.550679, 68.4),
('8003044', 'Igensdorf', 'Igensdorf', 'NIDF', 49.620122, 11.23453, 44),
('8003052', 'Ihringen', 'Ihringen', 'RIR', 48.04041, 7.648777, 31.75),
('8003053', 'Fuldatal-Ihringshausen', 'Fuldatal-Ihringshausen', 'FIH', 51.348591, 9.52607, 129.1),
('8003057', 'Illertissen', 'Illertissen', 'MILT', 48.222828, 10.099942, 77.1),
('8003058', 'Illesheim', 'Illesheim', 'NILL', 49.479731, 10.382648, 24.4),
('8003059', 'Illingen (Saar)', 'Illingen (Saar)', 'SILG', 49.376422, 7.048966, 39),
('8003060', 'Illingen (Württ)', 'Illingen', 'TIL', 48.956588, 8.921162, 82.2),
('8003061', 'Immendingen Mitte', 'Immendingen', 'RIMM', 47.937109, 8.735162, 51),
('8003062', 'Immenhausen (Hess)', 'Immenhausen', 'FIM', 51.426902, 9.464397, 42.75),
('8003063', 'Immenreuth', 'Immenreuth', 'NIM', 49.911344, 11.86966, 21.75),
('8003064', 'Immensen-Arpke', 'Lehrte', 'HIMS', 52.391356, 10.084479, 41.3),
('8003065', 'Immenstadt', 'Immenstadt', 'MIMS', 47.559203, 10.213999, 104.7),
('8003066', 'Immendingen Zimmern', 'Immendingen', 'RIMZ', 47.932876, 8.714051, 21.3),
('8003070', 'Imsweiler', 'Imsweiler', 'SIM', 49.597656, 7.807976, 28.2),
('8003072', 'Indersdorf', 'Indersdorf', 'MIDR', 48.352391, 11.378446, 52.9),
('8003073', 'Ingelbach', 'Ingelbach', 'KING', 50.688903, 7.726214, 23.2),
('8003074', 'Ingolstadt Audi', 'Ingolstadt', 'MIA', 48.7904959, 11.4074564, 90.4),
('8003075', 'Ingelheim', 'Ingelheim', 'FIL', 49.976277, 8.053716, 198.25),
('8003076', 'Ingolstadt Nord', 'Ingolstadt', 'MIN', 48.7736902, 11.4322495, 217.3),
('8003078', 'Aukrug', 'Aukrug', 'AAU', 54.082398, 9.78581, 32.9),
('8003079', 'Inningen', 'Augsburg', 'MINI', 48.311336, 10.868876, 86.8),
('8003080', 'Insheim', 'Insheim', 'RIN', 49.1571657, 8.15213442, 29.55),
('8003081', 'Iphofen', 'Iphofen', 'NI', 49.6967974, 10.2551472, 31),
('8003083', 'Ipsheim', 'Ipsheim', 'NIP', 49.5255, 10.485764, 23.65),
('8003086', 'Irrenlohe', 'Schwandorf', 'NIR', 49.362776, 12.101376, 19.2),
('8003088', 'Iserbrook', 'Hamburg', 'AIS', 53.576606, 9.814049, 133.15),
('8003090', 'Iserlohnerheide', 'Iserlohn', 'EILH', 51.399861, 7.69221, 89.8),
('8003091', 'Isernhagen', 'Isernhagen', 'HIHG', 52.486091, 9.803842, 29.05),
('8003092', 'Ismaning', 'Ismaning', 'MIS', 48.226012, 11.679489, 171.55),
('8003096', 'Isselhorst-Avenwedde', 'Gütersloh', 'EIAV', 51.939976, 8.438524, 72.1),
('8003098', 'Istein', 'Efringen-Kirchen', 'RIT', 47.660889, 7.542943, 28.7),
('8003100', 'Ittling', 'Straubing-Ittling', 'NIL', 48.884909, 12.637998, 49.5),
('8003101', 'Ittlingen', 'Ittlingen', 'RITL', 49.187119, 8.93458, 18),
('8003102', 'Itzehoe', 'Itzehoe', 'AIZ', 53.923873, 9.510287, 283.3),
('8003103', 'Itzelberg', 'Königsbronn', 'TIT', 48.730681, 10.1363, 30.8),
('8003104', 'Bad Münstereifel-Iversheim', 'Bad Münstereifel', 'KIV', 50.583034, 6.769162, 35.15),
('8003105', 'Jaderberg', 'Jaderberg', 'HJAH', 53.344878, 8.184538, 34.45),
('8003108', 'Jägersfreude', 'Saarbrücken', 'SJF', 49.265758, 7.00497, 116.55),
('8003111', 'Jagstzell', 'Jagstzell', 'TJZ', 49.031239, 10.098819, 18.1),
('8003115', 'Jarrenwisch', 'Oesterwurth/OTJarrenwisch', 'AJHH', 54.212081, 8.962896, 22.2),
('8003123', 'Jettingen', 'Jettingen', 'MJET', 48.399126, 10.445473, 27),
('8003124', 'Jever', 'Jever', 'HJ', 53.568715, 7.89298, 33.35),
('8003125', 'Jockgrim', 'Jockgrim', 'RJO', 49.092289, 8.272272, 29.7),
('8003129', 'Jossa', 'Sinntal - Jossa', 'NJS', 50.232506, 9.604178, 26.7),
('8003130', 'Jüchen', 'Jüchen', 'KJUC', 51.097113, 6.500923, 60.85),
('8003131', 'Rodgau-Jügesheim', 'Rodgau', 'FJUE', 50.025984, 8.878957, 92.9),
('8003135', 'Jünkerath', 'Jünkerath', 'KJU', 50.344769, 6.580939, 58),
('8003137', 'Jungfernstieg', 'Hamburg', 'AJUS', 53.552194, 9.993883, 851.9),
('8003143', 'Kahl (Main)', 'Kahl (Main)', 'FKLM', 50.07687, 9.005468, 83.25),
('8003144', 'Hesseneck-Kailbach', 'Oberzent', 'FKAI', 49.539338, 9.077482, 16),
('8003146', 'Kainzenbad', 'Garmisch-Partenkirchen', 'MKAI', 47.482981, 11.116723, 36.5),
('8003148', 'Kaisersesch', 'Kaisersesch', 'SKAI', 50.232102, 7.129573, 19.35),
('8003150', 'Kaiserslautern Pfaffwerk', 'Kaiserslautern Pfaffwerk', 'SKLP', 49.434714, 7.751248, 49.7),
('8003151', 'Kaiserslautern West', 'Kaiserslautern', 'SKLW', 49.447535, 7.749812, 70.45),
('8003154', 'Kalchreuth', 'Kalchreuth', 'NKAL', 49.558442, 11.139993, 38.75),
('8003158', 'Kall', 'Kall', 'KKAL', 50.538493, 6.557283, 90.45),
('8003160', 'Hürth-Kalscheuren', 'Hürth-Kalscheuren', 'KKAS', 50.875671, 6.910223, 157),
('8003165', 'Langenhagen - Kaltenweide', 'Langenhagen', 'HKAW', 52.480085, 9.736342, 43.7),
('8003166', 'Kalthof (Kr Iserlohn)', 'Iserlohn', 'EKAL', 51.425059, 7.672364, 61.55),
('8003168', 'Kamen', 'Kamen', 'EKAM', 51.585224, 7.661, 149.6),
('8003169', 'Kamen-Methler', 'Kamen-Methler', 'EKME', 51.567379, 7.613056, 76.55),
('8003170', 'Kamp-Bornhofen', 'Kamp-Bornhofen', 'FKMP', 50.227988, 7.618251, 31.7),
('8003172', 'Kandel', 'Kandel', 'RKD', 49.07914, 8.198025, 74.05),
('8003173', 'Kanzem', 'Kanzem', 'SKAZ', 49.669359, 6.573666, 28.5),
('8003174', 'Kapellen-Wevelinghoven', 'Grevenbroich', 'KKAW', 51.129795, 6.621061, 91.95),
('8003175', 'Kapellen-Drusweiler', 'Niederhorbach', 'RKPD', 49.105621, 8.030754, 28.1),
('8003179', 'Treis-Karden', 'Treis-Karden', 'STK', 50.179836, 7.299635, 70.95),
('8003181', 'Karlsdorf', 'Karlsdorf-Neuthard', 'RKF', 49.144484, 8.547872, 28.8),
('8003182', 'Bad Karlshafen', 'Bad Karlshafen', 'HKRF', 51.64627, 9.44571, 27.1),
('8003183', 'Karlsruhe West', 'Karlsruhe', 'RKW', 49.002159, 8.362951, 52.5),
('8003184', 'Karlsruhe-Durlach', 'Karlsruhe', 'RKDU', 49.002328, 8.462822, 565.35),
('8003185', 'Karlsruhe-Hagsfeld', 'Karlsruhe - Hagsfeld', 'RKHA', 49.025938, 8.453645, 155.75),
('8003186', 'Karlsruhe-Knielingen', 'Karlsruhe', 'RKIN', 49.026695, 8.341171, 32.55),
('8003187', 'Karlsruhe-Mühlburg', 'Karlsruhe - Mühlburg', 'RKMG', 49.014557, 8.351126, 268.95),
('8003189', 'Karlstadt (Main)', 'Karlstadt (Main)', 'NKA', 49.962899, 9.768148, 69),
('8003196', 'Kassel-Harleshausen', 'Kassel', 'FKH', 51.332178, 9.45225, 114.65),
('8003197', 'Kassel-Jungfernkopf', 'Kassel', 'FKJK', 51.338918, 9.462869, 85.45),
('8003198', 'Kassel-Kirchditmold', 'Kassel', 'FKKD', 51.324561, 9.452204, 184.8),
('8003199', 'Kassel-Oberzwehren', 'Kassel', 'FKOZ', 51.276348, 9.454028, 255),
('8003200', 'Kassel-Wilhelmshöhe', 'Kassel', 'FKW', 51.313114, 9.446898, 555.65),
('8003207', 'Katharinenheerd', 'Katharinenheerd', 'AKAD', 54.334163, 8.830489, 25.7),
('8003208', 'Kating', 'Tönning/ OT Kating', 'AKTO', 54.32603, 8.872281, 23.55),
('8003209', 'Katlenburg', 'Katlenburg-Lindau', 'HKAT', 51.686158, 10.09974, 41.2),
('8003211', 'Kattenes', 'Löf', 'SKTS', 50.2545489, 7.43921936, 27.25),
('8003212', 'Kattenvenne', 'Lienen-Kattenvenne', 'EKV', 52.113273, 7.860281, 41.7),
('8003213', 'Katzenfurt', 'Ehringshausen', 'FKFT', 50.615947, 8.343189, 42.85),
('8003214', 'Katzwang', 'Nürnberg', 'NKG', 49.3552582, 11.0427242, 60.5),
('8003215', 'Katzweiler', 'Katzweiler', 'SKW', 49.500082, 7.700935, 24.15),
('8003216', 'Kaub', 'Kaub', 'FKAU', 50.0831965, 7.76875019, 55.8),
('8003218', 'Kehl', 'Kehl', 'RKL', 48.576658, 7.806556, 106.3),
('8003220', 'Kehlen', 'Meckenbeuren', 'TKEH', 47.683031, 9.548184, 33),
('8003222', 'Keitum', 'Sylt/ OT Keitum', 'AKI', 54.888814, 8.368969, 36.85),
('8003227', 'Kellmünz', 'Kellmünz', 'MKMZ', 48.120286, 10.124616, 47.9),
('8003228', 'Kelsterbach', 'Kelsterbach', 'FKCH', 50.06249, 8.529479, 104.3),
('8003229', 'Kemnath-Neustadt', 'Kemnath', 'NKNN', 49.843906, 11.862262, 23.2),
('8003230', 'Kempten (Allgäu) Ost', 'Kempten', 'MKPO', 47.731293, 10.33205, 34.85),
('8003232', 'Kennelgarten', 'Kaiserslautern', 'SKEN', 49.440998, 7.733013, 69.5),
('8003233', 'Kenzingen', 'Kenzingen', 'RKN', 48.194451, 7.764094, 55.8),
('8003235', 'Kerkerbach', 'Runkel', 'FKB', 50.401962, 8.135882, 29.5),
('8003238', 'Kersbach', 'Forchheim/ Kersbach', 'NKCH', 49.686706, 11.0608292, 40.55),
('8003241', 'Kestert', 'Kestert', 'FKES', 50.187065, 7.648978, 31.95),
('8003245', 'Kettwig Stausee', 'Essen-Kettwig', 'EKGS', 51.356608, 6.939145, 63.3),
('8003247', 'Kevelaer', 'Kevelaer', 'KKEV', 51.581008, 6.252227, 50.15),
('8003248', 'Kiebingen', 'Rottenburg', 'TKBI', 48.479369, 8.973745, 50.25),
('8003249', 'Kiefersfelden', 'Kiefersfelden', 'MKI', 47.609907, 12.190473, 28.6),
('8003252', 'Kierberg', 'Brühl', 'KKIE', 50.838197, 6.888375, 46.45),
('8003253', 'Kiel-Russee', 'Kiel', 'AKRU', 54.31004, 10.070212, 64.85),
('8003255', 'Schöneck-Kilianstädten', 'Schöneck', 'FKIL', 50.201787, 8.84042, 54.4),
('8003256', 'Kinding (Altmühltal)', 'Kinding', 'MKIG', 48.9913789, 11.3785029, 17.8),
('8003257', 'Kindsbach', 'Kindsbach', 'SKIB', 49.419371, 7.612836, 44.4),
('8003262', 'Kirch Göns', 'Butzbach', 'FKGS', 50.473373, 8.666869, 48.3),
('8003266', 'Kirchberg (Murr)', 'Kirchberg an der Murr', 'TKIM', 48.939161, 9.329056, 53.1),
('8003267', 'Kirchdorf (Deister)', 'Barsinghausen', 'HKDF', 52.289852, 9.491936, 60.6),
('8003268', 'Kirchehrenbach', 'Kirchehrenbach', 'NKIR', 49.7351453, 11.1413974, 31.45),
('8003270', 'Kirchenlamitz Ost', 'Kirchenlamitz', 'NKO', 50.165496, 11.985965, 34.25),
('8003272', 'Kirchentellinsfurt', 'Kirchentellinsfurt', 'TKI', 48.528749, 9.13948, 70.65),
('8003276', 'Kirchhammelwarden', 'Brake (Unterweser)', 'HKHW', 53.305655, 8.475233, 18.45),
('8003278', 'Kirchheim (Neckar)', 'Kirchheim am Neckar', 'TKM', 49.037646, 9.150903, 72.4),
('8003280', 'Kirchheim (Teck)', 'Kirchheim unter Teck', 'TKT', 48.644258, 9.443927, 135.45),
('8003282', 'Kirchheim (Teck)-Ötlingen', 'Kirchheim unter Teck', 'TKTO', 48.657764, 9.416291, 54.45),
('8003283', 'Kirchheim (Teck) Süd', 'Kirchheim unter Teck', 'TKTS', 48.640261, 9.451788, 60.9),
('8003284', 'Kirchheim (Unterfr)', 'Kirchheim (Unterfr)', 'TKU', 49.656749, 9.857713, 27.5),
('8003285', 'Kirchheim (Weinstr)', 'Kirchheim', 'RKH', 49.537163, 8.181452, 30.25),
('8003286', 'Kirchhorsten', 'Helpsen', 'HKHN', 52.307875, 9.119783, 25.4),
('8003287', 'Kirchhundem', 'Kirchhundem', 'EKHU', 51.086068, 8.078103, 51.7),
('8003288', 'Kirchlengern', 'Kirchlengern', 'HKLG', 52.196755, 8.643778, 70.75),
('8003290', 'Kirchseeon', 'Kirchseeon', 'MKO', 48.0709, 11.887255, 66.5),
('8003292', 'Kirchweyhe', 'Weyhe', 'HKI', 52.983765, 8.847236, 66.9),
('8003293', 'Kirchzarten', 'Kirchzarten', 'RKZ', 47.967936, 7.959132, 92.65),
('8003294', 'Kirkel', 'Kirkel', 'SKI', 49.2861818, 7.22645044, 46.8),
('8003295', 'Kirn', 'Kirn', 'SKR', 49.785769, 7.464589, 92.8),
('8003297', 'Kierspe', 'Kierspe', 'EKIE', 51.1300136, 7.61622906, 45.05),
('8003298', 'Kirnsulzbach', 'Kirn', 'SKRS', 49.762324, 7.435477, 51.3),
('8003299', 'Kissing', 'Kissing', 'MKIS', 48.300922, 10.959553, 120.6),
('8003302', 'Klais', 'Krün', 'MKLA', 47.483032, 11.238589, 37.8),
('8003303', 'Klanxbüll', 'Klanxbüll', 'AKX', 54.861997, 8.676454, 35.6),
('8003305', 'Reken-Klein Reken', 'Reken', 'EREKK', 51.7870373, 7.03519821, 32.6),
('8003309', 'Klecken', 'Rosengarten', 'AKC', 53.366207, 9.928922, 33),
('8003310', 'Köln-Stammheim', 'Köln', 'KKSH', 50.99007, 7.002095, 340.3),
('8003311', 'Hanau Klein Auheim', 'Hanau', 'FKAH', 50.100734, 8.934288, 25.8),
('8003312', 'Klein Flottbek', 'Hamburg', 'AFB', 53.558169, 9.861122, 249.9),
('8003313', 'Klein Gerau', 'Büttelborn', 'FKGE', 49.919849, 8.51674, 61.2),
('8003314', 'Kleinostheim', 'Kleinostheim', 'FKO', 50.002645, 9.072252, 58.25),
('8003315', 'Groß Umstadt-Klein Umstadt', 'Groß-Umstadt', 'FKLU', 49.894367, 8.938635, 32.7),
('8003316', 'Klein Winternheim-Ober Olm', 'Klein Winternheim', 'FKWO', 49.9397106, 8.20698559, 74.65),
('8003317', 'Kleinberghofen', 'Erdweg', 'MKHN', 48.354045, 11.275478, 37.2),
('8003318', 'Kleinblittersdorf', 'Kleinblittersdorf', 'SKB', 49.157289, 7.033459, 28.2),
('8003320', 'Köln Trimbornstrasse', 'Köln-Kalk', 'KKTR', 50.935857, 6.996734, 299.3),
('8003321', 'Kleinenbroich', 'Korschenbroich', 'KKLE', 51.195662, 6.551972, 55),
('8003323', 'Kleinensiel', 'Stadland', 'HKSI', 53.444736, 8.476006, 19.45),
('8003325', 'Kleinkems', 'Efringen-Kirchen', 'RKES', 47.686129, 7.524662, 28.7),
('8003326', 'Kleinkötz', 'Kötz', 'MKKZ', 48.411659, 10.288497, 22.2),
('8003329', 'Kleingemünden', 'Gemünden', 'NKGM', 50.062991, 9.687704, 23.65),
('8003330', 'Köln/Bonn Flughafen', 'Köln', 'KFKB', 50.878901, 7.119302, 136.2),
('8003332', 'Knittlingen-Kleinvillars', 'Ölbronn-Dürrn', 'TKNK', 48.993444, 8.744536, 34.65),
('8003336', 'Brigachtal Klengen', 'Brigachtal', 'RKLN', 48.007366, 8.465779, 34.1),
('8003338', 'Klingenbrunn', 'Spiegelau', 'NKNB', 48.944698, 13.33618, 18.6),
('8003339', 'Brigachtal Kirchdorf', 'Brigachtal', 'RMBK', 48.014343, 8.467807, 39.7),
('8003340', 'Kloster Marienthal', 'Hilgenroth', 'KKLM', 50.738647, 7.668528, 10.45),
('8003341', 'Koblenz Stadtmitte', 'Koblenz', 'KKSM', 50.357714, 7.589985, 506.45),
('8003342', 'Klosterlechfeld', 'Klosterlechfeld', 'MKLF', 48.155393, 10.83263, 48.45),
('8003344', 'Klotten', 'Klotten', 'SKT', 50.165328, 7.203262, 27),
('8003345', 'Friedrichshafen-Kluftern', 'Friedrichshafen', 'TKLU', 47.688149, 9.409515, 71.7),
('8003348', 'Knesebeck', 'Wittingen', 'HKNE', 52.677812, 10.690267, 27.15),
('8003349', 'Knöringen-Essingen', 'Knöringen', 'RKG', 49.2374887, 8.14822912, 54.55),
('8003350', 'Kobern-Gondorf', 'Kobern-Gondorf', 'SKG', 50.300718, 7.46075, 82),
('8003351', 'Koblenz-Ehrenbreitstein', 'Koblenz', 'KKOE', 50.361746, 7.610202, 137.4),
('8003352', 'Koblenz-Lützel', 'Koblenz', 'KKOL', 50.367487, 7.591607, 361.05),
('8003354', 'Koblenz-Moselweiß', 'Koblenz', 'SKOW', 50.349463, 7.560646, 60.1),
('8003355', 'Kochel', 'Kochel', 'MKCH', 47.66065, 11.370987, 24.4),
('8003356', 'Köditz', 'Köditz', 'NKI', 50.328888, 11.848109, 24),
('8003357', 'Köfering', 'Köfering', 'NKOE', 48.931716, 12.20875, 29.1),
('8003358', 'Köln Frankfurter Straße', 'Köln', 'KKFS', 50.915219, 7.051262, 254.35),
('8003360', 'Köln Geldernstr/Parkgürtel', 'Köln', 'KKP', 50.968551, 6.941413, 210.5),
('8003361', 'Köln Süd', 'Köln', 'KKS', 50.9273, 6.938059, 631.1),
('8003362', 'Köln Volkhovener Weg', 'Köln', 'KKV', 51.014251, 6.893241, 78.35),
('8003363', 'Köln West', 'Köln', 'KKW', 50.943665, 6.934389, 318.9),
('8003364', 'Köln-Buchforst', 'Köln', 'KKBH', 50.953487, 7.004327, 224.4),
('8003365', 'Köln-Chorweiler', 'Köln', 'KKC', 51.021126, 6.897824, 204.5),
('8003366', 'Köln-Chorweiler Nord', 'Köln', 'KKCN', 51.028126, 6.892772, 131.8),
('8003367', 'Köln-Dellbrück', 'Köln', 'KKDB', 50.981437, 7.070124, 130.1),
('8003368', 'Köln Messe/Deutz', 'Köln', 'KKDT', 50.940874, 6.975001, 910.7),
('8003369', 'Köln-Holweide', 'Köln', 'KKH', 50.97627, 7.041235, 122.15),
('8003370', 'Köln Airport-Businesspark', 'Köln', 'KBP', 50.910282, 7.044451, 31.65),
('8003371', 'Köln-Longerich', 'Köln', 'KKL', 50.997736, 6.901557, 162.45),
('8003372', 'Köln-Nippes', 'Köln', 'KKN', 50.958666, 6.941605, 126.65),
('8003373', 'Köln-Worringen', 'Köln', 'KKWO', 51.052378, 6.851719, 105.8),
('8003374', 'Köndringen', 'Teningen', 'RKOE', 48.137458, 7.802925, 42.95),
('8003375', 'Köln-Müngersdorf Technologiepark', 'Köln', 'KKMT', 50.948394, 6.888201, 214.35),
('8003378', 'Königsbronn', 'Königsbronn', 'TKS', 48.739518, 10.116135, 43.3),
('8003379', 'Köln Steinstraße', 'Köln', 'KSTP', 50.895558, 7.057173, 149.6),
('8003381', 'Königshofen (Baden)', 'Königshofen (Baden)', 'TKF', 49.546022, 9.724669, 57.75),
('8003382', 'Königslutter', 'Königslutter', 'HKOL', 52.257166, 10.812489, 41.2)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8003383', 'Köln-Weiden West', 'Köln-Weiden', 'KKWW', 50.9409, 6.815137, 139.2),
('8003385', 'Königsstollen', 'Herdorf', 'EKSO', 50.7764558, 7.93457508, 22.35),
('8003386', 'Königswinter', 'Königswinter', 'KKOW', 50.678638, 7.193592, 68.4),
('8003388', 'Körle', 'Körle', 'FKRL', 51.171588, 9.513137, 34.05),
('8003392', 'Köln Hansaring', 'Köln', 'KKHR', 50.949131, 6.952565, 323.9),
('8003393', 'Bad Kötzting', 'Kötzting', 'NKZ', 49.17292, 12.851892, 41.1),
('8003394', 'Kövenig', 'Kröv-Kövenig', 'SKV', 49.9812065, 7.11948797, 19.8),
('8003395', 'Kohlscheid', 'Herzogenrath', 'KKOS', 50.831728, 6.074485, 231.85),
('8003397', 'Kolbermoor', 'Kolbermoor', 'MKMR', 47.851926, 12.064147, 59.6),
('8003398', 'Kollmarsreute', 'Emmendingen', 'RKLR', 48.098271, 7.887074, 41.55),
('8003399', 'Kollnau', 'Kollnau Waldkirch', 'RKNA', 48.101151, 7.973842, 72.2),
('8003400', 'Konstanz', 'Konstanz', 'RKO', 47.658754, 9.177312, 250.5),
('8003401', 'Konstanz-Petershausen', 'Konstanz', 'RKOP', 47.674092, 9.173468, 66.95),
('8003402', 'Konz', 'Konz', 'SKZ', 49.6959785, 6.57430887, 164.7),
('8003403', 'Konz Mitte', 'Konz', 'SKU W', 49.70024, 6.573757, 135.45),
('8003404', 'Konstanz Fürstenberg', 'Konstanz', 'RKOF', 47.677479, 9.162847, 168.95),
('8003407', 'Kordel', 'Kordel', 'SKDL', 49.836367, 6.634933, 25.8),
('8003408', 'Kork', 'Kehl', 'RKOR', 48.570019, 7.874797, 48.65),
('8003409', 'Korntal', 'Korntal', 'TKO', 48.826416, 9.121168, 146.4),
('8003410', 'Kornweg (Klein Borstel)', 'Hamburg', 'AKWS', 53.632381, 10.053841, 129.6),
('8003411', 'Kornwestheim Pbf', 'Kornwestheim', 'TKH', 48.862219, 9.179964, 212.75),
('8003412', 'Korschenbroich', 'Korschenbroich', 'KKOI', 51.19565, 6.511886, 110.65),
('8003413', 'Kothmaißling', 'Cham', 'NKMG', 49.242912, 12.729367, 19.9),
('8003414', 'Meckenheim Kottenforst', 'Meckenheim', 'KKOF', 50.662412, 7.022683, 9.75),
('8003415', 'Kottenheim', 'Kottenheim', 'KKOH', 50.348974, 7.248906, 55.05),
('8003416', 'Konstanz-Wollmatingen', 'Konstanz', 'RKOW', 47.682453, 9.147331, 102.65),
('8003420', 'Kraghammer', 'Attendorn', 'EKRG', 51.109134, 7.873762, 26.6),
('8003424', 'Kredenbach', 'Kreuztal', 'EKRD', 50.963257, 8.042776, 44.65),
('8003426', 'Krefeld-Linn', 'Krefeld', 'KKRL', 51.337305, 6.629668, 94.55),
('8003427', 'Krefeld-Uerdingen', 'Krefeld', 'KKRU', 51.357278, 6.645778, 163.8),
('8003429', 'Kreimbach-Kaulbach', 'Kreimbach', 'SKRB', 49.55149, 7.631296, 22.55),
('8003430', 'Krempe', 'Krempe', 'AKM', 53.834111, 9.481757, 34.35),
('8003431', 'Kremperheide', 'Krempermoor', 'AKHD', 53.881178, 9.480377, 48.75),
('8003432', 'Kressbronn', 'Kressbronn', 'TKN', 47.594239, 9.598854, 52.55),
('8003434', 'Kreuz Konz', 'Konz', 'SKK', 49.703798, 6.576866, 114),
('8003438', 'Kreuzstraße', 'Gemeinde Valley', 'MKZ', 47.916494, 11.759014, 53.1),
('8003440', 'Euskirchen-Kreuzweingarten', 'Euskirchen', 'KKRW', 50.613054, 6.796055, 29.6),
('8003442', 'Kriftel', 'Kriftel', 'FKRI', 50.08228, 8.475448, 91.75),
('8003446', 'Kronach', 'Kronach', 'NK', 50.239612, 11.320115, 67),
('8003447', 'Kronberg (Taunus)', 'Kronberg (Taunus)', 'FKRO', 50.179919, 8.516874, 91.75),
('8003452', 'Kronweiler', 'Kronweiler', 'SKRO', 49.655588, 7.262416, 23.05),
('8003455', 'Kruft', 'Kruft', 'KKRF', 50.390541, 7.338598, 61.35),
('8003457', 'Krumbach (Schwab)', 'Krumbach', 'MKRB', 48.24759, 10.358619, 27.9),
('8003460', 'Krupunder', 'Halstenbek', 'AKRS', 53.615823, 9.867762, 126.35),
('8003461', 'Kuchen', 'Kuchen', 'TKUC', 48.640523, 9.8034, 72.7),
('8003462', 'Euskirchen-Kuchenheim', 'Euskirchen', 'KKUH', 50.655602, 6.834478, 56),
('8003469', 'Künsebeck', 'Halle/Westfalen', 'EKUE', 52.036703, 8.38432789, 46.25),
('8003470', 'Küntrop', 'Neuenrade', 'EKNT', 51.293399, 7.814796, 32.65),
('8003472', 'Küps', 'Küps', 'NKUE', 50.195886, 11.268337, 36.35),
('8003474', 'Kiel-Hassee CITTI-PARK', 'Kiel-Hassee', 'AKH', 54.310569, 10.098596, 115.55),
('8003476', 'Kulmbach', 'Kulmbach', 'NKU', 50.109822, 11.451889, 102.55),
('8003477', 'Kiel-Elmschenhagen', 'Kiel', 'AKE', 54.287142, 10.180414, 62.05),
('8003478', 'Kupfermühle', 'Tremsbüttel', 'AKUP', 53.7621838, 10.3264296, 25.8),
('8003479', 'Kronshagen', 'Kronshagen', 'AKRH', 54.331211, 10.083155, 90.55),
('8003481', 'Kusel', 'Kusel', 'SKUS', 49.538282, 7.410329, 54.7),
('8003483', 'Kutzenhausen', 'Kutzenhausen', 'MKUN', 48.334775, 10.696338, 41.4),
('8003484', 'Kyllburg', 'Kyllburg', 'SKY', 50.04193, 6.597027, 25.2),
('8003485', 'Laaber', 'Laaber', 'NLB', 49.070022, 11.884056, 37.2),
('8003487', 'Hannover-Messe / Laatzen', 'Laatzen', 'HHML', 52.316899, 9.792863, 305.05),
('8003488', 'Laberweinting', 'Laberweinting', 'MLBW', 48.796839, 12.315237, 22.35),
('8003489', 'Ladenburg', 'Ladenburg', 'RLD', 49.474242, 8.602803, 89.25),
('8003490', 'Lagerlechfeld', 'Graben', 'MLLF', 48.1829494, 10.8441967, 36.3),
('8003491', 'Ibbenbüren-Laggenbeck', 'Ibbenbüren-Laggenbeck', 'HLGG', 52.26486, 7.780962, 37.35),
('8003494', 'Lahr (Schwarzw)', 'Lahr', 'RLSW', 48.340436, 7.834734, 114.65),
('8003497', 'Lambrecht (Pfalz)', 'Lambrecht', 'RLBP', 49.373336, 8.074391, 49.8),
('8003498', 'Lambsheim', 'Lambsheim', 'RLSH', 49.511863, 8.283476, 28.5),
('8003503', 'Lampertheim', 'Lampertheim', 'FLP', 49.598215, 8.478489, 91.45),
('8003504', 'Lampertsmühle-Otterbach', 'Otterbach', 'SLAO', 49.483662, 7.729408, 47.15),
('8003506', 'Landau (Isar)', 'Landau a d Isar', 'MLDI', 48.68289, 12.695062, 36.65),
('8003507', 'Landau (Pfalz) Süd', 'Landau (Pfalz)', 'RLAD', 49.1891647, 8.1141758, 54.45),
('8003508', 'Landau (Pfalz) West', 'Landau', 'RLW', 49.195748, 8.107052, 63.25),
('8003512', 'Landsberg (Lech)', 'Landsberg', 'MLL', 48.047274, 10.871701, 79.8),
('8003515', 'Landstuhl', 'Landstuhl', 'SLD', 49.416287, 7.565931, 109.7),
('8003516', 'Landsweiler-Reden', 'Schiffweiler', 'SLWR', 49.352246, 7.119316, 47.4),
('8003518', 'Landungsbrücken', 'Hamburg', 'ALAS', 53.546132, 9.971281, 678.05),
('8003519', 'Landwehr', 'Hamburg', 'ALAN', 53.561199, 10.038021, 392.95),
('8003520', 'Lang Göns', 'Langgöns', 'FLGS', 50.497939, 8.667091, 52.5),
('8003521', 'Langdorf', 'Langdorf', 'NLG', 49.020662, 13.161392, 20.3),
('8003522', 'Langelsheim', 'Langelsheim', 'HLNG', 51.93012, 10.343173, 26.35),
('8003523', 'Langen (Hess)', 'Langen', 'FLG', 49.993612, 8.656787, 211.65),
('8003524', 'Langenargen', 'Langenargen', 'TLR', 47.599491, 9.544837, 58.15),
('8003525', 'Langenau (Württ)', 'Langenau (Württ)', 'TLL', 48.493333, 10.125988, 123.75),
('8003526', 'Langen-Flugsicherung', 'Langen (Hess)', 'FLGF', 50.0057066, 8.65856498, 58.35),
('8003528', 'Langenbach (Oberbay)', 'Langenbach', 'MLB', 48.438097, 11.852854, 27.3),
('8003529', 'Velbert-Langenberg', 'Velbert-Langenberg', 'ELBG', 51.354764, 7.122377, 86.15),
('8003533', 'Bad Schönborn Süd', 'Bad Schönborn', 'RBS', 49.200001, 8.641924, 46.8),
('8003539', 'Langenfeld (Rheinl)-Berghausen', 'Langenfeld', 'KLAB', 51.11751, 6.923684, 117.9),
('8003540', 'Langenfeld (Rheinl)', 'Langenfeld', 'KLA', 51.102677, 6.938278, 188),
('8003541', 'Langenfelde', 'Hamburg', 'ALST', 53.579692, 9.93092, 266.35),
('8003542', 'Langenhagen Pferdemarkt', 'Langenhagen', 'HLGH', 52.450993, 9.735882, 114.35),
('8003543', 'Langenhahn', 'Langenhahn', 'FLAH', 50.587535, 7.914633, 23.7),
('8003544', 'Langenhorn (Schlesw)', 'Langenhorn', 'ALG', 54.685934, 8.946413, 48.65),
('8003545', 'Langenhagen-Mitte', 'Langenhagen', 'HLGM', 52.440279, 9.725427, 215.55),
('8003548', 'Langenprozelten', 'Gemünden am Main', 'NLP', 50.061572, 9.661384, 43.15),
('8003550', 'Langenselbold', 'Langenselbold', 'FSLB', 50.162068, 9.057682, 92.3),
('8003551', 'Langenwang (Schwab)', 'Fischen', 'MLNW', 47.436588, 10.276032, 36.85),
('8003552', 'Langenzenn', 'Langenzenn', 'NLZ', 49.496943, 10.801856, 26.45),
('8003553', 'Langerwehe', 'Langerwehe', 'KLAW', 50.817909, 6.353467, 101.4),
('8003554', 'Langlau', 'Pfofeld', 'NLGU', 49.118743, 10.859352, 20.3),
('8003558', 'Langsdorf (Oberhess)', 'Lich', 'FLF', 50.494954, 8.85699, 28.45),
('8003559', 'Babenhausen Langstadt', 'Babenhausen', 'FLAS', 49.922274, 8.945733, 33.2),
('8003560', 'Langweid (Lech)', 'Langweid', 'MLAW', 48.490447, 10.847966, 35.55),
('8003562', 'Lauchringen West', 'Lauchringen', 'RLAC', 47.632775, 8.308102, 40.7),
('8003563', 'Lathen', 'Lathen', 'HLAT', 52.860749, 7.322574, 27.65),
('8003567', 'Laubendorf', 'Langenzenn', 'NLDF', 49.494365, 10.752696, 25.95),
('8003568', 'Laubenheim (Nahe)', 'Laubenheim', 'SLAU', 49.918799, 7.897215, 30),
('8003569', 'Lauchheim', 'Lauchheim', 'TLH', 48.868885, 10.236563, 38.45),
('8003571', 'Laudenbach (Bergstr)', 'Laudenbach (Bergstr)', 'RLCH', 49.612076, 8.644539, 74.05),
('8003576', 'Lauenbrück', 'Lauenbrück', 'ALUB', 53.19703, 9.56371, 32.65),
('8003577', 'Lauenburg (Elbe)', 'Lauenburg/Elbe', 'ALAU', 53.3696285, 10.5679733, 32.8),
('8003578', 'Lauenförde', 'Lauenförde', 'HLFO', 51.65847, 9.392667, 36.65),
('8003580', 'Lauf (links Pegnitz)', 'Lauf', 'NLL', 49.507097, 11.285976, 104.3),
('8003581', 'Lauf (rechts Pegnitz)', 'Lauf', 'NLR', 49.5123333, 11.2773585, 145),
('8003582', 'Laufach', 'Laufach', 'NLA', 50.01067, 9.277692, 28.4),
('8003585', 'Laufenburg (Baden)', 'Laufenburg', 'RLFG', 47.563408, 8.058312, 58.5),
('8003586', 'Laufenburg (Baden) Ost', 'Laufenburg', 'RLBO', 47.566163, 8.073691, 37.65),
('8003587', 'Lauf West', 'Lauf', 'NLLW', 49.5011288, 11.2779996, 65.65),
('8003588', 'Lauffen (Neckar)', 'Lauffen (Neckar)', 'TLN', 49.076514, 9.146136, 81.4),
('8003589', 'Lauingen', 'Lauingen', 'MLIG', 48.574566, 10.424966, 32.55),
('8003591', 'Laupheim Stadt', 'Laupheim', 'TLM', 48.233304, 9.878394, 89.25),
('8003592', 'Laupheim West', 'Laupheim', 'TLW', 48.230008, 9.847854, 65.35),
('8003593', 'Laurenburg (Lahn)', 'Gutenacker', 'FLBG', 50.329552, 7.905766, 36.45),
('8003594', 'Lautenbach (Baden)', 'Lautenbach', 'RLBA', 48.519483, 8.116067, 21.35),
('8003605', 'Riedstadt-Wolfskehlen', 'Riedstadt', 'FLW', 49.853937, 8.493098, 55.85),
('8003608', 'Legden', 'Legden', 'ELGD', 52.034933, 7.088505, 24.35),
('8003609', 'Legelshurst', 'Willstätt', 'RLT', 48.55855, 7.913549, 35.15),
('8003611', 'Lehmen', 'Lehmen', 'SLE', 50.284746, 7.45523, 29.1),
('8003612', 'Lehnheim', 'Grünberg', 'FLEH', 50.606769, 8.992094, 24),
('8003616', 'Leichlingen', 'Leichlingen', 'KLEL', 51.107521, 7.005251, 117.5),
('8003617', 'Leiferde (b Gifhorn)', 'Leiferde', 'HLFG', 52.456453, 10.427937, 40.05),
('8003622', 'Leinfelden', 'Leinfelden-Echterdingen', 'TLF', 48.696506, 9.142866, 132.75),
('8003627', 'Leipheim', 'Leipheim', 'MLEH', 48.450171, 10.215369, 63.85),
('8003628', 'Leitstade', 'Hitzacker OT Leitstade', 'ALE', 53.169143, 10.912783, 6.6),
('8003630', 'Lembeck', 'Dorsten-Lembeck', 'ELBK', 51.751244, 7.02548, 21.75),
('8003632', 'Lemförde', 'Stemshorn', 'HLMF', 52.460163, 8.36161, 33.85),
('8003635', 'Lemmie', 'Gehrden', 'HLEM', 52.285104, 9.608572, 46.6),
('8003638', 'Lendringsen', 'Menden', 'ELSN', 51.410398, 7.826617, 36.15),
('8003639', 'Lengenwang', 'Lengenwang', 'MLWG', 47.697399, 10.601214, 24.45),
('8003640', 'Lengerich (Westf)', 'Lengerich', 'ELEN', 52.175785, 7.878459, 62.55),
('8003641', 'Otzberg-Lengfeld', 'Otzberg', 'FLE', 49.839453, 8.902737, 37.9),
('8003643', 'Lenggries', 'Lenggries', 'MLG', 47.680395, 11.573539, 22.15),
('8003644', 'Lenglern', 'Bovenden-Lenglern', 'HLGL', 51.588428, 9.871195, 30.35),
('8003649', 'Lensahn', 'Lensahn', 'ALS', 54.21931, 10.890451, 28.55),
('8003652', 'Leonberg', 'Leonberg', 'TLE', 48.799646, 9.003853, 255.35),
('8003655', 'Leopoldstal', 'Horn-Bad Meinberg', 'ELEO', 51.844497, 8.971182, 24.5),
('8003656', 'Leschede', 'Emsbüren', 'HLED', 52.397644, 7.305961, 27.4),
('8003657', 'Letmathe-Dechenhöhle', 'Iserlohn', 'ELED', 51.365465, 7.644154, 82.8),
('8003658', 'Lette (Kr Coesfeld)', 'Coesfeld-Lette', 'ELET', 51.892495, 7.186998, 26.95),
('8003659', 'Letter', 'Seelze OT Letter', 'HLT', 52.393898, 9.63948, 48.45),
('8003660', 'Leubsdorf (Rhein)', 'Leubsdorf', 'KLEU', 50.547039, 7.28635, 31.25),
('8003663', 'Leuterschach', 'Marktoberdorf', 'MLSH', 47.745641, 10.581221, 18.65),
('8003664', 'Leutershausen-Wiedersbach', 'Leutershausen', 'NLWI', 49.2949, 10.4401, 27.1),
('8003665', 'Leutesdorf (Rhein)', 'Leutesdorf', 'KLET', 50.447682, 7.392067, 31.6),
('8003668', 'Leverkusen-Küppersteg', 'Leverkusen', 'KLK', 51.045822, 6.988119, 117.6),
('8003669', 'Leverkusen-Manfort', 'Leverkusen- Schlebusch', 'KLS', 51.031616, 7.015128, 229.45),
('8003671', 'Erftstadt', 'Erftstadt', 'KEST', 50.807093, 6.832955, 109.1),
('8003672', 'Leverkusen-Rheindorf', 'Leverkusen', 'KLRD', 51.064265, 6.963464, 153.8),
('8003673', 'Lich (Oberhess)', 'Lich', 'FLI', 50.514578, 8.821959, 72.25),
('8003674', 'Gießen Licher Straße', 'Gießen', 'FLST', 50.581667, 8.697242, 87.1),
('8003676', 'Lichtenthal', 'Zwiesel', 'NLH', 49.008762, 13.246466, 19.65),
('8003680', 'Limburg Süd', 'Limburg', 'FLIS', 50.382498, 8.096112, 46.5),
('8003681', 'Lieblos', 'Gründau', 'FLIE', 50.207104, 9.14402, 37.95),
('8003684', 'Limbach (b Homburg,Saar)', 'Kirkel', 'SLB', 49.312148, 7.279127, 46.8),
('8003687', 'Limburgerhof', 'Limburgerhof', 'RLI', 49.424273, 8.390747, 85.6),
('8003690', 'Lindach', 'Eberbach-Lindach', 'RLID', 49.416918, 9.00646, 34.75),
('8003692', 'Lindau-Aeschach', 'Lindau', 'MLIA', 47.55962, 9.68466, 41.75),
('8003693', 'Lindau-Reutin', 'Lindau-Reutin', 'MLIR', 47.552384, 9.703292, 139.6),
('8003696', 'Lindenholzhausen', 'Limburg', 'FLHH', 50.377565, 8.133372, 38.55),
('8003697', 'Lindern', 'Geilenkirchen', 'KLD', 50.996842, 6.207467, 84.65),
('8003698', 'Altenstadt-Lindheim', 'Altenstadt', 'FLIN', 50.291334, 8.978775, 34),
('8003699', 'Lindhorst (Schaumb-Lippe)', 'Lindhorst', 'HLH', 52.35432, 9.288867, 29.65),
('8003700', 'Lindwedel', 'Lindwedel', 'HLWL', 52.610943, 9.689022, 24.6),
('8003701', 'Lingen (Ems)', 'Lingen', 'HLIG', 52.519867, 7.321731, 81.75),
('8003702', 'Lingenfeld', 'Lingenfeld', 'RLF', 49.252584, 8.349523, 53.55),
('8003705', 'Linsburg', 'Linsburg', 'HLBU', 52.600966, 9.325638, 22.7),
('8003708', 'Linz (Rhein)', 'Linz', 'KLI', 50.569335, 7.276032, 68.7),
('8003711', 'Rotenburg an der Fulda-Lispenhausen', 'Rotenburg an der Fulda', 'FLIH', 50.990247, 9.766787, 30.55),
('8003713', 'Lissendorf', 'Lissendorf', 'KLIS', 50.318489, 6.615158, 57),
('8003715', 'Listerscheid', 'Attendorn', 'ELIS', 51.108143, 7.849495, 30.6),
('8003716', 'Kreuztal-Littfeld', 'Kreuztal', 'ELTF', 51.00719, 7.987142, 37.9),
('8003720', 'Lochham', 'Gräfelfing', 'MLCH', 48.128247, 11.43089, 180.05),
('8003721', 'Löcherberg', 'Oppenau', 'RLOE', 48.434667, 8.172248, 20.75),
('8003722', 'Lödingsen', 'Adelebsen-Lödingsen', 'HLOD', 51.589196, 9.791027, 19.1),
('8003723', 'Löf', 'Löf', 'SLF', 50.230569, 7.443512, 31.1),
('8003724', 'Löffingen', 'Löffingen', 'RLGN', 47.883434, 8.3418, 24.85),
('8003726', 'Löhnberg', 'Löhnberg', 'FLOE', 50.509347, 8.274307, 31.2),
('8003729', 'Lörrach Hbf', 'Lörrach', 'RLR', 47.614053, 7.66542, 180.2),
('8003730', 'Lörrach-Stetten', 'Lörrach', 'RLST', 47.601418, 7.659032, 160.2),
('8003731', 'Lörzenbach-Fahrenbach', 'Fürth (Odenw)', 'RLFB', 49.6388506, 8.76462758, 55.6),
('8003732', 'Lövenich', 'Köln-Lövenich', 'KLO', 50.942932, 6.83444, 203.1),
('8003733', 'Löwental', 'Friedrichshafen', 'TLOE', 47.661398, 9.499241, 75.5),
('8003734', 'Lohgarten-Roth', 'Roth', 'NLOR', 49.243567, 11.09595, 69.3),
('8003735', 'Lohhof', 'Unterschleißheim', 'MLH', 48.287937, 11.580813, 150.8),
('8003736', 'Lörrach Dammstraße', 'Lörrach', 'RLRD', 47.597713, 7.655224, 84.5),
('8003737', 'Lörrach Museum/Burghof', 'Lörrach', 'RLRS', 47.607961, 7.661196, 249.2),
('8003738', 'Lohne (Oldb)', 'Lohne', 'HLON', 52.665326, 8.229292, 38.7),
('8003739', 'Lohnweiler', 'Lohnweiler', 'SLOH', 49.6356822, 7.59971201, 21.5),
('8003740', 'Lohr Bahnhof', 'Lohr am Main', 'NLO', 50.004409, 9.580715, 63.85),
('8003743', 'Lörrach Schwarzwaldstraße', 'Lörrach Schwarzwaldstraße', 'RLRW', 47.624683, 7.672569, 93.55),
('8003748', 'Lonsee', 'Lonsee', 'TLON', 48.544967, 9.917377, 41.55),
('8003749', 'Loppenhausen', 'Breitenbrunn', 'MLOH', 48.162511, 10.390907, 13.8),
('8003751', 'Lorch (Rhein)', 'Lorch', 'FLOR', 50.0403, 7.812843, 42),
('8003752', 'Lorch (Württ)', 'Lorch (Württ)', 'TLO', 48.797906, 9.695761, 66.05),
('8003753', 'Lorchhausen', 'Lorch', 'FLON', 50.053835, 7.781403, 31.2),
('8003754', 'Lorsbach', 'Hofheim (Taunus)', 'FLB', 50.11489, 8.422853, 54),
('8003755', 'Lorsch', 'Lorsch', 'FLO', 49.659093, 8.566262, 43.8),
('8003758', 'Loßburg-Rodt', 'Loßburg', 'RLOS', 48.418057, 8.453187, 36.1),
('8003759', 'Ludwigshafen (Rhein) Mitte', 'Ludwigshafen', 'RLSM', 49.479005, 8.452152, 606.4),
('8003760', 'Loxstedt', 'Loxstedt', 'HLOX', 53.474653, 8.654301, 54.6),
('8003762', 'Ludersheim', 'Altdorf', 'NLHM', 49.392166, 11.323856, 44.55),
('8003763', 'Ludwigschorgast', 'Ludwigschorgast', 'NLS', 50.121624, 11.557252, 27.05),
('8003764', 'Ludwigshafen (Bodensee)', 'Ludwigshafen', 'RLU', 47.815651, 9.053193, 64.4),
('8003765', 'Ludwigshafen-Mundenheim', 'Ludwigshafen', 'RLUM', 49.461572, 8.421092, 121.75),
('8003766', 'Ludwigshafen-Oggersheim', 'Ludwigshafen', 'RLO', 49.493188, 8.381523, 572.05),
('8003767', 'Ludwigshafen-Rheingönheim', 'Ludwigshafen', 'RLUR', 49.447471, 8.409493, 119.45),
('8003768', 'Ludwigshöhe', 'Rückersdorf', 'NLUD', 49.499569, 11.248783, 29.4),
('8003770', 'Ludwigsstadt', 'Ludwigsstadt', 'NLUS', 50.486583, 11.382989, 21.6),
('8003771', 'Ludwigsthal', 'Lindberg', 'NLT', 49.059599, 13.237815, 24.35),
('8003772', 'Lübbecke (Westf)', 'Lübbecke', 'HLBB', 52.306341, 8.605732, 43.7),
('8003773', 'Lübberstedt', 'Lübberstedt', 'HLBR', 53.343358, 8.785104, 25.2),
('8003774', 'Lübeck-St.Jürgen', 'Lübeck', 'ALSJ', 53.842321, 10.702942, 76.3),
('8003776', 'Lübeck-Kücknitz', 'Lübeck', 'ALKN', 53.924952, 10.81889, 69.7),
('8003777', 'Lübeck-Travemünde Hafen', 'Lübeck', 'ALTH', 53.958759, 10.865587, 124.05),
('8003778', 'Lübeck-Travemünde Strand', 'Lübeck', 'ALTS', 53.964795, 10.875604, 57.35),
('8003780', 'Höxter-Lüchtringen', 'Höxter', 'HLN', 51.790928, 9.427208, 26.8),
('8003781', 'Lübeck Flughafen', 'Lübeck', 'ALB', 53.8044652, 10.6973523, 44.4),
('8003782', 'Lüdenscheid', 'Lüdenscheid', 'ELS', 51.220352, 7.628717, 160.7),
('8003783', 'Lüdinghausen', 'Lüdinghausen', 'ELDH', 51.762386, 7.431312, 35.6),
('8003784', 'Lügde', 'Lügde', 'HLUE', 51.959294, 9.25083, 86.75),
('8003785', 'Lübeck Hochschulstadtteil', 'Lübeck', 'ALHS', 53.830983, 10.688902, 80.55),
('8003786', 'Lübeck-Dänischburg IKEA', 'Lübeck', 'ALD', 53.911202, 10.735581, 53.4),
('8003788', 'Lünern', 'Unna (Lünern)', 'ELRN', 51.54337, 7.760771, 48.4),
('8003790', 'Lütter', 'Eichenzell-Lütter', 'FLUE', 50.4809, 9.765536, 21),
('8003791', 'Lützel', 'Hilchenbach', 'ELUZ', 50.967045, 8.174364, 23.8),
('8003792', 'Weinheim-Lützelsachsen', 'Weinheim', 'RLUE', 49.527385, 8.649501, 72),
('8003794', 'Luhe', 'Luhe', 'NLU', 49.57992, 12.139463, 32.4),
('8003795', 'Luhe-Wildenau', 'Luhe-Wildenau', 'NLW', 49.598731, 12.126909, 31.5),
('8003796', 'Luisenthal (Saar)', 'Völklingen', 'SLU', 49.249595, 6.904214, 66.3),
('8003798', 'Lunden', 'Lunden', 'ALU', 54.331231, 9.030746, 34.45),
('8003799', 'Lunestedt', 'Lunestedt', 'HLUN', 53.439084, 8.735085, 32.1),
('8003800', 'Lutten', 'Goldenstedt-Lutten', 'HLTT', 52.768181, 8.343977, 27.45),
('8003804', 'Lutum', 'Billerbeck-Lutum', 'ELUT', 51.9823494, 7.22643971, 22.8),
('8003807', 'Magstadt', 'Magstadt', 'TMAG', 48.736106, 8.965454, 44.95),
('8003808', 'Maichingen', 'Sindelfingen', 'TMAI', 48.722331, 8.969921, 88.5),
('8003809', 'Maikammer-Kirrweiler', 'Kirrweiler', 'RMKI', 49.30558, 8.147177, 52.05),
('8003810', 'Mainaschaff', 'Mainaschaff', 'FMAS', 49.982405, 9.085739, 91.05),
('8003813', 'Mainleus', 'Mainleus', 'NML', 50.099812, 11.379525, 33.2),
('8003814', 'Mainroth', 'Burgkunstadt', 'NMRH', 50.120661, 11.319285, 20.7),
('8003815', 'Mainz Nord', 'Mainz', 'FMN', 50.020066, 8.246852, 60.4),
('8003816', 'Mainz Römisches Theater', 'Mainz', 'FMS', 49.993465, 8.277565, 355.6),
('8003817', 'Mainz-Gonsenheim', 'Mainz', 'FMGO', 49.997756, 8.214478, 57.7),
('8003818', 'Mainz-Gustavsburg', 'Ginsheim-Gustavsburg', 'FMG', 49.994319, 8.314197, 135.1),
('8003819', 'Mainz-Laubenheim', 'Mainz', 'FML', 49.961233, 8.314183, 101.5),
('8003820', 'Mainz-Marienborn', 'Mainz-Marienborn', 'FMMB', 49.960165, 8.22290182, 111.35),
('8003821', 'Mainz-Mombach', 'Mainz', 'FMM', 50.022775, 8.22937, 144.9),
('8003824', 'Maisach', 'Maisach', 'MMA', 48.214147, 11.256393, 136.45),
('8003828', 'Malching (Oberbay)', 'Maisach', 'MMAG', 48.21545, 11.219064, 54),
('8003829', 'Bad Malente-Gremsmühlen', 'Bad Malente-Gremsmühlen', 'AMAG', 54.167014, 10.55151, 60.2),
('8003830', 'Mallersdorf', 'Mallersdorf-Pfaffenberg', 'MMD', 48.768098, 12.256898, 23.2),
('8003831', 'Malmsheim', 'Renningen', 'TMAL', 48.771755, 8.904505, 72.8),
('8003832', 'Malsch', 'Malsch', 'RMS', 48.889506, 8.323585, 65.6),
('8003833', 'Malsch Süd', 'Malsch', 'RMSU', 48.887591, 8.316234, 36.15),
('8003834', 'Maichingen Nord', 'Sindelfingen', 'TMIN', 48.72736, 8.979257, 70),
('8003839', 'Manndorf', 'Reckendorf', 'NMDF', 50.038395, 10.834224, 19.8),
('8003841', 'Mannheim ARENA / Maimarkt', 'Mannheim', 'RMR A', 49.459786, 8.516358, 189.45),
('8003842', 'Mannheim-Friedrichsfeld Süd', 'Mannheim', 'RMFS', 49.438144, 8.572382, 98.7),
('8003843', 'Mannheim-Käfertal', 'Mannheim', 'RMKL', 49.501558, 8.503772, 242),
('8003844', 'Mannheim-Neckarau', 'Mannheim', 'RMN', 49.455545, 8.494792, 379.55),
('8003845', 'Mannheim-Rheinau', 'Mannheim', 'RMA', 49.424091, 8.534944, 161.35),
('8003847', 'Mannheim-Seckenheim', 'Mannheim', 'RMSE', 49.450962, 8.538107, 151.85),
('8003848', 'Mannheim-Waldhof', 'Mannheim', 'RMW', 49.525661, 8.482603, 221.2),
('8003850', 'Friedrichshafen Manzell', 'Friedrichshafen', 'TMAN', 47.66432, 9.429156, 86.6),
('8003853', 'Marbach (Neckar)', 'Marbach am Neckar', 'TMB', 48.943685, 9.264452, 116.05),
('8003854', 'Marbach West Villingen-Schwenningen', 'Villingen-Schwenningen', 'RMBW', 48.031286, 8.469154, 34.5),
('8003855', 'Marbeck-Heiden', 'Borken-Marbeck Heiden', 'EMHD', 51.809404, 6.906067, 36.65),
('8003856', 'Marburg Süd', 'Marburg', 'FMBS', 50.794467, 8.762431, 161.3),
('8003857', 'Marbach Ost Villingen-Schwenningen', 'Villingen-Schwenningen', 'RMBO', 48.033683, 8.475884, 32.8),
('8003859', 'Maria Rain', 'Oy-Mittelberg', 'MMRN', 47.632552, 10.480275, 23),
('8003860', 'Reken-Maria Veen', 'Reken-Maria Veen', 'EMV', 51.839266, 7.098167, 31.7),
('8003866', 'Marienhafe', 'Marienhafe', 'HMAR', 53.5192358, 7.27436006, 33.65),
('8003871', 'Markdorf (Baden)', 'Markdorf', 'RMAD', 47.716816, 9.38864, 100.8),
('8003872', 'Markelfingen', 'Radolfzell', 'RMAR', 47.739364, 9.002772, 52),
('8003876', 'Markt Bibart', 'Markt Bibart', 'NMB', 49.646089, 10.425466, 33.65),
('8003877', 'Marktoberdorf Schule', 'Marktoberdorf', 'MMOS', 47.774099, 10.609997, 20.1),
('8003878', 'Markt Erlbach', 'Markt Erlbach', 'NMER', 49.492675, 10.658449, 13.95),
('8003879', 'Markt Schwaben', 'Markt Schwaben', 'MSB', 48.193606, 11.862093, 100.3),
('8003881', 'Marktbreit', 'Marktbreit', 'NMT', 49.663804, 10.146092, 44.35),
('8003884', 'Marktleuthen', 'Marktleuthen', 'NMH', 50.130803, 12.01317, 27.3),
('8003885', 'Marktoberdorf', 'Marktoberdorf', 'MMO', 47.779215, 10.61423, 37.6),
('8003887', 'Marktschorgast', 'Marktschorgast', 'NMSG', 50.090794, 11.65353, 22.8),
('8003888', 'Marl Mitte', 'Marl-Mitte', 'EMAM', 51.653837, 7.099575, 141.1),
('8003890', 'Marl-Hamm', 'Marl-Hamm', 'EMHM', 51.682972, 7.131422, 35.7),
('8003891', 'Marl-Sinsen', 'Marl-Sinsen', 'EMSI', 51.667748, 7.173482, 55.85),
('8003896', 'Marsberg', 'Marsberg', 'EMAR', 51.462889, 8.854904, 38.2),
('8003897', 'Marstetten-Aitrach', 'Marstetten-Aitrach', 'TMAR', 47.943939, 10.080166, 26.15),
('8003898', 'Martinlamitz', 'Schwarzenbach (Saale)', 'NMLZ', 50.215527, 11.950515, 26),
('8003899', 'Martinstein', 'Martinstein', 'SMSO', 49.803978, 7.536625, 33.25),
('8003901', 'Martinszell (Allgäu)', 'Waltenhofen', 'MMSZ', 47.6294068, 10.2738851, 36.2),
('8003903', 'Marxgrün', 'Naila', 'NMX', 50.354978, 11.686568, 27.25),
('8003905', 'Marzling', 'Marzling', 'MMZG', 48.410401, 11.800108, 26.2),
('8003906', 'Maschen', 'Seevetal', 'AMA', 53.403815, 10.065662, 31.2),
('8003909', 'Massen', 'Unna', 'EMAN', 51.541776, 7.643711, 65.4),
('8003911', 'Maximiliansau im Rüsten', 'Wörth', 'RMAI', 49.03488, 8.279421, 0),
('8003913', 'Maubach', 'Backnang', 'TMAU', 48.926132, 9.41999, 81.1),
('8003915', 'Mauer (b Heidelberg)', 'Mauer', 'RMAU', 49.335802, 8.795545, 58.8),
('8003916', 'Dortmund-Körne West', 'Dortmund', 'EDWK', 51.509939, 7.502409, 66),
('8003920', 'Maulburg', 'Maulburg', 'RMLG', 47.644374, 7.780662, 52.2),
('8003921', 'Mausheim', 'Beratzhausen', 'NMSM', 49.1201468, 11.7681384, 36.5),
('8003922', 'Maxhütte-Haidhof', 'Maxhütte-Haidhof', 'NMXH', 49.198019, 12.107818, 58.2),
('8003924', 'Mayen West', 'Mayen', 'KMYW', 50.328373, 7.213894, 80.2),
('8003925', 'Unna-West', 'Unna', 'EUNW', 51.53898, 7.676431, 56.05),
('8003926', 'Mayschoß', 'Mayschoß', 'KMAY', 50.517233, 7.020463, 46.2),
('8003927', 'Mechernich', 'Mechernich', 'KMCH', 50.591367, 6.642296, 79.65),
('8003929', 'Meckelfeld', 'Seevetal', 'AMD', 53.42438, 10.029711, 69.45),
('8003930', 'Meckenbeuren', 'Meckenbeuren', 'TMK', 47.69976, 9.558393, 93.7),
('8003931', 'Meckenheim', 'Meckenheim', 'KMCK', 50.627446, 7.014757, 102.5),
('8003932', 'Meckesheim', 'Meckesheim', 'RMK', 49.320658, 8.812836, 82.5),
('8003934', 'Münster-Mecklenbeck', 'Münster', 'EMEK', 51.924006, 7.579568, 110.95),
('8003936', 'Dortmund-Wickede West', 'Dortmund', 'EDWW', 51.529455, 7.607215, 188),
('8003937', 'Meckenheim Industriepark', 'Meckenheim', 'KMCP', 50.6436506, 7.02718377, 77),
('8003938', 'Meeder', 'Meeder', 'NMEE', 50.315656, 10.906842, 19.8),
('8003939', 'Lennestadt-Meggen', 'Lennestadt', 'EMEG', 51.122453, 8.065778, 43),
('8003943', 'Mehrhoog', 'Hamminkeln', 'EMHO', 51.738965, 6.51825, 34.8),
('8003946', 'Dortmund-West', 'Dortmund', 'EDW', 51.509652, 7.438938, 69.55),
('8003947', 'Meine', 'Meine', 'HMEI', 52.381353, 10.535812, 37.8),
('8003949', 'Meinersen', 'Meinersen', 'HMRS', 52.449188, 10.321114, 34.35),
('8003950', 'Meinerzhagen', 'Meinerzhagen', 'EMZH', 51.108144, 7.634116, 40.3),
('8003952', 'Meitingen', 'Meitingen', 'MMEI', 48.545997, 10.84805, 76.3),
('8003953', 'Melbach', 'Wölfersheim', 'FMLB', 50.379148, 8.811423, 36.8),
('8003954', 'Meldorf', 'Meldorf', 'AMF', 54.087771, 9.080085, 48.95),
('8003956', 'Melle', 'Melle', 'HMEL', 52.209257, 8.343221, 53.9),
('8003957', 'Mellendorf', 'Wedemark', 'HMDF', 52.548199, 9.744501, 86.7),
('8003959', 'Mellrichstadt Bahnhof', 'Mellrichstadt', 'NME', 50.424782, 10.307039, 34.45),
('8003960', 'Melsdorf', 'Melsdorf', 'AME', 54.312754, 10.03083, 35.6),
('8003961', 'Melsungen', 'Melsungen', 'FMLS', 51.126002, 9.546079, 102.4),
('8003965', 'Menden (Sauerland) Süd', 'Menden', 'EMEU', 51.428333, 7.807804, 21.25),
('8003966', 'Menden (Rheinl)', 'St. Augustin', 'KMD', 50.779917, 7.149549, 96.55),
('8003967', 'Menden (Sauerland)', 'Menden', 'EMED', 51.435271, 7.792084, 125.55),
('8003969', 'Mengen', 'Mengen', 'TMG', 48.053701, 9.336547, 57.3),
('8003971', 'Melsungen-Bartenwetzerbrücke', 'Melsungen', 'FMBB', 51.132177, 9.548839, 60.75),
('8003978', 'Meppen', 'Meppen', 'HMEP', 52.696021, 7.298015, 89.95),
('8003979', 'Merching', 'Merching', 'MMEG', 48.245769, 10.979397, 30.95),
('8003980', 'Merchweiler', 'Merchweiler', 'SMER', 49.356029, 7.065547, 31.8),
('8003982', 'Mering', 'Mering', 'MMR', 48.262698, 10.988291, 125.55),
('8003986', 'Mersch (Westf)', 'Drensteinfurt-Mersch', 'EMES', 51.762112, 7.737412, 64.35),
('8003987', 'Merten (Sieg)', 'Eitorf', 'KMES', 50.77048, 7.385657, 40.65),
('8003988', 'Mertesheim', 'Mertesheim', 'RME', 49.569195, 8.133923, 26),
('8003989', 'Mertingen Bahnhof', 'Mertingen', 'MMTG', 48.6609712, 10.8247519, 59.65),
('8003990', 'Merzenich', 'Düren', 'KMEZ', 50.840032, 6.518051, 69.5),
('8003991', 'Merzig Stadtmitte', 'Merzig', 'SMZM', 49.443478, 6.635226, 26.4),
('8003992', 'Merzig (Saar)', 'Merzig (Saar)', 'SMZG', 49.436419, 6.634192, 57.6),
('8003993', 'Meschede', 'Meschede', 'EMSD', 51.349603, 8.279053, 101.3),
('8003996', 'Messel', 'Messel', 'FMES', 49.921718, 8.745969, 55.95),
('8003998', 'Messinghausen', 'Brilon', 'EMSN', 51.393192, 8.679775, 10.2),
('8004000', 'Rheine-Mesum', 'Rheine-Mesum', 'HMSU', 52.223134, 7.485613, 72.55),
('8004001', 'Metelen Land', 'Metelen', 'EMTE', 52.162494, 7.254173, 34.65),
('8004003', 'Mettenheim', 'Mettenheim', 'FMET', 49.739906, 8.334166, 33.75),
('8004004', 'Mettlach', 'Mettlach', 'SMT', 49.495476, 6.598315, 48),
('8004008', 'Mering-St Afra', 'Mering', 'MSAF', 48.274282, 10.971202, 122.5),
('8004009', 'Metzingen', 'Metzingen', 'TME', 48.539725, 9.290156, 131.5),
('8004011', 'Michelau (Oberfr)', 'Michelau (Oberfr)', 'NMI', 50.15498, 11.116245, 34.2),
('8004013', 'Michelaubrück', 'Gräfendorf', 'NMIK', 50.116712, 9.767679, 17.55),
('8004017', 'Michelstadt', 'Michelstadt', 'FMI', 49.684858, 9.001453, 72.45),
('8004019', 'Miesbach', 'Miesbach', 'MMIB', 47.7908288, 11.8308163, 41.1),
('8004020', 'Miesenheim', 'Miesenheim Andernach', 'KMIE', 50.404043, 7.407598, 67.55),
('8004023', 'Millingen', 'Rheinberg', 'KMIL', 51.560154, 6.556373, 30.55),
('8004024', 'Millingen (Kr Rees)', 'Rees', 'EMIL', 51.809457, 6.400012, 35.1),
('8004026', 'Miltach', 'Miltach', 'NMLT', 49.163962, 12.7683, 22.2),
('8004028', 'Mimberg', 'Burgthann', 'NMIM', 49.3528682, 11.2740541, 43.5),
('8004029', 'Salem', 'Salem', 'RSLM', 47.7577946, 9.29726601, 103.25),
('8004030', 'Mindelaltheim', 'Dürrlauingen', 'MMAH', 48.455978, 10.407905, 27),
('8004032', 'Bad Schönborn Kronau', 'Bad Schönborn', 'RBSK', 49.219345, 8.646821, 83.55),
('8004037', 'Mittel Gründau', 'Gründau', 'FMGD', 50.230798, 9.119818, 38.2),
('8004040', 'Mittelsinn', 'Mittelsinn', 'NMSN', 50.191195, 9.623423, 21.55),
('8004043', 'Mittenwald', 'Mittenwald', 'MMW', 47.44003, 11.265705, 25.4),
('8004048', 'Mittlerer Landweg', 'Hamburg', 'AML', 53.498172, 10.131122, 179.75),
('8004049', 'Mochenwangen', 'Wolpertswende', 'TMO', 47.872571, 9.637901, 28.7),
('8004050', 'Möckmühl', 'Möckmühl', 'TML', 49.321107, 9.357979, 60.1),
('8004053', 'Mögglingen (b Gmünd)', 'Mögglingen (b Gmünd)', 'TMOE', 48.825289, 9.960316, 52.6),
('8004057', 'Mölln (Lauenburg)', 'Mölln', 'AMLN', 53.624414, 10.683209, 173.65),
('8004060', 'Espenau-Mönchehof', 'Espenau-Mönchehof', 'FMHF', 51.390674, 9.455955, 49.45),
('8004061', 'Mönchengladbach-Genhausen', 'Mönchengladbach', 'KMGE', 51.148081, 6.32904, 22.65),
('8004063', 'Mönchengladbach-Rheindahlen', 'Mönchengladbach', 'KMR', 51.150712, 6.357894, 46.5),
('8004064', 'Mönchröden', 'Rödental', 'NMOE', 50.302227, 11.057613, 28.3),
('8004065', 'Mörfelden', 'Mörfelden - Walldorf', 'FMF', 49.979, 8.565384, 109.75),
('8004066', 'Mörlenbach', 'Mörlenbach', 'RMOE', 49.597299, 8.730987, 51.85),
('8004067', 'Möhringen Rathaus', 'Tuttlingen', 'TMHR', 47.957237, 8.763373, 32.4),
('8004068', 'Möhringen Bahnhof', 'Tuttlingen', 'TMHB', 47.958151, 8.770796, 31.25),
('8004070', 'Mössingen', 'Mössingen', 'TMS', 48.404309, 9.04653, 95.95),
('8004071', 'Möttingen', 'Möttingen', 'MMTN', 48.806806, 10.597832, 24.6),
('8004077', 'Monbach-Neuhausen', 'Neuhausen', 'TMON', 48.799166, 8.728328, 34.2),
('8004078', 'Monreal', 'Monreal', 'SML', 50.296357, 7.153055, 27.75),
('8004080', 'Monzingen', 'Monzingen', 'SMON', 49.793466, 7.588673, 35.25),
('8004084', 'Moosburg', 'Moosburg', 'MMB', 48.47033, 11.930382, 95.7),
('8004090', 'Morlesau', 'Hammelburg', 'NMOU', 50.117146, 9.799066, 17.4),
('8004093', 'Morsum (Sylt)', 'Sylt/ OT Morsum', 'AMM', 54.872142, 8.432464, 32.1),
('8004094', 'Mosbach (Baden)', 'Mosbach (Baden)', 'RMO', 49.35256, 9.143655, 169.35),
('8004095', 'Mosbach West', 'Mosbach', 'RMOW', 49.34677, 9.134042, 105.3),
('8004096', 'Moselkern', 'Moselkern', 'SMK', 50.195483, 7.371357, 27.25),
('8004099', 'Mudersbach', 'Mudersbach', 'EMUD', 50.827476, 7.951651, 40.2)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8004100', 'Mücke (Hessen)', 'Mücke', 'FMCK', 50.6171, 9.029035, 35.1),
('8004101', 'Müden (Mosel)', 'Müden', 'SMD', 50.18486, 7.339393, 27),
('8004103', 'Mühlacker Rößlesweg', 'Mühlacker', 'TMRO', 48.95634, 8.860143, 87.05),
('8004104', 'Mühlen (b Horb)', 'Horb am Neckar', 'TMUE', 48.449941, 8.726802, 27),
('8004105', 'Mühlen (Oldb)', 'Mühlen (Oldb)', 'HMLN', 52.619692, 8.208512, 24.8),
('8004107', 'Mühlhausen (b Engen)', 'Mühlhausen-Ehingen', 'RMH', 47.813658, 8.804391, 51.3),
('8004111', 'Mühlheim (b Tuttlingen)', 'Mühlheim', 'TMUL', 48.0292122, 8.88564348, 53),
('8004112', 'Mühlheim (Main)', 'Mühlheim (Main)', 'FMH', 50.119277, 8.837646, 98.4),
('8004115', 'Mühlstetten', 'Röttenbach', 'NMST', 49.151491, 11.00796, 28.95),
('8004122', 'Mülheim (Ruhr) West', 'Mülheim an der Ruhr', 'EMRW', 51.439654, 6.871404, 134.25),
('8004124', 'Müllheim (Baden)', 'Müllheim', 'RML', 47.809743, 7.599332, 87.5),
('8004125', 'Höchst Mümling-Grumbach', 'Höchst-Odenwald', 'FMGR', 49.771669, 8.985638, 25.75),
('8004126', 'Münchberg', 'Münchberg', 'NMBG', 50.189043, 11.790667, 54.4),
('8004127', 'Münchehof (Harz)', 'Seesen-Münchehof', 'HMHZ', 51.848306, 10.188654, 22.2),
('8004128', 'München Donnersbergerbrücke', 'München', 'MMDN', 48.142623, 11.536537, 848.6),
('8004129', 'München-Hackerbrücke', 'München', 'MHAB', 48.141969, 11.548572, 629.55),
('8004130', 'München Harras', 'München', 'MHAR', 48.117747, 11.536311, 803.95),
('8004131', 'München Isartor', 'München', 'MIT', 48.134202, 11.583234, 573.55),
('8004132', 'München Karlsplatz', 'München', 'MKA', 48.139452, 11.565619, 961.95),
('8004133', 'München Leienfelsstraße', 'München', 'MLEF', 48.154538, 11.428524, 59.4),
('8004134', 'München Leuchtenbergring', 'München', 'MLEU', 48.13425, 11.615986, 475.45),
('8004135', 'München Marienplatz', 'München', 'MMP', 48.137048, 11.575386, 991.85),
('8004136', 'München Rosenheimer Platz', 'München', 'MRP', 48.129168, 11.593049, 604.2),
('8004137', 'München Siemenswerke', 'München', 'MSW', 48.094503, 11.532799, 421.3),
('8004138', 'München St Martin Straße', 'München', 'MMAR', 48.118543, 11.595785, 186.2),
('8004139', 'München-Untermenzing', 'München', 'MAUG', 48.177673, 11.472792, 201.35),
('8004140', 'München-Allach', 'München', 'MMAL', 48.189932, 11.468036, 165.35),
('8004141', 'München-Aubing', 'München', 'MMAU', 48.155968, 11.413309, 189.1),
('8004142', 'München-Berg am Laim', 'München', 'MBAL', 48.134001, 11.633295, 431.4),
('8004143', 'München-Daglfing', 'München', 'MDFG', 48.149622, 11.64933, 116),
('8004144', 'München-Englschalking', 'München', 'MEGS', 48.156915, 11.648335, 272.1),
('8004145', 'München-Fasanerie', 'München', 'MFAS', 48.197811, 11.525924, 120.1),
('8004146', 'München-Fasangarten', 'München', 'MFG', 48.092746, 11.606009, 149.65),
('8004147', 'München-Feldmoching', 'München', 'MFE', 48.213813, 11.541318, 313.2),
('8004148', 'München-Giesing', 'München', 'MGI', 48.110803, 11.596346, 534.85),
('8004149', 'München-Johanneskirchen', 'München', 'MJK', 48.167638, 11.646058, 198.55),
('8004150', 'München-Karlsfeld', 'München', 'MKF', 48.211179, 11.459568, 126.55),
('8004151', 'München-Laim Pbf', 'München', 'ML', 48.144371, 11.503669, 627.05),
('8004152', 'München-Langwied', 'München', 'MLW', 48.163112, 11.432508, 102.5),
('8004153', 'München-Lochhausen', 'München', 'MLO', 48.176505, 11.407895, 169.45),
('8004154', 'München-Mittersendling', 'München', 'MMT', 48.107824, 11.536354, 172.7),
('8004155', 'München-Moosach', 'München', 'MMCH', 48.180258, 11.506237, 320.55),
('8004156', 'München-Neuaubing', 'München', 'MNA', 48.141706, 11.422197, 113.35),
('8004157', 'München-Obermenzing', 'München', 'MOZ', 48.164223, 11.478117, 208.4),
('8004158', 'München-Pasing', 'München', 'MP', 48.149852, 11.461872, 917.15),
('8004159', 'München-Perlach', 'München', 'MPER', 48.093426, 11.631208, 80.2),
('8004160', 'München-Riem Pbf', 'München', 'MRI', 48.143983, 11.678049, 167.3),
('8004161', 'München-Solln', 'München', 'MSN', 48.079921, 11.526954, 216.05),
('8004162', 'München-Trudering', 'München', 'MTR', 48.126066, 11.663375, 437.95),
('8004163', 'München-Westkreuz', 'München', 'MWKR', 48.149026, 11.44394, 205.3),
('8004165', 'Münchsmünster', 'Münchsmünster', 'MMST', 48.758342, 11.687409, 32.6),
('8004166', 'Münchweiler (Rodalb)', 'Münchweiler', 'SMR', 49.221355, 7.700417, 31.9),
('8004167', 'Flughafen München Besucherpark', 'Freising', 'MFHB', 48.352095, 11.764185, 151.7),
('8004168', 'Flughafen München', 'Oberding', 'MFHM', 48.353728, 11.78597, 201.25),
('8004169', 'Münnerstadt', 'Münnerstadt', 'NMUE', 50.250078, 10.188634, 32.85),
('8004171', 'Münster (b Dieburg)', 'Münster', 'FMTR', 49.923678, 8.853885, 54.05),
('8004172', 'Münster-Sarmsheim', 'Münster', 'SMSA', 49.947388, 7.898033, 45.4),
('8004173', 'Münster Zentrum Nord', 'Münster-Zentrum Nord', 'ENHF', 51.98432, 7.63847, 103),
('8004174', 'Mürlenbach', 'Mürlenbach', 'SMLB', 50.148782, 6.601548, 24),
('8004177', 'Müssen', 'Müssen', 'AMUE', 53.499464, 10.561128, 31.1),
('8004178', 'Muggensturm', 'Muggensturm', 'RMU', 48.876805, 8.274293, 40.2),
('8004179', 'München-Hirschgarten', 'München', 'MMHG', 48.14354, 11.519245, 492.25),
('8004181', 'München-Freiham', 'München', 'MFH', 48.14, 11.410112, 194.95),
('8004182', 'Munderkingen', 'Munderkingen', 'TMU', 48.237872, 9.645671, 46.4),
('8004183', 'Munster (Örtze)', 'Munster', 'HMS', 52.993312, 10.096487, 18.55),
('8004184', 'Murg (Baden)', 'Murg', 'RMRG', 47.553452, 8.018725, 36.4),
('8004185', 'Murnau', 'Murnau', 'MMU', 47.682266, 11.192628, 58.15),
('8004186', 'Murnau Ort', 'Murnau', 'MUO', 47.678834, 11.19566, 42.9),
('8004188', 'Murrhardt', 'Murrhardt', 'TMT', 48.982757, 9.57777, 67.4),
('8004189', 'Mußbach', 'Neustadt', 'RMCH', 49.37196, 8.168529, 42.75),
('8004190', 'Münster-Roxel', 'Münster', 'EMSR', 51.946411, 7.526126, 74.85),
('8004191', 'Nabburg', 'Nabburg', 'NNAB', 49.447167, 12.180701, 32.95),
('8004192', 'Muggensturm-Badesee', 'Muggensturm', 'RMU B', 48.879996, 8.286613, 36.45),
('8004193', 'Nackenheim', 'Nackenheim', 'FNAC', 49.919106, 8.341885, 44.55),
('8004195', 'Nagold-Steinberg', 'Nagold', 'TNAS', 48.542015, 8.732643, 87.35),
('8004196', 'Nagold', 'Nagold', 'TNA', 48.555644, 8.727774, 40.8),
('8004198', 'Naila', 'Naila', 'NNIL', 50.329636, 11.7122, 29),
('8004199', 'Namborn', 'Namborn', 'SNAB', 49.523922, 7.146277, 27.6),
('8004200', 'Namedy', 'Andernach', 'KNAM', 50.457146, 7.361768, 26.4),
('8004201', 'Nagold Stadtmitte', 'Nagold', 'TNA M', 48.551275, 8.728502, 152.3),
('8004202', 'Nagold-Iselshausen', 'Nagold', 'TNAI', 48.53154, 8.72589, 53.7),
('8004204', 'Mammendorf', 'Mammendorf', 'MMAM', 48.216826, 11.174618, 110.65),
('8004206', 'Nassau (Lahn)', 'Nassau', 'FNAS', 50.31148, 7.800691, 49.8),
('8004207', 'Nassenbeuren', 'Mindelheim', 'MNBN', 48.078066, 10.503797, 15.75),
('8004208', 'Natrup-Hagen', 'Hagen a.Tw.', 'HNAH', 52.209849, 7.910752, 41.9),
('8004210', 'Nauheim (b Groß Gerau)', 'Nauheim', 'FNU', 49.942137, 8.449929, 60.9),
('8004215', 'Neckarburken', 'Elztal-Neckarburken', 'RNB', 49.378383, 9.163721, 20.4),
('8004216', 'Neckargerach', 'Neckargerach', 'RNA', 49.397906, 9.074704, 37.85),
('8004217', 'Neckargemünd Altstadt', 'Neckargemünd', 'RNMA', 49.392391, 8.802954, 86.3),
('8004218', 'Neckarhausen bei Neckarsteinach', 'Neckarsteinach', 'RNH', 49.416954, 8.879703, 33.3),
('8004219', 'Neckarsteinach', 'Neckarsteinach', 'RNT', 49.404909, 8.841429, 44.35),
('8004220', 'Neckarsulm', 'Neckarsulm', 'TN', 49.188973, 9.220068, 307.15),
('8004222', 'Neckarzimmern', 'Neckarzimmern', 'RNEZ', 49.316563, 9.137577, 32.85),
('8004223', 'Neef', 'Neef', 'SNF', 50.091053, 7.139418, 24.25),
('8004227', 'Neetzendorf', 'Boitze', 'ANEZ', 53.163784, 10.760576, 7.5),
('8004228', 'Arnsberg-Neheim-Hüsten', 'Arnsberg', 'ENHH', 51.438003, 7.970066, 90.85),
('8004229', 'Nehren', 'Nehren', 'TNEH', 48.423954, 9.06688, 35.85),
('8004230', 'Dortmund-Dorstfeld Süd', 'Dortmund', 'EDDS', 51.500632, 7.420017, 137.45),
('8004232', 'Neckarsulm Mitte', 'Neckarsulm', 'TN  M', 49.19341, 9.222943, 179.65),
('8004233', 'Nellmersbach', 'Leutenbach', 'TNL', 48.903368, 9.415401, 75.6),
('8004235', 'Nendingen (b Tuttlingen)', 'Tuttlingen', 'TNED', 48.009577, 8.854048, 19.55),
('8004236', 'Nennig', 'Perl-Nennig', 'SNE', 49.538738, 6.375851, 22.2),
('8004238', 'Neckarsulm Nord', 'Neckarsulm', 'TNSN', 49.202096, 9.228679, 62.3),
('8004239', 'Nersingen', 'Nersingen', 'MNSG', 48.430141, 10.118003, 73.45),
('8004240', 'Nesselwang', 'Nesselwang', 'MNEW', 47.623944, 10.504419, 24),
('8004241', 'Nettelnburg', 'Hamburg', 'ANTB', 53.487888, 10.181408, 491),
('8004242', 'Nettersheim', 'Nettersheim', 'KNEH', 50.4906477, 6.62954092, 49.75),
('8004246', 'Neu Isenburg', 'Neu Isenburg', 'FNIS', 50.053052, 8.665609, 193.6),
('8004247', 'Neu Wulmstorf', 'Neu Wulmstorf', 'ANWF', 53.473046, 9.788432, 124.35),
('8004249', 'Neugilching', 'Gilching', 'MNGH', 48.098966, 11.288666, 64.05),
('8004250', 'Neubäu', 'Neubäu', 'NNAE', 49.239861, 12.436474, 19.15),
('8004251', 'Beckum-Neubeckum', 'Beckum', 'ENBM', 51.801951, 8.02136, 73.55),
('8004252', 'Neubiberg', 'Neubiberg', 'MNB', 48.075847, 11.660222, 138),
('8004253', 'Neubrücke (Nahe)', 'Hoppstädten-Weiersbach', 'SNBR', 49.606066, 7.172701, 52.55),
('8004254', 'Neuburg (Donau)', 'Neuburg an der Donau', 'MNBD', 48.727218, 11.17837, 41.95),
('8004256', 'Neuburg (Kammel)', 'Neuburg', 'MNBK', 48.3028543, 10.3656405, 20.85),
('8004257', 'Neuburg (Rhein)', 'Neuburg', 'RNBU', 48.992129, 8.238217, 22.65),
('8004258', 'Neudenau', 'Neudenau', 'TND', 49.288367, 9.27082, 25.8),
('8004266', 'Hammerbrook', 'Hamburg', 'AHAB', 53.54661, 10.02361, 301.05),
('8004267', 'Harburg Rathaus', 'Hamburg', 'AHRF', 53.460694, 9.980463, 682.05),
('8004268', 'Neuendettelsau', 'Neuendettelsau', 'NNDU', 49.282675, 10.782372, 27.4),
('8004269', 'Dortmund-Kley', 'Dortmund', 'EDK', 51.489467, 7.365374, 92),
('8004271', 'Neuenkirchen (Oldb)', 'Neuenkirchen-Vörden', 'HNKO', 52.508434, 8.059574, 26.05),
('8004273', 'Neuenrade', 'Neuenrade', 'ENRA', 51.284773, 7.79439, 42.8),
('8004276', 'Neuenstein', 'Neuenstein', 'TNN', 49.205945, 9.585454, 35.25),
('8004279', 'Neufahrn (b Freising)', 'Neufahrn', 'MNF', 48.321636, 11.661261, 153),
('8004280', 'Rottweil Neufra', 'Rottweil', 'TRNF', 48.126824, 8.67042, 28.15),
('8004284', 'Neuhaus (Pegnitz)', 'Neuhaus (Pegnitz)', 'NNP', 49.626653, 11.551709, 59.3),
('8004288', 'Dortmund-Oespel', 'Dortmund', 'EDOP', 51.488397, 7.383811, 139.2),
('8004295', 'Neuhof (Kr Fulda)', 'Neuhof', 'FNF', 50.454818, 9.620224, 38.1),
('8004297', 'Haunetal-Neukirchen', 'Haunetal', 'FNK', 50.770838, 9.692546, 28.7),
('8004302', 'Neukloster (Kr Stade)', 'Buxtehude', 'ANL', 53.481257, 9.639721, 50.2),
('8004304', 'Neulußheim', 'Neulußheim', 'RNL', 49.292199, 8.530075, 67.7),
('8004305', 'Neumarkt (Oberpf)', 'Neumarkt (Oberpf)', 'NNT', 49.273221, 11.456987, 125.4),
('8004306', 'Neustadt Süd', 'Neustadt', 'RND', 49.341553, 8.157061, 56.25),
('8004310', 'Neunkirchen a Sand', 'Neunkirchen a Sand', 'NNKS', 49.520405, 11.32205, 53.25),
('8004312', 'Neunkirchen (Saar)-Wellesweiler', 'Neunkirchen (Saar)', 'SNKW', 49.34956, 7.226787, 49.8),
('8004313', 'Neunkirchen (Kr Siegen)', 'Neunkirchen', 'ENK', 50.784701, 8.006101, 26.7),
('8004316', 'Neuss Rheinpark-Center', 'Neuss', 'KNRC', 51.206175, 6.717153, 233.15),
('8004317', 'Neuss Süd', 'Neuss', 'KNSD', 51.185784, 6.69029, 81.85),
('8004318', 'Neusäß', 'Neusäß', 'MNES', 48.394392, 10.83352, 83.95),
('8004319', 'Neuses (b Kronach)', 'Kronach', 'NNEU', 50.217153, 11.306843, 39.8),
('8004320', 'Neuss Am Kaiser', 'Neuss', 'KNAK', 51.220352, 6.697529, 280.75),
('8004321', 'Neusorg', 'Neusorg', 'NNSG', 49.933844, 11.971987, 27.95),
('8004322', 'Neustadt a Rübenberge', 'Neustadt a Rübenberge', 'HNRU', 52.503325, 9.455277, 124.6),
('8004323', 'Neustadt (Aisch) Bahnhof', 'Neustadt (Aisch)', 'NNA', 49.576876, 10.588032, 59.8),
('8004325', 'Neustadt (b Coburg)', 'Neustadt (b.Coburg)', 'NNU', 50.332813, 11.121391, 33.6),
('8004326', 'Neustadt (Donau)', 'Neustadt an der Donau', 'MND', 48.800185, 11.763297, 32),
('8004327', 'Neustadt (Holst)', 'Neustadt in Holstein', 'ANT', 54.104002, 10.80849, 42.5),
('8004328', 'Neustadt (Kr Marburg)', 'Neustadt/Hessen', 'FNSM', 50.850447, 9.120643, 57.7),
('8004331', 'Neustadt (Schwarzw)', 'Neustadt', 'RNSS', 47.910198, 8.210883, 60.3),
('8004332', 'Neustadt (Waldnaab)', 'Neustadt/WN', 'NNW', 49.725918, 12.168337, 13.2),
('8004333', 'Neustadt-Hohenacker', 'Waiblingen', 'TNHO', 48.859312, 9.324715, 99.55),
('8004335', 'Neuss Allerheiligen', 'Neuss', 'KNAL', 51.142466, 6.756793, 88.45),
('8004336', 'Neustadt (Aisch) Mitte', 'Neustadt a. d. Aisch', 'NNAM', 49.574202, 10.609306, 30.8),
('8004338', 'Neuwirtshaus (Porscheplatz)', 'Stuttgart', 'TNW', 48.833824, 9.152505, 200.1),
('8004340', 'Velbert-Neviges', 'Velbert-Neviges', 'ENV', 51.313159, 7.090484, 85.85),
('8004343', 'Niebüll', 'Niebüll', 'ANB', 54.789605, 8.834572, 90.6),
('8004344', 'Niedaltdorf', 'Rehlingen-Siersburg', 'SNID', 49.343539, 6.594053, 12),
('8004345', 'Nieder Flörsheim-Dalsheim', 'Nieder Flörsheim', 'FNFD', 49.656901, 8.204274, 26.3),
('8004348', 'Nieder Ohmen', 'Mücke-Nieder Ohmen', 'FNO', 50.6450546, 9.03401926, 27.6),
('8004349', 'Nieder Olm', 'Nieder Olm', 'FNOL', 49.905529, 8.20496, 111.35),
('8004350', 'Mühltal', 'Mühltal', 'FNR', 49.832203, 8.703318, 69.3),
('8004351', 'Rodgau-Nieder Roden', 'Rodgau-NiederRoden', 'FNRO', 49.997442, 8.871215, 79.1),
('8004352', 'Saulheim', 'Saulheim', 'FSLH', 49.873807, 8.154249, 48.25),
('8004353', 'Nieder Wöllstadt', 'Nieder Wöllstadt', 'FNRW', 50.280291, 8.767357, 59.1),
('8004357', 'Stuttgart Nürnberger Straße', 'Stuttgart', 'TSNU', 48.806423, 9.234858, 219.9),
('8004363', 'Niederbiegen', 'Baienfurt', 'TNB', 47.830626, 9.620958, 30.85),
('8004364', 'Niederbrechen', 'Brechen', 'FNCH', 50.359598, 8.159856, 50.6),
('8004366', 'Niederdollendorf', 'Königswinter', 'KND', 50.695078, 7.180977, 158.05),
('8004367', 'Niederdorfelden', 'Niederdorfelden', 'FNIE', 50.193166, 8.809034, 42.35),
('8004369', 'Niederdresselndorf', 'Burbach', 'ENID', 50.721212, 8.136394, 25.95),
('8004373', 'Niedererbach', 'Niedererbach', 'FNIB', 50.425075, 7.97687, 19.6),
('8004376', 'Niederhadamar', 'Hadamar', 'FNHD', 50.43276, 8.037069, 42.05),
('8004379', 'Niederheimbach', 'Niederheimbach', 'FNDH', 50.036013, 7.805505, 39.2),
('8004380', 'Niederhöchstadt', 'Eschborn', 'FNH', 50.154198, 8.547237, 90.45),
('8004381', 'Niederhövels', 'Hövels', 'ENDV', 50.786291, 7.788525, 33.85),
('8004382', 'Niederjosbach', 'Eppstein', 'FNJ', 50.149807, 8.351017, 55),
('8004391', 'Niederlindhart', 'Mallersdorf-Pfaffenberg', 'MNLH', 48.762512, 12.237846, 22.2),
('8004392', 'Niederlinxweiler', 'St. Wendel', 'SNDL', 49.432201, 7.160695, 47.4),
('8004393', 'Mendig', 'Mendig', 'KNME', 50.369658, 7.291007, 75),
('8004395', 'Niedermittlau', 'Hasselroth', 'FNMI', 50.178609, 9.109264, 33.25),
('8004396', 'Niedermohr', 'Niedermohr', 'SNDM', 49.458429, 7.471588, 24.4),
('8004400', 'Niedernhausen (Taunus)', 'Niedernhausen', 'FNSD', 50.159697, 8.312879, 116),
('8004401', 'Niederraunau', 'Krumbach (Schwaben)', 'MNRU', 48.221344, 10.374503, 13.8),
('8004402', 'Rodenbach bei Hanau', 'Rodenbach', 'FROD', 50.147267, 9.01256, 71.85),
('8004404', 'Niederroth', 'Markt Indersdorf', 'MNRO', 48.320935, 11.390041, 35.9),
('8004405', 'Niederscheld (Dillkr) Süd', 'Dillenburg', 'FNDS', 50.717731, 8.3033, 37.05),
('8004406', 'Niederschelden', 'Mudersbach', 'ENDN', 50.839248, 7.965509, 44.7),
('8004407', 'Niederschelden Nord Hp', 'Siegen', 'ENDO', 50.844187, 7.970657, 60.7),
('8004409', 'Niederselters', 'Selters', 'FNS', 50.332676, 8.230084, 40.8),
('8004413', 'Niederstotzingen', 'Niederstotzingen', 'TNS', 48.532604, 10.23646, 38.25),
('8004415', 'Vellmar-Niedervellmar', 'Vellmar-Niedervellmar', 'FNV', 51.351851, 9.478438, 47.95),
('8004417', 'Niederwalgern', 'Weimar (Lahn)', 'FNL', 50.736598, 8.708379, 53.75),
('8004418', 'Niederwalluf', 'Walluf', 'FNWF', 50.03665, 8.159158, 67.95),
('8004419', 'Dortmund-Universität', 'Dortmund', 'EDUV', 51.49274, 7.417708, 244),
('8004420', 'Niederweimar', 'Weimar (Lahn)', 'FNDW', 50.756771, 8.733665, 58.85),
('8004423', 'Niederwinden', 'Winden im Elztal', 'RNID', 48.13978, 8.02296, 29.95),
('8004424', 'Niederzeuzheim', 'Hadamar', 'FNIZ', 50.468225, 8.039687, 34.9),
('8004425', 'Niefern', 'Niefern', 'TNF', 48.9201587, 8.76951993, 58.75),
('8004426', 'Münster-Häger', 'Münster-Häger', 'ENBE', 52.022062, 7.562341, 34.85),
('8004429', 'Frankfurt (Main) Konstablerwache', 'Frankfurt am Main', 'FKON', 50.114623, 8.687098, 1047.5),
('8004430', 'Velbert-Nierenhof', 'Velbert-Nierenhof', 'ENIR', 51.372376, 7.134154, 71.85),
('8004432', 'Nierstein', 'Nierstein', 'FNIR', 49.872002, 8.34281, 67.2),
('8004433', 'Nieukerk', 'Kerken', 'KNIK', 51.458081, 6.375586, 57.45),
('8004434', 'Nievenheim', 'Dormagen', 'KNIV', 51.123717, 6.782117, 99.5),
('8004435', 'Nievern', 'Nievern', 'FNIV', 50.337385, 7.681876, 35.2),
('8004438', 'Nittel', 'Nittel', 'SNI', 49.654264, 6.440942, 22.8),
('8004440', 'Hagen-Westerbauer', 'Hagen', 'EHWB', 51.341781, 7.397392, 72.15),
('8004441', 'Nörten-Hardenberg', 'Nörten-Hardenberg', 'HNTH', 51.628184, 9.933096, 79.3),
('8004442', 'Nürnberg-Dürrenhof', 'Nürnberg', 'NDHF', 49.448039, 11.09753, 389.4),
('8004444', 'Nohen', 'Nohen', 'SNON', 49.639648, 7.242085, 25.8),
('8004446', 'Nonnenhorn', 'Nonnenhorn', 'MNHN', 47.575118, 9.612676, 36.8),
('8004448', 'Bönen-Nordbögge', 'Bönen (Nordögge)', 'ENOB', 51.615709, 7.7422, 40),
('8004449', 'Norddeich', 'Norden', 'HND', 53.621579, 7.160824, 33.7),
('8004451', 'Nordendorf', 'Nordendorf', 'MNOD', 48.593434, 10.837306, 59.3),
('8004452', 'Nordenham', 'Nordenham', 'HNO', 53.483811, 8.487392, 31.75),
('8004453', 'Oberwerrn', 'Niederwerrn', 'NOBW', 50.070342, 10.153804, 36.85),
('8004456', 'Nordhastedt', 'Nordhastedt', 'ANH', 54.168383, 9.183515, 15.9),
('8004458', 'Nordheim (Württ)', 'Nordheim (Württ)', 'TNO', 49.109384, 9.148811, 68.75),
('8004460', 'Nordholz', 'Nordholz', 'ANZ', 53.778743, 8.62137, 39.3),
('8004461', 'Nordwalde', 'Nordwalde', 'ENOW', 52.077392, 7.461641, 43.1),
('8004462', 'Norf', 'Neuss', 'KNO', 51.160412, 6.731645, 110.45),
('8004463', 'Norheim', 'Norheim', 'SNOR', 49.808807, 7.812291, 38.65),
('8004464', 'Norsingen', 'Norsingen -Ehrenkirchen', 'RNO', 47.93925, 7.726196, 44.1),
('8004466', 'Nortorf', 'Nortorf', 'ANF', 54.16663, 9.852585, 46.75),
('8004469', 'Nürnberg Nordost', 'Nürnberg', 'NNRO', 49.473975, 11.106115, 403),
('8004470', 'Nürnberg-Ostring', 'Nürnberg', 'NNOS', 49.454129, 11.119935, 337.2),
('8004471', 'Nürnberg Ost', 'Nürnberg', 'NNO', 49.463811, 11.120885, 135.3),
('8004473', 'Nürnberg Rothenburger Straße', 'Nürnberg', 'NNRS', 49.4454, 11.055338, 462.6),
('8004474', 'Bochum-Langendreer West', 'Bochum', 'EBW', 51.478032, 7.304327, 218.55),
('8004476', 'Nürnberg-Dutzendteich', 'Nürnberg', 'NDTH', 49.43707, 11.117378, 339.2),
('8004477', 'Nürnberg-Eibach', 'Nürnberg', 'NNEI', 49.409605, 11.0477507, 154),
('8004478', 'Nürnberg-Erlenstegen', 'Nürnberg', 'NNER', 49.472061, 11.137293, 62.1),
('8004480', 'Nürnberg-Laufamholz', 'Nürnberg', 'NNLH', 49.462948, 11.168477, 81.3),
('8004481', 'Nürnberg-Mögeldorf', 'Nürnberg', 'NNMO', 49.459213, 11.133866, 200.3),
('8004483', 'Nürnberg-Reichelsdorf', 'Nürnberg', 'NNRE', 49.3821144, 11.0388565, 123.2),
('8004484', 'Nürnberg-Sandreuth', 'Nürnberg', 'NNSR', 49.429585, 11.05465, 150.05),
('8004485', 'Nürnberg-Schweinau', 'Nürnberg', 'NNSW', 49.434377, 11.045403, 268.55),
('8004486', 'Nürnberg-Stein', 'Nürnberg', 'NNST', 49.425552, 11.018171, 187.85),
('8004487', 'Nürnberg-Steinbühl', 'Nürnberg', 'NNSE', 49.442836, 11.0682, 235.65),
('8004488', 'Nürtingen', 'Nürtingen', 'TNU', 48.627997, 9.342648, 167.7),
('8004489', 'Neustadt (Weinstr) Böbig', 'Neustadt', 'RNBO', 49.354245, 8.158313, 88.65),
('8004490', 'Nufringen', 'Nufringen', 'TNUF', 48.620278, 8.889796, 51.8),
('8004491', 'Nürnberg-Rehhof', 'Nürnberg', 'NNRH', 49.462625, 11.154754, 81.7),
('8004493', 'Nürnberg-Frankenstadion', 'Nürnberg', 'NSTD', 49.430795, 11.130044, 132.1),
('8004496', 'Oberaichen', 'Leinfelden - Echterlingen', 'TOAI', 48.705193, 9.127335, 90),
('8004497', 'Ober Ramstadt', 'Ober Ramstadt', 'FORA', 49.832029, 8.74337, 81.15),
('8004499', 'Ober Widdersheim', 'Nidda', 'FOW', 50.429511, 8.933836, 30.9),
('8004503', 'Oberammergau', 'Oberammergau', 'MOA', 47.599545, 11.057078, 25.5),
('8004504', 'Oberasbach', 'Oberasbach', 'NOA', 49.416681, 10.964247, 53.35),
('8004506', 'Oberau', 'Oberau', 'MOU', 47.559273, 11.139272, 35.2),
('8004507', 'Oberaudorf', 'Oberaudorf', 'MOD', 47.65279, 12.175262, 28.6),
('8004513', 'Oberbettingen-Hillesheim', 'Oberbettingen-Hillesheim', 'SOH', 50.282929, 6.638337, 57.6),
('8004514', 'Oberbillig', 'Oberbillig', 'SOG', 49.710162, 6.511634, 22.8),
('8004515', 'Oberbimbach', 'Großenlüder-Oberbimbach', 'FOBA', 50.577129, 9.564221, 30.4),
('8004517', 'Oberboihingen', 'Oberboihingen', 'TOBB', 48.647928, 9.364135, 36.8),
('8004518', 'Oberbrechen', 'Brechen', 'FOB', 50.354498, 8.187801, 37.3),
('8004521', 'Oberdachstetten', 'Oberdachstetten', 'NON', 49.4180788, 10.4231179, 25.6),
('8004523', 'Schöneck-Oberdorfelden', 'Oberdorfelden', 'FOBD', 50.196149, 8.823385, 37.65),
('8004525', 'Oberelchingen', 'Elchingen-Oberelchingen', 'TOLC', 48.447573, 10.083024, 36.95),
('8004527', 'Obererbach', 'Obererbach (Westerwald)', 'KOE', 50.719911, 7.659393, 31.35),
('8004528', 'Oberesslingen', 'Esslingen am Neckar', 'TOES', 48.729876, 9.327267, 143.55),
('8004529', 'Oberferrieden', 'Burgthann', 'NOB', 49.331477, 11.333429, 49.4),
('8004531', 'Obergries', 'Gaißach', 'MOGS', 47.707537, 11.563533, 36.2),
('8004532', 'Obergriesbach', 'Obergriesbach', 'MOGB', 48.421926, 11.07976, 46.25),
('8004533', 'Oberhaid', 'Oberhaid', 'NOH', 49.929468, 10.817637, 33.9),
('8004538', 'Dreikirchen', 'Dreikirchen', 'FOHS', 50.449865, 7.958384, 21.6),
('8004540', 'Oberhausen-Holten', 'Oberhausen', 'EOHT', 51.534574, 6.810455, 165.7),
('8004541', 'Oberhausen-Osterfeld Süd', 'Oberhausen', 'EOS', 51.499889, 6.885134, 123.05),
('8004542', 'Oberhausen-Sterkrade', 'Oberhausen', 'EOSD', 51.512086, 6.843543, 493.7),
('8004545', 'Oberkirch', 'Oberkirch', 'ROB', 48.529031, 8.07689, 34.05),
('8004546', 'Oberkirch-Koehlersiedlung', 'Oberkirch', 'ROBK', 48.524845, 8.089437, 22.35),
('8004549', 'Oberkochen', 'Oberkochen', 'TON', 48.782359, 10.107654, 74.1),
('8004550', 'Oberlahnstein', 'Lahnstein', 'KOL', 50.299926, 7.603964, 66.1),
('8004552', 'Lauchringen', 'Lauchringen', 'RLAU', 47.629088, 8.322193, 38.65),
('8004553', 'Oberlenningen', 'Lenningen', 'TOL', 48.554385, 9.470774, 33),
('8004554', 'Oberlindhart', 'Mallersdorf-Pfaffenberg', 'MOLH', 48.755409, 12.217908, 22.2),
('8004555', 'Oberlinxweiler', 'St.Wendel', 'SOW', 49.450707, 7.151116, 46.8),
('8004557', 'Obermohr', 'Steinwenden', 'SOBM', 49.456253, 7.501412, 22.8),
('8004563', 'Oberndorf (Neckar)', 'Oberndorf', 'TOB', 48.295669, 8.575514, 80.4),
('8004567', 'Obernhof (Lahn)', 'Laurenburg', 'FOBH', 50.315888, 7.853001, 31.85),
('8004571', 'Oberottmarshausen', 'Oberottmarshausen', 'MOMN', 48.235868, 10.851834, 33.05),
('8004577', 'Oberschefflenz', 'Schefflenz', 'ROSC', 49.416925, 9.27885, 26.15),
('8004580', 'Oberschleißheim', 'Oberschleißheim', 'MOSM', 48.257226, 11.55783, 124.25),
('8004583', 'Obersinn', 'Obersinn', 'NOBS', 50.209019, 9.617798, 23.3),
('8004584', 'Oberstaufen', 'Oberstaufen', 'MOSF', 47.554206, 10.025285, 37.3),
('8004585', 'Oberstdorf', 'Oberstdorf', 'MOF', 47.411032, 10.278097, 70.85),
('8004589', 'Wildeck-Obersuhl', 'Wildeck-Obersuhl', 'FOBS', 50.950619, 10.026229, 55.9),
('8004592', 'Obertraubling', 'Obertraubling', 'NOT', 48.967537, 12.169996, 135.85),
('8004593', 'Obertshausen (Kr Offenbach)', 'Obertshausen', 'FOTS', 50.072226, 8.853417, 109.15),
('8004595', 'Uhldingen-Mühlhofen', 'Uhldingen-Mühlhofen', 'RUDM', 47.736997, 9.248419, 52.8),
('8004596', 'Oberursel (Taunus)', 'Oberursel (Taunus)', 'FOU', 50.199423, 8.589409, 216.6),
('8004597', 'Vellmar-Obervellmar', 'Vellmar', 'FOV', 51.359679, 9.452475, 112.1),
('8004601', 'Oberwesel', 'Oberwesel', 'FOBW', 50.10446, 7.731542, 60.95),
('8004603', 'Oberwinden', 'Winden im Elztal', 'ROD', 48.152529, 8.044583, 37.2),
('8004604', 'Oberwinter', 'Remagen', 'KOWI', 50.611356, 7.207696, 78.35),
('8004605', 'Oberzell', 'Ravensburg', 'TOBZ', 47.751727, 9.574475, 45.5),
('8004609', 'Ochenbruck', 'Schwarzenbruck', 'NOK', 49.362839, 11.253831, 50.35),
('8004610', 'Westerstede-Ocholt', 'Westerstede-Ocholt', 'HOCH', 53.202166, 7.886468, 47.4),
('8004613', 'Ochtrup', 'Ochtrup', 'EOP', 52.201616, 7.184036, 38.3),
('8004614', 'Ockenheim', 'Ockenheim', 'FOCK', 49.950552, 7.965441, 73.45),
('8004616', 'Swisttal-Odendorf', 'Swisttal', 'KODE', 50.651162, 6.879764, 56.05),
('8004620', 'Öhringen Cappel', 'Öhringen', 'TCP', 49.201961, 9.526919, 37.6),
('8004623', 'Öhringen Hbf', 'Öhringen', 'TOE', 49.203214, 9.502705, 112.95),
('8004624', 'Öhringen West', 'Öhringen', 'TOEW', 49.20014, 9.485804, 36),
('8004626', 'Oelde', 'Oelde', 'EOEL', 51.829112, 8.142599, 69.25),
('8004629', 'Oerlenbach', 'Oerlenbach', 'NOER', 50.143278, 10.130921, 37.8),
('8004630', 'Oerlinghausen', 'Leopoldshöhe', 'EOER', 51.978774, 8.666016, 76.25),
('8004632', 'Ölbronn-Dürrn', 'Ölbronn-Dürrn', 'TOED', 48.98581, 8.753677, 43.4),
('8004633', 'Rödental', 'Rödental', 'NRTL', 50.288366, 11.031308, 38.8),
('8004635', 'Oestrich-Winkel', 'Oestrich-Winkel', 'FOE', 50.002659, 8.0189, 64.6),
('8004636', 'Ötigheim', 'Ötigheim', 'ROH', 48.888526, 8.240582, 37.65),
('8004637', 'Ötisheim', 'Ötisheim', 'TOET', 48.966571, 8.813508, 33.25),
('8004639', 'Offenburg Kreisschulzentrum', 'Offenburg', 'ROKS', 48.459784, 7.955192, 45.2),
('8004640', 'Offenbach-Waldhof', 'Offenbach (Main)', 'FOWH', 50.081691, 8.828938, 101.5),
('8004642', 'Oeventrop', 'Arnsberg', 'EOVP', 51.39202, 8.132081, 53.35),
('8004643', 'Offenau', 'Offenau', 'ROU', 49.246414, 9.165293, 33.3),
('8004645', 'Offenbach (Main) Ost', 'Offenbach (Main)', 'FOO', 50.102765, 8.784375, 312.5),
('8004647', 'Offenbach-Bieber', 'Offenbach (Main)', 'FOBI', 50.090547, 8.808367, 166.1),
('8004652', 'Offensen (Kr Northeim)', 'Uslar-Offensen', 'HOFN', 51.588886, 9.679817, 20.85),
('8004653', 'Dreieich-Offenthal', 'Dreieich', 'FOFF', 49.981851, 8.74964, 97.7),
('8004654', 'Offingen', 'Offingen', 'MOFF', 48.481846, 10.376003, 31),
('8004658', 'Oftersheim', 'Oftersheim', 'ROFH', 49.373505, 8.579013, 73.7),
('8004661', 'Ohlsdorf', 'Hamburg', 'AOP', 53.620873, 10.031968, 503.95),
('8004662', 'Ohlstadt', 'Ohlstadt', 'MOH', 47.634091, 11.218066, 34.95),
('8004664', 'Okarben', 'Karben', 'FOK', 50.252664, 8.75335, 40.45),
('8004665', 'Oker', 'Goslar / Oker', 'HOK', 51.904879, 10.478146, 83.85),
('8004667', 'Olching', 'Olching', 'MOL', 48.209995, 11.335602, 146.1),
('8004668', 'Oldenbüttel', 'Hambergen', 'HOLB', 53.283432, 8.810466, 26.8),
('8004669', 'Oldenburg (Holst)', 'Oldenburg in Holstein', 'AOL', 54.283824, 10.882838, 41.8),
('8004670', 'Oldenburg-Wechloy', 'Oldenburg (Oldb)', 'HOLW', 53.151804, 8.178156, 94.8),
('8004674', 'Olpe', 'Olpe', 'EOLP', 51.027738, 7.841447, 60.85),
('8004676', 'Olsberg', 'Olsberg', 'EOLS', 51.360495, 8.484206, 57.6),
('8004677', 'Olsbrücken', 'Olsbrücken', 'SOU', 49.538071, 7.652759, 23.7),
('8004679', 'Oppenau', 'Oppenau', 'ROP', 48.471999, 8.159761, 25.45),
('8004680', 'Oppenheim', 'Oppenheim', 'FOPP', 49.85756, 8.358078, 50.1),
('8004681', 'Oppenweiler (Württ)', 'Oppenweiler (Württ)', 'TOP', 48.981518, 9.462785, 70.2),
('8004683', 'Orschweier', 'Mahlberg-Orschweier', 'RORW', 48.274192, 7.790281, 51.15),
('8004689', 'Osnabrück Altstadt', 'Osnabrück', 'HOHT', 52.280935, 8.045902, 194.45),
('8004694', 'Meerbusch-Osterath', 'Meerbusch', 'KMBO', 51.269017, 6.625981, 101.9),
('8004700', 'Osterhofen (Niederbay)', 'Osterhofen', 'NOS', 48.695474, 13.018705, 28.4),
('8004701', 'Osterhofen (Oberbay)', 'Bayrischzell', 'MOSH', 47.687655, 11.986881, 25.75),
('8004702', 'Osterholz-Scharmbeck', 'Osterholz-Scharmbeck', 'HOSS', 53.222776, 8.797434, 53.65),
('8004703', 'Ostermünchen', 'Tuntenhausen', 'MOM', 47.942148, 12.041588, 31.45),
('8004704', 'Osterode am Harz Mitte', 'Osterode am Harz', 'HOTM', 51.726038, 10.245443, 61.85),
('8004705', 'Osterode am Harz Leege', 'Osterode am Harz', 'HOTL', 51.717059, 10.273027, 22.2),
('8004706', 'Osterspai', 'Osterspai', 'KOSS', 50.245071, 7.615074, 31.2),
('8004707', 'Osterstedt', 'Osterstedt', 'AODT', 54.102219, 9.575455, 14.25),
('8004709', 'Osterwald', 'Salzhemmendorf-Osterwald', 'HOTW', 52.097344, 9.636544, 25.95),
('8004712', 'Ostheim (b Butzbach)', 'Butzbach', 'FOM', 50.406598, 8.675319, 55.65),
('8004713', 'Ostheim (Kr Hanau)', 'Nidderau', 'FOS', 50.2191, 8.903381, 66.15),
('8004714', 'Osthofen', 'Osthofen', 'FOHF', 49.705423, 8.325988, 60.5),
('8004719', 'Othmarschen', 'Hamburg', 'AOH', 53.559233, 9.885967, 338.25),
('8004720', 'Höxter-Ottbergen', 'Höxter', 'HOTT', 51.71099, 9.304909, 45.8),
('8004723', 'Ottenhofen (Oberbay)', 'Ottenhofen (Oberbay)', 'MONH', 48.218134, 11.879385, 54.85),
('8004724', 'Ottenhofen-Bergel', 'Marktbergel', 'NOBE', 49.45579, 10.355976, 23.4),
('8004725', 'Ottensoos', 'Ottensoos', 'NOTS', 49.50775, 11.339683, 35.55),
('8004726', 'Otterfing', 'Otterfing', 'MOTF', 47.911387, 11.682121, 60.3),
('8004727', 'Otterndorf', 'Otterndorf', 'AOF', 53.805984, 8.893989, 35.35),
('8004728', 'Ottersberg (Han)', 'Ottersberg', 'AOBG', 53.096853, 9.13315, 39.4),
('8004731', 'Otting-Weilheim', 'Otting', 'MOTW', 48.880872, 10.818935, 30.8),
('8004733', 'Ottobrunn', 'Ottobrunn', 'MOBR', 48.063692, 11.677795, 174.45),
('8004735', 'Otze', 'Burgdorf', 'HOTZ', 52.487617, 10.017114, 42.25),
('8004739', 'Overath', 'Overath', 'KOV', 50.93273, 7.288817, 92.7),
('8004740', 'Owen (Teck)', 'Owen', 'TOW', 48.586996, 9.44776, 33.95),
('8004741', 'Owschlag', 'Owschlag', 'AOS', 54.392595, 9.590516, 58.95),
('8004742', 'Oy-Mittelberg', 'Oy-Mittelberg', 'MOYM', 47.646152, 10.458131, 29),
('8004744', 'Paderborn Kasseler Tor', 'Paderborn', 'EPDK', 51.716161, 8.76126, 116.15),
('8004745', 'Paderborn Nord', 'Paderborn', 'EPDN', 51.72807, 8.758954, 68.65),
('8004746', 'Paffendorf', 'Bergheim', 'KPFF', 50.961691, 6.606998, 53.3),
('8004747', 'Paindorf', 'Reichertshausen', 'MPD', 48.44268, 11.487263, 27.2),
('8004748', 'Palzem', 'Palzem', 'SPZ', 49.565064, 6.371926, 22.95),
('8004749', 'Pankofen', 'Plattling', 'NPK', 48.799641, 12.899425, 42.9),
('8004750', 'Pansdorf', 'Ratekau', 'APF', 53.981034, 10.703056, 37.75),
('8004751', 'Papenburg (Ems)', 'Papenburg', 'HPAP', 53.089706, 7.386708, 45.2),
('8004753', 'Pappenheim', 'Pappenheim', 'MPP', 48.926405, 10.964028, 27.15),
('8004755', 'Parsberg', 'Parsberg', 'NPB', 49.164355, 11.723355, 56.75),
('8004756', 'Partenstein', 'Partenstein', 'NPAR', 50.038379, 9.52399, 43.25),
('8004758', 'Pechbrunn', 'Pechbrunn', 'NPE', 49.969536, 12.165956, 24.6),
('8004759', 'Pegnitz', 'Pegnitz', 'NPZ', 49.7587084, 11.5475965, 74.85),
('8004760', 'Peine', 'Peine', 'HP', 52.318942, 10.232145, 104.5),
('8004761', 'Peiß', 'Aying', 'MPEI', 47.960102, 11.776595, 24.7),
('8004762', 'Peißenberg', 'Peißenberg', 'MPBG', 47.797496, 11.060279, 34.9),
('8004763', 'Peißenberg Nord', 'Peißenberg', 'MPBN', 47.81568, 11.077304, 27.6),
('8004764', 'Peiting Nord', 'Peiting', 'MPTN', 47.801565, 10.92667, 23.4),
('8004765', 'Peiting Ost', 'Peiting', 'MPTO', 47.792955, 10.936692, 26.4),
('8004767', 'Penzberg Pbf', 'Penzberg', 'MPZ', 47.749249, 11.371875, 67.3),
('8004770', 'Perkam', 'Perkam', 'MPRM', 48.857554, 12.437388, 22.2),
('8004771', 'Perl', 'Perl', 'SPE', 49.473163, 6.369321, 12.65),
('8004774', 'Petersaurach', 'Petersaurach', 'NPET', 49.303656, 10.745433, 24.65),
('8004775', 'Petershausen (Oberbay)', 'Petershausen (Oberbay)', 'MPE', 48.41345, 11.469881, 101.55),
('8004777', 'Petershagen-Lahde', 'Petershagen', 'HLAD', 52.368032, 9.009813, 19.1),
('8004780', 'Pfaffenhausen', 'Pfaffenhausen', 'MPFH', 48.117794, 10.451825, 14.4),
('8004781', 'Pfaffenhofen (Ilm)', 'Pfaffenhofen a.d.Ilm', 'MPF', 48.522433, 11.511884, 165.25),
('8004784', 'Pfalzel', 'Trier-Pfalzel', 'SPF', 49.780319, 6.68302, 81.95),
('8004788', 'Pfeddersheim', 'Worms', 'FPD', 49.634634, 8.279654, 57.35),
('8004796', 'Pflaumloch', 'Riesbürg-Pflaumloch', 'TPF', 48.84903, 10.436925, 29.65),
('8004797', 'Petersaurach Nord', 'Petersaurach', 'NPEN', 49.318401, 10.739097, 41.85),
('8004801', 'Pforzheim-Weißenstein', 'Pforzheim', 'TPW', 48.865147, 8.676449, 51.55)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8004803', 'Pfreimd', 'Pfreimd', 'NPD', 49.485791, 12.167453, 29.55),
('8004806', 'Pfronten-Ried', 'Pfronten', 'MPFD', 47.583591, 10.561026, 27.55),
('8004807', 'Pfronten-Steinach', 'Pfronten', 'MPFS', 47.566111, 10.574572, 19.55),
('8004809', 'Pfronten-Weißbach', 'Pfronten', 'MPFW', 47.595701, 10.557736, 32.8),
('8004813', 'Philippsburg (Baden)', 'Philippsburg', 'RPB', 49.231621, 8.454023, 66.4),
('8004814', 'Philippsheim', 'Philippsheim', 'SPI', 49.953435, 6.625693, 24.85),
('8004815', 'Piding', 'Piding', 'MPI', 47.759543, 12.91153, 35.45),
('8004816', 'Pfungstadt', 'Pfungstadt', 'FPU', 49.806223, 8.607033, 53.85),
('8004819', 'Pinneberg', 'Pinneberg', 'AP', 53.655179, 9.797608, 245.4),
('8004820', 'Pinzberg', 'Pinzberg', 'NPI', 49.698809, 11.097096, 25.45),
('8004822', 'Pirmasens Hbf', 'Pirmasens', 'SPS', 49.205645, 7.598432, 73.2),
('8004826', 'Plaidt', 'Plaidt', 'KPL', 50.395204, 7.393638, 52.35),
('8004827', 'Planegg (Krailling)', 'Planegg', 'MPL', 48.105303, 11.413556, 170.9),
('8004835', 'Pleinfeld', 'Pleinfeld', 'NPLF', 49.1061083, 10.9771657, 54.95),
('8004838', 'Plettenberg', 'Plettenberg', 'EPLT', 51.23193, 7.868913, 82.85),
('8004841', 'Plön', 'Plön', 'APLN', 54.159479, 10.422562, 86.4),
('8004842', 'Plüderhausen', 'Plüderhausen', 'TPL', 48.796684, 9.595853, 59.45),
('8004847', 'Pölling', 'Neumarkt', 'NPG', 49.288282, 11.413685, 48.45),
('8004848', 'Pönitz (Holst)', 'Scharbeutz', 'APN', 54.045654, 10.671157, 28.8),
('8004849', 'Pösing', 'Pösing', 'NPOE', 49.229146, 12.5429, 23.4),
('8004851', 'Poggenhagen', 'Neustadt am Rübenberge', 'HPOG', 52.467307, 9.453972, 25.7),
('8004853', 'Poikam', 'Bad Abbach', 'NPOI', 48.931508, 12.013836, 23.8),
('8004854', 'Poing', 'Poing', 'MPO', 48.171329, 11.809438, 128.45),
('8004858', 'Pommelsbrunn', 'Pommelsbrunn', 'NPMH', 49.501463, 11.513615, 26.15),
('8004859', 'Pommern (Mosel)', 'Pommern', 'SPOM', 50.169298, 7.269836, 28.45),
('8004862', 'Poppenbüttel', 'Hamburg', 'APB', 53.652183, 10.094034, 284.1),
('8004865', 'Poppenhausen', 'Poppenhausen', 'NPOP', 50.100477, 10.138786, 58.7),
('8004868', 'Porta Westfalica', 'Porta Westfalica', 'HPTA', 52.243423, 8.920253, 132.85),
('8004869', 'Porz (Rhein)', 'Köln', 'KPR', 50.882907, 7.064724, 363.75),
('8004873', 'Porz-Wahn', 'Köln', 'KPW', 50.858133, 7.079266, 195.35),
('8004874', 'Possenhofen', 'Pöcking', 'MPH', 47.96196, 11.306475, 70.65),
('8004875', 'Postbauer-Heng', 'Postbauer-Heng', 'NPOH', 49.308921, 11.358849, 48.1),
('8004878', 'Praest', 'Emmerich', 'EPRA', 51.821862, 6.345534, 38.35),
('8004879', 'Preetz', 'Preetz', 'APZ', 54.233941, 10.275752, 90.25),
('8004880', 'Pressath', 'Pressath', 'NPS', 49.76407, 11.939142, 28.35),
('8004881', 'Pressig-Rothenkirchen', 'Pressig-Rothenkirchen', 'NPR', 50.348838, 11.310824, 29.6),
('8004882', 'Pretzfeld', 'Pretzfeld', 'NPRE', 49.757306, 11.170051, 25.05),
('8004883', 'Preußen', 'Lünen (Horstmar)', 'EPRN', 51.58815, 7.539692, 96.25),
('8004885', 'Prien am Chiemsee', 'Prien am Chiemsee', 'MPR', 47.855513, 12.346615, 76.5),
('8004888', 'Prisdorf', 'Prisdorf', 'APD', 53.675291, 9.760216, 70.8),
('8004893', 'Puchheim', 'Puchheim', 'MPM', 48.172179, 11.353061, 123.45),
('8004898', 'Pulheim', 'Pulheim', 'KPUL', 50.998043, 6.797051, 77.7),
('8004899', 'Pullach', 'Pullach', 'MPUL', 48.05898, 11.521848, 87.8),
('8004900', 'Pulling (b Freising)', 'Freising', 'MPU', 48.36339, 11.707084, 59.7),
('8004901', 'Puschendorf', 'Puschendorf', 'NPU', 49.520762, 10.828177, 28.1),
('8004903', 'Puttgarden', 'Fehmarn', 'APU', 54.50037, 11.226721, 6.75),
('8004905', 'Quelle Kupferheide', 'Bielefeld', 'EQLK', 51.994101, 8.476397, 79.9),
('8004907', 'Quadrath-Ichendorf', 'Bergheim', 'KQ', 50.9377767, 6.6865325, 96.2),
('8004908', 'Quelle', 'Bielefeld', 'EQL', 52.000487, 8.460768, 42.45),
('8004909', 'Quierschied', 'Quierschied', 'SQS', 49.324855, 7.059386, 31.8),
('8004910', 'Quint', 'Trier', 'SQI', 49.825988, 6.704697, 78.55),
('8004913', 'Radbruch', 'Radbruch', 'ARH', 53.317873, 10.289618, 29.4),
('8004914', 'Radersdorf', 'Kühbach', 'MRDD', 48.514419, 11.162269, 24.5),
('8004917', 'Radldorf (Niederbay)', 'Perkam', 'NRA', 48.874666, 12.44307, 56.4),
('8004919', 'Rahden', 'Rahden', 'HRAH', 52.432902, 8.623836, 23.75),
('8004920', 'Düsseldorf-Hellerhof', 'Düsseldorf', 'KDHL', 51.133036, 6.908277, 115.75),
('8004922', 'Rain', 'Rain', 'MRN', 48.696179, 10.927514, 30.2),
('8004923', 'Raindorf', 'Veitsbronn', 'NRAF', 49.5042624, 10.8459896, 29.35),
('8004924', 'Raisdorf', 'Schwentinental', 'ARS', 54.280937, 10.243694, 81.95),
('8004925', 'Raisting', 'Raisting', 'MRAG', 47.912076, 11.114165, 33.6),
('8004926', 'Raitersaich', 'Roßtal', 'NRAH', 49.374898, 10.843549, 42.7),
('8004927', 'Rammingen (Bay)', 'Rammingen', 'MRAM', 48.0524376, 10.5897877, 31.4),
('8004929', 'Rammelsbach', 'Rammelsbach', 'SRCH', 49.542131, 7.444075, 35.3),
('8004930', 'Rammingen', 'Rammingen', 'TRM', 48.512467, 10.191084, 16.15),
('8004931', 'Ramsbach Birkhof', 'Oppenau', 'RRBI', 48.488339, 8.14567, 21.35),
('8004932', 'Ramsbach Höfle', 'Oppenau', 'RRBH', 48.494864, 8.139361, 21.35),
('8004933', 'Ramsberg', 'Pleinfeld', 'NRAB', 49.111841, 10.925378, 20.3),
('8004935', 'Ramsen', 'Ramsen', 'RRN', 49.5351871, 8.02256227, 19),
('8004936', 'Ramsenthal', 'Bindlach', 'NRSL', 50.007928, 11.593334, 23.65),
('8004938', 'Ramstein', 'Ramstein', 'SRAS', 49.448755, 7.556715, 43.35),
('8004942', 'Ranstadt', 'Ranstadt', 'FRAN', 50.35673, 8.983134, 38.65),
('8004945', 'Rastede', 'Rastede', 'HRST', 53.2446, 8.191011, 54.35),
('8004948', 'Ratingen Ost', 'Ratingen', 'KRAO', 51.295185, 6.863562, 195.55),
('8004952', 'Ratzeburg', 'Ratzeburg', 'ARF', 53.698215, 10.740633, 57.9),
('8004955', 'Raubling', 'Raubling', 'MRA', 47.788506, 12.110149, 38.1),
('8004960', 'Raumland-Markhausen', 'Bad Berleburg', 'ERMA', 51.033954, 8.368242, 21.5),
('8004962', 'Raunheim', 'Raunheim', 'FRA', 50.009688, 8.454498, 84.65),
('8004965', 'Ravensburg', 'Ravensburg', 'TRB', 47.784481, 9.6061, 209.15),
('8004966', 'Rebdorf-Hofmühle', 'Eichstätt', 'MRH', 48.892215, 11.169457, 40.6),
('8004967', 'Rech', 'Rech', 'KREC', 50.515427, 7.036514, 0),
('8004970', 'Rechterfeld', 'Visbek-Rechterfeld', 'HRFD', 52.838685, 8.391291, 24.45),
('8004971', 'Reckendorf', 'Reckendorf', 'NRDF', 50.019394, 10.834038, 22.05),
('8004972', 'Reckenfeld', 'Greven-Reckenfeld', 'ERFE', 52.133696, 7.564753, 45.5),
('8004975', 'Reckweilerhof', 'Wolfstein', 'SRWH', 49.606914, 7.60912657, 24.2),
('8004978', 'Rednitzhembach', 'Rednitzhembach', 'NRCH', 49.3038946, 11.063742, 53.8),
('8004979', 'Redwitz (Rodach)', 'Redwitz (Rodach)', 'NRZ', 50.168831, 11.207288, 25.2),
('8004981', 'Regen', 'Regen', 'NREG', 48.968625, 13.136465, 37.9),
('8004983', 'Regensburg-Prüfening', 'Regensburg', 'NRPF', 49.012057, 12.049297, 120.65),
('8004987', 'Regenstauf', 'Regenstauf', 'NRGF', 49.122157, 12.125142, 117.1),
('8004988', 'Rehau', 'Rehau', 'NRU', 50.250556, 12.032457, 31.8),
('8004993', 'Rehweiler', 'Rehweiler', 'SRW', 49.48516, 7.440581, 24.05),
('8004994', 'Reichelsdorfer Keller', 'Nürnberg', 'NREK', 49.3681362, 11.0402137, 86.25),
('8004995', 'Reichelsheim (Wetterau)', 'Reichelsheim (Wetterau)', 'FRHM', 50.360145, 8.874578, 33.95),
('8004997', 'Reichenau (Baden)', 'Reichenau', 'RRU', 47.689346, 9.125961, 67),
('8004999', 'Reichenbach (Fils)', 'Reichenbach (Fils)', 'TRF', 48.707971, 9.463733, 114.55),
('8005001', 'Renningen Süd', 'Renningen', 'TRXS', 48.762674, 8.932027, 52.45),
('8005002', 'Reichenberg', 'Reichenberg', 'TRCB', 49.731129, 9.91289, 66.35),
('8005003', 'Wehretal-Reichensachsen', 'Wehretal', 'FRSA', 51.154096, 9.985977, 36.7),
('8005005', 'Reichenschwand', 'Reichenschwand', 'NREI', 49.51497, 11.373441, 29.4),
('8005007', 'Reichersbeuern', 'Reichersbeuern', 'MRCH', 47.774638, 11.635984, 38.35),
('8005008', 'Reichertshausen (Ilm)', 'Reichertshausen', 'MRS', 48.471197, 11.510203, 29),
('8005013', 'Reihen', 'Sinsheim-Reihen', 'RRIN', 49.216431, 8.920591, 38.6),
('8005014', 'Reil DB', 'Reil / Mosel', 'SREI', 50.025169, 7.112949, 19.8),
('8005015', 'Reilsheim', 'Bammental', 'RRHM', 49.353966, 8.778836, 65.3),
('8005016', 'Reinbek', 'Reinbek', 'ARBK', 53.508395, 10.253335, 132.65),
('8005019', 'Reinfeld (Holst)', 'Reinfeld (Holstein)', 'ARD', 53.83043, 10.494537, 63.05),
('8005020', 'Reinheim (Odenw)', 'Reinheim', 'FREI', 49.829806, 8.835689, 113.65),
('8005023', 'Reinsbüttel', 'Reinsbüttel', 'ARE', 54.181206, 8.906647, 22.2),
('8005026', 'Reisen (Hess)', 'Birkenau-Reisen', 'RRSH', 49.57797, 8.720015, 45.15),
('8005027', 'Reiskirchen (Kr Gießen)', 'Reiskirchen', 'FRSK', 50.597832, 8.83093, 48.05),
('8005030', 'Reken', 'Reken', 'EREK', 51.801846, 7.049956, 32.6),
('8005031', 'Essen-Borbeck Süd', 'Essen', 'EEBS', 51.461673, 6.953922, 184.9),
('8005033', 'Remscheid Hbf', 'Remscheid', 'KR', 51.177235, 7.199983, 362.1),
('8005034', 'Remscheid-Güldenwerth', 'Remscheid-Güldenwerth', 'KRG', 51.169198, 7.16303, 84.85),
('8005035', 'Remscheid-Lüttringhausen', 'Remscheid-Lüttringhausen', 'KRLU', 51.215323, 7.242728, 123.05),
('8005037', 'Renchen', 'Renchen', 'RR', 48.59266, 8.007138, 43.75),
('8005039', 'Baunatal-Rengershausen', 'Baunatal-Rengershausen', 'FREH', 51.254922, 9.468667, 84.3),
('8005044', 'Rentrisch', 'St. Ingbert', 'SRE', 49.25977, 7.079065, 44.4),
('8005045', 'Rentweinsdorf', 'Rentweinsdorf', 'NREN', 50.0600937, 10.8142054, 20.05),
('8005047', 'Rethen (Leine)', 'Laatzen', 'HRTN', 52.285807, 9.819496, 88.25),
('8005049', 'Retzbach-Zellingen', 'Zellingen', 'NREZ', 49.905152, 9.814214, 59.55),
('8005050', 'Reuth (b Erbendorf)', 'Reuth bei Erbendorf', 'NRT', 49.840039, 12.118438, 25.5),
('8005052', 'Reutlingen West', 'Reutlingen', 'TREW', 48.492613, 9.20185, 102.85),
('8005053', 'Reutlingen-Betzingen', 'Reutlingen', 'TREB', 48.49621, 9.175442, 131.8),
('8005054', 'Reutlingen-Sondelfingen', 'Reutlingen', 'TRES', 48.515132, 9.236915, 54.65),
('8005055', 'Rhade', 'Dorsten-Rhade', 'ERHA', 51.75127, 6.948091, 41.75),
('8005057', 'Rheinbach Römerkanal', 'Rheinbach', 'KRBL', 50.628284, 6.967911, 61.25),
('8005058', 'Rheinbach', 'Rheinbach', 'KRBA', 50.629213, 6.947513, 114.9),
('8005059', 'Rheinberg (Rheinl)', 'Rheinberg', 'KRBE', 51.542382, 6.591944, 51.55),
('8005062', 'Rheinbrohl', 'Rheinbrohl', 'KRBR', 50.489493, 7.333427, 54.05),
('8005064', 'Rheinfelden (Baden)', 'Rheinfelden', 'RRH', 47.556923, 7.784209, 85.75),
('8005065', 'Rheinhausen Ost', 'Duisburg', 'KRHO', 51.401873, 6.724108, 54.4),
('8005067', 'Rheinsheim', 'Philippsburg', 'RRHH', 49.229156, 8.415966, 22.2),
('8005068', 'Rheinweiler', 'Bad Bellingen', 'RRW', 47.709532, 7.531643, 26.95),
('8005069', 'Rheinzabern', 'Rheinzabern', 'RRZA', 49.119537, 8.274166, 46.9),
('8005070', 'Rhens', 'Rhens', 'KRHE', 50.281519, 7.620484, 44.25),
('8005071', 'Rheinzabern Rappengasse', 'Rheinzabern', 'RRZM', 49.114836, 8.273291, 19.8),
('8005072', 'Rheinzabern Alte Römerstraße', 'Rheinzabern', 'RRZU', 49.109366, 8.273057, 24.75),
('8005073', 'Rheydt-Odenkirchen', 'Mönchengladbach', 'KRYO', 51.137847, 6.446169, 123.95),
('8005074', 'Rhöndorf', 'Bad Honnef', 'KRHD', 50.657876, 7.210214, 95.55),
('8005077', 'Richen (b Eppingen)', 'Eppingen', 'RRIH', 49.167846, 8.936554, 18),
('8005080', 'Rickling', 'Rickling', 'ARL', 53.999058, 10.168318, 32.4),
('8005083', 'Ried', 'Ebersburg-Ried', 'FRID', 50.459238, 9.769765, 21),
('8005086', 'Riederau', 'Dießen a. Ammersee', 'MRDU', 47.982581, 11.097153, 33.6),
('8005087', 'Riedlingen', 'Riedlingen', 'TRI', 48.149595, 9.484927, 44.4),
('8005089', 'Riedrode', 'Bürstadt', 'FRIE', 49.647488, 8.49595, 32.55),
('8005090', 'Riegel-Malterdingen', 'Riegel', 'RRL', 48.151969, 7.77085, 69.05),
('8005092', 'Rieneck', 'Rieneck', 'NRCK', 50.091664, 9.664138, 31),
('8005094', 'Rieschweiler', 'Rieschweiler-Mühlbach', 'SRI', 49.2449941, 7.50761032, 22.95),
('8005095', 'Rieseby', 'Rieseby', 'ARY', 54.541358, 9.820489, 29.4),
('8005096', 'Rieste', 'Rieste', 'HRIE', 52.48472, 8.010613, 24.7),
('8005097', 'Rietheim', 'Rietheim-Weilheim', 'TRH', 48.039008, 8.782636, 33.4),
('8005098', 'Rimbach', 'Rimbach', 'RRIM', 49.627348, 8.757296, 43.05),
('8005101', 'Ringsheim/Europa-Park', 'Ringsheim', 'RRI', 48.248726, 7.773037, 49.35),
('8005102', 'Rinkerode', 'Drensteinfurt-Rinkerode', 'ERIK', 51.844383, 7.689387, 58.8),
('8005103', 'Rinnthal', 'Rinnthal', 'RRIT', 49.217075, 7.927918, 20.4),
('8005104', 'Rinteln', 'Rinteln', 'HRIN', 52.198936, 9.077815, 61.05),
('8005106', 'Rissen', 'Hamburg', 'ARI', 53.583216, 9.757057, 211.1),
('8005107', 'Ritterhude', 'Ritterhude', 'HRTH', 53.183633, 8.753889, 28.85),
('8005111', 'Rockenhausen', 'Rockenhausen', 'SRC', 49.628385, 7.81727, 55.7),
('8005112', 'Bad Rodach (b Coburg)', 'Rodach (b Coburg)', 'NRC', 50.336986, 10.778387, 16.6),
('8005113', 'Rodalben', 'Rodalben', 'SROA', 49.2389492, 7.63276756, 36.65),
('8005116', 'Rodenbach (Dillkr)', 'Haiger', 'FRB', 50.773991, 8.205263, 27.75),
('8005119', 'Rodenkirchen (Oldb)', 'Stadland', 'HRDK', 53.399841, 8.454794, 29.75),
('8005120', 'Rodheim v d Höhe', 'Rosbach v d Höhe', 'FRO', 50.267604, 8.695803, 36.9),
('8005121', 'Roding', 'Roding', 'NROD', 49.21448, 12.51574, 24.6),
('8005122', 'Rödental Mitte', 'Rödental', 'NRTM', 50.295736, 11.050672, 29.3),
('8005125', 'Melsungen-Röhrenfurth', 'Melsungen-Röhrenfurth', 'FRFH', 51.154377, 9.548372, 34.05),
('8005127', 'Röhrmoos', 'Röhrmoos', 'MRM', 48.333318, 11.44477, 58.55),
('8005131', 'Rönshausen', 'Eichenzell', 'FROH', 50.478451, 9.74373, 21),
('8005133', 'Röslau', 'Röslau', 'NROE', 50.075097, 11.994091, 24.45),
('8005134', 'Rösrath', 'Rösrath', 'KROE', 50.901549, 7.182662, 86.35),
('8005136', 'Rötenbach (Baden)', 'Friedenweiler', 'RROE', 47.89283, 8.290057, 23.35),
('8005137', 'Rötgesbüttel', 'Rötgesbüttel', 'HROT', 52.416173, 10.52432, 32.05),
('8005138', 'Röthenbach (Allgäu)', 'Röthenbach', 'MRTA', 47.620618, 9.953543, 38.45),
('8005139', 'Röthenbach (Oberpf)', 'Kohlberg (Röthenbach)', 'NRTH', 49.623543, 11.995583, 6.9),
('8005140', 'Röthenbach (Pegnitz)', 'Röthenbach (Pegnitz)', 'NRP', 49.4794, 11.231104, 56.25),
('8005141', 'Röthenbach-Steinberg', 'Röthenbach (Pegnitz)', 'NRPG', 49.483365, 11.2461671, 51.75),
('8005142', 'Röthenbach-Seespitze', 'Röthenbach (Pegnitz)', 'NRPE', 49.491524, 11.26149, 51.75),
('8005143', 'Rösrath-Stümpen', 'Rösrath-Stümpen', 'KRST', 50.898665, 7.15927, 67.25),
('8005146', 'Rohrbach (Pfalz)', 'Rohrbach', 'RRST', 49.138017, 8.14152, 38.9),
('8005149', 'Rohrenfeld', 'Neuburg a.d.Donau', 'MRFD', 48.7213108, 11.2586737, 28.7),
('8005151', 'Roigheim', 'Roigheim', 'TRO', 49.360833, 9.341831, 27),
('8005152', 'Roisdorf', 'Bornheim', 'KROI', 50.753181, 7.01614, 129.1),
('8005153', 'Rolandseck', 'Remagen', 'KROL', 50.63138, 7.206835, 29.7),
('8005154', 'Rollhofen', 'Neunkirchen am Sand', 'NRON', 49.543716, 11.335524, 26.1),
('8005156', 'Rodgau-Rollwald', 'Rodgau-Rollwald', 'FROL', 49.987985, 8.846545, 63.6),
('8005157', 'Rommelshausen', 'Kernen', 'TROM', 48.81554, 9.319344, 93.35),
('8005159', 'Rommerskirchen', 'Rommerskirchen', 'KROM', 51.039933, 6.69959, 67.4),
('8005160', 'Ronnenberg (Han)', 'Ronnenberg', 'HRBG', 52.323073, 9.651786, 35.1),
('8005161', 'Ronshausen', 'Ronshausen', 'FRON', 50.946016, 9.854425, 21.6),
('8005163', 'Rosbach v d Höhe', 'Rosbach v d Höhe', 'FROS', 50.298669, 8.7008, 40.9),
('8005164', 'Rosbach (Sieg)', 'Windeck', 'KROS', 50.796768, 7.608767, 44.65),
('8005166', 'Rosenau (b Grafenau)', 'Grafenau (Rosenau)', 'NRNU', 48.874132, 13.408466, 22.3),
('8005168', 'Rosenberg (Baden)', 'Rosenberg', 'TRBG', 49.457583, 9.471425, 28.85),
('8005169', 'Rosenheim Aicherpark', 'Rosenheim', 'MRAI', 47.851651, 12.089467, 34.7),
('8005172', 'Roßbach (Pfalz)', 'Rutsweiler an der Lauter', 'SROB', 49.572112, 7.623254, 25.45),
('8005177', 'Roßtal', 'Roßtal', 'NRL', 49.400694, 10.898632, 57.35),
('8005178', 'Roßtal-Wegbrücke', 'Roßtal', 'NRW', 49.394778, 10.885414, 50.6),
('8005181', 'Rot-Malsch', 'Malsch', 'RRM', 49.243385, 8.65221, 59.7),
('8005182', 'Rotenburg an der Fulda', 'Rotenburg an der Fulda', 'FROF', 50.997855, 9.733344, 79.65),
('8005184', 'Rotenhain', 'Stockum-Püschen', 'FRTN', 50.601621, 7.893375, 15),
('8005185', 'Roth', 'Roth', 'NRO', 49.241287, 11.082508, 142.45),
('8005189', 'Rothenbürg', 'Selbitz', 'NRBG', 50.310565, 11.773125, 16.2),
('8005190', 'Rothenburg ob der Tauber', 'Rothenburg ob der Tauber', 'NROT', 49.37669, 10.1907, 17.55),
('8005191', 'Rothenburgsort', 'Hamburg', 'AROP', 53.538476, 10.043953, 371.85),
('8005195', 'Rottenacker', 'Rottenacker', 'TRR', 48.234844, 9.694364, 36.1),
('8005197', 'Rottenburg (Neckar)', 'Rottenburg', 'TRT', 48.47243, 8.935548, 109.6),
('8005198', 'Rottendorf', 'Rottendorf', 'NRTD', 49.7921878, 10.0290799, 85.05),
('8005199', 'Rottershausen', 'Oerlenbach', 'NRHN', 50.166441, 10.166333, 24.1),
('8005200', 'Rottweil Göllsdorf', 'Rottweil', 'TRG', 48.16001, 8.651078, 36.15),
('8005201', 'Goldberg', 'Böblingen', 'TGOL', 48.69691, 9.02043, 139.35),
('8005202', 'Rottweil Saline', 'Rottweil', 'TRSA', 48.14871, 8.645609, 42.1),
('8005205', 'Wilnsdorf-Rudersdorf', 'Wilnsdorf', 'ERUD', 50.839125, 8.144083, 34.05),
('8005207', 'Rübenkamp', 'Hamburg', 'ARP', 53.605968, 10.033083, 346.6),
('8005208', 'Rückersbacher Schlucht', 'Kleinostheim', 'FRS', 50.019628, 9.057186, 52.35),
('8005209', 'Rückersdorf (Mittelfr)', 'Rückersdorf (Mittelfr)', 'NRUE', 49.491202, 11.231788, 40.2),
('8005213', 'Rüdesheim (Rhein)', 'Rüdesheim', 'FRDH', 49.97689, 7.915418, 62),
('8005214', 'Rülzheim Freizeitzentrum', 'Rülzheim', 'RRZD', 49.15159, 8.279365, 20.7),
('8005217', 'Rülzheim', 'Rülzheim', 'RRZH', 49.160871, 8.290446, 51.15),
('8005218', 'Ründeroth', 'Engelskirchen', 'KRUN', 50.995077, 7.465132, 70.9),
('8005219', 'Rüsselbach', 'Igensdorf', 'NRLB', 49.608738, 11.231771, 24.85),
('8005220', 'Rüsselsheim', 'Rüsselsheim', 'FRUE', 49.991639, 8.413583, 271.1),
('8005221', 'Rüsselsheim Opelwerk', 'Rüsselsheim', 'FRUO', 49.988, 8.400373, 51.45),
('8005225', 'Rumeln', 'Duisburg', 'KRUM', 51.398113, 6.675979, 59.25),
('8005227', 'Rummenohl', 'Hagen', 'EROL', 51.277809, 7.528306, 52.55),
('8005229', 'Runkel', 'Runkel', 'FRUK', 50.405284, 8.15937, 31),
('8005231', 'Rupprechtstegen', 'Hartenstein', 'NRST', 49.597437, 11.480483, 26.4),
('8005236', 'Rutesheim', 'Leonberg', 'TRUT', 48.790017, 8.95955, 101.55),
('8005238', 'Saal (Donau)', 'Saal an der Donau', 'NSL', 48.90242, 11.933195, 43.4),
('8005241', 'Saarbrücken Ost', 'Saarbrücken', 'SSO', 49.230425, 7.018788, 215.1),
('8005243', 'Saarbrücken-Burbach', 'Saarbrücken', 'SSB', 49.242003, 6.956526, 120.2),
('8005245', 'Saarburg (Bz Trier)', 'Saarburg', 'SSAB', 49.606455, 6.557034, 66.25),
('8005246', 'Saarhölzbach', 'Mettlach', 'SSLB', 49.516441, 6.6075, 26.4),
('8005247', 'Saarlouis Hbf', 'Saarlouis', 'SSLS', 49.32783, 6.750169, 172.65),
('8005249', 'Saasen', 'Reiskirchen', 'FSAA', 50.59408, 8.881774, 24.6),
('8005250', 'Sachsen (b Ansbach)', 'Sachsen (b Ansbach)', 'NSA', 49.29299, 10.661498, 46.15),
('8005253', 'Sachsenheim', 'Sachsenheim', 'TSA', 48.961292, 9.063158, 114.85),
('8005255', 'Bad Säckingen', 'Bad Säckingen', 'RSAE', 47.555857, 7.94863, 70.75),
('8005256', 'Sagehorn', 'Oyten-Sagehorn', 'ASAG', 53.082532, 9.0100175, 36),
('8005257', 'Annweiler-Sarnstall', 'Annweiler am Trifels', 'RANS', 49.208725, 7.937192, 20.65),
('8005258', 'Salach', 'Salach', 'TSAL', 48.689398, 9.737183, 62.35),
('8005259', 'Sallach', 'Geiselhöring', 'MSAL', 48.81127, 12.360541, 22.2),
('8005260', 'Salmtal', 'Salmtal', 'SSMR', 49.921684, 6.839254, 50.2),
('8005261', 'Bad Soden-Salmünster', 'Bad Soden-Salmünster', 'FBSS', 50.280742, 9.372053, 46.45),
('8005262', 'Salzbergen', 'Salzbergen', 'HSAL', 52.32325, 7.350526, 45),
('8005264', 'Einbeck-Salzderhelden', 'Einbeck', 'HEB', 51.798169, 9.922775, 57.05),
('8005265', 'Salzgitter Bad', 'Salzgitter-Bad', 'HSB', 52.049824, 10.372335, 122.25),
('8005269', 'Salzgitter-Immendorf', 'Salzgitter', 'HSI', 52.150101, 10.441891, 40.05),
('8005270', 'Salzgitter-Lebenstedt', 'Salzgitter - Lebenstedt', 'HSL', 52.151155, 10.33249, 109.1),
('8005272', 'Duisburg-Entenfang', 'Duisburg', 'EDEF', 51.377123, 6.813422, 0),
('8005274', 'Salzgitter-Thiede', 'Salzgitter-Thiede', 'HST', 52.180553, 10.493609, 106.65),
('8005275', 'Salzgitter-Watenstedt', 'Salzgitter', 'HSW', 52.150168, 10.407398, 37.4),
('8005276', 'Salzkotten', 'Salzkotten', 'ESZK', 51.672875, 8.600489, 66.45),
('8005279', 'Sand (Niederbay)', 'Aiterhofen', 'NSND', 48.897143, 12.672642, 24.6),
('8005282', 'Sande', 'Sande', 'HSAN', 53.489796, 8.031519, 62.75),
('8005283', 'Steinheim-Sandebeck', 'Steinheim', 'ESDB', 51.818371, 8.986954, 28),
('8005287', 'Sandkrug', 'Hatten', 'HSAK', 53.054427, 8.254993, 50.4),
('8005288', 'Sandwehle', 'Garding/ OT Sandwehle', 'ASDW', 54.325749, 8.758482, 23.55),
('8005289', 'Sanssouci', 'Balve', 'ESCI', 51.353665, 7.878844, 22),
('8005292', 'Sarstedt', 'Sarstedt', 'HSRD', 52.2326, 9.842592, 82.05),
('8005293', 'Sassenroth', 'Herdorf', 'ESAS', 50.771569, 7.915248, 22.35),
('8005298', 'Satzvey', 'Mechernich', 'KSA', 50.622789, 6.71266, 30),
('8005299', 'Sauerlach', 'Sauerlach', 'MSR', 47.974061, 11.654774, 72.55),
('8005301', 'Bad Saulgau', 'Bad Saulgau', 'TSL', 48.013593, 9.501083, 46.5),
('8005302', 'Saulgrub', 'Saulgrub', 'MSGB', 47.66609, 11.025397, 40.9),
('8005304', 'Nürnberg-Gleißhammer', 'Nürnberg', 'NGLH', 49.4444576, 11.1113539, 139.1),
('8005306', 'Schafbrücke', 'Saarbrücken', 'SSU', 49.22794, 7.049237, 73.85),
('8005311', 'Schaftlach', 'Waakirchen', 'MSFL', 47.795471, 11.684123, 68.4),
('8005316', 'Schalksmühle', 'Schalksmühle', 'ESMU', 51.240588, 7.532751, 50.65),
('8005317', 'Schallstadt', 'Schallstadt', 'RSAL', 47.955947, 7.753888, 57.65),
('8005320', 'Schandelah', 'Cremlingen', 'HSDL', 52.267226, 10.685403, 35.1),
('8005321', 'Scharbeutz', 'Scharbeutz', 'ASAZ', 54.018743, 10.745762, 45.9),
('8005322', 'Scharmede', 'Salzkotten', 'ESMD', 51.71179, 8.64524, 50.5),
('8005324', 'Bad Lauterberg im Harz Barbis', 'Bad Lauterberg- Barbis', 'HBLB', 51.619024, 10.414607, 34.25),
('8005329', 'Scheppach', 'Bretzfeld-Scheppach', 'TSEP', 49.1618, 9.434278, 36),
('8005330', 'Scheeßel', 'Scheeßel', 'ASL', 53.165825, 9.496963, 36.55),
('8005332', 'Scheidt (Saar)', 'Saarbrücken', 'SSD', 49.244018, 7.057083, 73.5),
('8005333', 'Schelklingen', 'Schelklingen', 'TSK', 48.371699, 9.735267, 53.15),
('8005334', 'Schemmerberg', 'Schemmerhofen', 'TSX', 48.189232, 9.829031, 32.95),
('8005335', 'Schenkenzell', 'Schenkenzell', 'RSZL', 48.308425, 8.371887, 33.75),
('8005336', 'Scherfede', 'Warburg', 'HSCD', 51.524738, 9.04794, 43.45),
('8005338', 'Scheuerfeld (Sieg)', 'Scheuerfeld', 'ESCF', 50.791863, 7.836636, 42.6),
('8005339', 'Scheven', 'Kall', 'KSEV', 50.559662, 6.59227, 29.1),
('8005340', 'Schieder', 'Schieder', 'HSCI', 51.9224, 9.152475, 114.7),
('8005342', 'Usch-Zendscheid', 'Usch-Zendscheid', 'SUZD', 50.102659, 6.602947, 24),
('8005343', 'Schierbrok', 'Ganderkesee', 'HSCB', 53.084709, 8.579004, 38.7),
('8005345', 'Schifferstadt Süd', 'Schifferstadt', 'RSDS', 49.374089, 8.377314, 73.05),
('8005346', 'Schiffweiler', 'Schiffweiler', 'SSWL', 49.363371, 7.12934, 33),
('8005347', 'Schiltach Mitte', 'Schiltach', 'RSCM', 48.291284, 8.344766, 69.3),
('8005350', 'Schiltach', 'Schiltach', 'RSCL', 48.2911742, 8.33515495, 67.9),
('8005352', 'Schirnding', 'Schirnding', 'NSG', 50.0773, 12.228749, 22.15),
('8005355', 'Schladen (Harz)', 'Schladen', 'HSCL', 52.022364, 10.550134, 67.85),
('8005356', 'Schladern (Sieg)', 'Windeck', 'KSLA', 50.807006, 7.592264, 67.85),
('8005362', 'Schleswig', 'Schleswig', 'ASW', 54.499457, 9.53814, 103.85),
('8005364', 'Schliengen', 'Schliengen', 'RSG', 47.761598, 7.568937, 38.5),
('8005365', 'Schlierbach (Kr Schwalm-Eder)', 'Neuental-Schlierbach', 'FSBA', 50.968783, 9.201445, 18),
('8005366', 'Heidelberg-Schlierbach-Ziegelhausen', 'Heidelberg', 'RSR', 49.415309, 8.760564, 172.85),
('8005367', 'Schliersee', 'Schliersee', 'MSCS', 47.735581, 11.859586, 34),
('8005369', 'Schloß Holte', 'Schloß Holte-Stukenbrock', 'ESHO', 51.9079683, 8.61118913, 55.6),
('8005370', 'Paderborn-Schloß-Neuhaus', 'Paderborn', 'ESNS', 51.749379, 8.720845, 40.15),
('8005371', 'Schluchsee', 'Schluchsee', 'RSLU', 47.816868, 8.177126, 17.9),
('8005374', 'Schmalnau', 'Ebersburg', 'FSMU', 50.456013, 9.787847, 24.3),
('8005378', 'Schmidtheim', 'Dahlem', 'KSMI', 50.413239, 6.552086, 30.3),
('8005379', 'Schmiechen', 'Schelklingen', 'TSHM', 48.362356, 9.72038, 27.65),
('8005381', 'Schmiechen (Schwab)', 'Schmiechen', 'MSCN', 48.213046, 10.978087, 28.7),
('8005383', 'Schnaittach Markt', 'Schnaittach', 'NSMA', 49.556978, 11.34444, 29.1),
('8005388', 'Schnelldorf', 'Schnelldorf', 'NSNE', 49.194325, 10.178483, 14.15),
('8005389', 'Landsberg (Lech) Schule', 'Landsberg', 'MLLS', 48.054179, 10.869641, 51.75),
('8005390', 'Schneverdingen', 'Schneverdingen', 'ASDN', 53.11057, 9.798868, 29.8),
('8005391', 'Schney', 'Lichtenfels', 'NSY', 50.166202, 11.073623, 35.35),
('8005392', 'Schoden-Ockfen', 'Schoden', 'SSOF', 49.636377, 6.58097, 30.9),
('8005393', 'Hesseneck-Schöllenbach', 'Oberzent', 'FSCH', 49.565924, 9.067457, 15.55),
('8005400', 'Schonungen', 'Schonungen', 'NSGN', 50.049204, 10.304913, 53.05),
('8005405', 'Schönewörde', 'Schönewörde', 'HSWO', 52.628178, 10.634899, 23.4),
('8005406', 'Schöngeising', 'Schöngeising', 'MSNG', 48.14737, 11.192051, 67.75),
('8005412', 'Schönwald (Oberfr)', 'Schönwald (Oberfr)', 'NSOE', 50.199055, 12.096647, 36.2),
('8005413', 'Schöppenstedt', 'Schöppenstedt', 'HSPP', 52.140692, 10.772047, 35.45),
('8005415', 'Schötmar', 'Bad Salzuflen', 'ESHM', 52.069935, 8.754951, 64.45),
('8005417', 'Schondorf (Bay)', 'Schondorf', 'MSDF', 48.052848, 11.089847, 35.1),
('8005418', 'Schongau', 'Schongau', 'MSGU', 47.812327, 10.902459, 29.9),
('8005419', 'München Heimeranplatz', 'München', 'MHP', 48.132961, 11.5315, 501.8),
('8005420', 'Schopfheim', 'Schopfheim', 'RSCH', 47.64797, 7.822674, 74.9),
('8005421', 'Schopfloch (b Freudenstadt)', 'Schopfloch', 'TSPF', 48.453711, 8.547754, 34.9),
('8005423', 'Schopp', 'Schopp', 'SSCP', 49.358867, 7.687317, 21.75),
('8005424', 'Schorndorf', 'Schorndorf', 'TSF', 48.80715, 9.52631, 205.15),
('8005425', 'Schopfheim West', 'Schopfheim', 'RSCW', 47.645541, 7.801715, 59.35),
('8005426', 'Schopfheim-Schlattholz', 'Schopfheim', 'RSCS', 47.6539, 7.8333, 52.75),
('8005431', 'Schrezheim', 'Ellwangen', 'TSCH', 48.951125, 10.11788, 34.25),
('8005432', 'Schrobenhausen', 'Schrobenhausen', 'MSHN', 48.565267, 11.259237, 31.85),
('8005435', 'Schülldorf', 'Schülldorf', 'ASC', 54.298863, 9.747804, 35.85),
('8005436', 'Schüttorf', 'Schüttorf', 'HSTT', 52.31684, 7.22061, 32.3),
('8005439', 'Schwabach', 'Schwabach', 'NSC', 49.326195, 11.035351, 178.8),
('8005440', 'Schwabach-Limbach', 'Schwabach', 'NSCL', 49.3382141, 11.0445803, 71.05),
('8005442', 'Schwabhausen (b Dachau)', 'Schwabhausen (b Dachau)', 'MSHH', 48.300517, 11.364758, 40.15),
('8005444', 'Schwabmünchen', 'Schwabmünchen', 'MSMN', 48.178688, 10.768291, 76.5),
('8005445', 'Schwabsberg', 'Rainau', 'TSWA', 48.92519, 10.138893, 25.45),
('8005449', 'Schwäbisch Hall', 'Schwäbisch Hall', 'TSHL', 49.10821, 9.733359, 45.35),
('8005451', 'Schwaig', 'Schwaig', 'NSAI', 49.471494, 11.200442, 70.55),
('8005454', 'Schwaikheim', 'Schwaikheim', 'TSWK', 48.86834, 9.354943, 70.85),
('8005455', 'Schwalbach a Ts (Limes)', 'Schwalbach a Ts', 'FSTS', 50.154354, 8.52797, 69.3),
('8005456', 'Schwalbach Nord', 'Schwalbach a Ts', 'FSLN', 50.15986, 8.534777, 39.15),
('8005457', 'Schwarmstedt', 'Schwarmstedt', 'HSWS', 52.67888, 9.624754, 27.85),
('8005465', 'Schwarzenbach (b Pressath)', 'Schwarzenbach', 'NSW', 49.724702, 11.992901, 21.75),
('8005466', 'Schwarzenbach (Saale)', 'Schwarzenbach (Saale)', 'NSBS', 50.220374, 11.935887, 51.05),
('8005468', 'Schwarzenbek', 'Schwarzenbek', 'ASWA', 53.5038323, 10.4847819, 77.85),
('8005469', 'Schwarzenfeld (Oberpf)', 'Schwarzenfeld', 'NSDO', 49.392751, 12.130637, 35.25),
('8005476', 'Schweich DB', 'Schweich', 'SSWE', 49.831062, 6.740335, 104.4),
('8005479', 'Schweinfurt-Mitte', 'Schweinfurt', 'NSMT', 50.040173, 10.228786, 101.8),
('8005481', 'Schweinfurt Stadt', 'Schweinfurt', 'NSST', 50.046808, 10.244297, 113.25),
('8005485', 'Schweinsdorf', 'Neusitz', 'NSWF', 49.4005991, 10.226984, 22.95),
('8005488', 'Schwelm West', 'Schwelm', 'KSWW', 51.285646, 7.269619, 36),
('8005489', 'Schwenningen (Bay)', 'Schwenningen', 'MSWN', 48.65646, 10.642895, 30.8),
('8005490', 'Schwenningen (Neckar)', 'Schwenningen', 'RSCV', 48.05977, 8.535862, 163.2),
('8005493', 'Schwetzingen-Hirschacker', 'Schwetzingen', 'RHKR', 49.4068, 8.55634, 49.5),
('8005494', 'Schwetzingen', 'Schwetzingen', 'RSZ', 49.383434, 8.578679, 136.5),
('8005495', 'Schwindegg', 'Schwindegg', 'MSDG', 48.273193, 12.249699, 30.65),
('8005497', 'Schwörstadt', 'Schwörstadt', 'RSST', 47.591019, 7.870328, 28.05),
('8005498', 'Sechshelden', 'Haiger', 'FSN', 50.748892, 8.252661, 33.9),
('8005499', 'Bornheim-Sechtem', 'Bornheim', 'KSEC', 50.795711, 6.957454, 86.45),
('8005502', 'Seebrugg', 'Schluchsee', 'RSEE', 47.803516, 8.191115, 14.9),
('8005504', 'Seefeld-Hechendorf', 'Seefeld', 'MSH', 48.04137, 11.19873, 83.95),
('8005505', 'Seeg', 'Seeg', 'MSEG', 47.655267, 10.613981, 25.35),
('8005506', 'Seeleiten-Berggeist', 'Murnau', 'MSEB', 47.670984, 11.16583, 35.4),
('8005507', 'Seelze Pbf', 'Seelze', 'HS', 52.391675, 9.594314, 111.35),
('8005508', 'Seeshaupt', 'Seeshaupt', 'MSE', 47.822783, 11.28703, 40.45),
('8005510', 'Sehlem (Kr Wittlich)', 'Sehlem', 'SSE', 49.906959, 6.823421, 46.55),
('8005511', 'Sehnde', 'Sehnde', 'HSEN', 52.318075, 9.962528, 76.85),
('8005516', 'Selb Nord', 'Selb', 'NSN', 50.178915, 12.134605, 29.65),
('8005517', 'Selb Stadt', 'Selb', 'NSS', 50.174216, 12.126305, 27.65),
('8005518', 'Selb-Plößberg', 'Selb', 'NSP', 50.188948, 12.119884, 35.95),
('8005520', 'Selbitz', 'Selbitz', 'NSLZ', 50.316476, 11.748405, 22.75),
('8005522', 'Seligenstadt (Hess)', 'Seligenstadt', 'FSEL', 50.04146, 8.967472, 88.7),
('8005523', 'Seligenstadt (b Würzburg)', 'Prosselsheim', 'NSLI', 49.85426, 10.102454, 29.05),
('8005525', 'Selm (Kr Lüdinghausen)', 'Selm', 'ESEM', 51.706644, 7.453406, 33.6),
('8005526', 'Selm-Beifang', 'Selm', 'ESEB', 51.693672, 7.454609, 22.95),
('8005532', 'Senden', 'Senden', 'MSED', 48.324016, 10.050502, 85),
('8005534', 'Paderborn-Sennelager', 'Paderborn', 'ESEL', 51.77024, 8.713704, 41.25),
('8005535', 'Bielefeld-Sennestadt', 'Bielefeld', 'ESES', 51.940582, 8.567477, 78.35),
('8005536', 'Sennfeld', 'Adelsheim', 'TSE', 49.378762, 9.380518, 26.4),
('8005539', 'Serrig', 'Serrig', 'SSER', 49.577132, 6.569981, 25.8),
('8005540', 'Sersheim', 'Sersheim', 'TSER', 48.958916, 9.018508, 80.15),
('8005543', 'Seubersdorf', 'Seubersdorf', 'NSF', 49.167648, 11.628123, 34.35),
('8005544', 'Seulberg', 'Friedrichsdorf', 'FSG', 50.241906, 8.646005, 103),
('8005545', 'Seulbitz', 'Schwarzbach/Saale', 'NSE', 50.20982, 11.868771, 10.7),
('8005547', 'Seybothenreuth', 'Seybothenreuth', 'NSYB', 49.894417, 11.705542, 36.6),
('8005551', 'Siebeldingen-Birkweiler', 'Birkweiler', 'RSIB', 49.20927, 8.042565, 31.15),
('8005555', 'Siedlinghausen', 'Winterberg', 'ESIH', 51.257761, 8.473835, 29.95),
('8005556', 'Siegburg/Bonn', 'Siegburg', 'KSIB', 50.793915, 7.203026, 393.4),
('8005557', 'Siegelsdorf', 'Veitsbronn', 'NSDF', 49.50635, 10.875519, 88.25),
('8005560', 'Singen-Landesgartenschau', 'Singen', 'RSIS', 47.760737, 8.827046, 81.3),
('8005561', 'Sierksdorf', 'Sierksdorf', 'ASID', 54.068523, 10.769108, 46.8),
('8005562', 'Siersburg', 'Rehlingen Siersburg', 'SSBG', 49.361696, 6.665362, 40.9),
('8005566', 'Siglingen', 'Neudenau', 'TSY', 49.297435, 9.305336, 25.8),
('8005568', 'Sigmaringendorf', 'Sigmaringendorf', 'TSID', 48.068901, 9.260935, 32.5),
('8005569', 'Silbach', 'Winterberg', 'ESIL', 51.22367, 8.481124, 19.45),
('8005572', 'Simmelsdorf-Hüttenbach', 'Simmelsdorf', 'NSHU', 49.598459, 11.341671, 15.75),
('8005574', 'Sindelfingen', 'Sindelfingen', 'TSI', 48.703891, 8.999075, 197.75),
('8005575', 'Sindorf', 'Kerpen', 'KSID', 50.903707, 6.681106, 92.05),
('8005576', 'Singlis', 'Borken (Hessen)', 'FSL', 51.058605, 9.323773, 21.6)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8005577', 'Sinn', 'Sinn', 'FSI', 50.649827, 8.324932, 34.85),
('8005578', 'Sinsheim (Elsenz) Hbf', 'Sinsheim (Elsenz)', 'RSM', 49.250353, 8.8751, 114.8),
('8005580', 'Sinzig (Rhein)', 'Sinzig', 'KSIZ', 50.546982, 7.258279, 72.5),
('8005581', 'Sinzing (b Regensburg)', 'Sinzing', 'NSIH', 48.990796, 12.037653, 38.25),
('8005582', 'Sipplingen', 'Sipplingen', 'RSIN', 47.795587, 9.095524, 31),
('8005583', 'Bad Sobernheim', 'Bad Sobernheim', 'SSOB', 49.78285, 7.649816, 80.15),
('8005586', 'Sörup', 'Sörup', 'ASOE', 54.716662, 9.669912, 37.55),
('8005587', 'Sinzheim', 'Sinzheim', 'RSZM', 48.75988, 8.158429, 34.85),
('8005588', 'Sinzheim Nord', 'Sinzheim', 'RSZN', 48.770819, 8.169792, 51.65),
('8005590', 'Solingen-Schaberg', 'Solingen', 'KSS', 51.163206, 7.128182, 48.6),
('8005592', 'Solms', 'Solms', 'FSOL', 50.545585, 8.406693, 55.85),
('8005593', 'Solnhofen', 'Solnhofen', 'MSO', 48.891987, 10.993983, 25.5),
('8005594', 'Soltau (Han) Nord', 'Soltau', 'ASON', 53.001364, 9.861013, 30.55),
('8005597', 'Solingen-Grünewald', 'Solingen', 'KSGR', 51.163899, 7.079004, 151),
('8005598', 'Solingen-Mitte', 'Solingen', 'KSM', 51.16574, 7.088716, 236.05),
('8005600', 'Sondern', 'Olpe', 'ESON', 51.073085, 7.842578, 24.6),
('8005602', 'Sondernheim', 'Germersheim', 'RSOH', 49.194981, 8.360272, 38.9),
('8005607', 'Sontheim (Schwab)', 'Sontheim', 'MSHM', 48.0118096, 10.346939, 32.55),
('8005608', 'Sontheim-Brenz', 'Sontheim-Brenz', 'TSON', 48.559324, 10.284863, 33.75),
('8005609', 'Sonthofen', 'Sonthofen', 'MSF', 47.513241, 10.272344, 69),
('8005610', 'Sontra', 'Sontra', 'FSON', 51.072153, 9.930934, 57.3),
('8005613', 'Sottrum', 'Sottrum', 'AS', 53.101242, 9.25003, 36.9),
('8005616', 'Spaichingen', 'Spaichingen', 'TSP', 48.068987, 8.740147, 73.35),
('8005617', 'Spaichingen Mitte', 'Spaichingen', 'TSPM', 48.078502, 8.730425, 46.75),
('8005622', 'Spay', 'Spay', 'KSPA', 50.255544, 7.645473, 44.25),
('8005623', 'Staufenberg-Speele', 'Staufenberg-Speele', 'FSPE', 51.377458, 9.563559, 31.7),
('8005624', 'Speicher', 'Speicher', 'SSPE', 49.929184, 6.615911, 25.8),
('8005625', 'Speikern', 'Neunkirchen am Sand', 'NSKN', 49.528639, 11.336992, 26.6),
('8005626', 'Speyer Nord-West', 'Speyer', 'RSPN', 49.333592, 8.419263, 87.95),
('8005628', 'Speyer Hbf', 'Speyer', 'RSP', 49.324119, 8.427949, 156.35),
('8005629', 'Spich', 'Troisdorf', 'KSPI', 50.826727, 7.114916, 173.35),
('8005630', 'Spiegelau', 'Spiegelau', 'NSPU', 48.917723, 13.35926, 28.75),
('8005635', 'Münster-Sprakel', 'Münster-Sprakel', 'ESPR', 52.041513, 7.619982, 64),
('8005636', 'Dreieich-Sprendlingen', 'Dreieich', 'FSPO', 50.015201, 8.68874, 132.95),
('8005637', 'Sprendlingen (Rheinhess)', 'Sprendlingen', 'FSPR', 49.858947, 7.981795, 43.75),
('8005638', 'Springe', 'Springe', 'HSPR', 52.21515, 9.556238, 63.4),
('8005639', 'St. Alban', 'Dießen', 'MSAB', 47.964133, 11.105359, 33.6),
('8005640', 'Sprötze', 'Buchholz i.d.Nordheide', 'ASP', 53.309429, 9.812245, 34.35),
('8005644', 'St. Georgen (Schwarzw)', 'St. Georgen', 'RSGO', 48.123813, 8.341955, 55.9),
('8005645', 'St. Goar', 'St. Goar', 'FSGO', 50.150155, 7.714587, 49.9),
('8005646', 'St. Goarshausen', 'St. Goarshausen', 'FSGH', 50.156035, 7.714246, 50),
('8005648', 'St. Ilgen/Sandhausen', 'Leimen', 'RSIG', 49.341268, 8.668715, 96.6),
('8005649', 'St. Ingbert', 'St. Ingbert', 'SSI', 49.274763, 7.110814, 87),
('8005652', 'St. Koloman', 'Wörth', 'MKL', 48.243747, 11.882965, 53.1),
('8005653', 'St. Mang', 'Kempten', 'MMG', 47.708899, 10.325539, 29.8),
('8005655', 'St. Michaelisdonn', 'St. Michaelisdonn', 'ASD', 53.98962, 9.118006, 30.85),
('8005656', 'St. Ottilien', 'Eresing', 'MOTN', 48.094544, 11.04839, 33.6),
('8005658', 'St. Thomas', 'St. Thomas', 'SSTO', 50.069788, 6.601076, 24),
('8005659', 'St. Wendel', 'St. Wendel', 'SSWD', 49.466952, 7.165293, 59.4),
('8005661', 'Stadtallendorf', 'Stadtallendorf', 'FSTA', 50.825432, 9.015278, 79.2),
('8005662', 'Stadthagen', 'Stadthagen', 'HSHG', 52.332837, 9.189426, 59.1),
('8005663', 'Stadthausbrücke', 'Hamburg', 'ASHS', 53.549465, 9.984804, 693.45),
('8005665', 'Stadtoldendorf', 'Stadtoldendorf', 'HSDF', 51.881002, 9.620519, 48.75),
('8005668', 'Staffel', 'Limburg/Lahn', 'FST', 50.39953, 8.04595, 64.9),
('8005670', 'Bad Staffelstein', 'Bad Staffelstein', 'NSFN', 50.108258, 10.994239, 83.8),
('8005672', 'Iffeldorf', 'Iffeldorf', 'MSTA', 47.782064, 11.329019, 33.95),
('8005673', 'Stambach', 'Contwig-Stambach', 'SSTB', 49.239171, 7.456623, 26.2),
('8005674', 'Stammbach', 'Stammbach', 'NSM', 50.154633, 11.704894, 17.5),
('8005675', 'Starnberg-Nord', 'Starnberg', 'MSNO', 48.005975, 11.347386, 127.85),
('8005676', 'Starnberg', 'Starnberg', 'MST', 47.995963, 11.34367, 171.15),
('8005678', 'Staudernheim', 'Staudernheim', 'SSTH', 49.780582, 7.693103, 85.85),
('8005682', 'Stederdorf (Kr Uelzen)', 'Wrestedt', 'HSTF', 52.907428, 10.592702, 43.25),
('8005686', 'Stegenwaldhaus', 'Selbitz', 'NSWH', 50.31626, 11.796809, 14.4),
('8005688', 'Steinach (Baden)', 'Steinach', 'RSNA', 48.298992, 8.056469, 35.7),
('8005689', 'Steinalben', 'Steinalben', 'SSTA', 49.3162405, 7.65161276, 25.4),
('8005690', 'Steinau (Straße)', 'Steinau an der Straße', 'FSA', 50.314349, 9.443162, 34.6),
('8005692', 'Steinbach a Wald', 'Steinbach a Wald', 'NSD', 50.441648, 11.382922, 22.2),
('8005699', 'Steinebach', 'Wörthsee', 'MSA', 48.061184, 11.206812, 74.7),
('8005700', 'Steinefrenz', 'Steinefrenz', 'FSFZ', 50.44842, 7.938888, 22.1),
('8005701', 'Steinen', 'Steinen', 'RSTN', 47.641604, 7.741561, 68.9),
('8005702', 'Steinhagen (Westf) Bielefelder Straße', 'Steinhagen', 'ESBS', 52.011416, 8.436453, 80.7),
('8005703', 'Steinfeld (Oldb)', 'Steinfeld', 'HSFD', 52.592797, 8.198151, 24.5),
('8005704', 'Steinhagen (Westf)', 'Steinhagen', 'ESTG', 52.017419, 8.420787, 54.85),
('8005706', 'Steinheim/Main', 'Hanau', 'FSHM', 50.121369, 8.906852, 125.45),
('8005708', 'Steinheim (Westf)', 'Steinheim', 'HSTM', 51.868177, 9.088447, 65.05),
('8005712', 'Steinfurt-Grottenkamp', 'Steinfurt-Grottenkamp', 'EGRK', 52.123249, 7.375921, 33.6),
('8005713', 'Steinweiler', 'Steinweiler', 'RSTE', 49.120844, 8.130696, 28.35),
('8005714', 'Steinsfurt', 'Sinsheim', 'RSS', 49.235822, 8.907978, 50.35),
('8005715', 'Steinwenden', 'Steinwenden', 'SSTW', 49.4541216, 7.5241971, 22.8),
('8005717', 'Stelle', 'Stelle', 'ASTE', 53.387699, 10.109023, 31.2),
('8005720', 'Sterbfritz', 'Sinntal', 'FSTZ', 50.312868, 9.625417, 31.6),
('8005723', 'Stetten (Donau)', 'Mühlheim', 'TSTD', 48.022814, 8.872354, 19.55),
('8005725', 'Stetten (Schwab)', 'Stetten', 'MSTS', 48.027663, 10.43604, 31.9),
('8005726', 'Stetten-Beinstein', 'Weinstadt', 'TSTE', 48.811924, 9.35245, 88.1),
('8005731', 'Stift Keppel-Allenbach', 'Hilchenbach', 'ESKA', 50.977961, 8.09223, 45.1),
('8005734', 'Stockau', 'Weidenberg', 'NSOK', 49.919576, 11.666718, 26.4),
('8005735', 'Stockdorf', 'Gauting', 'MSD', 48.093258, 11.400845, 63.6),
('8005736', 'Stockhausen (Lahn)', 'Leun', 'FSTH', 50.540536, 8.325365, 34.85),
('8005737', 'Stockheim (Oberfr)', 'Stockheim (Oberfr)', 'NSTH', 50.306822, 11.282133, 22.2),
('8005739', 'Stockstadt (Main)', 'Stockstadt (Main)', 'FSTK', 49.976627, 9.063369, 45.2),
('8005740', 'Stockstadt (Rhein)', 'Stockstadt', 'FSTR', 49.809433, 8.47244, 41.7),
('8005746', 'Stommeln', 'Pulheim-Stommeln', 'KSOM', 51.018092, 6.752466, 48.6),
('8005747', 'Storzingen', 'Stetten am kalten Markt', 'TSGZ', 48.134881, 9.127085, 16.2),
('8005748', 'Euskirchen-Stotzheim', 'Euskirchen', 'KSTZ', 50.6341994, 6.8110621, 45.55),
('8005749', 'Straß-Moos', 'Burgheim', 'MSMS', 48.711321, 11.050315, 27.85),
('8005750', 'Straßberg-Winterlingen', 'Straßberg', 'TSTR', 48.178747, 9.087718, 20.15),
('8005752', 'Straßkirchen', 'Straßkirchen', 'NSK', 48.833615, 12.720746, 29.7),
('8005760', 'Strullendorf', 'Strullendorf', 'NSU', 49.84555, 10.96167, 29.35),
('8005761', 'Struthütten', 'Neunkirchen', 'ESTU', 50.78144, 7.973309, 30.45),
('8005763', 'Stubben', 'Stubben', 'HSUB', 53.405793, 8.780519, 46.95),
('8005766', 'Stuttgart Ebitzweg', 'Stuttgart', 'TSEB', 48.803938, 9.231701, 169.65),
('8005767', 'Stuttgart Nord', 'Stuttgard-Nord', 'TSN', 48.803769, 9.188026, 501.3),
('8005768', 'Stuttgart Flughafen/Messe', 'Leinfelden - Echterdingen', 'TFL', 48.690648, 9.19263, 166.15),
('8005769', 'Stuttgart-Bad Cannstatt', 'Stuttgart', 'TSC', 48.801377, 9.217531, 570.1),
('8005770', 'Stuttgart-Feuerbach', 'Stuttgart-Feuerbach', 'TSFE', 48.813673, 9.169382, 422.9),
('8005771', 'Stuttgart-Münster', 'Stuttgart', 'TSM', 48.820724, 9.21586, 22.05),
('8005772', 'Stuttgart-Obertürkheim', 'Stuttgart', 'TSOM', 48.762013, 9.267889, 180.05),
('8005773', 'Stuttgart-Rohr', 'Stuttgart', 'TSRO', 48.717902, 9.108328, 265.4),
('8005774', 'Stuttgart-Sommerrain', 'Stuttgart', 'TSSM', 48.81527, 9.248327, 143),
('8005775', 'Stuttgart-Untertürkheim Pbf', 'Stuttgart', 'TSU', 48.779751, 9.250569, 201.7),
('8005776', 'Stuttgart-Vaihingen', 'Stuttgart', 'TSV', 48.726279, 9.113226, 373.15),
('8005777', 'Stuttgart-Zazenhausen', 'Stuttgart', 'TSZA', 48.836034, 9.199539, 77.55),
('8005778', 'Stuttgart-Zuffenhausen', 'Stuttgart', 'TSZ', 48.829415, 9.166739, 584.4),
('8005779', 'Stuttgart Österfeld', 'Stuttgart', 'TSOS', 48.737651, 9.116774, 168.75),
('8005780', 'Suderburg', 'Suderburg', 'HSUD', 52.904892, 10.43279, 43.35),
('8005781', 'Suchsdorf', 'Kiel', 'ASU', 54.349605, 10.091264, 106.75),
('8005782', 'Süderbrarup', 'Süderbrarup', 'ASUE', 54.637409, 9.770907, 39.6),
('8005783', 'Süderdeich', 'Süderdeich', 'ASDD', 54.198185, 8.911247, 26.4),
('8005785', 'Sülldorf', 'Hamburg', 'ASDF', 53.581122, 9.797519, 174.55),
('8005786', 'Sülzbach', 'Obersulm', 'TSUE', 49.14855, 9.340458, 38.7),
('8005787', 'Sünching', 'Sünching', 'NSUE', 48.884159, 12.356769, 43.55),
('8005788', 'Suerhop', 'Buchholz', 'ASUP', 53.315903, 9.855154, 41.55),
('8005790', 'Süßen', 'Süßen', 'TSD', 48.683641, 9.76028, 80.25),
('8005791', 'Sulz (Neckar)', 'Sulz', 'TSUL', 48.366485, 8.636748, 56.25),
('8005792', 'Sülzbach Schule', 'Obersulm-Sülzbach', 'TSUS', 49.145063, 9.351457, 38.95),
('8005795', 'Sulzbach (Murr)', 'Sulzbach (Murr)', 'TSBM', 48.999461, 9.500409, 90.55),
('8005796', 'Sulzbach (Saar)', 'Sulzbach (Saar)', 'SSZ', 49.299561, 7.055062, 117),
('8005797', 'Sulzbach (Saar) Altenwald', 'Sulzbach (Saar)', 'SSZA', 49.312078, 7.078876, 79.8),
('8005798', 'Sulzbach (Taunus)', 'Sulzbach (Taunus)', 'FSZ', 50.129833, 8.527989, 61.9),
('8005799', 'Sulzbach (Taunus) Nord', 'Sulzbach (Taunus)', 'FSZN', 50.139399, 8.518195, 73),
('8005800', 'Sulzbach-Rosenberg', 'Sulzbach-Rosenberg', 'NSR', 49.499478, 11.739277, 68.9),
('8005801', 'Sulzbach-Rosenberg Hütte', 'Sulzbach-Rosenberg', 'NSRH', 49.489036, 11.775299, 3.6),
('8005802', 'Sulzberg', 'Sulzberg', 'MSUG', 47.675214, 10.363935, 23.5),
('8005809', 'Syke', 'Syke', 'HSYK', 52.91616, 8.809786, 54),
('8005810', 'Bad Salzuflen-Sylbach', 'Bad Salzuflen', 'ESYL', 52.026884, 8.765529, 43.25),
('8005811', 'Sythen', 'Haltern-Sythen', 'ESYH', 51.77176, 7.226526, 32.4),
('8005812', 'Taben', 'Serrig', 'STB', 49.5526606, 6.60081983, 26.05),
('8005820', 'Tamm (Württ)', 'Tamm', 'TTM', 48.921605, 9.125828, 77.55),
('8005823', 'Tannheim (Württ)', 'Tannheim', 'TTA', 47.994955, 10.09692, 37.1),
('8005824', 'Tapfheim', 'Tapfheim', 'MTPF', 48.679208, 10.694078, 28.4),
('8005825', 'Tarp', 'Tarp', 'ATP', 54.664815, 9.398599, 42.55),
('8005826', 'Tating', 'Tating', 'ATAT', 54.322847, 8.709512, 23.55),
('8005828', 'Tauberfeld', 'Buxheim', 'MTA', 48.819238, 11.275691, 35.15),
('8005831', 'Taufkirchen', 'Taufkirchen', 'MTU', 48.051552, 11.609252, 109.25),
('8005833', 'Teisendorf', 'Teisendorf', 'MTO', 47.849397, 12.834452, 29.95),
('8005834', 'Telgte', 'Telgte', 'ETEL', 51.981193, 7.780876, 67.3),
('8005835', 'Temmels', 'Temmels', 'STS', 49.688479, 6.462523, 22.8),
('8005836', 'Teningen-Mundingen', 'Emmendingen', 'RTMU', 48.128777, 7.824408, 55.4),
('8005843', 'Thaleischweiler-Fröschen', 'Thaleischweiler', 'STWF', 49.2612618, 7.57867277, 36.75),
('8005845', 'Thalfingen (b Ulm)', 'Elchingen', 'TTL', 48.432982, 10.047853, 50.05),
('8005852', 'Thann-Matzbach', 'Lengdorf Oberbay', 'MTMA', 48.26651, 12.04746, 12.6),
('8005855', 'Thansüß', 'Freihung', 'NTAS', 49.622265, 11.937845, 3.5),
('8005857', 'Theisbergstegen', 'Theisbergstegen', 'STN', 49.518978, 7.448373, 27.65),
('8005858', 'Thesdorf', 'Pinneberg', 'ATHS', 53.644372, 9.813837, 131.45),
('8005864', 'Thüngersheim', 'Thüngersheim', 'NTHM', 49.877985, 9.840298, 38.65),
('8005865', 'Thür', 'Thür', 'KTH', 50.358808, 7.27708, 56.4),
('8005867', 'Tiebensee', 'Neuenkirchen/OT Tiebensee', 'ATB', 54.219487, 9.019229, 25.95),
('8005870', 'Tiefstack', 'Hamburg', 'ATK', 53.531225, 10.065591, 257.7),
('8005871', 'Tiengen (Hochrhein)', 'Waldshut-Tiengen', 'RTI', 47.635471, 8.272003, 66.15),
('8005874', 'Timmendorferstrand', 'Timmendorfer Strand', 'ATIM', 53.994212, 10.76227, 42.1),
('8005876', 'Titisee', 'Titisee-Neustadt', 'RTIT', 47.903402, 8.155069, 68.6),
('8005885', 'Tönning', 'Tönning', 'ATG', 54.314139, 8.937601, 40.6),
('8005887', 'Tornesch', 'Tornesch', 'ATM', 53.697313, 9.71497, 107.05),
('8005888', 'Tostedt', 'Tostedt', 'ATST', 53.272046, 9.732013, 60.05),
('8005889', 'Traben-Trarbach DB', 'Traben-Trarbach', 'STT', 49.951565, 7.120722, 23.85),
('8005890', 'Trabitz', 'Trabitz', 'NTB', 49.801467, 11.894621, 22.65),
('8005891', 'Trais-Horloff', 'Hungen', 'FTH', 50.45059, 8.910969, 26.45),
('8005895', 'Trebgast', 'Trebgast', 'NTG', 50.0653281, 11.5522903, 48.25),
('8005896', 'Trechtingshausen', 'Trechtingshausen', 'FTRE', 50.009042, 7.852359, 31.2),
('8005901', 'Triangel', 'Sassenburg', 'HTRI', 52.509506, 10.57824, 58.15),
('8005902', 'Triberg', 'Triberg', 'RTR', 48.140004, 8.236806, 68.3),
('8005903', 'Triefenried', 'Regen', 'NTRI', 48.969669, 13.052686, 26.4),
('8005905', 'Trier Süd', 'Trier', 'STRS', 49.7446305, 6.63668633, 166.75),
('8005907', 'Triesdorf', 'Merkendorf', 'NTF', 49.200919, 10.679144, 27.55),
('8005908', 'Trochtelfingen (b Bopfingen)', 'Bopfingen', 'TTO', 48.838365, 10.401823, 31.25),
('8005910', 'Trompet', 'Duisburg', 'KTR', 51.413489, 6.669107, 64.2),
('8005911', 'Trossingen Bahnhof', 'Deißlingen', 'TTR', 48.087664, 8.585154, 51.75),
('8005917', 'Tübingen-Derendingen', 'Tübingen', 'TTD', 48.503486, 9.05059, 106.75),
('8005918', 'Tübingen-Lustnau', 'Tübingen', 'TTLU', 48.524048, 9.094876, 56.15),
('8005920', 'Türkenfeld', 'Türkenfeld', 'MTFD', 48.104725, 11.077277, 66.35),
('8005925', 'Tuttlingen Schulen', 'Tuttlingen', 'TTUS', 47.987335, 8.801166, 48.7),
('8005927', 'Tutzing', 'Tutzing', 'MTZ', 47.907142, 11.27289, 117.8),
('8005929', 'Twistringen', 'Twistringen', 'HT', 52.79188, 8.644832, 36.15),
('8005930', 'Ubbedissen', 'Bielefeld', 'EUBD', 51.988447, 8.637579, 106.2),
('8005931', 'Ubstadt-Weiher', 'Ubstadt-Weiher', 'RUW', 49.167021, 8.623335, 40.05),
('8005933', 'Stettfeld-Weiher', 'Ubstadt-Weiher', 'RSFW', 49.1836249, 8.6369276, 37.8),
('8005935', 'Übach-Palenberg', 'Übach-Palenberg', 'KUBP', 50.924336, 6.097265, 113.55),
('8005937', 'Überlingen-Therme', 'Überlingen', 'RUEB', 47.769269, 9.145642, 68.8),
('8005940', 'Übersee', 'Übersee', 'MUS', 47.822047, 12.487338, 36.6),
('8005942', 'Überlingen', 'Überlingen', 'RUEM', 47.769101, 9.162853, 129.9),
('8005943', 'Überlingen-Nußdorf', 'Überlingen', 'RUEN', 47.754859, 9.188144, 68),
('8005945', 'Ürzig DB', 'Ürzig', 'SUG', 49.995933, 7.004806, 30.65),
('8005946', 'Tuttlingen Gänsäcker', 'Tuttlingen', 'TTUG', 47.964663, 8.781233, 38.25),
('8005947', 'Uffenheim', 'Uffenheim', 'NU', 49.551264, 10.242887, 28.15),
('8005948', 'Uffing am Staffelsee', 'Uffing am Staffelsee', 'MUF', 47.72015, 11.158954, 32.4),
('8005949', 'Uhingen', 'Uhingen', 'TUH', 48.708605, 9.585528, 131.15),
('8005950', 'Uhlerborn', 'Heidesheim', 'FUR', 50.010673, 8.142584, 59.85),
('8005952', 'Ulm Ost', 'Ulm', 'TUO', 48.407159, 9.994631, 126.35),
('8005954', 'Ulm-Donautal', 'Ulm', 'TUDT', 48.36634, 9.940355, 57.25),
('8005955', 'Ulm-Söflingen', 'Ulm', 'TU  F', 48.402726, 9.958849, 167.85),
('8005962', 'Umrathshausen Ort', 'Frasdorf', 'MURO', 47.805741, 12.326966, 22.2),
('8005963', 'Unadingen', 'Löffingen', 'RUN', 47.881166, 8.397886, 17.55),
('8005966', 'Undorf', 'Nittendorf', 'NUDF', 49.02714, 11.939138, 50.75),
('8005967', 'Unfriedsdorf', 'Münchberg', 'NUND', 50.199537, 11.752578, 19.1),
('8005970', 'Unkel', 'Unkel', 'KUN', 50.602992, 7.219678, 62.05),
('8005971', 'Unna-Königsborn', 'Unna-Königsborn', 'EUK', 51.55328, 7.687808, 71.5),
('8005972', 'Unnau-Korb', 'Unnau', 'FUKO', 50.654168, 7.888829, 23.7),
('8005975', 'Unterammergau', 'Unterammergau', 'MUAG', 47.617464, 11.030051, 37.9),
('8005976', 'Unterasbach', 'Oberasbach', 'NUA', 49.416691, 10.98539, 71.55),
('8005979', 'Böbingen (Rems)', 'Böbingen (Rems)', 'TBB', 48.822439, 9.912807, 54.1),
('8005983', 'Unterelchingen', 'Elchingen', 'TUE', 48.452989, 10.100191, 35.6),
('8005986', 'Unterföhring', 'Unterföhring', 'MUFG', 48.19031, 11.646772, 127.45),
('8005989', 'Untergriesheim', 'Bad Friedrichshall-Unterg', 'TUG', 49.265104, 9.222779, 29.7),
('8005991', 'Unterhaching', 'Unterhaching', 'MUH', 48.064962, 11.612359, 162.55),
('8005993', 'Unterhausen (Bay)', 'Oberhausen', 'MUHN', 48.716773, 11.100288, 28.45),
('8005995', 'Unterheckenhofen', 'Roth', 'NUT', 49.213517, 11.056154, 27),
('8005997', 'Unterkochen', 'Aalen-Unterkochen', 'TUK', 48.815008, 10.126493, 78),
('8005998', 'Unterlenningen', 'Lenningen', 'TUL', 48.565255, 9.460555, 33.95),
('8006001', 'Unterlüß', 'Unterlüß', 'HUNL', 52.8348694, 10.300262, 31.35),
('8006006', 'Germering-Unterpfaffenhofen', 'Germering', 'MUG', 48.12887, 11.364023, 183.55),
('8006008', 'Unterreichenbach', 'Unterreichenbach', 'TURB', 48.826858, 8.711284, 34.8),
('8006017', 'Untersteinach (b Stadtsteinach)', 'Untersteinach (b Stadtste', 'NUS', 50.129846, 11.528122, 54.8),
('8006019', 'Sulzbachtal', 'Sulzbachtal', 'SUSZ', 49.522537, 7.663654, 21.45),
('8006030', 'Urbach (b Schorndorf)', 'Urbach (b Schorndorf)', 'TUA', 48.804956, 9.573734, 79.3),
('8006031', 'Rödermark-Urberach', 'Rödermark', 'FUCH', 49.975137, 8.798159, 68.65),
('8006032', 'Urft', 'Kall', 'KURF', 50.512369, 6.580173, 51),
('8006035', 'Mülheim-Kärlich', 'Mülheim-Kärlich', 'KUR', 50.402613, 7.509072, 130.05),
('8006036', 'Urmitz Rheinbrücke', 'Urmitz/Rhein', 'KURR', 50.4184173, 7.52799511, 99.55),
('8006037', 'Urschalling', 'Prien-Urschalling', 'MURS', 47.835815, 12.33869, 27.7),
('8006039', 'Urspring', 'Lonsee', 'TURS', 48.550144, 9.894569, 38.7),
('8006041', 'Uslar', 'Uslar', 'HUS', 51.654481, 9.65524, 25.6),
('8006048', 'Utting', 'Utting', 'MUTG', 48.022741, 11.093969, 33.6),
('8006052', 'Vach', 'Fürth', 'NVA', 49.517572, 10.986146, 71.5),
('8006053', 'Vaihingen (Enz)', 'Vaihingen (Enz)', 'TV', 48.948118, 8.957632, 195.05),
('8006054', 'Vallendar', 'Vallendar', 'KVA', 50.399645, 7.609821, 143.15),
('8006056', 'Varel (Oldb)', 'Varel', 'HVA', 53.399098, 8.150187, 39.6),
('8006058', 'Vastorf', 'Vastorf', 'AVF', 53.199049, 10.555558, 8.8),
('8006059', 'Vaterstetten', 'Vaterstetten', 'MVS', 48.104109, 11.76438, 93.65),
('8006060', 'Vechelde', 'Vechelde', 'HVEC', 52.257212, 10.35976, 57.25),
('8006061', 'Vechta', 'Vechta', 'HVCH', 52.728904, 8.280367, 49.85),
('8006062', 'Veddel', 'Hamburg', 'AVLS', 53.521703, 10.013313, 421.95),
('8006064', 'Velbert-Rosenhügel', 'Velbert', 'EVLR', 51.300124, 7.101725, 92.15),
('8006065', 'Veitshöchheim', 'Veitshöchheim', 'NVE', 49.831432, 9.876196, 75.65),
('8006067', 'Velden (b Hersbruck)', 'Velden (b Hersbruck)', 'NVN', 49.610808, 11.518333, 26.4),
('8006068', 'Vellmar-Osterberg/EKZ', 'Vellmar', 'FVOE', 51.35426, 9.460796, 74.4),
('8006076', 'Verden (Aller)', 'Verden (Aller)', 'HV', 52.920818, 9.237855, 122.85),
('8006078', 'Vernawahlshausen', 'Wahlsburg', 'HVWH', 51.629529, 9.614442, 21.85),
('8006083', 'Villmar', 'Villmar', 'FVR', 50.39562, 8.186885, 28.15),
('8006085', 'Vilseck', 'Vilseck', 'NVK', 49.615629, 11.801058, 22.8),
('8006086', 'Vilshofen (Niederbay)', 'Vilshofen an der Donau', 'NVI', 48.629551, 13.190867, 43.3),
('8006089', 'Hannover - Vinnhorst', 'Hannover', 'HVIN', 52.424043, 9.707729, 96.55),
('8006090', 'Visselhövede', 'Visselhövede', 'HVIS', 52.980059, 9.566642, 20.35),
('8006091', 'Vlotho', 'Vlotho', 'HVLO', 52.1718, 8.86419, 39.85),
('8006094', 'Vöhringen', 'Vöhringen', 'MVRN', 48.279088, 10.083628, 43.25),
('8006095', 'Vöhrum', 'Peine', 'HVOE', 52.3354309, 10.1688015, 53.45),
('8006098', 'Voerde (Niederrhein)', 'Voerde (Niederrhein)', 'EVD', 51.597541, 6.688813, 87.2),
('8006100', 'Vogelweh', 'Kaiserslautern', 'SVO', 49.438535, 7.706011, 93.9),
('8006101', 'Vohburg', 'Vohburg', 'MVG', 48.739125, 11.60735, 32.1),
('8006104', 'Voldagsen', 'Coppenbrügge', 'HVOL', 52.101681, 9.582677, 28.95),
('8006109', 'Volkringhausen', 'Balve', 'EVOK', 51.359889, 7.872214, 21),
('8006112', 'Volpriehausen', 'Uslar', 'HVOP', 51.660967, 9.737822, 16.45),
('8006116', 'Vorhop', 'Wittingen', 'HVHP', 52.64804, 10.656384, 27.15),
('8006117', 'Vormwald', 'Hilchenbach', 'EVRD', 50.980421, 8.143094, 22.2),
('8006118', 'Vormwald Dorf', 'Hilchenbach', 'EVRO', 50.989929, 8.127215, 19.8),
('8006120', 'Vorra (Pegnitz)', 'Vorra (Pegnitz)', 'NV', 49.5626732, 11.4932942, 28.2),
('8006125', 'Wachenheim (Pfalz)', 'Wachenheim', 'RWCH', 49.4393, 8.191152, 48.9),
('8006131', 'Wächterhof', 'Höhenkirchen-Siegertsbrun', 'MWAE', 48.033567, 11.712731, 54.45),
('8006132', 'Wächtersbach', 'Wächtersbach', 'FWAE', 50.253958, 9.295828, 58.7),
('8006134', 'Waffenbrunn', 'Willmering', 'NWAF', 49.261541, 12.675032, 13.05),
('8006135', 'Wackershofen-Freilandmuseum', 'Schwäbisch Hall', 'TWHF', 49.137249, 9.697115, 35.2),
('8006136', 'Waggonfabrik', 'Mainz', 'FWFK', 50.014915, 8.235108, 287.65),
('8006137', 'Waghäusel', 'Waghäusel', 'RWG', 49.248186, 8.508313, 78.7),
('8006139', 'Wahlbach (Kr Siegen)', 'Burbach', 'EWAL', 50.758416, 8.053783, 26.85),
('8006144', 'Wahrenholz', 'Wahrenholz', 'HWAZ', 52.608002, 10.606954, 30),
('8006147', 'Waigolshausen', 'Waigolshausen', 'NWA', 49.967293, 10.116027, 32.8),
('8006148', 'Wakendorf', 'Wakendorf I', 'AWK', 53.866266, 10.365956, 23.55),
('8006154', 'Waldenburg (Württ)', 'Waldenburg (Württ)', 'TWG', 49.202537, 9.658699, 40.55),
('8006155', 'Waldershof', 'Waldershof', 'NWDH', 49.98272, 12.057267, 23.5),
('8006156', 'Waldfischbach', 'Waldfischbach', 'SWAB', 49.2883372, 7.6515162, 25.95),
('8006157', 'Waldhausen (b Schorndorf)', 'Lorch-Waldhausen', 'TWY', 48.789185, 9.637927, 54.4),
('8006159', 'Waldkirch', 'Waldkirch', 'RWA', 48.095691, 7.957245, 94.8),
('8006163', 'Waldmünchen', 'Waldmünchen', 'NWLM', 49.377886, 12.696007, 8.5),
('8006167', 'Waldshut', 'Waldshut-Tiengen', 'RWU', 47.621368, 8.219526, 99.6),
('8006170', 'Walhausen (Saar)', 'Nohfelden', 'SWL', 49.5588, 7.129374, 28.8),
('8006171', 'Walheim (Württ)', 'Walheim (Württ)', 'TWH', 49.010941, 9.152118, 50.4),
('8006172', 'Walkenried', 'Walkenried', 'HWKD', 51.584876, 10.608814, 28.75),
('8006175', 'Walldorf (Hess)', 'Mörfelden-Walldorf', 'FWF', 50.001339, 8.580811, 93.8),
('8006181', 'Wallersdorf', 'Wallersdorf', 'NWLD', 48.740644, 12.743464, 24.85),
('8006183', 'Wallertheim', 'Wallertheim', 'FWAH', 49.832648, 8.049458, 21.6),
('8006184', 'Walleshausen', 'Geltendorf', 'MWHN', 48.150218, 10.980995, 27.6),
('8006189', 'Hebertshausen', 'Hebertshausen', 'MHSN', 48.291106, 11.455487, 57.85),
('8006190', 'Walpertskirchen', 'Walpertskirchen', 'MWKN', 48.260872, 11.970421, 21.95),
('8006191', 'Walporzheim', 'Bad Neuenahr-Ahrweiler', 'KWAP', 50.5325118, 7.07847834, 72.65),
('8006193', 'Walsrode', 'Walsrode', 'HWSR', 52.864855, 9.600906, 36.85),
('8006194', 'Essen-Horst', 'Essen', 'EEHT', 51.431214, 7.102741, 19.35),
('8006197', 'Hamburg-Tonndorf', 'Hamburg', 'AOW', 53.586385, 10.12305, 233.5),
('8006198', 'Wandsbeker Chaussee', 'Hamburg', 'AWCH', 53.569734, 10.059975, 570.45),
('8006200', 'Wangen (Allgäu)', 'Wangen', 'TWW', 47.689227, 9.830573, 95.45),
('8006203', 'Wannweil', 'Wannweil', 'TWAN', 48.512315, 9.150449, 45.55),
('8006206', 'Warendorf', 'Warendorf', 'EWAF', 51.950091, 7.984464, 73.65),
('8006207', 'Warendorf-Einen-Müssingen', 'Warendorf', 'EWEM', 51.9614, 7.894774, 54.95),
('8006210', 'Warngau', 'Warngau', 'MWGU', 47.83357, 11.709472, 68.4),
('8006212', 'Warthausen', 'Warthausen', 'TWV', 48.129915, 9.801661, 71.45),
('8006213', 'Wasbek', 'Wasbek', 'AWA', 54.075581, 9.898016, 31.5),
('8006215', 'Wasenweiler', 'Ihringen', 'RWR', 48.046587, 7.686813, 31.75),
('8006217', 'Wasseralfingen', 'Aalen', 'TWA', 48.858615, 10.103645, 176.9),
('8006218', 'Wasserburg (Bodensee)', 'Wasserburg', 'MWBG', 47.571903, 9.639064, 42.75),
('8006219', 'Wasserburg (Günz)', 'Günzburg', 'MWSG', 48.438377, 10.269707, 23.3),
('8006222', 'Wasserliesch', 'Wasserliesch', 'SWAS', 49.708467, 6.537216, 22.8),
('8006224', 'Wasserzell (b Eichstätt)', 'Eichstätt-Wasserzell', 'MWAS', 48.875347, 11.16797, 31.35),
('8006226', 'Wattenscheid', 'Bochum', 'EWAT', 51.473214, 7.139521, 173.1),
('8006227', 'Wattenscheid-Höntrop', 'Bochum-Wattenscheid', 'EWHP', 51.459894, 7.153535, 170.95),
('8006229', 'Watzenborn-Steinberg', 'Pohlheim', 'FWST', 50.5455, 8.723435, 36.15),
('8006232', 'Weckesheim', 'Reichelsheim (Wetterau)', 'FWCK', 50.359559, 8.843673, 25.45),
('8006233', 'Weddel (Braunschw)', 'Cremlingen', 'HWED', 52.269118, 10.623494, 73.9),
('8006236', 'Wedel (Holst)', 'Wedel (Holst)', 'AWL', 53.581995, 9.705161, 152.25),
('8006237', 'Weener', 'Weener', 'HWEE', 53.163271, 7.343095, 23.05),
('8006240', 'Weeze', 'Weeze', 'KWEE', 51.624294, 6.197976, 48.6),
('8006243', 'Wegberg', 'Wegberg', 'KWEG', 51.145179, 6.281289, 27.75),
('8006252', 'Wehr (Mosel)', 'Palzem-Wehr', 'SWE', 49.586464, 6.376822, 22.95),
('8006256', 'Weichering', 'Weichering', 'MWEI', 48.720645, 11.330409, 28.7),
('8006257', 'Weickersgrüben', 'Gräfendorf', 'NWGR', 50.107067, 9.782546, 17.55),
('8006258', 'Weidenbach', 'Heldenstein', 'MWDB', 48.254124, 12.347317, 5.9),
('8006261', 'Weidenthal', 'Weidenthal', 'RWD', 49.417494, 7.994912, 35.7),
('8006264', 'Weiding', 'Weiding', 'NWDG', 49.255722, 12.776995, 17.8),
('8006266', 'Weiherhammer', 'Weiherhammer', 'NWHR', 49.631253, 12.061829, 26.4),
('8006267', 'Weiherhof', 'Zirndorf', 'NWHF', 49.459926, 10.928488, 54.65),
('8006268', 'Stuttgart-Weilimdorf', 'Stuttgart', 'TSWF', 48.82208, 9.094328, 164.15),
('8006270', 'Wüsting', 'Hude', 'HWUE', 53.118123, 8.337248, 19.35),
('8006271', 'Weil der Stadt', 'Weil der Stadt', 'TW', 48.755483, 8.872806, 80.5),
('8006272', 'Weil am Rhein', 'Weil am Rhein', 'RW', 47.593973, 7.608419, 160.4),
('8006273', 'Weil am Rhein Ost', 'Weil am Rhein', 'RWEI', 47.590629, 7.63478, 59.55),
('8006277', 'Weiler (Rems)', 'Schorndorf', 'TWEL', 48.800301, 9.501991, 82.2),
('8006279', 'Weilbach', 'Pfaffenhausen', 'MWLB', 48.125996, 10.429623, 13.8),
('8006280', 'Weilerswist', 'Weilerswist', 'KWES', 50.750293, 6.845078, 69.25),
('8006281', 'Weilheim', 'Rietheim-Weilheim', 'TWLH', 48.025106, 8.775956, 23.65),
('8006283', 'Weinheim-Sulzbach', 'Weinheim', 'RWEZ', 49.5758, 8.65636, 64.8),
('8006289', 'Weinsberg', 'Weinsberg', 'TWR', 49.147997, 9.287024, 71.2),
('8006290', 'Weinsberg West', 'Weinsberg', 'TWRW', 49.151162, 9.273139, 51.1),
('8006292', 'Weisenheim (Sand)', 'Weisenheim', 'RWSS', 49.513931, 8.249874, 27.45),
('8006293', 'Rodgau-Weiskirchen', 'Rodgau-Weiskirchen', 'FWEK', 50.052573, 8.877828, 77.2),
('8006294', 'Weinsberg/Ellhofen Gewerbegebiet', 'Weinsberg', 'TELI', 49.148758, 9.305552, 50.45),
('8006296', 'Weißenau', 'Ravensburg', 'TWSN', 47.765975, 9.594383, 98.75),
('8006298', 'Weißenburg (Bay)', 'Weißenburg (Bay)', 'NWG', 49.029673, 10.96539, 75.9),
('8006300', 'Weißenohe', 'Weißenohe', 'NWEO', 49.6292892, 11.249367, 30.15),
('8006303', 'Weißenthurm', 'Weißenthurm', 'KWEH', 50.421177, 7.450988, 48.15),
('8006304', 'Oberursel-Weißkirchen/Steinbach', 'Oberursel (Taunus)', 'FWN', 50.173246, 8.586918, 93.3),
('8006306', 'Weiterstadt', 'Weiterstadt', 'FWI', 49.909706, 8.579385, 117.5),
('8006309', 'Weizern-Hopferau', 'Eisenberg', 'MWZH', 47.614593, 10.62046, 28.25),
('8006312', 'Welgesheim-Zotzenheim', 'Welgesheim', 'FWZ', 49.878575, 7.956653, 31.25),
('8006313', 'Welkers', 'Eichenzell', 'FWES', 50.480996, 9.722538, 24.25),
('8006315', 'Wellen (Mosel)', 'Wellen (Mosel)', 'SWN', 49.67266, 6.441322, 23.05),
('8006319', 'Wellingsbüttel', 'Hamburg', 'AWBS', 53.641327, 10.082825, 161.75),
('8006320', 'Kirchhundem-Welschen Ennest', 'Kirchhundem', 'EWSE', 51.04197, 8.00361, 44.65),
('8006321', 'Welschingen-Neuhausen', 'Engen', 'RWEL', 47.83403, 8.769216, 53.8),
('8006323', 'Welver', 'Welver', 'EWVE', 51.616253, 7.956653, 49.75),
('8006330', 'Wendisch Evern', 'Wendisch Evern', 'AWE', 53.217641, 10.462781, 16),
('8006331', 'Wendlingen (Neckar)', 'Wendlingen am Neckar', 'TWD', 48.672961, 9.373011, 147.25),
('8006336', 'Wennigsen (Deister)', 'Wennigsen', 'HWSN', 52.279628, 9.572167, 61.85),
('8006339', 'Werdohl', 'Werdohl', 'EWHL', 51.259485, 7.757544, 117.05),
('8006340', 'Werdorf', 'Aßlar', 'FWDF', 50.59289, 8.417191, 36.1),
('8006342', 'Werl', 'Werl', 'EWER', 51.558073, 7.914136, 61.75),
('8006346', 'Wernau (Neckar)', 'Wernau', 'TWER', 48.694247, 9.413898, 49),
('8006347', 'Wernberg', 'Wernberg', 'NWRB', 49.538931, 12.146226, 31.45),
('8006348', 'Werne (a d Lippe)', 'Werne (a. d. Lippe)', 'EWRN', 51.66925, 7.622934, 41.25),
('8006349', 'Wernfeld', 'Gemünden', 'NWFD', 50.026065, 9.725529, 33.2),
('8006353', 'Wertach-Haslach', 'Oy-Mittelberg', 'MWHA', 47.6289151, 10.4602504, 21),
('8006356', 'Wesel-Feldmark', 'Wesel', 'EWFK', 51.676658, 6.616308, 59.95),
('8006357', 'Wesselburen', 'Wesselburen', 'AWBU', 54.207179, 8.932718, 25.45),
('8006358', 'Wesseln', 'Bad Salzdetfurt- Wesseln', 'HWES', 52.081543, 10.034206, 23.4),
('8006359', 'Weßling (Oberbay)', 'Weßling (Oberbay)', 'MWS', 48.077374, 11.251768, 85.45),
('8006360', 'Westbarthausen', 'Borgholzhausen', 'EWBH', 52.096975, 8.232642, 26.95),
('8006361', 'Westbevern', 'Telgte-Westbevern', 'EWBV', 52.030984, 7.743702, 46.95),
('8006363', 'Westendorf', 'Westendorf', 'MWDF', 48.571845, 10.84337, 31.2),
('8006366', 'Westerham', 'Westerham', 'MWM', 47.903892, 11.828482, 37.25),
('8006367', 'Westerhausen', 'Melle', 'HWTH', 52.236324, 8.278625, 33.15),
('8006369', 'Westerland (Sylt)', 'Sylt/ OT Westerland', 'AWLA', 54.906839, 8.310925, 52.2),
('8006373', 'Westerstetten', 'Westerstetten', 'TWSH', 48.520195, 9.949281, 37.9),
('8006376', 'Westhausen', 'Westhausen', 'TWX', 48.881409, 10.183653, 32.65),
('8006378', 'Westheim (Schwab)', 'Neusäß', 'MWHS', 48.385991, 10.818233, 57.85),
('8006379', 'Westheim (Westf)', 'Marsberg', 'EWSM', 51.494589, 8.910255, 23.8),
('8006380', 'Westheim-Langendorf', 'Hammelburg', 'NWL', 50.125775, 9.932748, 20.65),
('8006383', 'Westönnen', 'Werl', 'EWN', 51.557529, 7.960952, 41.4),
('8006386', 'Wetter (Ruhr)', 'Wetter', 'EWET', 51.386413, 7.385915, 118.35),
('8006389', 'Wickede (Ruhr)', 'Wickede', 'EWIC', 51.493201, 7.869713, 57),
('8006390', 'Wicklesgreuth', 'Petersaurach', 'NWK', 49.310689, 10.71145, 66.6),
('8006391', 'Wickrath', 'Mönchengladbach', 'KWIC', 51.13277, 6.411505, 137.1),
('8006392', 'Wiebelskirchen', 'Neunkirchen', 'SWK', 49.371135, 7.175665, 46.8),
('8006401', 'Schwalmstadt-Wiera', 'Schwalmstadt-Wiera', 'FWRA', 50.881937, 9.136421, 30.6),
('8006402', 'Wieren', 'Wieren', 'HWRN', 52.892588, 10.655847, 38.85),
('8006403', 'Wiesau (Oberpf)', 'Wiesau', 'NWU', 49.911013, 12.191288, 41.95),
('8006404', 'Wiesbaden Ost', 'Wiesbaden', 'FWO', 50.041412, 8.256293, 144.75),
('8006407', 'Wiesbaden-Erbenheim', 'Wiesbaden', 'FWE', 50.054411, 8.295044, 130.55),
('8006408', 'Wiesbaden-Igstadt', 'Wiesbaden', 'FWIG', 50.08258, 8.325635, 66.6),
('8006409', 'Wiesbaden-Schierstein', 'Wiesbaden', 'FWS', 50.04759, 8.194603, 149.8),
('8006414', 'Wiesenfeld (b Coburg)', 'Meeder', 'NWDC', 50.301555, 10.911754, 20.05),
('8006416', 'Wieslensdorf', 'Obersulm-Wieslensdorf', 'TWID', 49.149785, 9.422118, 36),
('8006417', 'Wiesental', 'Waghäusel', 'RWI', 49.225458, 8.50239, 35.25),
('8006418', 'Wiesenthau', 'Wiesenthau', 'NWIE', 49.7136512, 11.1271977, 27.2),
('8006421', 'Wiesloch-Walldorf', 'Wiesloch', 'RWS', 49.291353, 8.664146, 211.45)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8006426', 'Wiesthal', 'Wiesthal', 'NWI', 50.016833, 9.441051, 35.45),
('8006432', 'Wildberg (Württ)', 'Wildberg', 'TWIB', 48.62528, 8.742947, 51.15),
('8006436', 'Wildeshausen', 'Wildeshausen', 'HWIH', 52.89782, 8.431422, 43.3),
('8006440', 'Wilferdingen-Singen', 'Remchingen', 'TWL', 48.953862, 8.572415, 81.6),
('8006441', 'Wilgartswiesen', 'Wilgartswiesen', 'RWSW', 49.209434, 7.883823, 33.25),
('8006445', 'Wilhelmshaven', 'Wilhelmshaven', 'HW', 53.518795, 8.114901, 103.95),
('8006448', 'Wilhermsdorf', 'Wilhermsdorf', 'NWHD', 49.4833981, 10.7252419, 25.7),
('8006449', 'Willebadessen', 'Willebadessen', 'HWBD', 51.621757, 9.011652, 18.25),
('8006454', 'Willmenrod', 'Willmenrod', 'FWLM', 50.539329, 7.985758, 24.25),
('8006455', 'Willmering', 'Willmering', 'NWIG', 49.246573, 12.670073, 12.8),
('8006456', 'Willsbach', 'Obersulm', 'TWLB', 49.142422, 9.358868, 60.15),
('8006459', 'Wilsenroth', 'Dornburg', 'FWTH', 50.531112, 8.032791, 26.45),
('8006460', 'Wilster', 'Wilster', 'AWIR', 53.926228, 9.383456, 28.15),
('8006461', 'Wiltingen (Saar)', 'Wiltingen', 'SWIG', 49.662641, 6.590462, 27.75),
('8006463', 'Wincheringen', 'Wincheringen', 'SWIN', 49.6087425, 6.40684247, 22.8),
('8006465', 'Nidderau-Windecken', 'Nidderau', 'FWIN', 50.225056, 8.876069, 55.5),
('8006466', 'Bielefeld-Windelsbleiche', 'Bielefeld', 'EWIL', 51.957007, 8.531378, 37.2),
('8006468', 'Winden (Pfalz)', 'Winden', 'RWND', 49.095452, 8.122479, 80.8),
('8006472', 'Windischeschenbach', 'Windischeschenbach', 'NWB', 49.794747, 12.16517, 30.9),
('8006473', 'Windsbach', 'Windsbach', 'NWIN', 49.249694, 10.825716, 17.25),
('8006475', 'Wingst', 'Wingst', 'AWG', 53.745047, 9.098158, 28.4),
('8006476', 'Winkelhaid', 'Winkelhaid', 'NWKH', 49.392946, 11.301035, 46.5),
('8006479', 'Winnenden', 'Winnenden', 'TWI', 48.879583, 9.39229, 194.85),
('8006481', 'Winningen (Mosel)', 'Winningen', 'SWI', 50.315424, 7.523208, 30.45),
('8006482', 'Winninghausen', 'Barsinghausen', 'HWIN', 52.323325, 9.436305, 38.6),
('8006483', 'Winnweiler', 'Winnweiler', 'SWNW', 49.570548, 7.855955, 45.1),
('8006484', 'Winsen (Luhe)', 'Winsen (Luhe)', 'AWI', 53.353839, 10.207691, 103.8),
('8006485', 'Winterbach (b Schorndorf)', 'Winterbach', 'TWIN', 48.798432, 9.480994, 73),
('8006486', 'Winterberg (Westf)', 'Winterberg', 'EWTB', 51.198585, 8.532408, 29.65),
('8006488', 'Winterhausen', 'Winterhausen', 'NWN', 49.7083751, 10.0118816, 33.6),
('8006489', 'Wintermoor', 'Schneverdingen', 'AWIM', 53.186138, 9.828536, 26.8),
('8006498', 'Wirges', 'Wirges', 'KWIR', 50.468396, 7.78521, 34.5),
('8006499', 'Wirtheim', 'Biebergemünd', 'FWIR', 50.225784, 9.258929, 42.1),
('8006501', 'Wissen (Sieg)', 'Wissen', 'EWIN', 50.782871, 7.739814, 81.8),
('8006503', 'Wissingen', 'Bissendorf', 'HWIS', 52.258211, 8.205047, 27.9),
('8006505', 'Wittbräucke', 'Herdecke', 'EWIK', 51.420173, 7.44591, 24.6),
('8006508', 'Mannheim-Handelshafen', 'Mannheim', 'RMHH', 49.492623, 8.453917, 92.25),
('8006509', 'Mannheim-Luzenberg', 'Mannheim', 'RMLB', 49.517201, 8.477775, 294.3),
('8006510', 'Witten-Annen Nord', 'Witten', 'EWIA', 51.44784, 7.375337, 95.45),
('8006511', 'Mannheim-Neckarstadt', 'Mannheim', 'RMNS', 49.503633, 8.459566, 127.25),
('8006513', 'Stuttgart Universität', 'Stuttgart', 'TSUN', 48.745837, 9.105398, 266.05),
('8006514', 'Essen-Holthausen', 'Essen', 'EEHH', 51.417711, 7.072649, 62.55),
('8006516', 'Alfter-Witterschlick', 'Alfter', 'KWIS', 50.689698, 7.026083, 71.7),
('8006517', 'Wittighausen', 'Wittighausen', 'TWIT', 49.618406, 9.846243, 26.05),
('8006520', 'Wittmund', 'Wittmund', 'HWTM', 53.579868, 7.788826, 23.25),
('8006524', 'Witzenhausen Nord', 'Witzenhausen', 'FWZN', 51.351556, 9.863079, 95.45),
('8006527', 'Witzwort', 'Witzwort', 'AWRT', 54.386097, 8.998558, 25.35),
('8006528', 'Darmstadt-Wixhausen', 'Darmstadt', 'FWX', 49.9308662, 8.64805073, 58.75),
('8006529', 'Wölfersheim-Södel', 'Wölfersheim', 'FWOE', 50.397335, 8.81622, 24.25),
('8006531', 'Wörth Zügelstraße', 'Wörth (Rhein)', 'RWRZ', 49.052992, 8.262363, 19.8),
('8006533', 'Wörnitzstein', 'Donauwörth', 'MWNS', 48.731977, 10.714478, 21.6),
('8006534', 'Wörrstadt', 'Wörrstadt', 'FWRR', 49.846251, 8.114712, 65.1),
('8006535', 'Wörsdorf', 'Idstein', 'FWOD', 50.244752, 8.249323, 53.2),
('8006536', 'Wörth (Rhein)-Mozartstraße', 'Wörth (Rhein)', 'RWRD', 49.055109, 8.251944, 80.3),
('8006537', 'Wörth (Isar)', 'Wörth an der Isar', 'MWTI', 48.624182, 12.332925, 26),
('8006541', 'Wohltorf', 'Wohltorf', 'AWLF', 53.520589, 10.278184, 76.95),
('8006544', 'Wolfach', 'Wolfach', 'RWO', 48.293665, 8.221849, 34.2),
('8006545', 'Wolfegg', 'Wolfegg', 'TWO', 47.824264, 9.808665, 23.45),
('8006546', 'Felsberg-Wolfershausen', 'Felsberg-Wolfershausen', 'FWON', 51.186552, 9.45006, 25.2),
('8006548', 'Wolfgang (Kr Hanau)', 'Hanau', 'FWFG', 50.123107, 8.957469, 67.25),
('8006550', 'Wolfratshausen', 'Wolfratshausen', 'MWO', 47.914424, 11.427201, 134.2),
('8006552', 'Wolfsburg Hbf', 'Wolfsburg', 'HWOB', 52.429498, 10.787784, 508.2),
('8006554', 'Wolfsmünster', 'Gräfendorf', 'NWM', 50.094508, 9.734893, 17.55),
('8006555', 'Wolfstein', 'Wolfstein', 'SWFS', 49.58428, 7.610287, 37.25),
('8006559', 'Wolterdingen (Han)', 'Soltau', 'AWOL', 53.0269419, 9.84527349, 29.05),
('8006561', 'Woltwiesche', 'Lengede', 'HWWI', 52.200754, 10.278999, 27.55),
('8006570', 'Wremen', 'Wremen', 'AWRE', 53.646987, 8.521275, 24.45),
('8006572', 'Wrist', 'Wrist', 'AWST', 53.932382, 9.748128, 51.85),
('8006575', 'Wülfrath-Aprath', 'Wülfrath', 'EWAP', 51.267886, 7.072023, 48.65),
('8006577', 'Würgendorf', 'Burbach', 'EWGD', 50.760013, 8.141766, 23.15),
('8006578', 'Würgendorf Ort', 'Burbach', 'EWGT', 50.756916, 8.126875, 23.15),
('8006581', 'Würzbach (Saar)', 'Blieskastel', 'SWB', 49.244182, 7.193441, 22.8),
('8006582', 'Würzburg Süd', 'Würzburg', 'NWS', 49.788193, 9.943503, 138),
('8006586', 'Würzburg-Zell', 'Würzburg', 'NWZ', 49.804938, 9.884593, 38.55),
('8006588', 'Wüstenselbitz', 'Helmbrechts', 'NWBZ', 50.218424, 11.709552, 19.1),
('8006590', 'Wulfen (Westf)', 'Dorsten-Wulfen', 'EWUF', 51.719189, 7.011578, 56.25),
('8006592', 'Wulften', 'Wulften', 'HWUL', 51.659403, 10.176026, 26.6),
('8006596', 'Wuppertal-Barmen', 'Wuppertal-Barmen', 'KWBA', 51.266972, 7.195159, 415.6),
('8006607', 'Wuppertal-Langerfeld', 'Wuppertal', 'KWL', 51.277866, 7.242298, 37.75),
('8006616', 'Wuppertal-Ronsdorf', 'Wuppertal-Ronsdorf', 'KWRO', 51.226476, 7.2156, 72.9),
('8006618', 'Wuppertal-Sonnborn', 'Wuppertal', 'KWSO', 51.240584, 7.096575, 96.3),
('8006619', 'Wuppertal-Steinbeck', 'Wuppertal', 'KWS', 51.250679, 7.14063, 120.6),
('8006620', 'Wuppertal-Unterbarmen', 'Wuppertal', 'KWU', 51.258929, 7.171212, 352.2),
('8006623', 'Wuppertal Zoologischer Garten', 'Wuppertal', 'KWZ', 51.243469, 7.10702, 258.7),
('8006624', 'Wurlitz', 'Rehau', 'NWLZ', 50.253194, 11.99001, 21),
('8006625', 'Wurmlingen Mitte', 'Wurmlingen', 'TWUM', 48.001755, 8.777842, 35.8),
('8006626', 'Wurmlingen Nord', 'Wurmlingen', 'TWUN', 48.008528, 8.775387, 21.6),
('8006627', 'Wustweiler', 'Illingen/Saar', 'SWU', 49.398897, 7.034824, 25.8),
('8006629', 'Wyhlen', 'Grenzach-Wyhlen', 'RWY', 47.546328, 7.690918, 75.3),
('8006630', 'Xanten', 'Xanten', 'KX', 51.65967, 6.445287, 53.05),
('8006634', 'Zapfendorf', 'Zapfendorf', 'NZA', 50.018291, 10.929894, 37.2),
('8006635', 'Zeil', 'Zeil', 'NZ', 50.005142, 10.598519, 32.5),
('8006641', 'Zell (Wiesental)', 'Zell im Wiesental', 'RZ', 47.705626, 7.849149, 36.35),
('8006642', 'Esslingen-Zell', 'Esslingen am Neckar', 'TEZL', 48.724328, 9.359389, 86.65),
('8006643', 'Bad König-Zell', 'Bad König', 'FZK', 49.720326, 8.994116, 24.75),
('8006644', 'Zell-Romrod', 'Romrod', 'FZR', 50.727164, 9.199797, 26.4),
('8006646', 'Mainhausen Zellhausen', 'Mainhausen', 'FZH', 50.016157, 8.969946, 16.8),
('8006648', 'Zeppelinheim', 'Neu Isenburg', 'FZEP', 50.036516, 8.605153, 56.9),
('8006659', 'Zieverich', 'Bergheim', 'KZI', 50.949276, 6.62574, 106.3),
('8006660', 'Zillendorf', 'Waldmünchen', 'NZF', 49.345477, 12.67324, 13.8),
('8006661', 'Zimmern bei Seckach', 'Seckach', 'RZIM', 49.430411, 9.371975, 28.25),
('8006662', 'Zimmern', 'Zimmern', 'TZI', 49.595355, 9.79051, 25.7),
('8006663', 'Zimmersrode', 'Neuental-Zimmersrode', 'FZM', 51.008144, 9.225195, 25.95),
('8006664', 'Zirndorf', 'Zirndorf', 'NZI', 49.443891, 10.958468, 154.15),
('8006666', 'Zirndorf Kneippallee', 'Zirndorf', 'NZIK', 49.450029, 10.945303, 59.15),
('8006667', 'Zollhaus Villingen-Schwenningen', 'Villingen-Schwenningen', 'RVLZ', 48.040888, 8.505997, 25.5),
('8006670', 'Zollhaus-Petersthal', 'Oy-Mittelberg', 'MZHP', 47.665825, 10.418038, 23),
('8006671', 'Zorneding', 'Zorneding', 'MZO', 48.089601, 11.832456, 71.65),
('8006672', 'Zotzenbach', 'Rimbach-Zotzenbach', 'RZT', 49.609367, 8.75322, 41.3),
('8006673', 'Euskirchen Zuckerfabrik', 'Euskirchen', 'KZU', 50.6571334, 6.81324005, 0),
('8006676', 'Züttlingen', 'Möckmühl-Züttlingen', 'TZU', 49.291657, 9.329117, 25.8),
('8006678', 'Zusenhofen', 'Oberkirch', 'RZHN', 48.544728, 8.018466, 28.35),
('8006679', 'Zuzenhausen', 'Zuzenhausen', 'RZUN', 49.297394, 8.821439, 32.9),
('8006680', 'Zweibrücken Hbf', 'Zweibrücken', 'SZW', 49.246805, 7.356643, 56.35),
('8006682', 'Zweibrücken-Rosengarten', 'Zweibrücken', 'SZWR', 49.25204, 7.378441, 22.2),
('8006684', 'Zwiesel (Bay)', 'Zwiesel', 'NZWL', 49.020941, 13.22638, 46.4),
('8006685', 'Zwieselau', 'Frauenau', 'NZWU', 49.00676, 13.276937, 21.65),
('8006686', 'Zwingenberg (Baden)', 'Zwingenberg (Baden)', 'RZW', 49.416029, 9.04283, 33.3),
('8006687', 'Zwingenberg (Bergstr)', 'Zwingenberg', 'FZW', 49.725902, 8.609119, 82.9),
('8006688', 'Unterschleißheim', 'Unterschleißheim', 'MUSM', 48.2737, 11.568628, 184.3),
('8006690', 'Frankfurt (Main) Galluswarte', 'Frankfurt am Main', 'FFGA', 50.10403, 8.64472, 455.15),
('8006691', 'Frankfurt (Main) Taunusanlage', 'Frankfurt am Main', 'FFTA', 50.113565, 8.668864, 447.9),
('8006692', 'Frankfurt (Main) Hauptwache', 'Frankfurt am Main', 'FHAU', 50.113926, 8.678947, 1023.8),
('8006696', 'München-Neuperlach Süd', 'München', 'MNPS', 48.088685, 11.645175, 283.05),
('8006698', 'Stuttgart Schwabstraße', 'Stuttgart', 'TSS', 48.770255, 9.156959, 413.35),
('8006699', 'Stuttgart Feuersee', 'Stuttgart', 'TSFS', 48.772768, 9.166273, 603.9),
('8006700', 'Stuttgart Stadtmitte', 'Stuttgart', 'TSMI', 48.776229, 9.172925, 836.15),
('8006704', 'Lübeck-Travemünde Skandinavienkai', 'Lübeck', 'ALTK', 53.950787, 10.854029, 74.2),
('8006705', 'Reeperbahn', 'Hamburg', 'ARES', 53.549668, 9.957668, 473.25),
('8006706', 'Königstraße', 'Hamburg', 'AKS', 53.547796, 9.944088, 351.05),
('8006707', 'Hann Münden', 'Hann Münden', 'FHMD', 51.412582, 9.658272, 89.35),
('8006709', 'Dorsten', 'Dorsten', 'EDRN', 51.658274, 6.9705, 172.7),
('8006710', 'Bochum-Hamme', 'Bochum', 'EBOH', 51.491486, 7.200935, 156.35),
('8006711', 'Bochum West', 'Bochum', 'EBOW', 51.481459, 7.211223, 561.55),
('8006712', 'Hagen-Wehringhausen', 'Hagen', 'EHGW', 51.353583, 7.452767, 85),
('8006713', 'Leverkusen Mitte', 'Leverkusen', 'KLMH', 51.031514, 6.991661, 437.15),
('8006714', 'Solingen Vogelpark', 'Solingen-Ohligs', 'KSV', 51.166711, 6.992398, 117.85),
('8006717', 'Vachendorf', 'Vachendorf', 'MVAD', 47.826814, 12.32188, 22.2),
('8006718', 'Wuppertal-Vohwinkel', 'Wuppertal', 'KWV', 51.234259, 7.071597, 342.85),
('8006719', 'Wuppertal-Oberbarmen', 'Wuppertal', 'KWO', 51.273839, 7.221483, 489.6),
('8006730', 'Neu-Ulm', 'Neu Ulm', 'MNM', 48.393039, 10.004823, 260.3),
('8006743', 'Stuttgart Neckarpark', 'Stuttgart', 'TSNS', 48.792173, 9.241595, 160.7),
('8006745', 'Straubing Ost', 'Straubing', 'NSTT', 48.876407, 12.592248, 24.6),
('8006749', 'Heimfeld', 'Hamburg', 'AHFS', 53.465481, 9.963187, 300.8),
('8006750', 'Neuwiedenthal', 'Hamburg', 'ANWS', 53.473059, 9.877434, 303.4),
('8007273', 'Wahlstedt', 'Wahlstedt', 'AWAH', 53.961223, 10.229575, 37.4),
('8007357', 'Urmersbach', 'Urmersbach', 'SURM', 50.255912, 7.13185, 18.85),
('8007441', 'Neidenstein', 'Neidenstein', 'RNST', 49.320237, 8.890152, 38.3),
('8007442', 'Waibstadt', 'Waibstadt', 'RWB', 49.300941, 8.919354, 72.85),
('8007443', 'Eschelbronn', 'Eschelbronn', 'RESN', 49.323982, 8.867796, 50.05),
('8007444', 'Helmstadt (Baden)', 'Helmstadt-Bargen', 'RHM', 49.320089, 8.97513, 41.2),
('8007445', 'Aglasterhausen', 'Aglasterhausen', 'RAG', 49.350097, 8.990838, 35.3),
('8007482', 'Miesenbach', 'Ramstein-Miesenbach', 'SRAM', 49.456368, 7.548373, 22.8),
('8007768', 'Norddeich Mole', 'Norden', 'HNDM', 53.624315, 7.158806, 30.75),
('8007790', 'Neumünster Stadtwald', 'Neumünster', 'ANSW', 54.08343, 9.962863, 60.4),
('8007856', 'Wilhermsdorf Mitte', 'Wilhermsdorf', 'NWDM', 49.47999, 10.716547, 27.65),
('8007857', 'Schaidt (Pf)', 'Wörth', 'RSAI', 49.061238, 8.079776, 35.6),
('8007858', 'Steinfeld (Pfalz)', 'Steinfeld', 'RSFL', 49.044675, 8.039369, 31.1),
('8007859', 'Kapsweyer', 'Kapsweyer', 'RKPW', 49.038878, 8.022177, 31.1),
('8007860', 'Schweighofen', 'Schweighofen', 'RSHF', 49.032686, 7.999224, 25.1),
('8007868', 'Lebach-Jabach', 'Lebach', 'SLCJ', 49.407169, 6.891561, 38.9),
('8010001', 'Adorf (Vogtl)', 'Adorf', 'DAD', 50.3243953, 12.2606778, 38.3),
('8010003', 'Altenburg', 'Altenburg', 'LA', 50.996648, 12.444019, 147.95),
('8010004', 'Angermünde', 'Angermünde', 'WA', 53.015221, 13.996361, 78.5),
('8010006', 'Arnsdorf (b Dresden)', 'Arnsdorf', 'DAF', 51.092807, 13.982212, 59.15),
('8010007', 'Arnstadt Hbf', 'Arnstadt', 'UA', 50.841939, 10.948262, 114.25),
('8010008', 'Leipzig Anger-Crottendorf', 'Leipzig', 'LACF', 51.3324325, 12.4205194, 89.05),
('8010009', 'Aschersleben Pbf', 'Aschersleben', 'LAL', 51.757122, 11.465689, 76.05),
('8010011', 'Auerbach (Vogtl) ob Bf', 'Auerbach', 'DAUO', 50.519136, 12.382054, 28.55),
('8010012', 'Auerbach (Vogtl) unt Bf', 'Auerbach', 'DAUU', 50.511722, 12.391421, 50.15),
('8010013', 'Baalberge', 'Baalberge', 'LBB', 51.763048, 11.784682, 42.7),
('8010014', 'Bad Blankenburg (Thüringerw)', 'Bad Blankenburg (Thür)', 'UBL', 50.682648, 11.275498, 55.2),
('8010016', 'Bad Doberan', 'Bad Doberan', 'WDO', 54.100004, 11.905335, 55.6),
('8010017', 'Bad Freienwalde (Oder)', 'Bad Freienwalde', 'WFW', 52.789933, 14.035751, 40.75),
('8010018', 'Bad Kleinen', 'Bad Kleinen', 'WK', 53.766974, 11.466925, 61.15),
('8010019', 'Bad Kösen', 'Bad Kösen', 'UKO', 51.130742, 11.718274, 85.65),
('8010020', 'Bad Langensalza', 'Bad Langensalza', 'ULS', 51.101701, 10.640671, 76.6),
('8010021', 'Bad Salzungen', 'Bad Salzungen', 'USZ', 50.8149107, 10.2294302, 58.95),
('8010022', 'Bad Schandau', 'Bad Schandau', 'DSA', 50.9192886, 14.1375375, 49.45),
('8010026', 'Bautzen', 'Bautzen', 'DBZ', 51.173097, 14.428735, 271.35),
('8010029', 'Beeskow', 'Beeskow', 'BBES', 52.177684, 14.250974, 35.6),
('8010031', 'Bad Belzig', 'Belzig', 'BBIG', 52.135969, 12.594981, 89.75),
('8010032', 'Berga-Kelbra', 'Berga', 'UBK', 51.4520614, 11.0148132, 30.6),
('8010033', 'Bergen auf Rügen', 'Bergen (Rügen)', 'WBG', 54.4205, 13.417821, 71.7),
('8010035', 'Berlin-Karlshorst', 'Berlin', 'BKH', 52.4797942, 13.5279465, 14),
('8010036', 'Berlin-Lichtenberg', 'Berlin', 'BLI', 52.5101355, 13.4966934, 820.45),
('8010040', 'Kürbitz', 'Weischlitz', 'DKUR', 50.462724, 12.069771, 37.8),
('8010041', 'Berlin-Schöneweide Pbf', 'Berlin', 'BSW', 52.455127, 13.509395, 827.85),
('8010043', 'Bernburg Hbf', 'Bernburg', 'LBG', 51.79612, 11.751455, 71.25),
('8010044', 'Berthelsdorf (Erzgeb)', 'Weißenborn/Erzgebirge', 'DBF', 50.875591, 13.363608, 12.8),
('8010046', 'Beucha', 'Brandis', 'LBEU', 51.32362, 12.573133, 46.65),
('8010047', 'Biederitz', 'Biederitz', 'LBZ', 52.15271, 11.716466, 55.5),
('8010048', 'Birkungen', 'Leinefelde-Worbis', 'UBKN', 51.366312, 10.330736, 17.15),
('8010049', 'Bischofswerda', 'Bischofswerda', 'DBW', 51.125585, 14.186144, 85.65),
('8010050', 'Bitterfeld', 'Bitterfeld-Wolfen', 'LBT', 51.622861, 12.31685, 135.95),
('8010051', 'Blankenberg (Meckl)', 'Blankenberg', 'WBL', 53.772305, 11.71529, 44.3),
('8010053', 'Blankenfelde (Kr Teltow-Fläming)', 'Blankenfelde', 'BBF', 52.337213, 13.415982, 117),
('8010054', 'Blankenheim (Kr Sangerhausen)', 'Blankenheim', 'UBM', 51.502781, 11.426004, 27.35),
('8010055', 'Bleicherode Ost', 'Bleicherode', 'UBD', 51.453175, 10.608882, 40.15),
('8010059', 'Borsdorf (Sachs)', 'Borsdorf', 'LBOR', 51.345705, 12.541165, 105.55),
('8010060', 'Brandenburg Hbf', 'Brandenburg an der Havel', 'LB', 52.400554, 12.566138, 196.75),
('8010061', 'Bretleben', 'Bretleben', 'UBR', 51.340743, 11.240839, 16.9),
('8010064', 'Britz', 'Britz', 'WBR', 52.873268, 13.821106, 49.15),
('8010066', 'Bützow', 'Bützow', 'WB', 53.837114, 11.998194, 61.7),
('8010067', 'Bufleben', 'Warza', 'UBF', 50.997681, 10.709057, 12.25),
('8010069', 'Calau (Niederlausitz)', 'Calau', 'BC', 51.738118, 13.97982, 59.35),
('8010070', 'Calbe (Saale) Ost', 'Calbe (Saale)', 'LCBO', 51.920693, 11.810527, 39.4),
('8010071', 'Calbe (Saale) West', 'Calbe (Saale)', 'LCBW', 51.905693, 11.758783, 27.8),
('8010072', 'Coswig (Bz Dresden)', 'Coswig', 'DCW', 51.12281, 13.579414, 130.35),
('8010073', 'Cottbus Hbf', 'Cottbus', 'BCS', 51.750957, 14.324162, 337.7),
('8010074', 'Cranzahl', 'Sehmatal', 'DCR', 50.511248, 12.993028, 13.75),
('8010076', 'Delitzsch unt Bf', 'Delitzsch', 'LDL', 51.525227, 12.345218, 132.85),
('8010077', 'Dessau Hbf', 'Dessau-Roßlau', 'LD', 51.839865, 12.234945, 89.45),
('8010078', 'Deuben (b Zeitz)', 'Deuben', 'LDB', 51.11053, 12.068913, 24.6),
('8010079', 'Doberlug-Kirchhain', 'Doberlug-Kirchhain', 'BDKO', 51.620576, 13.564241, 91.7),
('8010080', 'Döbeln Hbf', 'Döbeln', 'DDE', 51.126568, 13.094988, 92.3),
('8010081', 'Döllstädt', 'Döllstädt', 'UDST', 51.084886, 10.813398, 35.25),
('8010084', 'Gnadau', 'Gnadau', 'LGND', 51.979599, 11.78115, 26.35),
('8010085', 'Dresden Hbf', 'Dresden', 'DH', 51.040563, 13.732035, 762.45),
('8010086', 'Magdeburg-Rothensee', 'Magdeburg', 'LMR', 52.186756, 11.647915, 34.2),
('8010088', 'Dresden-Klotzsche', 'Dresden', 'DKT', 51.114667, 13.78911, 187.95),
('8010089', 'Dresden-Neustadt', 'Dresden', 'DN', 51.065899, 13.740701, 721.45),
('8010091', 'Dürrröhrsdorf', 'Dürrröhrsdorf-Dittersbach', 'DRR', 51.028138, 14.00738, 24.5),
('8010092', 'Ebersbach (Sachs)', 'Ebersbach', 'DEB', 51.004378, 14.578802, 53.35),
('8010093', 'Eberswalde Hbf', 'Eberswalde', 'WE', 52.834021, 13.797062, 186.95),
('8010094', 'Eibau', 'Eibau', 'DEIB', 50.986501, 14.64616, 23),
('8010095', 'Eilenburg', 'Eilenburg', 'LEG', 51.4518507, 12.6370132, 88.55),
('8010096', 'Eilsleben (b Magdeburg)', 'Eilsleben (b Magdeburg)', 'LEI', 52.150237, 11.215214, 30.65),
('8010097', 'Eisenach', 'Eisenach', 'UEI', 50.976922, 10.331986, 171.15),
('8010099', 'Elsterwerda', 'Elsterwerda', 'BEW', 51.459677, 13.516428, 72.5),
('8010100', 'Elsterwerda-Biehla', 'Elsterwerda', 'BEB', 51.472227, 13.519271, 47.85),
('8010101', 'Erfurt Hbf', 'Erfurt', 'UE', 50.972551, 11.038499, 650.45),
('8010102', 'Erfurt Nord', 'Erfurt', 'UEN', 51.003357, 11.029277, 229.45),
('8010103', 'Falkenberg (Elster)', 'Falkenberg (Elster)', 'LF', 51.58362, 13.247685, 66),
('8010105', 'Eisenach Opelwerk', 'Eisenach', 'UEIP', 50.979334, 10.283491, 24.75),
('8010106', 'Falkenstein (Vogtl)', 'Falkenstein', 'DFA', 50.4790562, 12.3610944, 54.3),
('8010108', 'Flöha', 'Flöha', 'DFL', 50.854355, 13.075152, 104.05),
('8010109', 'Flughafen BER - Terminal 5 (Schönefeld)', 'Schönefeld', 'BFHS', 52.391062, 13.51271, 266.55),
('8010110', 'Förtha (Kr Eisenach)', 'Gerstungen', 'UF', 50.938853, 10.262007, 27.15),
('8010111', 'Forst (Lausitz)', 'Forst', 'BFO', 51.738882, 14.637628, 34.25),
('8010113', 'Frankfurt (Oder)', 'Frankfurt (Oder)', 'BFP', 52.336416, 14.546496, 201.9),
('8010115', 'Freiberg (Sachs)', 'Freiberg', 'DFR', 50.908725, 13.344141, 172.4),
('8010116', 'Freital-Hainsberg', 'Freital', 'DFH', 50.988898, 13.637938, 45.3),
('8010117', 'Templin Stadt', 'Templin', 'WTV', 53.117131, 13.509241, 63.8),
('8010118', 'Fröttstädt', 'Fröttstädt', 'UFT', 50.930357, 10.573019, 41.9),
('8010119', 'Frose', 'Frose', 'LFE', 51.793636, 11.374843, 21.9),
('8010120', 'Fürstenwalde (Spree)', 'Fürstenwalde (Spree)', 'BFUW', 52.366858, 14.05964, 151.55),
('8010121', 'Geestgottberg', 'Geestgottberg', 'LGG', 52.955743, 11.736957, 19.8),
('8010122', 'Geithain', 'Geithain', 'LGH', 51.058217, 12.697455, 53.9),
('8010123', 'Genthin', 'Genthin', 'LGN', 52.40322, 12.157103, 46),
('8010124', 'Reinsdorf (b Artern)', 'Reinsdorf(Artern)', 'URD', 51.34227, 11.286051, 10.1),
('8010125', 'Gera Hbf', 'Gera', 'UG', 50.883421, 12.077092, 238.4),
('8010126', 'Gera Süd', 'Gera', 'UGS', 50.871159, 12.076443, 223),
('8010129', 'Glauchau (Sachs)', 'Glauchau', 'DGL', 50.828524, 12.548646, 104.75),
('8010130', 'Glauchau-Schönbörnchen', 'Glauchau', 'DGLS', 50.821057, 12.500671, 47.35),
('8010131', 'Görlitz', 'Görlitz', 'DG', 51.146767, 14.97908, 260.9),
('8010133', 'Jena-Göschwitz', 'Jena', 'UGW', 50.883942, 11.593537, 205.45),
('8010134', 'Gößnitz', 'Gößnitz', 'DGZ', 50.8932, 12.429301, 46.3),
('8010136', 'Gotha', 'Gotha', 'UGO', 50.93907, 10.712568, 202.55),
('8010137', 'Gräfenroda', 'Gräfenroda', 'UGD', 50.758894, 10.833007, 28.95),
('8010139', 'Greifswald', 'Greifswald', 'WGW', 54.092923, 13.370262, 102),
('8010140', 'Greiz', 'Greiz', 'UGR', 50.652974, 12.1944648, 71.1),
('8010141', 'Grevesmühlen', 'Grevesmühlen', 'WGV', 53.857468, 11.184712, 35.65),
('8010142', 'Grimmenthal', 'Grimmenthal', 'UGM', 50.532953, 10.450512, 54.6),
('8010144', 'Großbothen', 'Großbothen', 'DGR', 51.184007, 12.7591395, 29.4),
('8010145', 'Großheringen', 'Großheringen', 'UGH', 51.105981, 11.657745, 45.45),
('8010146', 'Großkorbetha', 'Großkorbetha', 'LGC', 51.267318, 12.022171, 53.1),
('8010150', 'Grunow (Niederlausitz)', 'Grunow/Dammendorf (Nieder', 'BGRU', 52.165074, 14.378843, 26.3),
('8010151', 'Güsen (Kr Genthin)', 'Elbe-Parey', 'LGSN', 52.33489, 11.977862, 33.3),
('8010152', 'Güsten', 'Güsten', 'LGT', 51.7930166, 11.6017664, 64.6),
('8010153', 'Güstrow', 'Güstrow', 'WG', 53.800597, 12.172836, 125.05),
('8010154', 'Güterglück', 'Güterglück', 'LGK', 51.993474, 11.986389, 42.15),
('8010155', 'Halle MESSE', 'Halle', 'LHME', 51.45476, 12.028041, 69.4),
('8010156', 'Hagenow Land', 'Hagenow-Land', 'WHL', 53.413582, 11.215695, 66.85),
('8010157', 'Halberstadt', 'Halberstadt', 'LHB', 51.899309, 11.073452, 137.8),
('8010158', 'Haldensleben', 'Haldensleben', 'LHL', 52.285034, 11.406106, 69.25),
('8010159', 'Halle (Saale) Hbf', 'Halle', 'LH', 51.477509, 11.987085, 797.35),
('8010160', 'Halle-Neustadt', 'Halle', 'LHN', 51.480056, 11.920632, 207.3),
('8010161', 'Eilenburg Ost', 'Eilenburg', 'LEGO', 51.463424, 12.667772, 41.15),
('8010162', 'Halle-Ammendorf', 'Halle', 'LHAD', 51.4241326, 11.9879133, 149.45),
('8010163', 'Heidenau', 'Heidenau', 'DHD', 50.981859, 13.857887, 121.8),
('8010166', 'Herlasgrün', 'Pöhl', 'DHN', 50.570936, 12.235424, 42),
('8010168', 'Hettstedt', 'Hettstedt', 'LHE', 51.636945, 11.513231, 46.85),
('8010169', 'Heudeber-Danstedt', 'Heudeber', 'LHR', 51.90474, 10.866495, 23.75),
('8010170', 'Hockeroda', 'Kaulsdorf', 'UHR', 50.59772, 11.434282, 19.75),
('8010171', 'Hosena', 'Senftenberg', 'BHC', 51.454706, 14.016105, 25.35),
('8010172', 'Hohenwulsch', 'Hohenwulsch', 'LHWU', 52.667319, 11.595136, 34.25),
('8010173', 'Holthusen', 'Pampow', 'WHO', 53.555831, 11.364809, 48.45),
('8010174', 'Horka Pbf', 'Horka', 'BHOR', 51.303985, 14.902088, 34.25),
('8010175', 'Neuruppin Rheinsberger Tor', 'Neuruppin', 'WNRR', 52.92957, 12.810799, 70.4),
('8010176', 'Hornstorf', 'Hornstorf', 'WHOR', 53.906688, 11.534673, 22.2),
('8010177', 'Hoyerswerda', 'Hoyerswerda', 'BHW', 51.432788, 14.231407, 53),
('8010178', 'Ilmenau', 'Ilmenau', 'UI', 50.684481, 10.923086, 60.8),
('8010179', 'Jatznick', 'Jatznick', 'WJK', 53.603062, 13.937671, 36.75),
('8010182', 'Jüterbog', 'Jüterbog', 'BJUE', 51.997509, 13.054353, 57.95),
('8010183', 'Sedlitz Ost', 'Senftenberg', 'BSEO', 51.553101, 14.055252, 71.4),
('8010184', 'Chemnitz Hbf', 'Chemnitz', 'DC', 50.839696, 12.930877, 732.05),
('8010185', 'Chemnitz Süd', 'Chemnitz', 'DCD', 50.8237663, 12.9261875, 336.25),
('8010186', 'Leipzig Karlsruher Straße', 'Leipzig', 'LKRS', 51.3172359, 12.2792709, 195.55),
('8010189', 'Küstrin-Kietz', 'Küstrin-Kietz', 'BKI', 52.568481, 14.607909, 32.85),
('8010191', 'Klostermansfeld', 'Benndorf', 'LKM', 51.574682, 11.491904, 23.45),
('8010193', 'Königs Wusterhausen', 'Königs Wusterhausen', 'BKW', 52.296635, 13.631472, 174.7),
('8010194', 'Könnern', 'Könnern', 'LKO', 51.674069, 11.779905, 46.05),
('8010195', 'Köthen', 'Köthen', 'LK', 51.751929, 11.989358, 226.7),
('8010196', 'Crossen a. d. Elster', 'Crossen', 'UKS', 50.96573, 11.984064, 28.25),
('8010198', 'Kühnhausen', 'Erfurt', 'UKU', 51.036371, 10.978069, 49.35),
('8010199', 'Lalendorf', 'Lalendorf', 'WLD', 53.755004, 12.386421, 23.3),
('8010201', 'Langhagen', 'Langhagen', 'WLG', 53.680936, 12.425217, 15.85),
('8010202', 'Lehndorf (Kr Altenburg)', 'Saara', 'DLH', 50.937827, 12.425806, 26),
('8010203', 'Leinefelde', 'Leinefelde', 'UL', 51.3888361, 10.3287578, 85.35),
('8010204', 'Klostermansfeld Randsiedlung', 'Klostermansfeld', 'LKMR', 51.59109, 11.498511, 0),
('8010205', 'Leipzig Hbf', 'Leipzig', 'LL', 51.3454712, 12.3820639, 893.95),
('8010206', 'Leipzig-Connewitz', 'Leipzig', 'LLC', 51.300717, 12.3863125, 221.15),
('8010207', 'Leipzig-Leutzsch', 'Leipzig', 'LLEL', 51.3540014, 12.303738, 181.55),
('8010208', 'Leipzig-Paunsdorf', 'Leipzig', 'LLPD', 51.3443, 12.444338, 245.5),
('8010209', 'Leipzig-Plagwitz', 'Leipzig', 'LLP', 51.32804, 12.32208, 160.3),
('8010210', 'Lietzow (Rügen)', 'Lietzow (Rügen)', 'WLI', 54.480965, 13.510002, 37.6),
('8010212', 'Löbau (Sachs)', 'Löbau', 'DL', 51.099447, 14.671941, 86.3),
('8010213', 'Löcknitz', 'Löcknitz', 'WLK', 53.4561, 14.215417, 20.95),
('8010214', 'Löwenberg (Mark)', 'Löwenberger Land-Löwenbe', 'WLO', 52.896801, 13.190055, 47.65),
('8010215', 'Ludwigsfelde', 'Ludwigsfelde', 'BLF', 52.298098, 13.267319, 101.8),
('8010216', 'Ludwigslust', 'Ludwigslust', 'WL', 53.334671, 11.494491, 93.05),
('8010217', 'Lübben (Spreewald)', 'Lübben', 'BLB', 51.939737, 13.877182, 92.4),
('8010220', 'Lübbenau (Spreewald)', 'Lübbenau', 'BLN', 51.862169, 13.9609, 80),
('8010222', 'Lutherstadt Wittenberg Hauptbahnhof', 'Lutherstadt Wittenberg', 'LW', 51.867811, 12.662285, 145.6),
('8010224', 'Magdeburg Hbf', 'Magdeburg', 'LM', 52.130349, 11.626891, 858.05),
('8010226', 'Magdeburg-Neustadt', 'Magdeburg', 'LMN', 52.148843, 11.641703, 372.9),
('8010227', 'Malchin', 'Malchin', 'WMA', 53.743417, 12.761041, 33),
('8010228', 'Markkleeberg-Großstädteln', 'Markkleeberg OT Großstädt', 'LMAG', 51.2624687, 12.3763293, 89.6),
('8010229', 'Mehltheuer', 'Mehltheuer', 'DMEH', 50.544312, 12.037091, 28.85),
('8010230', 'Meiningen', 'Meiningen', 'UM', 50.57407, 10.421205, 98.35),
('8010231', 'Meinsdorf', 'Dessau-Roßlau', 'LMEI', 51.903191, 12.256369, 24),
('8010232', 'Merseburg Hbf', 'Merseburg', 'LMG', 51.356889, 11.990551, 168.35),
('8010233', 'Michendorf', 'Michendorf', 'BMIP', 52.316344, 13.030688, 97.25),
('8010234', 'Mittelherwigsdorf (Sachs)', 'Mittelherwigsdorf', 'DMHD', 50.922794, 14.74128, 35.9),
('8010235', 'Mühlhausen (Thür)', 'Mühlhausen / Thüringen', 'UMH', 51.209193, 10.474041, 98.8),
('8010236', 'Müncheberg (Mark)', 'Müncheberg (Mark)', 'BMB', 52.524727, 14.100332, 33.9),
('8010238', 'Narsdorf', 'Narsdorf', 'LNA', 51.009141, 12.713023, 30.3),
('8010239', 'Nauen', 'Nauen', 'BNAU', 52.612696, 12.885559, 95),
('8010240', 'Naumburg (Saale) Hbf', 'Naumburg', 'UNM', 51.163071, 11.796984, 137.9),
('8010241', 'Neubrandenburg', 'Neubrandenburg', 'WN', 53.561831, 13.261465, 39.6),
('8010242', 'Neudietendorf', 'Neudietendorf', 'UND', 50.913898, 10.909685, 127.3),
('8010243', 'Neukieritzsch', 'Neukieritzsch', 'LNK', 51.150774, 12.412836, 60.5),
('8010244', 'Neumark (Sachs)', 'Neumark', 'DNM', 50.660171, 12.352828, 29.4),
('8010246', 'Neuruppin West', 'Neuruppin', 'WNR', 52.926244, 12.793888, 24.7),
('8010248', 'Neustadt (Dosse)', 'Neustadt (Dosse)', 'WNS', 52.852677, 12.450667, 40.2),
('8010249', 'Neustadt (Sachs)', 'Neustadt', 'DNE', 51.0213848, 14.2132455, 27.6),
('8010250', 'Neustrelitz Hbf', 'Neustrelitz', 'WNT', 53.359255, 13.074603, 84.6),
('8010253', 'Niederwiesa', 'Niederwiesa', 'DNR', 50.862616, 13.022852, 98.65),
('8010254', 'Nienhagen (b Halberstadt)', 'Nienhagen', 'LNHG', 51.951204, 11.170056, 51.45),
('8010255', 'Berlin Ostbahnhof', 'Berlin', 'BHF', 52.5104881, 13.4346807, 821.85),
('8010256', 'Nordhausen', 'Nordhausen', 'UN', 51.49292, 10.789249, 152.35),
('8010259', 'Oberoderwitz', 'Oderwitz', 'DOZ', 50.966028, 14.708569, 44.45),
('8010261', 'Oebisfelde', 'Oebisfelde', 'LOE', 52.439275, 10.983852, 41.6),
('8010264', 'Orlamünde', 'Orlamünde', 'UO', 50.775661, 11.544899, 43.1),
('8010266', 'Oschersleben (Bode)', 'Oschersleben (Bode)', 'LO', 52.030726, 11.22684, 77.15),
('8010267', 'Parchim', 'Parchim', 'WPM', 53.43032, 11.831265, 47.4),
('8010268', 'Pasewalk', 'Pasewalk', 'WP', 53.515353, 13.988875, 56.55),
('8010269', 'Pegau', 'Pegau', 'LPG', 51.165966, 12.241046, 39.15),
('8010272', 'Pirna', 'Pirna', 'DPI', 50.962623, 13.928881, 98.7),
('8010273', 'Plaaz', 'Plaaz', 'WPZ', 53.840457, 12.337716, 17.9),
('8010274', 'Plaue (Thür)', 'Plaue', 'UPL', 50.778393, 10.908698, 66.8),
('8010275', 'Plauen (Vogtl) ob Bf', 'Plauen', 'DP', 50.506163, 12.129419, 159.1),
('8010279', 'Potsdam Pirschheide', 'Potsdam', 'BPDP', 52.372667, 13.011243, 121.65),
('8010280', 'Potsdam Charlottenhof', 'Potsdam', 'BPDC', 52.3928, 13.036496, 314.5),
('8010281', 'Pratau', 'Wittenberg', 'LPT', 51.843256, 12.635964, 44.25),
('8010282', 'Prenzlau', 'Prenzlau', 'WPL', 53.321608, 13.866532, 78.75),
('8010284', 'Priemerburg', 'Güstrow', 'WPI', 53.795979, 12.223022, 49.45),
('8010285', 'Priestewitz', 'Priestewitz', 'DPR', 51.250602, 13.50912, 76.15),
('8010287', 'Pritzwalk', 'Pritzwalk', 'WPR', 53.145759, 12.184518, 47.9),
('8010288', 'Probstzella', 'Probstzella', 'UPR', 50.528231, 11.383568, 25.75),
('8010290', 'Quedlinburg', 'Quedlinburg', 'LQB', 51.785268, 11.153001, 57.55),
('8010291', 'Querfurt', 'Querfurt', 'LQ', 51.386919, 11.603697, 23.35),
('8010292', 'Radebeul Ost', 'Radebeul', 'DRB', 51.098294, 13.680163, 111.8),
('8010293', 'Radebeul-Kötzschenbroda', 'Radebeul', 'DRBK', 51.107615, 13.628693, 126.35),
('8010296', 'Rathenow', 'Rathenow', 'LRW', 52.59964, 12.35484, 72.9),
('8010297', 'Riesa', 'Riesa', 'DR', 51.309654, 13.287734, 129.7),
('8010299', 'Röblingen am See', 'Röblingen am See', 'LRN', 51.462603, 11.668535, 42.35),
('8010300', 'Rövershagen', 'Rövershagen', 'WRV', 54.175568, 12.247446, 40.35),
('8010301', 'Ronneburg (Thür)', 'Ronneburg (Thür)', 'DRON', 50.859555, 12.18172, 39.85),
('8010302', 'Roßlau (Elbe)', 'Roßlau (Elbe)', 'LR', 51.884612, 12.237262, 80.4),
('8010304', 'Rostock Hbf', 'Rostock', 'WR', 54.078246, 12.131079, 553.05),
('8010305', 'Rottenbach', 'Rottenbach', 'URTB', 50.6894539, 11.1699387, 40.2),
('8010306', 'Rudolstadt (Thür)', 'Rudolstadt (Thür)', 'UR', 50.7179313, 11.3388991, 77.8),
('8010307', 'Rudolstadt-Schwarza', 'Rudolstadt', 'URS', 50.691119, 11.328199, 71.65),
('8010308', 'Ruhland', 'Ruhland', 'BRU', 51.455319, 13.870004, 68.35),
('8010309', 'Saalfeld (Saale)', 'Saalfeld (Saale)', 'US', 50.6502734, 11.3745832, 139.55),
('8010310', 'Salzwedel', 'Salzwedel', 'LSW', 52.858113, 11.162035, 75.05),
('8010311', 'Sandersleben (Anh)', 'Sandersleben', 'LSL', 51.679063, 11.56002, 44.35),
('8010312', 'Sangerhausen', 'Sangerhausen', 'USG', 51.479891, 11.294515, 67.6),
('8010315', 'Schmalkalden', 'Schmalkalden', 'USM', 50.720181, 10.440504, 63.2),
('8010317', 'Schönberg (Vogtl)', 'Mehltheuer', 'DSB', 50.528427, 11.961259, 18.05),
('8010318', 'Schönebeck (Elbe)', 'Schönebeck (Elbe)', 'LSB', 52.018794, 11.733157, 139),
('8010321', 'Schönhausen (Elbe)', 'Schönhausen (Elbe)', 'LSH', 52.591254, 12.04008, 20.35),
('8010322', 'Schwaan', 'Schwaan', 'WSN', 53.939188, 12.117894, 36.25),
('8010324', 'Schwerin Hbf', 'Schwerin', 'WS', 53.634739, 11.407455, 414.9),
('8010325', 'Schwerin Görries', 'Schwerin', 'WSGN', 53.609373, 11.384935, 84.6),
('8010327', 'Senftenberg', 'Senftenberg', 'BSN', 51.526941, 14.003905, 76),
('8010328', 'Sömmerda', 'Sömmerda', 'USD', 51.1649544, 11.127584, 55.85),
('8010329', 'Sondershausen', 'Sondershausen', 'USH', 51.370054, 10.849193, 73.65)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8010330', 'Spremberg', 'Spremberg', 'BSP', 51.574757, 14.397498, 45.7),
('8010331', 'St Egidien', 'St Egidien', 'DEG', 50.789568, 12.622556, 53.9),
('8010332', 'Staßfurt', 'Staßfurt', 'LSF', 51.851258, 11.587898, 68.6),
('8010333', 'Steinpleis', 'Werdau', 'DSPH', 50.708976, 12.394074, 41.05),
('8010334', 'Stendal Hbf', 'Stendal', 'LS', 52.594723, 11.854412, 142.25),
('8010335', 'Stendal-Stadtsee', 'Stendal', 'LSS', 52.606837, 11.836728, 29.4),
('8010336', 'Plauen (Vogtl)-Straßberg', 'Plauen', 'DSRB', 50.480212, 12.092312, 25.2),
('8010337', 'Stollberg (Sachs)', 'Stollberg', 'DSTO', 50.70931, 12.773549, 62.65),
('8010338', 'Stralsund Hbf', 'Stralsund', 'WSR', 54.308626, 13.077321, 165.15),
('8010339', 'Strasburg (Uckerm)', 'Strasburg (Uckerm)', 'WSB', 53.515101, 13.745272, 29.15),
('8010341', 'Strausberg', 'Strausberg', 'BST', 52.5320832, 13.8334984, 107.7),
('8010342', 'Straußfurt', 'Straußfurt', 'USF', 51.1638981, 10.9874654, 31.75),
('8010343', 'Stumsdorf', 'Zörbig', 'LSTF', 51.616234, 12.066859, 36.8),
('8010345', 'Suhl', 'Suhl', 'USL', 50.605145, 10.682826, 150.55),
('8010347', 'Templin', 'Templin', 'WT', 53.112345, 13.491481, 28.8),
('8010348', 'Teterow', 'Teterow', 'WTE', 53.768437, 12.577966, 35.15),
('8010349', 'Teuchern', 'Teuchern', 'UTEU', 51.133858, 12.016542, 33.95),
('8010350', 'Themar', 'Themar', 'UTH', 50.506715, 10.617521, 28.25),
('8010351', 'Torgau', 'Torgau', 'LTG', 51.563036, 12.991134, 84.25),
('8010352', 'Triptis', 'Triptis', 'UTR', 50.740882, 11.872173, 25.3),
('8010353', 'Luckau-Uckro', 'Luckau', 'BUK', 51.852121, 13.60784, 25.15),
('8010354', 'Unterlemnitz', 'Bad Lobenstein', 'UUTL', 50.469342, 11.623841, 15.6),
('8010355', 'Velgast', 'Velgast', 'WV', 54.277316, 12.803137, 39.1),
('8010357', 'Guben', 'Guben', 'BGU', 51.957203, 14.706775, 60.95),
('8010359', 'Waldheim', 'Waldheim', 'DWA', 51.0758187, 13.0139226, 46.9),
('8010361', 'Waren (Müritz)', 'Waren (Müritz)', 'WWR', 53.521512, 12.680678, 48.25),
('8010364', 'Wegeleben', 'Wegeleben', 'LWEG', 51.871583, 11.168551, 34.2),
('8010365', 'Weida', 'Weida', 'UWE', 50.785919, 12.0622426, 40.9),
('8010366', 'Weimar', 'Weimar', 'UWM', 50.991487, 11.326458, 274.9),
('8010367', 'Weischlitz', 'Weischlitz', 'DWS', 50.448105, 12.060517, 32.15),
('8010368', 'Weißenfels', 'Weißenfels', 'UW', 51.204615, 11.970926, 153.2),
('8010370', 'Weißwasser (Oberlausitz)', 'Weißwasser', 'BWW', 51.505442, 14.638027, 46.75),
('8010371', 'Werbig', 'Seelow', 'BWR', 52.564622, 14.407278, 27.4),
('8010372', 'Werdau', 'Werdau', 'DWR', 50.7266423, 12.3672795, 74.85),
('8010373', 'Werder (Havel)', 'Werder (Havel)', 'BWE', 52.392939, 12.926189, 103.75),
('8010374', 'Wernigerode Hbf', 'Wernigerode', 'LWD', 51.840254, 10.788805, 121.15),
('8010375', 'Wernshausen', 'Wernshausen', 'UWH', 50.72124, 10.353606, 43.2),
('8010376', 'Wiesenburg (Mark)', 'Wiesenburg (Mark)', 'BWG', 52.098825, 12.431213, 27.9),
('8010377', 'Potsdam Park Sanssouci', 'Potsdam', 'BWP', 52.394108, 13.014512, 196.05),
('8010378', 'Wilhelmshorst', 'Michendorf', 'BWHO', 52.331486, 13.067447, 69.2),
('8010380', 'Wilthen', 'Wilthen', 'DWT', 51.09328, 14.391502, 45.35),
('8010381', 'Wismar', 'Wismar', 'WWI', 53.896837, 11.469433, 95.2),
('8010382', 'Wittenberge', 'Wittenberge', 'WW', 53.003115, 11.762871, 85.15),
('8010383', 'Wittgensdorf ob Bf', 'Chemnitz', 'DWIO', 50.882771, 12.841365, 31.35),
('8010384', 'Wittstock (Dosse)', 'Wittstock/Dosse', 'WWK', 53.160621, 12.478911, 38.2),
('8010385', 'Wolkramshausen', 'Wolkramshausen', 'UWK', 51.440021, 10.745663, 57.4),
('8010386', 'Wriezen', 'Wriezen', 'BWRZ', 52.715433, 14.140239, 30.6),
('8010387', 'Wünschendorf (Elster)', 'Wünschendorf (Elster)', 'UWF', 50.797633, 12.097672, 23.55),
('8010388', 'Wüstenbrand', 'Hohenstein-Ernstthal', 'DWD', 50.805483, 12.756417, 49.95),
('8010389', 'Wustermark', 'Wustermark', 'BWUS', 52.551851, 12.939728, 64.3),
('8010390', 'Zeitz', 'Zeitz', 'LZ', 51.056452, 12.131488, 96.25),
('8010391', 'Zella-Mehlis', 'Zella-Mehlis', 'UZL', 50.646721, 10.674124, 90.2),
('8010393', 'Zittau', 'Zittau', 'DZ', 50.904461, 14.805774, 117.8),
('8010395', 'Zossen', 'Zossen', 'BZO', 52.218923, 13.438571, 71.35),
('8010396', 'Züssow', 'Züssow', 'WZS', 53.973879, 13.548191, 35),
('8010397', 'Zwickau (Sachs) Hbf', 'Zwickau', 'DZW', 50.714668, 12.474716, 227.5),
('8010398', 'Zwotental', 'Zwota', 'DZA', 50.36207, 12.363835, 18.6),
('8010399', 'Fürstenberg (Havel)', 'Fürstenberg Havel', 'WF', 53.186784, 13.139273, 33.35),
('8010400', 'Neukirch (Lausitz) West', 'Neukirch', 'DNKW', 51.0842979, 14.2706555, 15),
('8010403', 'Berlin-Charlottenburg', 'Berlin', 'BCHB', 52.5042126, 13.3023298, 924.5),
('8010404', 'Berlin-Spandau', 'Berlin', 'BSPA', 52.5346481, 13.1968975, 821.6),
('8010405', 'Berlin-Wannsee', 'Berlin', 'BWS', 52.4209723, 13.1795275, 386.45),
('8010406', 'Berlin Zoologischer Garten', 'Berlin', 'BZOO', 52.507277, 13.331992, 876.05),
('8011003', 'Ahrensfelde', 'Berlin', 'BAF', 52.571375, 13.565154, 135.5),
('8011004', 'Ahrensfelde Friedhof', 'Ahrensfelde', 'BAFR', 52.580882, 13.573316, 32.4),
('8011005', 'Ahrensfelde Nord', 'Ahrensfelde', 'BAFN', 52.590685, 13.581985, 23.4),
('8011011', 'Alt Hüttendorf', 'Althüttendorf', 'WAHU', 52.957591, 13.783574, 23.55),
('8011014', 'Alt Rosenthal', 'Vierlinden', 'BARO', 52.550403, 14.278627, 14.4),
('8011016', 'Altdöbern', 'Luckaitztal', 'BAD', 51.65278, 14.009236, 30.35),
('8011017', 'Altefähr', 'Altefähr', 'WAF', 54.322927, 13.14101, 28.8),
('8011018', 'Altenbach', 'Bennewitz', 'LALT', 51.355868, 12.682324, 37.15),
('8011019', 'Kurort Altenberg (Erzgeb)', 'Altenberg', 'DAG', 50.766298, 13.753634, 14.9),
('8011025', 'Altentreptow', 'Altentreptow', 'WATR', 53.692233, 13.242713, 22.65),
('8011027', 'Altenwillershagen', 'Altenwillershagen', 'WALW', 54.259406, 12.572818, 13.2),
('8011028', 'Altersbach', 'Altersbach', 'UACH', 50.70064, 10.544522, 24.35),
('8011029', 'Ammern', 'Mühlhausen (Thür)', 'UAMM', 51.233346, 10.458086, 16.2),
('8011031', 'Althof', 'Bad Doberan', 'WAH', 54.090442, 11.922341, 31),
('8011033', 'Altmittweida', 'Altmittweida', 'DAMD', 50.9687044, 12.9596454, 38.45),
('8011034', 'Altranft', 'Bad Freienwalde (Oder)', 'BART', 52.763368, 14.082107, 49.5),
('8011038', 'Amsdorf', 'Amsdorf', 'LAMS', 51.463561, 11.71979, 21.9),
('8011039', 'Amtshainersdorf', 'Sebnitz - Amtshainersdorf', 'DAMH', 50.966322, 14.232364, 13.15),
('8011041', 'Berlin-Lichterfelde Ost', 'Berlin', 'BLIH', 52.429451, 13.328556, 363.7),
('8011042', 'Angern-Rogätz', 'Angern', 'LANG', 52.338464, 11.759535, 25.75),
('8011043', 'Angersdorf', 'Angersdorf', 'LAG', 51.460407, 11.903139, 57.95),
('8011044', 'Anklam', 'Anklam', 'WAK', 53.856102, 13.701827, 33.6),
('8011046', 'Berlin-Karow', 'Berlin', 'BKAR', 52.614884, 13.469204, 184.75),
('8011048', 'Annaburg', 'Annaburg', 'LAB', 51.72868, 13.032757, 29.55),
('8011051', 'Apolda', 'Apolda', 'UAP', 51.03094, 11.526136, 75.1),
('8011053', 'Arensdorf (b Köthen)', 'Köthen (Anhalt)', 'LAF', 51.709511, 12.007416, 24),
('8011054', 'Arenshausen', 'Arenshausen', 'UAR', 51.3750554, 9.96855855, 15.25),
('8011055', 'Arnstadt Süd', 'Arnstadt', 'UASD', 50.831084, 10.954958, 80.9),
('8011057', 'Auehütte', 'Schmalkalden', 'UAE', 50.719672, 10.416666, 51.4),
('8011058', 'Jena Saalbf', 'Jena', 'UJS', 50.93692, 11.593783, 134.05),
('8011059', 'Auerbach (Vogtl) Hp', 'Auerbach', 'DAUH', 50.506955, 12.379204, 27.9),
('8011064', 'Blumberg-Rehhahn', 'Ahrensfelde', 'BAHH', 52.596621, 13.591948, 23.4),
('8011065', 'Bachfeld', 'Bachfeld', 'UB', 50.405772, 10.982451, 14.4),
('8011066', 'Bad Berka', 'Bad Berka', 'UBB', 50.896138, 11.28155, 45.1),
('8011067', 'Bad Berka Zeughausplatz', 'Bad Berka', 'UBBZ', 50.900441, 11.280095, 43.45),
('8011068', 'Bad Brambach', 'Bad Brambach', 'DBM', 50.217587, 12.311414, 17.55),
('8011071', 'Bad Dürrenberg', 'Bad Dürrenberg', 'LDBG', 51.305165, 12.071053, 81.35),
('8011072', 'Bad Elster', 'Bad Elster', 'DBEL', 50.296672, 12.256286, 36.25),
('8011074', 'Bad Köstritz', 'Bad Köstritz', 'UBKZ', 50.93159, 12.028452, 39.5),
('8011077', 'Bad Lausick', 'Bad Lausick', 'LBLS', 51.143803, 12.648695, 101),
('8011078', 'Bad Liebenwerda', 'Bad Liebenwerda', 'BBLW', 51.518401, 13.40293, 54.1),
('8011079', 'Bad Saarow', 'Bad Saarow-Pieskow', 'BBSP', 52.293253, 14.064929, 33.6),
('8011085', 'Bad Sulza', 'Bad Sulza', 'UBS', 51.094767, 11.634595, 38.4),
('8011088', 'Bad Wilsnack', 'Bad Wilsnack', 'WWIL', 52.960229, 11.949344, 36.45),
('8011091', 'Bärenhecke-Johnsbach', 'Glashütte-Bärenhecke', 'DBJ', 50.827163, 13.772021, 23.7),
('8011093', 'Bärenklau', 'Oberkrämer-Bärenklau', 'BBKL', 52.704043, 13.143526, 27.15),
('8011095', 'Bärenstein (b Glashütte/Sachs)', 'Kurort Altenberg-Bärenst', 'DBAG', 50.809728, 13.794728, 23.7),
('8011097', 'Bagenz', 'Neuhausen/Spree', 'BBG', 51.654888, 14.426908, 26.9),
('8011098', 'Bahnsdorf', 'Neu-Seeland', 'BBO', 51.581745, 14.112288, 17.8),
('8011100', 'Baitz', 'Brück', 'BBAI', 52.164149, 12.685111, 35.9),
('8011102', 'Berlin Gesundbrunnen', 'Berlin', 'BGB', 52.548963, 13.388513, 954.9),
('8011103', 'Balgstädt', 'Balgstädt', 'UBGS', 51.208295, 11.738454, 21),
('8011106', 'Ballstädt (Kr Gotha)', 'Ballstädt', 'UBAS', 51.04075, 10.707666, 17.75),
('8011111', 'Barleben', 'Barleben', 'LBAR', 52.208945, 11.620875, 27.25),
('8011112', 'Barleber See', 'Barleben', 'LBAS', 52.214328, 11.640852, 24.75),
('8011113', 'Berlin Südkreuz', 'Berlin', 'BPAF', 52.475047, 13.365319, 909.3),
('8011115', 'Barthmühle', 'Pöhl', 'DBAM', 50.557957, 12.163681, 13.2),
('8011116', 'Baruth (Mark)', 'Baruth (Mark)', 'BBA', 52.057916, 13.511963, 24.75),
('8011118', 'Berlin Potsdamer Platz', 'Berlin', 'BPOF', 52.509379, 13.375988, 863.15),
('8011119', 'Bebitz', 'Könnern', 'LBBZ', 51.724136, 11.763967, 2.8),
('8011125', 'Beetz-Sommerfeld', 'Kremmen-Beetz', 'WBES', 52.804259, 13.022086, 27.4),
('8011131', 'Beilrode', 'Beilrode', 'LBEI', 51.571005, 13.064935, 47.2),
('8011132', 'Belgershain', 'Belgershain', 'LBGH', 51.233947, 12.542785, 30.3),
('8011133', 'Belleben', 'Könnern', 'LBLL', 51.673603, 11.633376, 25.55),
('8011138', 'Bennungen', 'Bennungen', 'UBEN', 51.464006, 11.122989, 22.1),
('8011139', 'Benshausen', 'Benshausen', 'UBH', 50.657009, 10.602208, 34.6),
('8011140', 'Bentwisch', 'Bentwisch', 'WBE', 54.117193, 12.210506, 22.75),
('8011144', 'Berga (Elster)', 'Berga/Elster', 'UBGE', 50.747189, 12.158865, 30.2),
('8011149', 'Bergsdorf', 'Zehdenick', 'WBER', 52.936565, 13.260794, 29.6),
('8011150', 'Bergwitz', 'Kemberg', 'LBWZ', 51.803696, 12.576213, 23.4),
('8011154', 'Berkenbrück', 'Berkenbrück', 'BBKR', 52.35719, 14.165217, 28.4),
('8011155', 'Alexanderplatz', 'Berlin', 'BALE', 52.521481, 13.410961, 972.85),
('8011160', 'Berlin Hauptbahnhof', 'Berlin', 'BHBF', 52.525592, 13.369545, 1053),
('8011162', 'Ostkreuz', 'Berlin', 'BOK', 52.503037, 13.469105, 1100.7),
('8011167', 'Jungfernheide', 'Berlin', 'BJUF', 52.530276, 13.299437, 784.9),
('8011169', 'Bernburg-Strenzfeld', 'Bernburg', 'LBGS', 51.819892, 11.717645, 19.75),
('8011170', 'Bernburg-Waldau Hp', 'Bernburg', 'LBGW', 51.805781, 11.723312, 23.25),
('8011172', 'Bernterode', 'Bernterode', 'UBE', 51.405465, 10.479945, 18.8),
('8011173', 'Bestensee', 'Bestensee', 'BBST', 52.242129, 13.63492, 33.3),
('8011177', 'Beuna (Geiseltal)', 'Beuna (Geiseltal)', 'LBEN', 51.3228096, 11.9627622, 42),
('8011178', 'Beuren', 'Leinefelde-Worbis', 'UBEU', 51.377127, 10.279034, 18.6),
('8011179', 'Beutersitz', 'Uebigau-Wahrenbrück', 'BBE', 51.590359, 13.360724, 17),
('8011181', 'Beyendorf', 'Magdeburg', 'LBYD', 52.061145, 11.63105, 31.05),
('8011183', 'Bibra', 'Bibra', 'UBA', 50.468757, 10.444326, 19.55),
('8011184', 'Biendorf', 'Biendorf', 'LBF', 51.756861, 11.856411, 26.65),
('8011185', 'Bienenmühle', 'Bienenmühle', 'DBIE', 50.740399, 13.528533, 16.2),
('8011187', 'Biesenrode', 'Mansfeld', 'LBSR', 51.6039785, 11.3850921, 1.25),
('8011188', 'Biesenthal', 'Biesenthal', 'WBT', 52.755415, 13.674665, 31.6),
('8011190', 'Bindfelde', 'Stendal', 'LBIF', 52.584561, 11.898035, 24.9),
('8011191', 'Ostseebad Binz', 'Binz', 'WBI', 54.404819, 13.600507, 34.05),
('8011199', 'Bischheim-Gersdorf', 'Haselbachtal', 'DBH', 51.2284148, 14.0455163, 26.55),
('8011201', 'Flughafen BER - Terminal 1-2', 'Schönefeld', 'BFBB', 52.3648038, 13.5119498, 236.75),
('8011205', 'Blankensee (Meckl)', 'Blankensee (Meckl)', 'WBLS', 53.408174, 13.262907, 13.8),
('8011206', 'Blankenstein (Saale)', 'Blankenstein (Saale)', 'UBN', 50.4011392, 11.6980603, 9.4),
('8011208', 'Blechhammer (Thür)', 'Oberland am Rennsteig', 'UBHA', 50.396834, 11.203156, 24.75),
('8011210', 'Blönsdorf', 'Niedergörsdorf', 'LBD', 51.95541, 12.895568, 16.3),
('8011211', 'Blumberg (b Berlin)', 'Ahrensfelde', 'BBLU', 52.605234, 13.611772, 28.15),
('8011213', 'Blumenhagen', 'Blumenhagen', 'WBLK', 53.528329, 13.87204, 25.7),
('8011215', 'Bobitz', 'Bobitz', 'WBO', 53.804534, 11.3628, 16.75),
('8011219', 'Bodenrode', 'Bodenrode', 'UBOD', 51.393528, 10.20855, 20.45),
('8011222', 'Böhlen Werke', 'Böhlen', 'LBWE', 51.184702, 12.384024, 65.85),
('8011226', 'Börnecke (Harz)', 'Blankenburg (Harz)', 'LBOK', 51.81968, 10.995759, 24.85),
('8011228', 'Bösdorf (Sachs-Anh)', 'Bösdorf', 'LBOE', 52.422099, 11.064149, 19.4),
('8011230', 'Boizenburg (Elbe)', 'Boizenburg/ Elbe', 'WBZ', 53.378061, 10.754279, 46.65),
('8011238', 'Borkheide', 'Borkheide', 'BBK', 52.230775, 12.854413, 50.05),
('8011242', 'Borna (b Leipzig)', 'Borna', 'LBL', 51.117926, 12.486291, 67.1),
('8011248', 'Brahlstorf', 'Brahlstorf', 'WBRH', 53.364421, 10.951992, 38.85),
('8011250', 'Brand Tropical Islands', 'Halbe OT Brand', 'BBRA', 52.029953, 13.72149, 56.85),
('8011252', 'Brandenburg-Altstadt', 'Brandenburg an der Havel', 'LBA', 52.4117, 12.530347, 25.7),
('8011255', 'Braunsbedra', 'Braunsbedra', 'LBS', 51.288781, 11.884594, 38.05),
('8011256', 'Braunsbedra Ost', 'Braunsbedra', 'LBSO', 51.2899662, 11.9026834, 35.6),
('8011257', 'Braunsdorf-Lichtenwalde', 'Niederwiesa', 'DBDL', 50.879776, 13.011854, 22.2),
('8011258', 'Breddin', 'Breddin', 'WBDN', 52.886047, 12.224216, 27.85),
('8011260', 'Brehna', 'Brehna', 'LBN', 51.5543842, 12.2217536, 62.75),
('8011264', 'Breitendorf', 'Hochkirch-Breitendorf', 'DBTD', 51.138652, 14.622726, 22.2),
('8011265', 'Breitungen (Werra)', 'Breitungen/Werra', 'UBRT', 50.752475, 10.32223, 29.05),
('8011267', 'Breternitz', 'Kaulsdorf OT Breteritz', 'UBZ', 50.616311, 11.405863, 22.2),
('8011269', 'Briesen (Mark)', 'Briesen (Mark)', 'BBSN', 52.34653, 14.280635, 27.8),
('8011270', 'Broderstorf', 'Broderstorf', 'WBTF', 54.078916, 12.262763, 32.35),
('8011271', 'Brück (Mark)', 'Brück', 'BBRK', 52.186795, 12.758467, 54.65),
('8011277', 'Brunau-Packebusch', 'Brunau-Packebusch', 'LBRP', 52.751274, 11.484586, 23.85),
('8011281', 'Buchenhorst', 'Velgast', 'WBUH', 54.268211, 12.712682, 13.2),
('8011282', 'Buchholz (Zauche)', 'Niemegk', 'BBUZ', 52.167574, 12.922416, 21.1),
('8011284', 'Buckow (b Beeskow)', 'Rietz-Neuendorf', 'BBUW', 52.188179, 14.169507, 27.05),
('8011290', 'Bülzig', 'Zahna-Elster OT Bülzig', 'LBZG', 51.894894, 12.752715, 31.95),
('8011293', 'Burg Stargard (Meckl)', 'Burg Stargard (Meckl)', 'WBSG', 53.49959, 13.303225, 24.15),
('8011294', 'Burg (b Magdeburg)', 'Burg', 'LBU', 52.274406, 11.840356, 52.7),
('8011296', 'Burgkemnitz', 'Burgkemnitz', 'LBGK', 51.688818, 12.407167, 19.95),
('8011297', 'Burgstädt', 'Burgstädt', 'DBU', 50.915817, 12.812707, 82.3),
('8011298', 'Burkhardswalde-Maxen', 'Müglitztal-Burkhardswalde', 'DBWD', 50.9251456, 13.8383692, 25.45),
('8011302', 'Buschow', 'Märkisch Luch OT Buschow', 'LBOW', 52.592203, 12.628996, 17.85),
('8011304', 'Buttstädt', 'Buttstädt', 'UBU', 51.126995, 11.418412, 35.2),
('8011306', 'Berlin-Friedrichstraße', 'Berlin', 'BFRI', 52.520373, 13.3872056, 1097.1),
('8011307', 'Cammin (Meckl)', 'Cammin (Meckl)', 'WCA', 53.439035, 13.299645, 13.8),
('8011308', 'Caputh-Geltow', 'Schwielowsee OT Caputh', 'BCAP', 52.350295, 12.984406, 67.05),
('8011311', 'Casekow', 'Casekow', 'WCW', 53.213614, 14.208187, 16.4),
('8011312', 'Crossen Ort', 'Crossen', 'UKSO', 50.974715, 11.9819, 42.65),
('8011314', 'Chorin', 'Chorin', 'WCOK', 52.90354, 13.869714, 27.3),
('8011315', 'Clausnitz', 'Rechenberg-Bienenmühle', 'DCL', 50.755842, 13.4986, 10.45),
('8011318', 'Cottbus-Sandow', 'Cottbus', 'BCSO', 51.755177, 14.353704, 68.95),
('8011319', 'Coschen', 'Neißemünde', 'BCO', 52.019844, 14.718167, 26.1),
('8011320', 'Cossebaude', 'Dresden-Cossebaude', 'DCB', 51.0850426, 13.6321235, 40.75),
('8011322', 'Coswig (Anh)', 'Coswig (Anhalt)', 'LCW', 51.888002, 12.457625, 71.55),
('8011323', 'Calbe (Saale) Stadt', 'Calbe (Saale)', 'LCBS', 51.913879, 11.776342, 27.4),
('8011325', 'Crimmitschau', 'Crimmitschau', 'DCU', 50.815068, 12.392986, 45.85),
('8011326', 'Crivitz', 'Crivitz', 'WCZ', 53.572518, 11.645071, 64.85),
('8011334', 'Dabendorf', 'Zossen', 'BDAB', 52.237332, 13.43729, 57.95),
('8011335', 'Dachrieden', 'Unstruttal', 'UDA', 51.2695208, 10.4423225, 23.75),
('8011336', 'Dachwig', 'Dachwig', 'UDW', 51.072436, 10.849686, 14.75),
('8011339', 'Dahlen (Sachs)', 'Dahlen', 'LDA', 51.350972, 12.984253, 39.35),
('8011340', 'Dahlewitz', 'Blankenfeld', 'BDT', 52.326618, 13.419579, 49.85),
('8011343', 'Berlin-Mahlsdorf', 'Berlin', 'BMDF', 52.512107, 13.611417, 308.2),
('8011344', 'Dannenwalde (Gransee)', 'Gransee', 'WDWE', 53.079756, 13.180801, 15.7),
('8011346', 'Darlingerode', 'Darlingerode', 'LDAR', 51.84908, 10.733037, 24.65),
('8011354', 'Demitz-Thumitz', 'Demitz-Thumitz', 'DDT', 51.1421413, 14.2396223, 24.3),
('8011355', 'Demker', 'Demker', 'LDK', 52.518178, 11.854733, 20.9),
('8011356', 'Demmin', 'Demmin', 'WDM', 53.90114, 13.053954, 37.75),
('8011361', 'Dessau Süd', 'Dessau', 'LDS', 51.802196, 12.236455, 24.6),
('8011363', 'Dessau-Alten', 'Dessau', 'LDAL', 51.825541, 12.19334, 24),
('8011364', 'Dessau-Mosigkau', 'Dessau', 'LDMO', 51.814077, 12.148546, 24.6),
('8011371', 'Deutzen', 'Deutzen', 'LDTZ', 51.11443, 12.419542, 27.65),
('8011376', 'Dieskau', 'Kabelsketal', 'LDI', 51.4505938, 12.0508969, 47.45),
('8011378', 'Dietzhausen', 'Dietzhausen', 'UDN', 50.599437, 10.5969, 29.8),
('8011383', 'Ditfurt', 'Ditfurt', 'LDT', 51.833482, 11.186728, 29.3),
('8011385', 'Dittersbach (b Frankenberg/Sachs)', 'Frankenberg (Sachsen)', 'DDIF', 50.926837, 13.068842, 22.2),
('8011387', 'Doberschütz', 'Doberschütz', 'LDOB', 51.492237, 12.745785, 31.75),
('8011388', 'Dodendorf', 'Sülzetal', 'LDF', 52.048952, 11.613086, 24.8),
('8011390', 'Döberitz', 'Premnitz OT Döberitz', 'LDO', 52.524333, 12.368462, 25.7),
('8011397', 'Dörrberg', 'Gräfenroda', 'UDOE', 50.735351, 10.798671, 16.6),
('8011398', 'Dohna (Sachs)', 'Dohna', 'DDO', 50.961188, 13.855565, 28.85),
('8011399', 'Dresden Flughafen', 'Dresden', 'DKTF', 51.124665, 13.765993, 69.8),
('8011402', 'Domnitz (SaalKr)', 'Domnitz', 'LDN', 51.635225, 11.839973, 21),
('8011403', 'Domsühl', 'Domsühl', 'WDS', 53.485372, 11.765869, 29.35),
('8011406', 'Dornburg (Saale)', 'Dornburg (Saale)', 'UDG', 51.008613, 11.675499, 29.2),
('8011408', 'Dossow (Prign)', 'Wittstock/DosseOT Dossow', 'WDOW', 53.121209, 12.520886, 13.7),
('8011409', 'Drahnsdorf', 'Drahnsdorf', 'BDF', 51.915391, 13.58125, 20.15),
('8011414', 'Drebkau', 'Drebkau', 'BDR', 51.655084, 14.22313, 37.8),
('8011415', 'Dreileben-Drackenstedt', 'Drackenstedt', 'LDD', 52.143852, 11.341559, 30.65),
('8011416', 'Dresden Bischofsplatz', 'Dresden', 'DBPL', 51.072335, 13.746248, 98.25),
('8011417', 'Dresden Grenzstraße', 'Dresden', 'DGRS', 51.128298, 13.777737, 83.75),
('8011418', 'Dresden Industriegelände', 'Dresden', 'DIG', 51.087456, 13.762772, 217.8),
('8011419', 'Dresden-Cotta', 'Dresden', 'DCT', 51.062157, 13.683298, 159.4),
('8011420', 'Dresden-Dobritz', 'Dresden', 'DD', 51.011614, 13.808477, 184.8),
('8011421', 'Dresden-Kemnitz', 'Dresden', 'DKE', 51.073084, 13.668919, 65.6),
('8011422', 'Dresden-Niedersedlitz Hp', 'Dresden', 'DNSH', 50.999654, 13.828399, 191.9),
('8011423', 'Dresden-Pieschen', 'Dresden', 'DPS', 51.081859, 13.725527, 106.5),
('8011424', 'Dresden-Reick', 'Dresden', 'DRK', 51.021317, 13.790514, 164.1),
('8011425', 'Dresden-Stetzsch', 'Dresden', 'DSTT', 51.0804797, 13.6518645, 65.6),
('8011426', 'Dresden-Strehlen', 'Dresden', 'DSTH', 51.030677, 13.761861, 332.25),
('8011427', 'Dresden-Trachau', 'Dresden', 'DTR', 51.0899655, 13.7038779, 162.3),
('8011428', 'Dresden-Zschachwitz', 'Dresden', 'DZSW', 50.989652, 13.84493, 73.35),
('8011430', 'Potsdam Medienstadt Babelsberg', 'Potsdam', 'BDW', 52.382659, 13.122284, 147.25),
('8011431', 'Dresden Freiberger Straße', 'Dresden', 'DHFR', 51.0479909, 13.7198639, 232.5),
('8011433', 'Drohndorf-Mehringen', 'Mehringen', 'LDM', 51.721692, 11.515648, 18.35),
('8011438', 'Ducherow', 'Ducherow', 'WDU', 53.766135, 13.796021, 15.85),
('8011442', 'Dütschow', 'Spornitz', 'WDT', 53.40194, 11.678565, 16.65),
('8011446', 'Ebersbrunn', 'Lichtentanne', 'DEBR', 50.651373, 12.443215, 23.3),
('8011449', 'Eckardtsleben', 'Bad Langensalza', 'UEK', 51.066093, 10.682123, 15.65),
('8011450', 'Eckartsberga (Thür)', 'Reisdorf', 'UEC', 51.107837, 11.55455, 3.25),
('8011451', 'Edle Krone', 'Edle Krone', 'DKR', 50.950015, 13.583632, 25.85),
('8011453', 'Effelder (Thür)', 'Effelder (Thür)', 'UEFT', 50.379875, 11.075849, 16.15),
('8011455', 'Eggersdorf', 'Eggersdorf', 'LEGD', 51.975131, 11.695948, 20.25),
('8011456', 'Eggesin', 'Eggesin', 'WEGS', 53.681825, 14.073046, 25.2),
('8011460', 'Eichstedt (Altm)', 'Eichstedt (Altm)', 'LEST', 52.67485, 11.854895, 18.9),
('8011462', 'Eickendorf', 'Eickendorf', 'LEF', 51.946752, 11.676878, 17.85),
('8011468', 'Eisenach West', 'Eisenach', 'UEIW', 50.978902, 10.30474, 73.7),
('8011471', 'Eisenhüttenstadt', 'Eisenhüttenstadt', 'BEHS', 52.14798, 14.658435, 50.9),
('8011472', 'Eisfeld', 'Eisfeld', 'UED', 50.417795, 10.904637, 32.35),
('8011476', 'Elgersburg', 'Elgersburg', 'UELG', 50.706054, 10.849905, 29.15),
('8011477', 'Ellefeld', 'Ellefeld', 'DLD', 50.488003, 12.384382, 25.8),
('8011480', 'Ellrich', 'Ellrich', 'UER', 51.579804, 10.669444, 26.45),
('8011481', 'Elmenhorst', 'Elmenhorst', 'WELM', 54.210202, 13.074014, 17.4),
('8011482', 'Elsholz', 'Elsholz', 'BEZ', 52.20405, 12.954911, 22.35),
('8011484', 'Elsnigk (Anh)', 'Elsnigk', 'LEK', 51.7908002, 12.0590723, 44.7),
('8011486', 'Elster (Elbe)', 'Elster', 'LELT', 51.832331, 12.827705, 51.5),
('8011487', 'Elsterberg', 'Elsterberg', 'UELB', 50.613547, 12.167487, 31.1),
('8011488', 'Elsterberg Kunstseidenwerk', 'Elsterberg', 'UELK', 50.605024, 12.159798, 13.2),
('8011489', 'Elxleben', 'Elxleben', 'UEX', 51.043183, 10.946788, 23.15),
('8011491', 'Leipzig-Engelsdorf', 'Leipzig', 'LE', 51.343946, 12.477634, 241.7),
('8011495', 'Leipzig Werkstättenstraße', 'Leipzig', 'LEW', 51.340599, 12.4561787, 47),
('8011496', 'Erdeborn', 'Erdeborn', 'LER', 51.468799, 11.636965, 21.9),
('8011500', 'Erfurt Ost', 'Erfurt', 'UEO', 51.014542, 11.04377, 28.7),
('8011502', 'Erfurt-Bischleben', 'Erfurt', 'UEBI', 50.933768, 10.988439, 85.9),
('8011503', 'Erfurt-Gispersleben', 'Erfurt', 'UEGI', 51.022129, 11.000277, 39.15),
('8011507', 'Erlau (Sachs)', 'Erlau', 'DER', 51.00863, 12.943035, 34.65),
('8011512', 'Ernstthal am Rennsteig', 'Lauscha OT Ernstthal', 'UERN', 50.496511, 11.164312, 21),
('8011519', 'Ettenhausen', 'Ettenhausen', 'UEH', 50.874563, 10.232251, 25.9),
('8011520', 'Etzleben', 'Etzleben', 'UET', 51.258077, 11.181128, 14.45),
('8011523', 'Rostock Evershagen', 'Rostock', 'WEV', 54.123552, 12.068507, 143.75),
('8011529', 'Falkenau (Sachs) Süd', 'Flöha - OT Falkenau', 'DFUS', 50.84935, 13.110263, 24.6),
('8011531', 'Falkenberg (Mark)', 'Falkenberg (Mark)', 'WFBG', 52.808176, 13.959985, 24.5),
('8011533', 'Fangschleuse', 'Grünheide (Mark)', 'BFS', 52.406725, 13.824926, 103.05),
('8011536', 'Ferdinandshof', 'Ferdinandshof', 'WFDF', 53.660087, 13.881913, 15.85),
('8011537', 'Fermerswalde', 'Herzberg / E', 'LFMW', 51.642998, 13.173589, 23.6),
('8011540', 'Finkenheerd', 'Brieskow-Finkenheerd', 'BFIH', 52.249419, 14.569595, 26.45),
('8011541', 'Finkenkrug', 'Falkensee', 'BFIN', 52.569663, 13.051255, 91.7),
('8011542', 'Finsterwalde (Niederlausitz)', 'Finsterwalde', 'BFW', 51.637001, 13.710388, 56.7),
('8011544', 'Flechtingen', 'Flechtingen', 'LFG', 52.347968, 11.261352, 20.55),
('8011545', 'Fleetmark', 'Arendsee OT Fleetmark', 'LFL', 52.790802, 11.378693, 36.85),
('8011549', 'Förderstedt', 'Förderstedt', 'LFD', 51.903517, 11.633757, 25.35),
('8011550', 'Fohrde', 'Havelsee', 'LFDE', 52.484148, 12.46282, 22.7),
('8011553', 'Frankenberg (Sachs)', 'Frankenberg (Sachsen)', 'DFK', 50.911233, 13.043191, 68.05),
('8011554', 'Frankenberg (Sachs) Süd', 'Frankenberg', 'DFKS', 50.902784, 13.036378, 30.1),
('8011556', 'Frankenstein (Sachs)', 'Oberschöna', 'DFRS', 50.9029212, 13.2284671, 25.1),
('8011557', 'Frankfurt (Oder)-Neuberesinchen', 'Frankfurt (Oder)', 'BFPN', 52.322329, 14.54605, 31.05),
('8011559', 'Frankfurt (Oder)-Rosengarten', 'Frankfurt (Oder)', 'BFRS', 52.337769, 14.472631, 35.15),
('8011560', 'Frankleben', 'Braunsbedra', 'LFA', 51.309561, 11.937582, 49.6),
('8011563', 'Frauenhain', 'Röderaue', 'BFR', 51.384223, 13.503636, 15.5),
('8011564', 'Freckleben', 'Freckleben', 'LFK', 51.702365, 11.54413, 15.35),
('8011567', 'Freienorla', 'Freienorla', 'UFO', 50.771382, 11.540139, 17.7),
('8011569', 'Freital-Deuben', 'Freital', 'DFD', 50.999358, 13.646432, 46.1),
('8011570', 'Freital-Hainsberg West', 'Freital', 'DHGW', 50.981083, 13.622714, 43.35),
('8011571', 'Frenz', 'Großpaschleben', 'LFZ', 51.749194, 11.898933, 19.95),
('8011572', 'Fretzdorf', 'Wittstock/DosseOTFretzdof', 'WFD', 53.065105, 12.545846, 13.2),
('8011573', 'Freyburg (Unstrut)', 'Freyburg', 'UFB', 51.209079, 11.767313, 27),
('8011574', 'Friedersdorf (b Königs Wusterhausen)', 'Heidesee', 'BFDF', 52.289563, 13.786518, 25.7),
('8011578', 'Friedrichroda', 'Friedrichroda', 'UFR', 50.862151, 10.576685, 18.4),
('8011582', 'Friedrichsruhe (Meckl)', 'Friedrichsruhe', 'WFRR', 53.524802, 11.739088, 46.05),
('8011585', 'Friesack (Mark)', 'Friesack ( Mark)', 'WFRK', 52.760712, 12.587542, 29.25),
('8011586', 'Friesdorf', 'Friesdorf', 'LFI', 51.5894595, 11.3020885, 5.75),
('8011587', 'Friesdorf Ost', 'Friesdorf', 'LFIO', 51.59782, 11.323432, 5.75),
('8011588', 'Frohburg', 'Frohburg', 'LFB', 51.069159, 12.559288, 32.25),
('8011591', 'Fürstenwalde (Spree) Süd', 'Fürstenwalde (Spree)', 'BFUS', 52.341895, 14.086609, 91.85),
('8011592', 'Gadebusch', 'Gadebusch', 'WGA', 53.705173, 11.1194247, 44.15),
('8011594', 'Gangloffsömmern', 'Gangloffsömmern', 'UGSM', 51.191473, 10.954856, 13.5),
('8011596', 'Gardelegen', 'Gardelegen', 'LGA', 52.518376, 11.404536, 64.65),
('8011598', 'Markkleeberg-Gaschwitz', 'Markkleeberg OT Gaschwitz', 'LGW', 51.2498991, 12.3791456, 70.7),
('8011599', 'Gatersleben', 'Gatersleben', 'LGAL', 51.828111, 11.291362, 36.5),
('8011602', 'Gebra (Hainleite)', 'Niedergebra', 'UGBH', 51.427155, 10.595388, 24.8),
('8011603', 'Gehlberg', 'Gehlberg', 'UGB', 50.683768, 10.769351, 14.1),
('8011605', 'Bernburg-Roschwitz', 'Bernburg', 'LBGR', 51.7811, 11.7593, 45.15),
('8011609', 'Geising', 'Geising', 'DGEI', 50.760699, 13.786064, 22.95),
('8011611', 'Gelbensande', 'Gelbensande', 'WGE', 54.198696, 12.304809, 17.4),
('8011619', 'Gera-Langenberg', 'Gera', 'UGLB', 50.916971, 12.0472, 65.65),
('8011623', 'Gera-Zwötzen', 'Gera', 'UGZ', 50.85005, 12.082181, 83.55),
('8011624', 'Geraberg', 'Geraberg', 'UGBG', 50.715593, 10.857196, 29),
('8011626', 'Gerichshain', 'Machern', 'LGE', 51.35388, 12.587444, 44.2),
('8011628', 'Gersdorf (b Görlitz)', 'Markersdorf-Gersdorf', 'DGD', 51.125212, 14.85425, 26.8),
('8011629', 'Gerstungen', 'Gerstungen', 'UGT', 50.964665, 10.065041, 28.5),
('8011630', 'Gerwisch', 'Gerwisch', 'LGWS', 52.177587, 11.742095, 26.85),
('8011632', 'Giersleben', 'Giersleben', 'LGI', 51.7645997, 11.5685445, 29.55),
('8011636', 'Glashütte (Sachs)', 'Glashütte', 'DGHU', 50.851102, 13.782378, 30.6),
('8011637', 'Glaubitz (b Riesa)', 'Glaubitz', 'DGLA', 51.317562, 13.365435, 28.6),
('8011641', 'Glöwen', 'Plattenburg OT Glöwen', 'WGF', 52.903512, 12.083928, 29.8),
('8011643', 'Glückauf', 'Sondershausen', 'UGL', 51.389701, 10.828367, 17),
('8011646', 'Gnevkow', 'Gnevkow', 'WGNV', 53.792896, 13.17467, 19.15),
('8011654', 'Görden', 'Brandenburg an der Havel', 'LGOR', 52.427881, 12.503951, 79.2),
('8011656', 'Görlitz-Weinhübel', 'Görlitz', 'DGWH', 51.128664, 14.970271, 54.9),
('8011657', 'Görsbach', 'Görsbach', 'UGSB', 51.455733, 10.941792, 22.6),
('8011662', 'Götz', 'Groß Kreutz (Havel)', 'LGOE', 52.411224, 12.725983, 34.95),
('8011665', 'Goldbeck (Kr Osterburg)', 'Goldbeck (Kr Osterburg)', 'LGM', 52.71606, 11.858149, 20.25),
('8011667', 'Gollmitz (Niederlausitz)', 'Calau', 'BGM', 51.703335, 13.883834, 13.7),
('8011668', 'Golßen (Niederlausitz)', 'Golßen', 'BGO', 51.974272, 13.574773, 26.3),
('8011671', 'Golzow (b Eberswalde)', 'Chorin-Golzow', 'WGOL', 52.914013, 13.826975, 24.55),
('8011672', 'Golzow (Oderbruch)', 'Golzow', 'BGZ', 52.562531, 14.51181, 15.4),
('8011673', 'Gommern', 'Gommern', 'LGO', 52.074002, 11.83878, 35.85),
('8011674', 'Gorgast', 'Küstriner Vorland', 'BGOR', 52.56313, 14.550644, 14.8),
('8011676', 'Goßdorf-Kohlmühle', 'Hohnstein', 'DKH', 50.94117, 14.164655, 11.4),
('8011678', 'Gotha Ost', 'Gotha', 'UGOS', 50.961881, 10.720869, 50.85),
('8011681', 'Grabow (Meckl)', 'Grabow', 'WGRB', 53.282902, 11.564201, 32.25),
('8011683', 'Gräfenhainichen', 'Gräfenhainichen', 'LG', 51.724731, 12.460037, 37.55),
('8011685', 'Gräfenstuhl-Klippmühle', 'Mansfeld', 'LGRK', 51.602149, 11.404245, 0.5),
('8011687', 'Gräfentonna', 'Tonna', 'UGTA', 51.089734, 10.733617, 23.4),
('8011689', 'Grambow', 'Grambow', 'WGR', 53.417381, 14.347457, 13.55),
('8011691', 'Gransee', 'Gransee', 'WGRA', 53.001076, 13.16712, 41.05),
('8011694', 'Greifswald Süd', 'Greifswald', 'WGWS', 54.076443, 13.396656, 49.9),
('8011695', 'Potsdam Griebnitzsee', 'Potsdam', 'BGBS', 52.3944323, 13.1287265, 189.85),
('8011697', 'Greiz-Dölau', 'Greiz', 'UGRD', 50.6308785, 12.1852165, 27.35),
('8011699', 'Greppin', 'Bitterfeld-Wolfen', 'LGPN', 51.645358, 12.297969, 74.8),
('8011700', 'Greußen', 'Greußen', 'UGN', 51.2291337, 10.9414762, 26.65),
('8011702', 'Grieben (Meckl)', 'Grieben', 'WGBN', 53.851233, 11.068569, 12.6),
('8011703', 'Griebo', 'Wittenberg', 'LGB', 51.880576, 12.522977, 40.75),
('8011705', 'Grimma ob Bf', 'Grimma', 'LGRI', 51.230076, 12.714131, 101.55),
('8011707', 'Grimmen', 'Grimmen', 'WGI', 54.109739, 13.034025, 24.55),
('8011709', 'Grobau', 'Burgstein', 'DGO', 50.432302, 11.943905, 5.1),
('8011711', 'Gröbers', 'Gröbers', 'LGOH', 51.4323471, 12.1168256, 50.1),
('8011712', 'Gröditz (b Riesa)', 'Gröditz', 'DGT', 51.411468, 13.439542, 27.95),
('8011714', 'Groß Ammensleben', 'Groß Ammensleben', 'LGRL', 52.235646, 11.525417, 33.1),
('8011718', 'Groß Brütz', 'Brüsewitz', 'WGB', 53.653088, 11.251439, 19.1),
('8011723', 'Groß Kiesow', 'Groß Kiesow', 'WGKW', 54.013721, 13.480617, 23.9),
('8011725', 'Groß Kreutz', 'Groß Kreutz (Havel)', 'LGZ', 52.410761, 12.776335, 33.55),
('8011726', 'Groß Laasch', 'Groß Laasch', 'WGLS', 53.346481, 11.534139, 21.2),
('8011729', 'Groß Lüsewitz', 'Sanitz', 'WGLI', 54.073407, 12.339221, 28.65),
('8011730', 'Groß Pankow', 'Groß Pankow', 'WGP', 53.123014, 12.047421, 22.5),
('8011735', 'Groß Schwaß', 'Kritzmow', 'WGS', 54.077026, 12.04612, 36),
('8011740', 'Großbeeren', 'Großbeeren', 'BGSB', 52.350673, 13.28477, 41),
('8011745', 'Großdeuben', 'Böhlen', 'LGD', 51.232352, 12.383193, 54.3),
('8011746', 'Großengottern', 'Großengottern', 'UGG', 51.144503, 10.556041, 19.25),
('8011749', 'Großenhain Cottb Bf', 'Großenhain', 'DGC', 51.291636, 13.523916, 113.75),
('8011750', 'Großfurra', 'Sondershausen OT Großfurr', 'UGFA', 51.398882, 10.802815, 18.25),
('8011751', 'Großharthau', 'Großharthau', 'DGRT', 51.102124, 14.087646, 32.9),
('8011752', 'Großkugel', 'Kabelsketal', 'LGKL', 51.4184491, 12.1653682, 56.25),
('8011753', 'Großlehna', 'Markranstädt', 'LGL', 51.304806, 12.168818, 30.85),
('8011754', 'Großneuhausen', 'Großneuhausen', 'UGNH', 51.164516, 11.286163, 15.6),
('8011755', 'Großpösna', 'Großpösna', 'LGP', 51.266709, 12.488839, 45.5),
('8011756', 'Großräschen', 'Großräschen', 'BGR', 51.591488, 14.014898, 38.6),
('8011758', 'Großröhrsdorf', 'Großröhrsdorf', 'DGRF', 51.1485187, 14.0173101, 26.55)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8011759', 'Großrudestedt', 'Großrudestedt', 'UGRU', 51.09565, 11.091093, 38.45),
('8011761', 'Großschönau (Sachs)', 'Großschönau', 'DGAU', 50.892556, 14.66545, 27),
('8011762', 'Großschwabhausen', 'Großschwabhausen', 'UGC', 50.936958, 11.481934, 25.8),
('8011763', 'Großsteinberg', 'Parthenstein', 'LGS', 51.250586, 12.637415, 35.9),
('8011766', 'Großwudicke', 'MilowerLandOTGroßwudicke', 'LGWU', 52.590435, 12.231128, 15.6),
('8011770', 'Grüna (Sachs)', 'Chemnitz', 'DGN', 50.811417, 12.798514, 57.8),
('8011771', 'Leipzig Grünauer Allee', 'Leipzig', 'LGRA', 51.320905, 12.303006, 154.7),
('8011773', 'Grünbach', 'Grünbach', 'DGBA', 50.439895, 12.372815, 22.25),
('8011776', 'Grüneberg', 'Löwenberger Land - Grüneb', 'WGRG', 52.8678, 13.213023, 24.3),
('8011778', 'Stralsund-Grünhufe', 'Stralsund', 'WSRB', 54.304298, 13.04393, 36.7),
('8011788', 'Seelow-Gusow', 'Gusow', 'BGSW', 52.559303, 14.351462, 29.3),
('8011790', 'Gutenfürst', 'Burgstein', 'DGF', 50.418797, 11.960916, 9.9),
('8011791', 'Guthmannshausen', 'Guthmannshausen', 'UGU', 51.132368, 11.365703, 13.85),
('8011792', 'Haarhausen', 'Wachsenburggemeinde', 'UHSN', 50.867437, 10.905715, 47.4),
('8011794', 'Hadmersleben', 'Oschersleben (Bode)', 'LHD', 52.00736, 11.324446, 28.85),
('8011795', 'Hähnichen', 'Hähnichen', 'BHAH', 51.364119, 14.856726, 28.6),
('8011796', 'Hämerten', 'Stendal', 'LHMT', 52.599024, 11.97177, 14.4),
('8011797', 'Hagebök', 'Neuburg', 'WHK', 53.96126, 11.614882, 22.2),
('8011799', 'Hagenwerder', 'Görlitz', 'DHW', 51.070117, 14.960228, 40.45),
('8011801', 'Hainewalde', 'Hainewalde', 'DHND', 50.906608, 14.704463, 21.5),
('8011802', 'Hainichen', 'Hainichen', 'DHA', 50.968095, 13.119057, 35.55),
('8011805', 'Halbe', 'Halbe', 'BHB', 52.108384, 13.701855, 35.3),
('8011808', 'Halberstadt Oststraße', 'Halberstadt', 'LHBO', 51.885011, 11.065436, 27.6),
('8011809', 'Halberstadt-Spiegelsberge', 'Halberstadt', 'LHBS', 51.882581, 11.048307, 69.5),
('8011813', 'Halle-Nietleben', 'Halle', 'LHNI', 51.487825, 11.908451, 43.45),
('8011814', 'Halle-Trotha', 'Halle', 'LHT', 51.523898, 11.96217, 43.9),
('8011815', 'Hammelspring', 'Templin- Hammelspring', 'WHAM', 53.070228, 13.435744, 25.8),
('8011818', 'Hangelsberg', 'Grünheide (Mark)', 'BHGB', 52.400271, 13.920916, 25.8),
('8011820', 'Harra', 'Harra', 'UH', 50.418476, 11.686006, 11.2),
('8011821', 'Harra Nord', 'Harra', 'UHNO', 50.42917, 11.674692, 10.2),
('8011822', 'Harras (Thür)', 'Eisfled', 'UHRS', 50.412981, 10.858072, 24.35),
('8011825', 'Hartmannmühle', 'Geising', 'DHMU', 50.778384, 13.792418, 22.45),
('8011834', 'Hausen', 'Hausen', 'UHAU', 51.382523, 10.379167, 16.85),
('8011838', 'Hedersleben-Wedderstedt', 'Wedderstedt', 'LHEW', 51.844688, 11.250771, 18.25),
('8011843', 'Heidenau Süd', 'Heidenau', 'DHDS', 50.971696, 13.874717, 77.1),
('8011844', 'Heidenau-Großsedlitz', 'Heidenau', 'DHDG', 50.960822, 13.894877, 81.15),
('8011848', 'Heiligengrabe', 'Heiligengrabe', 'WHEG', 53.1501066, 12.3425844, 26.1),
('8011849', 'Heilbad Heiligenstadt', 'Heilbad Heiligenstadt', 'UHT', 51.3773156, 10.1245183, 69.7),
('8011852', 'Heldrungen', 'Heldrungen', 'UHD', 51.302171, 11.183186, 27.4),
('8011853', 'Helenesee', 'Frankfurt (Oder)', 'BHEL', 52.278758, 14.478219, 0.75),
('8011855', 'Helmsdorf (b Pirna)', 'Stolpen OT.Helmsdorf', 'DHLF', 51.034205, 14.046491, 21),
('8011860', 'Heringen (Helme)', 'Heringen/Helme', 'UHRH', 51.451498, 10.875255, 27.25),
('8011861', 'Hermsdorf (b Dresden)', 'Ottendorf-Okrilla', 'DHS', 51.165545, 13.815351, 22.2),
('8011862', 'Hermsdorf-Klosterlausnitz', 'Hermsdorf-Klosterlausnitz', 'UHK', 50.903779, 11.858626, 72.55),
('8011863', 'Herrensee', 'Rehfelde OT Herrensee', 'BHE', 52.529928, 13.886577, 24),
('8011864', 'Herrnburg', 'Lüdersdorf', 'WHB', 53.837707, 10.760008, 28.9),
('8011867', 'Herzberg (Elster)', 'Herzberg', 'LHZW', 51.679446, 13.202786, 28.45),
('8011869', 'Hetschburg', 'Hetschburg', 'UHET', 50.912802, 11.298205, 32.5),
('8011871', 'Hildburghausen', 'Hildburghausen', 'UHN', 50.425133, 10.717828, 41.25),
('8011878', 'Hirschfelde', 'Zittau, OT Hirschfelde', 'DHE', 50.943388, 14.891018, 50.25),
('8011891', 'Hohenebra Ort', 'Sondershausen', 'UHOO', 51.3060697, 10.8095008, 18.75),
('8011894', 'Hohenleipisch', 'Hohenleipisch', 'BHL', 51.492756, 13.564969, 20),
('8011895', 'Hohenleuben', 'Hohenleuben', 'UHOL', 50.7026891, 12.0364022, 13.2),
('8011900', 'Hohenroda', 'Schönwölkau', 'LHRA', 51.499026, 12.421434, 18.3),
('8011901', 'Berlin-Hohenschönhausen', 'Berlin', 'BHH', 52.5660016, 13.5124218, 469),
('8011904', 'Hohenstein-Ernstthal', 'Hohenstein-Ernstthal', 'DHO', 50.798548, 12.706564, 84.5),
('8011905', 'Hohenthurm', 'Hohenthurm', 'LHM', 51.512359, 12.097881, 38.55),
('8011908', 'Holdorf (Meckl)', 'Holdorf', 'WHOL', 53.7348, 11.065701, 17.4),
('8011909', 'Holzdorf (Elster)', 'Jessen (Elster)', 'LHZ', 51.780291, 13.114137, 36.8),
('8011910', 'Holzdorf (b Weimar)', 'Weimar OT Holzdorf', 'UHF', 50.9418686, 11.2771949, 24.95),
('8011912', 'Holzhau', 'Rechenberg-Bienenmühle', 'DHU', 50.7341396, 13.5918608, 7.4),
('8011913', 'Leipzig-Holzhausen', 'Leipzig', 'LHSN', 51.306041, 12.461448, 65.65),
('8011914', 'Hopfgarten (Sachs)', 'Eulatal', 'LHGT', 51.105574, 12.662693, 23.75),
('8011915', 'Hopfgarten (Kr Weimar)', 'Hopfgarten', 'UHP', 50.9842281, 11.2211931, 27),
('8011922', 'Hoyerswerda-Neustadt', 'Hoyerswerda', 'BHWN', 51.429086, 14.266683, 42.45),
('8011923', 'Hubertushöhe', 'Storkow (Mark)', 'BHUB', 52.23387, 13.965151, 22.8),
('8011924', 'Huckstorf', 'Pölchow', 'WHU', 53.98448, 12.116026, 16.65),
('8011925', 'Hüttengrund', 'Oberland', 'UHUE', 50.381153, 11.197711, 24.75),
('8011928', 'Hundsgrün', 'Eichigt', 'DHUN', 50.366256, 12.211452, 26.8),
('8011929', 'Ilberstedt', 'Ilberstedt', 'LIB', 51.8065583, 11.6473746, 27.1),
('8011932', 'Ilmenau-Roda', 'Ilmenau', 'UIR', 50.697228, 10.889111, 29),
('8011933', 'Ilsenburg', 'Ilsenburg', 'LIG', 51.869004, 10.683103, 33.65),
('8011934', 'Immelborn', 'Immelborn', 'UIM', 50.7932712, 10.280478, 30.3),
('8011935', 'Ilmenau-Pörlitzer Höhe', 'Ilmenau', 'UIP', 50.6946941, 10.9228912, 54.4),
('8011937', 'Irfersgrün', 'Lengenfeld', 'DIR', 50.608547, 12.409602, 19.8),
('8011940', 'Jacobsdorf (Mark)', 'Jacobsdorf (Mark)', 'BJF', 52.332626, 14.355037, 28.2),
('8011944', 'Jänschwalde', 'Jänschwalde', 'BJW', 51.866273, 14.500761, 26.8),
('8011945', 'Jänschwalde Ost', 'Jänschwalde', 'BJWO', 51.877817, 14.541248, 27.2),
('8011946', 'Jävenitz', 'Jävenitz', 'LJV', 52.519664, 11.493067, 29.1),
('8011951', 'Jasnitz', 'Picher', 'WJAS', 53.386389, 11.374058, 18.15),
('8011952', 'Jeber-Bergfrieden', 'Jeber-Bergfrieden', 'LJEB', 51.984637, 12.349699, 30.15),
('8011953', 'Jeeser', 'Kirchdorf', 'WJER', 54.164548, 13.258802, 12.6),
('8011956', 'Jena Paradies', 'Jena', 'UJP', 50.924856, 11.587461, 287.8),
('8011957', 'Jena West', 'Jena', 'UJW', 50.923286, 11.577848, 200.65),
('8011958', 'Jena-Zwätzen', 'Jena', 'UJZ', 50.955487, 11.620875, 104.5),
('8011959', 'Jesewitz (b Leipzig)', 'Jesewitz', 'LJES', 51.4198809, 12.5453782, 31.6),
('8011960', 'Jessen (Elster)', 'Jessen', 'LJN', 51.792787, 12.954722, 42.25),
('8011961', 'Jeßnitz (Anh)', 'Jeßnitz', 'LJZ', 51.682552, 12.277353, 28.1),
('8011962', 'Joachimsthal', 'Joachimsthal', 'WJT', 52.98038, 13.749473, 18.95),
('8011963', 'Jocketa', 'Pöhl', 'DJA', 50.555297, 12.170103, 46.2),
('8011966', 'Jößnitz', 'Plauen', 'DJZ', 50.537618, 12.139827, 48.35),
('8011968', 'Altes Lager', 'Niedergörsdorf', 'BJA', 52.017356, 12.989048, 35.35),
('8011970', 'Chemnitz Kinderwaldstätte', 'Chemnitz', 'DCKI', 50.884211, 12.953568, 42.5),
('8011971', 'Chemnitz Mitte', 'Chemnitz', 'DCM', 50.826628, 12.912587, 242.15),
('8011974', 'Chemnitz-Borna Hp', 'Chemnitz', 'DCBH', 50.859867, 12.894459, 67.1),
('8011979', 'Chemnitz-Schönau', 'Chemnitz', 'DCC', 50.818095, 12.8765, 140.3),
('8011980', 'Chemnitz-Siegmar', 'Chemnitz', 'DCSI', 50.815561, 12.84251, 102.3),
('8011981', 'Kablow', 'Königs Wusterhausen', 'BKAB', 52.300067, 13.721351, 24.95),
('8011983', 'Kämmereiforst', 'Zschepplin', 'LKF', 51.4761543, 12.5411886, 15),
('8011985', 'Kahla (Thür)', 'Kahla (Thür)', 'UKA', 50.808926, 11.589104, 66.35),
('8011988', 'Kamenz (Sachs)', 'Kamenz', 'DKA', 51.273781, 14.092192, 27.75),
('8011993', 'Karsdorf', 'Karsdorf', 'UKF', 51.280688, 11.655766, 21),
('8011994', 'Karstädt', 'Karstädt', 'WKT', 53.160684, 11.738618, 19.25),
('8011995', 'Kalsow', 'Benz', 'WKAR', 53.925699, 11.57835, 22.2),
('8012000', 'Kaulsdorf (Saale)', 'Kaulsdorf (Saale)', 'UKL', 50.6116968, 11.4333612, 38.25),
('8012002', 'Kavelstorf', 'Kavelstorf', 'WKV', 54.007081, 12.197821, 19.9),
('8012006', 'Kerkwitz', 'Schenkendöbern', 'BKE', 51.909578, 14.627567, 26.85),
('8012007', 'Kiebitzhöhe', 'Kölleda', 'UKIE', 51.1810378, 11.2035602, 14.1),
('8012009', 'Kirch Jesar', 'Kirch Jesar', 'WKJ', 53.448596, 11.263321, 12.65),
('8012011', 'Kirchmöser', 'Brandenburg an der Havel', 'LKIM', 52.375235, 12.422206, 35.8),
('8012012', 'Kirchscheidungen', 'Kirchscheidungen', 'UKI', 51.2447, 11.66257, 25.25),
('8012014', 'Kläden (Kr Stendal)', 'Kläden (Kr Stendal)', 'LKD', 52.637814, 11.654836, 21.05),
('8012016', 'Klasdorf Glashütte', 'Baruth (Mark)', 'BKDF', 52.021383, 13.543711, 11.65),
('8012021', 'Klein Bünzow', 'Klein Bünzow', 'WKB', 53.9250674, 13.620311, 16.1),
('8012033', 'Kleinfurra', 'Kleinfurra', 'UKFA', 51.417407, 10.763196, 17.25),
('8012034', 'Kleinjena', 'Naumburg (Saale)', 'UKJ', 51.180265, 11.781279, 22),
('8012036', 'Kleinröhrsdorf', 'Großröhrsdorf', 'DKRD', 51.1346086, 13.9901769, 18.45),
('8012037', 'Kleinschirma', 'Oberschöna', 'DKMA', 50.9027419, 13.2817572, 27.75),
('8012040', 'Klieken', 'Klieken', 'LKK', 51.89453, 12.371778, 31.65),
('8012043', 'Klinge', 'Wiesengrund OT Klinge', 'BKG', 51.743608, 14.518271, 26.7),
('8012044', 'Klingenberg-Colmnitz', 'Klingenberg', 'DKC', 50.92597, 13.501014, 27.35),
('8012045', 'Klingenthal', 'Klingenthal', 'DKN', 50.357163, 12.462677, 39),
('8012046', 'Klitschmar', 'Wiedemar', 'LKLM', 51.508306, 12.228895, 19.65),
('8012047', 'Klitten', 'Boxberg / O.L. OT Klitten', 'BKL', 51.3487314, 14.5894521, 17.3),
('8012053', 'Klosterbuch', 'Leisnig', 'DKLB', 51.157622, 13.00406, 21),
('8012061', 'Kodersdorf', 'Kodersdorf', 'BKOD', 51.259554, 14.916232, 41.3),
('8012064', 'Kölleda', 'Kölleda', 'UKOE', 51.180274, 11.244906, 24.25),
('8012066', 'Königsborn', 'Königsborn', 'LKB', 52.134011, 11.756268, 45.4),
('8012067', 'Königsbrück', 'Königsbrück', 'DKB', 51.2601693, 13.8998562, 11.4),
('8012072', 'Königstein (Sächs Schweiz)', 'Königstein', 'DKO', 50.919445, 14.078899, 83.55),
('8012075', 'Könitz (Thür)', 'Unterwellenborn', 'UKZ', 50.6601124, 11.4879119, 20.7),
('8012079', 'Köttewitz', 'Dohna', 'DKTW', 50.945143, 13.859704, 24.7),
('8012080', 'Kötzschau', 'Kötzschau', 'LKTU', 51.304463, 12.123904, 30.45),
('8012083', 'Kolkwitz', 'Kolkwitz', 'BKOW', 51.75773, 14.250169, 28.3),
('8012084', 'Kolkwitz Süd', 'Kolkwitz', 'BKOS', 51.746913, 14.242179, 49.5),
('8012088', 'Kraftsdorf', 'Kraftsdorf', 'UKR', 50.878075, 11.930855, 19.55),
('8012089', 'Kraftwerk Finkenheerd', 'Brieskow-Finkenherd', 'BFIK', 52.263228, 14.575654, 25.2),
('8012092', 'Kranichfeld', 'Kranichfeld', 'UKD', 50.856335, 11.203225, 16.9),
('8012093', 'Kratzeburg', 'Kratzeburg', 'WKG', 53.427803, 12.941627, 14.1),
('8012096', 'Kremmen', 'Kremmen', 'BKRM', 52.753347, 13.040231, 40.35),
('8012097', 'Krensitz', 'Krostitz', 'LKNZ', 51.4905558, 12.4613392, 27.8),
('8012105', 'Krippen', 'Bad Schandau', 'DKRP', 50.9131435, 14.1601002, 33.6),
('8012107', 'Krölpa-Ranis', 'Krölpa-Ranis', 'UKPR', 50.677058, 11.5434176, 18.15),
('8012108', 'Kröpelin', 'Kröpelin', 'WKR', 54.069137, 11.791573, 35.1),
('8012109', 'Kronskamp', 'Laage', 'WKRP', 53.933556, 12.315387, 20.9),
('8012113', 'Krumhermsdorf', 'Neustadt i. Sa.', 'DKRU', 50.992963, 14.207348, 21.1),
('8012114', 'Krumpa', 'Krumpa', 'LKRP', 51.289437, 11.854636, 30.85),
('8012115', 'Kubschütz', 'Kubschütz', 'DKU', 51.165726, 14.509634, 27.05),
('8012117', 'Kühren', 'Wurzen', 'LKUH', 51.3493898, 12.8332248, 44.55),
('8012127', 'Kummerow (b Stralsund)', 'Kummerow (b Stralsund)', 'WKUM', 54.298331, 12.884616, 1.75),
('8012129', 'Kummersdorf (b Storkow)', 'Storkow (Mark)', 'BKUM', 52.275064, 13.874126, 22.2),
('8012138', 'Kurort Rathen (Kr Pirna)', 'Kurort Rathen', 'DRAT', 50.956816, 14.075341, 67.55),
('8012141', 'Kyhna', 'Neukyhna', 'LKYA', 51.5110729, 12.2658759, 19.35),
('8012143', 'Laage (Meckl)', 'Laage', 'WLA', 53.919599, 12.339608, 23.45),
('8012145', 'Lampertswalde', 'Lampertswalde', 'BLW', 51.3086285, 13.6808538, 26),
('8012146', 'Lancken', 'Sassnitz', 'WLAK', 54.518032, 13.607885, 54.9),
('8012147', 'Landsberg (b Halle/Saale)', 'Landsberg', 'LLBG', 51.532899, 12.166712, 45.5),
('8012148', 'Landsberg (b Halle/Saale) Süd', 'Landsberg', 'LLAS', 51.504396, 12.172315, 34.75),
('8012150', 'Langebrück (Sachs)', 'Dresden-Langebrück', 'DLAB', 51.126751, 13.841072, 74.9),
('8012155', 'Langendorf', 'Langendorf', 'ULF', 51.181451, 11.959322, 28.4),
('8012156', 'Langeneichstädt', 'Mücheln (Geiseltal)', 'LLGS', 51.3471499, 11.7559075, 23.1),
('8012159', 'Langenorla Ost', 'Langenorla', 'ULAO', 50.7307375, 11.5924457, 19.7),
('8012160', 'Langenorla West', 'Langenorla', 'ULAW', 50.741877, 11.579663, 18.95),
('8012161', 'Langenstein', 'Langenstein', 'LLAG', 51.860457, 10.979275, 30.1),
('8012162', 'Langenweddingen', 'Sülzetal', 'LLWD', 52.045554, 11.532404, 27.7),
('8012163', 'Langenwolmsdorf', 'Stolpen', 'DLW', 51.036251, 14.153669, 21),
('8012164', 'Langenwolmsdorf Mitte', 'Stolpen', 'DLWM', 51.038605, 14.127331, 22.5),
('8012167', 'Laucha (Unstrut)', 'Laucha', 'ULCH', 51.222058, 11.678442, 27.4),
('8012169', 'Lauchhammer', 'Lauchhammer', 'BLH', 51.474569, 13.743242, 42.35),
('8012170', 'Lauenstein (Sachs)', 'Geising', 'DLST', 50.786565, 13.814398, 23.95),
('8012171', 'Lauscha (Thür)', 'Lauscha (Thür)', 'ULA', 50.473314, 11.160302, 25.25),
('8012174', 'Laußnitz', 'Laußnitz', 'DLZ', 51.24825, 13.879653, 22.2),
('8012175', 'Lauta (Niederlausitz)', 'Lauta', 'BLA', 51.447233, 14.093147, 23.85),
('8012178', 'Lauterbach-Steinbach', 'Bad Lausick', 'LLSB', 51.175036, 12.619387, 24.75),
('8012180', 'Legefeld', 'Bad Berka', 'ULE', 50.926908, 11.288262, 32.5),
('8012181', 'Leipzig-Olbrichtstraße', 'Leipzig', 'LSEL', 51.369887, 12.3535, 119.9),
('8012183', 'Flughafen Leipzig/Halle', 'Schkeuditz', 'LFLU', 51.423338, 12.223426, 55.05),
('8012184', 'Leipzig Bayerischer Bahnhof', 'Leipzig', 'LLB', 51.329267, 12.381658, 378.15),
('8012186', 'Leipzig Markt', 'Leipzig Zentrum', 'LLMK', 51.34064, 12.374612, 216.45),
('8012187', 'Leipzig MDR', 'Leipzig', 'LMDR', 51.320067, 12.386318, 217.4),
('8012188', 'Leipzig-Gohlis', 'Leipzig', 'LLG', 51.362861, 12.374533, 168.85),
('8012190', 'Leipzig-Heiterblick', 'Leipzig', 'LLH', 51.369339, 12.459979, 101.7),
('8012192', 'Leipzig-Knauthain', 'Leipzig', 'LLK', 51.278181, 12.309095, 70.9),
('8012193', 'Leipzig-Möckern', 'Leipzig', 'LLMH', 51.364431, 12.352271, 220.05),
('8012194', 'Leipzig-Stötteritz', 'Leipzig', 'LLST', 51.324512, 12.411428, 124.8),
('8012195', 'Leipzig-Thekla', 'Leipzig', 'LLT', 51.3716263, 12.4307513, 109.9),
('8012196', 'Leipzig Nord', 'Leipzig', 'LLN', 51.364162, 12.40106, 217.65),
('8012197', 'Leipzig-Wahren', 'Leipzig-Wahren', 'LLW', 51.3806874, 12.3214835, 196.95),
('8012198', 'Leisnig', 'Leisnig', 'DLS', 51.160325, 12.938389, 29.75),
('8012199', 'Leißling', 'Leißling', 'ULL', 51.185484, 11.909824, 51.5),
('8012200', 'Leipzig Essener Straße', 'Leipzig', 'LLES', 51.376358, 12.3969877, 120.7),
('8012202', 'Leipzig Wilhelm-Leuschner-Platz', 'Leipzig', 'LLWP', 51.335396, 12.375394, 592),
('8012203', 'Lengenfeld (Vogtl)', 'Lengenfeld', 'DLFD', 50.573121, 12.373259, 34.45),
('8012204', 'Leipzig-Slevogtstraße', 'Leipzig', 'LSVS', 51.372944, 12.344416, 112.8),
('8012205', 'Letschin', 'Letschin', 'BLTS', 52.632725, 14.347447, 12.6),
('8012207', 'Leubingen', 'Sömmerda', 'ULBN', 51.205099, 11.15332, 24.9),
('8012211', 'Leuna Werke Nord', 'Leuna', 'LLWN', 51.3206657, 12.0009273, 26.4),
('8012212', 'Leuna Werke Süd', 'Leuna', 'LLWS', 51.306599, 12.006637, 26.4),
('8012213', 'Leutenberg', 'Leutenberg', 'ULEU', 50.564819, 11.447858, 16),
('8012215', 'Leuthen (b Cottbus)', 'Drebkau', 'BLE', 51.695079, 14.256108, 24.65),
('8012220', 'Lichtenberg (Erzgeb)', 'Lichtenberg', 'DLIG', 50.840179, 13.403754, 13.95),
('8012221', 'Rostock Lichtenhagen', 'Rostock', 'WLH', 54.152403, 12.070866, 158.05),
('8012223', 'Lichtenstein (Sachs)', 'Lichtenstein', 'DLTS', 50.757677, 12.626412, 41.05),
('8012224', 'Lichtentanne (Sachs)', 'Lichtentanne', 'DLI', 50.69935, 12.419664, 49.55),
('8012225', 'Lichtentanne (Thür)', 'Leutenberg', 'ULIT', 50.524377, 11.481606, 14.7),
('8012226', 'Liebenthal (Prign)', 'Heiligengrabe', 'WLBT', 53.151207, 12.393287, 22.35),
('8012228', 'Leipzig-Liebertwolkwitz', 'Leipzig', 'LLWZ', 51.28397, 12.469248, 29.15),
('8012231', 'Limbach (Vogtl)', 'Limbach', 'DLIM', 50.587071, 12.25315, 31.5),
('8012232', 'Limmritz (Sachs)', 'Ziegra-Knobelsdorf', 'DLM', 51.1178085, 13.049655, 25.65),
('8012233', 'Linda (Elster)', 'Jessen (Elster)', 'LLI', 51.853056, 13.085176, 20.1),
('8012236', 'Leipzig-Lindenau', 'Leipzig', 'LLIN', 51.333756, 12.321483, 316.55),
('8012237', 'Lindenberg (Mark)', 'Tauche', 'BLNG', 52.203625, 14.111705, 27.3),
('8012241', 'Lobstädt', 'Lobstädt', 'LLO', 51.135997, 12.448732, 64.25),
('8012249', 'Lohmen', 'Lohmen', 'DLO', 50.98906, 13.987904, 24.25),
('8012250', 'Lohsa', 'Lohsa', 'BLOH', 51.374168, 14.4041437, 13.8),
('8012252', 'Loitsch-Hohenleuben', 'Steinsdorf', 'ULHO', 50.734031, 12.0482844, 12.6),
('8012253', 'Ludwigsfelde-Struveshof', 'Ludwigsfelde', 'BSTH', 52.317181, 13.232152, 114.95),
('8012257', 'Lubolz', 'Lübben (Spreewald)', 'BLU', 51.962416, 13.821351, 28.05),
('8012259', 'Luckenau', 'Luckenau', 'LLUC', 51.093993, 12.077902, 28.85),
('8012260', 'Luckenwalde', 'Luckenwalde', 'BLD', 52.09059, 13.160409, 66.6),
('8012262', 'Lüblow (Meckl)', 'Lüblow', 'WLOW', 53.411042, 11.464346, 30.3),
('8012263', 'Lübs (b Magdeburg)', 'Lübs', 'LLBS', 52.020211, 11.93517, 25.05),
('8012264', 'Lübstorf', 'Lübstorf', 'WLST', 53.728881, 11.411316, 37),
('8012268', 'Lüdersdorf (Meckl)', 'Lüdersdorf', 'WLF', 53.832924, 10.815143, 23.9),
('8012269', 'Lüssow (Meckl)', 'Lüssow', 'WLW', 53.843724, 12.13786, 17.4),
('8012271', 'Rostock Lütten Klein', 'Rostock', 'WLKL', 54.138222, 12.064985, 231.35),
('8012273', 'Leipzig Mockauer Straße', 'Leipzig', 'LLMS', 51.3738, 12.4121, 210.1),
('8012274', 'Lützow', 'Lützow', 'WLTW', 53.655968, 11.18043, 25.6),
('8012279', 'Lutherstadt Eisleben', 'Lutherstadt Eisleben', 'LEL', 51.5183138, 11.5508795, 90.65),
('8012280', 'Lutherstadt Wittenberg Altstadt', 'Lutherstadt Wittenberg', 'LWET', 51.863767, 12.641431, 46),
('8012282', 'Lutherstadt Wittenberg-Piesteritz', 'Lutherstadt Wittenberg', 'LWP', 51.871862, 12.596775, 68.25),
('8012284', 'Machern (Sachs)', 'Machern', 'LMAC', 51.357628, 12.627757, 38.15),
('8012285', 'Leipzig-Lützschena', 'Lützschena', 'LLA', 51.390057, 12.293091, 84),
('8012287', 'Magdeburg Südost', 'Magdeburg', 'LMSO', 52.07019, 11.669977, 117.75),
('8012289', 'Magdeburg-Eichenweiler', 'Magdeburg', 'LMGE', 52.166448, 11.657982, 124.25),
('8012291', 'Magdeburg-Salbke', 'Magdeburg', 'LMSA', 52.080745, 11.656447, 123.1),
('8012292', 'Magdeburg-Sudenburg', 'Magdeburg', 'LMS', 52.120426, 11.597136, 48.85),
('8012295', 'Mahlwinkel', 'Mahlwinkel', 'LMW', 52.39373, 11.788824, 21.1),
('8012300', 'Mansfeld (Südharz)', 'Mansfeld', 'LMAS', 51.600325, 11.452086, 16),
('8012302', 'Marienborn', 'Marienborn', 'LMBN', 52.197904, 11.123269, 25.5),
('8012304', 'Markkleeberg Nord', 'Markkleeberg', 'LMAN', 51.287998, 12.372204, 173.05),
('8012305', 'Marke', 'Schierau', 'LMAR', 51.7411, 12.257028, 27.45),
('8012308', 'Markkleeberg', 'Markkleeberg', 'LMA', 51.279029, 12.372615, 199.75),
('8012309', 'Markkleeberg Mitte', 'Markkleeberg', 'LMAM', 51.280182, 12.369742, 199.75),
('8012311', 'Markranstädt', 'Markranstädt', 'LMKS', 51.30718, 12.22476, 80.55),
('8012312', 'Marksuhl', 'Gerstungen', 'UML', 50.90835, 10.224589, 27.4),
('8012314', 'Marlishausen', 'Wipfratal', 'UMAH', 50.819504, 11.010056, 32.2),
('8012315', 'Marquardt', 'Potsdam', 'BMQU', 52.458881, 12.971627, 39.95),
('8012316', 'Martensdorf', 'Niepars', 'WMTF', 54.300918, 12.930252, 17.7),
('8012317', 'Martinroda', 'Martinroda', 'UMT', 50.733145, 10.880943, 31.4),
('8012318', 'Meißen Altstadt', 'Meißen', 'DMEA', 51.159084, 13.4730953, 70.15),
('8012320', 'Mechterstädt', 'Mechterstädt-Sättelstädt', 'UME', 50.943778, 10.521367, 31.1),
('8012321', 'Dorf Mecklenburg', 'Dorf Mecklenburg', 'WMK', 53.842932, 11.471343, 23.3),
('8012322', 'Medewitz (Mark)', 'Medewitz ( Mark )', 'BMZ', 52.060706, 12.391829, 16.15),
('8012323', 'Meerane', 'Meerane', 'DMA', 50.8506212, 12.4575841, 39),
('8012326', 'Meißen', 'Meißen', 'DME', 51.162957, 13.482522, 108.8),
('8012327', 'Meißen Triebischtal', 'Meißen / Triebischtal', 'DMT', 51.152472, 13.462529, 43.65),
('8012328', 'Meitzendorf', 'Barleben', 'LME', 52.209394, 11.558967, 29.25),
('8012329', 'Melchow', 'Melchow', 'WMCH', 52.774871, 13.694375, 28.8),
('8012332', 'Mellingen (Thür)', 'Mellingen', 'UMEN', 50.950094, 11.394318, 29.8),
('8012333', 'Mengersgereuth-Hämmern', 'Mengersgereuth-Hämmern', 'UMGH', 50.392892, 11.118299, 15.9),
('8012334', 'Mengersgereuth-Hämmern Ost', 'Mengersgereuth-Hämmern', 'UMHO', 50.389471, 11.127745, 19.9),
('8012339', 'Merseburg Bergmannsring', 'Merseburg', 'LMGB', 51.337371, 11.989651, 32.7),
('8012341', 'Cottbus-Merzdorf', 'Cottbus', 'BMZD', 51.76891, 14.366669, 37.35),
('8012343', 'Leipzig-Völkerschlachtdenkmal', 'Leipzig', 'LLVD', 51.3187413, 12.4062842, 332.05),
('8012344', 'Leipzig Miltitzer Allee', 'Leipzig-Grünau', 'LMIA', 51.315353, 12.267345, 56.6),
('8012351', 'Mieste', 'Mieste', 'LMST', 52.48375, 11.204771, 27.45),
('8012352', 'Miesterhorst', 'Miesterhorst', 'LMT', 52.466251, 11.120178, 22.5),
('8012354', 'Miltern', 'Miltern', 'LMI', 52.563344, 11.936624, 24),
('8012355', 'Leipzig Miltitz', 'Leipzig', 'LMIZ', 51.325316, 12.25503, 112.35),
('8012358', 'Miltzow', 'Miltzow', 'WMI', 54.200949, 13.1974581, 28.7),
('8012362', 'Mistorf', 'Mistorf', 'WMIS', 53.880497, 12.123044, 17.15),
('8012367', 'Mittelschmalkalden', 'Schmalkalden', 'UMSK', 50.717714, 10.400055, 24.55),
('8012369', 'Mittweida', 'Mittweida', 'DMW', 50.987545, 12.959863, 49.95),
('8012370', 'Mixdorf', 'Mixdorf', 'BMX', 52.19778, 14.394802, 25.55),
('8012371', 'Mockrehna', 'Mockrehna', 'LMRN', 51.505606, 12.819504, 38.85),
('8012373', 'Mögelin', 'Premnitz', 'LMGI', 52.560089, 12.329815, 31.95),
('8012375', 'Leipzig-Mölkau', 'Leipzig', 'LMLK', 51.325238, 12.45982, 53.15),
('8012376', 'Mölln (Meckl)', 'Mölln', 'WMOE', 53.585939, 13.084507, 23.4),
('8012377', 'Mönchhagen', 'Mönchhagen', 'WMN', 54.14357, 12.225336, 24.75),
('8012378', 'Möringen (Altm)', 'Möringen (Altm)', 'LMGN', 52.581661, 11.748849, 23.55),
('8012381', 'Möser', 'Möser', 'LMOS', 52.218981, 11.78462, 22.2),
('8012384', 'Moidentin', 'Dorf Mecklenburg', 'WMOI', 53.806071, 11.481918, 12),
('8012388', 'Mosel', 'Zwickau', 'DML', 50.783598, 12.481399, 40.45),
('8012390', 'Mücheln (Geiseltal)', 'Mücheln (Geiseltal)', 'LMCH', 51.307641, 11.804437, 24.15),
('8012391', 'Mücka', 'Mücka', 'BMC', 51.319529, 14.708179, 25.05),
('8012392', 'Mücheln (Geiseltal) - Stadt', 'Mücheln', 'LMCZ', 51.303855, 11.813771, 34.6),
('8012393', 'Mühlanger', 'Mühlanger', 'LMUA', 51.855712, 12.748212, 37.65),
('8012394', 'Mühlbach (b Pirna)', 'Müglitztal OT Mühlbach', 'DMHL', 50.9141176, 13.8187838, 27.2),
('8012400', 'Müllrose', 'Müllrose', 'BMR', 52.242046, 14.434246, 22.8),
('8012401', 'München (b Bad Berka)', 'Bad Berka', 'UMU', 50.870051, 11.254596, 22.2),
('8012407', 'Mulda (Sachs)', 'Mulda', 'DMUL', 50.808999, 13.413153, 15.4),
('8012408', 'Muldenhütten', 'Hilbersdorf', 'DMH', 50.905685, 13.3888042, 30.3),
('8012409', 'Muldenstein', 'Friedersdorf', 'LMD', 51.667787, 12.354047, 26.3),
('8012410', 'Nachterstedt-Hoym', 'Nachterstedt', 'LNHM', 51.802908, 11.333025, 22.55),
('8012412', 'Nassau (Erzgeb)', 'Frauenstein Sachs', 'DNA', 50.769601, 13.485766, 14.2),
('8012413', 'Nassenheide', 'Löwenberger Land-Nassenhe', 'WNAS', 52.816919, 13.239198, 34.95),
('8012414', 'Nauendorf (Saalkr)', 'Nauendorf', 'LNAU', 51.6088327, 11.884262, 39.35),
('8012416', 'Naunhof', 'Naunhof', 'LNH', 51.277086, 12.594242, 53.65),
('8012417', 'Nebra', 'Nebra', 'UNE', 51.28344, 11.570126, 37.3),
('8012418', 'Nechlin', 'Uckerland-Nechlin', 'WNL', 53.440927, 13.90288, 16.55),
('8012421', 'Neetzka', 'Neetzka', 'WNA', 53.533518, 13.500838, 22.2),
('8012423', 'Neinstedt', 'Neinstedt', 'LNI', 51.752368, 11.084893, 39.15),
('8012424', 'Nemsdorf-Göhrendorf', 'Nemsdorf-Göhrendorf', 'LNDG', 51.3577735, 11.6606462, 22.85),
('8012425', 'Nennhausen', 'Nennhausen', 'LNS', 52.59991, 12.50279, 26.55),
('8012428', 'Netzeband', 'Temnitzquell OT Netzeband', 'WNED', 52.995556, 12.628103, 16.5),
('8012429', 'Roßbach', 'Naumburg (Saale)', 'UNRO', 51.170649, 11.77953, 22),
('8012430', 'Netzschkau', 'Netzschkau', 'DNZU', 50.611404, 12.244275, 30.85),
('8012436', 'Neu Wokern', 'Groß Wokern', 'WNWO', 53.760033, 12.500916, 23.05),
('8012438', 'Neubukow', 'Neubukow', 'WNB', 54.030779, 11.677763, 24.95),
('8012440', 'Artern', 'Artern', 'UAT', 51.36324, 11.310757, 36.35),
('8012443', 'Neue Schenke', 'Zöllnitz', 'UNS', 50.875388, 11.63763, 37.55),
('8012445', 'Teichland', 'Teichland', 'BT', 51.818613, 14.423813, 27.85),
('8012452', 'Neuhaus-Igelshieb', 'Neuhaus-Igelshieb', 'UNHI', 50.501051, 11.146107, 26.25),
('8012454', 'Neugersdorf', 'Neugersdorf', 'DNF', 50.986636, 14.611635, 47.1),
('8012456', 'Neuhausen (b Cottbus)', 'Neuhausen', 'BNH', 51.68703, 14.41266, 29.55),
('8012458', 'Neuhof (b Zossen)', 'Zossen', 'BNE', 52.139674, 13.479582, 27.1),
('8012460', 'Neukirch (Lausitz) Ost', 'Neukirch', 'DNKO', 51.09075, 14.322047, 42.1),
('8012463', 'Neukirchen-Wyhra', 'Borna', 'LNWY', 51.087846, 12.533536, 32.3),
('8012465', 'Neumühle (Elster)', 'Neumühle (Elster)', 'UNME', 50.7021319, 12.1698368, 26.3),
('8012467', 'Neundorf (Anh)', 'Neundorf (Anh)', 'LN', 51.824698, 11.59376, 22.35),
('8012468', 'Neunhofen', 'Neustadt an der Orla', 'UNH', 50.724345, 11.71444, 22.8),
('8012469', 'Neupetershain', 'Neupetershain', 'BNP', 51.606324, 14.161703, 33),
('8012470', 'Neusalza-Spremberg', 'Neusalza-Spremberg', 'DNP', 51.034251, 14.526247, 15),
('8012471', 'Neusörnewitz', 'Weinböhla', 'DNZ', 51.147553, 13.552767, 45.2),
('8012472', 'Neustadt (Orla)', 'Neustadt (Orla)', 'UNU', 50.73479, 11.757621, 36.05),
('8012474', 'Neustadt-Glewe', 'Neustadt-Glewe', 'WNG', 53.37764, 11.593779, 24.1),
('8012475', 'Neutrebbin', 'Neutrebbin', 'BNTB', 52.676327, 14.237036, 11.55),
('8012478', 'Leipzig Messe', 'Leipzig', 'LNW', 51.396145, 12.389278, 171.3),
('8012479', 'Neuzelle', 'Neuzelle', 'BNZ', 52.098797, 14.648866, 27.35),
('8012482', 'Niederau', 'Niederau', 'DNDR', 51.1760943, 13.5604173, 46.8),
('8012483', 'Niederbobritzsch', 'Bobritzsch', 'DNBO', 50.901389, 13.440637, 29.35),
('8012485', 'Niederfinow', 'Hohenfinow', 'WNW', 52.830668, 13.928948, 31.35),
('8012487', 'Niedergörsdorf', 'Niedergörsdorf', 'LNF', 51.96793, 12.978931, 17.8),
('8012489', 'Niederlehme', 'KW OT Niederlehme', 'BNDL', 52.301976, 13.652526, 30.45),
('8012490', 'Niederndodeleben', 'Niederndodeleben', 'LNR', 52.129976, 11.502663, 27.15),
('8012491', 'Niederoderwitz', 'Oderwitz - Niederoderwitz', 'DNOW', 50.9523, 14.724414, 28.5),
('8012492', 'Gernrode-Niederorschel', 'Gernrode', 'UNDO', 51.383224, 10.416533, 20.65),
('8012493', 'Niederpöllnitz', 'Harth-Pöllnitz', 'UNP', 50.76636, 11.95708, 27.05),
('8012494', 'Niedersachswerfen', 'Niedersachswerfen', 'UNIW', 51.545067, 10.76389, 39.6),
('8012497', 'Niederschlottwitz', 'Glashütte', 'DNDS', 50.889578, 13.810979, 28.35),
('8012498', 'Niederschmalkalden', 'Wernshausen', 'UNSK', 50.716724, 10.375907, 23.05),
('8012500', 'Niederspier', 'Großenehrich', 'UNI', 51.290103, 10.848231, 12),
('8012502', 'Niedertrebra', 'Niedertrebra', 'UNTA', 51.064343, 11.579246, 28.25),
('8012503', 'Niederwartha', 'Dresden', 'DNI', 51.094632, 13.605922, 36.7),
('8012504', 'Niederwillingen', 'Ilmtal', 'UNWL', 50.775457, 11.038709, 24.8),
('8012505', 'Niederwürschnitz', 'Niederwürschnitz', 'DNWZ', 50.718224, 12.754106, 35.8),
('8012506', 'Niemberg', 'Niemberg', 'LNM', 51.552062, 12.099869, 36),
('8012507', 'Nienburg (Saale)', 'Nienburg (Saale)', 'LNB', 51.837951, 11.761533, 25.4),
('8012509', 'Nöbdenitz', 'Nöbdenitz', 'DNB', 50.878906, 12.280657, 13.85),
('8012511', 'Nohra (b Weimar)', 'Weimar', 'UNOH', 50.969222, 11.267304, 27.7),
('8012512', 'Nohra (Wipper)', 'Nohra(Wipper)', 'UNA', 51.443037, 10.698478, 17.3),
('8012516', 'Nordhausen-Salza', 'Nordhausen', 'UNSA', 51.515111, 10.77314, 70),
('8012523', 'Nünchritz', 'Nünchritz', 'DNUN', 51.302649, 13.39197, 33.75),
('8012524', 'Obergrunstedt', 'Nohra', 'UOGR', 50.955595, 11.270746, 22.2),
('8012526', 'Oberholz', 'Großpösna', 'LOH', 51.257796, 12.506422, 40.75),
('8012527', 'Oberlauscha', 'Lauscha', 'UOLA', 50.484953, 11.156265, 25.25),
('8012528', 'Oberlichtenau', 'Lichtenau', 'DOBL', 50.907914, 12.959276, 28.7),
('8012530', 'Oberoderwitz Oberdorf', 'Oderwitz', 'DOZO', 50.973831, 14.678718, 22.65),
('8012532', 'Oberröblingen (Helme)', 'Sangerhausen', 'UOR', 51.441136, 11.297069, 19.4),
('8012533', 'Oberrohn', 'Tiefenort', 'UORO', 50.849861, 10.214108, 24.9),
('8012534', 'Oberrothenbach', 'Zwickau', 'DOH', 50.763883, 12.475776, 40.8),
('8012535', 'Oberschlottwitz', 'Glashütte', 'DOSC', 50.87055, 13.814493, 25.95),
('8012537', 'Obersdorf', 'Müncheberg OT Obersdorf', 'BOB', 52.536966, 14.167862, 14.25),
('8012540', 'Obervogelgesang (Kr Pirna)', 'Pirna-Obervogelgesang', 'DOG', 50.949797, 13.989919, 35.55),
('8012541', 'Oberweimar', 'Weimar', 'UOB', 50.9659342, 11.3548744, 43.2),
('8012546', 'Ochtmersleben', 'Ochtmersleben', 'LOL', 52.144442, 11.381105, 31.3),
('8012549', 'Oderin', 'Halbe', 'BOD', 52.074916, 13.726923, 29.15),
('8012550', 'Oederan', 'Oederan', 'DOR', 50.8572216, 13.1747907, 33.1),
('8012551', 'Oegeln', 'Beeskow', 'BOEG', 52.1727276, 14.2708701, 25.8),
('8012552', 'Oehna', 'Niedergörsdorf', 'LOEH', 51.93305, 13.048201, 16.5),
('8012553', 'Oelsnitz (Erzgeb)', 'Oelsnitz', 'DOE', 50.734178, 12.693933, 26.7),
('8012554', 'Oelsnitz (Vogtl)', 'Oelsnitz', 'DOV', 50.41323, 12.159, 54.7),
('8012555', 'Oertzenhof', 'Helpt', 'WOE', 53.518083, 13.573119, 23.7),
('8012563', 'Oppurg', 'Oppurg', 'UOG', 50.7058793, 11.6506791, 26.75),
('8012565', 'Ortrand', 'Ortrand', 'BORT', 51.373633, 13.764948, 26),
('8012567', 'Oßmannstedt', 'Oßmannstedt', 'UOM', 51.0190867, 11.4252984, 27.95),
('8012568', 'Osterburg', 'Osterburg', 'LOB', 52.787668, 11.760386, 25.95),
('8012570', 'Osternienburg', 'Osternienburg', 'LOST', 51.783518, 12.03059, 0),
('8012572', 'Osterweddingen', 'Sülzetal', 'LON', 52.049135, 11.575921, 74.45),
('8012576', 'Ostrau', 'Ostrau', 'DOU', 51.200294, 13.166405, 25.15),
('8012582', 'Rostock Torfbrücke', 'Rostock', 'WGMS', 54.241758, 12.227735, 24.15),
('8012583', 'Graal-Müritz', 'Graal Müritz', 'WGM', 54.248777, 12.245387, 16.45),
('8012584', 'Graal-Müritz-Koppelweg', 'Graal-Müritz-Koppelweg', 'WGMW', 54.24589, 12.237167, 25.4),
('8012593', 'Ottendorf (b Mittweida)', 'Lichtenau', 'DOF', 50.935117, 12.952856, 26.7),
('8012594', 'Ottendorf-Okrilla Hp', 'Ottendorf', 'DOK', 51.1866768, 13.8359553, 22.2),
('8012595', 'Ottendorf-Okrilla Nord', 'Ottendorf-Okrilla', 'DON', 51.1970686, 13.8351131, 22.2),
('8012596', 'Ottendorf-Okrilla Süd', 'Ottendorf-Okrilla', 'DOS', 51.1779675, 13.8249153, 26.95),
('8012597', 'Otterwisch', 'Otterwisch', 'LOTW', 51.200328, 12.601793, 27.5),
('8012599', 'Ovelgünne', 'Ovelgünne', 'LOV', 52.141807, 11.26943, 26.25),
('8012603', 'Papendorf', 'Papendorf', 'WPF', 54.036604, 12.137318, 16.65),
('8012604', 'Papiermühle (Kr Stadtroda)', 'Bollberg', 'UPM', 50.8853144, 11.7901808, 12.6),
('8012605', 'Kunersdorf', 'Kolkwitz', 'BPA', 51.76864, 14.188364, 34),
('8012609', 'Parkentin', 'Parkentin', 'WPA', 54.081256, 11.978983, 34),
('8012610', 'Pasewalk Ost', 'Pasewalk', 'WPO', 53.50957, 14.009312, 10.8),
('8012611', 'Passow (Uckermark)', 'Passow', 'WPS', 53.148702, 14.10137, 19.55),
('8012614', 'Paulinenaue', 'Paulinenaue', 'WPAU', 52.675892, 12.71327, 26.35),
('8012615', 'Paulinzella', 'Rottenbach', 'UPA', 50.701106, 11.10596, 13.1),
('8012619', 'Peißen', 'Peißen', 'LPE', 51.500814, 12.059642, 15),
('8012621', 'Peitz Ost', 'Peitz', 'BPO', 51.843979, 14.449422, 30.1)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8012622', 'Perleberg', 'Perleberg', 'WPB', 53.071255, 11.852322, 45.55),
('8012623', 'Petergrube', 'Borna', 'LPB', 51.098402, 12.503348, 20.75),
('8012627', 'Petershagen (Uckermark)', 'Casekow Luckow-Petershage', 'WPE', 53.239977, 14.252349, 11.95),
('8012628', 'Petershain', 'Quitzdorf a S- Petershain', 'BPE', 51.316536, 14.751237, 13.8),
('8012629', 'Petersroda', 'Petersroda', 'LPRO', 51.569958, 12.2853488, 38.9),
('8012636', 'Pillgram', 'Jacobsdorf', 'BPIL', 52.336898, 14.398532, 27.3),
('8012637', 'Pinnow (Uckermark)', 'Pinnow', 'WPIN', 53.065342, 14.088742, 25.15),
('8012639', 'Pirk', 'Burgstein', 'DPK', 50.427529, 12.0762813, 27.6),
('8012640', 'Pirna-Copitz', 'Pirna', 'DPIC', 50.96811, 13.933872, 31),
('8012641', 'Pirna-Copitz Nord', 'Pirna', 'DPIN', 50.977611, 13.935361, 25.25),
('8012643', 'Plate (Meckl)', 'Plate', 'WPLM', 53.553205, 11.507024, 38.6),
('8012646', 'Plauen (Vogtl) West', 'Plauen', 'DPW', 50.494412, 12.113439, 62.7),
('8012650', 'Plessa', 'Plessa', 'BP', 51.470851, 13.616847, 33.6),
('8012651', 'Plüschow', 'Plüschow', 'WPSW', 53.837064, 11.285845, 13),
('8012654', 'Pölchow', 'Pölchow', 'WPOE', 54.011031, 12.121127, 18.9),
('8012656', 'Pönitz (b Leipzig)', 'Taucha', 'LPOE', 51.408536, 12.514432, 33.25),
('8012657', 'Pößneck ob Bf', 'Pößneck', 'UPS', 50.690293, 11.588338, 31.45),
('8012658', 'Pößneck unt Bf', 'Pößneck', 'UPSU', 50.700536, 11.606872, 47.55),
('8012660', 'Pommritz', 'Hochkirch - Pommritz', 'DPOM', 51.159015, 14.5747, 22.8),
('8012661', 'Ponitz', 'Ponitz', 'DPO', 50.857778, 12.416664, 13.35),
('8012662', 'Porschdorf (Kr Pirna)', 'Porschdorf', 'DPSC', 50.943184, 14.138576, 11.4),
('8012663', 'Porstendorf', 'Neuengönna', 'UPF', 50.976993, 11.645489, 29.85),
('8012666', 'Potsdam Hbf', 'Potsdam', 'BPD', 52.391509, 13.0667031, 602.6),
('8012668', 'Premnitz Nord', 'Premnitz', 'LPZ', 52.535968, 12.333494, 35.2),
('8012669', 'Premnitz Zentrum', 'Premnitz', 'LPZS', 52.529136, 12.343138, 40.1),
('8012673', 'Pretzier (Altm)', 'Pretzier (Altm)', 'LPRZ', 52.836436, 11.26454, 29.2),
('8012675', 'Prittitz', 'Prittitz', 'UPZ', 51.15841, 11.937331, 26.35),
('8012676', 'Pritzerbe', 'Havelsee', 'LPI', 52.499581, 12.458652, 22.95),
('8012677', 'Pritzier', 'Pritzier', 'WPRZ', 53.364971, 11.08356, 29.55),
('8012678', 'Prödel', 'Prödel', 'LPRL', 52.03764, 11.913342, 25.2),
('8012679', 'Prösen', 'Röderland', 'DPRO', 51.435058, 13.488394, 25.95),
('8012680', 'Prösen West', 'Röderland', 'DPRW', 51.424961, 13.470221, 20.1),
('8012681', 'Prösen Ost', 'Röderland', 'BPW', 51.425299, 13.500532, 21.35),
('8012682', 'Profen', 'Elsteraue', 'LPR', 51.130458, 12.210933, 40.5),
('8012683', 'Prora', 'Binz', 'WPRA', 54.444986, 13.564057, 61.15),
('8012684', 'Prora Ost', 'Binz', 'WPRO', 54.43006, 13.574515, 40.9),
('8012685', 'Pulsnitz', 'Pulsnitz', 'DPUL', 51.188162, 14.013795, 29.05),
('8012686', 'Pulsnitz Süd', 'Pulsnitz', 'DPUS', 51.1797331, 14.0077186, 26.55),
('8012688', 'Putzkau', 'Schmölln - Putzkau', 'DPT', 51.103124, 14.23577, 21.5),
('8012697', 'Rackwitz (B Leipzig)', 'Rackwitz', 'LRK', 51.440318, 12.37513, 35.95),
('8012698', 'Raddusch', 'Vetschau/Spreewald', 'BRAD', 51.815858, 14.032354, 34),
('8012699', 'Radeberg', 'Radeberg', 'DRAG', 51.111752, 13.912539, 91.95),
('8012700', 'Radebeul-Weintraube', 'Radebeul', 'DRBT', 51.1031245, 13.6557484, 137.4),
('8012701', 'Radebeul-Zitzschewig', 'Radebeul', 'DRBZ', 51.1145117, 13.60668, 66.15),
('8012703', 'Wustrau-Radensleben', 'Neuruppin', 'WRDN', 52.857264, 12.897265, 15.85),
('8012704', 'Radis', 'Kemberg OT Radis', 'LRA', 51.754704, 12.504183, 29.55),
('8012705', 'Rätzlingen', 'Oebisfelde-Weferlingen', 'LRI', 52.409035, 11.123409, 20.3),
('8012707', 'Raguhn', 'Raguhn', 'LRH', 51.708391, 12.270894, 41.85),
('8012710', 'Rakow', 'Süderholz', 'WRAK', 54.048156, 13.045942, 17.9),
('8012711', 'Rambin (Rügen)', 'Rambin (Rügen)', 'WRMB', 54.353429, 13.207813, 24.9),
('8012713', 'Rangsdorf', 'Rangsdorf', 'BRSF', 52.293948, 13.43089, 76.5),
('8012716', 'Rastow', 'Rastow', 'WRW', 53.458156, 11.430859, 33.45),
('8012719', 'Rathmannsdorf (Kr Pirna)', 'Rathmannsdorf', 'DRD', 50.927042, 14.130838, 11.9),
('8012723', 'Rauenstein (Thür)', 'Rauenstein (Thür)', 'URAU', 50.412253, 11.047486, 18.9),
('8012724', 'Raun', 'Bad Brambach', 'DRU', 50.2598786, 12.2932452, 12.15),
('8012727', 'Rechenberg', 'Rechenberg', 'DRBG', 50.733931, 13.559902, 10.2),
('8012729', 'Reddelich', 'Reddelich', 'WRDL', 54.085241, 11.849531, 23.95),
('8012731', 'Regis-Breitingen', 'Regis-Breitingen', 'LRB', 51.083548, 12.426039, 36.4),
('8012733', 'Potsdam-Rehbrücke', 'Nuthetal', 'BRC', 52.358298, 13.098232, 162.6),
('8012734', 'Rehfeld (b Falkenberg/Elster)', 'Falkenberg (Elster)', 'LRF', 51.579726, 13.153331, 8.85),
('8012735', 'Rehfelde', 'Rehfelde', 'BRE', 52.528418, 13.922803, 24.9),
('8012737', 'Rehna', 'Rehna', 'WRA', 53.774263, 11.049747, 18.65),
('8012738', 'Reichenbach (Oberlausitz)', 'Reichenbach', 'DRCH', 51.135472, 14.796362, 33.2),
('8012739', 'Reichenbach (Vogtl) ob Bf', 'Reichenbach', 'DRC', 50.627777, 12.29312, 84),
('8012742', 'Reinhardsbrunn-Friedrichroda', 'Reinhardsbrunn-Friedrichr', 'URN', 50.863498, 10.562728, 51.05),
('8012743', 'Reinsdorf (b Nebra)', 'Nebra (Unstrut)', 'URDN', 51.297997, 11.601464, 21),
('8012750', 'Rentwertshausen', 'Rentwertshausen', 'URH', 50.455159, 10.432284, 27),
('8012751', 'Rentzschmühle', 'Pöhl', 'URM', 50.575007, 12.157813, 13.2),
('8012756', 'Reurieth', 'Reurieth', 'URR', 50.459791, 10.653519, 21.6),
('8012757', 'Reußen', 'Landsberg', 'LRE', 51.503201, 12.134346, 18.15),
('8012758', 'Reuterstadt Stavenhagen', 'Reuterstadt Stavenhagen', 'WRST', 53.706919, 12.9142, 28),
('8012759', 'Reuth (b Plauen/Vogtl)', 'Reuth', 'DRTH', 50.475859, 11.954337, 7.35),
('8012762', 'Ribnitz-Damgarten Ost', 'Ribnitz', 'WRIO', 54.251016, 12.487015, 20.4),
('8012763', 'Ribnitz-Damgarten West', 'Ribnitz', 'WRI', 54.239176, 12.436965, 44.7),
('8012766', 'Riestedt', 'Sangerhausen', 'URIE', 51.484021, 11.379856, 22.55),
('8012767', 'Rietschen', 'Rietschen', 'BRI', 51.3986869, 14.7839177, 40.85),
('8012769', 'Ringleben-Gebesee', 'Ringleben-Gebesee', 'URGS', 51.104096, 10.957993, 22.25),
('8012770', 'Ritschenhausen', 'Ritschenhausen', 'URI', 50.512863, 10.429506, 17),
('8012775', 'Rodewisch', 'Rodewisch', 'DROW', 50.528653, 12.395337, 59.05),
('8012777', 'Rodleben', 'Dessau-Roßlau', 'LROD', 51.897486, 12.21729, 28.8),
('8012781', 'Rödlitz-Hohndorf', 'Lichtenstein (Sachsen)', 'DRDF', 50.742252, 12.654033, 24.8),
('8012785', 'Roggentin', 'Roggentin', 'WRGT', 54.073494, 12.213086, 31.25),
('8012787', 'Rohr (Thür)', 'Rohr', 'UROH', 50.571588, 10.515839, 22.05),
('8012788', 'Roitzsch (Kr Bitterfeld)', 'Roitzsch', 'LROI', 51.5706549, 12.2631884, 41.3),
('8012796', 'Roßla', 'Roßla', 'UROS', 51.462881, 11.065487, 26.5),
('8012801', 'Rostock Parkstraße', 'Rostock', 'WRHP', 54.085243, 12.10789, 311.95),
('8012803', 'Rostock-Bramow', 'Rostock', 'WRB', 54.101746, 12.090548, 214.2),
('8012805', 'Rostock Holbeinplatz', 'Rostock', 'WRHO', 54.0933, 12.099466, 231.7),
('8012806', 'Rostock Kassebohm', 'Rostock-Kassebohm', 'WRK', 54.079425, 12.163316, 83.05),
('8012807', 'Rostock-Marienehe', 'Rostock-Marienehe', 'WRMA', 54.111774, 12.080072, 210.6),
('8012811', 'Rothenstein (Saale)', 'Rothenstein (Saale)', 'UROT', 50.851148, 11.609223, 42.85),
('8012816', 'Rückersdorf', 'Rückersdorf', 'BRO', 51.567358, 13.574281, 12.45),
('8012817', 'Leipzig-Rückmarsdorf', 'Leipzig', 'LRMF', 51.341871, 12.282668, 52.45),
('8012819', 'Rüdnitz', 'Rüdnitz', 'WRZ', 52.717704, 13.63634, 38.3),
('8012823', 'Ruppertsgrün', 'Pöhl', 'DRUG', 50.575023, 12.176392, 21.45),
('8012824', 'Ruthenbeck', 'Friedrichsruhe', 'WRU', 53.545245, 11.711168, 34.4),
('8012826', 'Sättelstädt', 'Hörselberg-Hainich', 'USAE', 50.945914, 10.480338, 27.9),
('8012830', 'Sachsendorf (b Calbe)', 'Sachsendorf', 'LSAD', 51.870054, 11.865517, 26.75),
('8012831', 'Sachsenhausen (Nordb)', 'Oranienburg/Sachsenhausen', 'BSAH', 52.772269, 13.251867, 31.7),
('8012832', 'Sagard', 'Sagard', 'WSAG', 54.524379, 13.564956, 30.25),
('8012835', 'Samtens', 'Samtens', 'WSAM', 54.354116, 13.290177, 24.9),
('8012839', 'Sandförde', 'Jatznick', 'WSAF', 53.563981, 13.971273, 18.3),
('8012840', 'Sandhagen (b Bad Doberan)', 'Neubukow', 'WSAN', 54.052785, 11.740909, 22.7),
('8012841', 'Sanitz (b Rostock)', 'Sanitz', 'WSTZ', 54.07506, 12.376588, 25.85),
('8012843', 'Sassnitz', 'Sassnitz', 'WSZ', 54.516284, 13.637909, 33.9),
('8012852', 'Schalkau', 'Schalkau', 'USCK', 50.400554, 11.001731, 19.4),
('8012854', 'Schalkau-Mitte', 'Schalkau', 'USKM', 50.396618, 11.008687, 11.9),
('8012855', 'Wendisch-Rietz', 'Wendich-Rietz', 'BSH', 52.206826, 14.009652, 25.05),
('8012856', 'Scharstorf', 'Prisannewitz/Scharstorf', 'WST', 53.970079, 12.245847, 17.65),
('8012862', 'Schierstedt', 'Schierstedt', 'LSIS', 51.751526, 11.521195, 31.2),
('8012863', 'Schkeuditz West', 'Schkeuditz West', 'LSDW', 51.40291, 12.195667, 42.5),
('8012864', 'Schirgiswalde-Kirschau', 'Schirgiswalde', 'DSWK', 51.0795664, 14.4267654, 29.9),
('8012865', 'Schkeuditz', 'Schkeuditz', 'LSD', 51.40239, 12.222169, 130.85),
('8012867', 'Schkopau', 'Schkopau', 'LSP', 51.3889934, 11.9920975, 56.85),
('8012869', 'Görlitz-Rauschwalde', 'Görlitz-Rauschwalde', 'DGRA', 51.149078, 14.93601, 59.85),
('8012870', 'Schleife', 'Schleife', 'BSFE', 51.5354316, 14.5321012, 33.05),
('8012881', 'Schmalkalden Fachhochschule', 'Schmalkalden', 'USMS', 50.716422, 10.463487, 37.85),
('8012888', 'Schmilka-Hirschmühle', 'Reinhardsdorf-Schöna', 'DSMI', 50.889918, 14.228419, 57.2),
('8012889', 'Schmölln (Thür)', 'Schmölln (Thür)', 'DSM', 50.898319, 12.354899, 53.6),
('8012890', 'Schmölln (Oberlausitz)', 'Schmölln', 'DSML', 51.119755, 14.227957, 22.25),
('8012895', 'Schneeberg (Mark)', 'Beeskow', 'BSB', 52.164558, 14.329917, 26.3),
('8012897', 'Luckaitztal', 'Luckaitztal', 'BSNZ', 51.685047, 14.001704, 23.7),
('8012898', 'Schöna', 'Reinhardsdorf-Schöna', 'DSN', 50.875903, 14.234719, 22.6),
('8012899', 'Schönau (Hörsel)', 'Wutha-Farnroda', 'USU', 50.94522, 10.429779, 29.35),
('8012902', 'Schönberg (Meckl)', 'Schönberg', 'WSBG', 53.85338, 10.92787, 28.3),
('8012903', 'Schönborn (b Doberlug)', 'Schönborn', 'BSBD', 51.602008, 13.468048, 28.85),
('8012907', 'Schönebeck-Bad Salzelmen', 'Schönebeck (Elbe)', 'LSBE', 51.998364, 11.723627, 36.45),
('8012908', 'Schöneck (Vogtl)', 'Schöneck', 'DSCK', 50.395988, 12.343357, 34.2),
('8012914', 'Schönfließ Dorf', 'Lebus', 'BSOE', 52.437028, 14.472814, 11.75),
('8012918', 'Schönow (Uckermark)', 'Passow-Schönow', 'WSCN', 53.184946, 14.153814, 14.1),
('8012919', 'Schönstedt', 'Schönstedt', 'USCS', 51.120752, 10.585823, 15.6),
('8012923', 'Schönwalde (Spreewald)', 'Schönwalde', 'BSCH', 51.990797, 13.777723, 26.65),
('8012927', 'Schüptitz', 'Steinsdorf', 'USP', 50.7227608, 12.0298684, 5.4),
('8012929', 'Schwallungen', 'Schwallungen', 'USWL', 50.689385, 10.346514, 31.3),
('8012933', 'Schwanheide', 'Schwanheide', 'WSAH', 53.428156, 10.689993, 25.35),
('8012934', 'Schwante', 'Oberkrämer - Schwante', 'BSHE', 52.734683, 13.091733, 32.65),
('8012940', 'Schwerin Mitte', 'Schwerin', 'WSMI', 53.626911, 11.405334, 505.45),
('8012941', 'Schwarzheide Ost', 'Schwarzheide', 'BSRO', 51.473649, 13.890799, 24.1),
('8012942', 'Schwarzkollm', 'Hoyerswerda-Schwarzkollm', 'BSKL', 51.443187, 14.133566, 23.85),
('8012943', 'Schwedt (Oder)', 'Schwedt / Oder', 'WSC', 53.063069, 14.290507, 17.15),
('8012944', 'Schwedt (Oder) Mitte', 'Schwedt / Oder', 'WSCT', 53.068323, 14.271588, 68.55),
('8012946', 'Schweikershain', 'Erlau', 'DSKH', 51.0377915, 12.9557133, 28.1),
('8012947', 'Schweinsburg-Culten', 'Neukirchen', 'DSU', 50.78714, 12.369588, 17.6),
('8012951', 'Schwerin Süd', 'Schwerin', 'WSS', 53.574273, 11.376636, 92.4),
('8012953', 'Schwerin-Lankow', 'Schwerin', 'WSL', 53.656656, 11.369536, 37.35),
('8012954', 'Schwerin-Warnitz', 'Schwerin', 'WSWZ', 53.6617, 11.345565, 34.75),
('8012957', 'Caputh-Schwielowsee', 'Caputh-Schwielowsee', 'BSIS', 52.340976, 12.980368, 44.15),
('8012959', 'Sebnitz (Sachs)', 'Sebnitz', 'DSEB', 50.9758353, 14.2721683, 24.85),
('8012960', 'Schwerin-Margaretenhof', 'Schwerin', 'WSMH', 53.658552, 11.360973, 37.25),
('8012961', 'Seebach (Kr Mühlhausen)', 'Weinbergen', 'USE', 51.170012, 10.521193, 17.25),
('8012965', 'Seebergen', 'Drei Gleichen', 'USB', 50.92927, 10.792702, 27.65),
('8012966', 'Seefeld (Mark)', 'Werneuchen-Seefeld+Löhme', 'BSEE', 52.618294, 13.675987, 27.4),
('8012967', 'Seehausen (Altm)', 'Seehausen (Altm)', 'LSNA', 52.885775, 11.743515, 29.05),
('8012968', 'Seehausen (Uckermark)', 'Oberuckersee Seehausen', 'WSEE', 53.221367, 13.884201, 16.05),
('8012973', 'Seelow (Mark)', 'Seelow (Mark)', 'BSLO', 52.538198, 14.394413, 22.65),
('8012975', 'Seerhausen', 'Stauchitz', 'DSRH', 51.270271, 13.240079, 26.65),
('8012981', 'Seitschen', 'Göda-Seitschen', 'DSEN', 51.153767, 14.325332, 25.3),
('8012984', 'Seltendorf', 'Seltendorf', 'USEL', 50.386897, 11.064095, 16.15),
('8012993', 'Silberhausen', 'Silberhausen', 'USI', 51.319425, 10.34241, 38.55),
('8012998', 'Singen (Thür)', 'Ilmtal', 'USGN', 50.727804, 11.067263, 24.85),
('8013002', 'Sohl', 'Bad Elster', 'DSOL', 50.2756552, 12.2824359, 14),
('8013003', 'Sohland', 'Sohland', 'DSOH', 51.053738, 14.431926, 41.65),
('8013004', 'Sollstedt', 'Sollstedt', 'USOL', 51.413673, 10.529848, 30.15),
('8013005', 'Solpke', 'Solpke', 'LSK', 52.500416, 11.294178, 27.3),
('8013008', 'Sonneberg (Thür) Hbf', 'Sonneberg (Thür)', 'USO', 50.355078, 11.168848, 64.3),
('8013009', 'Sonneberg (Thür) Nord', 'Sonneberg (Thür)', 'USON', 50.365478, 11.20755, 28.15),
('8013010', 'Sonneberg (Thür) Ost', 'Sonneberg (Thür)', 'USOO', 50.352252, 11.201293, 29.15),
('8013011', 'Sonneberg (Thür) West', 'Sonneberg (Thür)', 'USOW', 50.368031, 11.159071, 13.9),
('8013017', 'Sponholz', 'Sponholz', 'WSP', 53.563854, 13.366401, 31.55),
('8013018', 'Spornitz', 'Spornitz', 'WSPO', 53.412351, 11.710976, 31.65),
('8013021', 'Berlin-Staaken', 'Berlin', 'BSTA', 52.537693, 13.141367, 168.15),
('8013022', 'Stadt Wehlen (Sachs)', 'Stadt Wehlen', 'DWH', 50.953718, 14.032242, 35.55),
('8013023', 'Stadtilm', 'Stadtilm', 'USTM', 50.766956, 11.070817, 31.3),
('8013025', 'Stadtroda', 'Stadtroda', 'USR', 50.868216, 11.722792, 78.45),
('8013029', 'Stauchitz', 'Stauchitz', 'DSTU', 51.242914, 13.21192, 36.05),
('8013033', 'Steina', 'Hartha', 'DSTI', 51.103359, 13.022657, 23.4),
('8013034', 'Steinach (Thür)', 'Steinach (Thür)', 'USTN', 50.432724, 11.158644, 25),
('8013036', 'Steinach Süd', 'Steinach', 'USTA', 50.423051, 11.166781, 23.25),
('8013037', 'Steinbach-Hallenberg', 'Steinbach-Hallenberg', 'USTH', 50.693163, 10.558086, 37.85),
('8013039', 'Steinfeld (b Stendal)', 'Steinfeld (b Stendal)', 'LSFD', 52.614734, 11.728617, 17.25),
('8013040', 'Steinhausen-Neuburg', 'Neuburg Steinhausen', 'WSNB', 53.942319, 11.596334, 22.2),
('8013045', 'Stendal Hochschule', 'Stendal Hochschule', 'LSFH', 52.616, 11.8478, 40.25),
('8013046', 'Stendal Vorbf', 'Stendal', 'LSV', 52.595836, 11.87129, 24),
('8013047', 'Stenn', 'Lichtentanne', 'DSTN', 50.678758, 12.441635, 27.05),
('8013051', 'Sternfeld', 'Hohenmocker', 'WSE', 53.824775, 13.15042, 17.4),
('8013057', 'Stolpen', 'Stolpen', 'DSTL', 51.037051, 14.08725, 21),
('8013058', 'Storkow (Mark)', 'Storkow (Mark)', 'BSTW', 52.251632, 13.9209, 30.4),
('8013061', 'Stotternheim', 'Erfurt', 'USHM', 51.052351, 11.048324, 35.35),
('8013062', 'Stralsund Rügendamm', 'Stralsund', 'WSRR', 54.305322, 13.107522, 37.3),
('8013064', 'Strausberg Nord', 'Strausberg', 'BSTN', 52.590146, 13.908476, 44.95),
('8013069', 'Strohkirchen', 'Strohkirchen', 'WSTK', 53.398386, 11.318463, 18.4),
('8013070', 'Allee-Center Leipzig', 'Leipzig', 'LSTG', 51.319158, 12.291748, 96.8),
('8013072', 'Subzin-Liessow', 'Laage', 'WSBN', 53.891919, 12.347623, 17.85),
('8013073', 'Sülstorf', 'Sülstorf', 'WSLT', 53.513998, 11.388039, 36.6),
('8013074', 'Sülzenbrücken', 'Wachsenburggemeinde', 'USUE', 50.887391, 10.895873, 47.9),
('8013077', 'Suhl-Heinrichs', 'Suhl-Heinrichs', 'USLH', 50.602098, 10.638454, 41.6),
('8013079', 'Sukow (b Schwerin)', 'Sukow', 'WSU', 53.554785, 11.559558, 49.35),
('8013080', 'Syrau', 'Syrau', 'DSY', 50.544769, 12.085313, 20.55),
('8013083', 'Tangerhütte', 'Tangerhütte', 'LTH', 52.433869, 11.809943, 38.6),
('8013084', 'Tangermünde', 'Tangermünde', 'LTM', 52.545741, 11.969957, 22.7),
('8013085', 'Tangermünde West', 'Tangermünde', 'LTMW', 52.547736, 11.960454, 24),
('8013087', 'Tanndorf', 'Zschadraß', 'DTA', 51.1615533, 12.8481996, 25.5),
('8013089', 'Tannroda', 'Tannroda', 'UTA', 50.862446, 11.247149, 22.2),
('8013090', 'Tantow', 'Tantow', 'WTA', 53.269275, 14.347926, 14.9),
('8013092', 'Taubenheim (Spree)', 'Sohland, OT Taubenheim', 'DTB', 51.0422, 14.480637, 21.75),
('8013093', 'Taucha (b Leipzig)', 'Taucha', 'LTC', 51.3790166, 12.4844706, 162.4),
('8013095', 'Tautenhain', 'Geithain', 'LTNH', 51.0900632, 12.6791078, 23.75),
('8013097', 'Teicha', 'Petersberg', 'LTE', 51.5550546, 11.9592941, 39.6),
('8013100', 'Teltow', 'Teltow', 'BTL', 52.388282, 13.300441, 75.65),
('8013104', 'Teschenhagen', 'Sehlen', 'WTHN', 54.389367, 13.374233, 23.4),
('8013105', 'Teschow', 'Alt Bukow', 'WTOW', 53.994354, 11.637959, 22.2),
('8013106', 'Tessin', 'Tessin', 'WTI', 54.032017, 12.462614, 12.65),
('8013109', 'Groß Köris', 'Groß Köris', 'BTPI', 52.159607, 13.650807, 34.4),
('8013110', 'Teutschenthal', 'Teutschenthal', 'LTT', 51.464358, 11.782738, 23.55),
('8013111', 'Teutschenthal Ost', 'Teutschenthal - Ost', 'LTTO', 51.465749, 11.819821, 30.5),
('8013112', 'Thale Hbf', 'Thale', 'LTL', 51.746047, 11.031048, 27.9),
('8013114', 'Tharandt', 'Tharandt', 'DTH', 50.982872, 13.592111, 56.55),
('8013115', 'Theißen', 'Theißen', 'LT', 51.090429, 12.106626, 25.5),
('8013123', 'Thyrow', 'Trebbin', 'BTHR', 52.247228, 13.259634, 24.5),
('8013124', 'Tiefenau', 'Wülknitz', 'DTFN', 51.390689, 13.413904, 21.9),
('8013125', 'Thale Musestieg', 'Thale', 'LTLM', 51.751434, 11.04688, 34.55),
('8013129', 'Töppeln', 'Kraftsdorf', 'UTP', 50.890855, 12.006161, 26.2),
('8013131', 'Torgelow', 'Torgelow', 'WTO', 53.63462, 14.008758, 32.45),
('8013137', 'Trebbin', 'Trebbin', 'BTN', 52.217618, 13.230382, 29.05),
('8013138', 'Treben-Lehma', 'Treben', 'LTRL', 51.046935, 12.440947, 18.9),
('8013141', 'Trebnitz (Mark)', 'Müncheberg OT Trebnitz', 'BTZ', 52.538262, 14.216504, 14.1),
('8013144', 'Treuen', 'Treuen', 'DTRE', 50.547935, 12.301859, 30.95),
('8013145', 'Treuenbrietzen', 'Treuenbrietzen', 'BTZN', 52.091919, 12.857911, 44.1),
('8013146', 'Treuenbrietzen Süd', 'Treuenbrietzen', 'BTZS', 52.080609, 12.880916, 26.85),
('8013150', 'Triebes', 'Triebes', 'UTB', 50.688044, 12.023306, 32.1),
('8013156', 'Ueckermünde Stadthafen', 'Ueckermünde', 'WUMH', 53.736202, 14.052233, 23.1),
('8013158', 'Uchtspringe', 'Uchtspringe', 'LUS', 52.543674, 11.592243, 25.8),
('8013159', 'Uder', 'Uder', 'UUD', 51.367042, 10.062149, 19.7),
('8013160', 'Uebigau', 'Uebigau', 'LUEB', 51.585421, 13.296519, 18.15),
('8013162', 'Ueckermünde', 'Ueckermünde', 'WUM', 53.733923, 14.05408, 40.7),
('8013164', 'Uhlstädt', 'Uhlstädt', 'UUS', 50.741642, 11.462662, 30.05),
('8013165', 'Uhsmannsdorf', 'Rothenburg (Oberlausitz)', 'BUD', 51.328137, 14.894309, 28.1),
('8013166', 'Uhyst', 'Boxberg / O.L., OT Uhyst', 'BUS', 51.3628449, 14.5090556, 21.05),
('8013168', 'Ulbersdorf', 'Hohnstein', 'DUD', 50.955621, 14.219801, 13.15),
('8013171', 'Unterloquitz', 'Probstzella', 'UUZ', 50.580446, 11.391975, 16),
('8013172', 'Untermaßfeld', 'Untermaßfeld', 'UUM', 50.536633, 10.415475, 25.2),
('8013174', 'Unterwellenborn', 'Unterwellenborn', 'UUW', 50.659253, 11.435073, 33.1),
('8013177', 'Utzedel', 'Utzedel', 'WUTZ', 53.860724, 13.116222, 17.4),
('8013179', 'Vachdorf', 'Vachdorf', 'UVA', 50.529337, 10.538533, 21.6),
('8013180', 'Vahldorf', 'Vahldorf', 'LVA', 52.252389, 11.499764, 24.6),
('8013182', 'Vatterode', 'Mansfeld', 'LVT', 51.5975443, 11.4293003, 4),
('8013183', 'Vehlefanz', 'Oberkrämer', 'BVLZ', 52.722332, 13.114827, 31.55),
('8013184', 'Veilsdorf', 'Veilsdorf', 'UVF', 50.41533, 10.813763, 24.35),
('8013185', 'Velten (Mark)', 'Velten', 'BVLT', 52.684889, 13.172034, 82.55),
('8013186', 'Ventschow', 'Ventschow', 'WVE', 53.787208, 11.580016, 25.95),
('8013188', 'Vetschau', 'Vetschau', 'BV', 51.789759, 14.081023, 52.25),
('8013191', 'Viernau', 'Viernau', 'UVU', 50.667106, 10.558908, 25.85),
('8013192', 'Vieselbach', 'Erfurt', 'UVI', 50.9929503, 11.1383289, 50.15),
('8013194', 'Vinzelberg', 'Käthen', 'LVG', 52.569185, 11.67196, 23.55),
('8013198', 'Vogelsang (Kr Oberhavel)', 'Zehdenick', 'WVOG', 53.037712, 13.385687, 22.2),
('8013201', 'Voigtsgrün', 'Hirschfeld', 'DVO', 50.634018, 12.426541, 15.5),
('8013202', 'Voigtstedt', 'Voigtstedt', 'UVO', 51.391632, 11.306824, 16.7),
('8013205', 'Wahlitz', 'Königsborn', 'LWH', 52.109177, 11.788868, 28.95),
('8013210', 'Walddrehna', 'Heideblick', 'BWA', 51.772723, 13.617249, 14.9),
('8013215', 'Walldorf (Werra)', 'Walldorf', 'UWD', 50.617603, 10.390843, 31.05),
('8013217', 'Wallhausen (Helme)', 'Wallhausen', 'UWAL', 51.4620256, 11.206677, 24),
('8013220', 'Wallwitz (Saalkr)', 'Petersberg', 'LWWZ', 51.581758, 11.921079, 21.6),
('8013221', 'Walschleben', 'Walschleben', 'UWL', 51.067881, 10.955958, 21.75),
('8013222', 'Walsleben', 'Walsleben', 'WWL', 52.947039, 12.679027, 13.2),
('8013223', 'Waltershausen', 'Waltershausen', 'UWN', 50.90073, 10.563743, 41.1),
('8013224', 'Waltershausen-Schnepfenthal', 'Waltershausen-Schnepfenth', 'USNT', 50.883974, 10.576211, 42.75),
('8013226', 'Wandersleben', 'Drei Gleichen', 'UWA', 50.906666, 10.852498, 27),
('8013230', 'Wansleben am See', 'Wansleben am See', 'LWAN', 51.462417, 11.746764, 21.9),
('8013236', 'Warnemünde', 'Rostock', 'WWM', 54.176852, 12.091271, 101),
('8013237', 'Warnemünde Werft', 'Rostock', 'WWMW', 54.16932, 12.085638, 137.8),
('8013238', 'Warnitz (Uckermark)', 'Oberuckersee - Warnitz', 'WWAN', 53.182031, 13.876684, 15.5),
('8013241', 'Waßmannsdorf', 'Waßmannsdorf', 'BWAF', 52.36842, 13.4635305, 150.25),
('8013244', 'Wasserthaleben', 'Wasserthaleben', 'UWTL', 51.2584572, 10.8902943, 18.25),
('8013245', 'Wasungen', 'Wasungen', 'UWS', 50.662895, 10.359287, 26.05),
('8013247', 'Weesenstein', 'Müglitztal-Weesenstein', 'DWSN', 50.936358, 13.862885, 24.2),
('8013248', 'Wefensleben', 'Wefensleben', 'LWF', 52.17694, 11.155205, 24.75),
('8013250', 'Wegenstedt', 'Wegenstedt', 'LWST', 52.387075, 11.208882, 18.75),
('8013251', 'Weida Mitte', 'Weida', 'UWEM', 50.776506, 12.055613, 17.7),
('8013253', 'Weickersdorf (Sachs)', 'Bischofswerda-Weickersd.', 'DWEI', 51.110906, 14.151122, 31.5),
('8013254', 'Weida Altstadt', 'Weida', 'UWEA', 50.76787, 12.058457, 12.6),
('8013256', 'Weimar Berkaer Bf', 'Weimar', 'UWMB', 50.980626, 11.313686, 72.7),
('8013258', 'Weisen', 'Weisen', 'WWSN', 53.025546, 11.787505, 28.75),
('8013259', 'Weißandt-Gölzau', 'Weißandt-Gölzau/ Ort Görz', 'LWG', 51.66967, 12.028765, 29.7),
('8013261', 'Weißenfels West', 'Weißenfels', 'UWWE', 51.194482, 11.943964, 26.45),
('8013266', 'Weimar West', 'Weimar', 'UWMT', 50.988083, 11.311561, 70.6),
('8013267', 'Weinböhla Hp', 'Weinböhla', 'DWE', 51.159098, 13.561549, 85.15),
('8013268', 'Weixdorf', 'Dresden-Weixdorf', 'DWX', 51.1500397, 13.8066763, 22.2),
('8013269', 'Weixdorf Bad', 'Dresden-Weixdorf', 'DWXB', 51.140116, 13.802003, 100.4),
('8013271', 'Wellen (b Magdeburg)', 'Wellen', 'LWL', 52.136163, 11.432138, 31.65),
('8013272', 'Wellmitz', 'Neißemünde', 'BWZ', 52.064644, 14.714896, 26.1),
('8013275', 'Lutherstadt Wittenberg-Labetz', 'Wittenberg', 'LWND', 51.871456, 12.694192, 28.1),
('8013279', 'Joachimsthal Kaiserbahnhof', 'Joachimsthal', 'WWLS', 52.963952, 13.755016, 20.05),
('8013280', 'Werdau Nord', 'Werdau', 'DWND', 50.743676, 12.371521, 38.1),
('8013285', 'Werneuchen', 'Werneuchen', 'BWER', 52.637456, 13.73831, 24.7),
('8013286', 'Wernigerode Elmowerk', 'Wernigerode', 'LWDE', 51.838791, 10.769264, 48.1),
('8013291', 'Werther', 'Werther', 'UWTH', 51.4699192, 10.7421452, 28.25),
('8013295', 'Westewitz-Hochweitzschen', 'Großweitzschen', 'DWES', 51.137616, 13.027851, 21),
('8013297', 'Wetterzeube', 'Wetterzeube', 'LWZE', 51.008351, 12.012642, 33.75),
('8013305', 'Wiesenau', 'Wiesenau', 'BWSU', 52.231321, 14.583905, 25.2),
('8013313', 'Wilmersdorf (b Angermünde)', 'Angermünde-Wilmersdorf', 'WWLD', 53.111628, 13.892457, 27.4),
('8013315', 'Wingerode', 'Wingerode', 'UWIR', 51.389707, 10.240509, 18.6),
('8013318', 'Wipperdorf', 'Wipperdorf', 'UWIP', 51.452958, 10.661064, 17.55),
('8013319', 'Wippra', 'Wippra', 'LWIP', 51.5766161, 11.2815964, 7.65),
('8013322', 'Wittenhagen', 'Wittenhagen', 'WWT', 54.184004, 13.05605, 17.4),
('8013324', 'Wittgensdorf Mitte', 'Chemnitz', 'DWIM', 50.874386, 12.869759, 39.25),
('8013329', 'Wölfershausen', 'Wölfershausen', 'UWLH', 50.491507, 10.436588, 18.8),
('8013333', 'Woffleben', 'Ellrich', 'UWOF', 51.5559675, 10.7213949, 23.85),
('8013334', 'Wolfsgefärth', 'Zedlitz', 'UWOL', 50.816277, 12.07314, 20.8),
('8013335', 'Wolfen (Bitterfeld)', 'Wolfen', 'LWO', 51.661159, 12.279563, 99.95),
('8013336', 'Wolferode', 'Wimmelburg', 'LWOR', 51.512244, 11.508752, 30.85),
('8013344', 'Wolmirstedt', 'Wolmirstedt', 'LWLS', 52.250359, 11.635619, 74.9),
('8013345', 'Woltersdorf (Nuthe-Urstromtal)', 'Woltersdorf (Nuthe-Urstro', 'BWOL', 52.117362, 13.195281, 16.95),
('8013348', 'Wülknitz', 'Wülknitz', 'DWU', 51.369021, 13.389256, 20.65),
('8013349', 'Wünschendorf (Elster) Nord', 'Wünschendorf (Elster)', 'UWFN', 50.817438, 12.077948, 9.6),
('8013350', 'Wünsdorf Waldstadt', 'Zossen', 'BWUE', 52.165559, 13.468145, 40.35),
('8013352', 'Wüstenfelde', 'Sundhagen', 'WWSF', 54.230272, 13.13961, 13.2),
('8013354', 'Schwerin-Wüstmark', 'Schwerin', 'WWST', 53.584045, 11.399627, 53.4),
('8013357', 'Wulfen (Anh)', 'Wulfen', 'LWU', 51.818681, 11.922141, 33.7),
('8013360', 'Wurzbach (Thür)', 'Wurzbach (Thür)', 'UWCH', 50.466172, 11.543131, 17.35),
('8013361', 'Wurzen', 'Wurzen', 'LWZ', 51.364418, 12.738972, 87.25),
('8013362', 'Bennewitz', 'Bennewitz', 'LWZW', 51.355926, 12.70843, 34.65),
('8013365', 'Wusterwitz', 'Wusterwitz', 'LWUZ', 52.385112, 12.37425, 29.55),
('8013366', 'Wutha', 'Wutha', 'UWU', 50.957099, 10.396598, 44.2),
('8013368', 'Zabeltitz', 'Zabeltitz', 'DZT', 51.3489358, 13.5156941, 15.5),
('8013370', 'Zachun', 'Zachun', 'WZN', 53.502653, 11.324498, 12.75),
('8013371', 'Zahna', 'Zahna', 'LZA', 51.919969, 12.781211, 26.75),
('8013373', 'Zarrendorf', 'Zarrendorf', 'WZAR', 54.240747, 13.08003, 18.9),
('8013376', 'Zeesen', 'Königs Wusterhausen', 'BZS', 52.264863, 13.635143, 37.05),
('8013377', 'Zehdenick (Mark)', 'Zehdenick', 'WZE', 52.979387, 13.317482, 37.2),
('8013378', 'Zehdenick-Neuhof', 'Zehdenick', 'WZEN', 53.0057, 13.345779, 22.2),
('8013381', 'Zeithain', 'Zeithain', 'DZNH', 51.330206, 13.344552, 25.55),
('8013383', 'Zella-Mehlis West', 'Zella-Mehlis', 'UZLW', 50.658552, 10.649535, 52.85),
('8013384', 'Zellendorf', 'Zellendorf', 'LZD', 51.89431, 13.066853, 15.75),
('8013389', 'Zerbst/Anhalt', 'Zerbst', 'LZE', 51.953821, 12.088931, 72.4),
('8013392', 'Zernsdorf', 'Königs Wusterhausen', 'BZF', 52.299404, 13.693338, 29.45),
('8013393', 'Zerrenthin', 'Zerrenthin', 'WZIN', 53.49939, 14.097895, 15.3),
('8013396', 'Zeulenroda unt Bf', 'Zeulenroda', 'UZU', 50.659376, 12.011351, 16.3),
('8013398', 'Zeutsch', 'Uhlstädt-Kirchhasel', 'UZE', 50.754927, 11.508263, 31.8),
('8013402', 'Zielitz', 'Loitsche', 'LZI', 52.296293, 11.680214, 18.05),
('8013406', 'Ziltendorf', 'Ziltendorf', 'BZIL', 52.199513, 14.616335, 25.2),
('8013413', 'Zoblitz', 'Reichenbach/O.L.', 'DZL', 51.123578, 14.750741, 22.2),
('8013414', 'Zöberitz', 'Peißen', 'LZBR', 51.50461, 12.033458, 29.5),
('8013418', 'Zörnigall', 'Zörnigall', 'LZGL', 51.882935, 12.731558, 24.05),
('8013424', 'Zschaitz', 'Zschaitz', 'DZSC', 51.1687454, 13.1566805, 25.15),
('8013425', 'Zscherben', 'Teutschenthal', 'LZBN', 51.467695, 11.865125, 44.5),
('8013428', 'Zschortau', 'Rackwitz', 'LZS', 51.483688, 12.3613358, 50.7),
('8013432', 'Stapelburg', 'Stapelburg', 'LSBU', 51.900281, 10.671721, 20.5),
('8013433', 'Zwickau-Pölbitz', 'Zwickau', 'DZWP', 50.737212, 12.479662, 55.65),
('8013436', 'Zwota-Zechenbach', 'Zwota', 'DZWZ', 50.351134, 12.399987, 26.25),
('8013437', 'Zwota', 'Zwota', 'DZWO', 50.352621, 12.427735, 26.25),
('8013439', 'Blankenburg (Harz)', 'Blankenburg (Harz)', 'LBK', 51.795824, 10.961184, 49.65),
('8013444', 'Dresden Mitte', 'Dresden', 'DM', 51.056168, 13.724109, 481),
('8013445', 'Freital-Potschappel', 'Freital', 'DPA', 51.013894, 13.662552, 43.95),
('8013447', 'Zwenkau-Großdalzig', 'Zwenkau', 'LGDG', 51.208264, 12.271154, 37.3),
('8013448', 'Halle Silberhöhe', 'Halle (Saale)', 'LHSS', 51.445546, 11.966801, 103.35),
('8013450', 'Chemnitz-Hilbersdorf Hp', 'Chemnitz', 'DCH', 50.861934, 12.953879, 116.5),
('8013452', 'Bad Lobenstein', 'Bad Lobenstein', 'ULB', 50.452415, 11.6418064, 25.3),
('8013455', 'Magdeburg-Herrenkrug', 'Magdeburg', 'LMHR', 52.14545, 11.676379, 97.9),
('8013456', 'Magdeburg-Buckau', 'Magdeburg', 'LMB', 52.109204, 11.63004, 327.45),
('8013461', 'Oschatz', 'Oschatz', 'DOT', 51.3117403, 13.1040555, 62.25),
('8013465', 'Schönebeck-Felgeleben', 'Schönebeck (Elbe)', 'LSBF', 52.000747, 11.757148, 27.85),
('8013467', 'Beelitz-Heilstätten', 'Beelitz', 'BBEL', 52.262345, 12.926057, 80.05),
('8013468', 'Beelitz Stadt', 'Beelitz Stadt', 'BBZS', 52.239395, 12.96686, 76.6),
('8013470', 'Bernau (b Berlin)', 'Bernau bei Berlin', 'BBER', 52.6755689, 13.5926414, 225),
('8013471', 'Böhlen (b Leipzig)', 'Böhlen', 'LBO', 51.203037, 12.381991, 85.95),
('8013472', 'Brieselang', 'Brieselang', 'BBRI', 52.582549, 13.001394, 88.05),
('8013474', 'Camburg (Saale)', 'Camburg (Saale)', 'UCB', 51.050857, 11.70468, 39.55),
('8013475', 'Dresden-Friedrichstadt', 'Dresden', 'DF', 51.056034, 13.708151, 157.8),
('8013476', 'Dresden-Plauen', 'Dresden', 'DPL', 51.02963, 13.70317, 321.5),
('8013477', 'Erkner', 'Erkner', 'BE', 52.4275606, 13.7522435, 186.75),
('8013479', 'Falkensee', 'Falkensee', 'BFKS', 52.559772, 13.089636, 185.05),
('8013480', 'Ferch-Lienewitz', 'Schwielowsee', 'BFLZ', 52.303553, 12.964073, 23.4),
('8013481', 'Golm', 'Potsdam', 'BGOL', 52.409774, 12.971864, 216.4),
('8013483', 'Hennigsdorf (b Berlin)', 'Hennigsdorf', 'BHD', 52.6382034, 13.2053357, 149.05),
('8013485', 'Magdeburg SKET Industriepark', 'Magdeburg', 'LMTW', 52.097545, 11.638277, 78.85),
('8013487', 'Oranienburg', 'Oranienburg', 'BOR', 52.753653, 13.249613, 129.25),
('8013489', 'Priort', 'Wustermark', 'BPOT', 52.516367, 12.971374, 27.1),
('8013490', 'Radebeul-Naundorf', 'Radebeul', 'DRBN', 51.110336, 13.599101, 32.1),
('8013492', 'Seddin', 'Seddin', 'BSE', 52.29184, 12.985452, 58.3),
('8013493', 'Niesky', 'Niesky', 'BNY', 51.298736, 14.831897, 35.95),
('8013547', 'Hörschel', 'Eisenach', 'UHL', 51.007795, 10.233271, 25.6),
('8013548', 'Herleshausen', 'Herleshausen', 'UHER', 51.002642, 10.171661, 39.45),
('8017041', 'Griesen (Oberbay)', 'Garmisch-Partenkirchen', 'MGRI', 47.478217, 10.94612, 10.2),
('8017042', 'Untergrainau', 'Grainau', 'MUGR', 47.481117, 11.042821, 28),
('8017050', 'Chemnitz-Küchwald', 'Chemnitz', 'DKW', 50.8550509, 12.9121971, 45.3),
('8017442', 'Plauen (Vogtl) Mitte', 'Plauen (Vogtl)', 'DPM', 50.4929138, 12.1476603, 123.3),
('8070002', 'Birkenstein', 'Hoppegarten', 'BBIS', 52.515601, 13.647187, 105.65),
('8070003', 'Frankfurt am Main Flughafen Fernbahnhof', 'Frankfurt am Main', 'FFLF', 50.053167, 8.570185, 539.05),
('8070004', 'Frankfurt (Main) Flughafen Regionalbahnhof', 'Frankfurt am Main', 'FFLU', 50.051219, 8.571251, 539.05),
('8070005', 'Heidenheim Voithwerk', 'Heidenheim', 'THDV', 48.669482, 10.156077, 50.15),
('8070086', 'Hannover Karl-Wiechert-Allee', 'Hannover', 'HKWA', 52.374417, 9.808116, 168.6),
('8070088', 'Mühlheim-Dietesheim', 'Mühlheim-Dietesheim', 'FMHD', 50.120519, 8.857998, 65.55),
('8070090', 'Offenbach Marktplatz', 'Offenbach (Main)', 'FOMP', 50.105855, 8.763633, 508.85),
('8070091', 'Offenbach Ledermuseum', 'Offenbach (Main)', 'FOLM', 50.105989, 8.750485, 197.8),
('8070092', 'Offenbach-Kaiserlei', 'Offenbach (Main)', 'FOKL', 50.105332, 8.738377, 304.2),
('8070096', 'Albsheim (Eis)', 'Obrigheim', 'RAM', 49.5807479, 8.17916572, 33.95),
('8070097', 'Sinsheim Museum/Arena', 'Sinsheim', 'RSMM', 49.241239, 8.899932, 60.3),
('8070146', 'Sternschanze', 'Hamburg', 'ASST', 53.563719, 9.967204, 553.75),
('8070170', 'Durmersheim Nord', 'Durmersheim', 'RDUN', 48.937796, 8.280581, 46.8),
('8070483', 'Marienheide', 'Marienheide', 'KMAH', 51.081123, 7.531982, 38.85)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

insert into public.stations (id, name, city, code, latitude, longitude, weight) values
('8070704', 'Aachen Schanz', 'Aachen', 'KASZ', 50.769862, 6.07384, 370.25),
('8070734', 'Mesch Neue Mühle', 'Rödinghausen', 'HNMU', 52.26384, 8.520849, 20.65),
('8073410', 'Zielitz Ort', 'Zielitz', 'LZIO', 52.288285, 11.676309, 53.2),
('8077434', 'Neckarbischofsheim Nord', 'Waibstadt', 'RNHF', 49.307098, 8.942274, 51.85),
('8077771', 'Radolfzell Haselbrunn', 'Radolfzell', 'RRZB', 47.74453, 8.975309, 38.8),
('8077773', 'Stahringen', 'Radolfzell', 'RST', 47.787663, 8.976275, 45.05),
('8079056', 'Tuttlingen Zentrum', 'Tuttlingen', 'TTUZ', 47.985615, 8.809435, 109.8),
('8079069', 'Oldentrup', 'Bielefeld', 'EOLT', 52.010279, 8.590814, 82.45),
('8079083', 'Nohfelden', 'Nohfelden', 'SNO', 49.585688, 7.139443, 21.6),
('8079089', 'Albstadt Ebingen West', 'Albstadt', 'TAEW', 48.21139, 8.99698, 69.15),
('8079095', 'Hannover-Nordstadt', 'Hannover', 'HHN', 52.393845, 9.717763, 229.25),
('8079097', 'Hannover - Ledeburg', 'Hannover', 'HLEA', 52.408787, 9.691117, 123.85),
('8079140', 'Köln-Blumenberg', 'Köln-Blumenberg', 'KKBL', 51.037414, 6.881921, 66.2),
('8079146', 'Neidenfels', 'Neidenfels', 'RNFL', 49.386201, 8.045236, 34.2),
('8079147', 'Hinterweidenthal Ost', 'Hinterweidenthal', 'SHW', 49.203132, 7.773047, 0),
('8079151', 'Dreieich-Weibelfeld', 'Dreieich', 'FWED', 50.007084, 8.700922, 82.3),
('8079152', 'Vatteröder Teich', 'Vatterode', 'LVTT', 51.5981141, 11.4121771, 0),
('8079604', 'Tessin West', 'Tessin', 'WTIW', 54.034436, 12.44257, 23.6),
('8079605', 'Herzhorn', 'Herzhorn', 'AHZH', 53.783537, 9.483884, 35.85),
('8079616', 'Singen-Industriegebiet', 'Singen', 'RSII', 47.75945, 8.872131, 54.2),
('8079629', 'Rostock Thierfelder Straße', 'Rostock', 'WRTF', 54.077877, 12.09991, 154.6),
('8079632', 'Frankfurt am Main Messe', 'Frankfurt am Main', 'FFME', 50.112004, 8.643374, 242.7),
('8080040', 'Albrechtshof', 'Berlin', 'BAS', 52.549396, 13.128917, 104.5),
('8080070', 'Babelsberg', 'Potsdam', 'BBAB', 52.391391, 13.092871, 295.55),
('8080100', 'Bergfelde (b Berlin)', 'Hohen Neuendorf', 'BBFE', 52.670303, 13.320244, 57.1),
('8080170', 'Birkengrund', 'Ludwigsfelde', 'BBGS', 52.315563, 13.27196, 75.4),
('8080190', 'Birkenwerder (b Berlin)', 'Birkenwerder', 'BBI', 52.688249, 13.288772, 124.05),
('8080200', 'Borgsdorf', 'Hohen Neuendorf OTBorgsdo', 'BBOR', 52.715252, 13.27675, 64.95),
('8080260', 'Dallgow-Döberitz', 'Dallgow (b Berlin)', 'BDL', 52.543554, 13.059037, 92.8),
('8080280', 'Delitzsch ob Bf', 'Delitzsch', 'LDLO', 51.519703, 12.34639, 12.5),
('8080340', 'Eichwalde', 'Eichwalde', 'BEIW', 52.371352, 13.615398, 93.8),
('8080370', 'Elstal', 'Wustermark', 'BETN', 52.54749, 13.000114, 53.3),
('8080440', 'Fredersdorf (b Berlin)', 'Fredersdorf', 'BFD', 52.526212, 13.760628, 91.45),
('8080450', 'Teltow Stadt', 'Teltow', 'BTLS', 52.396906, 13.276623, 158),
('8080560', 'Dessauer Brücke', 'Halle', 'LDBR', 51.500123, 11.982535, 75.6),
('8080570', 'Rosengarten', 'Halle (Saale)', 'LRO', 51.446863, 11.982787, 84.6),
('8080580', 'Steintorbrücke', 'Halle', 'LSBR', 51.490201, 11.986895, 87.9),
('8080590', 'Halle Südstadt', 'Halle (Saale)', 'LSUE', 51.447959, 11.950925, 65.1),
('8080600', 'Wohnstadt Nord', 'Halle', 'LWN', 51.517146, 11.96481, 79.1),
('8080610', 'Zoo', 'Halle', 'LZO', 51.503651, 11.970346, 112.65),
('8080620', 'Zscherbener Straße', 'Halle', 'LHNZ', 51.473314, 11.921056, 120.65),
('8080630', 'Halle (Westf.) OWL-Arena', 'Halle', 'EHWS', 52.061643, 8.343797, 26.9),
('8080660', 'Magdeburg-Hasselbachplatz', 'Magdeburg', 'LMGH', 52.122395, 11.625322, 266.75),
('8080680', 'Hegermühle', 'Strausberg', 'BHGM', 52.548375, 13.866607, 85.15),
('8080710', 'Hohen Neuendorf West', 'Hohen Neuendorf', 'BHOW', 52.672398, 13.271342, 19.8),
('8080720', 'Hohen Neuendorf (b Berlin)', 'Hohen Neuendorf', 'BHN', 52.669072, 13.287091, 136.05),
('8080750', 'Hoppegarten (Mark)', 'Hoppegarten', 'BHPG', 52.518122, 13.672956, 110.25),
('8080840', 'Leipzig Coppiplatz', 'Leipzig', 'LCZ', 51.367074, 12.366024, 161.5),
('8080930', 'Leipzig-Sellerhausen', 'Leipzig', 'LSEH', 51.345178, 12.424666, 256.8),
('8080970', 'Mahlow', 'Mahlow', 'BMAH', 52.36054, 13.407932, 82),
('8080980', 'Mühlenbeck-Mönchmühle', 'Mühlenbeck-Mönchmühle', 'BMM', 52.654605, 13.386844, 73.15),
('8081020', 'Neuenhagen (b Berlin)', 'Neuenhagen', 'BNG', 52.520758, 13.700421, 86.1),
('8081150', 'Petershagen Nord', 'Petershagen', 'BPEN', 52.528904, 13.789381, 78.35),
('8081210', 'Röntgental', 'Panketal', 'BRGT', 52.648798, 13.513799, 85.3),
('8081220', 'Saarmund', 'Nuthetal', 'BSAM', 52.32346, 13.139635, 31.5),
('8081260', 'Schönebeck (Elbe) Süd', 'Schönebeck (Elbe)', 'LSBS', 52.006752, 11.737305, 50.1),
('8081270', 'Schönebeck-Frohse', 'Schönebeck (Elbe)', 'LSBO', 52.033917, 11.707384, 37.35),
('8081290', 'Schönfließ', 'Mühlenbecker Land', 'BSFL', 52.665075, 13.339419, 82.05),
('8081420', 'Strausberg Stadt', 'Strausberg', 'BSTR', 52.57698, 13.888133, 56.1),
('8081540', 'Wildau', 'Wildau', 'BWI', 52.319935, 13.633779, 97.6),
('8081560', 'Zepernick (b Bernau)', 'Panketal', 'BZEP', 52.659449, 13.533642, 114.85),
('8081580', 'Zeuthen', 'Zeuthen', 'BZN', 52.348936, 13.627173, 95.25),
('8081586', 'Seegefeld', 'Falkensee', 'BSFD', 52.55248, 13.11681, 77.6),
('8081688', 'Cottbus-Willmersdorf Nord', 'Cottbus', 'BWDF', 51.806736, 14.376902, 64.85),
('8081722', 'Lehnitz', 'Oranienburg', 'BLEN', 52.741702, 13.263224, 57.6),
('8084070', 'Griefstedt', 'Griefstedt', 'UGRI', 51.2305311, 11.1367142, 23.4),
('8087020', 'Vechta Stoppelmarkt', 'Vechta', 'HVCS', 52.7483663, 8.29204917, 6.25),
('8087039', 'Attendorn Hohen-Hagen', 'Attendorn', 'EHOH', 51.090165, 7.855281, 18.6),
('8087061', 'Hörselgau', 'Hörselgau', 'UHOS', 50.923383, 10.577866, 22.2),
('8087062', 'Münchweiler (Alsenz)', 'Münchweiler a. d. Alsenz', 'SMUE', 49.550606, 7.887939, 29.9),
('8087063', 'Kronberg (Taunus) Süd', 'Kronberg am Taunus', 'FKRS', 50.173304, 8.529183, 64.8),
('8087064', 'Oberursel-Stierstadt', 'Oberursel', 'FOUS', 50.185688, 8.584694, 125.85),
('8087065', 'Beverungen-Wehrden', 'Beverungen', 'HWEH', 51.709614, 9.382552, 27.85),
('8087067', 'Weingarten (Berg)', 'Weingarten', 'TWEB', 47.816852, 9.616876, 28.85),
('8087080', 'Maulbronn West', 'Maulbronn', 'TMW', 48.983745, 8.781536, 51.15),
('8089000', 'Schulzendorf (b Tegel)', 'Berlin', 'BSZF', 52.613096, 13.245929, 103.05),
('8089002', 'Berlin Anhalter Bahnhof', 'Berlin', 'BAHU', 52.503486, 13.381362, 496.8),
('8089003', 'Attilastraße', 'Berlin', 'BATS', 52.447681, 13.360951, 211),
('8089004', 'Baumschulenweg', 'Berlin', 'BBMW', 52.467244, 13.490097, 494.95),
('8089005', 'Bellevue', 'Berlin', 'BBEV', 52.519955, 13.348263, 333.9),
('8089006', 'Betriebsbahnhof Berlin-Rummelsburg', 'Berlin', 'BRB', 52.493827, 13.497786, 110.7),
('8089007', 'Johannisthal', 'Berlin', 'BSCF', 52.446905, 13.52368, 279.45),
('8089008', 'Bornholmer Straße', 'Berlin', 'BBOS', 52.554491, 13.397943, 558.9),
('8089009', 'Botanischer Garten', 'Berlin', 'BBGT', 52.447784, 13.306766, 205.75),
('8089010', 'Buckower Chaussee', 'Berlin', 'BBCH', 52.410351, 13.382912, 356.3),
('8089011', 'Greifswalder Straße', 'Berlin', 'BGFB', 52.54002, 13.439561, 466.15),
('8089012', 'Feuerbachstraße', 'Berlin', 'BFB', 52.463546, 13.332575, 683.75),
('8089013', 'Berlin Frankfurter Allee', 'Berlin', 'BFA', 52.515168, 13.47441, 654.25),
('8089014', 'Gehrenseestraße', 'Berlin', 'BGSE', 52.556011, 13.524834, 128.3),
('8089016', 'Grünbergallee', 'Berlin', 'BGBA', 52.399411, 13.542485, 146.15),
('8089017', 'Hackescher Markt', 'Berlin', 'BHKM', 52.522622, 13.402364, 527.5),
('8089018', 'Humboldthain', 'Berlin', 'BHUM', 52.544795, 13.379277, 368.9),
('8089019', 'Jannowitzbrücke', 'Berlin', 'BJB', 52.51427, 13.419347, 604.55),
('8089020', 'Landsberger Allee', 'Berlin', 'BLST', 52.529593, 13.454567, 702.8),
('8089022', 'Mehrower Allee', 'Berlin', 'BMEA', 52.557759, 13.553699, 214.6),
('8089023', 'Mexikoplatz', 'Berlin', 'BMEX', 52.436937, 13.232712, 298.7),
('8089024', 'Berlin-Nordbahnhof', 'Berlin', 'BNB', 52.532066, 13.388464, 676.6),
('8089025', 'Heiligensee', 'Berlin', 'BHLS', 52.624586, 13.229278, 96.2),
('8089026', 'Nöldnerplatz', 'Berlin', 'BNPL', 52.503497, 13.484452, 462.5),
('8089027', 'Oranienburger Straße', 'Berlin', 'BORS', 52.52521, 13.393052, 322.65),
('8089030', 'Plänterwald', 'Berlin', 'BPWA', 52.478542, 13.473126, 269.75),
('8089031', 'Poelchaustraße', 'Berlin', 'BPOE', 52.535593, 13.535381, 130.65),
('8089033', 'Prenzlauer Allee', 'Berlin', 'BPLA', 52.544615, 13.426412, 476.55),
('8089034', 'Priesterweg', 'Berlin', 'BPRS', 52.459914, 13.356281, 559.2),
('8089035', 'Raoul-Wallenberg-Straße', 'Berlin', 'BRW', 52.550681, 13.54746, 188.15),
('8089036', 'Rathaus Steglitz', 'Berlin', 'BRST', 52.455833, 13.322948, 728.9),
('8089037', 'Savignyplatz', 'Berlin', 'BSAP', 52.505093, 13.319271, 559.95),
('8089038', 'Schichauweg', 'Berlin', 'BSC', 52.398837, 13.389303, 167.75),
('8089039', 'Schönhauser Allee', 'Berlin', 'BSAL', 52.5492, 13.41546, 555.15),
('8089040', 'Springpfuhl', 'Berlin', 'BSPH', 52.526348, 13.53674, 402.5),
('8089041', 'Storkower Straße', 'Berlin', 'BSTO', 52.52391, 13.464398, 400.85),
('8089042', 'Sundgauer Straße', 'Berlin', 'BSDG', 52.436544, 13.274377, 300.45),
('8089043', 'Treptower Park', 'Berlin', 'BTP', 52.493559, 13.461441, 413.15),
('8089044', 'Berlin Brandenburger Tor', 'Berlin', 'BTOR', 52.516506, 13.381815, 605.8),
('8089045', 'Warschauer Straße', 'Berlin', 'BWRS', 52.505976, 13.451646, 942),
('8089047', 'Berlin-Westkreuz', 'Berlin', 'BWKR', 52.500737, 13.283966, 552.3),
('8089048', 'Wollankstraße', 'Berlin', 'BWOK', 52.565482, 13.391791, 376.6),
('8089050', 'Yorckstraße', 'Berlin', 'BYOR', 52.49117, 13.372128, 657.15),
('8089051', 'Yorckstraße (Großgörschenstraße)', 'Berlin', 'BGGS', 52.492289, 13.367797, 385.6),
('8089052', 'Berlin-Adlershof', 'Berlin', 'BADL', 52.435031, 13.541129, 523.35),
('8089053', 'Stresow', 'Berlin', 'BSRW', 52.531976, 13.209125, 225.3),
('8089054', 'Altglienicke', 'Berlin', 'BAGL', 52.407299, 13.558753, 175.65),
('8089055', 'Biesdorf', 'Berlin', 'BBDF', 52.513097, 13.555878, 177.45),
('8089056', 'Berlin-Blankenburg', 'Berlin', 'BBKB', 52.591164, 13.44333, 243.7),
('8089057', 'Berlin-Buch', 'Berlin', 'BBU', 52.636162, 13.492286, 169.2),
('8089058', 'Friedenau', 'Berlin', 'BFRU', 52.470586, 13.341388, 292.95),
('8089059', 'Friedrichsfelde Ost', 'Berlin', 'BFFO', 52.514169, 13.520254, 526.95),
('8089060', 'Berlin-Friedrichshagen', 'Berlin', 'BFRH', 52.457247, 13.6246, 194.45),
('8089061', 'Berlin-Frohnau', 'Berlin', 'BFOH', 52.632758, 13.289934, 240.8),
('8089062', 'Berlin-Grunewald', 'Berlin', 'BGD', 52.488693, 13.26172, 143.8),
('8089063', 'Berlin-Grünau', 'Berlin', 'BGA', 52.413028, 13.573497, 246.25),
('8089064', 'Berlin-Hermsdorf', 'Berlin', 'BHED', 52.617782, 13.30769, 278.4),
('8089065', 'Hirschgarten', 'Berlin', 'BHI', 52.457968, 13.602134, 319.45),
('8089068', 'Berlin-Kaulsdorf', 'Berlin', 'BKAD', 52.512093, 13.58894, 198.95),
('8089069', 'Berlin-Köpenick', 'Berlin', 'BKP', 52.45861, 13.580942, 486.65),
('8089070', 'Lichtenrade', 'Berlin', 'BLRD', 52.387297, 13.396175, 190.2),
('8089071', 'Berlin-Lichterfelde West', 'Berlin', 'BLIW', 52.44335, 13.293732, 327.6),
('8089074', 'Berlin-Marienfelde', 'Berlin', 'BMF', 52.423634, 13.375127, 238.15),
('8089075', 'Berlin-Marzahn', 'Berlin', 'BMAR', 52.543608, 13.541341, 416.2),
('8089077', 'Berlin-Neukölln', 'Berlin', 'BNK', 52.46942, 13.44306, 712),
('8089078', 'Nikolassee', 'Berlin', 'BNIS', 52.431807, 13.193643, 241.4),
('8089079', 'Oberspree', 'Berlin', 'BOSP', 52.452466, 13.538209, 89.65),
('8089080', 'Berlin-Pankow', 'Berlin', 'BPKR', 52.566477, 13.41077, 779.45),
('8089081', 'Pankow-Heinersdorf', 'Berlin', 'BPHD', 52.577963, 13.429363, 235.55),
('8089082', 'Rahnsdorf', 'Berlin', 'BRD', 52.451536, 13.690405, 170.55),
('8089084', 'Berlin-Rummelsburg', 'Berlin', 'BRGB', 52.501309, 13.478362, 262.2),
('8089085', 'Berlin-Schlachtensee', 'Berlin', 'BSLS', 52.439976, 13.215025, 103.05),
('8089087', 'Berlin-Schönholz', 'Berlin', 'BSNH', 52.571422, 13.381111, 274.1),
('8089088', 'Berlin-Spindlersfeld', 'Berlin', 'BSPF', 52.447162, 13.561448, 146.6),
('8089089', 'Berlin-Tegel', 'Berlin', 'BTG', 52.587998, 13.289781, 637.8),
('8089090', 'Berlin-Tempelhof', 'Berlin', 'BTF', 52.470967, 13.384547, 568.2),
('8089091', 'Tiergarten', 'Berlin', 'BTGN', 52.514061, 13.336392, 337.15),
('8089092', 'Waidmannslust', 'Berlin', 'BWAI', 52.60648, 13.320996, 359.35),
('8089093', 'Wartenberg', 'Berlin', 'BWAB', 52.572989, 13.503633, 84.6),
('8089094', 'Wilhelmshagen', 'Berlin', 'BWIG', 52.438711, 13.722143, 148.2),
('8089095', 'Berlin-Wilhelmsruh', 'Berlin', 'BWM', 52.581447, 13.362976, 198.55),
('8089096', 'Wittenau (Wilhelmsruher Damm)', 'Berlin', 'BWIN', 52.597044, 13.334446, 721.1),
('8089097', 'Wuhlheide', 'Berlin', 'BWHH', 52.46903, 13.553202, 128.65),
('8089098', 'Berlin-Zehlendorf', 'Berlin', 'BZD', 52.431067, 13.258659, 685.7),
('8089099', 'Bernau-Friedenstal', 'Bernau', 'BBRF', 52.668385, 13.564578, 117.05),
('8089101', 'Eichborndamm', 'Berlin', 'BEBD', 52.577722, 13.316835, 123.65),
('8089102', 'Karl-Bonhoeffer-Nervenklinik', 'Berlin', 'BKBO', 52.578048, 13.329176, 420.45),
('8089103', 'Alt-Reinickendorf', 'Berlin', 'BARF', 52.578091, 13.349617, 404.6),
('8089104', 'Köllnische Heide', 'Berlin', 'BKHD', 52.469653, 13.467807, 464.6),
('8089105', 'Hermannstraße', 'Berlin', 'BHER', 52.46751, 13.431313, 597.95),
('8089106', 'Innsbrucker Platz', 'Berlin', 'BIP', 52.478084, 13.342197, 518.65),
('8089107', 'Bundesplatz', 'Berlin', 'BBUP', 52.477617, 13.32959, 506.55),
('8089108', 'Hohenzollerndamm', 'Berlin', 'BHO', 52.488556, 13.300257, 297.35),
('8089109', 'Berlin-Halensee', 'Berlin', 'BHAL', 52.496254, 13.290326, 471.6),
('8089110', 'Messe Nord / ICC (Witzleben)', 'Berlin', 'BMN', 52.507525, 13.283445, 657.15),
('8089111', 'Westend', 'Berlin', 'BWES', 52.51807, 13.284638, 398.65),
('8089112', 'Heidelberger Platz', 'Berlin', 'BHEI', 52.479972, 13.312018, 523.25),
('8089114', 'Lankwitz', 'Berlin', 'BLAK', 52.438749, 13.341954, 421.15),
('8089115', 'Südende', 'Berlin', 'BSDE', 52.448457, 13.353894, 153.85),
('8089116', 'Westhafen', 'Berlin', 'BWH', 52.53625, 13.344253, 426.5),
('8089118', 'Beusselstraße', 'Berlin', 'BBEU', 52.534354, 13.329042, 285.1),
('8089119', 'Neuenburg (Baden)', 'Neuenburg am Rhein', 'RNBG', 47.811483, 7.562756, 37.45),
('8089131', 'Wedding', 'Berlin', 'BWED', 52.543251, 13.36817, 622.15),
('8089327', 'Sonnenallee', 'Berlin', 'BSO', 52.473101, 13.455851, 378.2),
('8089328', 'Messe Süd (Eichkamp)', 'Berlin', 'BMS', 52.49875, 13.270118, 118.55),
('8089329', 'Heerstraße', 'Berlin', 'BHST', 52.508121, 13.259379, 260.45),
('8089330', 'Olympiastadion', 'Berlin', 'BOLS', 52.511166, 13.242389, 232.8),
('8089331', 'Pichelsberg', 'Berlin', 'BPIC', 52.510393, 13.227134, 109.8),
('8089472', 'Lichterfelde Süd', 'Berlin', 'BLIS', 52.410899, 13.30904, 257.95),
('8089473', 'Osdorferstraße', 'Berlin', 'BOSS', 52.418841, 13.314288, 182.8),
('8089474', 'Schöneberg', 'Berlin', 'BSGR', 52.479377, 13.352068, 767.8),
('8089537', 'Julius-Leber-Brücke', 'Berlin', 'BJLB', 52.486519, 13.361266, 498.7),
('8098360', 'Bürstadt (Ried)', 'Bürstadt', 'FBUP', 49.64509, 8.45925, 145.85)
on conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;

drop table if exists station_id_map;
create temporary table station_id_map (
  old_id text primary key,
  new_id text not null
);
insert into station_id_map (old_id, new_id) values
  ('berlin-hbf', '8011160'),
  ('berlin-ost', '8010255'),
  ('berlin-suedkreuz', '8011113'),
  ('berlin-alex', '8011155'),
  ('berlin-zoo', '8010406'),
  ('hamburg-hbf', '8002549'),
  ('hamburg-altona', '8002553'),
  ('muenchen-hbf', '8000261'),
  ('muenchen-ost', '8000262'),
  ('koeln-hbf', '8000207'),
  ('koeln-deutz', '8003368'),
  ('frankfurt-hbf', '8000105'),
  ('frankfurt-flughafen', '8070003'),
  ('stuttgart-hbf', '8000096'),
  ('duesseldorf-hbf', '8000085'),
  ('leipzig-hbf', '8010205'),
  ('dresden-hbf', '8010085'),
  ('hannover-hbf', '8000152'),
  ('nuernberg-hbf', '8000284'),
  ('bremen-hbf', '8000050'),
  ('essen-hbf', '8000098'),
  ('dortmund-hbf', '8000080'),
  ('mannheim-hbf', '8000244'),
  ('freiburg-hbf', '8000107'),
  ('erfurt-hbf', '8010101'),
  ('mainz-hbf', '8000240'),
  ('augsburg-hbf', '8000013'),
  ('aachen-hbf', '8000001'),
  ('potsdam-hbf', '8012666'),
  ('rostock-hbf', '8010304');

update public.reports as report
set station_id = map.new_id
from station_id_map as map
where report.station_id = map.old_id;

delete from public.unlocks as old_unlock
using station_id_map as map
where old_unlock.station_id = map.old_id
  and exists (
    select 1 from public.unlocks as kept
    where kept.user_id = old_unlock.user_id
      and kept.station_id = map.new_id
  );

update public.unlocks as unlock
set station_id = map.new_id
from station_id_map as map
where unlock.station_id = map.old_id;

delete from public.stations as station
using station_id_map as map
where station.id = map.old_id
  and not exists (select 1 from public.reports where station_id = station.id)
  and not exists (select 1 from public.unlocks where station_id = station.id);
-- STATIONS:END

insert into public.reports (
  id, station_id, author, kind, line, delay_min, platform, body, created_at, user_id, sample
) values
  ('seed-berlin-hbf-1', '8011160', 'Lina K.', 'delay', 'ICE 573', 25, '13', 'Board still says +10. Conductor announced we are waiting for a late inbound set.', now() - interval '8 minutes', null, true),
  ('seed-berlin-hbf-2', '8011160', 'Jonas M.', 'disruption', '', null, '', 'Police on the Stadtbahn. S3, S5, S7 and S9 are using the lower level only.', now() - interval '42 minutes', null, true),
  ('seed-berlin-hbf-3', '8011160', 'Mara T.', 'access', '', null, '11', 'The lift from Europaplatz to the upper tracks is taped off.', now() - interval '140 minutes', null, true),
  ('seed-berlin-ost-1', '8010255', 'Aylin S.', 'crowded', 'S3', null, '', 'Festival crowd on the eastbound platform. The last two doors were easier.', now() - interval '22 minutes', null, true),
  ('seed-berlin-suedkreuz-1', '8011113', 'Erik B.', 'delay', 'ICE 703', 9, '4', 'Still a workable connection to the Ringbahn if you walk.', now() - interval '18 minutes', null, true),
  ('seed-berlin-alex-1', '8011155', 'Fatima R.', 'crowded', 'S5', null, '', 'The S-Bahn platforms are packed. The next S5 is holding just outside the hall.', now() - interval '15 minutes', null, true),
  ('seed-berlin-zoo-1', '8010406', 'Leon H.', 'delay', 'RE7', 8, '', 'RE7 toward Wannsee is late. The S-Bahn side is running on time.', now() - interval '55 minutes', null, true),
  ('seed-hamburg-hbf-1', '8002549', 'Sofia P.', 'crowded', 'RE1', null, '12', 'First two coaches are packed. Doors at the north end were easier.', now() - interval '11 minutes', null, true),
  ('seed-hamburg-hbf-2', '8002549', 'Noah W.', 'delay', 'ICE 76', 40, '', 'Held south of the station. No new track on the board yet.', now() - interval '36 minutes', null, true),
  ('seed-hamburg-altona-1', '8002553', 'Emre D.', 'on-time', 'IC 2066', null, '7', 'Boarding started on time, with seats in coach 8.', now() - interval '210 minutes', null, true),
  ('seed-muenchen-hbf-1', '8000261', 'Lina K.', 'platform', 'RJ 87', null, '12', 'Railjet to Venezia moved from Gleis 20 to Gleis 12.', now() - interval '14 minutes', null, true),
  ('seed-muenchen-hbf-2', '8000261', 'Jonas M.', 'replacement', 'S8', null, '', 'S8 toward the airport is not running. Staff are sending people to the rail replacement on Arnulfstrasse.', now() - interval '48 minutes', null, true),
  ('seed-muenchen-ost-1', '8000262', 'Mara T.', 'on-time', 'RB 58', null, '6', 'RB to Mühldorf is sitting on time with room for bikes.', now() - interval '96 minutes', null, true),
  ('seed-koeln-hbf-1', '8000207', 'Aylin S.', 'cancelled', 'RE5', null, '', 'RE5 to Emmerich was dropped. The next one shown is almost an hour out.', now() - interval '27 minutes', null, true),
  ('seed-koeln-hbf-2', '8000207', 'Erik B.', 'crowded', 'S11', null, '6', 'Platform 6 is shoulder to shoulder for the S11.', now() - interval '72 minutes', null, true),
  ('seed-koeln-deutz-1', '8003368', 'Fatima R.', 'crowded', 'S6', null, '11', 'A hall exit just emptied onto Gleis 11.', now() - interval '33 minutes', null, true),
  ('seed-frankfurt-hbf-1', '8000105', 'Leon H.', 'delay', 'ICE 579', 12, '10', 'ICE toward München is posted at +12 and the doors are still closed.', now() - interval '12 minutes', null, true),
  ('seed-frankfurt-hbf-2', '8000105', 'Sofia P.', 'disruption', '', null, '', 'Staff are sending people out of the B-level tunnel and up through the main hall.', now() - interval '64 minutes', null, true),
  ('seed-frankfurt-flughafen-1', '8070003', 'Noah W.', 'on-time', 'ICE 872', null, '4', 'The train is on time. The slow part is the airport queue, not the platform.', now() - interval '44 minutes', null, true),
  ('seed-stuttgart-hbf-1', '8000096', 'Emre D.', 'delay', 'S1', 8, '', 'Construction between Stadtmitte and the station. The connection to the IC is tight.', now() - interval '19 minutes', null, true),
  ('seed-duesseldorf-hbf-1', '8000085', 'Lina K.', 'crowded', 'RE1', null, '16', 'Trade fair day. Letting the first train go was the only way to board.', now() - interval '26 minutes', null, true),
  ('seed-leipzig-hbf-1', '8010205', 'Jonas M.', 'quiet', 'IC 2035', null, '13', 'Plenty of seats in coach 7 toward Dresden.', now() - interval '110 minutes', null, true),
  ('seed-dresden-hbf-1', '8010085', 'Mara T.', 'access', '', null, '', 'Escalator to Gleis 3 runs downward only. The lift by the Reisezentrum works.', now() - interval '75 minutes', null, true),
  ('seed-hannover-hbf-1', '8000152', 'Aylin S.', 'disruption', '', null, '', 'Signal fault toward Göttingen. Southbound ICE trains are about 20 minutes late.', now() - interval '31 minutes', null, true),
  ('seed-nuernberg-hbf-1', '8000284', 'Erik B.', 'delay', 'ICE 821', 15, '', 'ICE south is holding outside the station. The board still shows the old track.', now() - interval '95 minutes', null, true),
  ('seed-bremen-hbf-1', '8000050', 'Fatima R.', 'delay', 'RE8', 15, '7', 'RE8 is late and the board has not changed the track.', now() - interval '52 minutes', null, true),
  ('seed-essen-hbf-1', '8000098', 'Leon H.', 'crowded', 'S1', null, '', 'S1 to Dortmund is full by the stairs. Walk to the south end.', now() - interval '41 minutes', null, true),
  ('seed-dortmund-hbf-1', '8000080', 'Sofia P.', 'cancelled', 'ICE 616', null, '16', 'ICE 616 disappeared from the board. Staff pointed people to the IC on Gleis 16.', now() - interval '17 minutes', null, true),
  ('seed-mannheim-hbf-1', '8000244', 'Noah W.', 'platform', 'ICE 511', null, '8', 'ICE 511 moved from Gleis 3 to Gleis 8.', now() - interval '23 minutes', null, true),
  ('seed-freiburg-hbf-1', '8000107', 'Emre D.', 'on-time', 'RE7', null, '1', 'RE toward Basel is on time. Bikes are at the front.', now() - interval '130 minutes', null, true),
  ('seed-erfurt-hbf-1', '8010101', 'Lina K.', 'delay', 'ICE 1503', 22, '', 'Waiting on a connection from Frankfurt. No platform change.', now() - interval '28 minutes', null, true),
  ('seed-mainz-hbf-1', '8000240', 'Jonas M.', 'disruption', 'S8', null, '', 'S8 is ending here instead of Wiesbaden. The next through train is posted at 11 minutes.', now() - interval '60 minutes', null, true),
  ('seed-augsburg-hbf-1', '8000013', 'Mara T.', 'quiet', 'RB 67', null, '', 'Room for luggage and empty seats in the middle coach.', now() - interval '180 minutes', null, true),
  ('seed-aachen-hbf-1', '8000001', 'Aylin S.', 'delay', 'ICE 14', 30, '', 'Passport check on the platform is slowing boarding toward Brussels.', now() - interval '9 minutes', null, true),
  ('seed-potsdam-hbf-1', '8012666', 'Erik B.', 'cancelled', 'RE1', null, '', 'RE1 was cancelled. Staff are sending people out the south entrance.', now() - interval '48 minutes', null, true),
  ('seed-rostock-hbf-1', '8010304', 'Fatima R.', 'on-time', 'IC 2176', null, '2', 'IC to Berlin is on Gleis 2 and boarding on time.', now() - interval '240 minutes', null, true)
on conflict (id) do update set station_id = excluded.station_id;
