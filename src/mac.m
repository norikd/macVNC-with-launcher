
/*
 *  OSXvnc Copyright (C) 2001 Dan McGuirk <mcguirk@incompleteness.net>.
 *  Original Xvnc code Copyright (C) 1999 AT&T Laboratories Cambridge.  
 *  All Rights Reserved.
 * 
 * Cut in two parts by Johannes Schindelin (2001): libvncserver and OSXvnc.
 * 
 * Completely revamped and adapted to work with contemporary APIs by Christian Beier (2020).
 * 
 * This file implements every system specific function for Mac OS X.
 * 
 *  It includes the keyboard function:
 * 
     void KbdAddEvent(down, keySym, cl)
        rfbBool down;
        rfbKeySym keySym;
        rfbClientPtr cl;
 * 
 *  the mouse function:
 * 
     void PtrAddEvent(buttonMask, x, y, cl)
        int buttonMask;
        int x;
        int y;
        rfbClientPtr cl;
 * 
 */

#include <Carbon/Carbon.h>
#include <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AppKit/AppKit.h>
#include <rfb/rfb.h>
#include <rfb/keysym.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <stdio.h>
#include <pthread.h>
#include <dlfcn.h>
#include <stdlib.h>

#import "ScreenCapturer.h"
#import "ard.h"

/* The main LibVNCServer screen object */
rfbScreenInfoPtr rfbScreen;
/* Operation modes set by CLI options */
rfbBool viewOnly = FALSE;
rfbBool blankScreen = FALSE;
rfbBool lockInput = FALSE;
rfbBool lockOnDisconnect = FALSE;
/* -ard: macVNC owns the port and translates for Apple's Screen Sharing (ard.m). */
static rfbBool ardMode = FALSE;
static int ardPort;
static in_addr_t ardInterface;

/* Two framebuffers. */
void *frameBufferOne;
void *frameBufferTwo;

/* Pointer to the current backbuffer. */
void *backBuffer;

/* The multi-sceen display number chosen by the user */
int displayNumber = -1;

/*
  Picture options. In VNC the client picks the encoding and the pixel format,
  and the server learns only the client's first choice of encoding, so these
  override only what is safe for any client to receive:
  - colourMask drops low bits of every pixel; the wire format is unchanged, but
    fewer distinct colours compress much smaller. 0 keeps full colour.
  - compressLevel and jpegQuality (0-9, -1 = client's choice) replace the levels
    the client asked for. Neither changes how a client decodes, and JPEG quality
    applies only to a client that already enabled JPEG.
  - rawEncoding sends Raw, which every client must support.
*/
static uint32_t colourMask = 0;
static int compressLevel = -1;
static int jpegQuality = -1;
static rfbBool rawEncoding = FALSE;
/* The corresponding multi-sceen display ID */
CGDirectDisplayID displayID;
static ScreenCapturer *capturer;
/* Set when the next frame must be sent whole: at start, and after a capture restart or display change. */
static volatile rfbBool fullUpdateNeeded = TRUE;

/*
  Mark what changed in this frame. ScreenCaptureKit reports dirty rectangles in
  the capture buffer's pixels; marking only those, instead of the whole screen,
  keeps each update small, which is most of the server's latency. Falls back to
  the whole screen when a frame carries none or one does not fit.
*/
static void markFrameModified(NSDictionary *frameInfo, size_t width, size_t height)
{
    NSArray *dirtyRects = frameInfo[SCStreamFrameInfoDirtyRects];
    if (fullUpdateNeeded || dirtyRects.count == 0) {
        fullUpdateNeeded = FALSE;
        rfbMarkRectAsModified(rfbScreen, 0, 0, rfbScreen->width, rfbScreen->height);
        return;
    }
    for (id value in dirtyRects) {
        CGRect rect = CGRectNull;
        if ([value isKindOfClass:NSDictionary.class])
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)value, &rect);
        else if ([value isKindOfClass:NSValue.class])
            rect = [value rectValue];
        if (CGRectIsNull(rect) || CGRectGetMaxX(rect) > width || CGRectGetMaxY(rect) > height) {
            rfbMarkRectAsModified(rfbScreen, 0, 0, rfbScreen->width, rfbScreen->height);
            return;
        }
        /* rfbMarkRectAsModified clips to the framebuffer; pad a pixel for fractional edges. */
        rfbMarkRectAsModified(rfbScreen, (int)floor(rect.origin.x) - 1, (int)floor(rect.origin.y) - 1,
                              (int)ceil(CGRectGetMaxX(rect)) + 1, (int)ceil(CGRectGetMaxY(rect)) + 1);
    }
}

/* The server's private event source */
CGEventSourceRef eventSource;

/* Screen (un)dimming machinery */
rfbBool preventDimming = FALSE;
rfbBool preventSleep   = TRUE;
static pthread_mutex_t  dimming_mutex;
static unsigned long    dim_time;
static unsigned long    sleep_time;
static mach_port_t      master_dev_port;
static io_connect_t     power_mgt;
static rfbBool initialized            = FALSE;
static rfbBool dim_time_saved         = FALSE;
static rfbBool sleep_time_saved       = FALSE;

/* a dictionary mapping characters to keycodes */
CFMutableDictionaryRef charKeyMap;

/* a dictionary mapping characters obtained by Shift to keycodes */
CFMutableDictionaryRef charShiftKeyMap;

/* a dictionary mapping characters obtained by Alt-Gr to keycodes */
CFMutableDictionaryRef charAltGrKeyMap;

/* a dictionary mapping characters obtained by Shift+Alt-Gr to keycodes */
CFMutableDictionaryRef charShiftAltGrKeyMap;

/* The keysym clients send for the Fn (Globe) key */
#define XF86XK_Fn 0x1008FF2B

