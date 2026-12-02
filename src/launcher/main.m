/*
  macVNC launcher: a settings window that starts the server in Terminal.

  The server needs Screen Recording, Accessibility and Input Monitoring. macOS
  grants those to the app that starts a process, and an ad-hoc signed app cannot
  reliably hold them, so the server runs in Terminal and uses Terminal's grants.

  Settings persist in user defaults; the password persists in the Keychain and is
  handed to the server as a VNC password file (-rfbauth), never on the command line.
*/

#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#include <rfb/rfbconfig.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <unistd.h>

/* From libvncserver; declared here rather than pulling rfb.h into a Cocoa file. */
extern int rfbEncryptAndStorePasswd(char *passwd, char *fname);

static NSString *const KeychainService = @"macVNC";
static NSString *const KeychainAccount = @"VNC password";

static NSString *const PortKey = @"port";
static NSString *const ViewOnlyKey = @"viewOnly";
static NSString *const BlankKey = @"blankScreen";
static NSString *const LockInputKey = @"lockInput";
static NSString *const LockOnDisconnectKey = @"lockOnDisconnect";
static NSString *const ColoursKey = @"colors";
static NSString *const EncodingKey = @"encoding";
static NSString *const CompressionKey = @"compressLevel";
static NSString *const JpegQualityKey = @"jpegQuality";

#pragma mark - Keychain

static NSString *loadPassword(void)
{
    NSDictionary *query = @{(id)kSecClass: (id)kSecClassGenericPassword,
                            (id)kSecAttrService: KeychainService,
                            (id)kSecAttrAccount: KeychainAccount,
                            (id)kSecReturnData: @YES};
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &data) != errSecSuccess || !data)
        return @"";
    NSString *password = [[NSString alloc] initWithData:(__bridge_transfer NSData *)data encoding:NSUTF8StringEncoding];
    return password ?: @"";
}

static void savePassword(NSString *password)
{
    NSDictionary *query = @{(id)kSecClass: (id)kSecClassGenericPassword,
                            (id)kSecAttrService: KeychainService,
                            (id)kSecAttrAccount: KeychainAccount};
    if (password.length == 0) {
        SecItemDelete((__bridge CFDictionaryRef)query);
        return;
    }
    NSData *data = [password dataUsingEncoding:NSUTF8StringEncoding];
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query,
                                    (__bridge CFDictionaryRef)@{(id)kSecValueData: data});
    if (status == errSecItemNotFound) {
        NSMutableDictionary *item = [query mutableCopy];
        item[(id)kSecValueData] = data;
        SecItemAdd((__bridge CFDictionaryRef)item, NULL);
    }
}

#pragma mark - Helpers

