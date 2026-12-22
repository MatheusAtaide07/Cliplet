-- cloud_postgres.sql — one Supabase project per person (a "space"), no auth.users
create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_cron;

create schema if not exists app;                 -- outside the API (PostgREST only exposes public)
grant usage on schema app to anon, authenticated;

create type public.device_platform as enum ('ios','ipados','macos','linux');
create type public.entry_kind      as enum ('text','image','color','file','link','unknown');
create type public.entry_source    as enum ('clipboard','share_sheet','keyboard','manual');

create sequence public.server_seq;
grant usage on sequence public.server_seq to anon;   -- default nextval on inserts

-- ── Exposed tables ─────────────────────────────────────────────────
create table public.devices (
  id            uuid primary key,                  -- generated on the device
  name          text not null,
  platform      public.device_platform not null,
  token_hash    bytea not null unique,             -- sha256 of the token; never readable through the API
  created_at    timestamptz not null default now(),
  last_seen_at  timestamptz,
  revoked_at    timestamptz,
  updated_at    timestamptz not null default now(),
  server_seq    bigint not null default nextval('public.server_seq')
);

create table public.space_settings (
  id                  boolean primary key default true check (id),   -- single row
  retention_days      int check (retention_days is null or retention_days > 0), -- null = never
  keep_board_entries  boolean not null default true,
  tombstone_days      int not null default 90 check (tombstone_days > 0),
  updated_at          timestamptz not null default now(),
  server_seq          bigint not null default nextval('public.server_seq')
);

create table public.boards (
  id          uuid primary key,
  name_enc    bytea,                                -- null only on a tombstone
  color       text not null check (color ~ '^#[0-9A-Fa-f]{6}$'),
  position    double precision not null default 0,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz,
  server_seq  bigint not null default nextval('public.server_seq'),
  check (deleted_at is not null or name_enc is not null)
);

create table public.entries (
  id             uuid primary key,                  -- UUIDv7 from the source device
  device_id      uuid not null references public.devices(id),
  kind           public.entry_kind not null,
  source         public.entry_source not null default 'clipboard',
  created_at     timestamptz not null,
  last_used_at   timestamptz not null,
  byte_size      bigint not null default 0 check (byte_size >= 0),
  content_hmac   text,
  meta_enc       bytea,                              -- {file_name, mime_type}
  preview_enc    bytea,
  thumbnail_enc  bytea check (octet_length(thumbnail_enc) <= 32768),
  payload_enc    bytea check (octet_length(payload_enc) <= 65536 + 40), -- 64 KB + nonce/tag
  storage_path   text unique check (storage_path = 'media/' || id::text),
  deleted_at     timestamptz,                        -- tombstone
  updated_at     timestamptz not null default now(),
  server_seq     bigint not null default nextval('public.server_seq'),
  check (payload_enc is null or storage_path is null),
  check (deleted_at is not null or payload_enc is not null or storage_path is not null)
);

create table public.entry_boards (
  entry_id  uuid not null references public.entries(id) on delete cascade,
  board_id  uuid not null references public.boards(id)  on delete cascade,
  added_at  timestamptz not null default now(),
  primary key (entry_id, board_id)
);

create index devices_seq        on public.devices (server_seq);
create index boards_seq         on public.boards (server_seq);
create index entries_seq        on public.entries (server_seq);
create index entries_device     on public.entries (device_id);
create index entries_recent     on public.entries (last_used_at) where deleted_at is null;
create index entries_hmac       on public.entries (content_hmac) where deleted_at is null;
create index entry_boards_board on public.entry_boards (board_id);

create view public.entry_catalog with (security_invoker = true) as
select e.id, e.device_id, e.kind, e.source, e.created_at, e.last_used_at, e.byte_size,
       e.content_hmac, e.meta_enc, e.preview_enc, e.thumbnail_enc,
       (e.storage_path is not null) as has_file,
       e.deleted_at, e.server_seq,
       coalesce(array_agg(eb.board_id) filter (where eb.board_id is not null), '{}') as board_ids
  from public.entries e
  left join public.entry_boards eb on eb.entry_id = e.id
 group by e.id;

