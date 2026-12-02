Cliplet for Linux runs on:

- **Wayland** compositors that let other programs watch the clipboard (the data-control
  protocol): KDE Plasma and wlroots compositors such as Sway, Hyprland, river, labwc or niri.
- **X11** sessions: Xfce, Cinnamon, MATE, KDE Plasma on X11, i3 and other X11 window managers.
  The X server needs the XFixes extension, which every current one has.

GNOME on Wayland is not supported: it doesn't let other programs watch the clipboard.

The capture daemon and the app pick the backend from the session when they start: Wayland if
`WAYLAND_DISPLAY` is set or `XDG_SESSION_TYPE=wayland`, otherwise X11 if `DISPLAY` is set. To
force one, for testing, set `CLIPLET_DISPLAY_SERVER=wayland` or `CLIPLET_DISPLAY_SERVER=x11`.

On X11, an entry copied back from Cliplet stays on the clipboard while Cliplet is open. When
Cliplet closes, X11 drops it unless a clipboard manager keeps it (most desktops have one).
