// The loopback VPN wait's screen, in SwiftUI (spvpn.m keeps the wait, the connects, and the openURL). The VPN
// is any app that sends 10.7.0.1 back to this device: LocalDevVPN, which Slashplayed can turn on by URL;
// WireGuard with Slashplayed's tunnel (spwireguard.swift), which it can't, since WireGuard has no URL scheme;
// or another the person set up. So the screen speaks to whichever this device has: LocalDevVPN when it's
// installed and this device has no WireGuard tunnel (`localDevVPN`, spvpn.m's canOpenURL), else WireGuard once
// its tunnel was handed over (`model.wireguardSetUp`), else the way to set WireGuard up, which any other
// loopback VPN can ignore. Each off state then switches to the refused one as spvpn.m's connects fail
// (sp_vpn_refused): the VPN on and the device's developer services refusing through it, which is what cellular
// data does (they answer through a loopback VPN only on Wi-Fi), with how to get past that and no button:
// turning the VPN on again doesn't help. spvpn.m sets the status line. And the wait for the internet that comes
// after the helper's attach (NetView), which spvpn.m also keeps.
import SwiftUI
import UIKit

final class VPNModel: ObservableObject {
    @Published var refused = false
    @Published var wireguardOn = false  // WireGuard answered this launch (sp_vpn_wireguard): the refused state's words
    @Published var wireguardSetUp = false  // this device's WireGuard tunnel was made, so handed over (wgConfigured)
    weak var host: UIViewController?  // the share sheet's presenter
}

private struct VPNView: View {
    @ObservedObject var screen: ScreenModel
    @ObservedObject var model: VPNModel
    let noun: String
    let localDevVPN: Bool
    let turnOn: () -> Void

    var body: some View {
        if model.refused {
            LauncherScreen(model: screen, title: "Connect to Wi-Fi", message: refusedMessage) { EmptyView() }
        } else if localDevVPN {
            LauncherScreen(model: screen, title: "Turn on LocalDevVPN",
                           message: "Slashplayed prepares the game through LocalDevVPN, and it's off. It doesn't turn itself back on when this \(noun) restarts.\n\nOnce it's on, the game starts by itself.") {
                Button("Turn On LocalDevVPN", action: turnOn)
                    .buttonStyle(GameButtonStyle(height: 56))
                    .frame(maxWidth: 380)
            }
        } else if model.wireguardSetUp {
            // No button that turns it on: WireGuard takes no URL. The share again is for a tunnel deleted in WireGuard.
            LauncherScreen(model: screen, title: "Turn on WireGuard", message: wireguardMessage) {
                Button("Add Slashplayed to WireGuard Again", action: share).foregroundStyle(gold)
            }
        } else {
            LauncherScreen(model: screen, title: "Turn on your loopback VPN",
                           message: "Slashplayed prepares the game through a loopback VPN, one that sends 10.7.0.1 back to this "
                               + "\(noun), and none is on.\n\nWith WireGuard (free on the App Store): add Slashplayed's tunnel "
                               + "to it, turn it on, and come back here. With another loopback VPN, turn it on in its app. "
                               + "Either way, the game starts by itself.\n\nHad LocalDevVPN before? Redownload it from your "
                               + "App Store purchases.") {
                Button("Add Slashplayed to WireGuard", action: share)
                    .buttonStyle(GameButtonStyle(height: 56))
                    .frame(maxWidth: 380)
            }
        }
    }

    private func share() {
        guard let host = model.host else { return }
        wgShare(from: host)
        model.wireguardSetUp = wgConfigured()
    }

    // Where WireGuard is turned on. The headset's Control Center and Settings aren't the iPhone's, so its words name
    // only WireGuard's own switch.
    private var wireguardMessage: String {
        #if os(visionOS)
        "Slashplayed prepares the game through WireGuard's Slashplayed tunnel, and it's off. Slashplayed can't turn "
            + "WireGuard on: turn the tunnel on in WireGuard, then come back here. The game starts by itself."
        #else
        "Slashplayed prepares the game through WireGuard's Slashplayed tunnel, and it's off. Slashplayed can't turn "
            + "WireGuard on: turn the tunnel on in WireGuard, in Settings > VPN, from Control Center, or with a Shortcuts "
            + "Set VPN action, then come back here. The game starts by itself.\n\nTo have it come on by itself, edit "
            + "the tunnel in WireGuard and turn on On-Demand Activation for Wi-Fi."
        #endif
    }

