/*
  Apple Screen Sharing compatibility (-ard).

  Apple's Screen Sharing app shares the clipboard only with a server that speaks Apple's
  extension of RFB (protocol version 003.889). libvncserver does not: it cannot announce
  003.889, cannot add Apple's block to ServerInit, and reads two message numbers Screen Sharing
  always sends (0x09, 0x0a) as UltraVNC messages of other sizes. So in this mode macVNC owns the
  listening port and puts a translator between Screen Sharing and an unchanged libvncserver,
  which still checks the password and does everything else. The protocol, and how it was worked
  out, is in docs/apple-screen-sharing.md.

  Every connection is greeted with 003.889. A viewer that answers with another version is handed
  to libvncserver as it is, so other viewers work as before.

  Not ARC: this file is built with the server, which manages memory by hand.
*/

#import "ard.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <zlib.h>

#define ARD_VERSION "RFB 003.889\n"
#define ARD_MAX_CLIPBOARD (16 * 1024 * 1024)
#define ARD_MAX_NAME 4096
#define ARD_TEXT_TYPE "public.utf8-plain-text"

/* Message numbers. Viewer to server: */
#define ARD_AUTO_FB_UPDATE 0x09
#define ARD_SET_MODE 0x0a
#define ARD_CLIPBOARD_REQUEST 0x0b
#define ARD_AUTO_PASTEBOARD 0x15
#define ARD_CLIPBOARD 0x1f /* both directions */
#define ARD_VIEWER_INFO 0x21
/* Server to viewer: */
#define ARD_STATE_CHANGE 0x14
#define ARD_PASTEBOARD_CHANGED 2
#define ARD_PASTEBOARD_DATA_NEEDED 3

typedef struct ArdSession {
    int viewer;                        /* Screen Sharing */
    int server;                        /* our end of the socket pair to libvncserver */
    pthread_mutex_t viewerLock;        /* one whole message at a time to the viewer */
    pthread_mutex_t serverLock;        /* one whole message at a time to libvncserver */
    volatile int clipboardOn;
    int askedForData;                  /* sent "data needed" for the viewer's last promise */
    volatile int autoUpdate;
    volatile int width, height;
    volatile int bytesPerPixel;
    struct ArdSession *next;
} ArdSession;

static rfbScreenInfoPtr ardScreen;
static ArdSession *sessions;
static pthread_mutex_t sessionsLock = PTHREAD_MUTEX_INITIALIZER;

#pragma mark - Socket helpers

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static void wr16(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = v; }
static void wr32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }

static int readExact(int fd, void *buf, size_t len)
{
    uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n > 0) {
            p += n;
            len -= n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return 0;
        }
    }
    return 1;
}

static int writeExact(int fd, const void *buf, size_t len)
{
    const uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n > 0) {
            p += n;
            len -= n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return 0;
        }
    }
    return 1;
}

/* Copy len bytes from one socket to the other; to == -1 discards them. */
static int copyBytes(int from, int to, uint64_t len)
{
    uint8_t buf[65536];
    while (len > 0) {
        size_t chunk = len < sizeof(buf) ? (size_t)len : sizeof(buf);
        if (!readExact(from, buf, chunk) || (to >= 0 && !writeExact(to, buf, chunk)))
            return 0;
        len -= chunk;
    }
    return 1;
}

static void noSigPipe(int fd)
{
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
}

static int sendToViewer(ArdSession *s, const void *buf, size_t len)
{
    pthread_mutex_lock(&s->viewerLock);
    int ok = writeExact(s->viewer, buf, len);
    pthread_mutex_unlock(&s->viewerLock);
    return ok;
}

static int sendToServer(ArdSession *s, const void *buf, size_t len)
{
    pthread_mutex_lock(&s->serverLock);
    int ok = writeExact(s->server, buf, len);
    pthread_mutex_unlock(&s->serverLock);
    return ok;
}

/* An update request for the whole screen, standing in for Apple's automatic updates. */
static int requestUpdate(ArdSession *s, int incremental)
{
    uint8_t msg[10] = {rfbFramebufferUpdateRequest, incremental ? 1 : 0};
    wr16(msg + 6, s->width);
    wr16(msg + 8, s->height);
    return sendToServer(s, msg, sizeof(msg));
}

#pragma mark - Clipboard

