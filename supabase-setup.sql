-- Device Trail: full database setup for a new, empty Supabase project.
-- Built from the live database as it stood on Dec 13, 2026.
-- Run once: SQL Editor, New query, paste all of this, Run.
-- Safe to run again. It skips anything that already exists and replaces the functions.
-- Then make yourself admin with the line in section 9.

-- 1. Tables

create table if not exists public.locations (
  id   text primary key,
  name text not null,
  zone text not null check (zone in ('warehouse','service','out'))
);

create table if not exists public.profiles (
  id   uuid primary key references auth.users(id) on delete cascade,
  name text not null,
  role text not null default 'tech'
);

-- Saved names of reps, events and practices. Velocity number is the practice's real identity.
create table if not exists public.custodians (
  id              uuid primary key default gen_random_uuid(),
  kind            text not null check (kind in ('employee','rep','event','customer','carrier')),
  name            text not null,
  user_id         uuid references auth.users(id),
  velocity_number text,
  ampflow_customer_id text,
  active          boolean not null default true,
  created_at      timestamptz not null default now()
);
create unique index if not exists custodians_kind_name on public.custodians (kind, lower(name));

-- One row per device. The app reads and writes the doc column; the other columns are copies for reporting.
create table if not exists public.devices (
  id           text primary key,
  doc          jsonb not null,
  updated_at   timestamptz not null default now(),
  revision     integer not null default 0,
  manufacturer text,
  model        text,
  serial       text,
  ownership    text not null default 'company' check (ownership in ('company','customer')),
  location_id  text references public.locations(id),
  custodian_id uuid references public.custodians(id)
);

-- Permanent history log. occurred_at is the phone's time, recorded_at is the server's time.
create table if not exists public.device_events (
  id                uuid primary key default gen_random_uuid(),
  device_id         text not null references public.devices(id),
  op_id             text not null unique,
  type              text not null,
  occurred_at       timestamptz not null,
  recorded_at       timestamptz not null default now(),
  actor_id          uuid references auth.users(id),
  from_location     text,
  to_location       text,
  custodian_name    text,
  ref               text,
  ownership_to      text check (ownership_to in ('company','customer')),
  details           jsonb not null default '{}'::jsonb,
  corrects_event_id uuid references public.device_events(id),
  imported          boolean not null default false,
  legacy_index      integer
);
create index if not exists device_events_device on public.device_events (device_id, occurred_at);

-- 2. Row level security: only signed in team members see or change anything

alter table public.locations     enable row level security;
alter table public.profiles      enable row level security;
alter table public.custodians    enable row level security;
alter table public.devices       enable row level security;
alter table public.device_events enable row level security;

drop policy if exists "team reads locations" on public.locations;
create policy "team reads locations" on public.locations for select to authenticated using (true);

drop policy if exists "team reads names" on public.profiles;
create policy "team reads names" on public.profiles for select to authenticated using (true);
drop policy if exists "set own name" on public.profiles;
create policy "set own name" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "update own name" on public.profiles;
create policy "update own name" on public.profiles for update to authenticated using (id = auth.uid());

drop policy if exists "team reads custodians" on public.custodians;
create policy "team reads custodians" on public.custodians for select to authenticated using (true);
drop policy if exists "team adds custodians" on public.custodians;
create policy "team adds custodians" on public.custodians for insert to authenticated with check (true);

-- No delete policy on purpose: devices can't be removed from the app.
drop policy if exists "team reads devices" on public.devices;
create policy "team reads devices" on public.devices for select to authenticated using (true);
drop policy if exists "team adds devices" on public.devices;
create policy "team adds devices" on public.devices for insert to authenticated with check (true);
drop policy if exists "team updates devices" on public.devices;
create policy "team updates devices" on public.devices for update to authenticated using (true) with check (true);

-- History is read only from the app. New rows go in through record_event below.
drop policy if exists "team reads events" on public.device_events;
create policy "team reads events" on public.device_events for select to authenticated using (true);

