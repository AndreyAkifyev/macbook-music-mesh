import AppKit
import MeshCore
import MeshNet
import SwiftUI

// MARK: - ClientVisualizerMath

/// Pure, allocation-light math helpers driving `ClientAudioVisualizerCanvas`, ambient palettes,
/// bounded locate-flash timing, and client display surface routing.
/// Kept `internal` so unit tests can verify NaN/Inf guards, envelope shaping, animation gating,
/// and Party Mode reconnect transitions.
enum ClientVisualizerMath {
    /// Active top-level surface for `ClientView`, ensuring Party Mode automatically yields
    /// to the reconnecting/disconnectable surface if Wi-Fi drops.
    enum ClientDisplaySurface: Equatable {
        case browsing
        case connectingOrReconnecting
        case connectedStandard
        case connectedParty
    }

    /// Bounded locate-flash pulse timing (5 half-cycles * 0.44 s = 2.20 s, matching
    /// `MeshCoordinator`'s 2.2 s flash lifetime and landing on the final `true` state cleanly).
    static let locateFlashPulseHalfCycleDuration: TimeInterval = 0.44
    static let locateFlashPulseRepeatCount: Int = 5

    /// Resolves which screen surface `ClientView` renders for a given connection state & Party Mode flag.
    static func displaySurface(
        for clientState: MeshClientState,
        isPartyMode: Bool
    ) -> ClientDisplaySurface {
        switch clientState {
        case .disconnected:
            return .browsing
        case .connecting, .reconnecting:
            return .connectingOrReconnecting
        case .connected:
            return isPartyMode ? .connectedParty : .connectedStandard
        }
    }

    /// Returns `true` only when the client visualizer `TimelineView` is allowed to run at 18 fps.
    /// Guarantees 0 fps when disconnected/reconnecting, hidden/minimized/occluded, muted, or calibrating.
    static func shouldAnimateVisualizer(
        isConnected: Bool,
        isWindowVisible: Bool,
        isMuted: Bool,
        isCalibrationBypass: Bool
    ) -> Bool {
        isConnected && isWindowVisible && !isMuted && !isCalibrationBypass
    }

    /// Computes normalized `[0.06...1.0]` bar heights for a stereo + bass center-weighted spectrum.
    static func barHeights(
        barCount: Int,
        levels: AudioLevelSnapshot,
        time: TimeInterval,
        active: Bool
    ) -> [Double] {
        let count = max(1, barCount)
        let safeTime = time.isFinite ? time : 0.0

        if !active {
            return (0..<count).map { index in
                let u = count > 1 ? Double(index) / Double(count - 1) : 0.5
                let distFromCenter = abs(u - 0.5) * 2.0
                return 0.08 + 0.05 * cos(distFromCenter * .pi * 0.5)
            }
        }

        let rmsL = sanitizeUnit(Double(levels.rmsLeft))
        let rmsR = sanitizeUnit(Double(levels.rmsRight))
        let bass = sanitizeUnit(Double(levels.bassEnergy))
        let peak = sanitizeUnit(Double(levels.peak))
        let stereoAvg = (rmsL + rmsR) * 0.5
        let overallEnergy = max(stereoAvg, peak * 0.65, bass * 0.75)

        // Keep true silence (< 0.004) at a calm symmetric studio baseline without jitter.
        if overallEnergy < 0.004 {
            return (0..<count).map { index in
                let u = count > 1 ? Double(index) / Double(count - 1) : 0.5
                let distFromCenter = abs(u - 0.5) * 2.0
                return 0.08 + 0.04 * cos(distFromCenter * .pi * 0.5)
            }
        }

        let baseFloor = 0.12

        return (0..<count).map { index in
            let u = count > 1 ? Double(index) / Double(count - 1) : 0.5
            let distFromCenter = abs(u - 0.5) * 2.0

            // Smooth left-to-right stereo panning across the bar strip.
            let stereoEnergy = rmsL * (1.0 - u) + rmsR * u
            // Center-weighted bell envelope emphasizing warm bass in the middle bars.
            let centerEnvelope = 0.56 + 0.44 * cos(distFromCenter * .pi * 0.5)
            let bassWeight = max(0.0, 1.0 - distFromCenter * 1.15)
            let sparkleWeight = 0.35 + 0.45 * sin(u * .pi)

            let bandSource = max(
                stereoEnergy * 0.92 + bass * 0.65 * bassWeight,
                peak * 0.68 * sparkleWeight
            )
            let raw = min(1.0, max(0.0, bandSource))

            // Smooth deterministic per-bar harmonic ripple at 18 fps.
            let freq = 4.6 + Double((index * 5) % 7) * 0.65
            let phase = Double(index) * 0.78
            let wave = 0.74 + 0.26 * sin(safeTime * freq + phase)

            // Perceptual loudness boost makes quiet/moderate tracks visibly alive while staying bounded.
            let boosted = raw >= 0.004 ? min(1.0, pow(raw, 0.55) * 1.45) : 0.0
            let perceptual = boosted * centerEnvelope * wave
            let clamped = min(1.0, max(baseFloor, perceptual))
            return clamped.isFinite ? clamped : baseFloor
        }
    }