-- ── Internal tables (schema app) ───────────────────────────────────
create table app.vault (
  id             boolean primary key default true check (id),   -- single row
  wrapped_key    bytea not null,   -- space key encrypted with Argon2id(recovery code)
  kdf_salt       bytea not null,
  kdf_params     jsonb not null,   -- e.g. {"alg":"argon2id","m_kib":65536,"t":3,"p":1}
  recovery_hash  bytea not null,   -- sha256(HKDF(code, "verify"))
  updated_at     timestamptz not null default now()
);

create table app.pairing_codes (
  code_hash   bytea primary key,   -- sha256 of the QR code
  created_by  uuid not null references public.devices(id) on delete cascade,
  expires_at  timestamptz not null,
  used_at     timestamptz
);

create table app.storage_gc (      -- objects to delete via the "media" Edge Function
  path       text primary key,
  queued_at  timestamptz not null default now()
);

-- ── server_seq and Realtime notice ─────────────────────────────────
create function app.bump_seq() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.server_seq := nextval('public.server_seq');
  new.updated_at := now();
  return new;
end $$;

create trigger devices_bump  before update of name, revoked_at on public.devices
  for each row execute function app.bump_seq();
create trigger settings_bump before update on public.space_settings
  for each row execute function app.bump_seq();
create trigger boards_bump   before update on public.boards
  for each row execute function app.bump_seq();
create trigger entries_bump  before update on public.entries
  for each row execute function app.bump_seq();

create function app.notify_change() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  -- data-free notice on a public channel; devices fetch the changes over REST
  perform realtime.send(jsonb_build_object('table', tg_table_name), 'changed', 'space', false);
  return null;
end $$;

create trigger devices_notify  after insert or update of name, revoked_at on public.devices
  for each statement execute function app.notify_change();
create trigger settings_notify after update on public.space_settings
  for each statement execute function app.notify_change();
create trigger boards_notify   after insert or update on public.boards
  for each statement execute function app.notify_change();
create trigger entries_notify  after insert or update on public.entries
  for each statement execute function app.notify_change();

-- ── Device identity ────────────────────────────────────────────────
create function app.current_device_id() returns uuid
language sql stable security definer set search_path = '' as $$
  select d.id
    from public.devices d
   where d.revoked_at is null
     and d.token_hash = extensions.digest(
           coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'x-device-token', ''),
           'sha256')
$$;

create function app.require_device() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare v uuid := app.current_device_id();
begin
  if v is null then
    raise exception 'device not authorized' using errcode = '42501';
  end if;
  return v;
end $$;

revoke all on function app.current_device_id(), app.require_device() from public;
grant execute on function app.current_device_id(), app.require_device() to anon, authenticated;

-- ── RLS and grants ─────────────────────────────────────────────────
alter table public.devices        enable row level security;
alter table public.space_settings enable row level security;
alter table public.boards         enable row level security;
alter table public.entries        enable row level security;
alter table public.entry_boards   enable row level security;

revoke all on public.devices, public.space_settings, public.boards,
              public.entries, public.entry_boards, public.entry_catalog
  from anon, authenticated;

grant select (id, name, platform, created_at, last_seen_at, revoked_at, updated_at, server_seq)
  on public.devices to anon;                         -- token_hash left out
grant update (name) on public.devices to anon;
grant select on public.space_settings to anon;
grant update (retention_days, keep_board_entries) on public.space_settings to anon;
grant select on public.boards to anon;
grant insert (id, name_enc, color, position, created_at) on public.boards to anon;
grant update (name_enc, color, position) on public.boards to anon;
grant select on public.entries to anon;
grant insert (id, device_id, kind, source, created_at, last_used_at, byte_size, content_hmac,
              meta_enc, preview_enc, thumbnail_enc, payload_enc, storage_path)
  on public.entries to anon;
grant select on public.entry_boards, public.entry_catalog to anon;

create policy devices_read on public.devices for select to anon
  using ((select app.current_device_id()) is not null);
create policy devices_rename on public.devices for update to anon
  using (id = (select app.current_device_id()))
  with check (id = (select app.current_device_id()));