static int sendStateChange(ArdSession *s, uint16_t status)
{
    uint8_t msg[8] = {ARD_STATE_CHANGE, 0};
    wr16(msg + 2, 4);
    wr16(msg + 6, status);
    return sendToViewer(s, msg, sizeof(msg));
}

static void appendField(NSMutableData *out, const void *bytes, uint32_t len)
{
    uint8_t n[4];
    wr32(n, len);
    [out appendBytes:n length:4];
    [out appendBytes:bytes length:len];
}

/*
  Apple's clipboard container: a type count, then per type its name, flags, properties and data.
  One text type with the properties Screen Sharing itself sends; no data for a promise.
*/
static NSData *buildPasteboard(NSString *text, int promise)
{
    static const char *props[][2] = {
        {"com.apple.ostype", "utf8"},
        {"com.apple.nspboard-type", "NSStringPboardType"},
        {"public.mime-type", "text/plain;charset=utf-8"},
    };
    NSMutableData *out = [NSMutableData data];
    uint8_t n[4];
    wr32(n, text ? 1 : 0);
    [out appendBytes:n length:4];
    if (!text)
        return out;
    appendField(out, ARD_TEXT_TYPE, (uint32_t)strlen(ARD_TEXT_TYPE));
    wr32(n, 0); /* flags */
    [out appendBytes:n length:4];
    wr32(n, sizeof(props) / sizeof(props[0]));
    [out appendBytes:n length:4];
    for (size_t i = 0; i < sizeof(props) / sizeof(props[0]); i++) {
        appendField(out, props[i][0], (uint32_t)strlen(props[i][0]));
        appendField(out, props[i][1], (uint32_t)strlen(props[i][1]));
    }
    NSData *utf8 = promise ? nil : [text dataUsingEncoding:NSUTF8StringEncoding];
    appendField(out, utf8.bytes, (uint32_t)utf8.length);
    return out;
}

/* The text in Apple's clipboard container, or nil. */
static NSString *parsePasteboard(const uint8_t *p, size_t len)
{
    size_t off = 0;
#define NEED(k) do { if (len - off < (size_t)(k)) return nil; } while (0)
    NEED(4);
    uint32_t count = rd32(p);
    off = 4;
    for (uint32_t t = 0; t < count; t++) {
        NEED(4);
        uint32_t nameLen = rd32(p + off);
        off += 4;
        NEED(nameLen);
        const uint8_t *name = p + off;
        off += nameLen;
        NEED(8);
        uint32_t props = rd32(p + off + 4);
        off += 8;
        for (uint32_t i = 0; i < props * 2; i++) {
            NEED(4);
            uint32_t l = rd32(p + off);
            off += 4;
            NEED(l);
            off += l;
        }
        NEED(4);
        uint32_t dataLen = rd32(p + off);
        off += 4;
        NEED(dataLen);
        if (nameLen == strlen(ARD_TEXT_TYPE) && memcmp(name, ARD_TEXT_TYPE, nameLen) == 0)
            return [[[NSString alloc] initWithBytes:p + off length:dataLen encoding:NSUTF8StringEncoding] autorelease];
        off += dataLen;
    }
#undef NEED
    return nil;
}

/* Each clipboard message is its own zlib stream, flushed but not finished. */
static NSData *deflateMessage(NSData *in)
{
    z_stream z;
    memset(&z, 0, sizeof(z));
    if (deflateInit(&z, Z_DEFAULT_COMPRESSION) != Z_OK)
        return nil;
    uLong bound = deflateBound(&z, in.length) + 64;
    NSMutableData *out = [NSMutableData dataWithLength:bound];
    z.next_in = (Bytef *)in.bytes;
    z.avail_in = (uInt)in.length;
    z.next_out = out.mutableBytes;
    z.avail_out = (uInt)bound;
    int r = deflate(&z, Z_SYNC_FLUSH);
    out.length = z.total_out;
    deflateEnd(&z);
    return r == Z_OK && z.avail_in == 0 ? out : nil;
}

