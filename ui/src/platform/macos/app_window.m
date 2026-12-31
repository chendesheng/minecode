#import "macos_bridge.h"

#import <AppKit/AppKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <poll.h>
#import <stdlib.h>
#import <string.h>

@class UiMetalView;
@class UiWindowDelegate;
@class UiMenuTarget;

struct UiMacApp {
    UiMacCallbacks callbacks;
    bool stopped;
    CFRunLoopTimerRef wake_timer;
    UiMenuTarget *menu_target;
};

struct UiMacWindow {
    UiMacApp *app;
    NSWindow *ns_window;
    UiMetalView *view;
    UiWindowDelegate *delegate;
};

static uint8_t convert_mods(NSEventModifierFlags flags) {
    uint8_t mods = 0;
    if (flags & NSEventModifierFlagShift)   mods |= UI_MAC_MOD_SHIFT;
    if (flags & NSEventModifierFlagControl) mods |= UI_MAC_MOD_CTRL;
    if (flags & NSEventModifierFlagOption)  mods |= UI_MAC_MOD_ALT;
    if (flags & NSEventModifierFlagCommand) mods |= UI_MAC_MOD_META;
    return mods;
}

static NSCursor *cursor_for_pointer(uint8_t pointer_id) {
    // Matches `ui.style.Pointer` enum order (verified by comptime checks in backend.zig).
    switch (pointer_id) {
        case 0:  return [NSCursor arrowCursor]; // default
        case 1:  return [NSCursor dragLinkCursor]; // alias
        case 2:  return [NSCursor crosshairCursor]; // cell
        case 3:  return [NSCursor dragCopyCursor]; // copy
        case 4:  return [NSCursor crosshairCursor]; // crosshair
        case 5:  return [NSCursor resizeRightCursor]; // e_resize
        case 6:  return [NSCursor resizeLeftRightCursor]; // ew_resize
        case 7:  return [NSCursor openHandCursor]; // grab
        case 8:  return [NSCursor closedHandCursor]; // grabbing
        case 11: return [NSCursor resizeUpCursor]; // n_resize
        case 14: return [NSCursor operationNotAllowedCursor]; // no_drop
        case 15: return [NSCursor operationNotAllowedCursor]; // not_allowed
        case 16: return [NSCursor resizeUpDownCursor]; // ns_resize
        case 19: return [NSCursor pointingHandCursor]; // pointer
        case 21: return [NSCursor resizeDownCursor]; // s_resize
        case 24: return [NSCursor IBeamCursor]; // text
        case 25: return [NSCursor IBeamCursorForVerticalLayout]; // vertical_text
        case 26: return [NSCursor resizeLeftCursor]; // w_resize
        default: return [NSCursor arrowCursor];
    }
}

static bool is_control_or_nav_keycode(uint16_t kc) {
    switch (kc) {
        case 36:  // Return
        case 48:  // Tab
        case 51:  // Backspace
        case 53:  // Escape
        case 76:  // Keypad Enter
        case 115: // Home
        case 116: // PageUp
        case 117: // Forward Delete
        case 119: // End
        case 121: // PageDown
        case 123: // Left
        case 124: // Right
        case 125: // Down
        case 126: // Up
        case 122: // F1
        case 120: // F2
        case 99:  // F3
        case 118: // F4
        case 96:  // F5
        case 97:  // F6
        case 98:  // F7
        case 100: // F8
        case 101: // F9
        case 109: // F10
        case 103: // F11
        case 111: // F12
            return true;
        default:
            return false;
    }
}

@interface UiMetalView : NSView <NSTextInputClient>
@property (nonatomic, assign) UiMacWindow *owner;
@property (nonatomic, strong) NSTrackingArea *trackingArea;
@property (nonatomic, assign) uint8_t currentPointer;
@property (nonatomic, assign) bool imeEnabled;
@property (nonatomic, assign) NSRect imeCursorRect;
@property (nonatomic, strong) NSMutableString *markedText;
@property (nonatomic, assign) NSRange markedSelectedRange;
@property (nonatomic, assign) bool redrawScheduled;
@property (nonatomic, assign) bool resizingSync;
- (void)scheduleRedraw;
- (void)cancelMarked;
@end

@implementation UiMetalView

