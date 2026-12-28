// Input on an Apple TV. #included by spevent.m in place of its touch and pointer view (it takes that
// file's names: SPRootViewController, SPInputView, sp_pointer_lock_update, sp_assistive_mouse).
//
// tvOS has no touches, pointer, hover, or edit menu, so nothing hands an app a mouse: this makes one. The
// client's cursor (sp_cursor_view, drawn as on the headset) is moved by the Siri Remote's touch surface, or
// by a Bluetooth mouse through GCMouse, and the events are the same NSEvents spevent.m makes elsewhere:
//
//   Siri Remote                      the game gets
//   a finger on the clickpad         the cursor moves (relative, as a trackpad)
//   click the center                 the left button, held for as long as it's held
//   Play/Pause                       the right button, held for as long as it's held: with a finger moving
//                                    it turns the camera, and with a click held too it runs forward
//   Play/Pause held still for 0.7 s  the tvOS keyboard, for the focused text box (sp_remote_keyboard)
//   click the ring's top or bottom   the scroll wheel (camera zoom, lists)
//   Back                             Escape (the game's menu, or closes a window)
//
// The cursor is up from the first pump, as a Mac's is, and only the client hides it: with a controller the
// client moves it itself (a stick, through CGWarpMouseCursorPosition), and hides it when it wants none.
// On the login and character screens there's a Keyboard button to click (sp_remote_kb_view, spkeyboard.m).
//
// The TV button stays the system's. A hardware keyboard's keys come as UIPresses with a UIKey, as on iPad.
// A game controller is the client's own: it reads GameController itself, so nothing here touches one with
// an extended profile.
//
// The remote is a GCController with a micro profile and no extended one. It's polled from the client's event
// pump, never given handlers, for the reason sptouchpad.m gives: the client sets its own, and an element has
// one slot for each. (Back is the exception: see sp_remote_read.) Without GCSupportsMultipleMicroGamepads in
// the Info.plist tvOS merges every remote into one "Coalesced Remote", which has no ring; with it each is a
// controller of its own, the Control Center's too, so all of them are read.
//
// While the game runs, SPRootViewController (a GCEventViewController) keeps controller and remote events from
// UIKit, or Back and a controller's B would close the app. It does only while its view is the first responder
// (GCEventViewController.h), so the poll sees to that. Before that, and while the keyboard is up, UIKit gets
// them: the launcher's screens are driven by its focus engine. Should UIKit still get the remote in the game,
// as presses and indirect touches on the view, they work the cursor just as well (sp_remote_ui).

#import <GameController/GCEventViewController.h>

static BOOL sp_assistive_mouse(void) {  // an iPhone's
    return NO;
}

static void sp_pointer_lock_update(void) {}  // no system pointer to lock

static void sp_keyboard_focus(BOOL known, CGRect box);  // sphover.m: from the SPKeyboard addon's strip

@interface SPRootViewController : GCEventViewController
@end
@implementation SPRootViewController
@end

static void sp_remote_say(NSString *s) {
    static int logged;
    if (logged++ >= 60) return;
    sp_stub_log([@"remote: " stringByAppendingString:s].UTF8String);
}

// YES: UIKit gets the remote's and controllers' events (its focus engine drives a launcher screen or the
// keyboard). NO: only GameController does, for the game.
static BOOL sp_remote_system = YES;
static void sp_remote_set_system(BOOL system) {
    UIViewController *root = sp_window.rootViewController;
    if (!system && root && !root.view.isFirstResponder) {
        static int tries;
        BOOL ok = [root.view becomeFirstResponder];
        if (tries++ < 3) sp_remote_say([NSString stringWithFormat:@"the game's view wasn't the first responder: %d now", ok]);
    }
    if (system == sp_remote_system) return;
    sp_remote_system = system;
    BOOL routes = [root isKindOfClass:GCEventViewController.class];
    if (routes) ((GCEventViewController *)root).controllerUserInteractionEnabled = system;
    sp_remote_say([NSString stringWithFormat:@"controllers %@ (event controller %d, first responder %d)",
                                             system ? @"drive UIKit" : @"go to the game", routes, root.view.isFirstResponder]);
}

// ---- the emulated pointer