create policy settings_read on public.space_settings for select to anon
  using ((select app.current_device_id()) is not null);
create policy settings_edit on public.space_settings for update to anon
  using ((select app.current_device_id()) is not null) with check (true);

create policy boards_read on public.boards for select to anon
  using ((select app.current_device_id()) is not null);
create policy boards_insert on public.boards for insert to anon
  with check ((select app.current_device_id()) is not null);
create policy boards_edit on public.boards for update to anon
  using ((select app.current_device_id()) is not null and deleted_at is null)
  with check (deleted_at is null);

create policy entries_read on public.entries for select to anon
  using ((select app.current_device_id()) is not null);
create policy entries_insert on public.entries for insert to anon
  with check (device_id = (select app.current_device_id()));

create policy entry_boards_read on public.entry_boards for select to anon
  using ((select app.current_device_id()) is not null);

-- ── Device enrollment ──────────────────────────────────────────────
create function public.bootstrap_space(
  p_device_id uuid, p_name text, p_platform public.device_platform, p_token_hash bytea,
  p_wrapped_key bytea, p_kdf_salt bytea, p_kdf_params jsonb, p_recovery_hash bytea)
returns void language plpgsql security definer set search_path = '' as $$
begin
  lock table public.devices in exclusive mode;
  if exists (select 1 from public.devices) then
    raise exception 'space already set up' using errcode = '42501';
  end if;
  insert into public.devices (id, name, platform, token_hash)
  values (p_device_id, p_name, p_platform, p_token_hash);
  insert into app.vault (wrapped_key, kdf_salt, kdf_params, recovery_hash)
  values (p_wrapped_key, p_kdf_salt, p_kdf_params, p_recovery_hash);
  insert into public.space_settings default values;
end $$;

create function public.create_pairing_code(p_code text) returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  v_dev uuid := app.require_device();
  v_exp timestamptz := now() + interval '10 minutes';
begin
  if length(p_code) < 43 then          -- 32 bytes in base64url
    raise exception 'code too short';
  end if;
  insert into app.pairing_codes (code_hash, created_by, expires_at)
  values (extensions.digest(p_code, 'sha256'), v_dev, v_exp);
  return v_exp;
end $$;

create function public.claim_pairing(
  p_code text, p_device_id uuid, p_name text, p_platform public.device_platform, p_token_hash bytea)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update app.pairing_codes set used_at = now()
   where code_hash = extensions.digest(p_code, 'sha256')
     and used_at is null and expires_at > now();
  if not found then
    raise exception 'invalid or expired code' using errcode = '42501';
  end if;
  insert into public.devices (id, name, platform, token_hash)
  values (p_device_id, p_name, p_platform, p_token_hash);
end $$;

create function public.claim_with_recovery(
  p_recovery_proof bytea, p_device_id uuid, p_name text,
  p_platform public.device_platform, p_token_hash bytea)
returns table (wrapped_key bytea, kdf_salt bytea, kdf_params jsonb)
language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from app.vault v
                  where v.recovery_hash = extensions.digest(p_recovery_proof, 'sha256')) then
    raise exception 'invalid recovery code' using errcode = '42501';
  end if;
  insert into public.devices (id, name, platform, token_hash)
  values (p_device_id, p_name, p_platform, p_token_hash);
  return query select v.wrapped_key, v.kdf_salt, v.kdf_params from app.vault v;
end $$;

create function public.rotate_recovery(
  p_wrapped_key bytea, p_kdf_salt bytea, p_kdf_params jsonb, p_recovery_hash bytea)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform app.require_device();
  update app.vault
     set wrapped_key = p_wrapped_key, kdf_salt = p_kdf_salt, kdf_params = p_kdf_params,
         recovery_hash = p_recovery_hash, updated_at = now();
end $$;

create function public.heartbeat() returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.devices set last_seen_at = now() where id = app.require_device();
end $$;

