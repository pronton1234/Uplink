import SwiftUI
import UpLinkKit

@main
struct UpLinkApp: App {
    @State private var controller = BridgeController()

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
        }
    }
}

/// The main screen.
///
/// Deliberately one decision per screen. The HIG's onboarding guidance is to
/// defer non-essential configuration and let people act immediately, so there
/// is no setup wizard: the primary control is visible on launch, and the VPN
/// permission prompt appears at the moment the user first asks to connect —
/// where its purpose is obvious — rather than on a cold splash screen.
struct ContentView: View {

    @Environment(\.scenePhase) private var scenePhase

    @Bindable var controller: BridgeController

    var body: some View {
        NavigationStack {
            ZStack {
                backgroundGradient.ignoresSafeArea()

                VStack(spacing: 28) {
                    Spacer(minLength: 12)
                    StatusDial(state: controller.state)
                    StatusCaption(state: controller.state)
                    StartProgressBanner(
                        step: controller.startStep,
                        outcome: controller.macOutcome,
                        isConnected: controller.state.isConnected
                    )
                    .animation(.easeInOut(duration: 0.25), value: controller.startStep)
                    Spacer(minLength: 0)
                    primaryControl
                    peerSection
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            // No navigation title: the status dial already says what this
            // screen is, and a title bar competes with it for the eye.
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        PairedDevicesView(controller: controller)
                    } label: {
                        Image(systemName: "iphone.and.arrow.forward")
                    }
                    .accessibilityLabel("Paired Macs")
                }
            }
        }
        .task {
            await controller.prepare()
        }
        .onChange(of: scenePhase) { _, phase in
            // See `refreshFromStore`: a launch before the device's first unlock
            // reads an empty keychain and nothing looked again.
            if phase == .active {
                controller.refreshFromStore()
                // Opening the app IS the request. With a paired Mac and a
                // stored password there is nothing else it could mean.
                Task { await controller.connectIfReady() }
            }
        }
        .sheet(isPresented: $controller.isPairing) {
            PairingSheet(controller: controller)
        }
        // Asked once, and only because it cannot be discovered: macOS keeps the
        // hosted network's password where SIP forbids reading it even as root,
        // so the Mac has no way to send it here. Every start after this is a
        // single tap.
        .alert("UpLink network password", isPresented: $controller.needsNetworkPassword) {
            SecureField("Password", text: $typedNetworkPassword)
            Button("Save") {
                controller.networkPassword = typedNetworkPassword
                typedNetworkPassword = ""
                Task { await controller.startBridge() }
            }
            Button("Cancel", role: .cancel) { typedNetworkPassword = "" }
        } message: {
            Text("Enter the Wi-Fi password you set for Internet Sharing on your Mac. UpLink needs it to join your Mac's network for you.")
        }
    }

    @State private var typedNetworkPassword = ""

    private var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: controller.state.isConnected
                ? [Color(red: 0.05, green: 0.22, blue: 0.16), Color(red: 0.02, green: 0.08, blue: 0.07)]
                : [Color(red: 0.07, green: 0.09, blue: 0.16), Color(red: 0.02, green: 0.03, blue: 0.06)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// ONE SWITCH, TWO WORDS.
    ///
    /// This used to be three branches with three labels, and the first two were
    /// the same action: "Stop Bridging" while a Mac was connected, "Turn Off"
    /// while merely listening, both calling `disconnect()`. Worse, the second
    /// branch was keyed on the tunnel's `NEVPNStatus` rather than on `state`, so
    /// tapping "Stop Bridging" flipped the label to "Turn Off" for the second or
    /// two the tunnel took to actually stop — making one action look like two
    /// presses of two different buttons.
    ///
    /// Whether a Mac is connected is status. It is on the dial. It is not a
    /// second mode needing its own verb.
    @ViewBuilder
    private var primaryControl: some View {
        let control = controller.control
        // Busy only ever disables *starting*. Turn Off has to stay live: the
        // phone re-asks the Mac on its own for as long as it is waiting, and a
        // button that went dead for forty seconds at a time during that would
        // be a worse bug than the one this fixes.
        let busy = controller.startStep.isBusy && control.switchesOn
        let button = Button(role: control.isDestructive ? .destructive : nil) {
            if control.switchesOn {
                Task { await controller.startBridge() }
            } else {
                controller.disconnect()
            }
        } label: {
            // THE TAP HAS TO BE VISIBLE ON THE BUTTON ITSELF.
            //
            // Starting takes tens of seconds — reaching the Mac, then joining
            // the network it raises — and the button used to sit there
            // unchanged for all of it. So it was pressed repeatedly, which is
            // what a button that has not reacted invites. The spinner is the
            // whole point; the banner above says which step.
            HStack(spacing: 8) {
                if busy { ProgressView().tint(.white) }
                Text(busy ? "Connecting…" : control.label)
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .disabled(busy)
        // The ONLY thing branched on here is styling. The label and the action
        // both come from `PhoneControl`, so they cannot drift apart — one
        // action acquiring three different labels across three duplicated
        // branches is precisely what went wrong.
        if control.isDestructive {
            button.buttonStyle(.bordered)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private var peerSection: some View {
        if !controller.state.isConnected {
            VStack(alignment: .leading, spacing: 8) {
                Text("Paired Macs")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)

                if controller.pairedDevices.isEmpty {
                    Text("No Macs yet. Start the UpLink network on your Mac and pair to get started.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    ForEach(controller.pairedDevices) { device in
                        HStack {
                            Image(systemName: "laptopcomputer")
                            Text(device.name)
                            Spacer()
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .accessibilityLabel("Paired")
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 14)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }

                Button("Pair a Mac…") { controller.isPairing = true }
                    .font(.footnote.weight(.semibold))
                    .padding(.top, 2)
            }
        }
    }
}


/// Says which step a tap is on, while it is on it.
///
/// **The absence of this is what made the button feel broken.** Between the tap
/// and anything appearing on the dial there are two slow steps — reaching the
/// Mac over the network they share, then joining the network the Mac raises,
/// which together can run past forty seconds. With nothing named and nothing
/// moving, the only reasonable read was that the tap had not registered.
///
/// It also reports the one distinction that matters afterwards: whether the Mac
/// took the request. Silence is not a failure — in a car the Mac has no network
/// to be reached on and is already hosting unasked — so it is worded as
/// information, not as an error.
struct StartProgressBanner: View {

    let step: BridgeController.StartStep
    let outcome: ControlOutcome?
    /// Nothing in progress can outrank a bridge that is already up.
    let isConnected: Bool

    var body: some View {
        if let text {
            HStack(spacing: 10) {
                if step.isBusy {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: outcome == .delivered ? "checkmark.circle" : "info.circle")
                }
                Text(text)
                    .font(.footnote)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white.opacity(0.85))
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 24)
            .transition(.opacity)
        }
    }

    /// THE DIAL IS THE TRUTH ONCE THERE IS A SESSION. A step still finishing
    /// underneath a live bridge is bookkeeping, not news, and reporting it told
    /// the user the phone was still trying to reach a Mac it was already
    /// talking to.
    private var text: String? { isConnected ? nil : stepText }

    private var stepText: String? {
        switch step {
        case .askingMac:
            "Asking your Mac to start its network…"
        case .joiningNetwork:
            // Worded from the ACTUAL outcome, because the three of them ask
            // different things of the person holding the phone: nothing, wait,
            // or go and change a setting.
            switch outcome {
            case .delivered:
                "Your Mac got the request. Joining its network…"
            case .noSharedNetwork, .none:
                "Your phone isn't on your Mac's Wi-Fi, so it can't ask it directly. Your Mac starts its own network when it has no internet — about 30 seconds."
            case .noAnswer:
                "Nothing answered on this Wi-Fi. If your Mac is already hosting this is fine — otherwise check Settings › UpLink › Local Network."
            }
        case .startingTunnel:
            "Starting the bridge…"
        case .idle:
            nil
        }
    }
}

/// The big circular indicator. Colour and label are driven by the *reported*
/// egress, never by the fact that a connection exists — a bridge routing over
/// Wi-Fi must not look like a bridge routing over cellular.
struct StatusDial: View {

    let state: BridgeState

    var body: some View {
        ZStack {
            // ONE WHOLE CIRCLE, ALWAYS. Never trimmed, never rotated.
            //
            // The ring used to be an arc trimmed to 12% when idle and to 100%
            // when connected, animated on `state`. So every transition swept
            // the arc the long way round — growing on connect, unwinding on
            // disconnect — and because `state` also changes for reasons that
            // have nothing to do with the ring (the reported egress arriving,
            // for one) the sweep fired at moments with no visible cause. It
            // read as the circle "going up" and "going down" on its own.
            //
            // Nothing geometric depends on the state any more. What the state
            // changes is colour, symbol and words, and those cross-fade in
            // place.
            Circle()
                .stroke(ringColor.opacity(0.22), lineWidth: 14)
            Circle()
                .stroke(ringColor, lineWidth: 14)
                .opacity(state.isConnected ? 1 : 0.5)

            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 44, weight: .light))
                    // Swaps the glyph in place instead of snapping it.
                    .contentTransition(.symbolEffect(.replace))
                Text(headline)
                    .font(.title3.weight(.semibold))
                    .contentTransition(.opacity)
            }
            .foregroundStyle(.white)
        }
        .frame(width: 200, height: 200)
        .animation(.easeInOut(duration: 0.35), value: state)
    }

    private var symbol: String {
        switch state {
        case .connected(_, .cellular): "antenna.radiowaves.left.and.right"
        // Nothing has been dialled yet, so nothing is known. That is not a
        // fault and must not look like one — see `headline`.
        case .connected(_, .unknown): "antenna.radiowaves.left.and.right"
        case .connected: "exclamationmark.triangle"
        case .waitingForMac: "wifi"
        case .failed: "exclamationmark.triangle"
        case .needsPermission: "lock.shield"
        case .idle: "personalhotspot"
        }
    }

    private var headline: String {
        switch state {
        case .connected(_, .cellular): "Cellular"
        // "Unknown" meant two different things and showed the alarming one.
        // The egress is only observed when a destination is actually dialled,
        // so a healthy session that has carried nothing yet reported `.unknown`
        // and drew a warning triangle reading "Unknown" — indistinguishable
        // from the real warning, which is "we looked, and it is NOT cellular".
        case .connected(_, .unknown): "Connected"
        case let .connected(_, egress): egress.displayName
        case .waitingForMac: "Waiting"
        case .failed: "Problem"
        case .needsPermission: "Setup"
        case .idle: "Ready"
        }
    }

    private var ringColor: Color {
        switch state {
        case .connected(_, .cellular): .green
        case .connected(_, .unknown): .blue   // connected, nothing measured yet
        case .connected: .orange              // measured, and NOT cellular
        case .failed: .red
        default: .blue
        }
    }
}