- (instancetype)initWithFrame:(NSRect)frame owner:(UiMacWindow *)owner {
    self = [super initWithFrame:frame];
    if (self) {
        _owner = owner;
        _currentPointer = 0;
        _imeEnabled = false;
        _imeCursorRect = NSMakeRect(0, 0, 2, 16);
        _markedText = [[NSMutableString alloc] init];
        _markedSelectedRange = NSMakeRange(0, 0);
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        self.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.opaque = YES;
    layer.contentsScale = self.window ? self.window.backingScaleFactor : [NSScreen mainScreen].backingScaleFactor;
    layer.actions = @{
        @"bounds": [NSNull null],
        @"position": [NSNull null],
        @"contentsScale": [NSNull null],
        @"drawableSize": [NSNull null],
    };
    return layer;
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea) {
        [self removeTrackingArea:self.trackingArea];
    }
    NSTrackingAreaOptions opts = NSTrackingMouseMoved |
                                 NSTrackingMouseEnteredAndExited |
                                 NSTrackingCursorUpdate |
                                 NSTrackingActiveInKeyWindow |
                                 NSTrackingInVisibleRect;
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)cursorUpdate:(NSEvent *)event {
    (void)event;
    [cursor_for_pointer(self.currentPointer) set];
}

- (void)scheduleRedraw {
    if (self.resizingSync || self.redrawScheduled) return;
    self.redrawScheduled = YES;
    __weak UiMetalView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UiMetalView *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.redrawScheduled = NO;
        UiMacWindow *w = strongSelf.owner;
        if (w && w->app && w->app->callbacks.on_redraw) {
            w->app->callbacks.on_redraw(w->app->callbacks.context);
        }
    });
}

- (void)cancelMarked {
    if (self.markedText.length > 0) {
        [self.markedText setString:@""];
        self.markedSelectedRange = NSMakeRange(0, 0);
        [[self inputContext] discardMarkedText];
        if (self.owner && self.owner->app && self.owner->app->callbacks.on_ime_unmark) {
            self.owner->app->callbacks.on_ime_unmark(self.owner->app->callbacks.context);
        }
    }
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self notifyResize];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self notifyResize];
}

- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    ((CAMetalLayer *)self.layer).presentsWithTransaction = YES;
}

- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    ((CAMetalLayer *)self.layer).presentsWithTransaction = NO;
}

- (void)notifyResize {
    UiMacWindow *w = self.owner;
    if (!w || !w->app) return;
    CGFloat scale = self.window ? self.window.backingScaleFactor : [NSScreen mainScreen].backingScaleFactor;
    if (scale <= 0.0) scale = 1.0;
    NSSize bounds = self.bounds.size;
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    CGSize target_size = CGSizeMake(fmax(bounds.width * scale, 1.0), fmax(bounds.height * scale, 1.0));
    BOOL prev_tx = ml.presentsWithTransaction;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (ml.contentsScale != scale) ml.contentsScale = scale;
    if (!CGSizeEqualToSize(ml.drawableSize, target_size)) ml.drawableSize = target_size;
    ml.presentsWithTransaction = YES;
    [CATransaction commit];

    self.resizingSync = true;
    if (w->app->callbacks.on_resize) {
        w->app->callbacks.on_resize(w->app->callbacks.context, (float)bounds.width, (float)bounds.height, (float)scale);
    }
    self.redrawScheduled = NO;
    if (w->app->callbacks.on_redraw) {
        w->app->callbacks.on_redraw(w->app->callbacks.context);
    }
    self.resizingSync = false;
    ml.presentsWithTransaction = self.inLiveResize ? YES : prev_tx;
}

// --- Mouse Events ---

- (void)dispatchMouse:(NSEvent *)event kind:(uint8_t)kind button:(uint8_t)button {
    UiMacWindow *w = self.owner;
    if (!w || !w->app || !w->app->callbacks.on_mouse) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    uint8_t mods = convert_mods(event.modifierFlags);
    uint32_t clicks = (kind == UI_MAC_MOUSE_DOWN || kind == UI_MAC_MOUSE_UP) ? (uint32_t)event.clickCount : 0;
    w->app->callbacks.on_mouse(
        w->app->callbacks.context,
        kind,
        button,
        (float)pt.x,
        (float)pt.y,
        mods,
        clicks,
        0.0f,
        0.0f,
        false
    );
}