static void sp_remote_show_cursor(void) {
    if (sp_pointer_inside) return;
    sp_pointer_inside = YES;
    static BOOL placed;  // the first time in the middle: 0,0 is a corner, with the cursor's image off the screen
    if (!placed && !sp_mouse_frozen) {
        placed = YES;
        CGSize b = sp_window.rootViewController.view.bounds.size;
        sp_pointer = sp_mouse = sp_from_uikit(CGPointMake(b.width / 2, b.height / 2));
    }
    sp_post(sp_event(SPMouseEntered));
    sp_cursor_update();
    static int logged;
    if (logged++ < 5)
        sp_remote_say([NSString stringWithFormat:@"cursor at %.0f,%.0f: has an image %d, hidden by the game %d", sp_mouse.x, sp_mouse.y,
                                                 sp_cursor_current != nil, sp_cursor_hide_count]);
}

// dx, dy: points, y up. While the cursor is frozen (mouselook) only the deltas matter, so the pointer may
// run off the window; once freed it starts from the cursor again.
static void sp_remote_move(CGFloat dx, CGFloat dy) {
    if (!dx && !dy) return;
    sp_remote_show_cursor();
    if (!sp_mouse_frozen) sp_pointer = sp_mouse;
    CGPoint p = CGPointMake(sp_pointer.x + dx, sp_pointer.y + dy);
    if (!sp_mouse_frozen) p = sp_clamp_to_window(p);
    if (p.x != sp_pointer.x || p.y != sp_pointer.y) sp_mouse_moved_to(p, sp_motion_type(), NO);
}

static BOOL sp_remote_kb_hit(void);  // spkeyboard.m, which has the typing
static void sp_remote_kb_button_update(void);
static BOOL sp_remote_typed;  // a hardware keyboard has typed: it needs no other
static void sp_remote_keyboard(void);

static void sp_remote_button(NSInteger button, BOOL down) {
    // A click on the Keyboard button is its own, not the game's.
    static BOOL on_button;
    if (button == 0 && (down ? sp_remote_kb_hit() : on_button)) {
        on_button = down;
        if (!down) sp_remote_keyboard();
        return;
    }
    if (down) sp_remote_show_cursor();
    if (!sp_mouse_frozen) sp_pointer = sp_mouse;
    sp_mouse_button(button, down, sp_pointer);
}

// lines: up positive, as a wheel's.
static void sp_remote_scroll(CGFloat lines) {
    SPEvent *e = sp_event(SPScrollWheel);
    e->deltaY = lines;
    e->scrollingDeltaY = lines * 10;
    sp_post(e);
}

// Down now and up 50 ms later: both in one pump could read as nothing (sp_touchpad_key).
static void sp_remote_escape(void) {
    unichar esc = 0x1B;
    NSString *chars = [NSString stringWithCharacters:&esc length:1];
    SPEvent *down = sp_event(SPKeyDown);
    down->keyCode = 0x35;
    down->characters = down->charactersIgnoringModifiers = chars;
    sp_post(down);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        SPEvent *up = sp_event(SPKeyUp);
        up->keyCode = 0x35;
        up->characters = up->charactersIgnoringModifiers = chars;
        sp_post(up);
    });
}

// ---- a Bluetooth mouse

static void sp_watch_mouse(GCMouse *m) {
    GCMouseInput *in = m.mouseInput;
    sp_remote_say([NSString stringWithFormat:@"mouse %@: middle %d, %lu auxiliary", m.vendorName, in.middleButton != nil,
                                             (unsigned long)in.auxiliaryButtons.count]);
    in.mouseMovedHandler = ^(GCMouseInput *mi, float dx, float dy) {
        static CGFloat scale;
        if (!scale) scale = getenv("SP_MOUSELOOK_SCALE") ? atof(getenv("SP_MOUSELOOK_SCALE")) : 1;
        if (!sp_remote_system) sp_remote_move(dx * scale, dy * scale);
    };
    NSMutableArray<GCControllerButtonInput *> *buttons = [NSMutableArray arrayWithObject:in.leftButton];
    // By AppKit's number: a mouse with no middle button keeps the auxiliary ones from 3 on.
    void (^watch)(GCControllerButtonInput *, NSInteger) = ^(GCControllerButtonInput *b, NSInteger n) {
        b.pressedChangedHandler = ^(GCControllerButtonInput *input, float v, BOOL pressed) {
            // An up always counts, so a button held as the keyboard opened doesn't stay down.
            if (!sp_remote_system || !pressed) sp_remote_button(n, pressed);
        };
    };
    watch(buttons[0], 0);
    if (in.rightButton) watch(in.rightButton, 1);
    if (in.middleButton) watch(in.middleButton, 2);
    for (NSUInteger i = 0; i < in.auxiliaryButtons.count; i++) watch(in.auxiliaryButtons[i], 3 + i);
    in.scroll.valueChangedHandler = ^(GCControllerDirectionPad *pad, float x, float y) {
        if (y && !sp_remote_system) sp_remote_scroll(y);
    };
}

