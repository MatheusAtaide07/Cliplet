One test that goes through the whole app the way a person would: boards, connecting a
Supabase project, entries arriving from a second device, filters, search, copying, deleting
everywhere, going to the background, relaunching and disconnecting. The test itself plays the second device.

```sh
development/UITests/run.sh
```

A second, short test switches between the themes, on a light and on a dark device.
A third checks the bar at the bottom: its order, pasting and searching. A fourth
checks that entries are squares, two side by side, and the menu for holding one.

The tests copy things, and the simulator shares its clipboard with the Mac: what you had copied is
replaced, and Cliplet for Mac, if it is open, saves the test entries. Pause it first.

It needs XcodeGen and the tools listed in [`../supabase/tests`](../supabase/tests/README.md). It runs
on a simulator it creates and deletes, and leaves a picture of each step in `screenshots/`.