    /// Resolves ambient primary/secondary accent colors for the connected smart-speaker display.
    static func ambientPalette(
        track: NowPlayingInfo?,
        role: SpeakerRole?
    ) -> (primary: Color, secondary: Color, roleAccent: Color) {
        let roleAccent = role?.accentColor ?? MeshVisualTheme.fullAccent
        guard let track else {
            return (roleAccent, roleAccent, roleAccent)
        }
        let primary = Color.fromRGB(track.accentPrimaryRGB, fallback: roleAccent)
        let secondary = Color.fromRGB(track.accentSecondaryRGB, fallback: roleAccent)
        return (primary, secondary, roleAccent)
    }

    @inline(__always)
    private static func sanitizeUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, 0.0), 1.0)
    }
}

// MARK: - ClientView

struct ClientView: View {
    @ObservedObject var coordinator: MeshCoordinator

    @State private var showManualConnect: Bool = false
    @State private var showDiagnostics: Bool = false
    @State private var isWindowVisible: Bool = true
    @State private var isPartyMode: Bool = false

    private struct AmbientColorKey: Equatable {
        let isConnected: Bool
        let role: SpeakerRole?
        let hasTrack: Bool
        let primaryRGB: [UInt8]?
        let secondaryRGB: [UInt8]?
    }

    private var connectedMaster: PeerIdentity? {
        if case .connected(let master) = coordinator.clientState {
            return master
        }
        return nil
    }

    private var isConnected: Bool {
        connectedMaster != nil
    }

    private var displaySurface: ClientVisualizerMath.ClientDisplaySurface {
        ClientVisualizerMath.displaySurface(
            for: coordinator.clientState,
            isPartyMode: isPartyMode
        )
    }

    private var isShowingPartyMode: Bool {
        displaySurface == .connectedParty
    }

    private var activeRole: SpeakerRole? {
        coordinator.activeClientConfig?.role
    }

    private var activeRoleName: String {
        activeRole?.displayName ?? "Колонка"
    }

    private var isMutedHere: Bool {
        coordinator.clientLocalMuted
    }

    private var isMutedByMaster: Bool {
        coordinator.activeClientMasterMuted || (coordinator.activeClientConfig?.muted ?? false)
    }

    private var isEffectivelyMuted: Bool {
        isMutedHere || isMutedByMaster || (coordinator.clientVolumeLocked && coordinator.clientSyncedMuted)
    }

    private var isVisualizerAnimating: Bool {
        ClientVisualizerMath.shouldAnimateVisualizer(
            isConnected: isConnected,
            isWindowVisible: isWindowVisible,
            isMuted: isEffectivelyMuted,
            isCalibrationBypass: coordinator.activeClientCalibrationBypass
        )
    }

    private var ambientPalette: (primary: Color, secondary: Color, roleAccent: Color) {
        ClientVisualizerMath.ambientPalette(
            track: coordinator.clientNowPlaying,
            role: activeRole
        )
    }

    private var ambientColorKey: AmbientColorKey {
        AmbientColorKey(
            isConnected: isConnected,
            role: activeRole,
            hasTrack: coordinator.clientNowPlaying != nil,
            primaryRGB: coordinator.clientNowPlaying?.accentPrimaryRGB,
            secondaryRGB: coordinator.clientNowPlaying?.accentSecondaryRGB
        )
    }