create function public.revoke_device(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform app.require_device();
  update public.devices set revoked_at = now() where id = p_id and revoked_at is null;
end $$;

-- ── Entries and boards ─────────────────────────────────────────────
create function public.set_entry_boards(p_entry_id uuid, p_board_ids uuid[]) returns bigint
language plpgsql security definer set search_path = '' as $$
declare v_seq bigint;
begin
  perform app.require_device();
  if exists (select 1 from unnest(p_board_ids) as b(id)
              where not exists (select 1 from public.boards x
                                 where x.id = b.id and x.deleted_at is null)) then
    raise exception 'board missing or deleted';
  end if;
  update public.entries set updated_at = now()        -- new server_seq via trigger
   where id = p_entry_id and deleted_at is null
  returning server_seq into v_seq;
  if v_seq is null then
    raise exception 'entry missing or deleted';
  end if;
  delete from public.entry_boards
   where entry_id = p_entry_id and board_id <> all (p_board_ids);
  insert into public.entry_boards (entry_id, board_id)
  select p_entry_id, b from unnest(p_board_ids) as b
  on conflict do nothing;
  return v_seq;
end $$;

create function public.touch_entries(p_ids uuid[], p_used_at timestamptz[]) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform app.require_device();
  update public.entries e
     set last_used_at = least(t.used_at, now())
    from unnest(p_ids, p_used_at) as t(id, used_at)
   where e.id = t.id and e.deleted_at is null
     and e.last_used_at < least(t.used_at, now());
end $$;

create function app.tombstone_entries(p_ids uuid[]) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  insert into app.storage_gc (path)
  select storage_path from public.entries
   where id = any (p_ids) and deleted_at is null and storage_path is not null
  on conflict do nothing;
  delete from public.entry_boards where entry_id = any (p_ids);
  update public.entries
     set deleted_at = now(), content_hmac = null, meta_enc = null, preview_enc = null,
         thumbnail_enc = null, payload_enc = null, storage_path = null
   where id = any (p_ids) and deleted_at is null;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function app.tombstone_entries(uuid[]) from public;

create function public.remove_entry_from_cloud(p_ids uuid[]) returns int
language plpgsql security definer set search_path = '' as $$
begin
  perform app.require_device();
  return app.tombstone_entries(p_ids);
end $$;

create function public.delete_board(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_entries uuid[];
begin
  perform app.require_device();
  select coalesce(array_agg(entry_id), '{}') into v_entries
    from public.entry_boards where board_id = p_id;
  delete from public.entry_boards where board_id = p_id;
  update public.entries set updated_at = now()   -- other devices receive the new list
   where id = any (v_entries) and deleted_at is null;
  update public.boards set deleted_at = now(), name_enc = null
   where id = p_id and deleted_at is null;
end $$;

-- ── Retention and cleanup (pg_cron) ────────────────────────────────
create function app.expire_entries() returns int
language plpgsql security definer set search_path = '' as $$
declare
  s public.space_settings;
  v_ids uuid[];
begin
  select * into s from public.space_settings;
  if s.retention_days is null then
    return 0;
  end if;
  select coalesce(array_agg(e.id), '{}') into v_ids
    from public.entries e
   where e.deleted_at is null
     and e.last_used_at < now() - make_interval(days => s.retention_days)
     and not (s.keep_board_entries
              and exists (select 1 from public.entry_boards b where b.entry_id = e.id));
  return app.tombstone_entries(v_ids);
end $$;

create function app.purge_tombstones() returns void
language plpgsql security definer set search_path = '' as $$
declare d int;
begin
  select tombstone_days into d from public.space_settings;
  delete from public.entries where deleted_at < now() - make_interval(days => coalesce(d, 90));
  delete from public.boards  where deleted_at < now() - make_interval(days => coalesce(d, 90));
  delete from app.pairing_codes where expires_at < now() - interval '1 day';
end $$;

revoke all on function app.expire_entries(), app.purge_tombstones() from public;

select cron.schedule('expire-entries',   '17 3 * * *', 'select app.expire_entries()');
select cron.schedule('purge-tombstones', '41 3 * * *', 'select app.purge_tombstones()');

-- ── Storage ────────────────────────────────────────────────────────
insert into storage.buckets (id, name, public)
values ('clipboard-media', 'clipboard-media', false)
on conflict (id) do nothing;
-- No storage.objects policy for anon: only the "media" Edge Function
-- (service role) creates signed URLs, after checking the device token.