/* a table mapping special keys to keycodes. static as these are layout-independent */
static int specialKeyMap[] = {
    /* "Special" keys */
    XK_space,             49,      /* Space */
    XK_Return,            36,      /* Return */
    XK_Delete,           117,      /* Delete */
    XK_Tab,               48,      /* Tab */
    XK_Escape,            53,      /* Esc */
    XK_Caps_Lock,         57,      /* Caps Lock */
    XK_Num_Lock,          71,      /* Num Lock */
    XK_Scroll_Lock,      107,      /* Scroll Lock */
    XK_Pause,            113,      /* Pause */
    XK_BackSpace,         51,      /* Backspace */
    XK_Insert,           114,      /* Insert */

    /* Cursor movement */
    XK_Up,               126,      /* Cursor Up */
    XK_Down,             125,      /* Cursor Down */
    XK_Left,             123,      /* Cursor Left */
    XK_Right,            124,      /* Cursor Right */
    XK_Page_Up,          116,      /* Page Up */
    XK_Page_Down,        121,      /* Page Down */
    XK_Home,             115,      /* Home */
    XK_End,              119,      /* End */

    /* Numeric keypad */
    XK_KP_0,              82,      /* KP 0 */
    XK_KP_1,              83,      /* KP 1 */
    XK_KP_2,              84,      /* KP 2 */
    XK_KP_3,              85,      /* KP 3 */
    XK_KP_4,              86,      /* KP 4 */
    XK_KP_5,              87,      /* KP 5 */
    XK_KP_6,              88,      /* KP 6 */
    XK_KP_7,              89,      /* KP 7 */
    XK_KP_8,              91,      /* KP 8 */
    XK_KP_9,              92,      /* KP 9 */
    XK_KP_Enter,          76,      /* KP Enter */
    XK_KP_Decimal,        65,      /* KP . */
    XK_KP_Add,            69,      /* KP + */
    XK_KP_Subtract,       78,      /* KP - */
    XK_KP_Multiply,       67,      /* KP * */
    XK_KP_Divide,         75,      /* KP / */

    /* Function keys */
    XK_F1,               122,      /* F1 */
    XK_F2,               120,      /* F2 */
    XK_F3,                99,      /* F3 */
    XK_F4,               118,      /* F4 */
    XK_F5,                96,      /* F5 */
    XK_F6,                97,      /* F6 */
    XK_F7,                98,      /* F7 */
    XK_F8,               100,      /* F8 */
    XK_F9,               101,      /* F9 */
    XK_F10,              109,      /* F10 */
    XK_F11,              103,      /* F11 */
    XK_F12,              111,      /* F12 */

    /* Modifier keys */
    XK_Shift_L,           56,      /* Shift Left */
    XK_Shift_R,           56,      /* Shift Right */
    XK_Control_L,         59,      /* Ctrl Left */
    XK_Control_R,         59,      /* Ctrl Right */
    XK_Meta_L,            58,      /* Logo Left (-> Option) */
    XK_Meta_R,            58,      /* Logo Right (-> Option) */
    XK_Alt_L,             55,      /* Alt Left (-> Command) */
    XK_Alt_R,             55,      /* Alt Right (-> Command) */
    XK_Super_L,           55,      /* Super Left (-> Command) */
    XK_Super_R,           55,      /* Super Right (-> Command) */
    XK_ISO_Level3_Shift,  61,      /* Alt-Gr (-> Option Right) */
    XF86XK_Fn,            63,      /* Fn (Globe) */

    /* Weirdness I can't figure out */
#if 0
    XK_3270_PrintScreen,     105,     /* PrintScrn */
    ???  94,          50,      /* International */
    XK_Menu,              50,      /* Menu (-> International) */
#endif
};

/* Global shifting modifier states */
rfbBool isShiftDown;
rfbBool isAltGrDown;
/* The other modifiers, tracked so every posted key carries exactly the client's modifier flags. */
static rfbBool isCommandDown, isOptionDown, isControlDown, isFnDown;

/* Record a modifier key's state; returns FALSE for any other key. */
static rfbBool trackModifier(rfbKeySym keySym, rfbBool down)
{
    switch (keySym) {
    case XK_Shift_L: case XK_Shift_R: isShiftDown = down; return TRUE;
    case XK_Control_L: case XK_Control_R: isControlDown = down; return TRUE;
    case XK_Alt_L: case XK_Alt_R: case XK_Super_L: case XK_Super_R: isCommandDown = down; return TRUE;
    case XK_Meta_L: case XK_Meta_R: isOptionDown = down; return TRUE;
    case XK_ISO_Level3_Shift: isAltGrDown = down; return TRUE;
    case XF86XK_Fn: isFnDown = down; return TRUE;
    default: return FALSE;
    }
}

/*
  Keys the server holds down, by the keysym that pressed them. A key is released with the
  keycode that pressed it: a client can send the release under another Shift state (Shift
  let go before the letter), where the keysym maps to another keycode or to none at all,
  and the pressed key would otherwise stay down on the Mac.
*/
typedef struct { rfbKeySym keySym; CGKeyCode keyCode; UniChar unicode; } HeldKey;
static HeldKey heldKeys[32];
static int heldKeyCount;
static pthread_mutex_t keyMutex = PTHREAD_MUTEX_INITIALIZER;

static CGEventFlags modifierFlags(void)
{
    return (isShiftDown ? kCGEventFlagMaskShift : 0) |
           (isControlDown ? kCGEventFlagMaskControl : 0) |
           (isCommandDown ? kCGEventFlagMaskCommand : 0) |
           (isOptionDown || isAltGrDown ? kCGEventFlagMaskAlternate : 0) |
           (isFnDown ? kCGEventFlagMaskSecondaryFn : 0);
}

/* Keys a Mac keyboard reports with the Fn flag set: function keys, arrows, Home, End, Page Up/Down, forward Delete, Help. */
static rfbBool keyCarriesFn(CGKeyCode keyCode)
{
    switch (keyCode) {
    case 122: case 120: case 99: case 118: case 96: case 97: case 98: case 100:
    case 101: case 109: case 103: case 111: case 105: case 107: case 113: case 106:
    case 114: case 115: case 116: case 117: case 119: case 121:
    case 123: case 124: case 125: case 126:
        return TRUE;
    default:
        return FALSE;
    }
}


static int
saveDimSettings(void)
{
    if (IOPMGetAggressiveness(power_mgt, 
                              kPMMinutesToDim, 
                              &dim_time) != kIOReturnSuccess)
        return -1;

    dim_time_saved = TRUE;
    return 0;
}

static int
restoreDimSettings(void)
{
    if (!dim_time_saved)
        return -1;

    if (IOPMSetAggressiveness(power_mgt, 
                              kPMMinutesToDim, 
                              dim_time) != kIOReturnSuccess)
        return -1;

    dim_time_saved = FALSE;
    dim_time = 0;
    return 0;
}

static int
saveSleepSettings(void)
{
    if (IOPMGetAggressiveness(power_mgt, 
                              kPMMinutesToSleep, 
                              &sleep_time) != kIOReturnSuccess)
        return -1;

    sleep_time_saved = TRUE;
    return 0;
}

