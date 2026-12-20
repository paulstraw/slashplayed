// The loopback VPN, on the launcher's side. The JIT helper reaches the device's own developer services
// (RemotePairing at 10.7.0.1, port 49152 by default) through a loopback VPN, one that sends 10.7.0.1 back to this
// device, and it has to be on at every start: LocalDevVPN doesn't turn itself back on after a restart. When
// it's off, the launch waits for it here rather than failing with "turn it on, then open Slashplayed again":
// opening an app that's still running only brings it back to the front, so that took a force quit.
//
// Any such VPN works: a connect through it, tried every second off the main thread, is what ends the wait,
// whichever app made it (issue #171: Apple took LocalDevVPN off the App Store in December 2026, so new
// devices can't get it). Only LocalDevVPN can be turned on from here: when it's installed (canOpenURL, with
// localdevvpn in Info.plist's LSApplicationQueriesSchemes), the screen opens
// localdevvpn://enable?scheme=slashplayed, once by itself and again from its button. LocalDevVPN
// (com.jkcoxson.LocalDevVPN, its LocalDevVPNApp.swift) turns its VPN on and, a second later, opens
// slashplayed:// (Info.plist's CFBundleURLTypes), which brings Slashplayed back. The URL itself needs no
// handling here. Without LocalDevVPN the screen says to turn on the VPN in its own app and come back. On iOS
// the app is suspended while it's in the background, and the tries pick up again when it's back.
//
// A refused connect means something else: the VPN is on, and the device's own services refuse through it.
// That's cellular data: they answer through a loopback VPN only on Wi-Fi (LocalDevVPN's issue 31,
// "Apple-enforced"; on the iPhone with Wi-Fi off, errno 61, where LocalDevVPN off times out, errno 60). Turning
// the VPN on again doesn't help there, so the screen says to join Wi-Fi or turn on Airplane Mode for now (sp_net_wait, below, says when to turn it off), and the same connects
// end the wait (the iPhone, 2026-11-14: Airplane Mode on from this screen, through within a second).
//
// A refused connect on Wi-Fi can also be the port: RemotePairing's network listener isn't always on 49152. An
// iPhone 16 on iOS 27.3 beta (24C5037i), on Wi-Fi, advertised _remotepairing._tcp at port 50022 and refused
// 49152, from the Mac too (2026-11-22). So before saying "Connect to Wi-Fi", a refused connect browses Bonjour
// for _remotepairing._tcp and tries each advertised port at 10.7.0.1 (sp_bonjour_loopbacks, sppair.m), this
// device's own service first. The ports that connect are the helper's endpoints (sp_vpn_endpoints), and a
// tunnel that fails where a connect goes through searches again once (spjit.m's session), since 49152 itself
// may be some other listener now.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <os/lock.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

void sp_launch_say(NSString *s);  // launcher.m
void (^sp_launch_uikit(void))(double);  // launcher.m

static void say(NSString *s) { sp_launch_say([@"vpn: " stringByAppendingString:s]); }

static double now(void) { return CFAbsoluteTimeGetCurrent(); }

NSArray<NSString *> *sp_bonjour_loopbacks(const char *type, double seconds, void (^pump)(double));  // sppair.m

#define RP_DEFAULT @"10.7.0.1:49152"

// Where the helper reaches the device's RemotePairing service through the VPN, in the order it tries
// them (helper/Device.swift's Tunnel.open): 10.7.0.1:49152 alone until a Bonjour search found more (search),
// and the one a tunnel last came up through first (sp_vpn_worked). Set from the main thread and the wait's
// background loop.
static NSArray<NSString *> *rp_endpoints;
static os_unfair_lock rp_lock = OS_UNFAIR_LOCK_INIT;

NSArray<NSString *> *sp_vpn_endpoints(void) {
    os_unfair_lock_lock(&rp_lock);
    NSArray<NSString *> *list = rp_endpoints ?: @[RP_DEFAULT];
    os_unfair_lock_unlock(&rp_lock);
    return list;
}

