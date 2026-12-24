-- Cliplet cloud sync: run this once in your Supabase project (Dashboard → SQL Editor → New query
-- → paste → Run). Running it again is safe: it only creates what is missing.
--
-- Cliplet connects with the project's secret key (sb_secret_..., or the legacy service_role key).
-- Row Level Security is on with no policies, and the anon / authenticated roles get no grants,
-- so the publishable (anon) key can't read or change anything here.
--
-- How devices find what changed: every insert or update gets the next number from
-- cliplet_server_seq (column server_seq), and each device asks for rows numbered above the last
-- one it saw. Writers take a transaction-scoped lock first, so rows are committed in the order
-- of their numbers and a reader can never skip a row committed late with a lower number.
-- Deletes are tombstones (deleted_at set), so other devices learn about them the same way.
-- Times are epoch milliseconds, like in the app's local database.

create sequence if not exists public.cliplet_server_seq;

create table if not exists public.cliplet_devices (
  id          uuid primary key,
  name        text not null,
  platform    text not null check (platform in ('ios','ipados','macos','linux')),
  created_at  bigint not null default (extract(epoch from now()) * 1000)::bigint,
  revoked_at  bigint,
  server_seq  bigint not null default 0
);

create table if not exists public.cliplet_boards (
  id          uuid primary key,
  name        text not null,
  color       text not null check (color ~ '^#[0-9A-Fa-f]{6}$'),
  position    double precision not null default 0,
  created_at  bigint not null,
  updated_at  bigint not null,
  deleted_at  bigint,
  server_seq  bigint not null default 0
);

create table if not exists public.cliplet_entries (
  id            uuid primary key,
  device_id     uuid not null references public.cliplet_devices(id),
  kind          text not null check (kind in ('text','image','color','file','link','unknown')),
  source        text not null default 'clipboard'
                  check (source in ('clipboard','share_sheet','keyboard','manual')),
  created_at    bigint not null,
  last_used_at  bigint not null,
  content_hash  text not null,
  preview_text  text,
  text_content  text,                       -- small content, inline
  storage_path  text,                       -- larger content: object in the cliplet-media bucket
  file_name     text,
  mime_type     text,
  byte_size     bigint not null default 0 check (byte_size >= 0),
  board_ids     uuid[] not null default '{}',
  deleted_at    bigint,
  server_seq    bigint not null default 0,
  check (text_content is null or storage_path is null)
);

create index if not exists cliplet_devices_seq on public.cliplet_devices(server_seq);
create index if not exists cliplet_boards_seq  on public.cliplet_boards(server_seq);
create index if not exists cliplet_entries_seq on public.cliplet_entries(server_seq);

-- Numbers every write (see the top of this file).
create or replace function public.cliplet_stamp() returns trigger
language plpgsql set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(7364019283746501);
  new.server_seq := nextval('public.cliplet_server_seq');
  return new;
end $$;

-- Rules every device's writes go through, whatever order they arrive in.
create or replace function public.cliplet_merge_device() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.created_at := old.created_at;
  new.revoked_at := coalesce(old.revoked_at, new.revoked_at);  -- a removed device stays removed
  return new;
end $$;

create or replace function public.cliplet_merge_board() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.created_at := old.created_at;
  new.deleted_at := coalesce(old.deleted_at, new.deleted_at);  -- deletes are final
  return new;
end $$;

create or replace function public.cliplet_merge_entry() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then
    new.created_at := old.created_at;
    new.device_id := old.device_id;
    new.last_used_at := greatest(old.last_used_at, new.last_used_at);
    new.deleted_at := coalesce(old.deleted_at, new.deleted_at);  -- deletes are final
  end if;
  if new.deleted_at is not null then
    -- Nothing of a deleted entry's content stays in the database.
    new.preview_text := null;
    new.text_content := null;
    new.storage_path := null;
    new.file_name := null;
    new.board_ids := '{}';
  end if;
  return new;
end $$;

drop trigger if exists cliplet_devices_merge on public.cliplet_devices;
create trigger cliplet_devices_merge before update on public.cliplet_devices
  for each row execute function public.cliplet_merge_device();
drop trigger if exists cliplet_boards_merge on public.cliplet_boards;
create trigger cliplet_boards_merge before update on public.cliplet_boards
  for each row execute function public.cliplet_merge_board();
drop trigger if exists cliplet_entries_merge on public.cliplet_entries;
create trigger cliplet_entries_merge before insert or update on public.cliplet_entries
  for each row execute function public.cliplet_merge_entry();

-- Named so they sort after the merge triggers (same timing runs in name order).
drop trigger if exists cliplet_z_stamp on public.cliplet_devices;
create trigger cliplet_z_stamp before insert or update on public.cliplet_devices
  for each row execute function public.cliplet_stamp();
drop trigger if exists cliplet_z_stamp on public.cliplet_boards;
create trigger cliplet_z_stamp before insert or update on public.cliplet_boards
  for each row execute function public.cliplet_stamp();
drop trigger if exists cliplet_z_stamp on public.cliplet_entries;
create trigger cliplet_z_stamp before insert or update on public.cliplet_entries
  for each row execute function public.cliplet_stamp();

-- Only the secret key gets in.
alter table public.cliplet_devices enable row level security;
alter table public.cliplet_boards  enable row level security;
alter table public.cliplet_entries enable row level security;

revoke all on public.cliplet_devices, public.cliplet_boards, public.cliplet_entries
  from anon, authenticated;
revoke all on sequence public.cliplet_server_seq from anon, authenticated;
revoke execute on function public.cliplet_stamp(), public.cliplet_merge_device(),
  public.cliplet_merge_board(), public.cliplet_merge_entry() from public, anon, authenticated;

grant select, insert, update on public.cliplet_devices, public.cliplet_boards,
  public.cliplet_entries to service_role;
grant usage on sequence public.cliplet_server_seq to service_role;

-- Files (images, large text, copied files) go to a private bucket.
insert into storage.buckets (id, name, public)
values ('cliplet-media', 'cliplet-media', false)
on conflict (id) do nothing;
