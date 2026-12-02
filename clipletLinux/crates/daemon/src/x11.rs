//! X11 backend: watches the `CLIPBOARD` selection with the XFixes extension and reads it with
//! the ICCCM selection protocol, including INCR transfers for large content.
//!
//! The daemon owns one unmapped window. For each change it asks the owner for `TARGETS`, then
//! for whichever target [`capture::read`] picks; the owner writes the answer into a property on
//! that window. Big answers come in INCR chunks: each time the daemon deletes the property, the
//! owner writes the next chunk, and an empty chunk ends the transfer.

use std::{
    collections::HashMap,
    io::{self, Cursor, Read},
    os::fd::AsRawFd,
    time::{Duration, Instant},
};

use x11rb::{
    atom_manager,
    connection::{Connection, RequestConnection},
    protocol::{
        Event,
        xfixes::{self, ConnectionExt as _, SelectionEventMask},
        xproto::{
            Atom, AtomEnum, ConnectionExt as _, CreateWindowAux, EventMask, Property,
            Timestamp, Window, WindowClass,
        },
    },
    rust_connection::RustConnection,
};

use crate::capture::{self, Selection};

type Error = capture::Error;

/// Largest content read from the clipboard; bigger selections are skipped.
const MAX_BYTES: usize = 512 * 1024 * 1024;
/// How long an owner may take to answer one request (or send one INCR chunk).
const STEP_TIMEOUT: Duration = Duration::from_secs(5);
/// Size of one GetProperty read, in 32-bit units (4 MiB).
const READ_WORDS: u32 = 1024 * 1024;

atom_manager! {
    Atoms: AtomsCookie {
        CLIPBOARD,
        TARGETS,
        INCR,
        // The property on our window that owners write their answers to.
        CLIPLET_SELECTION,
    }
}

/// A property as read from our window.
struct Prop {
    type_: Atom,
    data: Vec<u8>,
}

struct X11 {
    conn: RustConnection,
    win: Window,
    atoms: Atoms,
    names: HashMap<Atom, String>,
    atoms_by_name: HashMap<String, Atom>,
    /// The latest clipboard change seen while busy reading the previous one. Older ones are
    /// dropped: their content is gone once the owner changed.
    pending: Option<xfixes::SelectionNotifyEvent>,
}

/// Calls `on_change` for every clipboard change until the X server goes away. `initial` is true
/// for the selection that was already there when the daemon started.
pub fn run(on_change: &mut dyn FnMut(&mut dyn Selection, bool)) -> Result<(), String> {
    let mut x = X11::connect().map_err(|e| format!("cannot watch the X11 clipboard: {e}"))?;

    match x.has_owner() {
        Ok(true) => x.handle(x11rb::CURRENT_TIME, true, on_change),
        Ok(false) => {}
        Err(e) => return Err(format!("X11 connection lost: {e}")),
    }
    loop {
        let event = match x.pending.take() {
            Some(e) => e,
            None => x.next_change().map_err(|e| format!("X11 connection lost: {e}"))?,
        };
        // No owner: the app that had the clipboard quit, nothing to read.
        if event.owner != x11rb::NONE {
            x.handle(event.selection_timestamp, false, on_change);
        }
    }
}

