// The loopback VPN wait's screen, in SwiftUI (spvpn.m keeps the wait, the connects, and the openURL). The VPN
// is any app that sends 10.7.0.1 back to this device: LocalDevVPN, which Slashplayed can turn on by URL, or
// another the person set up, which it can't, so the screen speaks to whichever this device has
// (`localDevVPN`, spvpn.m's canOpenURL). Two states, which spvpn.m switches between as its connects fail
// (sp_vpn_refused): the VPN off, with LocalDevVPN's button when it's installed (spvpn.m opens it); or the VPN on
// and the device's developer services refusing through it, which is what cellular data does (they answer
// through a loopback VPN only on Wi-Fi), with how to get past that and no button: turning the VPN on again
// doesn't help. spvpn.m sets the status line. And the wait for the internet that comes after the helper's
// attach (NetView), which spvpn.m also keeps.
import SwiftUI
import UIKit

final class VPNModel: ObservableObject {
    @Published var refused = false
    @Published var wifi = false  // on Wi-Fi: Airplane Mode isn't run by itself, so its screen isn't shown
}

private struct VPNView: View {
    @ObservedObject var screen: ScreenModel
    @ObservedObject var model: VPNModel
    let noun: String
    let localDevVPN: Bool
    let airplane: Bool
    let turnOn: () -> Void
    let airplaneOn: () -> Void

    var body: some View {
        if model.refused && airplane && !model.wifi {
            // Settings > Cellular Data > Airplane Mode Shortcuts: spvpn.m runs the Shortcut once by itself.
            LauncherScreen(model: screen, title: "Turning On Airplane Mode", message: airplaneMessage) {
                Button("Turn On Airplane Mode", action: airplaneOn)
                    .buttonStyle(GameButtonStyle(height: 56))
                    .frame(maxWidth: 380)
            }
        } else if model.refused {
            LauncherScreen(model: screen, title: model.wifi ? "Waiting for the VPN" : "Connect to Wi-Fi",
                           message: model.wifi ? wifiMessage : refusedMessage) { EmptyView() }
        } else if localDevVPN {
            LauncherScreen(model: screen, title: "Turn on LocalDevVPN",
                           message: "Slashplayed prepares the game through LocalDevVPN, and it's off. It doesn't turn itself back on when this \(noun) restarts.\n\nOnce it's on, the game starts by itself.") {
                Button("Turn On LocalDevVPN", action: turnOn)
                    .buttonStyle(GameButtonStyle(height: 56))
                    .frame(maxWidth: 380)
            }
        } else {
            // No button: only LocalDevVPN takes a URL that turns it on, so the person opens their VPN's app.
            LauncherScreen(model: screen, title: "Turn on your loopback VPN",
                           message: "Slashplayed prepares the game through a loopback VPN, one that sends 10.7.0.1 back to this "
                               + "\(noun), and none is on. Open your VPN's app and turn it on, then come back here: the game "
                               + "starts by itself.\n\nHad LocalDevVPN before? Redownload it from your App Store purchases.") {
                EmptyView()
            }
        }
    }

    private var airplaneMessage: String {
        "This \(noun)'s developer services answer through a loopback VPN only on Wi-Fi, not over cellular data. "
            + "Slashplayed runs your “Slashplayed Airplane On” shortcut for the second or two it needs, then "
            + "“Slashplayed Airplane Off”.\n\nNo such shortcut? Make it in the Shortcuts app (see Settings > Cellular "
            + "Data), or join a Wi-Fi network. The game starts by itself."
    }

    // On Wi-Fi a refusal is mostly the VPN coming up; spvpn.m shows this once it has lasted a few seconds.
    private var wifiMessage: String {
        let vpn = localDevVPN ? "LocalDevVPN" : "Your VPN"
        return "\(vpn) is on, and this \(noun) is on Wi-Fi, but its developer services don't answer through the VPN "
            + "yet.\n\nIf this stays, turn \(localDevVPN ? "LocalDevVPN" : "the VPN") off and on again. The game "
            + "starts by itself."
    }

    // Airplane Mode takes cellular data away for the second or two the helper needs: the iPhone, 2026-11-14, with
    // the wait's next connect going through within a second, and the game signing in once it was off again. The
    // headset has no cellular data, so it only needs a Wi-Fi network joined.
    private var refusedMessage: String {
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
public func vpnScreen(_ noun: NSString, _ localDevVPN: Bool, _ airplane: Bool,
                      _ turnOn: @escaping @convention(block) () -> Void,
                      _ airplaneOn: @escaping @convention(block) () -> Void) -> UIViewController {
    let screen = ScreenModel(), model = VPNModel()
    let host = LauncherHost(model: screen, view: VPNView(screen: screen, model: model, noun: noun as String,
                                                        localDevVPN: localDevVPN, airplane: airplane,
                                                        turnOn: turnOn, airplaneOn: airplaneOn))
    host.vpn = model
    return host
}

// The wait for the internet once the helper has attached (spvpn.m's sp_net_wait): what to turn back on, a
// spinner, and Start Anyway, quieter, as the newer-build screen's second button is, since waiting is the way on.
private struct NetView: View {
    @ObservedObject var screen: ScreenModel
    let noun: String
    let airplane: Bool
    let airplaneOff: () -> Void
    let startAnyway: () -> Void

    var body: some View {
        LauncherScreen(model: screen, title: "Waiting for the Internet", message: message) {
            VStack(spacing: 20) {
                ProgressView().controlSize(.large).tint(gold)
                if airplane {
                    Button("Turn Off Airplane Mode", action: airplaneOff)
                        .buttonStyle(GameButtonStyle(height: 56))
                        .frame(maxWidth: 380)
                }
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
public func netScreen(_ noun: NSString, _ airplane: Bool, _ airplaneOff: @escaping @convention(block) () -> Void,
                      _ startAnyway: @escaping @convention(block) () -> Void) -> UIViewController {
    let screen = ScreenModel()
    return LauncherHost(model: screen, view: NetView(screen: screen, noun: noun as String, airplane: airplane,
                                                     airplaneOff: airplaneOff, startAnyway: startAnyway))
}

// Which state it shows. A change clears the status line, which spoke to the other one.
@_cdecl("sp_vpn_refused")
public func vpnRefused(_ host: UIViewController, _ refused: Bool, _ wifi: Bool) {
    guard let host = host as? LauncherHost, let model = host.vpn,
          model.refused != refused || model.wifi != wifi else { return }
    model.refused = refused
    model.wifi = wifi
    host.model.status = ""
}