- (void)mouseDown:(NSEvent *)event      { [self dispatchMouse:event kind:UI_MAC_MOUSE_DOWN button:UI_MAC_BTN_LEFT]; }
- (void)mouseUp:(NSEvent *)event        { [self dispatchMouse:event kind:UI_MAC_MOUSE_UP   button:UI_MAC_BTN_LEFT]; }
- (void)mouseDragged:(NSEvent *)event   { [self dispatchMouse:event kind:UI_MAC_MOUSE_MOVE button:UI_MAC_BTN_LEFT]; }
- (void)rightMouseDown:(NSEvent *)event { [self dispatchMouse:event kind:UI_MAC_MOUSE_DOWN button:UI_MAC_BTN_RIGHT]; }
- (void)rightMouseUp:(NSEvent *)event   { [self dispatchMouse:event kind:UI_MAC_MOUSE_UP   button:UI_MAC_BTN_RIGHT]; }
- (void)rightMouseDragged:(NSEvent *)ev { [self dispatchMouse:ev    kind:UI_MAC_MOUSE_MOVE button:UI_MAC_BTN_RIGHT]; }
- (void)otherMouseDown:(NSEvent *)event { [self dispatchMouse:event kind:UI_MAC_MOUSE_DOWN button:UI_MAC_BTN_MIDDLE]; }
- (void)otherMouseUp:(NSEvent *)event   { [self dispatchMouse:event kind:UI_MAC_MOUSE_UP   button:UI_MAC_BTN_MIDDLE]; }
- (void)otherMouseDragged:(NSEvent *)ev { [self dispatchMouse:ev    kind:UI_MAC_MOUSE_MOVE button:UI_MAC_BTN_MIDDLE]; }
- (void)mouseMoved:(NSEvent *)event     { [self dispatchMouse:event kind:UI_MAC_MOUSE_MOVE button:UI_MAC_BTN_NONE]; }

- (void)scrollWheel:(NSEvent *)event {
    UiMacWindow *w = self.owner;
    if (!w || !w->app || !w->app->callbacks.on_mouse) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    uint8_t mods = convert_mods(event.modifierFlags);
    bool precise = event.hasPreciseScrollingDeltas;
    // Flip sign so positive delta scrolls down/right (matching browser/DOM WheelEvent).
    float dx = -(float)event.scrollingDeltaX;
    float dy = -(float)event.scrollingDeltaY;
    w->app->callbacks.on_mouse(
        w->app->callbacks.context,
        UI_MAC_MOUSE_WHEEL,
        UI_MAC_BTN_NONE,
        (float)pt.x,
        (float)pt.y,
        mods,
        0,
        dx,
        dy,
        precise
    );
}

// --- Keyboard & IME (NSTextInputClient) ---

- (void)keyDown:(NSEvent *)event {
    UiMacWindow *w = self.owner;
    if (!w || !w->app || !w->app->callbacks.on_key) return;

    uint8_t mods = convert_mods(event.modifierFlags);
    uint16_t kc = event.keyCode;
    bool composing = (self.markedText.length > 0);
    bool has_cmd_or_ctrl = (mods & (UI_MAC_MOD_META | UI_MAC_MOD_CTRL)) != 0;
    bool has_alt = (mods & UI_MAC_MOD_ALT) != 0;
    bool special = is_control_or_nav_keycode(kc);

    // When IME is active (marked text in progress), let NSTextInputContext process
    // every non-Cmd key so Backspace/Return/Arrows/Digits drive the IME candidate box.
    if (composing && !has_cmd_or_ctrl) {
        [self interpretKeyEvents:@[event]];
        return;
    }

    // When a text input owns focus and this is a plain character-producing key
    // without Cmd/Ctrl/Alt, route through interpretKeyEvents: so press-and-hold
    // accents and CJK/Emoji IMEs work natively without double-inserting.
    // Alt-modified keys check DOM keybindings first and fall through below if
    // unconsumed so macOS Option dead-key accents still work.
    if (self.imeEnabled && !has_cmd_or_ctrl && !has_alt && !special) {
        [self interpretKeyEvents:@[event]];
        return;
    }

    NSString *chars = event.charactersIgnoringModifiers ?: @"";
    const char *utf8 = [chars UTF8String];
    size_t utf8_len = utf8 ? strlen(utf8) : 0;
    bool consumed = w->app->callbacks.on_key(
        w->app->callbacks.context,
        false,
        kc,
        mods,
        event.isARepeat,
        composing,
        (const uint8_t *)utf8,
        utf8_len
    );
    if (!consumed && self.imeEnabled && !has_cmd_or_ctrl) {
        [self interpretKeyEvents:@[event]];
    }
}

