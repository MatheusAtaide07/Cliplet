One test that goes through the whole app the way a person would: boards, connecting a
Supabase project, entries arriving from a second device, filters, search, copying, deleting
everywhere, going to the background, relaunching and disconnecting. The test itself plays the second device.

```sh
development/UITests/run.sh
```

A second, short test switches between the themes, on a light and on a dark device.

It needs XcodeGen and the tools listed in [`../supabase/tests`](../supabase/tests/README.md). It runs
on a simulator it creates and deletes, and leaves a picture of each step in `screenshots/`.