/// The honest one-liner under the dial.
struct StatusCaption: View {

    let state: BridgeState

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var title: String {
        switch state {
        case let .connected(peer, .cellular): "Bridging \(peer)"
        case let .connected(peer, .unknown): "Connected to \(peer)"
        case let .connected(peer, egress): "Bridging \(peer) over \(egress.displayName)"
        case .waitingForMac: "Waiting for your Mac"
        case .idle: "Not bridging"
        case .needsPermission: "One-time setup needed"
        case .failed: "Couldn't bridge"
        }
    }

    private var detail: String? {
        switch state {
        case .connected(_, .cellular):
            "Your Mac's traffic is going out over cellular. You can lock your phone."
        case .connected(_, .unknown):
            "Waiting for your Mac to send something. The route is only reported once real traffic goes out."
        case .connected:
            // The warning that makes the whole egress-reporting path worth it.
            "Traffic is not going over cellular, so you're not bypassing anything. Check that cellular data is on."
        case .waitingForMac:
            // Says what is actually happening, which the old copy did not.
            // It read "tap Connect and this app does it" at a user who had
            // already tapped Connect — instructions for a step that was over,
            // on a screen that then never changed again.
            "Your Mac has been asked to start its network, and this keeps asking until it does. You can lock your phone."
        case .idle:
            "Turn UpLink on, then start the UpLink network from your Mac's menu bar."
        case .needsPermission:
            "iOS needs your permission to add a VPN configuration. UpLink uses it to keep running while the phone is locked — it does not send your traffic to a server."
        case let .failed(message):
            message
        }
    }
}