static int
restoreSleepSettings(void)
{
    if (!sleep_time_saved)
        return -1;

    if (IOPMSetAggressiveness(power_mgt, 
                              kPMMinutesToSleep, 
                              sleep_time) != kIOReturnSuccess)
        return -1;

    sleep_time_saved = FALSE;
    sleep_time = 0;
    return 0;
}


int
dimmingInit(void)
{
    pthread_mutex_init(&dimming_mutex, NULL);

#if __MAC_OS_X_VERSION_MIN_REQUIRED >= MAC_OS_VERSION_12_0
    if (IOMainPort(bootstrap_port, &master_dev_port) != kIOReturnSuccess)
#else
    if (IOMasterPort(bootstrap_port, &master_dev_port) != kIOReturnSuccess)
#endif
        return -1;

    if (!(power_mgt = IOPMFindPowerManagement(master_dev_port)))
        return -1;

    if (preventDimming) {
        if (saveDimSettings() < 0)
            return -1;
        if (IOPMSetAggressiveness(power_mgt, 
                                  kPMMinutesToDim, 0) != kIOReturnSuccess)
            return -1;
    }

    if (preventSleep) {
        if (saveSleepSettings() < 0)
            return -1;
        if (IOPMSetAggressiveness(power_mgt, 
                                  kPMMinutesToSleep, 0) != kIOReturnSuccess)
            return -1;
    }

    initialized = TRUE;
    return 0;
}


/*
  Tell macOS that someone is using the Mac. Posted events do not count as user activity,
  so without this a client's input neither ends the screen saver nor wakes a sleeping
  display, and the lock screen stays dark until someone touches the local keyboard.
  Declared at most once a second, since pointer moves arrive far more often.
*/
static void declareUserActivity(void)
{
    static IOPMAssertionID activityAssertion = kIOPMNullAssertionID;
    static CFAbsoluteTime lastDeclared;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    if (now - lastDeclared < 1.0)
        return;
    lastDeclared = now;
    IOPMAssertionDeclareUserActivity(CFSTR("macVNC client input"), kIOPMUserActiveLocal, &activityAssertion);
}

int
undim(void)
{
    int result = -1;

    pthread_mutex_lock(&dimming_mutex);

    declareUserActivity();
    
    if (!initialized)
        goto DONE;

    if (!preventDimming) {
        if (saveDimSettings() < 0)
            goto DONE;
        if (IOPMSetAggressiveness(power_mgt, kPMMinutesToDim, 0) != kIOReturnSuccess)
            goto DONE;
        if (restoreDimSettings() < 0)
            goto DONE;
    }
    
    if (!preventSleep) {
        if (saveSleepSettings() < 0)
            goto DONE;
        if (IOPMSetAggressiveness(power_mgt, kPMMinutesToSleep, 0) != kIOReturnSuccess)
            goto DONE;
        if (restoreSleepSettings() < 0)
            goto DONE;
    }

    result = 0;

 DONE:
    pthread_mutex_unlock(&dimming_mutex);
    return result;
}


int
dimmingShutdown(void)
{
    int result = -1;

    if (!initialized)
        goto DONE;

    pthread_mutex_lock(&dimming_mutex);
    if (dim_time_saved)
        if (restoreDimSettings() < 0)
            goto DONE;
    if (sleep_time_saved)
        if (restoreSleepSettings() < 0)
            goto DONE;

    result = 0;

 DONE:
    pthread_mutex_unlock(&dimming_mutex);
    return result;
}

void serverShutdown(rfbClientPtr cl);

/*
  Synthesize a keyboard event. This is not called on the main thread due to rfbRunEventLoop(..,..,TRUE), but it works.
  We first look up the incoming keysym in the keymap for special keys (and save state of the shifting modifiers).
  If the incoming keysym does not map to a special key, the char keymaps pertaining to the respective shifting modifier are used
  in order to allow for keyboard combos with other modifiers.
  As a last resort, the incoming keysym is simply used as a Unicode value. This way MacOS does not support any modifiers though.
*/
static void postKey(CGKeyCode keyCode, UniChar unicode, rfbBool down)
{
    CGEventRef keyboardEvent = CGEventCreateKeyboardEvent(eventSource, keyCode, down);
    if (unicode)
        CGEventKeyboardSetUnicodeString(keyboardEvent, 1, &unicode);

    /*
      Set the modifier flags explicitly from the client's key state: the private event
      source does not reliably carry them, and macOS sometimes gets them stuck. A stuck Fn
      turns D into Dictation and E into the emoji picker, so Fn is set only while the
      client holds it or on a key that always carries it.
    */
    CGEventSetFlags(keyboardEvent, (CGEventGetFlags(keyboardEvent) &
                                    ~(kCGEventFlagMaskShift | kCGEventFlagMaskControl |
                                      kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate |
                                      kCGEventFlagMaskSecondaryFn)) |
                                   modifierFlags() | (keyCarriesFn(keyCode) ? kCGEventFlagMaskSecondaryFn : 0));

    /* At the HID level, like a real keyboard, so keys also reach the lock screen. */
    CGEventPost(kCGHIDEventTap, keyboardEvent);
    CFRelease(keyboardEvent);
}

void
KbdAddEvent(rfbBool down, rfbKeySym keySym, struct _rfbClientRec* cl)
{
    int i;
    CGKeyCode keyCode = 0;
    UniChar unicode = 0;
    rfbBool found = FALSE;

    undim();

    pthread_mutex_lock(&keyMutex);

    /*
      Fn only modifies other keys. Posting it as a key press lets macOS act on the Globe key
      itself (dictation, emoji picker, input source), and if the client never sends its release
      (its own Mac acted on the Globe key), the Mac keeps it down until the server restarts.
    */
    if (keySym == XF86XK_Fn) {
        trackModifier(keySym, down);
        pthread_mutex_unlock(&keyMutex);
        return;
    }

    /* A release uses the keycode its press used, whatever the modifiers are now. */
    for (i = 0; i < heldKeyCount; i++) {
        if (heldKeys[i].keySym == keySym) {
            keyCode = heldKeys[i].keyCode;
            unicode = heldKeys[i].unicode;
            found = TRUE;
            if (!down)
                heldKeys[i] = heldKeys[--heldKeyCount];
            break;
        }
    }

    if (!found) {
        /* look for special key */
        for (i = 0; i < (sizeof(specialKeyMap) / sizeof(int)); i += 2) {
            if (specialKeyMap[i] == keySym) {
                keyCode = specialKeyMap[i+1];
                found = TRUE;
                break;
            }
        }
    }

    if (!found) {
        /* look for char key */
        size_t keyCodeFromDict;
        UniChar ch = (UniChar)keySym;
        CFStringRef charStr = CFStringCreateWithCharacters(kCFAllocatorDefault, &ch, 1);
        CFMutableDictionaryRef keyMap = charKeyMap;
        if(isShiftDown && !isAltGrDown)
            keyMap = charShiftKeyMap;
        if(!isShiftDown && isAltGrDown)
            keyMap = charAltGrKeyMap;
        if(isShiftDown && isAltGrDown)
            keyMap = charShiftAltGrKeyMap;

        if (CFDictionaryGetValueIfPresent(keyMap, charStr, (const void **)&keyCodeFromDict))
            keyCode = keyCodeFromDict;
        else
            /* last resort: use the symbol's utf-16 value, does not support modifiers though */
            unicode = ch;

        CFRelease(charStr);

        if (down && heldKeyCount < (int)(sizeof(heldKeys) / sizeof(heldKeys[0])))
            heldKeys[heldKeyCount++] = (HeldKey){ keySym, keyCode, unicode };
    }

    trackModifier(keySym, down);
    postKey(keyCode, unicode, down);

    pthread_mutex_unlock(&keyMutex);
}

