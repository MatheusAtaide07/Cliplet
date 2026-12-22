One test that goes through the whole app the way a person would: boards, setting up the cloud,
pairing by QR code (read from the screen, as the simulator has no camera), entries arriving from a
second device, filters, search, copying, deleting everywhere, going to the background, relaunching
and disconnecting. The test itself plays the second device.

```sh
development/UITests/run.sh
```

It needs XcodeGen and the tools listed in [`../supabase/tests`](../supabase/tests/README.md). It runs
on a simulator it creates and deletes, and leaves a picture of each step in `screenshots/`.