static void set_endpoints(NSArray<NSString *> *list) {
    os_unfair_lock_lock(&rp_lock);
    rp_endpoints = [list copy];
    os_unfair_lock_unlock(&rp_lock);
}

static int port_of(NSString *endpoint) { return [endpoint substringFromIndex:@"10.7.0.1:".length].intValue; }

// 0 when a TCP connect to `a` goes through within 3 s, else the errno.
static int connect_addr(const struct sockaddr *a, socklen_t size) {
    int fd = socket(a->sa_family, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    int r = connect(fd, a, size);
    int err = r == 0 ? 0 : errno;
    if (err == EINPROGRESS) {
        struct pollfd p = {.fd = fd, .events = POLLOUT};
        socklen_t len = sizeof err;
        err = poll(&p, 1, 3000) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 ? err : ETIMEDOUT;
    }
    close(fd);
    return err;
}

static int connect_errno(int port) {
    struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, "10.7.0.1", &a.sin_addr);
    return connect_addr((struct sockaddr *)&a, sizeof a);
}

// 0 when a TCP connect to the device's likeliest RemotePairing endpoint goes through the VPN, else the
// errno. Not logged: the wait tries it every second.
int sp_vpn_errno(void) { return connect_errno(port_of(sp_vpn_endpoints().firstObject)); }

// The endpoints from a Bonjour search for _remotepairing._tcp: each advertised port that connects through
// the VPN, this device's own service first (sp_bonjour_loopbacks), then 49152. A connect alone doesn't
// prove a port is RemotePairing: the browse also finds other devices' services, and their port can be some
// other listener on this one, so those come after this device's own and the helper tries them in turn. YES
// when that changed the endpoints. `wait` waits on the browse.
static BOOL search(void (^wait)(double)) {
    NSArray<NSString *> *found = sp_bonjour_loopbacks("_remotepairing._tcp", 2, wait);
    if (!found) {
        say(@"_remotepairing._tcp: local network access refused, so only the default port is tried");
        return NO;
    }
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (NSString *e in found) {
        int port = port_of(e);
        if (port <= 0 || port > 65535) continue;
        int err = connect_errno(port);
        if (err) say([NSString stringWithFormat:@"%@ (Bonjour): errno %d (%s)", e, err, strerror(err)]);
        else [list addObject:e];
    }
    if (![list containsObject:RP_DEFAULT]) [list addObject:RP_DEFAULT];
    if ([list isEqual:sp_vpn_endpoints()]) {
        say([NSString stringWithFormat:@"_remotepairing._tcp: %lu advertised, no other endpoint answers through the VPN",
             (unsigned long)found.count]);
        return NO;
    }
    say([NSString stringWithFormat:@"RemotePairing endpoints (Bonjour): %@", [list componentsJoinedByString:@", "]]);
    set_endpoints(list);
    return YES;
}

// A search again when a tunnel failed though a connect goes through: the port may be some other listener,
// not RemotePairing, since its port isn't fixed (spjit.m's session). YES when the endpoints changed.
BOOL sp_vpn_search(void (^pump)(double)) { return search(pump); }

// The endpoint a tunnel came up through (the status reply's "endpoint") goes first, so the next requests
// don't try the others before it.
void sp_vpn_worked(NSString *endpoint) {
    NSMutableArray<NSString *> *list = [sp_vpn_endpoints() mutableCopy];
    if (!endpoint || ![list containsObject:endpoint] || [list.firstObject isEqual:endpoint]) return;
    [list removeObject:endpoint];
    [list insertObject:endpoint atIndex:0];
    set_endpoints(list);
}

// The scene's root view controller, which the launcher's screens (this one, sppair.m's, splogin.m's) are
// presented over.
UIViewController *sp_scene_root(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        UIWindow *w = ws.keyWindow ?: ws.windows.firstObject;
        if (w.rootViewController) return w.rootViewController;
    }
    return nil;
}