    var body: some View {
        ZStack {
            if isConnected {
                ambientDynamicBackground
                    .ignoresSafeArea()
            }

            switch displaySurface {
            case .connectedParty:
                if let master = connectedMaster {
                    partyModeView(master: master)
                        .environment(\.colorScheme, .dark)
                        .transition(.opacity)
                } else {
                    standardLayout(isDarkStudio: false)
                }
            case .connectedStandard:
                standardLayout(isDarkStudio: true)
                    .environment(\.colorScheme, .dark)
                    .transition(.opacity)
            case .browsing, .connectingOrReconnecting:
                standardLayout(isDarkStudio: false)
            }

            if coordinator.clientLocateFlashActive {
                ClientLocateFlashOverlay(
                    roleName: activeRoleName,
                    roleAccent: ambientPalette.roleAccent,
                    isWindowVisible: isWindowVisible
                )
                .id(coordinator.clientLocateFlashToken)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .trackWindowVisibility($isWindowVisible)
        .onChange(of: coordinator.clientState) { newState in
            if case .disconnected = newState {
                isPartyMode = false
            }
        }
        .animation(.easeInOut(duration: 0.24), value: isShowingPartyMode)
        .animation(.easeInOut(duration: 0.20), value: coordinator.clientLocateFlashActive)
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView(
                coordinator: coordinator,
                telemetryStore: coordinator.telemetryStore
            )
        }
    }

    // MARK: - Ambient Dynamic Background

    private var ambientDynamicBackground: some View {
        let palette = ambientPalette
        return ZStack {
            Color(red: 0.06, green: 0.07, blue: 0.11)

            RadialGradient(
                gradient: Gradient(colors: [
                    palette.primary.opacity(isPartyMode ? 0.34 : 0.25),
                    palette.primary.opacity(0.08),
                    Color.clear
                ]),
                center: UnitPoint(x: 0.16, y: 0.18),
                startRadius: 16,
                endRadius: isPartyMode ? 440 : 360
            )

            RadialGradient(
                gradient: Gradient(colors: [
                    palette.secondary.opacity(isPartyMode ? 0.26 : 0.20),
                    palette.secondary.opacity(0.06),
                    Color.clear
                ]),
                center: UnitPoint(x: 0.86, y: 0.82),
                startRadius: 16,
                endRadius: isPartyMode ? 420 : 340
            )

            // Gentle dark vignette keeps white typography legible even on bright album covers.
            LinearGradient(
                colors: [
                    Color.black.opacity(0.14),
                    Color.black.opacity(0.04),
                    Color.black.opacity(0.28)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .animation(.easeInOut(duration: 0.75), value: ambientColorKey)
    }

    // MARK: - Standard Layout (Disconnected / Connecting / Connected Normal)

    private func standardLayout(isDarkStudio: Bool) -> some View {
        VStack(spacing: 0) {
            headerBar(isDarkStudio: isDarkStudio)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

            if isDarkStudio {
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .frame(height: 1)
            } else {
                Divider()
            }

            ScrollView {
                VStack(spacing: 16) {
                    if let errorMessage = coordinator.errorMessage {
                        errorBannerView(errorMessage, isDarkStudio: isDarkStudio)
                    }

                    if case .disconnected = coordinator.clientState {
                        browsingSection
                    } else {
                        activeConnectionSection
                    }
                }
                .padding(18)
            }
        }
    }

    private func errorBannerView(_ message: String, isDarkStudio: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(message)
                .font(.caption)
                .foregroundColor(isDarkStudio ? .white : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                coordinator.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(isDarkStudio ? .white.opacity(0.65) : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(isDarkStudio ? 0.18 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(isDarkStudio ? 0.42 : 0.32), lineWidth: 1)
        )
    }

    // MARK: - Header

    private func headerBar(isDarkStudio: Bool) -> some View {
        let palette = ambientPalette
        return HStack(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: isConnected ? statusDotColor.opacity(0.65) : .clear, radius: 4)
                Text("Колонка")
                    .font(.headline)
                    .foregroundColor(isDarkStudio ? .white : .primary)
                    .lineLimit(1)
            }
            .fixedSize()

            HStack(spacing: 5) {
                Text(coordinator.localIdentity.deviceClass.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(isDarkStudio ? .white.opacity(0.92) : .primary)
                    .lineLimit(1)
                    .fixedSize()
                Text("·")
                    .foregroundColor(isDarkStudio ? .white.opacity(0.45) : .secondary)
                Text(coordinator.localIdentity.name)
                    .font(.caption)
                    .foregroundColor(isDarkStudio ? .white.opacity(0.72) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isDarkStudio ? Color.white.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                Capsule()
                    .stroke(isDarkStudio ? Color.white.opacity(0.14) : Color.primary.opacity(0.08), lineWidth: 1)
            )
            .layoutPriority(-1)

            Spacer(minLength: 4)

            if isConnected {
                Button {
                    isPartyMode = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.semibold))
                        Text("Вечеринка")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule()
                            .fill(palette.primary.opacity(0.28))
                    )
                    .overlay(
                        Capsule()
                            .stroke(palette.primary.opacity(0.58), lineWidth: 1)
                    )
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Развернуть чистый экран умной колонки с крупным треком и визуализатором")
            }

            if isDarkStudio {
                darkGlassHeaderButton(
                    title: "Диагностика",
                    systemImage: "waveform.path.ecg",
                    helpText: "Открыть окно диагностики, сетевых метрик и логов"
                ) {
                    showDiagnostics = true
                }

                darkGlassHeaderButton(
                    title: "Назад",
                    systemImage: "chevron.left",
                    helpText: "Вернуться к выбору режима"
                ) {
                    coordinator.returnToModeSelector()
                }
            } else {
                Button {
                    showDiagnostics = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.caption.weight(.semibold))
                        Text("Диагностика")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Открыть окно диагностики, сетевых метрик и логов")

                Button {
                    coordinator.returnToModeSelector()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                        Text("Назад")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func darkGlassHeaderButton(
        title: String,
        systemImage: String,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundColor(.white.opacity(0.92))
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(Capsule().fill(Color.white.opacity(0.10)))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(helpText)
    }

    private var statusDotColor: Color {
        switch coordinator.clientState {
        case .disconnected:
            return .secondary
        case .connecting, .reconnecting:
            return .orange
        case .connected:
            return .green
        }
    }

    // MARK: - Disconnected / Browsing State

    private var browsingSection: some View {
        VStack(spacing: 14) {
            // Browsing status card
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Поиск мастера по Wi-Fi и AirDrop/AWDL…")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                }

                Toggle("Приоритет AWDL (напрямую без роутера)", isOn: $coordinator.preferAWDL)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .help("Подключаться напрямую к MacBook Мастера по Apple AWDL (как AirDrop) в обход Wi-Fi роутера; при недоступности автоматически переключится на Wi-Fi")

                if coordinator.discoveredMasters.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary.opacity(0.6))
                        Text("Мастер пока не найден")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.secondary)
                        Text("Откройте MeshAudio на основном MacBook в режиме «Мастер» — он появится в этом списке автоматически.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
                } else {
                    VStack(spacing: 8) {
                        ForEach(coordinator.discoveredMasters) { master in
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.14))
                                        .frame(width: 40, height: 40)
                                    Image(systemName: "laptopcomputer")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundColor(.accentColor)
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(master.name)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    HStack(spacing: 6) {
                                        if master.hasAWDL {
                                            Text("AWDL")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundColor(.purple)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(
                                                    Capsule()
                                                        .fill(Color.purple.opacity(0.15))
                                                )
                                                .overlay(
                                                    Capsule()
                                                        .stroke(Color.purple.opacity(0.32), lineWidth: 0.75)
                                                )
                                                .fixedSize()
                                            Text("Напрямую · готов к подключению")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        } else {
                                            Text("Bonjour / AWDL · готов к подключению")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                    }
                                }

                                Spacer(minLength: 4)

                                Button("Подключиться") {
                                    coordinator.connectToMaster(master)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.regular)
                                .fixedSize()
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.primary.opacity(0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                            )
                        }
                    }
                }
            }
            .padding(16)
            .background(cardBackground)
            .overlay(cardBorder)

            // Manual IP fallback
            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup("Подключиться по IP вручную", isExpanded: $showManualConnect) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Скопируйте IP:порт из верхней панели Мастера, если в сети заблокирован mDNS/Bonjour.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        HStack(spacing: 8) {
                            TextField("IP-адрес или IP:порт", text: $coordinator.manualHost)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    if !isManualConnectDisabled {
                                        coordinator.connectManually()
                                    }
                                }

                            TextField("Порт", text: $coordinator.manualPortText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .onSubmit {
                                    if !isManualConnectDisabled {
                                        coordinator.connectManually()
                                    }
                                }

                            Button("Подключиться") {
                                coordinator.connectManually()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isManualConnectDisabled)
                        }
                    }
                    .padding(.top, 10)
                }
                .font(.subheadline.weight(.medium))
            }
            .padding(14)
            .background(cardBackground)
            .overlay(cardBorder)
        }
    }

    private var isManualConnectDisabled: Bool {
        !ManualEndpointParser.hasSubmittableInput(
            hostInput: coordinator.manualHost,
            portInput: coordinator.manualPortText
        )
    }

    // MARK: - Active Connection State

    private var activeConnectionSection: some View {
        VStack(spacing: 14) {
            if coordinator.activeClientCalibrationBypass {
                calibrationBypassBanner(isDarkStudio: isConnected)
            }
            if coordinator.clientVolumeRevertNotice {
                volumeRevertNoticeBanner(isDarkStudio: isConnected)
            }

            if let master = connectedMaster {
                connectedHeroCard(master: master)

                if let stageLayout = coordinator.clientStageLayout, !stageLayout.nodes.isEmpty {
                    embeddedMiniStage(stageLayout: stageLayout)
                }
            } else {
                connectingStatusCard
            }

            ClientTelemetryStripView(
                telemetryStore: coordinator.telemetryStore,
                isDarkSurface: isConnected
            )
            actionButtonsRow(isDarkStudio: isConnected)
        }
    }

    private func calibrationBypassBanner(isDarkStudio: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(isDarkStudio ? ambientPalette.roleAccent : .accentColor)
            Text("Идёт акустическая калибровка задержек… Пожалуйста, не шумите 5–8 сек.")
                .font(.caption.weight(.medium))
                .foregroundColor(isDarkStudio ? .white : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            ProgressView()
                .controlSize(.small)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill((isDarkStudio ? ambientPalette.roleAccent : Color.accentColor).opacity(isDarkStudio ? 0.18 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke((isDarkStudio ? ambientPalette.roleAccent : Color.accentColor).opacity(0.38), lineWidth: 1)
        )
    }

    private func volumeRevertNoticeBanner(isDarkStudio: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption.weight(.semibold))
                .foregroundColor(isDarkStudio ? .white.opacity(0.92) : .accentColor)
            Text("Системная громкость заблокирована Мастером")
                .font(.caption.weight(.medium))
                .foregroundColor(isDarkStudio ? .white : .primary)
            Spacer()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill((isDarkStudio ? ambientPalette.primary : Color.accentColor).opacity(isDarkStudio ? 0.20 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke((isDarkStudio ? Color.white : Color.accentColor).opacity(isDarkStudio ? 0.24 : 0.36), lineWidth: 1)
        )
    }

    // MARK: - Connecting / Reconnecting Card

    private var connectingStatusCard: some View {
        VStack(spacing: 14) {
            switch coordinator.clientState {
            case .connecting(let target):
                ProgressView()
                    .controlSize(.large)
                Text("Подключение к \(target)…")
                    .font(.title3.weight(.semibold))
                Text("Установка канала передачи звука и синхронизации часов")
                    .font(.caption)
                    .foregroundColor(.secondary)

            case .reconnecting(let attempt, let reason):
                ZStack {
                    Circle()
                        .fill(Color.orange.opacity(0.15))
                        .frame(width: 64, height: 64)
                    ProgressView()
                        .controlSize(.regular)
                }
                Text("Переподключение (попытка \(attempt))…")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(.orange)
                Text(reason)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

            case .connected, .disconnected:
                EmptyView()
            }
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Smart Speaker Hero Card (Connected Normal Mode)

    private func connectedHeroCard(master: PeerIdentity) -> some View {
        let palette = ambientPalette
        let config = coordinator.activeClientConfig

        return VStack(spacing: 16) {
            // 1. Now Playing showcase OR prominent speaker role halo
            if let track = coordinator.clientNowPlaying {
                connectedNowPlayingHeader(track: track, master: master, palette: palette)
            } else {
                connectedIdleRoleHeader(config: config, master: master, roleAccent: palette.roleAccent)
            }

            // 2. Live 16-bar studio audio visualizer (18 fps when active, 0 fps when hidden/muted/calibrating)
            ClientAudioVisualizerCanvas(
                barCount: 16,
                isAnimating: isVisualizerAnimating,
                primaryAccent: palette.primary,
                secondaryAccent: palette.secondary,
                audioLevelProvider: { coordinator.sampleCurrentAudioLevels() }
            )
            .frame(height: 36)

            // 3. Role, Volume Lock, Buffer & Codec Status Pills Strip
            connectedStatusPillsStrip(config: config, palette: palette)
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(darkGlassCardBackground)
        .overlay(darkGlassCardBorder)
        .shadow(color: Color.black.opacity(0.24), radius: 14, x: 0, y: 6)
    }

    private func connectedNowPlayingHeader(
        track: NowPlayingInfo,
        master: PeerIdentity,
        palette: (primary: Color, secondary: Color, roleAccent: Color)
    ) -> some View {
        let trimmedArtist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedAlbum = track.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return HStack(alignment: .center, spacing: 16) {
            ClientArtworkTileView(
                artworkData: coordinator.clientNowPlayingArtwork,
                size: 88,
                cornerRadius: 14,
                primaryAccent: palette.primary,
                secondaryAccent: palette.secondary,
                fallbackSymbol: isEffectivelyMuted ? "speaker.slash.fill" : "music.note",
                isDimmed: isEffectivelyMuted
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if !track.sourceApp.isEmpty {
                        sourceBadge(track.sourceApp, color: palette.primary)
                    }

                    if !track.isPlaying {
                        Text("Пауза")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.white.opacity(0.75))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }

                    Spacer(minLength: 4)

                    Text("Мастер: \(master.name)")
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.white.opacity(0.55))
                        .lineLimit(1)
                }

                Text(track.title)
                    .font(.title2.weight(.bold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if !trimmedArtist.isEmpty {
                    Text(trimmedArtist)
                        .font(.headline.weight(.medium))
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                }

                if !trimmedAlbum.isEmpty {
                    Text(trimmedAlbum)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func connectedIdleRoleHeader(
        config: SpeakerConfig?,
        master: PeerIdentity,
        roleAccent: Color
    ) -> some View {
        let haloColor = isEffectivelyMuted ? Color.orange : roleAccent
        return VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(haloColor.opacity(0.18))
                    .frame(width: 72, height: 72)
                    .shadow(color: haloColor.opacity(0.45), radius: 14)

                Circle()
                    .stroke(haloColor.opacity(0.55), lineWidth: 1.5)
                    .frame(width: 72, height: 72)

                Image(systemName: isEffectivelyMuted ? "speaker.slash.fill" : "hifispeaker.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundColor(isEffectivelyMuted ? .orange : .white)
            }

            VStack(spacing: 4) {
                Text(config?.role.displayName ?? "Ожидание конфигурации…")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundColor(.white)

                Text("Мастер: \(master.name)")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.68))
            }
        }
        .padding(.top, 2)
    }

    private func connectedStatusPillsStrip(
        config: SpeakerConfig?,
        palette: (primary: Color, secondary: Color, roleAccent: Color)
    ) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let config {
                    let dspSuffix = config.hpfEnabled
                        ? "HPF \(Int(config.crossoverHz.rounded())) Гц"
                        : "Полный спектр"
                    darkGlassPill(
                        "\(config.role.displayName) · \(dspSuffix)",
                        icon: config.hpfEnabled ? "waveform.path.ecg" : "hifispeaker.fill",
                        color: palette.roleAccent
                    )
                } else {
                    darkGlassPill(
                        "Ожидание роли…",
                        icon: "hifispeaker",
                        color: palette.roleAccent
                    )
                }

                darkGlassPill(
                    "\(coordinator.activeClientLatencyMs) мс · \(coordinator.activeClientCodec.shortName)",
                    icon: "clock",
                    color: .white.opacity(0.78),
                    subtleNeutral: true
                )
            }

            if coordinator.clientVolumeLocked || isMutedHere || isMutedByMaster {
                HStack(spacing: 8) {
                    if coordinator.clientVolumeLocked {
                        if coordinator.clientSyncedMuted {
                            darkGlassPill("🔇 Заглушено Мастером", icon: "lock.fill", color: .orange)
                        } else {
                            let pct = Int(((coordinator.clientSyncedVolume ?? 0.5) * 100.0).rounded())
                            darkGlassPill(
                                "🔒 Громкость \(pct)%",
                                icon: "speaker.wave.2.fill",
                                color: palette.primary
                            )
                        }
                    }

                    if isMutedHere {
                        darkGlassPill("Звук выключен локально", icon: "speaker.slash.fill", color: .orange)
                    } else if isMutedByMaster {
                        darkGlassPill("Звук приглушён Мастером", icon: "speaker.slash.fill", color: .orange)
                    }
                }
            }
        }
    }

    private func embeddedMiniStage(stageLayout: StageLayoutSnapshot) -> some View {
        SpatialStageView(
            mode: .mini(localPeerId: coordinator.localIdentity.id),
            snapshot: stageLayout,
            highlightedNodeId: coordinator.clientLocateFlashActive ? coordinator.localIdentity.id : nil,
            highlightToken: coordinator.clientLocateFlashToken,
            isWindowVisible: isWindowVisible,
            isAudioActive: isVisualizerAnimating,
            audioLevelProvider: { coordinator.sampleCurrentAudioLevels() }
        )
    }

    // MARK: - Party / Smart Speaker Mode

    private func partyModeView(master: PeerIdentity) -> some View {
        let palette = ambientPalette
        let config = coordinator.activeClientConfig
        let track = coordinator.clientNowPlaying

        return VStack(spacing: 12) {
            // Top subtle translucent bar
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.roleAccent)
                        .frame(width: 7, height: 7)
                    Text("Вы — \(activeRoleName)")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(palette.roleAccent.opacity(0.24)))
                .overlay(Capsule().stroke(palette.roleAccent.opacity(0.55), lineWidth: 1))
                .fixedSize()

                Text(master.name)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.white.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)

                if coordinator.clientVolumeLocked {
                    if coordinator.clientSyncedMuted {
                        Text("🔇 Мастер")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.orange)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                            .fixedSize()
                    } else {
                        let pct = Int(((coordinator.clientSyncedVolume ?? 0.5) * 100.0).rounded())
                        Text("🔒 \(pct)%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundColor(.white.opacity(0.90))
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.11)))
                            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75))
                            .fixedSize()
                    }
                }

                Spacer(minLength: 6)

                Button {
                    coordinator.setClientLocalMuted(!coordinator.clientLocalMuted)
                } label: {
                    Image(systemName: coordinator.clientLocalMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(coordinator.clientLocalMuted ? .orange : .white.opacity(0.88))
                        .frame(width: 28, height: 24)
                        .background(
                            Capsule()
                                .fill(coordinator.clientLocalMuted ? Color.orange.opacity(0.22) : Color.white.opacity(0.10))
                        )
                        .overlay(
                            Capsule()
                                .stroke(coordinator.clientLocalMuted ? Color.orange.opacity(0.50) : Color.white.opacity(0.16), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(coordinator.clientLocalMuted ? "Включить звук на этом Mac" : "Выключить звук на этом Mac")

                Button {
                    showDiagnostics = true
                } label: {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.88))
                        .frame(width: 28, height: 24)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Открыть диагностику")

                Button {
                    isPartyMode = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.caption2.weight(.semibold))
                        Text("Выйти")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.26), lineWidth: 0.85))
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .help("Выйти из режима «Вечеринка» (Esc)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            )

            if coordinator.activeClientCalibrationBypass {
                calibrationBypassBanner(isDarkStudio: true)
            } else if coordinator.clientVolumeRevertNotice {
                volumeRevertNoticeBanner(isDarkStudio: true)
            }

            Spacer(minLength: 4)

            // Centerpiece: Large Cover Art + Track Info + 20-bar Visualizer
            VStack(spacing: 14) {
                ClientArtworkTileView(
                    artworkData: track != nil ? coordinator.clientNowPlayingArtwork : nil,
                    size: 156,
                    cornerRadius: 22,
                    primaryAccent: palette.primary,
                    secondaryAccent: palette.secondary,
                    fallbackSymbol: track != nil
                        ? (isEffectivelyMuted ? "speaker.slash.fill" : "music.note")
                        : (isEffectivelyMuted ? "speaker.slash.fill" : "hifispeaker.fill"),
                    isDimmed: isEffectivelyMuted
                )

                if let track {
                    let trimmedArtist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let trimmedAlbum = track.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            if !track.sourceApp.isEmpty {
                                sourceBadge(track.sourceApp, color: palette.primary)
                            }
                            if !track.isPlaying {
                                Text("Пауза")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.white.opacity(0.75))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(Color.white.opacity(0.12)))
                            }
                        }

                        Text(track.title)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.75)

                        if !trimmedArtist.isEmpty {
                            Text(trimmedArtist)
                                .font(.title3.weight(.medium))
                                .foregroundColor(.white.opacity(0.78))
                                .lineLimit(1)
                        }

                        if !trimmedAlbum.isEmpty {
                            Text(trimmedAlbum)
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.52))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 12)
                } else {
                    VStack(spacing: 6) {
                        Text(config?.role.displayName ?? "Колонка готова")
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)

                        Text("Мастер: \(master.name)")
                            .font(.title3.weight(.medium))
                            .foregroundColor(.white.opacity(0.72))

                        let spectrumText: String = {
                            if let config {
                                return config.hpfEnabled
                                    ? "HPF \(Int(config.crossoverHz.rounded())) Гц"
                                    : "Полный спектр"
                            }
                            return "Аудиопоток"
                        }()

                        Text("\(spectrumText) · \(coordinator.activeClientLatencyMs) мс · \(coordinator.activeClientCodec.shortName)")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.52))
                    }
                }

                if isMutedHere {
                    darkGlassPill("Звук выключен локально", icon: "speaker.slash.fill", color: .orange)
                } else if isMutedByMaster {
                    darkGlassPill("Звук приглушён Мастером", icon: "speaker.slash.fill", color: .orange)
                }

                ClientAudioVisualizerCanvas(
                    barCount: 20,
                    isAnimating: isVisualizerAnimating,
                    primaryAccent: palette.primary,
                    secondaryAccent: palette.secondary,
                    audioLevelProvider: { coordinator.sampleCurrentAudioLevels() }
                )
                .frame(maxWidth: 460)
                .frame(height: 44)
                .padding(.top, 2)
            }

            Spacer(minLength: 4)

            // Bottom compact mini 2D room stage
            if let stageLayout = coordinator.clientStageLayout, !stageLayout.nodes.isEmpty {
                embeddedMiniStage(stageLayout: stageLayout)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Action Buttons Row

    private func actionButtonsRow(isDarkStudio: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                coordinator.setClientLocalMuted(!coordinator.clientLocalMuted)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: coordinator.clientLocalMuted ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    Text(coordinator.clientLocalMuted ? "Включить звук" : "Выключить звук здесь")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(coordinator.clientLocalMuted ? .green : .orange)
            .controlSize(.large)

            if isDarkStudio {
                Button {
                    coordinator.disconnectClient()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle")
                        Text("Отключиться")
                            .fontWeight(.medium)
                    }
                    .foregroundColor(.white.opacity(0.92))
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.11))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.white.opacity(0.22), lineWidth: 0.9)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    coordinator.disconnectClient()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle")
                        Text("Отключиться")
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    // MARK: - Helpers

    private func sourceBadge(_ sourceApp: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "music.note")
                .font(.system(size: 9, weight: .bold))
            Text(sourceApp)
                .font(.caption2.weight(.semibold))
        }
        .foregroundColor(.white.opacity(0.95))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.28)))
        .overlay(Capsule().stroke(color.opacity(0.55), lineWidth: 0.75))
        .fixedSize()
    }

    private func darkGlassPill(
        _ text: String,
        icon: String,
        color: Color,
        subtleNeutral: Bool = false
    ) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(
            Capsule()
                .fill(subtleNeutral ? Color.white.opacity(0.08) : color.opacity(0.18))
        )
        .overlay(
            Capsule()
                .stroke(subtleNeutral ? Color.white.opacity(0.14) : color.opacity(0.40), lineWidth: 0.75)
        )
        .foregroundColor(subtleNeutral ? color : .white.opacity(0.95))
    }

    private var darkGlassCardBackground: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.065))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.055),
                            Color.clear
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
        }
    }

    private var darkGlassCardBorder: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.20),
                        Color.white.opacity(0.06)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
    }
}