/* Quote a string for a POSIX shell. */
static NSString *shellQuote(NSString *s)
{
    return [NSString stringWithFormat:@"'%@'", [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static NSTextField *label(NSString *text)
{
    NSTextField *field = [NSTextField labelWithString:text];
    field.alignment = NSTextAlignmentRight;
    return field;
}

/* A dropdown of (title, value) pairs; "" is the server's default. Selects the saved value. */
static NSPopUpButton *popUp(NSArray<NSArray<NSString *> *> *items, NSString *savedValue)
{
    NSPopUpButton *button = [NSPopUpButton new];
    for (NSArray<NSString *> *item in items) {
        [button addItemWithTitle:item[0]];
        button.lastItem.representedObject = item[1];
        if ([item[1] isEqualToString:savedValue ?: @""])
            [button selectItem:button.lastItem];
    }
    return button;
}

static NSString *selectedValue(NSPopUpButton *button)
{
    return button.selectedItem.representedObject ?: @"";
}

static NSTextField *note(NSString *text)
{
    NSTextField *field = [NSTextField wrappingLabelWithString:text];
    field.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    field.textColor = NSColor.secondaryLabelColor;
    return field;
}

#pragma mark - App

@interface AppDelegate : NSObject <NSApplicationDelegate>
@end

@implementation AppDelegate {
    NSWindow *_window;
    NSTextField *_portField;
    NSSecureTextField *_passwordField;
    NSButton *_viewOnlyBox, *_blankBox, *_lockInputBox, *_lockOnDisconnectBox;
    NSPopUpButton *_coloursPopUp, *_encodingPopUp, *_compressionPopUp, *_jpegQualityPopUp;
    NSTextField *_statusLabel;
    NSButton *_startButton, *_stopButton;
    NSTimer *_statusTimer;
    NSURL *_supportDir;
}

- (NSURL *)supportFile:(NSString *)name
{
    return [_supportDir URLByAppendingPathComponent:name];
}

- (NSString *)serverPath
{
    return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/macvnc-server"];
}

/* The pid of our server if it is running, else 0. Checks the executable path so a
   reused pid from an unrelated process never reads as running. */
- (pid_t)runningServerPid
{
    NSString *text = [NSString stringWithContentsOfURL:[self supportFile:@"server.pid"] encoding:NSUTF8StringEncoding error:NULL];
    pid_t pid = (pid_t)[text intValue];
    if (pid <= 0 || kill(pid, 0) != 0)
        return 0;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof(path)) <= 0)
        return 0;
    return [@(path) isEqualToString:self.serverPath.stringByResolvingSymlinksInPath] ||
           [@(path) isEqualToString:self.serverPath] ? pid : 0;
}

- (void)updateStatus
{
    pid_t pid = [self runningServerPid];
    _statusLabel.stringValue = pid ? [NSString stringWithFormat:@"Running in Terminal (pid %d)", pid] : @"Stopped";
    _startButton.enabled = !pid;
    _stopButton.enabled = pid != 0;
}

- (void)saveSettings
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setInteger:_portField.integerValue forKey:PortKey];
    [defaults setBool:_viewOnlyBox.state == NSControlStateValueOn forKey:ViewOnlyKey];
    [defaults setBool:_blankBox.state == NSControlStateValueOn forKey:BlankKey];
    [defaults setBool:_lockInputBox.state == NSControlStateValueOn forKey:LockInputKey];
    [defaults setBool:_lockOnDisconnectBox.state == NSControlStateValueOn forKey:LockOnDisconnectKey];
    [defaults setObject:selectedValue(_coloursPopUp) forKey:ColoursKey];
    [defaults setObject:selectedValue(_encodingPopUp) forKey:EncodingKey];
    [defaults setObject:selectedValue(_compressionPopUp) forKey:CompressionKey];
    [defaults setObject:selectedValue(_jpegQualityPopUp) forKey:JpegQualityKey];
    savePassword(_passwordField.stringValue);
}

- (void)showError:(NSString *)message
{
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Could not start the server";
    alert.informativeText = message;
    [alert beginSheetModalForWindow:_window completionHandler:nil];
}

/* Write the VNC password file with owner-only permissions, or remove it when there is no password. */
- (BOOL)writePasswordFile:(NSURL *)url
{
    NSString *password = _passwordField.stringValue;
    if (password.length == 0) {
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
        return YES;
    }
    int fd = open(url.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0)
        return NO;
    fchmod(fd, 0600);
    close(fd);
    return rfbEncryptAndStorePasswd((char *)password.UTF8String, (char *)url.fileSystemRepresentation) == 0;
}