-- 3. Roles: only an admin can change a role, and only from the SQL Editor

create or replace function public.protect_role() returns trigger
language plpgsql as $$
begin
  if current_user in ('authenticated','anon')
     and new.role is distinct from (case when tg_op = 'INSERT' then 'tech' else old.role end) then
    raise exception 'Only an admin can change roles.';
  end if;
  return new;
end $$;

drop trigger if exists profiles_protect_role on public.profiles;
create trigger profiles_protect_role before insert or update on public.profiles
  for each row execute function public.protect_role();

-- 4. Sanitizing: a unit back from a practice, rep or event can't leave Check-in
-- until a Sanitized record is on its trail. Returns before Nov 24, 2026 are left alone.

create or replace function public.device_needs_sanitizing(d jsonb) returns boolean
language plpgsql immutable as $$
declare
  e jsonb;
  need boolean := false;
  field_locs text[] := array['customer','rep','event','sold'];
  out_locs text[] := array['event','customer','rep','sold','shipped'];
begin
  for e in select * from jsonb_array_elements(coalesce(d->'events','[]'::jsonb)) loop
    if e->>'t' = 'move'
       and e->'undone' is null
       and coalesce((e->>'isUndo')::boolean, false) = false
       and not ((e->>'to') = any(out_locs))
       and (((e->>'from') = any(field_locs))
            or (e->>'from' is null and coalesce((e->>'fromField')::boolean, false))) then
      need := (e->>'at') >= '2026-11-24T00:00:00.000Z';
    elsif need and (e->>'t' = 'sanitized' or (e->>'t' = 'dnr' and e->>'sanitized' = 'Yes')) then
      need := false;
    end if;
  end loop;
  return need;
end $$;

create or replace function public.enforce_sanitizing() returns trigger
language plpgsql as $$
begin
  if (tg_op = 'INSERT' or (new.doc->>'location') is distinct from (old.doc->>'location'))
     and coalesce(new.doc->>'location','') <> 'checkin'
     and public.device_needs_sanitizing(new.doc) then
    raise exception 'Device % is not sanitized. Record it sanitized before it moves on from Check-in.', new.doc->>'serial';
  end if;
  return new;
end $$;

drop trigger if exists devices_sanitizing on public.devices;
create trigger devices_sanitizing before insert or update on public.devices
  for each row execute function public.enforce_sanitizing();

-- 5. History lock: rows in device_events can't be changed or deleted.
-- The one exception is dt_import_legacy below, which rebuilds the imported rows.

create or replace function public.block_event_changes() returns trigger
language plpgsql as $$
begin
  if tg_op = 'DELETE' and old.imported
     and current_setting('dt.reimport', true) = 'on' then
    return old;
  end if;
  raise exception 'Device history is locked and cannot be changed or removed';
end $$;

drop trigger if exists device_events_locked on public.device_events;
create trigger device_events_locked before update or delete on public.device_events
  for each row execute function public.block_event_changes();

-- 6. record_event: the server side save path. Checks the revision, stamps the signed in person,
-- enforces the 15 minute fix window by the server's clock, and logs every entry to device_events.
-- The current app does not call this yet; it saves straight to devices. See the handoff doc.