// ---- the Siri Remote

// The clickpad's finger, -1..1 on each axis and 0,0 with none on it (reportsAbsoluteDpadValues). A sample far
// from the last is a new finger, not a move.
static const float sp_remote_jump = 0.7f;
// A click rolls the thumb a little: the cursor holds still until it has moved this far since the press.
static const float sp_remote_click_slop = 0.12f;
static const NSTimeInterval sp_remote_keyboard_hold = 0.7;

// Points for a move of d (pad units) in dt: about a third of a 1920 pt screen for a slow sweep of the whole
// pad, up to three times that for a fast one, as a trackpad accelerates.
static CGFloat sp_remote_gain(CGFloat d, NSTimeInterval dt) {
    static CGFloat scale;
    if (!scale) scale = getenv("SP_REMOTE_SCALE") ? atof(getenv("SP_REMOTE_SCALE")) : 1;
    CGFloat speed = dt > 0 ? d / dt : 0;  // pads per second
    return 320 * scale * (1 + 2 * fmin(speed / 8, 1));
}

// What a remote says now.
typedef struct {
    BOOL click, play, back, up, down;
    float x, y;  // the finger, 0,0 with none
} sp_remote_input;

typedef struct {
    sp_remote_input was;  // as last sampled
    BOOL touching;
    BOOL held_still;  // Play/Pause went down with nothing else, and hasn't moved
    float slop;
    NSTimeInterval at, play_at, scroll_at;
} sp_remote_state;

static BOOL sp_remote_any(sp_remote_input in) {
    return in.click || in.play || in.back || in.up || in.down || in.x || in.y;
}

// Back: tvOS holds its press while it looks for a gesture, and can then deliver the press and the lift too
// close together for a poll to see (GCMicroGamepad.h), so its presses are counted by a handler too.
static int sp_remote_backs;

static sp_remote_input sp_remote_read(GCController *c) {
    GCMicroGamepad *pad = c.microGamepad;
    if (!pad.reportsAbsoluteDpadValues) pad.reportsAbsoluteDpadValues = YES;
    if (!pad.buttonMenu.pressedChangedHandler)
        pad.buttonMenu.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) {
            if (pressed) sp_remote_backs++;
        };
    // The second-generation remotes' ring, apart from the touch surface; nil on the first and on a merged one.
    GCControllerDirectionPad *ring = c.physicalInputProfile.dpads[GCInputDirectionalCardinalDpad];
    sp_remote_input in = {.play = pad.buttonX.pressed, .back = pad.buttonMenu.pressed, .up = ring.up.pressed, .down = ring.down.pressed,
                          .x = pad.dpad.xAxis.value, .y = pad.dpad.yAxis.value};
    in.click = pad.buttonA.pressed && !in.up && !in.down;
    return in;
}

static void sp_remote_back(NSTimeInterval now) {
    static NSTimeInterval last;  // the poll and the handler both report one press
    if (now - last < 0.25) return;
    last = now;
    sp_remote_escape();
}

static void sp_remote_sample(sp_remote_input in, sp_remote_state *s, NSTimeInterval now) {
    sp_remote_input was = s->was;
    BOOL touching = in.x || in.y;
    if (in.click && !was.click) s->slop = 0;
    if (touching && s->touching) {
        float dx = in.x - was.x, dy = in.y - was.y, d = hypotf(dx, dy);
        if (d < sp_remote_jump) {
            s->slop += d;
            BOOL still = was.click && s->slop < sp_remote_click_slop;
            if (was.play && s->slop > sp_remote_click_slop) s->held_still = NO;
            if (d && !still) {
                CGFloat gain = sp_remote_gain(d, now - s->at);
                sp_remote_move(dx * gain, dy * gain);
            }
        }
    }
    s->touching = touching;
    s->at = now;
    s->was = in;

    if (in.click != was.click) {
        s->held_still = NO;
        sp_remote_button(0, in.click);
    }
    if (in.play != was.play) {
        if (in.play) {
            s->play_at = now;
            s->slop = 0;
            s->held_still = !in.click;
        }
        sp_remote_button(1, in.play);
        // At the lift, as the iPhone's two-finger hold (spevent.m): a still moment in a mouselook that goes on
        // doesn't open it.
        if (!in.play && s->held_still && now - s->play_at >= sp_remote_keyboard_hold) sp_remote_keyboard();
    }
    if (in.back && !was.back) sp_remote_back(now);
    // One notch at the press, then more while it's held.
    BOOL scrolling = was.up || was.down;
    if ((in.up || in.down) && (!scrolling || now >= s->scroll_at)) {
        s->scroll_at = now + (scrolling ? 0.08 : 0.35);
        sp_remote_show_cursor();
        sp_remote_scroll(in.up ? 1 : -1);
    }
}

