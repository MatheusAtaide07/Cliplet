//! Wayland backend: watches the clipboard through the data-control protocol (KDE Plasma,
//! wlroots compositors such as Sway and Hyprland…).

use std::io::Read;

use wl_clipboard_rs::{
    paste::{Error, Seat},
    watch::{ClipboardEvent, ClipboardType, Offer, Watcher},
};

use crate::capture::{self, Selection};

/// One data-control offer.
struct WaylandSelection<'a, 'b> {
    mime_types: &'a [String],
    offer: &'a mut Offer<'b>,
}

impl Selection for WaylandSelection<'_, '_> {
    fn mime_types(&self) -> &[String] {
        self.mime_types
    }

    fn receive(&mut self, mime: &str) -> Result<Box<dyn Read + '_>, capture::Error> {
        Ok(Box::new(self.offer.receive(mime)?))
    }
}

/// Calls `on_change` for every clipboard change until the compositor goes away. `initial` is
/// true for the first call: the selection that was already there when the daemon started.
pub fn run(on_change: &mut dyn FnMut(&mut dyn Selection, bool)) -> Result<(), String> {
    let mut watcher = match Watcher::new(ClipboardType::Regular, Seat::Unspecified) {
        Ok(w) => w,
        Err(e @ Error::MissingProtocol { .. }) => {
            return Err(format!(
                "{e}. This compositor doesn't let other programs watch the clipboard (GNOME \
                 doesn't); Cliplet needs KDE Plasma, a wlroots compositor or an X11 session."
            ));
        }
        Err(e) => return Err(format!("cannot watch the clipboard: {e}")),
    };

    let mut initial = true;
    loop {
        let event = match watcher.next_event() {
            Ok(Some(event)) => event,
            Ok(None) => return Ok(()),
            Err(e) => return Err(format!("clipboard error: {e}")),
        };
        if let ClipboardEvent::Changed { mime_types, mut offer, .. } = event {
            let mut sel = WaylandSelection { mime_types: &mime_types, offer: &mut offer };
            on_change(&mut sel, initial);
        }
        initial = false;
    }
}