static NSData *inflateMessage(const uint8_t *in, uint32_t inLen, uint32_t outLen)
{
    z_stream z;
    memset(&z, 0, sizeof(z));
    if (inflateInit(&z) != Z_OK)
        return nil;
    NSMutableData *out = [NSMutableData dataWithLength:outLen];
    z.next_in = (Bytef *)in;
    z.avail_in = inLen;
    z.next_out = out.mutableBytes;
    z.avail_out = outLen;
    int r = inflate(&z, Z_SYNC_FLUSH);
    uLong got = z.total_out;
    inflateEnd(&z);
    return (r == Z_OK || r == Z_STREAM_END || r == Z_BUF_ERROR) && got == outLen ? out : nil;
}

/* 0x1f: byte 2 is 1 for a promise (types only), 0 for full data. */
static int sendClipboard(ArdSession *s, uint32_t sessionID, int promise)
{
    int ok = 1;
    @autoreleasepool {
        NSString *text = macCopySharedPasteboardText();
        NSData *blob = buildPasteboard(text, promise);
        [text release];
        NSData *packed = deflateMessage(blob);
        if (packed) {
            uint8_t hdr[16] = {ARD_CLIPBOARD, 0, promise ? 1 : 0, 0};
            wr32(hdr + 4, sessionID);
            wr32(hdr + 8, (uint32_t)blob.length);
            wr32(hdr + 12, (uint32_t)packed.length);
            pthread_mutex_lock(&s->viewerLock);
            ok = writeExact(s->viewer, hdr, sizeof(hdr)) && writeExact(s->viewer, packed.bytes, packed.length);
            pthread_mutex_unlock(&s->viewerLock);
            rfbLog("ARD: sent the clipboard %s, %lu bytes\n", promise ? "types" : "data", (unsigned long)blob.length);
        } else {
            rfbLog("ARD: cannot pack the clipboard\n");
        }
    }
    return ok;
}

void ardPasteboardChanged(void)
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        pthread_mutex_lock(&sessionsLock);
        for (ArdSession *s = sessions; s; s = s->next) {
            rfbLog("ARD: local clipboard changed, %s\n", s->clipboardOn ? "telling the viewer" : "viewer sync is off");
            if (s->clipboardOn)
                sendStateChange(s, ARD_PASTEBOARD_CHANGED);
        }
        pthread_mutex_unlock(&sessionsLock);
    });
}

#pragma mark - Viewer to server

/* Pass only encodings whose rectangles this file can frame; Screen Sharing's own are dropped. */
static int forwardSetEncodings(ArdSession *s)
{
    uint8_t hdr[3];
    if (!readExact(s->viewer, hdr, sizeof(hdr)))
        return 0;
    uint16_t count = rd16(hdr + 1);
    uint8_t *in = malloc(count * 4 + 1), *out = malloc(4 + count * 4);
    int ok = readExact(s->viewer, in, count * 4);
    uint16_t kept = 0;
    for (uint16_t i = 0; ok && i < count; i++) {
        int32_t enc = (int32_t)rd32(in + i * 4);
        if (enc == rfbEncodingRaw || enc == rfbEncodingCopyRect || enc == rfbEncodingZlib ||
            enc == rfbEncodingZRLE || enc == rfbEncodingRichCursor || enc == rfbEncodingNewFBSize)
            memcpy(out + 4 + kept++ * 4, in + i * 4, 4);
    }
    out[0] = rfbSetEncodings;
    out[1] = 0;
    wr16(out + 2, kept);
    ok = ok && sendToServer(s, out, 4 + kept * 4);
    free(in);
    free(out);
    return ok;
}

static int handleViewerClipboard(ArdSession *s)
{
    uint8_t hdr[15];
    if (!readExact(s->viewer, hdr, sizeof(hdr)))
        return 0;
    int promise = hdr[1] & 1;
    uint32_t sessionID = rd32(hdr + 3);
    uint32_t rawLen = rd32(hdr + 7), packedLen = rd32(hdr + 11);
    if (rawLen > ARD_MAX_CLIPBOARD || packedLen > ARD_MAX_CLIPBOARD) {
        rfbLog("ARD: clipboard of %u bytes is too large\n", rawLen);
        return 0;
    }
    uint8_t *packed = malloc(packedLen + 1);
    int ok = readExact(s->viewer, packed, packedLen);
    if (ok) {
        @autoreleasepool {
            NSData *blob = inflateMessage(packed, packedLen, rawLen);
            NSString *text = blob ? parsePasteboard(blob.bytes, blob.length) : nil;
            rfbLog("ARD: viewer clipboard, flags %02x %02x, session %u, %u bytes, %s\n", hdr[0], hdr[1], sessionID,
                   rawLen, !blob ? "cannot unpack" : text.length ? "text" : "no text data");
            if (text.length > 0 && !promise) {
                macSetPasteboardText(text);
                s->askedForData = 0;
            } else if (blob && rawLen > 0 && !s->askedForData) {
                /* Types without data: the viewer's clipboard changed, so ask for the data, once. */
                s->askedForData = 1;
                ok = sendStateChange(s, ARD_PASTEBOARD_DATA_NEEDED);
            } else {
                s->askedForData = 0;
            }
        }
    }
    free(packed);
    return ok;
}

