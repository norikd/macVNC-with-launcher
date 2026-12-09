# About

macVNC is a simple VNC server for macOS, with a small app to configure and start it.

![The macVNC window](docs/launcher.png)

It is [based on the macOS server example from LibVNCServer](https://github.com/LibVNC/libvncserver/commits/6e5f96e3ea53bf85cec7d985b120daf1c91ce0d9/examples/mac.c?browsing_rename_history=true&new_path=examples/server/mac.c&original_branch=master)
which in turn is based on OSXvnc by Dan McGuirk which again is based on the original VNC
GPL dump by AT&T Cambridge.

This is a fork of [LibVNC/macVNC](https://github.com/LibVNC/macVNC). Its changes are on the
`launcher` branch and are listed [below](#changes-in-this-fork).

## Features

* Fully multi-threaded.
* Double-buffering for framebuffer updates.
* Mouse and keyboard input, including Command shortcuts such as Cmd-C and Cmd-V.
* Multi-monitor support.
* A settings window that starts and stops the server, with the password kept in the Keychain.
* Clipboard sharing in both directions.
* Privacy while a client is connected: black out the local screen, lock the local keyboard
  and mouse, and lock the Mac when the last client disconnects.
* Picture options for slow or fast networks: colour depth, compression and JPEG quality.
* Only changed screen areas are sent, so latency stays close to Apple's Screen Sharing.

# Building

You'll need LibVNCServer for building macVNC; the easiest way of installing this is via a package manager:
If using Homebrew, you can install via `brew install libvncserver`; if using MacPorts, use `sudo port
install LibVNCServer`.

macVNC uses CMake, thus after installing build dependencies it's:

    mkdir build
    cd build
    cmake ..
    cmake --build .
    cmake --install .

The build type defaults to Release. `cmake --install .` bundles the LibVNCServer libraries into
`macVNC.app` and signs it ad hoc. The window's footer shows the version and the git commit it was
built from, so put that line in bug reports.

macOS ties privacy permissions to an ad hoc signature's exact code, so after every rebuild the
permissions below have to be granted again. To keep them, sign with a certificate from your
keychain, even a self-signed one: `cmake -DMACVNC_CODESIGN_IDENTITY="<certificate name>" ..`.

# Running

## From the app

Open `macVNC.app`. Its window holds the port, the password (kept in your Keychain) and the
options; they are remembered between runs. **Start Server** starts the server and **Stop Server**
ends it. If the server stops by itself, the status line says why, and **Show Log** opens its
full output. Quitting the app leaves a running server alone.

The privacy permissions belong to macVNC: in 'System Settings'->'Privacy & Security', allow
macVNC under Screen Recording, under Accessibility unless you use View only, and under Input
Monitoring to lock the local keyboard. On macOS 27, Accessibility is called 'Device Control and
Data Access'. **Start Server** asks for any that are missing, which lists macVNC in System
Settings. If macVNC is listed and switched on but still refused, the entry is for an earlier
build: remove it with **−**, add the app again with **+**, and switch it on.

An app downloaded from the internet is unsigned, so the first time open it with right-click ->
**Open**. macOS may also ask whether to accept incoming network connections; allow them.

## From Terminal

The server itself is `macVNC.app/Contents/Helpers/macvnc-server`. As you might have Apple's
Remote Desktop Server already running (which occupies port 5900), you can run it via

    ./macVNC.app/Contents/Helpers/macvnc-server -rfbport 5901

In its default setup, macVNC does mouse and keyboard input. For this, it needs certain system permissions.
It tells you on first run if these are missing; you can set up permissions via 'System Settings'->'Privacy & Security'->'Accessibility'.
Note that if launched from Terminal, the entry shown will be 'Terminal', not 'macVNC'.
If another app opened that Terminal window, macOS 27 checks that app's permissions instead.

Note that setting a password is mandatory in case you want to access the server using MacOS's built-in Screen Sharing app.
You can do so via the `-passwd` commandline argument, or `-rfbauth <file>` to keep it off the command line.
Run `macvnc-server -h` for every option.

Viewers show the Mac's computer name, as set in 'System Settings'->'General'->'Sharing'; `-desktop <name>`
sets another. (`-h` still lists LibVNCServer's own default, "LibVNCServer".)

### Privacy

While a client is connected, `-blank` blacks out the local screen and `-lockinput` ignores the
local keyboard and mouse. Keystrokes to an app holding secure input, such as Terminal or a
password field, still get through. Both stay in force when a client changes the display
resolution.

`-lockondisconnect` locks the screen when the last client disconnects.

### Clipboard

The clipboard is shared both ways as text, as UTF-8 with clients that support the Extended
Clipboard extension and Latin-1 otherwise. Items a password manager marks as concealed or
transient are not sent to clients.

Apple's Screen Sharing app exchanges the clipboard only with a server that speaks Apple's own
protocol. `-ard` (**Apple Screen Sharing compatibility** in the app) makes the server do that:
it greets every viewer as an Apple server, translates for Screen Sharing, and serves any other
viewer as before. Screen Sharing needs a password in this mode. It shares text only, and the
picture uses the standard encodings (ZRLE or Zlib), not Apple's own. The protocol is described
in [docs/apple-screen-sharing.md](docs/apple-screen-sharing.md).

### Picture options

In VNC the client picks the encoding and colour format, so the picture options override only
what any client can still decode:

* `-colors thousands` or `-colors 256` reduces the colours the server captures. The client's
  pixel format is unchanged, but the picture compresses much smaller.
* `-compresslevel <0-9>` sets the Zlib and Tight compression level.
* `-jpegquality <0-9>` sets the Tight JPEG quality, for clients that already use JPEG.
* `-rawencoding` sends uncompressed Raw, which every client supports, for fast networks.

# Changes in this fork

Compared with [LibVNC/macVNC](https://github.com/LibVNC/macVNC):

* **App.** A settings window (port, Keychain password, options, version footer, server log) that
  starts the server and asks for the privacy permissions it needs. It stays out of the Dock and
  has a new icon.
* **Fixes.**
  * Captured frames are copied row by row, which fixes a crash and skewed pictures on displays
    whose row stride is wider than the picture.
  * Clients get an invisible cursor shape, so there is no second cursor beside the one in the
    picture.
  * Command shortcuts from clients work, since modifier keys are tracked and set on every
    event.
  * The bundle is re-signed after its libraries are bundled; arm64 refused to load it otherwise.
* **Privacy.** `-blank`, `-lockinput` and `-lockondisconnect`. Blanking, the input lock and the
  hidden cursor survive a display resolution change made from the client.
* **Speed.** Only the screen areas ScreenCaptureKit reports as changed are sent, and the capture
  queue is kept short, so frames are not stale. Builds are optimised by default.
* **Picture options.** `-colors`, `-compresslevel`, `-jpegquality` and `-rawencoding`, also as
  dropdowns in the app.
* **Clipboard** sharing in both directions.
* **Apple Screen Sharing compatibility.** `-ard` shares the clipboard with Apple's Screen Sharing app.

# License

As its predecessors, macVNC is licensed under the GPL version 2. See [COPYING](COPYING) for more information.
