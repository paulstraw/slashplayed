// On-screen controller (iPhone and iPad): GameController's GCVirtualController, the system's own touch
// thumbsticks and buttons drawn over the game. To the client it is one more connected GCController with an
// extended gamepad, read exactly like a Bluetooth one (the client reads controllers itself, through the
// system's GameController), so its gamepad mode moves with the left stick and turns the camera with the
// right. The client is in this process, which is what lets a virtual controller reach it: iOS doesn't let
// another app present itself as a controller.
// #included at the end of the generated libspAppKit.m (gen_stubs.py EXTRA_INCLUDES), after spuikit.m, whose
// scene window it waits for, and spevent.m, whose pump calls sp_vpad_poll.
//
// Off unless the start screen's Settings > Touch > On-Screen Controller picks Sticks (1), Sticks and
// Buttons (2), Left Stick Only (3, for moving while a finger drag on the game still turns the camera), or
// Left Stick and Jump (4: Left Stick Only and a jump button of our own, below, that can be moved):
// NSUserDefaults "sp_virtual_controller" (apps/client/spsettings.swift, same literal);
// $SP_VIRTUAL_CONTROLLER (0 to 4) overrides it for dev runs. Read once, at the game's start: the setting
// applies from the next game started. With it on, the launcher seeds GamePadEnable 1 in Config.wtf
// (launcher.m's virtual_controller_seed), since Classic Era's gamepad mode is off until it's set.
//
// Touches on the controller's elements go to it, not to the game; the rest of the screen still clicks and
// drags as before (spevent.m). Where the system draws the elements is its own choice: the left stick bottom
// left, the right stick (and the buttons, with them) bottom right. With the left stick only, the bottom right is
// left to the game.
//
// The jump button (Left Stick and Jump): the system draws its buttons where it likes, so this one is a
// view of ours over the game, which presses Space (the game's Jump key unless rebound) while a finger is
// on it: a tap jumps, a hold swims or flies up. Held still for a second, it turns gold and can then be
// dragged anywhere; where it's let go is kept (NSUserDefaults "sp_jump_pos", the center as fractions of
// the view) for the next game.

#if TARGET_OS_IOS && !TARGET_OS_VISION

static void sp_vpad_say(NSString *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] virtual controller: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] virtual controller: %s\n", s.UTF8String);
}

static NSInteger sp_vpad_mode(void) {
    const char *env = getenv("SP_VIRTUAL_CONTROLLER");
    NSInteger mode = env ? atoi(env) : [NSUserDefaults.standardUserDefaults integerForKey:@"sp_virtual_controller"];
    return mode >= 1 && mode <= 4 ? mode : 0;
}

// Left Stick Only and Left Stick and Jump: no right stick, so a finger's drag on the game is the camera.
static BOOL sp_vpad_left_only(NSInteger mode) { return mode == 3 || mode == 4; }

static GCVirtualController *sp_vpad;  // kept for the session: released, it disconnects
static NSInteger sp_vpad_on;          // the mode connected (0: none)
static NSTimeInterval sp_vpad_moved_at;  // when a stick was last pushed (sp_vpad_poll)

// Whether a finger landing at u (UIKit, in a view of that size) only taps: in the square around a stick
// (below), or, with both sticks on (the right one turns the camera), anywhere while a stick is pushed or
// was a moment ago: a finger landing then is nearly always a stray touch, and its drag would turn the
// camera on top of the stick. With Left Stick Only a finger's drag is the camera, so only the square.
static BOOL sp_vpad_near_stick(CGPoint u, CGSize bounds);
static BOOL sp_vpad_finger_still(CGPoint u, CGSize bounds) {
    if (!sp_vpad_on) return NO;
    if (!sp_vpad_left_only(sp_vpad_on) && NSProcessInfo.processInfo.systemUptime - sp_vpad_moved_at < 0.4) return YES;
    return sp_vpad_near_stick(u, bounds);
}

// How long a new finger's movement isn't sent (spevent.m's touchesMoved:), with the controller on:
// NSUserDefaults "sp_vpad_settle" in seconds (0 turns it off, at most 0.3); 0.12 by default.
static NSTimeInterval sp_vpad_settle(void) {
    if (!sp_vpad_on) return 0;
    static double settle = -1;
    if (settle < 0) {
        id v = [NSUserDefaults.standardUserDefaults objectForKey:@"sp_vpad_settle"];
        settle = v ? fmin(fmax([v doubleValue], 0), 0.3) : 0.12;
    }
    return settle;
}