// ---- the screen (spvpnscreen.swift: only the screen; its button comes back here)

UIViewController *sp_vpn_screen(NSString *noun, BOOL localDevVPN, BOOL airplane, void (^turnOn)(void),
                                void (^airplaneOn)(void));  // spvpnscreen.swift
void sp_vpn_refused(UIViewController *screen, BOOL refused, BOOL wifi);  // spvpnscreen.swift
void sp_screen_status(UIViewController *screen, NSString *text);  // spstyle.swift

static NSURL *enable_url(void) { return [NSURL URLWithString:@"localdevvpn://enable?scheme=slashplayed"]; }

// Whether LocalDevVPN is installed, so the screen offers to turn it on. $SP_VPN_NO_LOCALDEVVPN=1 (run.sh passes
// it) answers no on a device that has it, to try the screen and wait as a device without it has them.
static BOOL has_localdevvpn(void) {
    if ([NSProcessInfo.processInfo.environment[@"SP_VPN_NO_LOCALDEVVPN"] isEqual:@"1"]) return NO;
    return [UIApplication.sharedApplication canOpenURL:enable_url()];
}

// Opens LocalDevVPN to turn it on.
static void turn_on(UIViewController *screen) {
    sp_screen_status(screen, @"Opening LocalDevVPN…");
    [UIApplication.sharedApplication openURL:enable_url() options:@{} completionHandler:^(BOOL ok) {
        say(ok ? @"opened LocalDevVPN to turn it on" : @"couldn't open LocalDevVPN");
        sp_screen_status(screen, ok ? @"Waiting for LocalDevVPN…" : @"Couldn't open LocalDevVPN. Open it and turn it on.");
    }];
}

// ---- Airplane Mode, through Shortcuts (Settings > Cellular Data > Airplane Mode Shortcuts)
//
// On cellular data the developer services refuse through the VPN, and the launch needs Airplane Mode for the
// second or two the helper takes. An app can't switch Airplane Mode, but a Shortcut's Set Airplane Mode action
// can, and Shortcuts runs one by URL: shortcuts://x-callback-url/run-shortcut, whose x-success (and x-error,
// x-cancel) opens slashplayed:// again, back to the app, as LocalDevVPN's enable does. The person makes the two
// Shortcuts (spsettings.swift's footer names them). The refused wait runs "On" once by itself; the internet
// wait after the helper's attach runs "Off", by itself only when this launch ran "On", so a person who turned
// Airplane Mode on by hand isn't sent to Shortcuts. Both screens have a button for it too.
//
// "On" runs by itself only off Wi-Fi, and only once the connect has been refused for a few seconds. A launch
// that starts with the VPN off, on Wi-Fi, sees refusals for a moment while LocalDevVPN comes up (and before
// the port search has run), and that ran "On" on Wi-Fi, which only cut the device off (the iPhone,
// 2026-12-20). Its button still runs it whenever the person taps it.
static const double airplane_refused_for = 3;

static NSString *const airplane_on_name = @"Slashplayed Airplane On";
static NSString *const airplane_off_name = @"Slashplayed Airplane Off";
static BOOL airplane_ours;  // this launch ran "On"

// Whether the device is on Wi-Fi: en0, the Wi-Fi interface on an iPad and iPhone, up and running with an
// IPv4 address (one it gets only once it has joined a network).
static BOOL on_wifi(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return NO;
    BOOL wifi = NO;
    for (struct ifaddrs *i = list; i && !wifi; i = i->ifa_next) {
        if (!i->ifa_name || strcmp(i->ifa_name, "en0") != 0 || !i->ifa_addr) continue;
        if (i->ifa_addr->sa_family != AF_INET) continue;
        wifi = (i->ifa_flags & IFF_UP) && (i->ifa_flags & IFF_RUNNING);
    }
    freeifaddrs(list);
    return wifi;
}

BOOL sp_airplane_shortcuts(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:@"sp_airplane_shortcuts"];
}