create or replace function public.record_event(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  v_uid   uuid := auth.uid();
  v_op    text := p->>'op_id';
  v_dev   text := p->>'device_id';
  v_kind  text := coalesce(p->>'kind', 'update');
  v_doc   jsonb;
  v_rev   int;
  v_cur   record;
  v_new   jsonb := '[]'::jsonb;
  v_ev    jsonb;
  v_orig  jsonb;
  v_idx   int;
  v_n     int := 0;
  v_key   text;
  v_hold  text;
  v_kindc text;
  v_cust  uuid;
begin
  if v_uid is null then
    raise exception 'Sign in required' using errcode = '42501';
  end if;
  if v_op is null or v_dev is null then
    raise exception 'op_id and device_id are required';
  end if;

  if exists (select 1 from device_events where op_id = v_op) then
    select revision, doc into v_rev, v_doc from devices where id = v_dev;
    return jsonb_build_object('status', 'duplicate', 'revision', v_rev, 'doc', v_doc);
  end if;

  if v_kind = 'create' then
    v_doc := p->'doc';
    if v_doc is null then raise exception 'doc is required to create a device'; end if;
    if exists (select 1 from devices where id = v_dev) then
      raise exception 'Device % already exists', v_dev;
    end if;
    if coalesce(v_doc->>'serial', '') <> '' and exists (
         select 1 from devices
         where doc->'voided' is null and lower(doc->>'serial') = lower(v_doc->>'serial')) then
      raise exception 'Serial % is already on file', v_doc->>'serial' using errcode = '23505';
    end if;
    v_new := coalesce(v_doc->'events', '[]'::jsonb);
    v_doc := v_doc - 'events' || jsonb_build_object('events', '[]'::jsonb);
    v_rev := 0;
    insert into devices (id, doc, updated_at, revision) values (v_dev, v_doc, now(), 0);
  else
    select id, doc, revision into v_cur from devices where id = v_dev for update;
    if not found then raise exception 'Device % not found', v_dev; end if;
    if v_cur.revision is distinct from (p->>'base_revision')::int then
      return jsonb_build_object('status', 'conflict', 'revision', v_cur.revision, 'doc', v_cur.doc);
    end if;
    v_doc := v_cur.doc;
    v_rev := v_cur.revision;
    v_new := coalesce(p->'events', '[]'::jsonb);

    for v_key in select jsonb_object_keys(coalesce(p->'patch', '{}'::jsonb)) loop
      continue when v_key = 'events';
      if jsonb_typeof(p->'patch'->v_key) = 'null' then
        v_doc := v_doc - v_key;
      else
        v_doc := jsonb_set(v_doc, array[v_key], p->'patch'->v_key, true);
      end if;
    end loop;

    if p ? 'amend' then
      v_idx  := (p->'amend'->>'index')::int;
      v_orig := v_doc->'events'->v_idx;
      if v_orig is null then raise exception 'That entry does not exist'; end if;
      if v_orig->>'by' is distinct from v_uid::text then
        raise exception 'That entry is locked: only the person who made it can fix it';
      end if;
      if now() - (v_orig->>'at')::timestamptz > interval '15 minutes' then
        raise exception 'That entry is locked: the 15 minute fix window has closed';
      end if;
      v_ev := (p->'amend'->'event') || jsonb_build_object('by', v_orig->'by', 'at', v_orig->'at');
      v_doc := jsonb_set(v_doc, array['events', v_idx::text], v_ev);
      insert into device_events (device_id, op_id, type, occurred_at, actor_id, details, legacy_index)
      values (v_dev, v_op || ':fix', 'correction', now(), v_uid,
              jsonb_build_object('index', v_idx, 'before', v_orig, 'after', v_ev), v_idx);
      v_n := v_n + 1;
    end if;
  end if;

  for v_ev in select value from jsonb_array_elements(v_new) loop
    v_ev := v_ev || jsonb_build_object('by', v_uid::text);
    v_doc := jsonb_set(v_doc, '{events}', coalesce(v_doc->'events', '[]'::jsonb) || jsonb_build_array(v_ev));
    insert into device_events
      (device_id, op_id, type, occurred_at, actor_id, from_location, to_location,
       custodian_name, ownership_to, details, legacy_index)
    values
      (v_dev,
       case when v_n = 0 then v_op else v_op || ':' || v_n end,
       coalesce(v_ev->>'t', 'unknown'),
       coalesce((v_ev->>'at')::timestamptz, now()),
       v_uid,
       v_ev->>'from', v_ev->>'to',
       nullif(trim(v_ev->>'holder'), ''),
       case when v_ev->>'t' = 'move' and v_ev->>'to' = 'sold' then 'customer'
            when v_ev->>'t' = 'move' and v_ev->>'from' = 'sold' then 'company' end,
       v_ev,
       jsonb_array_length(v_doc->'events') - 1);
    v_n := v_n + 1;
  end loop;

  if v_n = 0 and v_kind <> 'create' and coalesce(p->'patch', '{}'::jsonb) = '{}'::jsonb then
    return jsonb_build_object('status', 'unchanged', 'revision', v_rev, 'doc', v_doc);
  end if;

  v_hold  := nullif(trim(v_doc->>'holder'), '');
  v_kindc := case v_doc->>'location' when 'rep' then 'rep' when 'event' then 'event'
                                     when 'customer' then 'customer' when 'sold' then 'customer' end;
  v_cust  := null;
  if v_hold is not null and v_kindc is not null then
    insert into custodians (kind, name, velocity_number)
    values (v_kindc, v_hold, nullif(trim(v_doc->>'holderRef'), ''))
    on conflict do nothing;
    select id into v_cust from custodians where kind = v_kindc and lower(name) = lower(v_hold);
    if v_kindc = 'customer' and nullif(trim(v_doc->>'holderRef'), '') is not null then
      update custodians set velocity_number = trim(v_doc->>'holderRef') where id = v_cust;
    end if;
  end if;

  v_rev := v_rev + 1;
  update devices set
    doc          = v_doc,
    updated_at   = now(),
    revision     = v_rev,
    manufacturer = v_doc->>'mfr',
    model        = v_doc->>'model',
    serial       = v_doc->>'serial',
    ownership    = case when v_doc->>'location' = 'sold' then 'customer' else 'company' end,
    location_id  = case when v_doc->>'location' in (select id from locations) then v_doc->>'location' end,
    custodian_id = v_cust
  where id = v_dev;

  return jsonb_build_object('status', 'saved', 'revision', v_rev, 'doc', v_doc);
end $$;

-- 7. dt_import_legacy: rebuilds device_events, custodians and the reporting columns
-- from what is stored in each device's doc. Run "select public.dt_import_legacy();"
-- after copying devices into a new project to bring the history table up to date.

create or replace function public.dt_import_legacy() returns text
language plpgsql as $$
declare n_events int; n_devices int;
begin
  perform set_config('dt.reimport', 'on', true);
  delete from public.device_events where imported;

  update public.devices set custodian_id = null;
  delete from public.custodians where kind <> 'employee';

  insert into public.custodians (kind, name, velocity_number)
  select k.kind, min(k.name), max(k.ref)
  from (
    select case d.doc->>'location' when 'rep' then 'rep' when 'event' then 'event' else 'customer' end as kind,
           trim(d.doc->>'holder') as name,
           nullif(trim(d.doc->>'holderRef'), '') as ref
    from public.devices d
    where d.doc->>'location' in ('rep','event','customer','sold')
      and coalesce(trim(d.doc->>'holder'), '') <> ''
  ) k
  group by k.kind, lower(k.name)
  on conflict do nothing;

  insert into public.device_events
    (device_id, op_id, type, occurred_at, actor_id, from_location, to_location,
     custodian_name, details, imported, legacy_index)
  select d.id,
         'import:' || d.id || ':' || (e.idx - 1),
         coalesce(e.ev->>'t', 'unknown'),
         coalesce((e.ev->>'at')::timestamptz, (d.doc->>'createdAt')::timestamptz, now()),
         (select u.id from auth.users u where u.id::text = e.ev->>'by'),
         e.ev->>'from',
         e.ev->>'to',
         nullif(trim(e.ev->>'holder'), ''),
         e.ev,
         true,
         e.idx - 1
  from public.devices d
  cross join lateral jsonb_array_elements(coalesce(d.doc->'events', '[]'::jsonb))
       with ordinality as e(ev, idx);
  get diagnostics n_events = row_count;

  update public.devices d set
    manufacturer = d.doc->>'mfr',
    model        = d.doc->>'model',
    serial       = d.doc->>'serial',
    ownership    = case when d.doc->>'location' = 'sold' then 'customer' else 'company' end,
    location_id  = case when d.doc->>'location' in (select id from public.locations)
                        then d.doc->>'location' end,
    custodian_id = (select c.id from public.custodians c
                    where lower(c.name) = lower(trim(d.doc->>'holder'))
                      and c.kind = case d.doc->>'location' when 'rep' then 'rep'
                                     when 'event' then 'event' else 'customer' end
                    limit 1),
    revision     = jsonb_array_length(coalesce(d.doc->'events', '[]'::jsonb));
  get diagnostics n_devices = row_count;

  return n_devices || ' devices updated, ' || n_events || ' events imported';
end $$;

-- 8. Locations, photo and file storage, and live updates

-- These match the location list in index.html (LOCS and OLD_LOCS).
insert into public.locations (id, name, zone) values
  ('checkin',   'Check-in',                       'warehouse'),
  ('ready',     'Ready devices',                  'warehouse'),
  ('marketing', 'Marketing',                      'warehouse'),
  ('cpo',       'CPO',                            'warehouse'),
  ('newsale',   'New',                            'warehouse'),
  ('intake',    'Service bench',                  'service'),
  ('defective', 'Defective closet',               'service'),
  ('partedout', 'Parted out',                     'service'),
  ('bench',     'In repair (old location)',       'service'),
  ('contam',    'Contamination closet (retired)', 'service'),
  ('event',     'At an event',                    'out'),
  ('customer',  'Customer units',                 'out'),
  ('rep',       'Rep units',                      'out'),
  ('sold',      'Sold',                           'out'),
  ('shipped',   'Returned to manufacturer',       'out')
on conflict (id) do nothing;

-- Private bucket for D&R photos, scan photos and documents.
insert into storage.buckets (id, name, public) values ('files', 'files', false)
on conflict (id) do nothing;

drop policy if exists "team reads files" on storage.objects;
create policy "team reads files" on storage.objects for select to authenticated using (bucket_id = 'files');
drop policy if exists "team uploads files" on storage.objects;
create policy "team uploads files" on storage.objects for insert to authenticated with check (bucket_id = 'files');

-- The app listens for device changes so every phone updates on its own.
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'devices') then
    alter publication supabase_realtime add table public.devices;
  end if;
