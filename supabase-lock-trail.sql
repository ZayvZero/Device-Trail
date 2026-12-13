-- Device Trail: lock the trail on the server.
-- Each device keeps its trail inside its record. This rule makes sure a save can only add to it.
-- Past entries can't be removed, reordered or changed, with one exception the app relies on:
-- the person who made an entry can fix or undo it within 30 minutes of when it was made.
-- (The app allows 15 minutes; the extra time covers a phone clock that runs off and slow saves.)
-- Changes made in the Supabase SQL Editor are not affected, so an admin can still correct data.
--
-- Run once: SQL Editor, New query, paste all of this, Run. Safe to run again.
-- To switch it off: drop trigger if exists devices_trail_lock on public.devices;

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

-- Check: this should print one row, devices_trail_lock.
select tgname from pg_trigger where tgname = 'devices_trail_lock';