// Nothing stays down behind the keyboard, or with a remote that went to sleep.
static void sp_remote_release(sp_remote_state *s) {
    if (s->was.click) sp_remote_button(0, NO);
    if (s->was.play) sp_remote_button(1, NO);
    *s = (sp_remote_state){0};
}

// The remote as UIKit reports it (SPInputView's presses and touches), used until GameController has said
// anything: only one of the two gets the remote. A press can begin and end between two polls, so one that began
// since the last (sp_remote_tapped) counts as down for it.
static sp_remote_input sp_remote_ui, sp_remote_tapped;
static BOOL sp_remote_gc_works;

// From -nextEventMatchingMask:… (spevent.m), as sp_touchpad_poll: at most every 4 ms.
static void sp_remote_poll(void) {
    static NSTimeInterval last;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - last < 0.004) return;
    last = now;
    // The game's from its first pump on, unless a screen is up over it (the keyboard).
    if (!sp_window) return;
    sp_remote_set_system(sp_window.rootViewController.presentedViewController != nil);
    sp_remote_show_cursor();
    sp_remote_kb_button_update();
    // By controller, so each keeps its own finger and buttons.
    enum { REMOTES = 4 };
    static __weak GCController *who[REMOTES];
    static sp_remote_state states[REMOTES], ui_state;
    static int backs;
    BOOL seen[REMOTES] = {NO}, pad_a = NO;
    for (GCController *c in GCController.controllers) {
        static NSHashTable<GCController *> *said;
        if (!said) said = [NSHashTable weakObjectsHashTable];
        if (![said containsObject:c]) {
            [said addObject:c];
            sp_remote_say([NSString stringWithFormat:@"%@ (%@), %@, ring %d", c.vendorName, c.productCategory,
                           c.extendedGamepad ? @"a gamepad" : c.microGamepad ? @"a remote" : @"neither",
                           c.physicalInputProfile.dpads[GCInputDirectionalCardinalDpad] != nil]);
        }
        if (c.extendedGamepad) {
            pad_a |= c.extendedGamepad.buttonA.pressed;
            continue;
        }
        if (!c.microGamepad) continue;
        int i = 0;
        while (i < REMOTES && who[i] != c) i++;
        if (i == REMOTES) {  // new: a slot whose remote is gone
            for (i = 0; i < REMOTES && who[i]; i++);
            if (i == REMOTES) continue;
            sp_remote_release(&states[i]);
            who[i] = c;
        }
        seen[i] = YES;
        sp_remote_input in = sp_remote_read(c);
        if (sp_remote_system) {
            sp_remote_release(&states[i]);
            continue;
        }
        if (!sp_remote_gc_works && sp_remote_any(in)) {
            sp_remote_gc_works = YES;
            sp_remote_say([@"input through GameController, from " stringByAppendingString:c.productCategory ?: @"?"]);
        }
        sp_remote_sample(in, &states[i], now);
    }
    for (int i = 0; i < REMOTES; i++)
        if (!seen[i]) sp_remote_release(&states[i]);
    if (backs != sp_remote_backs) {
        backs = sp_remote_backs;
        if (!sp_remote_system) sp_remote_back(now);
    }
    if (sp_remote_system || sp_remote_gc_works) {
        sp_remote_release(&ui_state);
        sp_remote_ui = (sp_remote_input){0};
    } else {
        sp_remote_input in = sp_remote_ui;
        in.click |= sp_remote_tapped.click;
        in.play |= sp_remote_tapped.play;
        in.up |= sp_remote_tapped.up;
        in.down |= sp_remote_tapped.down;
        sp_remote_sample(in, &ui_state, now);
    }
    sp_remote_tapped = (sp_remote_input){0};
    // The client reads a controller itself and clicks with A where its cursor is, so only a click on the
    // Keyboard button is ours. At the lift, or the sheet would get the end of the press.
    static BOOL pad_was, pad_on_button;
    if (pad_a && !pad_was) pad_on_button = !sp_remote_system && sp_remote_kb_hit();
    if (!pad_a && pad_was && pad_on_button && !sp_remote_system) sp_remote_keyboard();
    pad_was = pad_a;
}