- (void)start:(id)sender
{
    [self saveSettings];

    NSInteger port = _portField.integerValue;
    if (port < 1 || port > 65535) {
        [self showError:@"The port must be a number from 1 to 65535."];
        return;
    }
    NSURL *passwordFile = [self supportFile:@"passwd"];
    if (![self writePasswordFile:passwordFile]) {
        [self showError:@"The password file could not be written."];
        return;
    }

    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:shellQuote(self.serverPath),
                                        @"-rfbport", [NSString stringWithFormat:@"%ld", (long)port], nil];
    if (_passwordField.stringValue.length > 0)
        [args addObjectsFromArray:@[@"-rfbauth", shellQuote(passwordFile.path)]];
    if (_viewOnlyBox.state == NSControlStateValueOn)
        [args addObject:@"-viewonly"];
    if (_blankBox.state == NSControlStateValueOn)
        [args addObject:@"-blank"];
    if (_lockInputBox.state == NSControlStateValueOn)
        [args addObject:@"-lockinput"];
    if (_lockOnDisconnectBox.state == NSControlStateValueOn)
        [args addObject:@"-lockondisconnect"];
    /* The values are fixed strings from the dropdowns, never user text, so no quoting. */
    if (selectedValue(_coloursPopUp).length)
        [args addObjectsFromArray:@[@"-colors", selectedValue(_coloursPopUp)]];
    if ([selectedValue(_encodingPopUp) isEqualToString:@"raw"])
        [args addObject:@"-rawencoding"];
    if (selectedValue(_compressionPopUp).length)
        [args addObjectsFromArray:@[@"-compresslevel", selectedValue(_compressionPopUp)]];
    if (selectedValue(_jpegQualityPopUp).length)
        [args addObjectsFromArray:@[@"-jpegquality", selectedValue(_jpegQualityPopUp)]];

    /*
      The server runs as a child so the script can record its pid and still exit 0
      when it is stopped (Stop, Ctrl-C, or closing the window), which lets Terminal
      close the window. If the server fails by itself its exit status is kept, so
      the window stays open showing the error. The window minimizes itself at once
      (xterm's CSI 2 t) and comes back (CSI 1 t) only when there is an error to show.
    */
    NSString *script = [NSString stringWithFormat:@"#!/bin/sh\n"
                                                   "# Written by the macVNC app each time it starts the server.\n"
                                                   "printf '\\033[2t'\n"
                                                   "%@ &\n"
                                                   "pid=$!\n"
                                                   "echo $pid > %@\n"
                                                   "trap 'kill $pid 2>/dev/null' INT TERM HUP\n"
                                                   "wait $pid; status=$?\n"
                                                   "while kill -0 $pid 2>/dev/null; do wait $pid; status=$?; done\n"
                                                   "case $status in 129|130|143) exit 0 ;; *) printf '\\033[1t'; exit $status ;; esac\n",
                                                   [args componentsJoinedByString:@" "],
                                                   shellQuote([self supportFile:@"server.pid"].path)];
    NSURL *scriptURL = [self supportFile:@"start-server.sh"];
    if ([scriptURL.path rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location != NSNotFound) {
        [self showError:[NSString stringWithFormat:@"Terminal cannot run a script whose path contains a space: %@", scriptURL.path]];
        return;
    }
    NSError *error = nil;
    if (![script writeToURL:scriptURL atomically:YES encoding:NSUTF8StringEncoding error:&error] ||
        ![NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0700} ofItemAtPath:scriptURL.path error:&error]) {
        [self showError:error.localizedDescription];
        return;
    }

    /*
      A .terminal settings file runs the script in a new window that closes when it
      exits cleanly, whatever the user's own profile does. Terminal splits its
      command on spaces and ignores quotes, hence the space-free runtime folder.
    */
    NSDictionary *settings = @{@"type": @"Window Settings",
                               @"name": @"macVNC server",
                               @"CommandString": scriptURL.path,
                               @"RunCommandAsShell": @YES,
                               @"shellExitAction": @1, /* close if the shell exited cleanly */
                               @"ProfileCurrentVersion": @2.07};
    NSURL *settingsURL = [self supportFile:@"macVNC server.terminal"];
    if (![settings writeToURL:settingsURL error:&error]) {
        [self showError:error.localizedDescription];
        return;
    }

    NSURL *terminal = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.Terminal"];
    [NSWorkspace.sharedWorkspace openURLs:@[settingsURL]
                     withApplicationAtURL:terminal
                            configuration:[NSWorkspaceOpenConfiguration configuration]
                        completionHandler:^(NSRunningApplication *app, NSError *openError) {
        if (openError)
            dispatch_async(dispatch_get_main_queue(), ^{ [self showError:openError.localizedDescription]; });
    }];
}

- (void)stop:(id)sender
{
    pid_t pid = [self runningServerPid];
    if (pid)
        kill(pid, SIGTERM);
    [self updateStatus];
}