// MARK: - ClientArtworkTileView

/// Lazily decodes compressed JPEG album artwork into a cached `@State` `NSImage`
/// ONLY when `artworkData` changes, preventing redundant decoding on view body updates.
private struct ClientArtworkTileView: View {
    let artworkData: Data?
    let size: CGFloat
    let cornerRadius: CGFloat
    let primaryAccent: Color
    let secondaryAccent: Color
    let fallbackSymbol: String
    let isDimmed: Bool

    @State private var decodedArtwork: NSImage? = nil
    @State private var lastDecodedArtworkData: Data? = nil
    @State private var hasDecodedOnce: Bool = false

    var body: some View {
        ZStack {
            if let decodedArtwork {
                Image(nsImage: decodedArtwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(0.22), lineWidth: 1)
                    )
                    .opacity(isDimmed ? 0.55 : 1.0)
            } else {
                // Stylized vinyl/speaker disc fallback when no JPEG cover art is present.
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    primaryAccent.opacity(isDimmed ? 0.35 : 0.85),
                                    secondaryAccent.opacity(isDimmed ? 0.25 : 0.65),
                                    Color(red: 0.08, green: 0.09, blue: 0.14)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    // Subtle concentric vinyl grooves
                    Circle()
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        .frame(width: size * 0.74, height: size * 0.74)

                    Circle()
                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                        .frame(width: size * 0.52, height: size * 0.52)

                    Circle()
                        .fill(Color.black.opacity(0.22))
                        .frame(width: size * 0.38, height: size * 0.38)

                    Image(systemName: fallbackSymbol)
                        .font(.system(size: size * 0.28, weight: .semibold))
                        .foregroundColor(.white.opacity(isDimmed ? 0.60 : 0.95))
                }
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(Color.white.opacity(0.22), lineWidth: 1)
                )
            }
        }
        .shadow(
            color: (isDimmed ? Color.black : primaryAccent).opacity(size > 120 ? 0.45 : 0.36),
            radius: size > 120 ? 24 : 14,
            x: 0,
            y: size > 120 ? 10 : 5
        )
        .onAppear {
            updateDecodedArtwork(from: artworkData)
        }
        .onChange(of: artworkData) { newData in
            updateDecodedArtwork(from: newData)
        }
    }

    private func updateDecodedArtwork(from data: Data?) {
        if hasDecodedOnce && lastDecodedArtworkData == data {
            return
        }
        hasDecodedOnce = true
        lastDecodedArtworkData = data
        guard let data, !data.isEmpty else {
            decodedArtwork = nil
            return
        }
        decodedArtwork = NSImage(data: data)
    }
}