static NSURL *shortcut_url(NSString *name) {
    NSURLComponents *c = [NSURLComponents componentsWithString:@"shortcuts://x-callback-url/run-shortcut"];
    c.queryItems = @[[NSURLQueryItem queryItemWithName:@"name" value:name],
                     [NSURLQueryItem queryItemWithName:@"x-success" value:@"slashplayed://"],
                     [NSURLQueryItem queryItemWithName:@"x-error" value:@"slashplayed://"],
                     [NSURLQueryItem queryItemWithName:@"x-cancel" value:@"slashplayed://"]];
    return c.URL;
}

static void run_airplane(UIViewController *screen, BOOL on, void (^log)(NSString *)) {
    NSString *name = on ? airplane_on_name : airplane_off_name;
    if (on) airplane_ours = YES;
    sp_screen_status(screen, [NSString stringWithFormat:@"Running “%@”…", name]);
    [UIApplication.sharedApplication openURL:shortcut_url(name) options:@{} completionHandler:^(BOOL ok) {
        log(ok ? [NSString stringWithFormat:@"ran the shortcut \"%@\"", name]
               : [NSString stringWithFormat:@"couldn't open Shortcuts for \"%@\"", name]);
        sp_screen_status(screen, ok ? @"" : @"Couldn't open Shortcuts. Turn Airplane Mode on or off in Control Center.");
    }];
}

// ---- the wait

