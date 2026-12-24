import Foundation
import MeshCore

/// Isolated `@MainActor` telemetry store decoupled from `MeshCoordinator`.
///
/// All high-frequency runtime metrics (1 Hz peer/client telemetry, network diagnostics,
/// live stream throughput, process health, and diagnostic logs) publish ONLY through this
/// store so the main window (`MasterDashboardView`, `ClientView`) and `MenuBarExtra`
/// never re-layout on periodic telemetry ticks.
@MainActor
public final class TelemetryStore: ObservableObject {
    @Published public var peerTelemetry: [UUID: ClientTelemetry] = [:]
    @Published public var peerNetworkDiagnostics: [UUID: PeerNetworkDiagnostics] = [:]
    @Published public var clientTelemetry: ClientTelemetry = ClientTelemetry(
        localMuted: false,
        bufferFillMs: 0,
        driftPpm: 0,
        rttMs: 0,
        jitterMs: 0,
        clockSynced: false,
        underrunCount: 0
    )
    @Published public var clientInterfaceLabel: String = "Other"
    @Published public var processHealth: ProcessHealthSnapshot = ProcessDiagnostics.capture()
    @Published public var streamBitrateKbps: Double = 0
    @Published public var streamPacketRateHz: Double = 0
    @Published public var recentLogs: [LogEntry] = []

    /// Tracks whether `DiagnosticsView` is currently visible.
    ///
    /// Kept intentionally non-`@Published` so opening/closing the sheet never causes
    /// unrelated observers to invalidate. When `false`, the 1 Hz timers skip fetching
    /// `ProcessDiagnostics` and log ring-buffer snapshots and avoid publishing
    /// diagnostics-only stream rate changes to keep idle CPU near 0%.
    public var isDiagnosticsSheetOpen: Bool = false

    private var latestStreamBitrateKbps: Double = 0
    private var latestStreamPacketRateHz: Double = 0

    /// Latest measured Master TX bitrate (kbps), including when Diagnostics is closed.
    public var currentStreamBitrateKbps: Double {
        latestStreamBitrateKbps
    }

    /// Latest measured Master TX packet rate (pkt/s), including when Diagnostics is closed.
    public var currentStreamPacketRateHz: Double {
        latestStreamPacketRateHz
    }

    public init() {}

    /// Updates `peerTelemetry` only when values actually changed, avoiding spurious SwiftUI invalidations.
    public func updatePeerTelemetry(_ newTelemetry: [UUID: ClientTelemetry]) {
        if peerTelemetry != newTelemetry {
            peerTelemetry = newTelemetry
        }
    }

    /// Updates `peerNetworkDiagnostics` only when values actually changed.
    public func updatePeerNetworkDiagnostics(_ newDiagnostics: [UUID: PeerNetworkDiagnostics]) {
        if peerNetworkDiagnostics != newDiagnostics {
            peerNetworkDiagnostics = newDiagnostics
        }
    }

    /// Removes telemetry and diagnostics entries for a disconnected peer if present.
    public func removePeer(_ peerId: UUID) {
        if peerTelemetry[peerId] != nil {
            peerTelemetry.removeValue(forKey: peerId)
        }
        if peerNetworkDiagnostics[peerId] != nil {
            peerNetworkDiagnostics.removeValue(forKey: peerId)
        }
    }

    /// Updates client telemetry and interface label only when values actually changed.
    public func updateClientTelemetry(_ newTelemetry: ClientTelemetry, interfaceLabel newLabel: String) {
        if clientTelemetry != newTelemetry {
            clientTelemetry = newTelemetry
        }
        if clientInterfaceLabel != newLabel {
            clientInterfaceLabel = newLabel
        }
    }

    /// Records live Master TX stream throughput and publishes to SwiftUI only while
    /// `DiagnosticsView` is open (avoiding unnecessary 1 Hz badge invalidations when closed).
    public func updateStreamRates(bitrateKbps: Double, packetRateHz: Double) {
        let safeBitrate = bitrateKbps.isFinite && bitrateKbps >= 0 ? bitrateKbps : 0
        let safePacketRate = packetRateHz.isFinite && packetRateHz >= 0 ? packetRateHz : 0
        latestStreamBitrateKbps = safeBitrate
        latestStreamPacketRateHz = safePacketRate

        guard isDiagnosticsSheetOpen else { return }
        if streamBitrateKbps != safeBitrate {
            streamBitrateKbps = safeBitrate
        }
        if streamPacketRateHz != safePacketRate {
            streamPacketRateHz = safePacketRate
        }
    }

    /// Immediately refreshes process health, live stream rates, and recent logs
    /// (e.g. on `DiagnosticsView.onAppear` or 1 Hz diagnostics tick).
    public func refreshDiagnosticsNow(health: ProcessHealthSnapshot? = nil) {
        let resolvedHealth = health ?? ProcessDiagnostics.capture()
        processHealth = resolvedHealth

        if streamBitrateKbps != latestStreamBitrateKbps {
            streamBitrateKbps = latestStreamBitrateKbps
        }
        if streamPacketRateHz != latestStreamPacketRateHz {
            streamPacketRateHz = latestStreamPacketRateHz
        }

        let newLogs = MeshLogger.shared.recentEntries(limit: 200)
        if recentLogs != newLogs {
            recentLogs = newLogs
        }
    }

    /// Resets session-scoped runtime telemetry when stopping or switching modes,
    /// mutating only properties that actually differ from defaults.
    public func reset() {
        if !peerTelemetry.isEmpty {
            peerTelemetry = [:]
        }
        if !peerNetworkDiagnostics.isEmpty {
            peerNetworkDiagnostics = [:]
        }
        let defaultClientTelemetry = ClientTelemetry(
            localMuted: false,
            bufferFillMs: 0,
            driftPpm: 0,
            rttMs: 0,
            jitterMs: 0,
            clockSynced: false,
            underrunCount: 0
        )
        if clientTelemetry != defaultClientTelemetry {
            clientTelemetry = defaultClientTelemetry
        }
        if clientInterfaceLabel != "Other" {
            clientInterfaceLabel = "Other"
        }
        latestStreamBitrateKbps = 0
        latestStreamPacketRateHz = 0
        if streamBitrateKbps != 0 {
            streamBitrateKbps = 0
        }
        if streamPacketRateHz != 0 {
            streamPacketRateHz = 0
        }
        if isDiagnosticsSheetOpen {
            refreshDiagnosticsNow()
        }
    }
}