// The area around each stick where a finger that lands only taps (spevent.m's touchesBegan:): the bottom
// corner square the system draws the stick in, its side this share of the screen's height. The system
// places the sticks itself and doesn't say where, so this is a generous square around where it puts
// them. NSUserDefaults "sp_vpad_guard" (0 turns it off, else 0.2 to 0.8) sets the share; 0.5 by default.
static BOOL sp_vpad_near_stick(CGPoint u, CGSize bounds) {
    if (!sp_vpad_on || bounds.height <= 0) return NO;
    static double share = -1;
    if (share < 0) {
        id v = [NSUserDefaults.standardUserDefaults objectForKey:@"sp_vpad_guard"];
        share = v ? [v doubleValue] : 0.5;
        if (share != 0) share = fmin(fmax(share, 0.2), 0.8);
    }
    if (share == 0) return NO;
    CGFloat side = bounds.height * share;
    if (u.y < bounds.height - side) return NO;
    if (u.x <= side) return YES;                                   // the left stick
    return !sp_vpad_left_only(sp_vpad_on) && u.x >= bounds.width - side;  // the right one (not with the left only)
}

static void sp_vpad_connect(NSInteger mode) {
    NSMutableSet<NSString *> *elements = [NSMutableSet setWithObject:GCInputLeftThumbstick];
    if (!sp_vpad_left_only(mode)) [elements addObject:GCInputRightThumbstick];
    // A (jump), B, X, Y: the game's default gamepad bindings put the most used actions on them.
    if (mode == 2) [elements addObjectsFromArray:@[GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY]];
    GCVirtualControllerConfiguration *config = [[GCVirtualControllerConfiguration alloc] init];
    config.elements = elements;
    sp_vpad = [GCVirtualController virtualControllerWithConfiguration:config];
    [sp_vpad connectWithReplyHandler:^(NSError *error) {
        if (error) {
            sp_vpad_say([NSString stringWithFormat:@"couldn't connect: %@", error.localizedDescription]);
            sp_vpad = nil;
            return;
        }
        sp_vpad_on = mode;
        sp_vpad_say(mode == 2 ? @"on: sticks and buttons" : mode == 3 ? @"on: left stick only"
                    : mode == 4 ? @"on: left stick and jump" : @"on: sticks");
    }];
}

// ---- the jump button

enum { SP_KEY_SPACE = 0x31 };
static const CGFloat sp_jump_size = 64;
static const NSTimeInterval sp_jump_hold = 1.0;  // held still this long, it can be dragged
static NSString *const sp_jump_pos_key = @"sp_jump_pos";

static void sp_jump_key(BOOL down) {
    SPEvent *e = sp_event(down ? SPKeyDown : SPKeyUp);
    e->keyCode = SP_KEY_SPACE;
    e->characters = e->charactersIgnoringModifiers = @" ";
    sp_post(e);
}

@interface SPJumpButton : UIView {
@public
    BOOL down, movable, moving;
    CGPoint start, grab;  // where the finger landed, and its offset from the button's center
    NSUInteger touchID;   // which press the hold timer belongs to
    UIImageView *arrow;
}
@end

// Full size over the game, passing every touch through but the button's.
@interface SPJumpLayer : UIView {
@public
    SPJumpButton *button;
}
- (CGPoint)clamp:(CGPoint)c;
@end

static SPJumpLayer *sp_jump_layer;

@implementation SPJumpButton
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.multipleTouchEnabled = NO;
    self.layer.cornerRadius = sp_jump_size / 2;
    self.layer.borderWidth = 2;
    arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:26 weight:UIImageSymbolWeightBold]]];
    arrow.tintColor = UIColor.whiteColor;
    arrow.center = CGPointMake(sp_jump_size / 2, sp_jump_size / 2);
    [self addSubview:arrow];
    [self paint];
    return self;
}