    // Airplane Mode takes cellular data away for the second or two the helper needs: the iPhone, 2026-11-14, with
    // the wait's next connect going through within a second, and the game signing in once it was off again. The
    // headset has no cellular data, so it only needs a Wi-Fi network joined.
    // WireGuard pauses itself with no network (wireguard-apple's "Connectivity offline, pausing backend"), so
    // Airplane Mode with Wi-Fi off takes the loopback away too, and only a Wi-Fi network will do.
    private var refusedMessage: String {
        if model.wireguardOn {
            return "WireGuard is on, but this \(noun)'s developer services don't answer through it. They answer through "
                + "a loopback VPN only on a Wi-Fi network, and WireGuard pauses itself with no network at all, so "
                + "Airplane Mode won't do.\n\nJoin a Wi-Fi network, and the game starts by itself."
        }
        let vpn = localDevVPN ? "LocalDevVPN" : "Your VPN"
        #if os(visionOS)
        return "\(vpn) is on, but this \(noun)'s developer services don't answer through it. They answer through a "
            + "loopback VPN only on a Wi-Fi network.\n\nJoin one, and the game starts by itself."
        #else
        return "\(vpn) is on, but this \(noun)'s developer services don't answer through it. They answer through a "
            + "loopback VPN only on Wi-Fi, not over cellular data.\n\nJoin a Wi-Fi network, or turn on Airplane Mode "
            + "for now: Slashplayed says when to turn it off again. The game starts by itself."
        #endif
    }
}

@_cdecl("sp_vpn_screen")
public func vpnScreen(_ noun: NSString, _ localDevVPN: Bool, _ turnOn: @escaping @convention(block) () -> Void) -> UIViewController {
    let screen = ScreenModel(), model = VPNModel()
    let host = LauncherHost(model: screen, view: VPNView(screen: screen, model: model, noun: noun as String,
                                                        localDevVPN: localDevVPN, turnOn: turnOn))
    host.vpn = model
    model.host = host
    model.wireguardSetUp = wgConfigured()
    return host
}

// Whether WireGuard is the loopback (spvpn.m, from spwireguard.swift's sp_wg_seen): the refused state's words.
@_cdecl("sp_vpn_wireguard")
public func vpnWireGuard(_ host: UIViewController, _ on: Bool) {
    guard let model = (host as? LauncherHost)?.vpn, model.wireguardOn != on else { return }
    model.wireguardOn = on
}

// The wait for the internet once the helper has attached (spvpn.m's sp_net_wait): what to turn back on, a
// spinner, and Start Anyway, quieter, as the newer-build screen's second button is, since waiting is the way on.
private struct NetView: View {
    @ObservedObject var screen: ScreenModel
    let noun: String
    let startAnyway: () -> Void

    var body: some View {
        LauncherScreen(model: screen, title: "Waiting for the Internet", message: message) {
            VStack(spacing: 20) {
                ProgressView().controlSize(.large).tint(gold)
                Button("Start Anyway", action: startAnyway).foregroundStyle(gold)
            }
        }
    }

    private var message: String {
        #if os(visionOS)
        "The game signs in to Battle.net as it starts, and this \(noun) isn't online.\n\nJoin a Wi-Fi network, "
            + "and the game starts by itself."
        #else
        "The game signs in to Battle.net as it starts, and this \(noun) isn't online.\n\nIf you turned on Airplane "
            + "Mode for the VPN, turn it off now (or cellular data back on). The game starts by itself once the "
            + "\(noun) is online."
        #endif
    }
}

@_cdecl("sp_net_screen")
public func netScreen(_ noun: NSString, _ startAnyway: @escaping @convention(block) () -> Void) -> UIViewController {
    let screen = ScreenModel()
    return LauncherHost(model: screen, view: NetView(screen: screen, noun: noun as String, startAnyway: startAnyway))
}

// Which state it shows. A change clears the status line, which spoke to the other one.
@_cdecl("sp_vpn_refused")
public func vpnRefused(_ host: UIViewController, _ refused: Bool) {
    guard let host = host as? LauncherHost, let model = host.vpn, model.refused != refused else { return }
    model.refused = refused
    host.model.status = ""
}
