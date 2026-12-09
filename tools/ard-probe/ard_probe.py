#!/usr/bin/env python3
"""Test server: pretends to be an Apple (RFB 003.889) server and logs what Screen Sharing sends.

Used to work out Apple Screen Sharing's clipboard protocol; see docs/apple-screen-sharing.md.
It accepts any password and never logs it, and listens on 127.0.0.1 only. The log records the
first 80 characters of any clipboard text the viewer sends.

Usage: python3 ard_probe.py <port> <vnc|ard> <logfile>
Then connect with: open vnc://127.0.0.1:<port>
"""
import os, socket, struct, sys, threading, time, zlib

PORT, AUTH, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3]
W, H = 640, 400
logf = open(LOG, "a", buffering=1)


def log(msg):
    line = f"{time.strftime('%H:%M:%S')} {msg}"
    print(line, flush=True)
    logf.write(line + "\n")


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise EOFError("viewer closed the connection")
        buf += chunk
    return buf


# RFC 3526 4096-bit MODP prime, as ard-rs's oracle uses with Screen Sharing.
DH_PRIME = int(
    "ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74020bbea63b139b22514a08798e3404dd"
    "ef9519b3cd3a431b302b0a6df25f14374fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed"
    "ee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf0598da48361c55d39a69163fa8fd24cf5f"
    "83655d23dca3ad961c62f356208552bb9ed529077096966d670c354e4abc9804f1746c08ca18217c32905e462e36ce3b"
    "e39e772c180e86039b2783a2ec07a28fb5c55df06f4c52c9de2bcbf6955817183995497cea956ae515d2261898fa0510"
    "15728e5a8aaac42dad33170d04507a33a85521abdf1cba64ecfb850458dbef0a8aea71575d060c7db3970f85a6e1e4c7"
    "abf5ae8cdb0933d71e8c94e04a25619dcee3d2261ad2ee6bf12ffa06d98a0864d87602733ec86a64521f2b18177b200c"
    "bbe117577a615d6c770988c0bad946e208e24fa074e5ab3143db5bfce0fd108e4b82d120a92108011a723c12a787e6d7"
    "88719a10bdba5b2699c327186af4e23c1a946834b6150bda2583e9ca2ad44ce8dbbbc2db04de8ef92e8efc141fbecaa6"
    "287c59474e6bc05d99b2964fa090c3a2233ba186515be7ed1f612970cee2d7afb81bdd762170481cd0069127d5b05aa9"
    "93b4ea988d8fddc186ffb7dc90a6c08f4df435c934063199ffffffffffffffff", 16)