- (void)paint {
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:down ? 0.55 : 0.35];
    self.layer.borderColor = (movable ? [UIColor colorWithRed:1 green:0.8 blue:0.2 alpha:1]
                                      : [UIColor colorWithWhite:1 alpha:down ? 0.9 : 0.6]).CGColor;
    arrow.alpha = down ? 1 : 0.8;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    start = [t locationInView:self.superview];
    grab = CGPointMake(start.x - self.center.x, start.y - self.center.y);
    down = YES;
    movable = moving = NO;
    sp_jump_key(YES);
    [self paint];
    NSUInteger me = ++touchID;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sp_jump_hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->touchID != me || !self->down) return;
        self->movable = YES;  // still held: a drag from here moves it
        [self paint];
    });
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [touches.anyObject locationInView:self.superview];
    if (!moving) {
        if (!movable || hypot(p.x - start.x, p.y - start.y) < 10) return;
        moving = YES;
        sp_jump_key(NO);  // a move, not a jump: Space goes up
    }
    self.center = [(SPJumpLayer *)self.superview clamp:CGPointMake(p.x - grab.x, p.y - grab.y)];
}

- (void)lift {
    if (moving) {
        CGSize b = self.superview.bounds.size;
        if (b.width > 0 && b.height > 0)
            [NSUserDefaults.standardUserDefaults setObject:@[@(self.center.x / b.width), @(self.center.y / b.height)]
                                                    forKey:sp_jump_pos_key];
        sp_vpad_say(@"jump button moved");
    } else {
        sp_jump_key(NO);
    }
    touchID++;
    down = movable = moving = NO;
    [self paint];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self lift]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self lift]; }
@end

@implementation SPJumpLayer
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return v == self ? nil : v;
}

// A center that keeps the whole button on screen.
- (CGPoint)clamp:(CGPoint)c {
    CGFloat r = sp_jump_size / 2, w = self.bounds.size.width, h = self.bounds.size.height;
    return CGPointMake(fmin(fmax(c.x, r), fmax(r, w - r)), fmin(fmax(c.y, r), fmax(r, h - r)));
}

// Where it was left, or by default the bottom right corner, where the system would draw its A button.
- (void)layoutSubviews {
    [super layoutSubviews];
    if (button->down) return;
    CGSize b = self.bounds.size;
    CGPoint c = CGPointMake(b.width - sp_jump_size * 1.4, b.height - sp_jump_size * 1.4);
    NSArray *pos = [NSUserDefaults.standardUserDefaults arrayForKey:sp_jump_pos_key];
    if (pos.count == 2 && [pos[0] isKindOfClass:NSNumber.class] && [pos[1] isKindOfClass:NSNumber.class])
        c = CGPointMake([pos[0] doubleValue] * b.width, [pos[1] doubleValue] * b.height);
    button.center = [self clamp:c];
}
@end

static void sp_jump_attach(void) {
    UIView *host = sp_window.rootViewController.view;
    if (!host || sp_jump_layer) return;
    sp_jump_layer = [[SPJumpLayer alloc] initWithFrame:host.bounds];
    sp_jump_layer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sp_jump_layer.layer.zPosition = 1500;  // over the look highlights (1000), under the cursor (2000)
    SPJumpButton *b = [[SPJumpButton alloc] initWithFrame:CGRectMake(0, 0, sp_jump_size, sp_jump_size)];
    sp_jump_layer->button = b;
    [sp_jump_layer addSubview:b];
    [host addSubview:sp_jump_layer];
    sp_vpad_say(@"jump button on");
}

// From -nextEventMatchingMask:… (spevent.m). The controller attaches its view to the key window, so it
// waits for the scene's window (spuikit.m's sp_window) to be key; then it's made once.
static void sp_vpad_poll(void) {
    static BOOL done;
    if (done) {
        // Is a stick pushed? (Once an event pump: a read of two values.)
        GCExtendedGamepad *pad = sp_vpad_on ? sp_vpad.controller.extendedGamepad : nil;
        if (pad) {
            float lx = pad.leftThumbstick.xAxis.value, ly = pad.leftThumbstick.yAxis.value;
            float rx = pad.rightThumbstick.xAxis.value, ry = pad.rightThumbstick.yAxis.value;
            if (lx * lx + ly * ly > 0.02f || rx * rx + ry * ry > 0.02f)
                sp_vpad_moved_at = NSProcessInfo.processInfo.systemUptime;
        }
        return;
    }
    if (!sp_window || !sp_window.isKeyWindow) return;
    done = YES;
    NSInteger mode = sp_vpad_mode();
    if (!mode) return;
    sp_vpad_connect(mode);
    if (mode == 4) sp_jump_attach();
}

#else

static void sp_vpad_poll(void) {}  // visionOS has no virtual controller: a controller is a real one there
static BOOL sp_vpad_finger_still(CGPoint u, CGSize bounds) { return NO; }
static NSTimeInterval sp_vpad_settle(void) { return 0; }

#endif
