-- The parts of a Supabase project the migrations rely on, for a plain local Postgres.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
create role authenticator login noinherit;
grant anon, authenticated, service_role to authenticator;

create schema extensions;
grant usage on schema public, extensions to anon, authenticated, service_role;
-- Supabase's (permissive) defaults: the migrations must lock things down by themselves.
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

create schema realtime;
create function realtime.send(payload jsonb, event text, topic text, private boolean default true)
returns void language sql as $$
  select pg_notify('realtime', jsonb_build_object(
    'payload', payload, 'event', event, 'topic', topic, 'private', private)::text)
$$;

create schema storage;
create table storage.buckets (id text primary key, name text not null, public boolean default false);

create schema cron;
create table cron.job (jobname text primary key, schedule text, command text);
create function cron.schedule(text, text, text) returns bigint language sql as $$
  insert into cron.job values ($1, $2, $3); select 1::bigint
$$;