def command_bits(*cmds):
    bits = bytearray(16)
    for c in cmds:
        bits[c // 8] |= 0x80 >> (c % 8)
    return bytes(bits)


# Standard messages plus the three clipboard commands; not 0x12 (session encryption).
SUPPORTED = command_bits(0, 2, 3, 4, 5, 6, 0x0b, 0x15, 0x1f)


def pasteboard(text, promise=False):
    """One UTF-8 text type with the properties Screen Sharing itself sends; no data for a promise."""
    name, data = b"public.utf8-plain-text", b"" if promise else text.encode()
    props = [(b"com.apple.ostype", b"utf8"), (b"com.apple.nspboard-type", b"NSStringPboardType"),
             (b"public.mime-type", b"text/plain;charset=utf-8")]
    out = struct.pack(">II", 1, len(name)) + name + struct.pack(">II", 0, len(props))
    for k, v in props:
        out += struct.pack(">I", len(k)) + k + struct.pack(">I", len(v)) + v
    return out + struct.pack(">I", len(data)) + data


def parse_pasteboard(blob):
    out, off = [], 4
    if len(blob) < 4:
        return out
    (count,) = struct.unpack_from(">I", blob, 0)
    for _ in range(count):
        (nl,) = struct.unpack_from(">I", blob, off); off += 4
        name = blob[off:off + nl].decode(errors="replace"); off += nl
        flags, nprops = struct.unpack_from(">II", blob, off); off += 8
        props = []
        for _ in range(nprops):
            (kl,) = struct.unpack_from(">I", blob, off); off += 4
            key = blob[off:off + kl]; off += kl
            (vl,) = struct.unpack_from(">I", blob, off); off += 4
            props.append((key, blob[off:off + vl])); off += vl
        (dl,) = struct.unpack_from(">I", blob, off); off += 4
        data = blob[off:off + dl]; off += dl
        out.append((name, flags, props, data))
    return out


class Session:
    def __init__(self, s):
        self.s, self.lock, self.bpp, self.frames, self.session_id = s, threading.Lock(), 32, 0, 1
        self.reply_format = 0

    def send(self, data):
        with self.lock:
            self.s.sendall(data)

    def handshake(self):
        s = self.s
        s.sendall(b"RFB 003.889\n")
        log(f"viewer version: {recv_exact(s, 12)!r}")
        types = [30] if AUTH == "ard" else [2]
        s.sendall(bytes([len(types)] + types))
        # The native viewer may not send the selection byte for VNC authentication.
        s.settimeout(2)
        try:
            choice = recv_exact(s, 1)[0]
            log(f"offered security types {types}, viewer chose {choice}")
        except socket.timeout:
            choice = types[0]
            log(f"offered security types {types}, viewer sent no choice in 2 s; assuming {choice}")
        s.settimeout(None)
        if choice == 2:
            s.sendall(os.urandom(16))
            recv_exact(s, 16)  # DES response, not inspected or logged
        elif choice == 30:
            priv = int.from_bytes(os.urandom(32), "big")
            pub = pow(5, priv, DH_PRIME)
            s.sendall(struct.pack(">HH", 5, 512) + DH_PRIME.to_bytes(512, "big") + pub.to_bytes(512, "big"))
            recv_exact(s, 128 + 512)  # encrypted credentials + viewer public key, not inspected or logged
        else:
            raise RuntimeError(f"unexpected security type {choice}")
        s.sendall(struct.pack(">I", 0))
        log("security result OK sent (any password accepted)")
        log(f"ClientInit flags: {recv_exact(s, 1)[0]:#04x}")
        pf = struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
        name = b"ARD probe"
        payload = b"\0\0" + struct.pack(">I", 0) + SUPPORTED + name
        s.sendall(struct.pack(">HH", W, H) + pf + struct.pack(">I", len(payload)) + payload)
        log(f"extended ServerInit sent, commands {SUPPORTED.hex()}")

    def frame(self, why):
        bpp = self.bpp // 8
        rect = struct.pack(">HHHHi", 0, 0, W, H, 0) + bytes([0x60]) * (W * H * bpp)
        self.send(struct.pack(">BxH", 0, 1) + rect)
        self.frames += 1
        if self.frames <= 3:
            log(f"sent full gray frame ({why})")

    def state_change(self, status, why):
        self.send(struct.pack(">BxHHH", 0x14, 4, 0, status))
        log(f"sent StateChange status={status} ({why})")

    def send_clipboard(self, text, promise=False):
        blob = pasteboard(text, promise)
        # A new zlib stream per message, flushed but not finished.
        deflater = zlib.compressobj()
        comp = deflater.compress(blob) + deflater.flush(zlib.Z_SYNC_FLUSH)
        # Byte 2 is the promise flag (1 = types only, 0 = full data), as Screen Sharing's RFBSendClipboard writes it.
        self.send(struct.pack(">BBBBIII", 0x1f, 0, 1 if promise else 0, 0, self.session_id, len(blob), len(comp)) + comp)
        log(f"sent clipboard 0x1f {'promise (types only)' if promise else repr(text)} format={self.reply_format} session {self.session_id}")

    def loop(self):
        s = self.s
        clipboard_on = False
        while True:
            t = recv_exact(s, 1)[0]
            if t == 0:
                body = recv_exact(s, 19)
                self.bpp = body[3]
                log(f"0x00 SetPixelFormat bpp={self.bpp} depth={body[4]}")
            elif t == 2:
                (n,) = struct.unpack(">xH", recv_exact(s, 3))
                encs = list(struct.unpack(f">{n}i", recv_exact(s, 4 * n)))
                log(f"0x02 SetEncodings {encs}")
                if self.frames == 0:
                    self.frame("after SetEncodings")
            elif t == 3:
                inc, x, y, w, h = struct.unpack(">BHHHH", recv_exact(s, 9))
                if not inc:
                    self.frame("non-incremental request")
            elif t == 4:
                down, key = struct.unpack(">BxxI", recv_exact(s, 7))
                log(f"0x04 KeyEvent down={down} keysym={key:#x}")
            elif t == 5:
                recv_exact(s, 5)
            elif t == 6:
                (n,) = struct.unpack(">xxxI", recv_exact(s, 7))
                log(f"0x06 ClientCutText {recv_exact(s, n)!r}")
            elif t == 0x09:
                body = recv_exact(s, 15)
                log(f"0x09 AutoFBUpdate {body.hex()}")
                self.frame("AutoFBUpdate")
            elif t == 0x0a:
                log(f"0x0a SetMode {recv_exact(s, 3).hex()}")
            elif t == 0x0b:
                hdr = recv_exact(s, 7)
                log(f"     0x0b header bytes {hdr.hex()}")
                fmt, sid = struct.unpack(">BxxI", hdr)
                log(f"0x0b ClipboardRequest format={fmt} session={sid}")
                self.reply_format, self.session_id = fmt, sid
                # Format 1 is "request pasteboard promises" in Screen Sharing's log: answer with types only.
                self.send_clipboard("Hello from the ARD probe", promise=(fmt == 1))
            elif t == 0x0d:
                log(f"0x0d SetDisplay {recv_exact(s, 7).hex()}")
            elif t == 0x15:
                (cmd,) = struct.unpack(">xHxxxx", recv_exact(s, 7))
                log(f"0x15 AutoPasteboard cmd={cmd}")
                if cmd and not clipboard_on:
                    clipboard_on = True
                    threading.Timer(2, self.state_change, (2, "server clipboard changed")).start()
                    threading.Timer(8, self.state_change, (3, "ask for the viewer's clipboard")).start()
            elif t == 0x1f:
                hdr = recv_exact(s, 15)
                log(f"     0x1f header bytes {hdr.hex()}")
                fmt, sid, raw, comp = struct.unpack(">BxxIII", hdr)
                data = recv_exact(s, comp)
                log(f"     compressed bytes start {data[:4].hex()}")
                blob = zlib.decompressobj().decompress(data)
                log(f"0x1f viewer clipboard format={fmt} session={sid} size={raw}")
                total = 0
                for name, flags, props, data in parse_pasteboard(blob):
                    total += len(data)
                    shown = data[:80].decode(errors="replace") if "utf8" in name else f"{len(data)} bytes"
                    log(f"     type {name} flags={flags} data: {shown!r}")
                    for key, val in props:
                        log(f"         prop {key[:60]!r} = {val[:60]!r}{' ...' if len(val) > 60 else ''}")
                if total == 0 and raw > 0:
                    self.state_change(3, "viewer announced types without data")
            elif t == 0x21:
                log(f"0x21 ViewerInfo {recv_exact(s, 65).hex()}")
            else:
                s.settimeout(0.3)
                try:
                    extra = s.recv(256)
                except socket.timeout:
                    extra = b""
                s.settimeout(None)
                log(f"UNKNOWN type {t:#04x}, next bytes {extra.hex()} (framing may be lost from here)")


srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", PORT))
srv.listen(8)
log(f"listening on 127.0.0.1:{PORT}, auth={AUTH}")


def serve(conn, addr):
    log(f"--- connection from {addr}")
    sess = Session(conn)
    try:
        sess.handshake()
        sess.loop()
    except Exception as e:
        log(f"--- connection {addr[1]} ended: {e}")
    finally:
        conn.close()


while True:
    conn, addr = srv.accept()
    threading.Thread(target=serve, args=(conn, addr), daemon=True).start()