- (void)keyUp:(NSEvent *)event {
    UiMacWindow *w = self.owner;
    if (!w || !w->app || !w->app->callbacks.on_key) return;
    NSString *chars = event.charactersIgnoringModifiers ?: @"";
    const char *utf8 = [chars UTF8String];
    size_t utf8_len = utf8 ? strlen(utf8) : 0;
    w->app->callbacks.on_key(
        w->app->callbacks.context,
        true,
        event.keyCode,
        convert_mods(event.modifierFlags),
        false,
        self.markedText.length > 0,
        (const uint8_t *)utf8,
        utf8_len
    );
}

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    NSString *str = [string isKindOfClass:[NSAttributedString class]]
        ? [(NSAttributedString *)string string]
        : (NSString *)string;
    [self.markedText setString:@""];
    self.markedSelectedRange = NSMakeRange(0, 0);
    UiMacWindow *w = self.owner;
    if (!w || !w->app || !w->app->callbacks.on_ime_insert) return;
    const char *utf8 = [str UTF8String];
    size_t len = utf8 ? strlen(utf8) : 0;
    w->app->callbacks.on_ime_insert(w->app->callbacks.context, (const uint8_t *)utf8, len);
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    NSString *str = [string isKindOfClass:[NSAttributedString class]]
        ? [(NSAttributedString *)string string]
        : (NSString *)string;
    [self.markedText setString:str ?: @""];
    self.markedSelectedRange = selectedRange;
    UiMacWindow *w = self.owner;
    if (!w || !w->app || !w->app->callbacks.on_ime_marked) return;
    const char *utf8 = [self.markedText UTF8String];
    size_t len = utf8 ? strlen(utf8) : 0;
    w->app->callbacks.on_ime_marked(
        w->app->callbacks.context,
        (const uint8_t *)utf8,
        len,
        (uint32_t)selectedRange.location,
        (uint32_t)selectedRange.length
    );
}

- (void)unmarkText {
    [self.markedText setString:@""];
    self.markedSelectedRange = NSMakeRange(0, 0);
    UiMacWindow *w = self.owner;
    if (w && w->app && w->app->callbacks.on_ime_unmark) {
        w->app->callbacks.on_ime_unmark(w->app->callbacks.context);
    }
}

- (NSRange)selectedRange {
    return NSMakeRange(0, 0);
}

- (NSRange)markedRange {
    if (self.markedText.length == 0) return NSMakeRange(NSNotFound, 0);
    return NSMakeRange(0, self.markedText.length);
}

- (BOOL)hasMarkedText {
    return self.markedText.length > 0;
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range;
    (void)actualRange;
    return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range;
    if (actualRange) *actualRange = NSMakeRange(0, 0);
    NSRect winRect = [self convertRect:self.imeCursorRect toView:nil];
    if (!self.window) return winRect;
    return [self.window convertRectToScreen:winRect];
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    (void)point;
    return 0;
}

- (void)doCommandBySelector:(SEL)selector {
    (void)selector;
    // Navigation/editing commands are handled via DOM keyDown before interpretKeyEvents.
}

@end

@interface UiWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) UiMacWindow *owner;
@end

@interface UiMenuTarget : NSObject
@property (nonatomic, assign) UiMacApp *app;
- (void)handleMenuItem:(NSMenuItem *)sender;
@end

@implementation UiMenuTarget

- (void)handleMenuItem:(NSMenuItem *)sender {
    UiMacApp *app = self.app;
    if (!app || !app->callbacks.on_menu_command) return;
    if (sender.tag > 0) {
        app->callbacks.on_menu_command(app->callbacks.context, (uint32_t)sender.tag);
    }
}

@end

@implementation UiWindowDelegate

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    UiMacWindow *w = self.owner;
    if (w && w->app && w->app->callbacks.on_close) {
        w->app->callbacks.on_close(w->app->callbacks.context);
    }
    return NO;
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    UiMacWindow *w = self.owner;
    if (w && w->app && w->app->callbacks.on_focus) {
        w->app->callbacks.on_focus(w->app->callbacks.context, true);
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    UiMacWindow *w = self.owner;
    if (w && w->view) [w->view cancelMarked];
    if (w && w->app && w->app->callbacks.on_focus) {
        w->app->callbacks.on_focus(w->app->callbacks.context, false);
    }
}