impl X11 {
    fn connect() -> Result<Self, Error> {
        let (conn, screen) = x11rb::connect(None)?;
        if conn.extension_information(xfixes::X11_EXTENSION_NAME)?.is_none() {
            return Err("the X server has no XFixes extension, needed to see clipboard changes".into());
        }
        // Required before any other XFixes request.
        conn.xfixes_query_version(5, 0)?.reply()?;

        let root = conn.setup().roots[screen].root;
        let win = conn.generate_id()?;
        conn.create_window(
            x11rb::COPY_DEPTH_FROM_PARENT,
            win,
            root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_OUTPUT,
            x11rb::COPY_FROM_PARENT,
            // PropertyNotify drives INCR transfers. Never mapped, so never shown.
            &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE).override_redirect(1),
        )?;
        let atoms = Atoms::new(&conn)?.reply()?;
        conn.xfixes_select_selection_input(win, atoms.CLIPBOARD, SelectionEventMask::SET_SELECTION_OWNER)?;
        conn.flush()?;
        Ok(Self {
            conn,
            win,
            atoms,
            names: HashMap::new(),
            atoms_by_name: HashMap::new(),
            pending: None,
        })
    }

    fn has_owner(&self) -> Result<bool, Error> {
        let owner = self.conn.get_selection_owner(self.atoms.CLIPBOARD)?.reply()?.owner;
        Ok(owner != x11rb::NONE)
    }

    /// Blocks until the clipboard owner changes.
    fn next_change(&mut self) -> Result<xfixes::SelectionNotifyEvent, Error> {
        loop {
            if let Event::XfixesSelectionNotify(e) = self.conn.wait_for_event()?
                && e.selection == self.atoms.CLIPBOARD
            {
                return Ok(e);
            }
        }
    }

    fn handle(&mut self, time: Timestamp, initial: bool, on_change: &mut dyn FnMut(&mut dyn Selection, bool)) {
        let targets = match self.targets(time) {
            Ok(t) => t,
            Err(e) => {
                eprintln!("failed to read clipboard: {e}");
                return;
            }
        };
        let mut sel = X11Selection { x: self, time, targets };
        on_change(&mut sel, initial);
    }

    /// The target names the owner offers.
    fn targets(&mut self, time: Timestamp) -> Result<Vec<String>, Error> {
        let prop = self.convert(self.atoms.TARGETS, time)?;
        parse_atoms(&prop.data).into_iter().map(|a| self.name(a)).collect()
    }

    fn name(&mut self, atom: Atom) -> Result<String, Error> {
        if let Some(n) = self.names.get(&atom) {
            return Ok(n.clone());
        }
        let name = String::from_utf8_lossy(&self.conn.get_atom_name(atom)?.reply()?.name).into_owned();
        self.names.insert(atom, name.clone());
        self.atoms_by_name.insert(name.clone(), atom);
        Ok(name)
    }

    fn atom(&mut self, name: &str) -> Result<Atom, Error> {
        if let Some(&a) = self.atoms_by_name.get(name) {
            return Ok(a);
        }
        let atom = self.conn.intern_atom(false, name.as_bytes())?.reply()?.atom;
        self.atoms_by_name.insert(name.to_string(), atom);
        self.names.insert(atom, name.to_string());
        Ok(atom)
    }

    /// Asks the owner for the clipboard in `target` and reads the answer, INCR included.
    fn convert(&mut self, target: Atom, time: Timestamp) -> Result<Prop, Error> {
        let (win, prop, clipboard) = (self.win, self.atoms.CLIPLET_SELECTION, self.atoms.CLIPBOARD);
        self.conn.delete_property(win, prop)?;
        self.conn.convert_selection(win, clipboard, target, prop, time)?;
        self.conn.flush()?;

        let answered = self.wait_for(|ev| match ev {
            Event::SelectionNotify(e)
                if e.requestor == win && e.selection == clipboard && e.target == target =>
            {
                Some(e.property)
            }
            _ => None,
        })?;
        if answered == x11rb::NONE {
            let name = self.name(target).unwrap_or_else(|_| target.to_string());
            return Err(format!("the clipboard owner refused to give {name}").into());
        }

        let first = self.read_property()?;
        if first.type_ != self.atoms.INCR {
            return Ok(first);
        }
        // Reading the INCR property deleted it, which tells the owner to send the first chunk.
        let mut incr = Incr::new(MAX_BYTES);
        let mut type_ = x11rb::NONE;
        loop {
            self.wait_for(|ev| match ev {
                Event::PropertyNotify(e)
                    if e.window == win && e.atom == prop && e.state == Property::NEW_VALUE =>
                {
                    Some(())
                }
                _ => None,
            })?;
            // Deletes the chunk, asking for the next one.
            let chunk = self.read_property()?;
            if chunk.type_ != x11rb::NONE {
                type_ = chunk.type_;
            }
            if incr.push(&chunk.data)? {
                return Ok(Prop { type_, data: incr.data });
            }
        }
    }

    /// Reads and deletes our property (deleted with the last piece, as GetProperty does when
    /// nothing is left after it).
    fn read_property(&mut self) -> Result<Prop, Error> {
        let mut data = Vec::new();
        let mut offset = 0;
        loop {
            let r = self
                .conn
                .get_property(true, self.win, self.atoms.CLIPLET_SELECTION, AtomEnum::ANY, offset, READ_WORDS)?
                .reply()?;
            if data.len() + r.value.len() > MAX_BYTES {
                return Err(too_large());
            }
            offset += (r.value.len() / 4) as u32;
            data.extend_from_slice(&r.value);
            if r.bytes_after == 0 {
                return Ok(Prop { type_: r.type_, data });
            }
        }
    }

    /// Waits up to [`STEP_TIMEOUT`] for an event `pick` accepts. A clipboard change seen
    /// meanwhile is kept in `pending`; other events only matter to the transfer that is waiting
    /// for them, so they are dropped (including the PropertyNotify an owner causes when it
    /// writes its answer, which would otherwise be taken for an INCR chunk).
    fn wait_for<T>(&mut self, mut pick: impl FnMut(&Event) -> Option<T>) -> Result<T, Error> {
        let deadline = Instant::now() + STEP_TIMEOUT;
        loop {
            while let Some(ev) = self.conn.poll_for_event()? {
                if let Some(found) = pick(&ev) {
                    return Ok(found);
                }
                if let Event::XfixesSelectionNotify(e) = ev
                    && e.selection == self.atoms.CLIPBOARD
                {
                    self.pending = Some(e);
                }
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err("the clipboard owner didn't answer in time".into());
            }
            let mut fd = libc::pollfd {
                fd: self.conn.stream().as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let ms = left.as_millis().clamp(1, i32::MAX as u128) as i32;
            // SAFETY: `fd` is a valid pollfd for the duration of the call, and the count is 1.
            if unsafe { libc::poll(&mut fd, 1, ms) } < 0 {
                let e = io::Error::last_os_error();
                if e.kind() != io::ErrorKind::Interrupted {
                    return Err(e.into());
                }
            }
        }
    }
}