/* Release every key and modifier a client left down, so none stays stuck after it goes. */
static void releaseHeldKeys(void)
{
    pthread_mutex_lock(&keyMutex);
    isShiftDown = isAltGrDown = isCommandDown = isOptionDown = isControlDown = isFnDown = FALSE;
    while (heldKeyCount > 0) {
        HeldKey key = heldKeys[--heldKeyCount];
        postKey(key.keyCode, key.unicode, FALSE);
    }
    for (int i = 0; i < (int)(sizeof(specialKeyMap) / sizeof(int)); i += 2)
        if ((specialKeyMap[i] >= XK_Shift_L && specialKeyMap[i] <= XK_Hyper_R) || specialKeyMap[i] == XK_ISO_Level3_Shift ||
            specialKeyMap[i] == XF86XK_Fn)
            postKey(specialKeyMap[i+1], 0, FALSE);
    pthread_mutex_unlock(&keyMutex);
}

/* Synthesize a mouse event. This is not called on the main thread due to rfbRunEventLoop(..,..,TRUE), but it works. */
void
PtrAddEvent(int buttonMask, int x, int y, rfbClientPtr cl)
{
    CGPoint position;
    CGRect displayBounds = CGDisplayBounds(displayID);
    CGEventRef mouseEvent = NULL;

    undim();

    /* The framebuffer keeps its size when the display's resolution changes, so scale. */
    position.x = displayBounds.origin.x + x * displayBounds.size.width / rfbScreen->width;
    position.y = displayBounds.origin.y + y * displayBounds.size.height / rfbScreen->height;

    /* map buttons 4 5 6 7 to scroll events as per https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#745pointerevent */
    if(buttonMask & (1 << 3))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, 1, 0);
    if(buttonMask & (1 << 4))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, -1, 0);
    if(buttonMask & (1 << 5))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, 0, 1);
    if(buttonMask & (1 << 6))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, 0, -1);

    if (mouseEvent) {
	CGEventPost(kCGHIDEventTap, mouseEvent);
	CFRelease(mouseEvent);
    }
    else {
	/*
	  Use the deprecated CGPostMouseEvent API here as we get a buttonmask plus position which is pretty low-level
	  whereas CGEventCreateMouseEvent is expecting higher-level events. This allows for direct injection of
	  double clicks and drags whereas we would need to synthesize these events for the high-level API.
	 */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	CGPostMouseEvent(position, TRUE, 3,
			 (buttonMask & (1 << 0)) ? TRUE : FALSE,
			 (buttonMask & (1 << 2)) ? TRUE : FALSE,
			 (buttonMask & (1 << 1)) ? TRUE : FALSE);
#pragma clang diagnostic pop
    }
}


/*
  Initialises keyboard handling:
  This creates four keymaps mapping UniChars to keycodes for the current keyboard layout with no shifting modifiers, Shift, Alt-Gr and Shift+Alt-Gr applied, respectively.
 */
rfbBool keyboardInit()
{
    size_t i, keyCodeCount=128;
    TISInputSourceRef currentKeyboard = TISCopyCurrentKeyboardInputSource();
    const UCKeyboardLayout *keyboardLayout;

    if(!currentKeyboard) {
	fprintf(stderr, "Could not get current keyboard info\n");
	return FALSE;
    }

    keyboardLayout = (const UCKeyboardLayout *)CFDataGetBytePtr(TISGetInputSourceProperty(currentKeyboard, kTISPropertyUnicodeKeyLayoutData));

    printf("Found keyboard layout '%s'\n", CFStringGetCStringPtr(TISGetInputSourceProperty(currentKeyboard, kTISPropertyInputSourceID), kCFStringEncodingUTF8));

    charKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);
    charShiftKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);
    charAltGrKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);
    charShiftAltGrKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);

    if(!charKeyMap || !charShiftKeyMap || !charAltGrKeyMap || !charShiftAltGrKeyMap) {
	fprintf(stderr, "Could not create keymaps\n");
	return FALSE;
    }

    /* Loop through every keycode to find the character it is mapping to. */
    for (i = 0; i < keyCodeCount; ++i) {
	UInt32 deadKeyState = 0;
	UniChar chars[4];
	UniCharCount realLength;
	UInt32 m, modifiers[] = {0, kCGEventFlagMaskShift, kCGEventFlagMaskAlternate, kCGEventFlagMaskShift|kCGEventFlagMaskAlternate};

	/* do this for no modifier, shift and alt-gr applied */
	for(m = 0; m < sizeof(modifiers) / sizeof(modifiers[0]); ++m) {
	    UCKeyTranslate(keyboardLayout,
			   i,
			   kUCKeyActionDisplay,
			   (modifiers[m] >> 16) & 0xff,
			   LMGetKbdType(),
			   kUCKeyTranslateNoDeadKeysBit,
			   &deadKeyState,
			   sizeof(chars) / sizeof(chars[0]),
			   &realLength,
			   chars);

	    /* A key that types nothing would leave chars[0] from the previous key. */
	    if (realLength == 0)
		continue;
	    CFStringRef string = CFStringCreateWithCharacters(kCFAllocatorDefault, chars, 1);
	    if(string) {
		switch(modifiers[m]) {
		case 0:
		    CFDictionaryAddValue(charKeyMap, string, (const void *)i);
		    break;
		case kCGEventFlagMaskShift:
		    CFDictionaryAddValue(charShiftKeyMap, string, (const void *)i);
		    break;
		case kCGEventFlagMaskAlternate:
		    CFDictionaryAddValue(charAltGrKeyMap, string, (const void *)i);
		    break;
		case kCGEventFlagMaskShift|kCGEventFlagMaskAlternate:
		    CFDictionaryAddValue(charShiftAltGrKeyMap, string, (const void *)i);
		    break;
		}

		CFRelease(string);
	    }
	}
    }

    CFRelease(currentKeyboard);

    return TRUE;
}