- (void)buildMenu
{
    NSMenu *mainMenu = [NSMenu new];

    NSMenuItem *appItem = [mainMenu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    NSMenu *appMenu = [NSMenu new];
    [appMenu addItemWithTitle:@"Quit macVNC" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    /* Without an Edit menu, Cmd-V and friends do nothing in the text fields. */
    NSMenuItem *editItem = [mainMenu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;

    NSApp.mainMenu = mainMenu;
}

- (void)buildWindow
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;

    _portField = [NSTextField textFieldWithString:[NSString stringWithFormat:@"%ld", (long)[defaults integerForKey:PortKey]]];
    NSNumberFormatter *portFormatter = [NSNumberFormatter new];
    portFormatter.minimum = @1;
    portFormatter.maximum = @65535;
    portFormatter.allowsFloats = NO;
    portFormatter.usesGroupingSeparator = NO;
    _portField.formatter = portFormatter;
    [_portField.widthAnchor constraintEqualToConstant:80].active = YES;

    _passwordField = [NSSecureTextField new];
    _passwordField.stringValue = loadPassword();
    _passwordField.placeholderString = @"Required for Apple's Screen Sharing";
    [_passwordField.widthAnchor constraintEqualToConstant:240].active = YES;

    _viewOnlyBox = [NSButton checkboxWithTitle:@"View only (ignore clients' keyboard and mouse)" target:nil action:nil];
    _blankBox = [NSButton checkboxWithTitle:@"Black out this screen while a client is connected" target:nil action:nil];
    _lockInputBox = [NSButton checkboxWithTitle:@"Lock this Mac's keyboard and mouse while a client is connected" target:nil action:nil];
    _viewOnlyBox.state = [defaults boolForKey:ViewOnlyKey] ? NSControlStateValueOn : NSControlStateValueOff;
    _blankBox.state = [defaults boolForKey:BlankKey] ? NSControlStateValueOn : NSControlStateValueOff;
    _lockInputBox.state = [defaults boolForKey:LockInputKey] ? NSControlStateValueOn : NSControlStateValueOff;
    _lockOnDisconnectBox = [NSButton checkboxWithTitle:@"Lock this Mac when the last client disconnects" target:nil action:nil];
    _lockOnDisconnectBox.state = [defaults boolForKey:LockOnDisconnectKey] ? NSControlStateValueOn : NSControlStateValueOff;

    _coloursPopUp = popUp(@[@[@"Millions (full colour)", @""],
                            @[@"Thousands", @"thousands"],
                            @[@"256 colours", @"256"]], [defaults stringForKey:ColoursKey]);
    _encodingPopUp = popUp(@[@[@"Client's choice", @""],
                             @[@"Raw (uncompressed, for fast networks)", @"raw"]], [defaults stringForKey:EncodingKey]);
    NSMutableArray *levels = [NSMutableArray arrayWithObject:@[@"Client's choice", @""]];
    for (int level = 0; level <= 9; level++) {
        NSString *title = level == 0 ? @"0 – none" : level == 1 ? @"1 – fastest" : level == 9 ? @"9 – smallest"
                                                                                  : [NSString stringWithFormat:@"%d", level];
        [levels addObject:@[title, [NSString stringWithFormat:@"%d", level]]];
    }
    _compressionPopUp = popUp(levels, [defaults stringForKey:CompressionKey]);
    _jpegQualityPopUp = popUp(@[@[@"Client's choice", @""],
                                @[@"Low", @"2"],
                                @[@"Medium", @"5"],
                                @[@"High", @"8"],
                                @[@"Best", @"9"]], [defaults stringForKey:JpegQualityKey]);

    _statusLabel = [NSTextField labelWithString:@""];

    NSView *none = NSGridCell.emptyContentView;
    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[label(@"Port:"), _portField],
        @[label(@"Password:"), _passwordField],
        @[none, note(@"VNC uses only the first 8 characters. Stored in your Keychain.")],
        @[label(@"Options:"), _viewOnlyBox],
        @[none, _blankBox],
        @[none, _lockInputBox],
        @[none, _lockOnDisconnectBox],
        @[label(@"Colours:"), _coloursPopUp],
        @[label(@"Encoding:"), _encodingPopUp],
        @[label(@"Compression:"), _compressionPopUp],
        @[label(@"JPEG quality:"), _jpegQualityPopUp],
        @[none, note(@"Compression applies to Zlib and Tight, JPEG quality to Tight when the client uses JPEG. "
                      "Raw ignores both. The client still picks the encoding unless Raw is set.")],
        @[label(@"Status:"), _statusLabel],
    ]];
    grid.rowSpacing = 12;
    grid.columnSpacing = 12;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [grid rowAtIndex:2].topPadding = -4;
    [grid rowAtIndex:7].topPadding = 8;   /* picture options, a group of their own */
    [grid rowAtIndex:11].topPadding = -4;
    [[grid cellAtColumnIndex:1 rowIndex:11].contentView.widthAnchor constraintEqualToConstant:380].active = YES;

    _startButton = [NSButton buttonWithTitle:@"Start Server" target:self action:@selector(start:)];
    _startButton.keyEquivalent = @"\r";
    _stopButton = [NSButton buttonWithTitle:@"Stop Server" target:self action:@selector(stop:)];
    /* Footer: version on the left, buttons on the right. The bundle version is the git commit. */
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *version = info[@"CFBundleShortVersionString"] ?: @"";
    NSString *commit = info[@"CFBundleVersion"];
    if (commit.length)
        version = [NSString stringWithFormat:@"%@ (%@)", version, commit];
    NSTextField *versionLabel = note([NSString stringWithFormat:@"macVNC %@ · LibVNCServer %s",
                                      version, LIBVNCSERVER_PACKAGE_VERSION]);
    versionLabel.selectable = YES;
    NSStackView *buttons = [NSStackView new];
    [buttons addView:versionLabel inGravity:NSStackViewGravityLeading];
    [buttons addView:_stopButton inGravity:NSStackViewGravityTrailing];
    [buttons addView:_startButton inGravity:NSStackViewGravityTrailing];

    NSTextField *permissions = note(@"The server runs in a Terminal window, using Terminal's permissions in System Settings → "
                                    "Privacy & Security: Screen Recording always; Accessibility unless View only; "
                                    "Input Monitoring to lock the keyboard. Keystrokes to Terminal or a password field "
                                    "are never locked.");
    const CGFloat margin = 36;
    [permissions.widthAnchor constraintEqualToConstant:500].active = YES;

    NSStackView *stack = [NSStackView stackViewWithViews:@[grid, permissions, buttons]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 24;
    [stack setCustomSpacing:28 afterView:permissions];
    [buttons.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor].active = YES;
    [buttons.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor].active = YES;

    /* Pin the stack inside a plain view with the margin on every side, and size the
       window to fit it, so nothing can squeeze the margins. */
    NSView *content = [NSView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:margin],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-margin],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:margin],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-margin],
    ]];

    _window = [[NSWindow alloc] initWithContentRect:NSZeroRect
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = @"macVNC";
    _window.contentView = content;
    [_window setContentSize:content.fittingSize];
    _window.releasedWhenClosed = NO;
    [_window center];
    [_window makeKeyAndOrderFront:nil];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    [NSUserDefaults.standardUserDefaults registerDefaults:@{PortKey: @5900}];

    /* Runtime files only (script, password file, pid); settings live in defaults and the Keychain.
       The per-user temporary folder has no spaces in its path, which Terminal's command needs. */
    _supportDir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"macVNC"] isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:_supportDir withIntermediateDirectories:YES
                                            attributes:@{NSFilePosixPermissions: @0700} error:NULL];

    [self buildMenu];
    [self buildWindow];
    [self updateStatus];
    _statusTimer = [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(updateStatus) userInfo:nil repeats:YES];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
    [self saveSettings];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender
{
    return YES;
}

@end

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        AppDelegate *delegate = [AppDelegate new];
        app.delegate = delegate;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        [app run];
    }
    return 0;
}