/// One clipboard selection, read lazily: [`capture::read`] asks only for the targets it uses.
struct X11Selection<'a> {
    x: &'a mut X11,
    time: Timestamp,
    targets: Vec<String>,
}

impl Selection for X11Selection<'_> {
    fn mime_types(&self) -> &[String] {
        &self.targets
    }

    fn receive(&mut self, mime: &str) -> Result<Box<dyn Read + '_>, Error> {
        let target = self.x.atom(mime)?;
        let prop = self.x.convert(target, self.time)?;
        Ok(Box::new(Cursor::new(prop.data)))
    }
}

/// The atoms in a `TARGETS` answer: 32-bit values in the connection's (native) byte order.
fn parse_atoms(data: &[u8]) -> Vec<Atom> {
    data.as_chunks::<4>()
        .0
        .iter()
        .map(|&c| u32::from_ne_bytes(c))
        .filter(|&a| a != x11rb::NONE)
        .collect()
}

/// The chunks of an INCR transfer.
struct Incr {
    data: Vec<u8>,
    max: usize,
}

impl Incr {
    fn new(max: usize) -> Self {
        Self { data: Vec::new(), max }
    }

    /// Adds a chunk. True once the empty chunk that ends the transfer arrives.
    fn push(&mut self, chunk: &[u8]) -> Result<bool, Error> {
        if chunk.is_empty() {
            return Ok(true);
        }
        if self.data.len() + chunk.len() > self.max {
            return Err(too_large());
        }
        self.data.extend_from_slice(chunk);
        Ok(false)
    }
}

fn too_large() -> Error {
    format!("the clipboard content is larger than {} MB, skipped", MAX_BYTES / (1024 * 1024)).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incr_collects_chunks_until_empty() {
        let mut incr = Incr::new(10);
        assert!(!incr.push(b"abc").unwrap());
        assert!(!incr.push(b"defg").unwrap());
        assert!(incr.push(b"").unwrap());
        assert_eq!(incr.data, b"abcdefg");
    }

    #[test]
    fn incr_refuses_too_much() {
        let mut incr = Incr::new(5);
        assert!(!incr.push(b"abc").unwrap());
        assert!(!incr.push(b"de").unwrap());
        assert!(incr.push(b"f").is_err());
    }

    #[test]
    fn targets_are_native_u32s() {
        let mut data = Vec::new();
        for atom in [31u32, 0, 400, 7] {
            data.extend_from_slice(&atom.to_ne_bytes());
        }
        data.push(9); // A stray trailing byte is ignored.
        assert_eq!(parse_atoms(&data), vec![31, 400, 7]);
    }
}