static void viewerLoop(ArdSession *s)
{
    uint8_t type, buf[80];
    while (readExact(s->viewer, &type, 1)) {
        int ok;
        buf[0] = type;
        switch (type) {
        case rfbSetPixelFormat:
            ok = readExact(s->viewer, buf + 1, 19);
            if (ok)
                s->bytesPerPixel = buf[4] / 8;
            ok = ok && sendToServer(s, buf, 20);
            break;
        case rfbSetEncodings:
            ok = forwardSetEncodings(s);
            break;
        case rfbFramebufferUpdateRequest:
            ok = readExact(s->viewer, buf + 1, 9) && sendToServer(s, buf, 10);
            break;
        case rfbKeyEvent:
            ok = readExact(s->viewer, buf + 1, 7) && sendToServer(s, buf, 8);
            break;
        case rfbPointerEvent:
            ok = readExact(s->viewer, buf + 1, 5);
            /* Screen Sharing numbers buttons the Cocoa way, 1 << button: right is 0x02 and the
               middle button 0x04, the other way round from standard VNC. */
            buf[1] = (buf[1] & ~0x06) | (buf[1] & 0x02) << 1 | (buf[1] & 0x04) >> 1;
            ok = ok && sendToServer(s, buf, 6);
            break;
        case rfbClientCutText:
            /* Screen Sharing uses its own clipboard messages; drop the standard one. */
            ok = readExact(s->viewer, buf + 1, 7) && rd32(buf + 4) <= ARD_MAX_CLIPBOARD &&
                 copyBytes(s->viewer, -1, rd32(buf + 4));
            break;
        case ARD_AUTO_FB_UPDATE:
            ok = readExact(s->viewer, buf + 1, 15);
            if (ok) {
                s->autoUpdate = rd16(buf + 2) != 0;
                if (s->autoUpdate)
                    ok = requestUpdate(s, 0); /* the whole picture first */
            }
            break;
        case ARD_SET_MODE:
            ok = readExact(s->viewer, buf + 1, 3);
            break;
        case ARD_CLIPBOARD_REQUEST:
            /* Format 1 asks for the types (a promise), format 0 for the data. */
            ok = readExact(s->viewer, buf + 1, 7);
            if (ok) {
                rfbLog("ARD: viewer asks for the clipboard, format %u, session %u\n", buf[1], rd32(buf + 4));
                ok = sendClipboard(s, rd32(buf + 4), buf[1] == 1);
            }
            break;
        case ARD_AUTO_PASTEBOARD:
            ok = readExact(s->viewer, buf + 1, 7);
            if (ok) {
                /* 1 when "Use Shared Clipboard" is ticked in Screen Sharing, 2 when it is not. */
                int on = rd16(buf + 2) == 1;
                rfbLog("ARD: viewer clipboard sync %u\n", rd16(buf + 2));
                int wasOn = s->clipboardOn;
                s->clipboardOn = on;
                if (on && !wasOn) {
                    /* Offer what is on the clipboard now. */
                    NSString *text = macCopySharedPasteboardText();
                    if (text)
                        ok = sendStateChange(s, ARD_PASTEBOARD_CHANGED);
                    [text release];
                }
            }
            break;
        case ARD_CLIPBOARD:
            ok = handleViewerClipboard(s);
            break;
        case ARD_VIEWER_INFO:
            ok = readExact(s->viewer, buf + 1, 65);
            break;
        default:
            /* Without its size the rest of the stream cannot be read. */
            rfbLog("ARD: unknown message %#04x from the viewer, closing the connection\n", type);
            ok = 0;
        }
        if (!ok)
            break;
    }
}

