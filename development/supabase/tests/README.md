Tests against a throwaway local stand-in for a Supabase project: a real Postgres and PostgREST with
the migrations applied and the real `media` function. Only the gateway, Storage and Realtime are
emulated. No Docker and no Supabase account needed, just `initdb`/`pg_ctl`/`psql`, `postgrest` and
`deno` on the PATH:

```sh
development/supabase/tests/run.sh swift test --package-path development/ClipletKitTests
```