// MARK: - ClientAudioVisualizerCanvas

/// Studio-grade vertical bar visualizer rendered in a single `Canvas` at most 18 fps.
///
/// Strictly enforces the CPU/heat budget:
/// - Reads `audioLevelProvider()` directly without `@Published`.
/// - Completely UNMOUNTS `TimelineView` when `isAnimating == false` (0 fps when hidden/muted/calibrating).
private struct ClientAudioVisualizerCanvas: View {
    let barCount: Int
    let isAnimating: Bool
    let primaryAccent: Color
    let secondaryAccent: Color
    let audioLevelProvider: () -> AudioLevelSnapshot

    var body: some View {
        Group {
            if isAnimating {
                TimelineView(.periodic(from: .now, by: 1.0 / 18.0)) { timeline in
                    visualizerCanvas(
                        time: timeline.date.timeIntervalSinceReferenceDate,
                        active: true
                    )
                }
            } else {
                visualizerCanvas(time: 0, active: false)
            }
        }
        .accessibilityHidden(true)
    }

    private func visualizerCanvas(time: TimeInterval, active: Bool) -> some View {
        Canvas { context, size in
            guard size.width > 4, size.height > 4 else { return }

            let count = max(1, barCount)
            let idealSpacing: CGFloat = count >= 20 ? 5.0 : 6.0
            let spacing = min(idealSpacing, max(1.0, (size.width / CGFloat(count)) * 0.35))
            let totalSpacing = spacing * CGFloat(count - 1)
            let barWidth = max(1.5, (size.width - totalSpacing) / CGFloat(count))
            let minBarHeight: CGFloat = min(4.0, size.height)

            let levels = active ? audioLevelProvider() : .silent
            let heights = ClientVisualizerMath.barHeights(
                barCount: count,
                levels: levels,
                time: time,
                active: active
            )

            let gradient = Gradient(colors: [
                primaryAccent,
                secondaryAccent
            ])
            let shading = GraphicsContext.Shading.linearGradient(
                gradient,
                startPoint: CGPoint(x: 0, y: size.height * 0.5),
                endPoint: CGPoint(x: size.width, y: size.height * 0.5)
            )

            for index in 0..<count {
                let normalizedHeight = heights[index]
                let barHeight = max(minBarHeight, size.height * CGFloat(normalizedHeight))
                let x = CGFloat(index) * (barWidth + spacing)
                let y = (size.height - barHeight) * 0.5
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)

                context.opacity = active ? (0.48 + 0.52 * normalizedHeight) : 0.24
                context.fill(path, with: shading)
            }
        }
    }
}

