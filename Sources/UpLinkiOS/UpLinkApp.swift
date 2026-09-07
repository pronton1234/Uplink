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

                // THE DIAL IS CENTRED AND STATIONARY, which needed both
                // halves to be true at once.
                //
                // It used to float between two `Spacer`s with everything that
                // changes size underneath it: the caption runs one to four
                // lines depending on the state, the controls are one button or
                // two, and the paired-Macs list disappeared entirely while
                // bridging. Every one of those squeezed or released the
                // spacers, and the dial slid to wherever the leftover space put
                // it — dropping on connect, when the list vanished and there
                // was most room below, and rising again on disconnect.
                //
                // Pinning it to the top held it still but sat it too high. So
                // instead everything BELOW it is given a fixed footprint: the
                // caption reserves room for its longest wording, the controls
                // reserve room for two buttons, and the paired-Macs list is
                // always present. With the space below constant, the two
                // spacers are constant, and a centred dial cannot move.
                VStack(spacing: 0) {
                    Spacer(minLength: 0)

                    StatusDial(screen: controller.screen)

                    StatusCaption(screen: controller.screen)
                        .frame(height: 86, alignment: .top)
                        .padding(.top, 22)

                    Spacer(minLength: 0)

                    primaryControl
                        // Two buttons' worth, always. Waiting offers Try Again
                        // as well as Turn Off, and the arrival of a second
                        // button used to lift everything above it.
                        .frame(height: 104, alignment: .bottom)

                    peerSection
                        .padding(.top, 22)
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

    /// THE BUTTONS THE SCREEN ASKS FOR, in the order it asks for them.
    ///
    /// This used to work the other way round: the view held the logic and the
    /// screen was whatever fell out of it. That is how the dial ended up
    /// reading "Ready" under a button reading "Connecting…" — two views, two
    /// opinions, no way to notice. Now `PhoneScreen` decides and this renders,
    /// so the two cannot disagree, and the decision is covered by tests that
    /// assert on the screen as a whole rather than on any one line.
    @ViewBuilder
    private var primaryControl: some View {
        let screen = controller.screen
        VStack(spacing: 10) {
            ForEach(Array(screen.controls.enumerated()), id: \.offset) { index, control in
                button(for: control, isPrimary: index == 0, working: screen.tone == .working)
            }
        }
    }

    @ViewBuilder
    private func button(for control: PhoneControl, isPrimary: Bool, working: Bool) -> some View {
        let button = Button(role: control.isDestructive ? .destructive : nil) {
            if control.leavesTheApp {
                openWiFiSettings()
            } else if control.switchesOn {
                Task { await controller.startBridge() }
            } else {
                controller.disconnect()
            }
        } label: {
            HStack(spacing: 8) {
                // The spinner belongs to a start in progress, and a start in
                // progress never offers a start button — so it can only ever
                // appear on the one control that is not the action underway.
                if working, isPrimary, !control.switchesOn {
                    ProgressView().tint(.white)
                }
                Text(control.label)
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }

        if isPrimary, !control.isDestructive {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    /// Takes the user to the Wi-Fi switch, as directly as iOS allows.
    ///
    /// `App-Prefs:` used to open Settings at a chosen pane and iOS closed it to
    /// third-party apps, so it is *tried* rather than relied on — it costs one
    /// call that returns false — and the fallback is UpLink's own Settings page,
    /// which is one tap from Wi-Fi. Better than naming a switch and leaving the
    /// user to find it.
    private func openWiFiSettings() {
        let application = UIApplication.shared
        if let direct = URL(string: "App-Prefs:root=WIFI"), application.canOpenURL(direct) {
            application.open(direct)
            return
        }
        if let own = URL(string: UIApplication.openSettingsURLString) {
            application.open(own)
        }
    }

    @ViewBuilder
    private var peerSection: some View {
        // ALWAYS SHOWN. It used to be hidden while bridging, which is the
        // single largest thing that changed size on this screen and the main
        // reason the dial appeared to move on its own. It is also perfectly
        // reasonable to see which Mac you are bridging to while you are
        // bridging to it.
        VStack(alignment: .leading, spacing: 8) {
            Text("Paired Macs")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            if controller.pairedDevices.isEmpty {
                Text("No Macs yet. Open UpLink on your Mac and pair to get started.")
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


/// The big circular indicator. Renders the screen; decides nothing.
struct StatusDial: View {

    let screen: PhoneScreen

    var body: some View {
        ZStack {
            // ONE WHOLE CIRCLE, ALWAYS. Never trimmed, never rotated.
            //
            // The ring used to be an arc trimmed to 12% when idle and 100% when
            // connected, animated on the state. So every transition swept the
            // arc the long way round — growing on connect, unwinding on
            // disconnect — and because the state also changes for reasons that
            // have nothing to do with the ring (the reported egress arriving,
            // for one) the sweep fired at moments with no visible cause. It read
            // as the circle going up and down on its own.
            //
            // Nothing geometric depends on the state any more. What the state
            // changes is colour, symbol and words, and those cross-fade.
            Circle()
                .stroke(ringColor.opacity(0.22), lineWidth: 14)
            Circle()
                .stroke(ringColor, lineWidth: 14)
                .opacity(screen.tone == .good || screen.tone == .warning ? 1 : 0.5)

            VStack(spacing: 6) {
                Image(systemName: screen.symbol)
                    .font(.system(size: 44, weight: .light))
                    .contentTransition(.symbolEffect(.replace))
                Text(screen.headline)
                    .font(.title3.weight(.semibold))
                    .contentTransition(.opacity)
            }
            .foregroundStyle(.white)
        }
        .frame(width: 200, height: 200)
        .animation(.easeInOut(duration: 0.35), value: screen)
    }

    private var ringColor: Color {
        switch screen.tone {
        case .good: .green
        case .warning: .orange
        case .bad: .red
        case .idle, .working: .blue
        }
    }
}

/// The honest one-liner under the dial. Renders the screen; decides nothing.
struct StatusCaption: View {

    let screen: PhoneScreen

    var body: some View {
        VStack(spacing: 6) {
            Text(screen.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
            if let detail = screen.detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .animation(.easeInOut(duration: 0.25), value: screen)
    }
}