// Returns nil once a connect through the VPN works, right away when it's on. Else it shows the screen
// and waits, as long as it takes (the person can always leave the app), with *pump then UIKit's. A
// problem, for the person, only when there's no screen to wait on.
NSString *sp_vpn_wait(void (^*pump)(double), NSString *noun) {
    int err = sp_vpn_errno();
    if (!err) return nil;
    say([NSString stringWithFormat:@"%@: errno %d (%s)", sp_vpn_endpoints().firstObject, err, strerror(err)]);
    // On, but refused: maybe RemotePairing listens on another port.
    if (err == ECONNREFUSED && search(*pump) && !sp_vpn_errno()) return nil;
    // It waits on the person: UIKit has to be up for the launch watchdog (on iOS it already is).
    void (^ui)(double) = sp_launch_uikit();
    UIViewController *root = ui ? sp_scene_root() : nil;
    if (!root) {
        return [NSString stringWithFormat:@"Slashplayed couldn't reach this %@'s developer services.\n\nTurn on your "
                @"loopback VPN (LocalDevVPN, if you have it), then close Slashplayed and open it again.", noun];
    }
    *pump = ui;
    __block __weak UIViewController *weakScreen = nil;
    BOOL localDevVPN = has_localdevvpn();
    BOOL airplane = sp_airplane_shortcuts();
    UIViewController *screen = sp_vpn_screen(noun, localDevVPN, airplane, ^{ turn_on(weakScreen); },
                                             ^{ run_airplane(weakScreen, YES, ^(NSString *s) { say(s); }); });
    weakScreen = screen;
    BOOL refused = err == ECONNREFUSED;
    double refusedAt = refused ? now() : 0;  // when the connects began being refused
    // What the screen shows: a refusal on Wi-Fi only once it has lasted (it's mostly the VPN coming up), and
    // then not the Airplane Mode screen (spvpnscreen.swift), which on Wi-Fi said it was turning it on.
    BOOL wifi = on_wifi(), shown = refused && !wifi;
    sp_vpn_refused(screen, shown, wifi);
    [root presentViewController:screen animated:NO completion:nil];
    // One line: the companion follows it (ClientLauncher.Marker.vpnOff).
    say([NSString stringWithFormat:@"waiting for the loopback VPN (LocalDevVPN %@)", localDevVPN ? @"installed" : @"not installed"]);
    if (refused) say(@"refused: the VPN is on, and this needs Wi-Fi (cellular data?)");
    // The latest connect's errno, 0 once one went through.
    static atomic_int last;
    atomic_store(&last, err);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Refused again: the port is looked for again every 10 s (local network access granted since, Wi-Fi
        // joined, the service moved).
        double looked = now();
        for (int e; (e = sp_vpn_errno()); sleep(1)) {
            if (e == ECONNREFUSED && now() - looked > 10) {
                looked = now();
                search(^(double s) { usleep((useconds_t)(s * 1e6)); });
                continue;  // the loop's connect goes to what it found
            }
            atomic_store(&last, e);
        }
        atomic_store(&last, 0);
    });
    double t = now();
    BOOL opened = NO, ranAirplane = NO, saidWifi = NO;
    for (int e; (e = atomic_load(&last));) {
        // The screen follows the connects: the VPN turned off or on while it waits.
        if ((e == ECONNREFUSED) != refused) {
            refused = !refused;
            refusedAt = refused ? now() : 0;
            say([NSString stringWithFormat:@"%@: errno %d (%s)%@", sp_vpn_endpoints().firstObject, e, strerror(e),
                 refused ? @": the VPN is on, and this needs Wi-Fi (cellular data?)" : @""]);
        }
        BOOL nowWifi = on_wifi(), show = refused && (!nowWifi || now() - refusedAt >= airplane_refused_for);
        if (show != shown || nowWifi != wifi) {
            shown = show;
            wifi = nowWifi;
            sp_vpn_refused(screen, shown, wifi);
        }
        // Once, by itself, and only when it's off: an openURL from an app that isn't active yet goes nowhere.
        if (localDevVPN && !opened && !refused && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            opened = YES;
            turn_on(screen);
        }
        // Cellular data: Airplane Mode, once by itself, when the person set up the Shortcuts. Not on Wi-Fi,
        // and not for a refusal of a moment (above).
        if (airplane && !ranAirplane && refused && now() - refusedAt >= airplane_refused_for
            && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            if (!wifi) {
                ranAirplane = YES;
                run_airplane(screen, YES, ^(NSString *s) { say(s); });
            } else if (!saidWifi) {
                saidWifi = YES;
                say(@"refused on Wi-Fi: Airplane Mode isn't turned on by itself");
            }
        }
        (*pump)(0.25);
    }
    say([NSString stringWithFormat:@"the loopback VPN is on, after %.1f s", now() - t]);
    // Until it's gone, even unanimated: the root refuses a new presentation while this one is still on it,
    // and the headset's pairing screen comes right after (on the headset that left a black scene with the
    // pairing waiting behind it, 2026-10-22).
    __block BOOL gone = NO;
    [screen dismissViewControllerAnimated:NO completion:^{ gone = YES; }];
    for (double end = now() + 5; !gone && now() < end;) (*pump)(0.05);
    if (!gone) say(@"the VPN screen didn't go away");
    // The input view (spevent.m) takes the keys back.
    [root.view becomeFirstResponder];
    return nil;
}

// ---- the internet, once the helper has detached (issue #129)
//
// On cellular data, getting past "Connect to Wi-Fi" takes Airplane Mode (or cellular data off) until the
// helper has prepared the client's code, and the game signs in to Battle.net seconds after: turned back on
// once the game was loading, the cellular connection wasn't always back in time, and the sign-in failed
// (BLZ51901016). So once the helper has detached (spguestlaunch.m calls this then, before any of the client's
// code runs), a TCP connect to the game's region's Battle.net host (the patch service sppatch.m asks) has to go
// through. Not at the attach: the helper still needs its tunnel then, and nothing says a tunnel survives
// Airplane Mode going off under it. Online, that's one connect and no screen. Otherwise a screen (over the
// loading screen) says to turn the network back on and waits, as long as it takes; its Start Anyway is for a
// network that reaches the game but not that host.

UIViewController *sp_net_screen(NSString *noun, BOOL airplane, void (^airplaneOff)(void),
                                void (^startAnyway)(void));  // spvpnscreen.swift
NSString *sp_device_noun(void);  // spjit.m

static void net_say(NSString *s) { sp_launch_say([@"net: " stringByAppendingString:s]); }