end $$;

-- 9. Trail lock: a save can only add to a device's trail. The person who made an entry
-- can fix or undo it within 30 minutes. SQL Editor changes are not affected.

create or replace function public.lock_trail() returns trigger
language plpgsql as $$
declare
  o jsonb := coalesce(old.doc->'events', '[]'::jsonb);
  n jsonb := coalesce(new.doc->'events', '[]'::jsonb);
  i int;
  made timestamptz;
begin
  -- Only app users are checked. The SQL Editor and server functions run as other roles.
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;
  if jsonb_typeof(n) is distinct from 'array' or jsonb_array_length(n) < jsonb_array_length(o) then
    raise exception 'Device history is locked: past entries cannot be removed.';
  end if;
  for i in 0 .. jsonb_array_length(o) - 1 loop
    if (o->i) is distinct from (n->i) then
      begin
        made := (o->i->>'at')::timestamptz;
      exception when others then
        made := null;
      end;
      if (o->i->>'by') is distinct from auth.uid()::text
         or made is null
         or now() - made > interval '30 minutes' then
        raise exception 'Device history is locked: entry % can no longer be changed.', i + 1;
      end if;
    end if;
  end loop;
  return new;
end $$;

drop trigger if exists devices_trail_lock on public.devices;
create trigger devices_trail_lock before update on public.devices
  for each row execute function public.lock_trail();

-- 10. Make yourself admin. Sign in to the app once first so your name row exists,
-- then put your sign in email between the quotes and run this line on its own.
-- update public.profiles set role = 'admin' where id = (select id from auth.users where email = 'PUT-YOUR-EMAIL-HERE');