@end

// --- C API ---

UiMacApp *ui_mac_app_create(UiMacCallbacks callbacks) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        UiMacApp *app = (UiMacApp *)calloc(1, sizeof(UiMacApp));
        if (!app) return NULL;
        app->callbacks = callbacks;
        app->stopped = false;
        return app;
    }
}

static void ui_mac_timer_cb(CFRunLoopTimerRef timer, void *info) {
    UiMacApp *app = (UiMacApp *)info;
    if (!app) return;
    if (app->wake_timer == timer) {
        CFRunLoopTimerInvalidate(app->wake_timer);
        CFRelease(app->wake_timer);
        app->wake_timer = NULL;
    }
    if (!app->stopped && app->callbacks.on_wake) {
        app->callbacks.on_wake(app->callbacks.context);
    }
}

void ui_mac_app_cancel_wake_timer(UiMacApp *app) {
    if (!app || !app->wake_timer) return;
    CFRunLoopTimerInvalidate(app->wake_timer);
    CFRelease(app->wake_timer);
    app->wake_timer = NULL;
}

void ui_mac_app_wake_after(UiMacApp *app, uint64_t delay_ms) {
    if (!app || app->stopped) return;
    ui_mac_app_cancel_wake_timer(app);
    CFAbsoluteTime fire_at = CFAbsoluteTimeGetCurrent() + ((double)delay_ms / 1000.0);
    CFRunLoopTimerContext ctx = { 0, app, NULL, NULL, NULL };
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
        kCFAllocatorDefault,
        fire_at,
        0,
        0,
        0,
        ui_mac_timer_cb,
        &ctx
    );
    if (!timer) return;
    app->wake_timer = timer;
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
}

void ui_mac_app_destroy(UiMacApp *app) {
    if (!app) return;
    ui_mac_app_cancel_wake_timer(app);
    if (app->menu_target) {
        app->menu_target.app = NULL;
        app->menu_target = nil;
    }
    free(app);
}

static NSMenuItem *make_cmd_item(NSString *title, NSString *key, NSEventModifierFlags mods, NSInteger tag, id target) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                  action:@selector(handleMenuItem:)
                                           keyEquivalent:key ?: @""];
    if (mods != 0) item.keyEquivalentModifierMask = mods;
    item.tag = tag;
    item.target = target;
    return item;
}

