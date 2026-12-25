import AppKit
import Foundation
import MeshCore
import MeshNet
import SwiftUI
import Testing
@testable import MeshAudioApp

@Suite("SpatialStageView & Visual Theme Helpers")
@MainActor
struct SpatialStageUIHelpersTests {

    // MARK: - StageCanvasGeometry

    @Test("screenPoint and normalizedPoint round-trip accurately within padded stage bounds")
    func geometryRoundTripAndClamping() {
        let size = CGSize(width: 580, height: 232)
        let original = StageLayoutEngine.StagePoint(x: 0.25, y: 0.60)
        let screen = StageCanvasGeometry.screenPoint(x: original.x, y: original.y, in: size, isMini: false)
        let recovered = StageCanvasGeometry.normalizedPoint(from: screen, in: size, isMini: false)

        #expect(abs(recovered.x - original.x) < 1e-6)
        #expect(abs(recovered.y - original.y) < 1e-6)

        // Out-of-bounds drag locations must clamp strictly into padded stage bounds (0.06...0.94).
        let topLeft = StageCanvasGeometry.normalizedPoint(from: CGPoint(x: -100, y: -50), in: size, isMini: false)
        #expect(topLeft.x == StageLayoutEngine.minStageCoordinate)
        #expect(topLeft.y == StageLayoutEngine.minStageCoordinate)

        let bottomRight = StageCanvasGeometry.normalizedPoint(from: CGPoint(x: 999, y: 999), in: size, isMini: false)
        #expect(bottomRight.x == StageLayoutEngine.maxStageCoordinate)
        #expect(bottomRight.y == StageLayoutEngine.maxStageCoordinate)

        // Zero-size guard must never produce NaN or infinity.
        let degenerate = StageCanvasGeometry.normalizedPoint(from: CGPoint(x: 10, y: 10), in: .zero, isMini: true)
        #expect(degenerate.x.isFinite)
        #expect(degenerate.y.isFinite)
    }

    @Test("StageCanvasGeometry drag activation threshold and sticky grab-offset math")
    func dragActivationAndGrabOffsetMath() {
        let size = CGSize(width: 504, height: 232)
        let start = CGPoint(x: 240, y: 135)

        // Sub-threshold trackpad jitter (< 6 pt) stays a tap/ping, not a drag.
        #expect(
            StageCanvasGeometry.isDragActivated(
                startLocation: start,
                currentLocation: CGPoint(x: start.x + 3.0, y: start.y + 4.0),
                alreadyActivated: false
            ) == false
        )