rfbBool
ScreenInit(int argc, char**argv)
{
  int bitsPerSample = 8;
  CGDisplayCount displayCount;
  CGDirectDisplayID displays[32];

  /* grab the active displays */
  CGGetActiveDisplayList(32, displays, &displayCount);
  for (int i=0; i<displayCount; i++) {
      CGRect bounds = CGDisplayBounds(displays[i]);
      printf("Found %s display %d at (%d,%d) and a resolution of %dx%d\n", (CGDisplayIsMain(displays[i]) ? "primary" : "secondary"), i, (int)bounds.origin.x, (int)bounds.origin.y, (int)bounds.size.width, (int)bounds.size.height);
  }
  if(displayNumber < 0) {
      printf("Using primary display as a default\n");
      displayID = CGMainDisplayID();
  } else if (displayNumber < displayCount) {
      printf("Using specified display %d\n", displayNumber);
      displayID = displays[displayNumber];
  } else {
      fprintf(stderr, "Specified display %d does not exist\n", displayNumber);
      return FALSE;
  }


  rfbScreen = rfbGetScreen(&argc,argv,
			   CGDisplayPixelsWide(displayID),
			   CGDisplayPixelsHigh(displayID),
			   bitsPerSample,
			   3,
			   4);
  if(!rfbScreen) {
      rfbErr("Could not init rfbScreen.\n");
      return FALSE;
  }

  rfbScreen->serverFormat.redShift = bitsPerSample*2;
  rfbScreen->serverFormat.greenShift = bitsPerSample*1;
  rfbScreen->serverFormat.blueShift = 0;

  gethostname(rfbScreen->thisHost, 255);

  /* Name the desktop after the Mac, as Sharing settings shows it, unless -desktop gave one. */
  if (strcmp(rfbScreen->desktopName, "LibVNCServer") == 0) {
      NSString *computerName = [[NSHost currentHost] localizedName];
      rfbScreen->desktopName = strdup(computerName.length ? computerName.UTF8String : rfbScreen->thisHost);
  }

  frameBufferOne = malloc(CGDisplayPixelsWide(displayID) * CGDisplayPixelsHigh(displayID) * 4);
  frameBufferTwo = malloc(CGDisplayPixelsWide(displayID) * CGDisplayPixelsHigh(displayID) * 4);

  /* back buffer */
  backBuffer = frameBufferOne;
  /* front buffer */
  rfbScreen->frameBuffer = frameBufferTwo;

  /*
    The real cursor is already captured in the framebuffer. Send clients a
    1x1 fully transparent cursor shape so they hide their local pointer over
    the remote display instead of drawing a second cursor on top of it.
  */
  static char invisibleCursor[] = " ";
  static char invisibleMask[] = " ";
  rfbSetCursor(rfbScreen, rfbMakeXCursor(1, 1, invisibleCursor, invisibleMask));

  rfbScreen->ptrAddEvent = PtrAddEvent;
  rfbScreen->kbdAddEvent = KbdAddEvent;

  capturer = [[ScreenCapturer alloc] initWithDisplay: displayID
                                                        frameHandler:^(CMSampleBufferRef sampleBuffer) {
          rfbClientIteratorPtr iterator;
          rfbClientPtr cl;

           /*
             Copy new frame to back buffer.
           */
          /* Idle frames (nothing changed) and other non-complete ones carry no new content. */
          NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
          NSDictionary *frameInfo = attachments.firstObject;
          if (frameInfo && [frameInfo[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)
              return;
          CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
          if(!pixelBuffer)
              return;

          CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

          /*
            Pixel buffer rows are padded, so bytesPerRow is usually larger than width*4.
            Copy row by row, and never more than the framebuffer holds.
          */
          const uint8_t *src = CVPixelBufferGetBaseAddress(pixelBuffer);
          uint8_t *dst = backBuffer;
          size_t srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
          size_t dstStride = (size_t)rfbScreen->paddedWidthInBytes;
          size_t rows = MIN(CVPixelBufferGetHeight(pixelBuffer), (size_t)rfbScreen->height);
          size_t rowBytes = MIN(CVPixelBufferGetWidth(pixelBuffer) * 4, dstStride);
          static dispatch_once_t logGeometry;
          dispatch_once(&logGeometry, ^{
              fprintf(stderr, "Capture buffer %zux%zu, %zu bytes per row; framebuffer %dx%d, %zu bytes per row\n",
                      CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), srcStride,
                      rfbScreen->width, rfbScreen->height, dstStride);
          });
          if (colourMask) {
              /* BGRA in memory, so 0xAARRGGBB as a little-endian word. */
              for (size_t y = 0; y < rows; y++) {
                  const uint32_t *srcRow = (const uint32_t *)(src + y * srcStride);
                  uint32_t *dstRow = (uint32_t *)(dst + y * dstStride);
                  for (size_t x = 0; x < rowBytes / 4; x++)
                      dstRow[x] = srcRow[x] & colourMask;
              }
          } else {
              for (size_t y = 0; y < rows; y++)
                  memcpy(dst + y * dstStride, src + y * srcStride, rowBytes);
          }

          CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

          /* Lock out client reads. */
          iterator=rfbGetClientIterator(rfbScreen);
          while((cl=rfbClientIteratorNext(iterator))) {
              LOCK(cl->sendMutex);
          }
          rfbReleaseClientIterator(iterator);

          /* Swap framebuffers. */
          if (backBuffer == frameBufferOne) {
              backBuffer = frameBufferTwo;
              rfbScreen->frameBuffer = frameBufferOne;
          } else {
              backBuffer = frameBufferOne;
              rfbScreen->frameBuffer = frameBufferTwo;
          }

          /* The whole frame was copied, so the new front buffer is current; tell clients what changed. */
          markFrameModified(frameInfo, CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer));

          /* Swapping framebuffers finished, reenable client reads. */
          iterator=rfbGetClientIterator(rfbScreen);
          while((cl=rfbClientIteratorNext(iterator))) {
              UNLOCK(cl->sendMutex);
          }
          rfbReleaseClientIterator(iterator);

      } errorHandler:^(NSError *error) {
          fprintf(stderr, "Error: %s\n", [error.description UTF8String]);
          if(error.code == SCStreamErrorUserDeclined) {
              fprintf(stderr, "Could not get screen contents. Allow Screen Recording in 'System Settings'->'Privacy & Security' for the app that started the server (macVNC, or Terminal when run by hand), then restart it.\n");
              exit(EXIT_FAILURE);
          }
          /*
            Anything else, such as the stream stopping when the display is
            reconfigured: keep serving and restart the capture. Exiting would
            also drop the -blank and -lockinput state.
          */
          fprintf(stderr, "Restarting screen capture in 1 second\n");
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
              fullUpdateNeeded = TRUE;
              [capturer startCapture];
          });
      }];
  [capturer startCapture];

  if (ardMode) {
      /* ard.m listens on this port instead, and hands connections to libvncserver. */
      ardPort = rfbScreen->port;
      ardInterface = rfbScreen->listenInterface;
      rfbScreen->port = 0;
      rfbScreen->ipv6port = 0;
      if (rfbScreen->authPasswdData == NULL)
          fprintf(stderr, "-ard: Apple's Screen Sharing needs a password; set one with -passwd or -rfbauth.\n");
  }

  rfbInitServer(rfbScreen);

  return TRUE;
}