void ui_mac_app_install_default_menu(UiMacApp *app, const char *app_name_utf8) {
    if (!app) return;
    @autoreleasepool {
        if (!app->menu_target) {
            app->menu_target = [[UiMenuTarget alloc] init];
            app->menu_target.app = app;
        }
        id target = app->menu_target;
        NSString *name = app_name_utf8 ? [NSString stringWithUTF8String:app_name_utf8] : @"Minecode";

        NSMenu *mainMenu = [[NSMenu alloc] init];

        // Application menu
        NSMenuItem *appItem = [[NSMenuItem alloc] init];
        [mainMenu addItem:appItem];
        NSMenu *appMenu = [[NSMenu alloc] initWithTitle:name];
        [appMenu addItem:make_cmd_item([NSString stringWithFormat:@"About %@", name], @"", 0, 1, target)];
        [appMenu addItem:[NSMenuItem separatorItem]];
        [appMenu addItem:make_cmd_item(@"Settings...", @",", NSEventModifierFlagCommand, 2, target)];
        [appMenu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *hideItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Hide %@", name]
                                                          action:@selector(hide:)
                                                   keyEquivalent:@"h"];
        [appMenu addItem:hideItem];
        NSMenuItem *hideOthers = [[NSMenuItem alloc] initWithTitle:@"Hide Others"
                                                            action:@selector(hideOtherApplications:)
                                                     keyEquivalent:@"h"];
        hideOthers.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
        [appMenu addItem:hideOthers];
        [appMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Show All"
                                                    action:@selector(unhideAllApplications:)
                                             keyEquivalent:@""]];
        [appMenu addItem:[NSMenuItem separatorItem]];
        [appMenu addItem:make_cmd_item([NSString stringWithFormat:@"Quit %@", name], @"q", NSEventModifierFlagCommand, 3, target)];
        appItem.submenu = appMenu;

        // File menu (leave keyEquivalent empty for context-sensitive editor/workbench shortcuts)
        NSMenuItem *fileItem = [[NSMenuItem alloc] init];
        [mainMenu addItem:fileItem];
        NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
        [fileMenu addItem:make_cmd_item(@"New File", @"", 0, 10, target)];
        [fileMenu addItem:make_cmd_item(@"Save", @"", 0, 11, target)];
        [fileMenu addItem:[NSMenuItem separatorItem]];
        [fileMenu addItem:make_cmd_item(@"Close Editor", @"", 0, 12, target)];
        fileItem.submenu = fileMenu;

        // Edit menu
        NSMenuItem *editItem = [[NSMenuItem alloc] init];
        [mainMenu addItem:editItem];
        NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
        [editMenu addItem:make_cmd_item(@"Undo", @"", 0, 20, target)];
        [editMenu addItem:make_cmd_item(@"Redo", @"", 0, 21, target)];
        [editMenu addItem:[NSMenuItem separatorItem]];
        [editMenu addItem:make_cmd_item(@"Cut", @"", 0, 22, target)];
        [editMenu addItem:make_cmd_item(@"Copy", @"", 0, 23, target)];
        [editMenu addItem:make_cmd_item(@"Paste", @"", 0, 24, target)];
        [editMenu addItem:make_cmd_item(@"Select All", @"", 0, 25, target)];
        [editMenu addItem:[NSMenuItem separatorItem]];
        [editMenu addItem:make_cmd_item(@"Find", @"", 0, 26, target)];
        editItem.submenu = editMenu;

        // View menu
        NSMenuItem *viewItem = [[NSMenuItem alloc] init];
        [mainMenu addItem:viewItem];
        NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
        [viewMenu addItem:make_cmd_item(@"Command Palette...", @"", 0, 30, target)];
        [viewMenu addItem:[NSMenuItem separatorItem]];
        [viewMenu addItem:make_cmd_item(@"Explorer", @"", 0, 31, target)];
        [viewMenu addItem:make_cmd_item(@"Search", @"", 0, 32, target)];
        [viewMenu addItem:[NSMenuItem separatorItem]];
        [viewMenu addItem:make_cmd_item(@"Toggle Primary Side Bar", @"", 0, 33, target)];
        [viewMenu addItem:make_cmd_item(@"Toggle Panel", @"", 0, 34, target)];
        [viewMenu addItem:make_cmd_item(@"Toggle Terminal", @"", 0, 35, target)];
        [viewMenu addItem:make_cmd_item(@"Toggle Zen Mode", @"", 0, 36, target)];
        viewItem.submenu = viewMenu;

        // Window menu
        NSMenuItem *winItem = [[NSMenuItem alloc] init];
        [mainMenu addItem:winItem];
        NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
        [winMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"]];
        [winMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""]];
        winItem.submenu = winMenu;

        [NSApp setMainMenu:mainMenu];
        [NSApp setWindowsMenu:winMenu];
    }
}

void ui_mac_app_run(UiMacApp *app) {
    if (!app) return;
    @autoreleasepool {
        [NSApp finishLaunching];
        [NSApp activateIgnoringOtherApps:YES];
        // Pump NSApp event loop until ui_mac_app_stop() sets app->stopped.
        while (!app->stopped) {
            @autoreleasepool {
                NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                    untilDate:[NSDate distantFuture]
                                                       inMode:NSDefaultRunLoopMode
                                                      dequeue:YES];
                if (event) {
                    [NSApp sendEvent:event];
                    [NSApp updateWindows];
                }
            }
        }
    }
}

void ui_mac_app_stop(UiMacApp *app) {
    if (!app) return;
    app->stopped = true;
    @autoreleasepool {
        NSEvent *dummy = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                            location:NSZeroPoint
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                             subtype:0
                                               data1:0
                                               data2:0];
        [NSApp postEvent:dummy atStart:YES];
    }
}

void ui_mac_app_wake(UiMacApp *app) {
    if (!app) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (app->callbacks.on_wake) {
            app->callbacks.on_wake(app->callbacks.context);
        }
    });
}

uint8_t *ui_mac_clipboard_read(size_t *out_len) {
    if (out_len) *out_len = 0;
    @autoreleasepool {
        NSString *str = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (!str) return NULL;
        const char *utf8 = [str UTF8String];
        if (!utf8) return NULL;
        size_t len = strlen(utf8);
        uint8_t *copy = (uint8_t *)malloc(len);
        if (!copy) return NULL;
        memcpy(copy, utf8, len);
        if (out_len) *out_len = len;
        return copy;
    }
}