#pragma mark - Server to viewer

static int forwardUpdate(ArdSession *s)
{
    uint8_t hdr[4] = {rfbFramebufferUpdate};
    if (!readExact(s->server, hdr + 1, 3))
        return 0;
    uint16_t rects = rd16(hdr + 2);
    int ok = writeExact(s->viewer, hdr, sizeof(hdr));
    for (uint32_t i = 0; ok && i < rects; i++) {
        uint8_t r[12];
        ok = readExact(s->server, r, sizeof(r)) && writeExact(s->viewer, r, sizeof(r));
        if (!ok)
            break;
        uint64_t w = rd16(r + 4), h = rd16(r + 6), bpp = s->bytesPerPixel;
        int32_t enc = (int32_t)rd32(r + 8);
        uint8_t len[4];
        switch (enc) {
        case rfbEncodingRaw:
            ok = copyBytes(s->server, s->viewer, w * h * bpp);
            break;
        case rfbEncodingCopyRect:
            ok = copyBytes(s->server, s->viewer, 4);
            break;
        case rfbEncodingZlib:
        case rfbEncodingZRLE:
            ok = readExact(s->server, len, 4) && writeExact(s->viewer, len, 4) &&
                 copyBytes(s->server, s->viewer, rd32(len));
            break;
        case rfbEncodingRichCursor:
            ok = copyBytes(s->server, s->viewer, w * h * bpp + (w + 7) / 8 * h);
            break;
        case rfbEncodingNewFBSize:
            s->width = (int)w;
            s->height = (int)h;
            break;
        case rfbEncodingLastRect:
            i = rects;
            break;
        default:
            rfbLog("ARD: cannot relay encoding %d, closing the connection\n", enc);
            ok = 0;
        }
    }
    return ok;
}

static void serverLoop(ArdSession *s)
{
    uint8_t type, buf[8];
    while (readExact(s->server, &type, 1)) {
        int ok;
        buf[0] = type;
        pthread_mutex_lock(&s->viewerLock);
        switch (type) {
        case rfbFramebufferUpdate:
            ok = forwardUpdate(s);
            break;
        case rfbSetColourMapEntries:
            ok = readExact(s->server, buf + 1, 5) && writeExact(s->viewer, buf, 6) &&
                 copyBytes(s->server, s->viewer, (uint64_t)rd16(buf + 4) * 6);
            break;
        case rfbBell:
            ok = writeExact(s->viewer, buf, 1);
            break;
        case rfbServerCutText: {
            /* The clipboard goes through Apple's messages instead. */
            ok = readExact(s->server, buf + 1, 7);
            int32_t len = (int32_t)rd32(buf + 4);
            ok = ok && copyBytes(s->server, -1, len < 0 ? -(int64_t)len : len);
            break;
        }
        default:
            rfbLog("ARD: cannot relay server message %d, closing the connection\n", type);
            ok = 0;
        }
        pthread_mutex_unlock(&s->viewerLock);
        if (!ok)
            break;
        if (type == rfbFramebufferUpdate && s->autoUpdate && !requestUpdate(s, 1))
            break;
    }
}

static void *serverThread(void *arg)
{
    ArdSession *s = arg;
    serverLoop(s);
    shutdown(s->viewer, SHUT_RDWR);
    shutdown(s->server, SHUT_RDWR);
    return NULL;
}

#pragma mark - Handshake

/*
  Relay the security handshake between Screen Sharing and libvncserver, which checks the
  password. Screen Sharing skips the security type selection and waits for the challenge, except
  in its automatic reconnects, so a selection byte is read only if one arrives first.
*/
static int relaySecurity(int viewer, int server)
{
    uint8_t count, types[255];
    if (!readExact(server, &count, 1) || !writeExact(viewer, &count, 1))
        return 0;
    if (count == 0) {
        /* Refused: pass the reason on. */
        uint8_t len[4];
        if (readExact(server, len, 4) && writeExact(viewer, len, 4))
            copyBytes(server, viewer, rd32(len));
        return 0;
    }
    if (!readExact(server, types, count) || !writeExact(viewer, types, count))
        return 0;

    uint8_t selection = types[0];
    for (int i = 0; i < count; i++)
        if (types[i] == rfbVncAuth)
            selection = rfbVncAuth;
    struct pollfd p = {viewer, POLLIN, 0};
    if (poll(&p, 1, 500) == 1 && !readExact(viewer, &selection, 1))
        return 0;
    if (!writeExact(server, &selection, 1))
        return 0;

    if (selection == rfbVncAuth) {
        uint8_t challenge[16];
        if (!readExact(server, challenge, 16) || !writeExact(viewer, challenge, 16) ||
            !readExact(viewer, challenge, 16) || !writeExact(server, challenge, 16))
            return 0;
    }
    uint8_t result[4];
    if (!readExact(server, result, 4) || !writeExact(viewer, result, 4))
        return 0;
    if (rd32(result) != rfbVncAuthOK) {
        uint8_t len[4];
        if (readExact(server, len, 4) && writeExact(viewer, len, 4))
            copyBytes(server, viewer, rd32(len));
        return 0;
    }
    return 1;
}

