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
// Buttons (2), or Left Stick Only (3, for moving while a finger drag on the game still turns the camera):
// NSUserDefaults "sp_virtual_controller" (apps/client/spsettings.swift, same literal);
// $SP_VIRTUAL_CONTROLLER (0 to 3) overrides it for dev runs. Read once, at the game's start: the setting
// applies from the next game started. With it on, the launcher seeds GamePadEnable 1 in Config.wtf
// (launcher.m's virtual_controller_seed), since Classic Era's gamepad mode is off until it's set.
//
// Touches on the controller's elements go to it, not to the game; the rest of the screen still clicks and
// drags as before (spevent.m). Where the system draws the elements is its own choice: the left stick bottom
// left, the right stick (and the buttons, with them) bottom right. With the left stick only, the bottom right is
// left to the game.

#if TARGET_OS_IOS && !TARGET_OS_VISION

static void sp_vpad_say(NSString *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] virtual controller: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] virtual controller: %s\n", s.UTF8String);
}

static NSInteger sp_vpad_mode(void) {
    const char *env = getenv("SP_VIRTUAL_CONTROLLER");
    NSInteger mode = env ? atoi(env) : [NSUserDefaults.standardUserDefaults integerForKey:@"sp_virtual_controller"];
    return mode >= 1 && mode <= 3 ? mode : 0;
}

static GCVirtualController *sp_vpad;  // kept for the session: released, it disconnects

static void sp_vpad_connect(NSInteger mode) {
    NSMutableSet<NSString *> *elements = [NSMutableSet setWithObject:GCInputLeftThumbstick];
    if (mode != 3) [elements addObject:GCInputRightThumbstick];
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
        sp_vpad_say(mode == 2 ? @"on: sticks and buttons" : mode == 3 ? @"on: left stick only" : @"on: sticks");
    }];
}

// From -nextEventMatchingMask:… (spevent.m). The controller attaches its view to the key window, so it
// waits for the scene's window (spuikit.m's sp_window) to be key; then it's made once.
static void sp_vpad_poll(void) {
    static BOOL done;
    if (done) return;
    if (!sp_window || !sp_window.isKeyWindow) return;
    done = YES;
    NSInteger mode = sp_vpad_mode();
    if (!mode) return;
    sp_vpad_connect(mode);
}

#else

static void sp_vpad_poll(void) {}  // visionOS has no virtual controller: a controller is a real one there

#endif