/*
  Screen blanking: while at least one client is connected, zero the display's
  gamma so the local panel shows black. Gamma is applied at scan-out, after
  composition, so captured frames are unaffected. macOS restores gamma when
  the process exits, including on a crash or Ctrl-C.
*/
static pthread_mutex_t blankMutex = PTHREAD_MUTEX_INITIALIZER;
static int connectedClients = 0;

static void setScreenBlanked(rfbBool blanked)
{
    CGError err = blanked
        ? CGSetDisplayTransferByFormula(displayID, 0, 0, 1, 0, 0, 1, 0, 0, 1)
        : (CGDisplayRestoreColorSyncSettings(), kCGErrorSuccess);
    if (err != kCGErrorSuccess)
        fprintf(stderr, "Could not %s the screen (CGError %d)\n", blanked ? "blank" : "unblank", err);
}

/*
  Local input lock: while at least one client is connected, event taps drop every
  input event this process did not post itself, so the local keyboard, mouse and
  trackpad do nothing while VNC clients' input still gets through. Two taps,
  because neither place sees everything:
  - a HID-level tap for pointer events, since dropping them any later still lets
    the local cursor move;
  - a session-level tap for keyboard events, which never reach the HID-level tap.
  Keystrokes to an app holding Secure Event Input (a password field, Terminal's
  Secure Keyboard Entry) bypass every tap, so they still get through.
  The taps need the Accessibility and Input Monitoring permissions. If the main
  thread stalls, the system disables the taps and local input returns; if the
  process exits, the taps go with it.
*/
static CFMachPortRef localPointerTap, localKeyboardTap;
static volatile rfbBool localInputLocked = FALSE;

static CGEventRef localInputFilter(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon)
{
    if (type == kCGEventTapDisabledByTimeout) {
        if (localInputLocked)
            CGEventTapEnable(*(CFMachPortRef *)refcon, true);
        return event;
    }
    if (type == kCGEventTapDisabledByUserInput)
        return event;
    /* Events this server posts on behalf of VNC clients carry our pid. */
    if (CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) == getpid())
        return event;
    return NULL;
}

static rfbBool addLocalInputTap(CFMachPortRef *tap, CGEventTapLocation location, CGEventMask mask)
{
    *tap = CGEventTapCreate(location, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, localInputFilter, tap);
    if (!*tap)
        return FALSE;
    CGEventTapEnable(*tap, false);
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, *tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    return TRUE;
}

static rfbBool localInputLockInit(void)
{
    const CGEventMask keyboardMask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
                                     CGEventMaskBit(kCGEventFlagsChanged);

    /* Keyboard events reach a tap only with the Input Monitoring permission. */
    if (!CGPreflightListenEventAccess()) {
        CGRequestListenEventAccess();
        fprintf(stderr, "-lockinput needs the Input Monitoring permission to block the local keyboard. Allow it in 'System Settings'->'Privacy & Security'->'Input Monitoring' for the app that started the server, then restart it.\n");
        return FALSE;
    }
    if (!addLocalInputTap(&localPointerTap, kCGHIDEventTap, kCGEventMaskForAllEvents & ~keyboardMask) ||
        !addLocalInputTap(&localKeyboardTap, kCGSessionEventTap, keyboardMask)) {
        fprintf(stderr, "Could not create the event taps for -lockinput. Allow it in 'System Settings'->'Privacy & Security'->'Accessibility' (called 'Device Control and Data Access' on macOS 27) for the app that started the server (macVNC, or Terminal when run by hand), then restart it.\n");
        return FALSE;
    }
    return TRUE;
}

static void setLocalInputLocked(rfbBool locked)
{
    localInputLocked = locked;
    CGEventTapEnable(localPointerTap, locked);
    CGEventTapEnable(localKeyboardTap, locked);
}

/* Called with blankMutex held, when the first client arrives or the last one leaves. */
static void setClientsActive(rfbBool active)
{
    if (blankScreen)
        setScreenBlanked(active);
    if (lockInput)
        setLocalInputLocked(active);
}

/*
  A display reconfiguration, such as a client changing the resolution, makes
  macOS reload the ColorSync profile, which undoes the blanking, and can disable
  the event taps. Re-apply both when it ends, and check every second as well,
  since the profile can be reloaded after the reconfiguration callback.
*/
static void reapplyClientsActive(void)
{
    pthread_mutex_lock(&blankMutex);
    if (connectedClients > 0) {
        if (blankScreen) {
            CGGammaValue rMin, rMax, rGamma, gMin, gMax, gGamma, bMin, bMax, bGamma;
            if (CGGetDisplayTransferByFormula(displayID, &rMin, &rMax, &rGamma, &gMin, &gMax, &gGamma,
                                              &bMin, &bMax, &bGamma) != kCGErrorSuccess ||
                rMax != 0 || gMax != 0 || bMax != 0)
                setScreenBlanked(TRUE);
        }
        if (lockInput && (!CGEventTapIsEnabled(localPointerTap) || !CGEventTapIsEnabled(localKeyboardTap)))
            setLocalInputLocked(TRUE);
    }
    pthread_mutex_unlock(&blankMutex);
}

