"""Virtual absolute pointer + keyboard over /dev/uinput, driven by lines on a FIFO.
Commands: click X Y | move X Y | key NAME | combo MOD NAME | type TEXT | wheel N | quit"""
import fcntl, os, struct, sys, time
W, H = 1920, 1080
UI_SET_EVBIT, UI_SET_KEYBIT, UI_SET_ABSBIT, UI_SET_RELBIT = 0x40045564, 0x40045565, 0x40045567, 0x40045566
UI_DEV_SETUP, UI_ABS_SETUP, UI_DEV_CREATE, UI_DEV_DESTROY = 0x405C5503, 0x401C5504, 0x5501, 0x5502
EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
BTN_LEFT, REL_WHEEL = 0x110, 8
KEYS = {"esc":1,"backspace":14,"tab":15,"enter":28,"ctrl":29,"shift":42,"space":57,"slash":53,
        "up":103,"down":108,"left":105,"right":106,"delete":111,"minus":12}
for i, c in enumerate("1234567890"): KEYS[c] = 2 + i
for row, start in (("qwertyuiop", 16), ("asdfghjkl", 30), ("zxcvbnm", 44)):
    for i, c in enumerate(row): KEYS[c] = start + i
fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
for ev in (EV_KEY, EV_ABS, EV_REL, EV_SYN): fcntl.ioctl(fd, UI_SET_EVBIT, ev)
fcntl.ioctl(fd, UI_SET_KEYBIT, BTN_LEFT)
fcntl.ioctl(fd, UI_SET_RELBIT, REL_WHEEL)
for code in set(KEYS.values()): fcntl.ioctl(fd, UI_SET_KEYBIT, code)
for axis, mx in ((0, W - 1), (1, H - 1)):
    fcntl.ioctl(fd, UI_SET_ABSBIT, axis)
    fcntl.ioctl(fd, UI_ABS_SETUP, struct.pack("HHiiiiii", axis, 0, 0, 0, mx, 0, 0, 0))
fcntl.ioctl(fd, UI_DEV_SETUP, struct.pack("HHHH80sI", 3, 0x1234, 0x5678, 1, b"verify-virtual-input", 0))
fcntl.ioctl(fd, UI_DEV_CREATE)
time.sleep(1.0)
def emit(t, c, v): os.write(fd, struct.pack("llHHi", 0, 0, t, c, v))
def syn(): emit(EV_SYN, 0, 0); time.sleep(0.02)
def move(x, y): emit(EV_ABS, 0, x); emit(EV_ABS, 1, y); syn()
def press(code, down): emit(EV_KEY, code, 1 if down else 0); syn()
def tap(code): press(code, True); time.sleep(0.03); press(code, False)
fifo = sys.argv[1]
while True:
    with open(fifo) as f:
        for line in f:
            p = line.rstrip("\n").split(" ", 2)
            cmd = p[0]
            if cmd == "quit":
                fcntl.ioctl(fd, UI_DEV_DESTROY); sys.exit(0)
            if cmd in ("move", "click"):
                move(int(p[1]), int(p[2])); time.sleep(0.15)
                if cmd == "click": tap(BTN_LEFT)
            elif cmd == "key": tap(KEYS[p[1]])
            elif cmd == "combo":
                press(KEYS[p[1]], True); tap(KEYS[p[2]]); press(KEYS[p[1]], False)
            elif cmd == "type":
                for ch in " ".join(p[1:]):
                    if ch.isupper(): press(KEYS["shift"], True); tap(KEYS[ch.lower()]); press(KEYS["shift"], False)
                    else: tap(KEYS[" " if False else ("space" if ch == " " else ch)])
                    time.sleep(0.01)
            elif cmd == "wheel":
                emit(EV_REL, REL_WHEEL, int(p[1])); syn()
            print("ok", line.strip()[:40], flush=True)
