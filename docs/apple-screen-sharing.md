# Apple Screen Sharing compatibility: findings

Measured on 2026-12-09 on macOS 27.2.1, with Apple's Screen Sharing app connecting to a test
server ([tools/ard-probe/ard_probe.py](../tools/ard-probe/ard_probe.py)). The clipboard was
exchanged in both directions with plain VNC password authentication. Nothing here is
implemented in macVNC yet.

Apple's Screen Sharing only shares the clipboard with servers that speak Apple's extension of
RFB. Against a standard server it falls back to plain RFB and does not share the clipboard.

Sources besides the test runs: Screen Sharing's own log (`/usr/bin/log show --predicate
'process == "Screen Sharing"'`), its `RFBSendClipboard` disassembly
(`dyld_info -disassemble /System/Library/PrivateFrameworks/ScreenSharing.framework/Versions/A/ScreenSharing`),
and two reverse-engineered projects, [noVNC-ARD](https://github.com/peetinc/noVNC-ARD) and
[ard-rs](https://github.com/weidix/ard-rs).

All integers are big-endian.

## Handshake

1. The server sends `RFB 003.889\n`; Screen Sharing answers with the same.
2. The server offers security type 2 (VNC password) only. Screen Sharing asks the user for a
   password, but does **not** send the one-byte security type selection: it waits for the
   16-byte challenge at once. (Its automatic reconnects after a failure did send it, then
   continued as a non-Apple client, so a server has to accept both.)
3. Challenge, response and SecurityResult are standard.
4. ClientInit is `0xc1` (shared + Apple flags).
5. ServerInit is standard up to the name, whose payload starts with a 22-byte Apple block:
   two zero bytes, a u32 of server flags (0), and a 16-byte bit list of the commands the
   server supports (command `n` is bit `0x80 >> (n % 8)` of byte `n / 8`). Then the name.
   The test server listed `0, 2, 3, 4, 5, 6, 0x0b, 0x15, 0x1f`: bytes `be 10 04 01`, then zeros.
   Leaving out `0x21` stops the 66-byte ViewerInfo message; leaving out `0x12` keeps session
   encryption off.

Screen Sharing then sends, whatever the list says:

| Type | Size | Meaning |
|---|---|---|
| `0x0a` | 4 | control mode: type, two pad bytes, mode (1 = control) |
| `0x02` | | SetEncodings: Apple encodings 1011, 1002, 1100-1110 plus Zlib, ZRLE and pseudo-encodings; not Raw, though Raw rectangles are shown |
| `0x00` | 20 | SetPixelFormat, 32 bpp |
| `0x15` | 8 | clipboard sync: type, pad, u16 (1 on, 2 off: Edit > Use Shared Clipboard), four pad bytes |
| `0x09` | 16 | automatic screen updates: type, pad, u16 on, u32 interval, x, y, w, h |

`0x09` and `0x0a` clash with message numbers LibVNCServer handles itself (`rfbSetServerInput`
9, 4 bytes; `rfbSetSW` 10, 6 bytes), so LibVNCServer misreads them and loses the stream.

## Clipboard

### Messages

`0x1f` clipboard data, the same 16-byte header in both directions, followed by the zlib data:

| Bytes | Field |
|---|---|
| 0 | type `0x1f` |
| 1 | 0 |
| 2 | 1 = types only (promises), 0 = full data |
| 3 | 0 |
| 4-7 | session ID |
| 8-11 | unpacked size |
| 12-15 | packed size |

Each message is its own zlib stream, flushed (`Z_SYNC_FLUSH`) but not finished. A one-shot
decompressor reports it as truncated, and a stream kept across messages fails on the second.

`0x14` state change, server to viewer: type, pad, u16 size (4), u16 flags (0), u16 status.
Status 2 = the server's clipboard changed; status 3 = the server needs the viewer's data.

`0x0b` clipboard request, viewer to server: type, u8 format, two pad bytes, u32 session ID.
Format 1 asks for the types (promises), format 0 for the data.

### Viewer to server (copy on the viewer's Mac)

1. When its clipboard changes, Screen Sharing sends `0x1f` with byte 2 = 1: the types and
   their properties, no data.
2. The server sends `0x14` status 3.
3. Screen Sharing sends `0x1f` with byte 2 = 0 and the data of every type (for text:
   `public.utf8-plain-text`, `public.utf16-plain-text`, `com.apple.traditional-mac-plain-text`,
   sometimes `public.rtf` and `public.html`).

A `0x14` status 3 sent before any announcement is ignored, and Screen Sharing announces only
a change made after it connected.

### Server to viewer (copy on the server's Mac)

1. The server sends `0x14` status 2.
2. Screen Sharing sends `0x0b` format 1 with a session ID it generates.
3. The server answers `0x1f` with byte 2 = 1, that session ID, and the types without data.
   Screen Sharing places promises on the viewer's clipboard.
4. Screen Sharing sends `0x0b` format 0, session 0.
5. The server answers `0x1f` with byte 2 = 0, session 0, and the data.

Full data sent in step 3 is dropped: Screen Sharing logs "full pasteboard" and "pasteboard
data received, no helper running", because only a promise starts the helper that writes the
viewer's clipboard. A session ID that does not match the request aborts the transfer.

### Clipboard contents (after unpacking)

```
u32 type count
per type:
  u32 name length, name (a UTI such as public.utf8-plain-text)
  u32 flags (0)
  u32 property count
  per property: u32 key length, key, u32 value length, value
  u32 data length, data (0 for a promise)
```

Text needs one type, `public.utf8-plain-text`, with Screen Sharing's own properties:
`com.apple.ostype` = `utf8`, `com.apple.nspboard-type` = `NSStringPboardType`,
`public.mime-type` = `text/plain;charset=utf-8`.

## What macVNC would need

- A patched LibVNCServer built with macVNC: tolerate the missing security type selection for
  an `003.889` client, write the Apple block into ServerInit (LibVNCServer copies the name as a
  C string, which ends at the block's first zero byte), and hand `0x09`, `0x0a`, `0x0b`,
  `0x15` and `0x1f` to macVNC before its UltraVNC handlers see them. The server must announce
  `003.889` only in this mode.
- The clipboard flow above, connected to the clipboard code already in `src/mac.m`.
- A launcher option, such as "Apple Screen Sharing compatibility", adding `-ard`.

Not tested: Apple's own login (type 30, Diffie-Hellman with the Mac account password; the test
server's `ard` mode sends the challenge but was never run against Screen Sharing), other
viewers' behaviour when the server announces `003.889`, and non-text clipboard types.