/*
  Clients such as Screen Sharing go back to showing their own pointer after the
  display is reconfigured, so send them the invisible cursor shape again.
*/
static void resendCursorShape(void)
{
    rfbClientIteratorPtr iterator = rfbGetClientIterator(rfbScreen);
    rfbClientPtr cl;
    while ((cl = rfbClientIteratorNext(iterator)))
        cl->cursorWasChanged = TRUE;
    rfbReleaseClientIterator(iterator);
}

static void displayReconfigured(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo)
{
    if (flags & kCGDisplayBeginConfigurationFlag)
        return;
    fullUpdateNeeded = TRUE;
    reapplyClientsActive();
    resendCursorShape();
    /* Once more after the capture has had time to restart. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        resendCursorShape();
    });
}

static void clientsActiveWatchdog(CFRunLoopTimerRef timer, void *info)
{
    reapplyClientsActive();
}

/*
  Clipboard sharing. The pasteboard is only touched on the main thread: text from a client is
  written there, and a timer there forwards local copies to the clients. lastPasteboardChange
  is the change count we last wrote or sent, so neither side echoes the other's text back.
*/
static NSInteger lastPasteboardChange;

static void setPasteboardText(NSString *text)
{
    if (text == nil)
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        [pasteboard setString:text forType:NSPasteboardTypeString];
        lastPasteboardChange = pasteboard.changeCount;
    });
}

void macSetPasteboardText(NSString *text)
{
    setPasteboardText(text);
}

/* Password managers mark secrets so that clipboard tools leave them alone (nspasteboard.org). */
static rfbBool pasteboardIsPrivate(NSPasteboard *pasteboard)
{
    NSArray<NSPasteboardType> *types = pasteboard.types;
    return [types containsObject:@"org.nspasteboard.ConcealedType"] || [types containsObject:@"org.nspasteboard.TransientType"];
}

NSString *macCopySharedPasteboardText(void)
{
    __block NSString *text = nil;
    void (^read)(void) = ^{
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        if (!pasteboardIsPrivate(pasteboard)) {
            NSString *s = [pasteboard stringForType:NSPasteboardTypeString];
            if (s.length > 0)
                text = [s copy];
        }
    };
    if ([NSThread isMainThread])
        read();
    else
        dispatch_sync(dispatch_get_main_queue(), read);
    return text;
}

static void clientCutText(char *str, int len, rfbClientPtr cl)
{
    /* Not ARC: this client thread has no autorelease pool, and the block retains the string. */
    NSString *text = [[NSString alloc] initWithBytes:str length:len encoding:NSISOLatin1StringEncoding];
    setPasteboardText(text);
    [text release];
}

static void clientCutTextUTF8(char *str, int len, rfbClientPtr cl)
{
    /* Not ARC: this client thread has no autorelease pool, and the block retains the string. */
    NSString *text = [[NSString alloc] initWithBytes:str length:len encoding:NSUTF8StringEncoding];
    setPasteboardText(text);
    [text release];
}

static void pasteboardWatch(CFRunLoopTimerRef timer, void *info)
{
    @autoreleasepool {
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        NSInteger change = pasteboard.changeCount;
        if (change == lastPasteboardChange)
            return;
        lastPasteboardChange = change;
        if (connectedClients == 0)
            return;
        if (pasteboardIsPrivate(pasteboard))
            return;
        NSString *text = [pasteboard stringForType:NSPasteboardTypeString];
        if (text.length == 0)
            return;
        if (ardMode)
            ardPasteboardChanged();
        NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
        NSData *latin1 = [text dataUsingEncoding:NSISOLatin1StringEncoding allowLossyConversion:YES];
#ifdef LIBVNCSERVER_HAVE_LIBZ
        /* UTF-8 to clients with the Extended Clipboard extension, Latin-1 to the rest. */
        rfbSendServerCutTextUTF8(rfbScreen, (char *)utf8.bytes, (int)utf8.length, (char *)latin1.bytes, (int)latin1.length);
#else
        rfbSendServerCutText(rfbScreen, (char *)latin1.bytes, (int)latin1.length);
#endif
    }
}

/* Called before every framebuffer update, so it wins over what the client last asked for. */
static void applyPictureOptions(rfbClientPtr cl)
{
    /* libvncserver's mapping of the 0-9 JPEG quality levels to libjpeg-turbo's settings. */
    static const int turboQuality[10] = {15, 29, 41, 42, 62, 77, 79, 86, 92, 100};
    static const int turboSubsampling[10] = {1, 1, 1, 2, 2, 2, 0, 0, 0, 0};

    if (rawEncoding)
        cl->preferredEncoding = rfbEncodingRaw;
    if (compressLevel >= 0) {
        cl->zlibCompressLevel = compressLevel;
        cl->tightCompressLevel = compressLevel;
    }
    if (jpegQuality >= 0 && cl->tightQualityLevel >= 0) {
        cl->tightQualityLevel = jpegQuality;
        cl->turboQualityLevel = turboQuality[jpegQuality];
        cl->turboSubsampLevel = turboSubsampling[jpegQuality];
    }
}

static int levelArgument(const char *option, const char *value)
{
    char *end;
    long level = value ? strtol(value, &end, 10) : -1;
    if (!value || *end || level < 0 || level > 9) {
        fprintf(stderr, "%s takes a level from 0 to 9\n", option);
        exit(EXIT_FAILURE);
    }
    return (int)level;
}

/*
  Lock the screen at once, whatever the "require password after sleep" delay:
  macOS's own lock call from the private login framework, which the Lock Screen
  menu item uses, or else its Control-Command-Q shortcut.
*/
static void lockScreen(void)
{
    static int (*lockScreenImmediate)(void);
    static dispatch_once_t lookup;
    dispatch_once(&lookup, ^{
        void *login = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY);
        if (login)
            lockScreenImmediate = (int (*)(void))dlsym(login, "SACLockScreenImmediate");
    });
    if (lockScreenImmediate) {
        lockScreenImmediate();
        return;
    }
    for (int down = 1; down >= 0; down--) {
        CGEventRef key = CGEventCreateKeyboardEvent(eventSource, kVK_ANSI_Q, down);
        CGEventSetFlags(key, kCGEventFlagMaskControl | kCGEventFlagMaskCommand);
        CGEventPost(kCGSessionEventTap, key);
        CFRelease(key);
    }
}

