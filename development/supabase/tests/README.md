Tests against a throwaway local stand-in for a Supabase project: a real Postgres and PostgREST set
up with [`setup.sql`](../../../clipletLinux/crates/sync/setup.sql), the same file you run in your
project. Only the gateway and Storage are emulated. No Docker and no Supabase account needed, just
`initdb`/`pg_ctl`/`psql`, `postgrest` and `deno` on the PATH:

```sh
development/supabase/tests/run.sh swift test --package-path development/ClipletKitTests
```

The Linux app's live test runs against it too, from `clipletLinux`:

```sh
../development/supabase/tests/run.sh sh -c \
  'CLIPLET_LIVE_URL=$CLIPLET_TEST_URL CLIPLET_LIVE_KEY=$CLIPLET_TEST_KEY cargo test -p cliplet-sync live -- --ignored'
```
