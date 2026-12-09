/*
  Apple Screen Sharing compatibility (-ard). See docs/apple-screen-sharing.md for the protocol.
*/
#ifndef MACVNC_ARD_H
#define MACVNC_ARD_H

#import <Foundation/Foundation.h>
#include <rfb/rfb.h>

/*
  Listen on port (all interfaces, or only iface when it is not INADDR_ANY) in place of
  libvncserver, which must not listen itself. Each connection is greeted as an Apple server:
  Screen Sharing is translated, any other viewer is handed to libvncserver unchanged.
*/
rfbBool ardStart(rfbScreenInfoPtr screen, int port, in_addr_t iface);

/* The local clipboard has new text to share. Called on the main thread. */
void ardPasteboardChanged(void);

/* Provided by mac.m. Both may be called from any thread. */
NSString *macCopySharedPasteboardText(void); /* retained, or nil when there is nothing to share */
void macSetPasteboardText(NSString *text);

#endif