// MARK: - ClientLocateFlashOverlay

/// Luminous `"Это я!"` screen-edge glow and floating sonar banner shown when Master pings this speaker.
private struct ClientLocateFlashOverlay: View {
    let roleName: String
    let roleAccent: Color
    let isWindowVisible: Bool

    @State private var pulse: Bool = false

    var body: some View {
        ZStack {
            // Soft outer halo along window perimeter
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(roleAccent.opacity(pulse ? 0.65 : 0.28), lineWidth: 10)
                .blur(radius: 6)
                .padding(2)

            // Crisp luminous border
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(roleAccent.opacity(pulse ? 1.0 : 0.55), lineWidth: 4)
                .padding(2)

            // Floating top banner
            VStack {
                HStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(roleAccent)
                    Text("Это я! · \(roleName)")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(
                    Capsule()
                        .fill(Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.92))
                )
                .overlay(
                    Capsule()
                        .stroke(roleAccent.opacity(0.90), lineWidth: 1.5)
                )
                .shadow(color: roleAccent.opacity(0.55), radius: 14, x: 0, y: 4)
                .scaleEffect(pulse ? 1.03 : 0.98)
                .padding(.top, 14)

                Spacer()
            }
        }
        .onAppear {
            updatePulseAnimation(visible: isWindowVisible)
        }
        .onChange(of: isWindowVisible) { visible in
            updatePulseAnimation(visible: visible)
        }
    }

    private func updatePulseAnimation(visible: Bool) {
        if visible {
            pulse = false
            withAnimation(
                .easeInOut(duration: ClientVisualizerMath.locateFlashPulseHalfCycleDuration)
                    .repeatCount(ClientVisualizerMath.locateFlashPulseRepeatCount, autoreverses: true)
            ) {
                pulse = true
            }
        } else {
            withAnimation(.linear(duration: 0.01)) {
                pulse = false
            }
        }
    }
}