bool ui_mac_clipboard_write(const uint8_t *utf8, size_t len) {
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        if (!str) return false;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:str forType:NSPasteboardTypeString];
    }
}

bool ui_mac_open_url(const uint8_t *utf8, size_t len) {
    if (!utf8 || len == 0) return false;
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        if (!str) return false;
        NSURL *url = [NSURL URLWithString:str];
        if (!url || !url.scheme) return false;
        NSString *scheme = [url.scheme lowercaseString];
        if (![scheme isEqualToString:@"http"] &&
            ![scheme isEqualToString:@"https"] &&
            ![scheme isEqualToString:@"mailto"]) {
            return false;
        }
        return [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

void ui_mac_free(void *ptr) {
    free(ptr);
}

// --- Main-Queue FD Readiness (GCD dispatch_source) ---

struct UiMacFdSource {
    int fd;
    bool active;
    void *ctx;
    void (*on_ready)(void *ctx, int16_t revents);
    dispatch_source_t read_src;
    dispatch_source_t write_src;
};

static void ui_mac_fd_arm_read(UiMacFdSource *src) {
    if (src->read_src) return;
    dispatch_source_t ds = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ,
        (uintptr_t)src->fd,
        0,
        dispatch_get_main_queue()
    );
    if (!ds) return;
    dispatch_source_set_event_handler(ds, ^{
        if (!src->active || !src->on_ready) return;
        unsigned long avail = dispatch_source_get_data(ds);
        int16_t revents = (int16_t)(avail == 0 ? (POLLIN | POLLHUP) : POLLIN);
        src->on_ready(src->ctx, revents);
    });
    src->read_src = ds;
    dispatch_resume(ds);
}

static void ui_mac_fd_arm_write(UiMacFdSource *src) {
    if (src->write_src) return;
    dispatch_source_t ds = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_WRITE,
        (uintptr_t)src->fd,
        0,
        dispatch_get_main_queue()
    );
    if (!ds) return;
    dispatch_source_set_event_handler(ds, ^{
        if (!src->active || !src->on_ready) return;
        src->on_ready(src->ctx, (int16_t)POLLOUT);
    });
    src->write_src = ds;
    dispatch_resume(ds);
}

UiMacFdSource *ui_mac_fd_watch(
    int fd,
    bool read_ev,
    bool write_ev,
    void *ctx,
    void (*on_ready)(void *ctx, int16_t revents)
) {
    UiMacFdSource *src = (UiMacFdSource *)calloc(1, sizeof(UiMacFdSource));
    if (!src) return NULL;
    src->fd = fd;
    src->active = true;
    src->ctx = ctx;
    src->on_ready = on_ready;
    if (read_ev) ui_mac_fd_arm_read(src);
    if (write_ev) ui_mac_fd_arm_write(src);
    return src;
}

void ui_mac_fd_update(UiMacFdSource *src, bool read_ev, bool write_ev) {
    if (!src || !src->active) return;
    if (read_ev && !src->read_src) {
        ui_mac_fd_arm_read(src);
    } else if (!read_ev && src->read_src) {
        dispatch_source_cancel(src->read_src);
        src->read_src = nil;
    }
    if (write_ev && !src->write_src) {
        ui_mac_fd_arm_write(src);
    } else if (!write_ev && src->write_src) {
        dispatch_source_cancel(src->write_src);
        src->write_src = nil;
    }
}

void ui_mac_fd_unwatch(UiMacFdSource *src) {
    if (!src) return;
    src->active = false;
    src->on_ready = NULL;
    if (src->read_src) {
        dispatch_source_cancel(src->read_src);
        src->read_src = nil;
    }
    if (src->write_src) {
        dispatch_source_cancel(src->write_src);
        src->write_src = nil;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        free(src);
    });
}