/* Bit n of Apple's command list says the server handles message n. */
static void setCommand(uint8_t *list, int n) { list[n / 8] |= 0x80 >> (n % 8); }

/* ServerInit with Apple's block before the name: zero, flags, the list of supported commands. */
static int relayServerInit(ArdSession *s)
{
    uint8_t init[24];
    if (!readExact(s->server, init, sizeof(init)))
        return 0;
    uint32_t nameLen = rd32(init + 20);
    if (nameLen > ARD_MAX_NAME)
        return 0;
    uint8_t name[ARD_MAX_NAME], block[22] = {0};
    if (!readExact(s->server, name, nameLen))
        return 0;
    s->width = rd16(init);
    s->height = rd16(init + 2);
    s->bytesPerPixel = init[4] / 8;
    int commands[] = {rfbSetPixelFormat, rfbSetEncodings, rfbFramebufferUpdateRequest, rfbKeyEvent,
                      rfbPointerEvent, rfbClientCutText, ARD_CLIPBOARD_REQUEST, ARD_AUTO_PASTEBOARD, ARD_CLIPBOARD};
    for (size_t i = 0; i < sizeof(commands) / sizeof(commands[0]); i++)
        setCommand(block + 6, commands[i]);
    wr32(init + 20, nameLen + sizeof(block));
    return writeExact(s->viewer, init, sizeof(init)) && writeExact(s->viewer, block, sizeof(block)) &&
           writeExact(s->viewer, name, nameLen);
}

static void serveApple(int viewer, int server)
{
    uint8_t version[12], shared;
    if (!readExact(server, version, sizeof(version)) || !writeExact(server, "RFB 003.008\n", 12))
        return;
    if (!relaySecurity(viewer, server))
        return;
    if (!readExact(viewer, &shared, 1))
        return;
    shared = 1; /* Screen Sharing sends 0xc1: shared plus Apple flags */
    if (!writeExact(server, &shared, 1))
        return;

    ArdSession *s = calloc(1, sizeof(ArdSession));
    s->viewer = viewer;
    s->server = server;
    pthread_mutex_init(&s->viewerLock, NULL);
    pthread_mutex_init(&s->serverLock, NULL);
    if (!relayServerInit(s)) {
        free(s);
        return;
    }
    rfbLog("ARD: Apple Screen Sharing connected\n");

    pthread_mutex_lock(&sessionsLock);
    s->next = sessions;
    sessions = s;
    pthread_mutex_unlock(&sessionsLock);

    pthread_t thread;
    if (pthread_create(&thread, NULL, serverThread, s) == 0) {
        viewerLoop(s);
        shutdown(viewer, SHUT_RDWR);
        shutdown(server, SHUT_RDWR);
        pthread_join(thread, NULL);
    }

    pthread_mutex_lock(&sessionsLock);
    for (ArdSession **p = &sessions; *p; p = &(*p)->next)
        if (*p == s) {
            *p = s->next;
            break;
        }
    pthread_mutex_unlock(&sessionsLock);
    pthread_mutex_destroy(&s->viewerLock);
    pthread_mutex_destroy(&s->serverLock);
    free(s);
    rfbLog("ARD: Apple Screen Sharing disconnected\n");
}

