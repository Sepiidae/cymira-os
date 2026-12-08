#!/usr/bin/env python3
"""Minimal VNC (RFB 3.8) client for checking the Cymira desktop (#8).

Usage: tests/vnc.py [PORT] [OUT.png]
Connects to 127.0.0.1:PORT (default $CYMIRA_VNC_PORT or 5910), prints the
screen size and how many distinct colours it shows, and saves a PNG.
Standard library only; supports just what QEMU's VNC server needs here
(security type None, raw encoding).
"""
import os, socket, struct, sys, time, zlib


def _recv(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise EOFError("VNC server closed the connection")
        buf += chunk
    return buf


def _handshake(s):
    ver = _recv(s, 12)
    if not ver.startswith(b"RFB "):
        raise ValueError(f"not a VNC server: {ver!r}")
    s.sendall(b"RFB 003.008\n")
    types = _recv(s, _recv(s, 1)[0])
    if 1 not in types:
        raise ValueError(f"server wants authentication (security types {list(types)})")
    s.sendall(b"\x01")
    if struct.unpack(">I", _recv(s, 4))[0] != 0:
        raise ValueError("VNC security handshake failed")
    s.sendall(b"\x01")                     # ClientInit: shared session
    w, h = struct.unpack(">HH", _recv(s, 4))
    _recv(s, 16)                           # server pixel format (we set our own)
    name = _recv(s, struct.unpack(">I", _recv(s, 4))[0]).decode(errors="replace")
    return w, h, name


def info(port, timeout=10):
    """(width, height, desktop name) of the VNC server on localhost:port."""
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
        s.settimeout(timeout)
        return _handshake(s)


def capture(port, timeout=20):
    """(width, height, rgb bytes) of one full frame."""
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
        s.settimeout(timeout)
        w, h, _ = _handshake(s)
        # 32 bpp true colour, little-endian, red<<16 green<<8 blue: B G R X in memory.
        s.sendall(b"\x00\x00\x00\x00" + struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0))
        s.sendall(struct.pack(">BxHi", 2, 1, 0))            # SetEncodings: raw only
        s.sendall(struct.pack(">BBHHHH", 3, 0, 0, 0, w, h))  # full, non-incremental update
        fb = bytearray(w * h * 4)
        covered = 0
        while covered < w * h:
            mtype = _recv(s, 1)[0]
            if mtype == 0:                                   # FramebufferUpdate
                _recv(s, 1)
                for _ in range(struct.unpack(">H", _recv(s, 2))[0]):
                    x, y, rw, rh, enc = struct.unpack(">HHHHi", _recv(s, 12))
                    if enc != 0:
                        raise ValueError(f"unexpected encoding {enc}")
                    data = _recv(s, rw * rh * 4)
                    for row in range(rh):
                        off = ((y + row) * w + x) * 4
                        fb[off:off + rw * 4] = data[row * rw * 4:(row + 1) * rw * 4]
                    covered += rw * rh
            elif mtype == 1:                                 # SetColourMapEntries
                _, n = struct.unpack(">xHH", _recv(s, 5))
                _recv(s, n * 6)
            elif mtype == 2:                                 # Bell
                pass
            elif mtype == 3:                                 # ServerCutText
                _recv(s, 3)
                _recv(s, struct.unpack(">I", _recv(s, 4))[0])
            else:
                raise ValueError(f"unexpected server message {mtype}")
        rgb = bytearray(w * h * 3)
        rgb[0::3], rgb[1::3], rgb[2::3] = fb[2::4], fb[1::4], fb[0::4]
        return w, h, bytes(rgb)


def send_input(port, events, timeout=10):
    """Send ("move", x, y), ("click", x, y), ("key", keysym), ("down"|"up", keysym)."""
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
        s.settimeout(timeout)
        _handshake(s)
        # Like every real viewer, announce encodings first: QEMU only picks
        # absolute pointer mode (the tablet) then. Without it, it sends
        # relative motion, which a tablet ignores.
        s.sendall(struct.pack(">BxHi", 2, 1, 0))
        for ev in events:
            if ev[0] == "move":
                s.sendall(struct.pack(">BBHH", 5, 0, ev[1], ev[2]))
            elif ev[0] == "click":
                s.sendall(struct.pack(">BBHH", 5, 1, ev[1], ev[2]) + struct.pack(">BBHH", 5, 0, ev[1], ev[2]))
            elif ev[0] in ("down", "up"):
                s.sendall(struct.pack(">BBxxI", 4, ev[0] == "down", ev[1]))
            elif ev[0] == "key":
                s.sendall(struct.pack(">BBxxI", 4, 1, ev[1]) + struct.pack(">BBxxI", 4, 0, ev[1]))
        time.sleep(0.5)                     # let QEMU consume them before we hang up


def colours(rgb):
    """Number of distinct colours (a blank or solid screen has very few)."""
    return len({rgb[i:i + 3] for i in range(0, len(rgb), 3)})


def write_png(path, w, h, rgb):
    raw = b"".join(b"\x00" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("CYMIRA_VNC_PORT", 5910))
    out = sys.argv[2] if len(sys.argv) > 2 else "desktop.png"
    w, h, rgb = capture(port)
    write_png(out, w, h, rgb)
    print(f"{w}x{h}, {colours(rgb)} colours -> {out}")