// ---- the view

@interface SPInputView : UIView
@end
@implementation SPInputView
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    for (GCMouse *m in GCMouse.mice) sp_watch_mouse(m);
    [NSNotificationCenter.defaultCenter addObserverForName:GCMouseDidConnectNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) { sp_watch_mouse(n.object); }];
    sp_cursor_view = [[UIView alloc] init];
    sp_cursor_view.userInteractionEnabled = NO;
    sp_cursor_view.hidden = YES;
    sp_cursor_view.layer.zPosition = 2000;  // above the client's CAMetalLayer, added to this view's layer later
    [self addSubview:sp_cursor_view];
    return self;
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self becomeFirstResponder];
}

// A hardware keyboard's keys. The remote's own presses have no key: they're UIKit's until the game runs (Back
// on the launcher's error screen leaves the app, as tvOS expects), and the cursor's after (sp_remote_ui).
- (NSSet<UIPress *> *)sp_keys:(NSSet<UIPress *> *)presses down:(BOOL)down {
    NSMutableSet<UIPress *> *rest = [NSMutableSet set];
    for (UIPress *p in presses) {
        if (p.key) {
            sp_remote_typed = YES;
            sp_key(p.key, down);
        } else if (sp_remote_system) [rest addObject:p];
        else [self sp_remote_press:p.type down:down];
    }
    return rest;
}

- (void)sp_remote_press:(UIPressType)type down:(BOOL)down {
    static int logged;
    if (down && logged++ < 5) sp_remote_say([NSString stringWithFormat:@"UIKit press %ld in the game", (long)type]);
    switch (type) {
    case UIPressTypeSelect: sp_remote_ui.click = down; sp_remote_tapped.click |= down; break;
    case UIPressTypePlayPause: sp_remote_ui.play = down; sp_remote_tapped.play |= down; break;
    case UIPressTypeUpArrow: sp_remote_ui.up = down; sp_remote_tapped.up |= down; break;
    case UIPressTypeDownArrow: sp_remote_ui.down = down; sp_remote_tapped.down |= down; break;
    case UIPressTypeMenu:  // counted, as GameController's: a press can end before the poll sees it
        if (down) sp_remote_backs++;
        break;
    default: break;
    }
}

// The finger on the clickpad: an indirect touch, which starts in the middle of the view wherever the finger is,
// so only its moves count. In pad units, half the view to one.
- (void)sp_remote_touch:(UITouch *)t down:(BOOL)down {
    if (t.type != UITouchTypeIndirect || sp_remote_system) return;
    static int logged;
    if (t.phase == UITouchPhaseBegan && logged++ < 3) sp_remote_say(@"UIKit touch in the game");
    CGSize b = self.bounds.size;
    CGPoint p = [t locationInView:self];
    if (!down || b.width <= 0 || b.height <= 0) {
        sp_remote_ui.x = sp_remote_ui.y = 0;
        return;
    }
    sp_remote_ui.x = p.x / (b.width / 2) - 1 ?: 0.0001f;  // 0,0 is no finger
    sp_remote_ui.y = 1 - p.y / (b.height / 2);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self sp_remote_touch:touches.anyObject down:YES];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self sp_remote_touch:touches.anyObject down:YES];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self sp_remote_touch:touches.anyObject down:NO];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self sp_remote_touch:touches.anyObject down:NO];
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSSet<UIPress *> *rest = [self sp_keys:presses down:YES];
    if (rest.count) [super pressesBegan:rest withEvent:event];
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSSet<UIPress *> *rest = [self sp_keys:presses down:NO];
    if (rest.count) [super pressesEnded:rest withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSSet<UIPress *> *rest = [self sp_keys:presses down:NO];
    if (rest.count) [super pressesCancelled:rest withEvent:event];
}
@end