        // Crossing 6 pt activates drag.
        #expect(
            StageCanvasGeometry.isDragActivated(
                startLocation: start,
                currentLocation: CGPoint(x: start.x + 6.0, y: start.y),
                alreadyActivated: false
            ) == true
        )

        // Once activated, dragging back to the start point stays a drag (never falsely triggers ping).
        #expect(
            StageCanvasGeometry.isDragActivated(
                startLocation: start,
                currentLocation: start,
                alreadyActivated: true
            ) == true
        )

        // Non-finite coordinates never crash or falsely activate.
        #expect(
            StageCanvasGeometry.isDragActivated(
                startLocation: start,
                currentLocation: CGPoint(x: CGFloat.nan, y: start.y),
                alreadyActivated: false
            ) == false
        )

        // Off-center grab (user clicked 24 pt below/right of node center) has zero jump at delta = 0.
        let originNormalized = StageLayoutEngine.StagePoint(x: 0.50, y: 0.44)
        let originScreen = StageCanvasGeometry.screenPoint(
            x: originNormalized.x,
            y: originNormalized.y,
            in: size,
            isMini: false
        )
        let offCenterGrab = CGPoint(x: originScreen.x + 18, y: originScreen.y + 24)
        let zeroDeltaResult = StageCanvasGeometry.draggedNormalizedPoint(
            originScreenPoint: originScreen,
            startLocation: offCenterGrab,
            currentLocation: offCenterGrab,
            in: size
        )
        #expect(abs(zeroDeltaResult.x - originNormalized.x) < 1e-6)
        #expect(abs(zeroDeltaResult.y - originNormalized.y) < 1e-6)

        // Large leftward drag clamps strictly to minStageCoordinate and lands in `.left` zone.
        let draggedFarLeft = StageCanvasGeometry.draggedNormalizedPoint(
            originScreenPoint: originScreen,
            startLocation: offCenterGrab,
            currentLocation: CGPoint(x: offCenterGrab.x - 900, y: offCenterGrab.y),
            in: size
        )
        #expect(draggedFarLeft.x == StageLayoutEngine.minStageCoordinate)
        #expect(StageLayoutEngine.dragZone(forX: draggedFarLeft.x) == .left)

        // Non-finite pointer delta falls back cleanly to origin without NaN.
        let nanDelta = StageCanvasGeometry.draggedNormalizedPoint(
            originScreenPoint: originScreen,
            startLocation: offCenterGrab,
            currentLocation: CGPoint(x: CGFloat.infinity, y: CGFloat.nan),
            in: size
        )
        #expect(abs(nanDelta.x - originNormalized.x) < 1e-6)
        #expect(abs(nanDelta.y - originNormalized.y) < 1e-6)
    }

    @Test("StageCanvasGeometry aligns tile centers above badge labels and clears header/listener bounds")
    func tileCenterAndBoundsClearance() {
        let interactiveSize = CGSize(width: 504, height: 232)
        let topMost = StageCanvasGeometry.screenPoint(
            x: 0.50,
            y: StageLayoutEngine.minStageCoordinate,
            in: interactiveSize,
            isMini: false
        )
        let bottomMost = StageCanvasGeometry.screenPoint(
            x: 0.50,
            y: StageLayoutEngine.maxStageCoordinate,
            in: interactiveSize,
            isMini: false
        )
        // Badge half-height is ~41 pt; top must clear interactive header (~34 pt) and bottom clear listener (~208 pt).
        #expect(topMost.y - 40 >= 34)
        #expect(bottomMost.y + 40 <= interactiveSize.height - 20)

        let interactiveTile = StageCanvasGeometry.tileCenter(forBadgeCenter: topMost, isMini: false)
        #expect(interactiveTile.x == topMost.x)
        #expect(interactiveTile.y < topMost.y)

        let miniTile = StageCanvasGeometry.tileCenter(forBadgeCenter: CGPoint(x: 120, y: 70), isMini: true)
        #expect(miniTile.x == 120)
        #expect(miniTile.y < 70)
    }

    @Test("connectionArc computes exact quadratic Bezier midpoint at t = 0.5")
    func connectionArcMidpointMath() {
        let start = CGPoint(x: 300, y: 80)
        let end = CGPoint(x: 120, y: 160)
        let arc = StageCanvasGeometry.connectionArc(from: start, to: end)

        let expectedMidX = 0.25 * start.x + 0.5 * arc.control.x + 0.25 * end.x
        let expectedMidY = 0.25 * start.y + 0.5 * arc.control.y + 0.25 * end.y
        #expect(abs(arc.midpoint.x - expectedMidX) < 1e-9)
        #expect(abs(arc.midpoint.y - expectedMidY) < 1e-9)
        // Diagonal arc bows gently upward so control Y is above linear midpoint Y.
        #expect(arc.control.y < (start.y + end.y) * 0.5)

        // Nearly vertical arc bows horizontally to keep the pill off the vertical symmetry axis.
        let verticalArc = StageCanvasGeometry.connectionArc(from: CGPoint(x: 200, y: 60), to: CGPoint(x: 200, y: 180))
        #expect(verticalArc.control.x > 200)
        #expect(verticalArc.midpoint.x > 200)
    }

    // MARK: - StageArcFormatter

    @Test("StageArcFormatter classifies syncing, healthy, and warning link health accurately")
    func arcHealthClassification() {
        let peerId = UUID()
        let cleanDiag = PeerNetworkDiagnostics(peerId: peerId, droppedChunks: 0, interfaceLabel: "AWDL")

        #expect(StageArcFormatter.health(telemetry: nil, diagnostics: cleanDiag) == .syncing)

        let unsynced = ClientTelemetry(bufferFillMs: 120, rttMs: 5, clockSynced: false, underrunCount: 0)
        #expect(StageArcFormatter.health(telemetry: unsynced, diagnostics: cleanDiag) == .syncing)

        let healthy = ClientTelemetry(bufferFillMs: 120, rttMs: 8.5, clockSynced: true, underrunCount: 0)
        #expect(StageArcFormatter.health(telemetry: healthy, diagnostics: cleanDiag) == .healthy)

        let highRtt = ClientTelemetry(bufferFillMs: 120, rttMs: 31.0, clockSynced: true, underrunCount: 0)
        #expect(StageArcFormatter.health(telemetry: highRtt, diagnostics: cleanDiag) == .warning)

        let lowBuffer = ClientTelemetry(bufferFillMs: 28.0, rttMs: 6.0, clockSynced: true, underrunCount: 0)
        #expect(StageArcFormatter.health(telemetry: lowBuffer, diagnostics: cleanDiag) == .warning)

        let withUnderrun = ClientTelemetry(bufferFillMs: 120, rttMs: 6.0, clockSynced: true, underrunCount: 1)
        #expect(StageArcFormatter.health(telemetry: withUnderrun, diagnostics: cleanDiag) == .warning)

        let droppedDiag = PeerNetworkDiagnostics(peerId: peerId, droppedChunks: 2, interfaceLabel: "Wi-Fi")
        #expect(StageArcFormatter.health(telemetry: healthy, diagnostics: droppedDiag) == .warning)
    }

    @Test("StageArcFormatter formats calibrated delay/distance and live telemetry midpoint pills")
    func arcMidpointLabelFormatting() {
        let peerId = UUID()
        let synced = ClientTelemetry(bufferFillMs: 150, rttMs: 12.2, clockSynced: true, underrunCount: 0)
        let awdlDiag = PeerNetworkDiagnostics(peerId: peerId, droppedChunks: 0, interfaceLabel: "AWDL")
        let otherDiag = PeerNetworkDiagnostics(peerId: peerId, droppedChunks: 0, interfaceLabel: "Other")

        // Calibrated non-zero delay: "+4.2 мс · ~1.4 м"
        let calibratedLabel = StageArcFormatter.midpointLabel(
            calibratedDelayMs: 4.2,
            telemetry: synced,
            diagnostics: awdlDiag
        )
        #expect(calibratedLabel == "+4.2 мс · ~1.4 м")

        // Calibrated 0.0 ms base speaker with synced RTT
        let baseSyncedLabel = StageArcFormatter.midpointLabel(
            calibratedDelayMs: 0.0,
            telemetry: synced,
            diagnostics: awdlDiag
        )
        #expect(baseSyncedLabel == "12 мс · 0.0 м")

        // Calibrated 0.0 ms base speaker without synced RTT
        let baseUnsyncedLabel = StageArcFormatter.midpointLabel(
            calibratedDelayMs: 0.0,
            telemetry: nil,
            diagnostics: nil
        )
        #expect(baseUnsyncedLabel == "0.0 мс · 0.0 м")

        // Uncalibrated synced RTT with AWDL interface
        let rttAwdlLabel = StageArcFormatter.midpointLabel(
            calibratedDelayMs: nil,
            telemetry: synced,
            diagnostics: awdlDiag
        )
        #expect(rttAwdlLabel == "12 мс · AWDL")

        // Uncalibrated synced RTT with generic interface
        let rttOnlyLabel = StageArcFormatter.midpointLabel(
            calibratedDelayMs: nil,
            telemetry: synced,
            diagnostics: otherDiag
        )
        #expect(rttOnlyLabel == "12 мс")

        // Syncing with known interface falls back to interface badge; otherwise "синхр…"
        #expect(
            StageArcFormatter.midpointLabel(calibratedDelayMs: nil, telemetry: nil, diagnostics: awdlDiag) == "AWDL"
        )
        #expect(
            StageArcFormatter.midpointLabel(calibratedDelayMs: nil, telemetry: nil, diagnostics: otherDiag) == "синхр…"
        )
    }

    // MARK: - Visual Theme & WindowVisibilityObserver

    @Test("Color.fromRGB converts valid 3-byte arrays and falls back safely for invalid inputs")
    func colorFromRGBFallbackBehavior() {
        let fallback = Color.orange
        #expect(Color.fromRGB(nil, fallback: fallback) == fallback)
        #expect(Color.fromRGB([], fallback: fallback) == fallback)
        #expect(Color.fromRGB([10, 20], fallback: fallback) == fallback)
        #expect(Color.fromRGB([10, 20, 30, 40], fallback: fallback) == fallback)

        let expected = Color(red: 128.0 / 255.0, green: 64.0 / 255.0, blue: 255.0 / 255.0)
        #expect(Color.fromRGB([128, 64, 255], fallback: fallback) == expected)
    }

    @Test("SpeakerRole.accentColor maps all roles to the shared visual palette")
    func speakerRoleAccentColors() {
        #expect(SpeakerRole.sub.accentColor == MeshVisualTheme.subAccent)
        #expect(SpeakerRole.subCenter.accentColor == MeshVisualTheme.subAccent)
        #expect(SpeakerRole.left.accentColor == MeshVisualTheme.leftAccent)
        #expect(SpeakerRole.right.accentColor == MeshVisualTheme.rightAccent)
        #expect(SpeakerRole.leftWithMonoBass.accentColor == MeshVisualTheme.leftWithMonoBassAccent)
        #expect(SpeakerRole.full.accentColor == MeshVisualTheme.fullAccent)
    }

    @Test("WindowObserverNSView evaluates nil window, transitions, and app-hide states safely")
    func windowObserverNilAndTeardownSafety() {
        #expect(WindowObserverNSView.evaluateVisibility(of: nil) == false)

        // All conditions visible -> true.
        #expect(
            WindowObserverNSView.evaluateVisibility(
                isWindowVisible: true,
                isMiniaturized: false,
                isOcclusionVisible: true,
                isAppHidden: false,
                isMiniaturizing: false,
                isClosing: false
            ) == true
        )

        // Mid-transition `willMiniaturize` and `willClose` must remain false even while AppKit
        // still temporarily reports `window.isVisible == true` and `!window.isMiniaturized`.
        #expect(
            WindowObserverNSView.evaluateVisibility(
                isWindowVisible: true,
                isMiniaturized: false,
                isOcclusionVisible: true,
                isAppHidden: false,
                isMiniaturizing: true,
                isClosing: false
            ) == false
        )
        #expect(
            WindowObserverNSView.evaluateVisibility(
                isWindowVisible: true,
                isMiniaturized: false,
                isOcclusionVisible: true,
                isAppHidden: false,
                isMiniaturizing: false,
                isClosing: true
            ) == false
        )

        // Hidden app (Cmd-H), occluded window (other Space / covered), or miniaturized -> false.
        #expect(
            WindowObserverNSView.evaluateVisibility(
                isWindowVisible: true,
                isMiniaturized: false,
                isOcclusionVisible: true,
                isAppHidden: true,
                isMiniaturizing: false,
                isClosing: false
            ) == false
        )
        #expect(
            WindowObserverNSView.evaluateVisibility(
                isWindowVisible: true,
                isMiniaturized: false,
                isOcclusionVisible: false,
                isAppHidden: false,
                isMiniaturizing: false,
                isClosing: false
            ) == false
        )
        #expect(
            WindowObserverNSView.evaluateVisibility(
                isWindowVisible: true,
                isMiniaturized: true,
                isOcclusionVisible: true,
                isAppHidden: false,
                isMiniaturizing: false,
                isClosing: false
            ) == false
        )

        let view = WindowObserverNSView(frame: .zero)
        view.syncVisibilityIfAttached()
        view.detachObservers()
        #expect(view.window == nil)
    }

    // MARK: - ClientVisualizerMath

    @Test("ClientVisualizerMath gates 18 fps animation strictly on connection, window visibility, mute, and calibration")
    func clientVisualizerAnimationGating() {
        #expect(
            ClientVisualizerMath.shouldAnimateVisualizer(
                isConnected: true,
                isWindowVisible: true,
                isMuted: false,
                isCalibrationBypass: false
            ) == true
        )
        #expect(
            ClientVisualizerMath.shouldAnimateVisualizer(
                isConnected: false,
                isWindowVisible: true,
                isMuted: false,
                isCalibrationBypass: false
            ) == false
        )
        #expect(
            ClientVisualizerMath.shouldAnimateVisualizer(
                isConnected: true,
                isWindowVisible: false,
                isMuted: false,
                isCalibrationBypass: false
            ) == false
        )
        #expect(
            ClientVisualizerMath.shouldAnimateVisualizer(
                isConnected: true,
                isWindowVisible: true,
                isMuted: true,
                isCalibrationBypass: false
            ) == false
        )
        #expect(
            ClientVisualizerMath.shouldAnimateVisualizer(
                isConnected: true,
                isWindowVisible: true,
                isMuted: false,
                isCalibrationBypass: true
            ) == false
        )
    }

    @Test("ClientVisualizerMath yields Party Mode cleanly during reconnects and restores on recovery")
    func clientDisplaySurfacePartyModeTransitions() {
        let master = PeerIdentity(
            id: UUID(),
            name: "MacBook Pro",
            deviceClass: .macBookPro,
            modelIdentifier: "MacBookPro18,3",
            isMaster: true
        )

        // Connected in Party Mode -> renders Party Mode surface.
        #expect(
            ClientVisualizerMath.displaySurface(for: .connected(master), isPartyMode: true) == .connectedParty
        )
        // Connected in Normal Mode -> renders dark studio standard surface.
        #expect(
            ClientVisualizerMath.displaySurface(for: .connected(master), isPartyMode: false) == .connectedStandard
        )
        // Wi-Fi drops while Party Mode is active -> immediately yields to reconnecting/disconnectable surface.
        #expect(
            ClientVisualizerMath.displaySurface(
                for: .reconnecting(attempt: 1, reason: "Wi-Fi lost"),
                isPartyMode: true
            ) == .connectingOrReconnecting
        )
        // Connecting while Party Mode flag is set -> yields to connecting surface.
        #expect(
            ClientVisualizerMath.displaySurface(
                for: .connecting("MacBook Pro"),
                isPartyMode: true
            ) == .connectingOrReconnecting
        )
        // Disconnected always routes to browsing surface regardless of Party Mode flag.
        #expect(
            ClientVisualizerMath.displaySurface(for: .disconnected, isPartyMode: true) == .browsing
        )
        #expect(
            ClientVisualizerMath.displaySurface(for: .disconnected, isPartyMode: false) == .browsing
        )
    }

    @Test("ClientVisualizerMath locate flash pulse timing is bounded and matches 2.2 s flash window")
    func clientLocateFlashPulseIsBounded() {
        #expect(ClientVisualizerMath.locateFlashPulseRepeatCount > 0)
        #expect(ClientVisualizerMath.locateFlashPulseRepeatCount % 2 == 1)
        #expect(ClientVisualizerMath.locateFlashPulseHalfCycleDuration > 0)
        let totalDuration = Double(ClientVisualizerMath.locateFlashPulseRepeatCount)
            * ClientVisualizerMath.locateFlashPulseHalfCycleDuration
        #expect(totalDuration >= 1.8 && totalDuration <= 2.3)
    }

    @Test("ClientVisualizerMath produces finite bounded bars for 16/20 bars, stereo tilt, and NaN/Inf inputs")
    func clientVisualizerBarHeightsAndSafety() {
        // Inactive state produces calm symmetric baseline.
        let inactive16 = ClientVisualizerMath.barHeights(
            barCount: 16,
            levels: .silent,
            time: 0,
            active: false
        )
        #expect(inactive16.count == 16)
        #expect(inactive16.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 0.16 })
        #expect(abs(inactive16.first! - inactive16.last!) < 1e-9)

        // Active 20-bar party mode with strong music signal stays strictly within [0.06, 1.0].
        let loudLevels = AudioLevelSnapshot(rmsLeft: 0.72, rmsRight: 0.68, bassEnergy: 0.85, peak: 0.96)
        let active20 = ClientVisualizerMath.barHeights(
            barCount: 20,
            levels: loudLevels,
            time: 12.5,
            active: true
        )
        #expect(active20.count == 20)
        #expect(active20.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 1.0 })
        #expect((active20.max() ?? 0) > 0.5)

        // Left-only stereo signal drives the left side stronger than the right side.
        let leftOnly = AudioLevelSnapshot(rmsLeft: 0.9, rmsRight: 0.0, bassEnergy: 0.0, peak: 0.0)
        let leftHeights = ClientVisualizerMath.barHeights(
            barCount: 16,
            levels: leftOnly,
            time: 0.0,
            active: true
        )
        let leftSum = leftHeights.prefix(4).reduce(0, +)
        let rightSum = leftHeights.suffix(4).reduce(0, +)
        #expect(leftSum > rightSum)

        // Non-finite time and degenerate barCount <= 0 never crash or produce NaN/Inf.
        let nanGuard = ClientVisualizerMath.barHeights(
            barCount: 0,
            levels: AudioLevelSnapshot(rmsLeft: .nan, rmsRight: .infinity, bassEnergy: -.infinity, peak: .nan),
            time: .nan,
            active: true
        )
        #expect(nanGuard.count == 1)
        #expect(nanGuard[0].isFinite && nanGuard[0] >= 0.06 && nanGuard[0] <= 1.0)
    }

    @Test("ClientVisualizerMath perceptual loudness boost makes moderate RMS visibly alive while keeping silence calm")
    func clientVisualizerPerceptualBoostAndSilenceBaseline() {
        // True silence (< 0.004) while active stays at calm symmetric studio baseline.
        let activeSilent = ClientVisualizerMath.barHeights(
            barCount: 16,
            levels: .silent,
            time: 3.7,
            active: true
        )
        #expect(activeSilent.count == 16)
        #expect(activeSilent.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 0.13 })
        #expect(abs(activeSilent.first! - activeSilent.last!) < 1e-9)

        let subThreshold = ClientVisualizerMath.barHeights(
            barCount: 16,
            levels: AudioLevelSnapshot(rmsLeft: 0.002, rmsRight: 0.002, bassEnergy: 0.002, peak: 0.003),
            time: 5.1,
            active: true
        )
        #expect(subThreshold.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 0.13 })

        // Quiet-to-moderate RMS (0.08–0.15) produces clearly expressive equalizer heights.
        let quietModerate = ClientVisualizerMath.barHeights(
            barCount: 20,
            levels: AudioLevelSnapshot(rmsLeft: 0.08, rmsRight: 0.08, bassEnergy: 0.08, peak: 0.12),
            time: 1.2,
            active: true
        )
        #expect(quietModerate.count == 20)
        #expect(quietModerate.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 1.0 })
        #expect((quietModerate.max() ?? 0) > 0.34)

        let moderate = ClientVisualizerMath.barHeights(
            barCount: 20,
            levels: AudioLevelSnapshot(rmsLeft: 0.14, rmsRight: 0.14, bassEnergy: 0.15, peak: 0.22),
            time: 1.2,
            active: true
        )
        #expect(moderate.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 1.0 })
        #expect((moderate.max() ?? 0) > 0.45)

        let silentAvg = activeSilent.reduce(0, +) / Double(activeSilent.count)
        let quietModerateAvg = quietModerate.reduce(0, +) / Double(quietModerate.count)
        let moderateAvg = moderate.reduce(0, +) / Double(moderate.count)
        #expect(quietModerateAvg > silentAvg + 0.12)
        #expect(moderateAvg > quietModerateAvg)
    }

    @Test("ClientVisualizerMath resolves ambient palette from track RGB or role accent fallback")
    func clientVisualizerAmbientPalette() {
        let trackWithRGB = NowPlayingInfo(
            title: "Midnight City",
            artist: "M83",
            sourceApp: "Spotify",
            isPlaying: true,
            accentPrimaryRGB: [220, 40, 120],
            accentSecondaryRGB: [40, 120, 240]
        )
        let paletteTrack = ClientVisualizerMath.ambientPalette(track: trackWithRGB, role: .left)
        #expect(paletteTrack.roleAccent == MeshVisualTheme.leftAccent)
        #expect(paletteTrack.primary == Color(red: 220.0 / 255.0, green: 40.0 / 255.0, blue: 120.0 / 255.0))
        #expect(paletteTrack.secondary == Color(red: 40.0 / 255.0, green: 120.0 / 255.0, blue: 240.0 / 255.0))

        // Track without RGB falls back cleanly to role accent.
        let trackNoRGB = NowPlayingInfo(title: "Track", sourceApp: "Яндекс Музыка")
        let paletteFallback = ClientVisualizerMath.ambientPalette(track: trackNoRGB, role: .right)
        #expect(paletteFallback.primary == MeshVisualTheme.rightAccent)
        #expect(paletteFallback.secondary == MeshVisualTheme.rightAccent)

        // Nil track & nil role fall back to fullAccent.
        let paletteNil = ClientVisualizerMath.ambientPalette(track: nil, role: nil)
        #expect(paletteNil.roleAccent == MeshVisualTheme.fullAccent)
        #expect(paletteNil.primary == MeshVisualTheme.fullAccent)
        #expect(paletteNil.secondary == MeshVisualTheme.fullAccent)
    }
}