// MARK: - Isolated Client Telemetry Strip

/// Isolated view observing ONLY `TelemetryStore` so `ClientView` remains completely idle
/// between discrete state/config changes while telemetry updates at 1 Hz.
private struct ClientTelemetryStripView: View {
    @ObservedObject var telemetryStore: TelemetryStore
    let isDarkSurface: Bool

    var body: some View {
        let t = telemetryStore.clientTelemetry
        let iface = telemetryStore.clientInterfaceLabel
        let ifaceColor: Color = {
            switch iface {
            case "AWDL": return isDarkSurface ? Color(red: 0.78, green: 0.58, blue: 1.0) : .purple
            case "Wi-Fi": return isDarkSurface ? MeshVisualTheme.leftAccent : .blue
            case "Ethernet": return isDarkSurface ? MeshVisualTheme.fullAccent : .green
            case "Local": return isDarkSurface ? Color(red: 0.30, green: 0.86, blue: 0.84) : .teal
            default: return isDarkSurface ? .white.opacity(0.62) : .secondary
            }
        }()

        let neutralValueColor: Color = isDarkSurface ? .white.opacity(0.95) : .primary
        let dimValueColor: Color = isDarkSurface ? .white.opacity(0.62) : .secondary

        return HStack(spacing: 8) {
            telemetryCell(
                title: "Сеть",
                value: iface,
                color: ifaceColor
            )
            telemetryCell(
                title: "Часы",
                value: t.clockSynced ? "Синхр." : "Поиск…",
                color: t.clockSynced ? .green : .orange
            )
            telemetryCell(
                title: "RTT",
                value: t.clockSynced ? String(format: "%.1f мс", t.rttMs) : "—",
                color: t.clockSynced && t.rttMs > 25 ? .orange : neutralValueColor
            )
            telemetryCell(
                title: "Буфер",
                value: String(format: "%.0f мс", t.bufferFillMs),
                color: t.clockSynced && t.bufferFillMs < 35 ? .orange : neutralValueColor
            )
            telemetryCell(
                title: "Дрейф",
                value: t.clockSynced ? String(format: "%+.0f ppm", t.driftPpm) : "—",
                color: neutralValueColor
            )
            telemetryCell(
                title: "Обрывы",
                value: "\(t.underrunCount)",
                color: t.underrunCount > 0 ? .orange : dimValueColor
            )
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDarkSurface ? Color.white.opacity(0.07) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isDarkSurface ? Color.white.opacity(0.14) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func telemetryCell(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundColor(isDarkSurface ? .white.opacity(0.62) : .secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundColor(color)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}