UiMacWindow *ui_mac_window_create(
    UiMacApp *app,
    const char *title_utf8,
    float width_pt,
    float height_pt,
    float min_width_pt,
    float min_height_pt,
    bool resizable
) {
    if (!app) return NULL;
    @autoreleasepool {
        UiMacWindow *win = (UiMacWindow *)calloc(1, sizeof(UiMacWindow));
        if (!win) return NULL;
        win->app = app;

        NSWindowStyleMask mask = NSWindowStyleMaskTitled |
                                 NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskMiniaturizable;
        if (resizable) mask |= NSWindowStyleMaskResizable;

        NSRect frame = NSMakeRect(0, 0, width_pt, height_pt);
        NSWindow *ns_win = [[NSWindow alloc] initWithContentRect:frame
                                                       styleMask:mask
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        ns_win.minSize = NSMakeSize(min_width_pt, min_height_pt);
        ns_win.releasedWhenClosed = NO;
        ns_win.backgroundColor = [NSColor colorWithRed:18.0/255.0 green:18.0/255.0 blue:22.0/255.0 alpha:1.0];
        if (title_utf8) {
            ns_win.title = [NSString stringWithUTF8String:title_utf8];
        }

        UiMetalView *view = [[UiMetalView alloc] initWithFrame:NSMakeRect(0, 0, width_pt, height_pt) owner:NULL];
        UiWindowDelegate *delegate = [[UiWindowDelegate alloc] init];
        delegate.owner = NULL;

        ns_win.contentView = view;
        ns_win.delegate = delegate;
        [ns_win center];
        [ns_win makeKeyAndOrderFront:nil];
        [ns_win makeFirstResponder:view];

        CGFloat scale = ns_win.backingScaleFactor > 0.0 ? ns_win.backingScaleFactor : 1.0;
        NSSize bounds = view.bounds.size;
        CAMetalLayer *ml = (CAMetalLayer *)view.layer;
        ml.contentsScale = scale;
        ml.drawableSize = CGSizeMake(fmax(bounds.width * scale, 1.0), fmax(bounds.height * scale, 1.0));

        win->ns_window = ns_win;
        win->view = view;
        win->delegate = delegate;
        view.owner = win;
        delegate.owner = win;
        return win;
    }
}

void ui_mac_window_destroy(UiMacWindow *win) {
    if (!win) return;
    @autoreleasepool {
        if (win->view) win->view.owner = NULL;
        if (win->delegate) win->delegate.owner = NULL;
        if (win->ns_window) {
            win->ns_window.delegate = nil;
            [win->ns_window close];
        }
        win->view = nil;
        win->delegate = nil;
        win->ns_window = nil;
        free(win);
    }
}

void ui_mac_window_set_title(UiMacWindow *win, const char *title_utf8) {
    if (!win || !win->ns_window || !title_utf8) return;
    @autoreleasepool {
        win->ns_window.title = [NSString stringWithUTF8String:title_utf8];
    }
}

void ui_mac_window_get_metrics(UiMacWindow *win, float *out_w, float *out_h, float *out_scale) {
    float w = 800.0f, h = 600.0f, s = 1.0f;
    if (win && win->view) {
        @autoreleasepool {
            NSSize sz = win->view.bounds.size;
            w = (float)sz.width;
            h = (float)sz.height;
            CGFloat sf = win->ns_window ? win->ns_window.backingScaleFactor : [NSScreen mainScreen].backingScaleFactor;
            if (sf > 0.0) s = (float)sf;
        }
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    if (out_scale) *out_scale = s;
}

void ui_mac_window_request_redraw(UiMacWindow *win) {
    if (!win || !win->view) return;
    [win->view scheduleRedraw];
}

void ui_mac_window_set_cursor(UiMacWindow *win, uint8_t pointer_id) {
    if (!win || !win->view) return;
    if (win->view.currentPointer == pointer_id) return;
    win->view.currentPointer = pointer_id;
    @autoreleasepool {
        [cursor_for_pointer(pointer_id) set];
    }
}

void ui_mac_window_set_ime_enabled(UiMacWindow *win, bool enabled) {
    if (!win || !win->view) return;
    win->view.imeEnabled = enabled;
}

void ui_mac_window_set_ime_cursor_rect(UiMacWindow *win, float x, float y, float w, float h) {
    if (!win || !win->view) return;
    win->view.imeCursorRect = NSMakeRect(x, y, w, h);
}

void ui_mac_window_cancel_ime(UiMacWindow *win) {
    if (!win || !win->view) return;
    [win->view cancelMarked];
}

void *ui_mac_window_metal_layer(UiMacWindow *win) {
    if (!win || !win->view) return NULL;
    return (__bridge void *)win->view.layer;
}
