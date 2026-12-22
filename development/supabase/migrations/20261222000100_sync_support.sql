-- sync_support.sql — additions to the design doc's cloud_postgres.sql that the apps need.

-- ── "Delete everywhere" ────────────────────────────────────────────
-- A tombstone normally means "no longer in the cloud" (removed, or expired by retention), and
-- devices that had downloaded the entry keep their copy. When the user asks to delete an entry
-- everywhere, the tombstone also carries this flag and every device deletes its copy.
alter table public.entries add column purge_copies boolean not null default false;

create function public.delete_entries_everywhere(p_ids uuid[]) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform app.require_device();
  perform app.tombstone_entries(p_ids);
  -- Also flags entries that were already tombstones (e.g. expired), so copies still go away.
  update public.entries set purge_copies = true
   where id = any (p_ids) and not purge_copies;
  get diagnostics n = row_count;
  return n;
end $$;

-- ── Storage cleanup queue, for the "media" Edge Function ───────────
-- The app schema is not exposed by the API, so the function (service role) goes through these.
create function public.storage_gc_batch(p_limit int default 100) returns setof text
language sql stable security definer set search_path = '' as $$
  select path from app.storage_gc order by queued_at limit least(greatest(p_limit, 1), 1000)
$$;

create function public.storage_gc_done(p_paths text[]) returns void
language sql security definer set search_path = '' as $$
  delete from app.storage_gc where path = any (p_paths)
$$;

-- ── Explicit grants ────────────────────────────────────────────────
-- Don't rely on the project's default privileges, which differ between Supabase projects.
revoke all on function public.storage_gc_batch(int), public.storage_gc_done(text[])
  from public, anon, authenticated;
grant execute on function public.storage_gc_batch(int), public.storage_gc_done(text[]) to service_role;
grant select on public.devices, public.entries to service_role;

grant execute on function
  public.bootstrap_space(uuid, text, public.device_platform, bytea, bytea, bytea, jsonb, bytea),
  public.create_pairing_code(text),
  public.claim_pairing(text, uuid, text, public.device_platform, bytea),
  public.claim_with_recovery(bytea, uuid, text, public.device_platform, bytea),
  public.rotate_recovery(bytea, bytea, jsonb, bytea),
  public.heartbeat(),
  public.revoke_device(uuid),
  public.set_entry_boards(uuid, uuid[]),
  public.touch_entries(uuid[], timestamptz[]),
  public.remove_entry_from_cloud(uuid[]),
  public.delete_entries_everywhere(uuid[]),
  public.delete_board(uuid)
to anon;