void clientGone(rfbClientPtr cl)
{
    pthread_mutex_lock(&blankMutex);
    if (--connectedClients == 0) {
        releaseHeldKeys();
        if (lockOnDisconnect) {
            lockScreen();
            /* Keep the screen black and local input locked until the lock screen is up. */
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                pthread_mutex_lock(&blankMutex);
                if (connectedClients == 0)
                    setClientsActive(FALSE);
                pthread_mutex_unlock(&blankMutex);
            });
        } else {
            setClientsActive(FALSE);
        }
    }
    pthread_mutex_unlock(&blankMutex);
}

enum rfbNewClientAction newClient(rfbClientPtr cl)
{
  cl->clientGoneHook = clientGone;
  cl->viewOnly = viewOnly;

  pthread_mutex_lock(&blankMutex);
  if (connectedClients++ == 0)
      setClientsActive(TRUE);
  pthread_mutex_unlock(&blankMutex);

  return(RFB_CLIENT_ACCEPT);
}

int main(int argc,char *argv[])
{
  int i;

  for(i=argc-1;i>0;i--)
    if(strcmp(argv[i],"-viewonly")==0) {
      viewOnly=TRUE;
    } else if(strcmp(argv[i],"-blank")==0) {
      blankScreen=TRUE;
    } else if(strcmp(argv[i],"-lockinput")==0) {
      lockInput=TRUE;
    } else if(strcmp(argv[i],"-lockondisconnect")==0) {
      lockOnDisconnect=TRUE;
    } else if(strcmp(argv[i],"-colors")==0) {
      const char *colours = i + 1 < argc ? argv[i+1] : "";
      if(strcmp(colours,"millions")==0)
        colourMask = 0;
      else if(strcmp(colours,"thousands")==0)
        colourMask = 0xFFF8F8F8; /* 5 bits per channel */
      else if(strcmp(colours,"256")==0)
        colourMask = 0xFFE0E0C0; /* 3 bits red and green, 2 blue */
      else {
        fprintf(stderr, "-colors takes millions, thousands or 256\n");
        exit(EXIT_FAILURE);
      }
    } else if(strcmp(argv[i],"-compresslevel")==0) {
      compressLevel = levelArgument(argv[i], i + 1 < argc ? argv[i+1] : NULL);
    } else if(strcmp(argv[i],"-jpegquality")==0) {
      jpegQuality = levelArgument(argv[i], i + 1 < argc ? argv[i+1] : NULL);
    } else if(strcmp(argv[i],"-ard")==0) {
      ardMode = TRUE;
    } else if(strcmp(argv[i],"-rawencoding")==0) {
      rawEncoding = TRUE;
    } else if(strcmp(argv[i],"-display")==0) {
	displayNumber = atoi(argv[i+1]);
    } else if(strcmp(argv[i],"-h") == 0 || strcmp(argv[i],"--help") == 0)  {
        fprintf(stderr, "-viewonly              Do not allow any input\n");
        fprintf(stderr, "-blank                 Black out the local screen while a client is connected\n");
        fprintf(stderr, "-lockinput             Ignore the local keyboard and mouse while a client is connected\n");
        fprintf(stderr, "                       (except keystrokes to a password field or other secure input)\n");
        fprintf(stderr, "-lockondisconnect      Lock the screen when the last client disconnects\n");
        fprintf(stderr, "-display <index>       Only export specified display\n");
        fprintf(stderr, "-colors <depth>        millions (default), thousands or 256: fewer colours, less data\n");
        fprintf(stderr, "-compresslevel <0-9>   Zlib and Tight compression level, instead of the client's\n");
        fprintf(stderr, "-jpegquality <0-9>     Tight JPEG quality, for clients that use JPEG, instead of the client's\n");
        fprintf(stderr, "-rawencoding           Send uncompressed Raw, whatever the client prefers (fast networks)\n");
        fprintf(stderr, "-ard                   Speak Apple's protocol to its Screen Sharing app, for its clipboard;\n");
        fprintf(stderr, "                       other viewers are served as usual\n");
        rfbUsage();
        exit(EXIT_SUCCESS);
    }

  if(!viewOnly && !AXIsProcessTrusted()) {
      fprintf(stderr, "Posting keyboard and mouse input needs Accessibility. Allow it in 'System Settings'->'Privacy & Security'->'Accessibility' (called 'Device Control and Data Access' on macOS 27) for the app that started the server (macVNC, or Terminal when run by hand), then restart it, or use -viewonly.\n");
      exit(1);
  }

  dimmingInit();

  /* Create a private event source for the server. This helps a lot with modifier keys getting stuck on the OS side
     (but does not completely mitigate the issue: For this, we keep track of modifier key state and set it specifically
     for the generated keyboard event in the keyboard event handler). */
  eventSource = CGEventSourceCreate(kCGEventSourceStatePrivate);

  if(!keyboardInit())
      exit(1);

  if(lockInput && !localInputLockInit())
      exit(1);

  if(!ScreenInit(argc,argv))
      exit(1);
  rfbScreen->newClientHook = newClient;
  rfbScreen->setXCutText = clientCutText;
  rfbScreen->setXCutTextUTF8 = clientCutTextUTF8;
  if(rawEncoding || compressLevel >= 0 || jpegQuality >= 0)
      rfbScreen->displayHook = applyPictureOptions;

  rfbRunEventLoop(rfbScreen,-1,TRUE);
  if(ardMode && !ardStart(rfbScreen, ardPort, ardInterface))
      exit(1);

  /*
     The VNC machinery is in the background now and framebuffer updating happens on another thread as well.
     The main thread serves the local input lock's event taps, capture restarts and the watchdog that keeps
     -blank and -lockinput in force across display reconfigurations, and shares the clipboard.
  */
  CGDisplayRegisterReconfigurationCallback(displayReconfigured, NULL);
  CFRunLoopTimerRef watchdog = CFRunLoopTimerCreate(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 1, 1, 0, 0,
                                                    clientsActiveWatchdog, NULL);
  CFRunLoopAddTimer(CFRunLoopGetMain(), watchdog, kCFRunLoopCommonModes);
  lastPasteboardChange = [NSPasteboard generalPasteboard].changeCount;
  CFRunLoopTimerRef clipboard = CFRunLoopTimerCreate(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0,
                                                     pasteboardWatch, NULL);
  CFRunLoopAddTimer(CFRunLoopGetMain(), clipboard, kCFRunLoopCommonModes);
  while(1)
      CFRunLoopRun();

  dimmingShutdown();

  return(0); /* never ... */
}

void serverShutdown(rfbClientPtr cl)
{
  rfbScreenCleanup(rfbScreen);
  dimmingShutdown();
  if (blankScreen)
      setScreenBlanked(FALSE);
  exit(0);
}
