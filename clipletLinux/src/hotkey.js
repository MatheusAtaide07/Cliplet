// Global shortcuts as Qt key codes, the format of KDE's shortcut service (src-tauri/src/hotkey.rs):
// a key code (the character for letters, digits and symbols) plus one bit per modifier.

const MODIFIERS = [
  { bit: 0x10000000, prop: "metaKey", label: "Meta" },
  { bit: 0x04000000, prop: "ctrlKey", label: "Ctrl" },
  { bit: 0x08000000, prop: "altKey", label: "Alt" },
  { bit: 0x02000000, prop: "shiftKey", label: "Shift" },
];
const SHIFT = 0x02000000;
const MODIFIER_MASK = 0x1e000000;

// By KeyboardEvent.key.
const NAMED = {
  " ": [0x20, "Space"],
  Insert: [0x01000006, "Insert"],
  Pause: [0x01000008, "Pause"],
  PrintScreen: [0x01000009, "Print"],
  Home: [0x01000010, "Home"],
  End: [0x01000011, "End"],
  ArrowLeft: [0x01000012, "Left"],
  ArrowUp: [0x01000013, "Up"],
  ArrowRight: [0x01000014, "Right"],
  ArrowDown: [0x01000015, "Down"],
  PageUp: [0x01000016, "PageUp"],
  PageDown: [0x01000017, "PageDown"],
};
const F1 = 0x01000030;

/** The key's Qt code, and whether Shift still counts as a modifier with it. */
function keyCode(e) {
  if (NAMED[e.key]) return { code: NAMED[e.key][0], shift: true };
  const f = /^F([1-9]|1[0-2])$/.exec(e.key);
  if (f) return { code: F1 + Number(f[1]) - 1, shift: true };
  // Not "Dead" or other named keys, nor control characters.
  if (e.key.length !== 1 || e.key < "!" || e.key === "\x7f") return null;
  const upper = e.key.toUpperCase();
  const isLetter = upper !== e.key.toLowerCase();
  // KWin matches the symbol typed, with Shift used up by it: Ctrl+Shift+0 only fires as Ctrl+).
  return { code: (isLetter ? upper : e.key).charCodeAt(0), shift: isLetter };
}

/** `{ key }` for a usable shortcut, `{ problem }` for one that isn't, `{}` while only modifiers are down. */
export function hotkeyFromEvent(e) {
  if (["Shift", "Control", "Alt", "AltGraph", "Meta", "OS", "Super", "Hyper"].includes(e.key)) return {};
  const found = keyCode(e);
  if (!found) return { problem: "This key can't be used. Try a letter, a digit or a function key." };
  const { code, shift } = found;
  const mods = MODIFIERS.reduce(
    (bits, m) => (e[m.prop] && (shift || m.bit !== SHIFT) ? bits | m.bit : bits),
    0,
  );
  // Shift alone still types, so it would take the key away from every other app.
  if (!(mods & ~SHIFT) && !(code >= F1 && code < F1 + 12)) {
    return { problem: "Add Meta, Ctrl or Alt to the shortcut." };
  }
  return { key: mods | code };
}

/** "Meta+Shift+V". */
export function hotkeyLabel(key) {
  const code = key & ~MODIFIER_MASK;
  const named = Object.values(NAMED).find(([c]) => c === code);
  let name;
  if (named) name = named[1];
  else if (code >= F1 && code < F1 + 35) name = `F${code - F1 + 1}`;
  else if (code > 0x20 && code < 0x10000) name = String.fromCharCode(code);
  else name = "another key"; // set in System Settings
  return [...MODIFIERS.filter((m) => key & m.bit).map((m) => m.label), name].join("+");
}