// nil when a TCP connect to host:443 goes through, else why not (the name's resolve, or the last address's errno).
static NSString *internet_problem(NSString *host) {
    struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM}, *info = NULL;
    int gai = getaddrinfo(host.UTF8String, "443", &hints, &info);
    if (gai) return [NSString stringWithFormat:@"resolve: %s", gai_strerror(gai)];
    int err = EHOSTUNREACH;
    for (struct addrinfo *a = info; a && err; a = a->ai_next) err = connect_addr(a->ai_addr, a->ai_addrlen);
    freeaddrinfo(info);
    return err ? [NSString stringWithFormat:@"errno %d (%s)", err, strerror(err)] : nil;
}

void sp_net_wait(void (^pump)(double), NSString *region) {
    NSString *host = [NSString stringWithFormat:@"%@.version.battle.net", region];
    double t = now();
    // The latest try's problem: @"" until the first ends, nil once one went through. The tries stop then, or
    // once the wait is over (Start Anyway, or no screen to wait on).
    NSObject *lock = [NSObject new];
    __block NSString *problem = @"";
    __block BOOL over = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (;;) {
            @synchronized (lock) {
                if (over) return;
            }
            NSString *p = internet_problem(host);
            @synchronized (lock) {
                problem = p;
                if (!p) return;
            }
            sleep(1);
        }
    });
    NSString *(^latest)(void) = ^NSString * {
        @synchronized (lock) {
            return problem;
        }
    };
    void (^end)(void) = ^{
        @synchronized (lock) {
            over = YES;
        }
    };
    // The first try, without a screen: online, it's well under a second.
    // Each read of the latest is one read: the tries change it meanwhile.
    NSString *p;
    for (double until = now() + 4; (p = latest()) && !p.length && now() < until;) pump(0.05);
    if (!p) {
        net_say([NSString stringWithFormat:@"%@ answers, after %.2f s", host, now() - t]);
        return;
    }
    net_say([NSString stringWithFormat:@"%@: %@", host, p.length ? p : @"no answer within 4 s"]);
    void (^ui)(double) = sp_launch_uikit();
    UIViewController *root = ui ? sp_scene_root() : nil;
    if (!root) {
        end();
        net_say(@"offline, and no screen to wait on: the game starts anyway");
        return;
    }
    pump = ui;
    __block BOOL anyway = NO;
    BOOL airplane = sp_airplane_shortcuts();
    __block __weak UIViewController *weakScreen = nil;
    UIViewController *screen = sp_net_screen(sp_device_noun(), airplane,
                                             ^{ run_airplane(weakScreen, NO, ^(NSString *s) { net_say(s); }); },
                                             ^{ anyway = YES; });
    weakScreen = screen;
    [root presentViewController:screen animated:NO completion:nil];
    net_say(@"waiting for the internet");
    NSString *logged = p;
    BOOL ranAirplane = NO;
    while ((p = latest()) && !anyway) {
        // Airplane Mode back off, once by itself, when this launch's VPN wait turned it on.
        if (airplane && airplane_ours && !ranAirplane
            && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            ranAirplane = YES;
            run_airplane(screen, NO, ^(NSString *s) { net_say(s); });
        }
        // A new reason only, not every second's.
        if (p.length && ![p isEqual:logged]) net_say([NSString stringWithFormat:@"%@: %@", host, logged = p]);
        pump(0.25);
    }
    end();
    net_say(anyway ? [NSString stringWithFormat:@"Start Anyway, after %.1f s offline", now() - t]
                   : [NSString stringWithFormat:@"online again, after %.1f s", now() - t]);
    // As the VPN screen's: gone before the next screen (the loading screen) goes up.
    __block BOOL gone = NO;
    [screen dismissViewControllerAnimated:NO completion:^{ gone = YES; }];
    for (double until = now() + 5; !gone && now() < until;) pump(0.05);
    if (!gone) net_say(@"the internet screen didn't go away");
    [root.view becomeFirstResponder];
}