/* Any other viewer: libvncserver's own version greeting is replaced by ours, the rest passes as is. */
static void serveOther(int viewer, int server, const uint8_t *viewerVersion)
{
    uint8_t version[12], buf[65536];
    if (!readExact(server, version, sizeof(version)) || !writeExact(server, viewerVersion, 12))
        return;
    struct pollfd p[2] = {{viewer, POLLIN, 0}, {server, POLLIN, 0}};
    for (;;) {
        if (poll(p, 2, -1) < 0) {
            if (errno == EINTR)
                continue;
            return;
        }
        for (int i = 0; i < 2; i++) {
            if (!(p[i].revents & (POLLIN | POLLHUP | POLLERR)))
                continue;
            ssize_t n = read(p[i].fd, buf, sizeof(buf));
            if (n <= 0 || !writeExact(p[1 - i].fd, buf, n))
                return;
        }
    }
}

static void *connectionThread(void *arg)
{
    int viewer = (int)(intptr_t)arg;
    char host[INET6_ADDRSTRLEN] = "";
    struct sockaddr_storage addr;
    socklen_t addrLen = sizeof(addr);
    if (getpeername(viewer, (struct sockaddr *)&addr, &addrLen) == 0)
        getnameinfo((struct sockaddr *)&addr, addrLen, host, sizeof(host), NULL, 0, NI_NUMERICHOST);

    int one = 1;
    setsockopt(viewer, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    noSigPipe(viewer);

    uint8_t version[12];
    int pair[2];
    if (!writeExact(viewer, ARD_VERSION, 12) || !readExact(viewer, version, sizeof(version)) ||
        socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
        close(viewer);
        return NULL;
    }
    noSigPipe(pair[0]);
    noSigPipe(pair[1]);

    /* libvncserver serves its end of the pair like any accepted connection. */
    rfbClientPtr cl = rfbNewClient(ardScreen, pair[1]);
    if (!cl) {
        close(pair[0]);
        close(viewer);
        return NULL;
    }
    free(cl->host);
    cl->host = strdup(host);
    if (!cl->onHold)
        rfbStartOnHoldClient(cl);

    if (memcmp(version, ARD_VERSION, 12) == 0)
        serveApple(viewer, pair[0]);
    else
        serveOther(viewer, pair[0], version);

    close(pair[0]);
    close(viewer);
    return NULL;
}

static void *listenThread(void *arg)
{
    int listener = (int)(intptr_t)arg;
    for (;;) {
        int viewer = accept(listener, NULL, NULL);
        if (viewer < 0) {
            if (errno == EINTR || errno == ECONNABORTED)
                continue;
            rfbLogPerror("ARD: accept");
            return NULL;
        }
        pthread_t thread;
        if (pthread_create(&thread, NULL, connectionThread, (void *)(intptr_t)viewer) == 0)
            pthread_detach(thread);
        else
            close(viewer);
    }
}

rfbBool ardStart(rfbScreenInfoPtr screen, int port, in_addr_t iface)
{
    ardScreen = screen;
    int listener, one = 1, zero = 0;
    if (iface != htonl(INADDR_ANY)) {
        struct sockaddr_in a = {.sin_len = sizeof(a), .sin_family = AF_INET, .sin_port = htons(port)};
        a.sin_addr.s_addr = iface;
        listener = socket(AF_INET, SOCK_STREAM, 0);
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        if (listener < 0 || bind(listener, (struct sockaddr *)&a, sizeof(a)) != 0)
            goto fail;
    } else {
        /* One socket for IPv6 and IPv4. */
        struct sockaddr_in6 a = {.sin6_len = sizeof(a), .sin6_family = AF_INET6, .sin6_port = htons(port),
                                 .sin6_addr = in6addr_any};
        listener = socket(AF_INET6, SOCK_STREAM, 0);
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        setsockopt(listener, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero));
        if (listener < 0 || bind(listener, (struct sockaddr *)&a, sizeof(a)) != 0)
            goto fail;
    }
    if (listen(listener, 16) != 0)
        goto fail;

    pthread_t thread;
    if (pthread_create(&thread, NULL, listenThread, (void *)(intptr_t)listener) != 0)
        goto fail;
    pthread_detach(thread);
    rfbLog("Listening for VNC connections on TCP port %d, with Apple Screen Sharing support\n", port);
    return TRUE;

fail:
    rfbLogPerror("ARD: cannot listen");
    if (listener >= 0)
        close(listener);
    return FALSE;
}
