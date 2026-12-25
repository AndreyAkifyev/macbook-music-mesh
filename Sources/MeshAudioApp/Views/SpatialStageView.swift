import MeshCore
import SwiftUI

// MARK: - SpatialStageMode

/// Presentation mode for `SpatialStageView`.
enum SpatialStageMode: Equatable {
    /// Full interactive acoustic stage for `MasterDashboardView` (~232 pt tall).
    case interactive
    /// Compact read-only radar for `ClientView` (~138 pt tall) highlighting `localPeerId`.
    case mini(localPeerId: UUID)

    var isMini: Bool {
        if case .mini = self { return true }
        return false
    }

    var localPeerId: UUID? {
        if case .mini(let id) = self { return id }
        return nil
    }
}

// MARK: - Pure Stage Geometry & Arc Formatting Helpers

/// Deterministic screen-space projection helpers shared by stage arcs, pulses, drag zones, and nodes.
enum StageCanvasGeometry {
    /// Minimum pointer travel (in stage canvas points) before a press transitions from a
    /// click-to-ping tap into an interactive drag gesture.
    static let dragActivationDistance: CGFloat = 6.0

    /// Inner padded rect in canvas coordinates where normalized `0.0...1.0` positions map safely
    /// without clipping node badges, labels, header controls, or the bottom listener anchor.
    static func innerRect(in size: CGSize, isMini: Bool) -> CGRect {
        let horizontalInset: CGFloat = isMini ? 44 : 56
        let topInset: CGFloat = isMini ? 36 : 72
        let bottomInset: CGFloat = isMini ? 40 : 62

        let width = max(1, size.width - horizontalInset * 2)
        let height = max(1, size.height - topInset - bottomInset)
        return CGRect(x: horizontalInset, y: topInset, width: width, height: height)
    }

    /// Returns the visual center of a speaker node's squircle laptop tile given the geometric
    /// center of its full `StageNodeBadgeView` (`tile + device name + role pill`).
    ///
    /// Aligns Bezier connection arcs and live acoustic pulse halos with the exact tile center
    /// rather than the text labels beneath it.
    static func tileCenter(forBadgeCenter center: CGPoint, isMini: Bool) -> CGPoint {
        CGPoint(x: center.x, y: center.y - (isMini ? 13.5 : 17.0))
    }

    /// Returns `true` once pointer movement from `startLocation` to `currentLocation` crosses
    /// `dragActivationDistance`, remaining sticky (`true`) for the rest of the gesture.
    static func isDragActivated(
        startLocation: CGPoint,
        currentLocation: CGPoint,
        alreadyActivated: Bool
    ) -> Bool {
        if alreadyActivated {
            return true
        }
        let dx = currentLocation.x - startLocation.x
        let dy = currentLocation.y - startLocation.y
        guard dx.isFinite, dy.isFinite else {
            return false
        }
        return hypot(dx, dy) >= dragActivationDistance
    }

    /// Computes the clamped normalized stage position for a dragged node by applying the
    /// stage-space pointer delta to `originScreenPoint`, preventing any initial grab-offset jump
    /// or moving-node coordinate feedback loop.
    static func draggedNormalizedPoint(
        originScreenPoint: CGPoint,
        startLocation: CGPoint,
        currentLocation: CGPoint,
        in size: CGSize
    ) -> StageLayoutEngine.StagePoint {
        let dx = currentLocation.x - startLocation.x
        let dy = currentLocation.y - startLocation.y
        let targetScreenPoint = CGPoint(
            x: originScreenPoint.x + (dx.isFinite ? dx : 0),
            y: originScreenPoint.y + (dy.isFinite ? dy : 0)
        )
        return normalizedPoint(from: targetScreenPoint, in: size, isMini: false)
    }

    /// Maps a normalized `(x, y)` coordinate into canvas screen space.
    static func screenPoint(
        x: Double,
        y: Double,
        in size: CGSize,
        isMini: Bool
    ) -> CGPoint {
        let rect = innerRect(in: size, isMini: isMini)
        let clampedX = StageLayoutEngine.clampNormalized(x)
        let clampedY = StageLayoutEngine.clampNormalized(y)
        return CGPoint(
            x: rect.minX + CGFloat(clampedX) * rect.width,
            y: rect.minY + CGFloat(clampedY) * rect.height
        )
    }

    /// Maps a canvas screen coordinate back into a clamped `StageLayoutEngine.StagePoint`.
    static func normalizedPoint(
        from location: CGPoint,
        in size: CGSize,
        isMini: Bool
    ) -> StageLayoutEngine.StagePoint {
        let rect = innerRect(in: size, isMini: isMini)
        let rawX = Double((location.x - rect.minX) / max(rect.width, 1))
        let rawY = Double((location.y - rect.minY) / max(rect.height, 1))
        return StageLayoutEngine.StagePoint(x: rawX, y: rawY).clampedToStageBounds
    }

    /// Computes a graceful quadratic Bezier control point and exact curve midpoint `B(0.5)`
    /// between `start` (Master) and `end` (Air).
    static func connectionArc(from start: CGPoint, to end: CGPoint) -> (control: CGPoint, midpoint: CGPoint) {
        let midX = (start.x + end.x) * 0.5
        let midY = (start.y + end.y) * 0.5
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)

        // Bow slightly upward/outward proportional to span length for clean visual separation.
        let bow = min(28, max(10, distance * 0.14))
        let controlX: CGFloat
        let controlY: CGFloat
        if abs(dx) < 12 {
            // Nearly vertical connection: gently bow right so label stays legible off-center.
            controlX = midX + bow
            controlY = midY
        } else {
            controlX = midX
            controlY = midY - bow
        }

        let control = CGPoint(x: controlX, y: controlY)
        // Quadratic Bezier evaluated at t = 0.5: 0.25*P0 + 0.5*C + 0.25*P1
        let midpoint = CGPoint(
            x: 0.25 * start.x + 0.5 * control.x + 0.25 * end.x,
            y: 0.25 * start.y + 0.5 * control.y + 0.25 * end.y
        )
        return (control, midpoint)
    }

    /// Screen-space X coordinate for a normalized horizontal zone boundary (`leftZoneMaxX` / `rightZoneMinX`).
    static func zoneBoundaryX(_ normalizedX: Double, in size: CGSize, isMini: Bool) -> CGFloat {
        let rect = innerRect(in: size, isMini: isMini)
        return rect.minX + CGFloat(StageLayoutEngine.clampNormalized(normalizedX)) * rect.width
    }
}

/// Link health classification for curved Master→Air connection arcs.
enum StageArcHealth: Equatable {
    case syncing
    case healthy
    case warning

    var color: Color {
        switch self {
        case .syncing:
            return Color.white.opacity(0.32)
        case .healthy:
            return Color(red: 0.22, green: 0.84, blue: 0.64)
        case .warning:
            return Color(red: 0.96, green: 0.68, blue: 0.22)
        }
    }
}

/// Pure formatting helpers for connection-arc telemetry & calibration pills.
enum StageArcFormatter {
    static func health(
        telemetry: ClientTelemetry?,
        diagnostics: PeerNetworkDiagnostics?
    ) -> StageArcHealth {
        guard let telemetry, telemetry.clockSynced else {
            return .syncing
        }
        let drops = diagnostics?.droppedChunks ?? 0
        if telemetry.rttMs > 25.0 || telemetry.bufferFillMs < 35.0 || telemetry.underrunCount > 0 || drops > 0 {
            return .warning
        }
        return .healthy
    }

    static func midpointLabel(
        calibratedDelayMs: Double?,
        telemetry: ClientTelemetry?,
        diagnostics: PeerNetworkDiagnostics?
    ) -> String {
        if let delay = calibratedDelayMs, delay.isFinite {
            let meters = StageLayoutEngine.estimatedDistanceDeltaMeters(delayMs: delay)
            if abs(delay) < 0.05 {
                if let telemetry, telemetry.clockSynced {
                    return String(format: "%.0f мс · 0.0 м", telemetry.rttMs)
                }
                return "0.0 мс · 0.0 м"
            }
            return String(format: "%+.1f мс · ~%.1f м", delay, meters)
        }

        let iface = diagnostics?.interfaceLabel
        let validIface: String? = (iface != nil && iface != "Other" && !(iface?.isEmpty ?? true)) ? iface : nil

        if let telemetry, telemetry.clockSynced {
            if let validIface {
                return String(format: "%.0f мс · %@", telemetry.rttMs, validIface)
            }
            return String(format: "%.0f мс", telemetry.rttMs)
        }

        if let validIface {
            return validIface
        }
        return "синхр…"
    }
}

// MARK: - SpatialStageView

/// Studio-grade 2D acoustic stage visualization supporting both the interactive Master stage
/// and the compact Client radar.
///
/// Performance & CPU architecture:
/// - `SpatialStageView` holds `telemetryStore` as a plain non-observed reference and hands it
///   ONLY to `StageConnectionArcsOverlay`, so neither `MasterDashboardView` nor `SpatialStageView`
///   re-renders on 1 Hz telemetry ticks.
/// - `StageAudioPulseCanvas` runs at 18 fps ONLY when `isWindowVisible && isAudioActive`, reading
///   `audioLevelProvider()` directly without `@Published` and unmounting its `TimelineView` when paused.
struct SpatialStageView: View {
    private static let coordinateSpaceName = "meshSpatialStageCanvas"

    let mode: SpatialStageMode
    let snapshot: StageLayoutSnapshot
    /// Non-observed reference forwarded strictly to `StageConnectionArcsOverlay`.
    let telemetryStore: TelemetryStore?
    let highlightedNodeId: UUID?
    let highlightToken: UInt64
    let isWindowVisible: Bool
    let isAudioActive: Bool
    let isCalibrating: Bool
    let canTestClick: Bool
    let audioLevelProvider: () -> AudioLevelSnapshot
    let onDragNode: ((UUID, StageLayoutEngine.StagePoint, Bool) -> Void)?
    let onPingNode: ((UUID) -> Void)?
    let onResetPositions: (() -> Void)?
    let onTestClick: (() -> Void)?

    private struct ActiveStageDrag: Equatable {
        let nodeId: UUID
        let isMaster: Bool
        let originScreenPoint: CGPoint
        let hasExceededThreshold: Bool
        let previewPoint: StageLayoutEngine.StagePoint
    }

    @GestureState private var activeDrag: ActiveStageDrag? = nil
    @State private var dragSession: ActiveStageDrag? = nil

    init(
        mode: SpatialStageMode,
        snapshot: StageLayoutSnapshot,
        telemetryStore: TelemetryStore? = nil,
        highlightedNodeId: UUID? = nil,
        highlightToken: UInt64 = 0,
        isWindowVisible: Bool = true,
        isAudioActive: Bool = false,
        isCalibrating: Bool = false,
        canTestClick: Bool = true,
        audioLevelProvider: @escaping () -> AudioLevelSnapshot = { .silent },
        onDragNode: ((UUID, StageLayoutEngine.StagePoint, Bool) -> Void)? = nil,
        onPingNode: ((UUID) -> Void)? = nil,
        onResetPositions: (() -> Void)? = nil,
        onTestClick: (() -> Void)? = nil
    ) {
        self.mode = mode
        self.snapshot = snapshot
        self.telemetryStore = telemetryStore
        self.highlightedNodeId = highlightedNodeId
        self.highlightToken = highlightToken
        self.isWindowVisible = isWindowVisible
        self.isAudioActive = isAudioActive
        self.isCalibrating = isCalibrating
        self.canTestClick = canTestClick
        self.audioLevelProvider = audioLevelProvider
        self.onDragNode = onDragNode
        self.onPingNode = onPingNode
        self.onResetPositions = onResetPositions
        self.onTestClick = onTestClick
    }

    private var stageHeight: CGFloat {
        mode.isMini ? 138 : 232
    }

    private var effectiveActiveDrag: ActiveStageDrag? {
        guard !mode.isMini,
              !isCalibrating,
              let drag = activeDrag,
              drag.hasExceededThreshold,
              snapshot.nodes.contains(where: { $0.id == drag.nodeId }) else {
            return nil
        }
        return drag
    }

    private var isShowingDragZones: Bool {
        guard let drag = effectiveActiveDrag else { return false }
        return !drag.isMaster
    }

    private var activeDragZone: StageLayoutEngine.DragZone {
        StageLayoutEngine.dragZone(forX: effectiveActiveDrag?.previewPoint.x ?? 0.5)
    }

    private var hasAudibleNode: Bool {
        snapshot.nodes.contains(where: { !$0.isMuted && !$0.isBroadcastOnly })
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size

            ZStack {
                // 1. Dark-glass acoustic room backdrop
                stageBackdrop

                // 2. Static acoustic concentric distance arcs & subtle orientation cues
                StageAcousticGridCanvas(isMini: mode.isMini)
                    .allowsHitTesting(false)

                // 3. Drag-to-channel zone illumination (interactive mode while dragging a client Air)
                if isShowingDragZones {
                    dragZoneOverlay(in: size)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }

                // 4. Connection arcs (isolated TelemetryStore observer on Master; static subtle arcs on Mini)
                if !mode.isMini, let telemetryStore {
                    StageConnectionArcsOverlay(
                        nodes: snapshot.nodes,
                        stageSize: size,
                        telemetryStore: telemetryStore,
                        draggingNodeId: effectiveActiveDrag?.nodeId,
                        dragPreviewPoint: effectiveActiveDrag?.previewPoint
                    )
                    .allowsHitTesting(false)
                } else {
                    StageMiniArcsCanvas(nodes: snapshot.nodes, stageSize: size)
                        .allowsHitTesting(false)
                }

                // 5. Lightweight 18 fps live audio pulse layer (unmounted when window hidden, idle, or all muted)
                StageAudioPulseCanvas(
                    nodes: snapshot.nodes,
                    stageSize: size,
                    isMini: mode.isMini,
                    isAnimating: isWindowVisible && isAudioActive && hasAudibleNode,
                    draggingNodeId: effectiveActiveDrag?.nodeId,
                    dragPreviewPoint: effectiveActiveDrag?.previewPoint,
                    audioLevelProvider: audioLevelProvider
                )
                .allowsHitTesting(false)

                // 6. Listener anchor at bottom center
                listenerAnchor
                    .position(x: size.width * 0.5, y: size.height - (mode.isMini ? 13 : 16))
                    .allowsHitTesting(false)

                // 7. Speaker nodes (or calm empty state while initializing)
                if snapshot.nodes.isEmpty {
                    Text(mode.isMini ? "Ожидание схемы сцены…" : "Инициализация сцены…")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.45))
                } else {
                    ForEach(snapshot.nodes) { node in
                        nodeLayer(for: node, in: size)
                    }
                }

                // 8. Top overlays (Interactive header & live drag snap preview pill)
                if !mode.isMini {
                    VStack(spacing: 6) {
                        interactiveHeaderBar
                        if isShowingDragZones {
                            dragSnapPreviewPill(zone: activeDragZone)
                                .transition(.opacity)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                } else {
                    VStack {
                        miniHeaderBar
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 7)
                }
            }
            .coordinateSpace(name: Self.coordinateSpaceName)
        }
        .frame(height: stageHeight)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.18),
                            Color.white.opacity(0.05)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.16), radius: 8, x: 0, y: 3)
        .animation(.easeOut(duration: 0.16), value: isShowingDragZones)
        .onChange(of: activeDrag) { newDrag in
            if newDrag == nil {
                dragSession = nil
            }
        }
    }

    // MARK: - Backdrop & Listener Anchor

    private var stageBackdrop: some View {
        ZStack {
            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.12, green: 0.14, blue: 0.20),
                    Color(red: 0.08, green: 0.09, blue: 0.13)
                ]),
                center: UnitPoint(x: 0.5, y: 0.72),
                startRadius: 16,
                endRadius: 340
            )

            // Subtle ambient studio sheen along top edge
            LinearGradient(
                colors: [
                    Color.white.opacity(0.045),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: UnitPoint(x: 0.5, y: 0.35)
            )
        }
    }

    private var listenerAnchor: some View {
        HStack(spacing: 4) {
            Image(systemName: "headphones")
                .font(.system(size: mode.isMini ? 9 : 10, weight: .semibold))
            if !mode.isMini {
                Text("Слушатель")
                    .font(.system(size: 10, weight: .medium))
            }
        }
        .foregroundColor(.white.opacity(0.55))
        .padding(.horizontal, mode.isMini ? 6 : 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.07))
        )
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
        )
    }

    // MARK: - Header Overlays

    private var interactiveHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hifispeaker.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                Text("Сцена колонок")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white.opacity(0.92))
                    .fixedSize()

                if snapshot.calibrated {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Калибровано")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 0.28, green: 0.90, blue: 0.68))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.20, green: 0.80, blue: 0.56).opacity(0.18))
                    )
                    .overlay(
                        Capsule()
                            .stroke(Color(red: 0.20, green: 0.80, blue: 0.56).opacity(0.35), lineWidth: 0.75)
                    )
                    .fixedSize()
                } else {
                    Text("Клик — найти · Перетащите — L/R")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.48))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)

            if let onResetPositions {
                stageGlassButton(
                    title: "Сбросить",
                    systemImage: "arrow.counterclockwise",
                    disabled: isCalibrating || snapshot.nodes.isEmpty,
                    helpText: "Вернуть колонки на позиции по умолчанию",
                    action: onResetPositions
                )
            }

            if let onTestClick {
                stageGlassButton(
                    title: "Клик",
                    systemImage: "metronome.fill",
                    disabled: isCalibrating || !canTestClick,
                    helpText: "Отправить синхронный тестовый клик на все колонки",
                    action: onTestClick
                )
            }
        }
    }

    private var miniHeaderBar: some View {
        HStack(spacing: 6) {
            Text("Сцена")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.62))
            if snapshot.calibrated {
                Circle()
                    .fill(Color(red: 0.22, green: 0.84, blue: 0.64))
                    .frame(width: 5, height: 5)
            }
            Spacer()
        }
    }

    private func stageGlassButton(
        title: String,
        systemImage: String,
        disabled: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundColor(.white.opacity(disabled ? 0.35 : 0.88))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.white.opacity(disabled ? 0.05 : 0.11))
            )
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(disabled ? 0.06 : 0.18), lineWidth: 0.75)
            )
            .fixedSize()
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(helpText)
    }

    // MARK: - Drag-to-Channel Zone Overlay

    private func dragZoneOverlay(in size: CGSize) -> some View {
        let leftX = StageCanvasGeometry.zoneBoundaryX(
            StageLayoutEngine.leftZoneMaxX,
            in: size,
            isMini: false
        )
        let rightX = StageCanvasGeometry.zoneBoundaryX(
            StageLayoutEngine.rightZoneMinX,
            in: size,
            isMini: false
        )
        let leftWidth = max(0, leftX)
        let centerWidth = max(0, rightX - leftX)
        let rightWidth = max(0, size.width - rightX)
        let currentZone = activeDragZone

        return ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                zoneColumn(
                    label: "ЛЕВЫЙ",
                    color: MeshVisualTheme.leftAccent,
                    isActive: currentZone == .left,
                    width: leftWidth
                )
                zoneColumn(
                    label: "ЦЕНТР",
                    color: MeshVisualTheme.fullAccent,
                    isActive: currentZone == .center,
                    width: centerWidth
                )
                zoneColumn(
                    label: "ПРАВЫЙ",
                    color: MeshVisualTheme.rightAccent,
                    isActive: currentZone == .right,
                    width: rightWidth
                )
            }

            // Crisp dashed vertical boundaries at leftZoneMaxX & rightZoneMinX
            Path { path in
                path.move(to: CGPoint(x: leftX, y: 36))
                path.addLine(to: CGPoint(x: leftX, y: size.height - 26))
                path.move(to: CGPoint(x: rightX, y: 36))
                path.addLine(to: CGPoint(x: rightX, y: size.height - 26))
            }
            .stroke(
                Color.white.opacity(0.24),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )
        }
    }

    private func zoneColumn(
        label: String,
        color: Color,
        isActive: Bool,
        width: CGFloat
    ) -> some View {
        ZStack(alignment: .bottom) {
            Rectangle()
                .fill(color.opacity(isActive ? 0.16 : 0.04))
            Text(label)
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundColor(color.opacity(isActive ? 0.92 : 0.42))
                .padding(.bottom, 34)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
    }

    private func dragSnapPreviewPill(zone: StageLayoutEngine.DragZone) -> some View {
        let color = MeshVisualTheme.color(for: zone)
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text("→ \(zone.displayName)")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.92))
        )
        .overlay(
            Capsule()
                .stroke(color.opacity(0.75), lineWidth: 1)
        )
        .shadow(color: color.opacity(0.28), radius: 6, x: 0, y: 2)
    }

    // MARK: - Speaker Nodes

    private func resolvedNormalizedPoint(for node: StageNodeSnapshot) -> StageLayoutEngine.StagePoint {
        if let drag = effectiveActiveDrag, drag.nodeId == node.id {
            return drag.previewPoint
        }
        return StageLayoutEngine.StagePoint(x: node.x, y: node.y)
    }

    @ViewBuilder
    private func nodeLayer(for node: StageNodeSnapshot, in size: CGSize) -> some View {
        let committedPos = StageCanvasGeometry.screenPoint(
            x: node.x,
            y: node.y,
            in: size,
            isMini: mode.isMini
        )
        let normPoint = resolvedNormalizedPoint(for: node)
        let pos = StageCanvasGeometry.screenPoint(
            x: normPoint.x,
            y: normPoint.y,
            in: size,
            isMini: mode.isMini
        )
        let isHighlighted = highlightedNodeId == node.id
        let isLocalMiniPeer = mode.localPeerId == node.id
        let isDraggingThis = effectiveActiveDrag?.nodeId == node.id
        let roleColor = node.isBroadcastOnly ? Color.white.opacity(0.45) : node.role.accentColor

        let badgeView = StageNodeBadgeView(
            node: node,
            isMini: mode.isMini,
            isLocalMiniPeer: isLocalMiniPeer,
            isHighlighted: isHighlighted,
            isWindowVisible: isWindowVisible,
            highlightToken: highlightToken,
            isDragging: isDraggingThis,
            roleColor: roleColor
        )

        if mode.isMini {
            badgeView
                .position(pos)
        } else {
            badgeView
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
                        .updating($activeDrag) { value, state, _ in
                            guard !isCalibrating else { return }
                            let origin = (state?.nodeId == node.id ? state?.originScreenPoint : nil) ?? committedPos
                            let activated = StageCanvasGeometry.isDragActivated(
                                startLocation: value.startLocation,
                                currentLocation: value.location,
                                alreadyActivated: state?.nodeId == node.id && (state?.hasExceededThreshold ?? false)
                            )
                            let previewPoint: StageLayoutEngine.StagePoint
                            if activated {
                                previewPoint = StageCanvasGeometry.draggedNormalizedPoint(
                                    originScreenPoint: origin,
                                    startLocation: value.startLocation,
                                    currentLocation: value.location,
                                    in: size
                                )
                            } else {
                                previewPoint = StageLayoutEngine.StagePoint(x: node.x, y: node.y)
                            }
                            state = ActiveStageDrag(
                                nodeId: node.id,
                                isMaster: node.isMaster,
                                originScreenPoint: origin,
                                hasExceededThreshold: activated,
                                previewPoint: previewPoint
                            )
                        }
                        .onChanged { value in
                            guard !isCalibrating else { return }
                            let existing = (dragSession?.nodeId == node.id) ? dragSession : nil
                            let origin = existing?.originScreenPoint ?? committedPos
                            let activated = StageCanvasGeometry.isDragActivated(
                                startLocation: value.startLocation,
                                currentLocation: value.location,
                                alreadyActivated: existing?.hasExceededThreshold ?? false
                            )
                            let previewPoint: StageLayoutEngine.StagePoint
                            if activated {
                                previewPoint = StageCanvasGeometry.draggedNormalizedPoint(
                                    originScreenPoint: origin,
                                    startLocation: value.startLocation,
                                    currentLocation: value.location,
                                    in: size
                                )
                            } else {
                                previewPoint = StageLayoutEngine.StagePoint(x: node.x, y: node.y)
                            }
                            dragSession = ActiveStageDrag(
                                nodeId: node.id,
                                isMaster: node.isMaster,
                                originScreenPoint: origin,
                                hasExceededThreshold: activated,
                                previewPoint: previewPoint
                            )
                        }
                        .onEnded { value in
                            let existing = (dragSession?.nodeId == node.id) ? dragSession : nil
                            dragSession = nil
                            guard !isCalibrating else { return }

                            let didDrag = StageCanvasGeometry.isDragActivated(
                                startLocation: value.startLocation,
                                currentLocation: value.location,
                                alreadyActivated: existing?.hasExceededThreshold ?? false
                            )
                            if didDrag {
                                guard snapshot.nodes.contains(where: { $0.id == node.id }) else { return }
                                let origin = existing?.originScreenPoint ?? committedPos
                                let finalPoint = StageCanvasGeometry.draggedNormalizedPoint(
                                    originScreenPoint: origin,
                                    startLocation: value.startLocation,
                                    currentLocation: value.location,
                                    in: size
                                )
                                onDragNode?(node.id, finalPoint, true)
                            } else {
                                onPingNode?(node.id)
                            }
                        }
                )
                .help(
                    node.isMaster
                        ? "Клик — пинг для поиска колонки · Перетащите для перемещения на схеме"
                        : "Клик — пинг для поиска колонки · Перетащите влево/вправо для смены канала"
                )
                .position(pos)
                .zIndex(isDraggingThis ? 10 : (isHighlighted ? 5 : (node.isMaster ? 2 : 1)))
        }
    }
}

// MARK: - StageNodeBadgeView

private struct StageNodeBadgeView: View {
    let node: StageNodeSnapshot
    let isMini: Bool
    let isLocalMiniPeer: Bool
    let isHighlighted: Bool
    let isWindowVisible: Bool
    let highlightToken: UInt64
    let isDragging: Bool
    let roleColor: Color

    private var tileSize: CGFloat {
        if isMini {
            return node.isMaster ? 38 : (isLocalMiniPeer ? 38 : 34)
        }
        return node.isMaster ? 50 : 44
    }

    private var cornerRadius: CGFloat {
        if isMini {
            return node.isMaster ? 12 : 11
        }
        return node.isMaster ? 15 : 13
    }

    private var isDimmed: Bool {
        node.isBroadcastOnly || node.isMuted
    }

    private var rolePillTitle: String {
        if node.isBroadcastOnly {
            return "Только эфир"
        }
        return node.role.shortName
    }

    var body: some View {
        VStack(spacing: isMini ? 3 : 4) {
            ZStack {
                if isHighlighted && isWindowVisible {
                    SonarRippleView(color: roleColor, baseSize: tileSize)
                        .id("\(node.id.uuidString)-\(highlightToken)")
                }

                if isLocalMiniPeer {
                    RoundedRectangle(cornerRadius: cornerRadius + 4, style: .continuous)
                        .stroke(roleColor.opacity(0.65), lineWidth: 2)
                        .frame(width: tileSize + 8, height: tileSize + 8)
                        .shadow(color: roleColor.opacity(0.55), radius: 8)
                }

                // Main squircle tile
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                roleColor.opacity(isDimmed ? 0.10 : (node.isMaster ? 0.30 : 0.22)),
                                Color(red: 0.11, green: 0.13, blue: 0.19).opacity(0.92)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: tileSize, height: tileSize)
                    .overlay(tileBorder)
                    .shadow(
                        color: isDimmed ? .clear : roleColor.opacity(isDragging ? 0.55 : (node.isMaster ? 0.35 : 0.24)),
                        radius: isDragging ? 12 : 7,
                        x: 0,
                        y: 2
                    )

                Image(systemName: "laptopcomputer")
                    .font(.system(size: isMini ? 14 : (node.isMaster ? 20 : 17), weight: .semibold))
                    .foregroundColor(isDimmed ? .white.opacity(0.42) : .white.opacity(0.95))

                if isDimmed {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: isMini ? 8 : 9.5, weight: .bold))
                        .foregroundColor(.orange)
                        .padding(3)
                        .background(
                            Circle()
                                .fill(Color(red: 0.08, green: 0.09, blue: 0.13))
                        )
                        .offset(x: tileSize * 0.35, y: tileSize * 0.33)
                }
            }

            // Device name + compact role / "Вы здесь" micro-pill
            VStack(spacing: isMini ? 1.5 : 2) {
                Text(node.name)
                    .font(.system(size: isMini ? 9.5 : 10.5, weight: .semibold))
                    .foregroundColor(.white.opacity(isDimmed ? 0.52 : 0.92))
                    .lineLimit(1)
                    .frame(maxWidth: isMini ? 84 : 100)

                if isMini {
                    if isLocalMiniPeer {
                        Text("Вы здесь")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(roleColor.opacity(0.88)))
                            .fixedSize()
                    } else {
                        Text(rolePillTitle)
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundColor(roleColor.opacity(0.90))
                            .lineLimit(1)
                    }
                } else {
                    Text(rolePillTitle)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(isDimmed ? .white.opacity(0.60) : roleColor)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule()
                                .fill(roleColor.opacity(isDimmed ? 0.12 : 0.18))
                        )
                        .overlay(
                            Capsule()
                                .stroke(roleColor.opacity(isDimmed ? 0.22 : 0.36), lineWidth: 0.6)
                        )
                        .fixedSize()
                }
            }
        }
        .scaleEffect(isDragging ? 1.07 : 1.0)
        .animation(.easeOut(duration: 0.12), value: isDragging)
    }

    @ViewBuilder
    private var tileBorder: some View {
        if isDimmed {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(
                    Color.white.opacity(0.32),
                    style: StrokeStyle(lineWidth: 1.4, dash: [4, 3])
                )
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(
                    roleColor.opacity(isDragging || isHighlighted ? 1.0 : (node.isMaster ? 0.88 : 0.72)),
                    lineWidth: node.isMaster || isLocalMiniPeer ? 2.0 : 1.6
                )
        }
    }
}

// MARK: - SonarRippleView

/// Expanding sonar ping ripple rendered strictly while a specific MacBook node is highlighted.
private struct SonarRippleView: View {
    let color: Color
    let baseSize: CGFloat

    @State private var animateOuter: Bool = false
    @State private var animateInner: Bool = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(animateOuter ? 0.0 : 0.90), lineWidth: 2.5)
                .frame(width: baseSize, height: baseSize)
                .scaleEffect(animateOuter ? 2.35 : 0.85)

            Circle()
                .stroke(Color.white.opacity(animateInner ? 0.0 : 0.75), lineWidth: 1.8)
                .frame(width: baseSize, height: baseSize)
                .scaleEffect(animateInner ? 1.95 : 0.75)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.05).repeatCount(3, autoreverses: false)) {
                animateOuter = true
            }
            withAnimation(.easeOut(duration: 1.05).delay(0.28).repeatCount(3, autoreverses: false)) {
                animateInner = true
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Static Acoustic Grid Canvas

private struct StageAcousticGridCanvas: View {
    let isMini: Bool

    var body: some View {
        Canvas { context, size in
            let listenerCenter = CGPoint(x: size.width * 0.5, y: size.height - (isMini ? 10 : 14))
            let maxRadius = hypot(size.width * 0.55, size.height)
            let fractions: [CGFloat] = isMini ? [0.34, 0.62, 0.90] : [0.26, 0.48, 0.70, 0.92]

            for fraction in fractions {
                let r = maxRadius * fraction
                let rect = CGRect(
                    x: listenerCenter.x - r,
                    y: listenerCenter.y - r,
                    width: r * 2,
                    height: r * 2
                )
                let arcPath = Path(ellipseIn: rect)
                context.stroke(
                    arcPath,
                    with: .color(Color.white.opacity(0.055)),
                    lineWidth: 1
                )
            }

            // Subtle vertical symmetry axis from listener to front stage
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: size.width * 0.5, y: isMini ? 20 : 38))
            centerLine.addLine(to: CGPoint(x: size.width * 0.5, y: size.height - (isMini ? 22 : 28)))
            context.stroke(
                centerLine,
                with: .color(Color.white.opacity(0.055)),
                style: StrokeStyle(lineWidth: 1, dash: [3, 5])
            )

            // Faint L / R orientation cues on interactive stage edges
            if !isMini {
                let leftLabel = Text("L")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.18))
                let rightLabel = Text("R")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.18))

                context.draw(leftLabel, at: CGPoint(x: 16, y: size.height * 0.52))
                context.draw(rightLabel, at: CGPoint(x: size.width - 16, y: size.height * 0.52))
            }
        }
    }
}

// MARK: - Isolated Link-Arcs & Telemetry Layer (Master Mode)

/// Isolated child view observing ONLY `TelemetryStore` so 1 Hz peer RTT/buffer/drop updates
/// re-render ONLY connection arcs and midpoint pills, leaving `SpatialStageView` and
/// `MasterDashboardView` completely untouched.
private struct StageConnectionArcsOverlay: View {
    let nodes: [StageNodeSnapshot]
    let stageSize: CGSize
    @ObservedObject var telemetryStore: TelemetryStore
    let draggingNodeId: UUID?
    let dragPreviewPoint: StageLayoutEngine.StagePoint?

    private func screenPoint(for node: StageNodeSnapshot) -> CGPoint {
        let badgeCenter: CGPoint
        if draggingNodeId == node.id, let dragPreviewPoint {
            badgeCenter = StageCanvasGeometry.screenPoint(
                x: dragPreviewPoint.x,
                y: dragPreviewPoint.y,
                in: stageSize,
                isMini: false
            )
        } else {
            badgeCenter = StageCanvasGeometry.screenPoint(
                x: node.x,
                y: node.y,
                in: stageSize,
                isMini: false
            )
        }
        return StageCanvasGeometry.tileCenter(forBadgeCenter: badgeCenter, isMini: false)
    }

    var body: some View {
        let masterNode = nodes.first(where: { $0.isMaster })
        let clientNodes = nodes.filter { !$0.isMaster }

        ZStack {
            Canvas { context, _ in
                guard let masterNode else { return }
                let masterPos = screenPoint(for: masterNode)

                for client in clientNodes {
                    let clientPos = screenPoint(for: client)
                    let arc = StageCanvasGeometry.connectionArc(from: masterPos, to: clientPos)
                    let telemetry = telemetryStore.peerTelemetry[client.id]
                    let diag = telemetryStore.peerNetworkDiagnostics[client.id]
                    let health = StageArcFormatter.health(telemetry: telemetry, diagnostics: diag)

                    var path = Path()
                    path.move(to: masterPos)
                    path.addQuadCurve(to: clientPos, control: arc.control)

                    if health == .syncing {
                        context.stroke(
                            path,
                            with: .color(health.color),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4])
                        )
                    } else {
                        // Subtle outer glow + crisp inner line
                        context.stroke(
                            path,
                            with: .color(health.color.opacity(0.22)),
                            style: StrokeStyle(lineWidth: 5.0, lineCap: .round)
                        )
                        context.stroke(
                            path,
                            with: .color(health.color.opacity(0.82)),
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                        )
                    }
                }
            }

            if let masterNode {
                let masterPos = screenPoint(for: masterNode)
                ForEach(clientNodes) { client in
                    let clientPos = screenPoint(for: client)
                    let arc = StageCanvasGeometry.connectionArc(from: masterPos, to: clientPos)
                    let telemetry = telemetryStore.peerTelemetry[client.id]
                    let diag = telemetryStore.peerNetworkDiagnostics[client.id]
                    let health = StageArcFormatter.health(telemetry: telemetry, diagnostics: diag)
                    let label = StageArcFormatter.midpointLabel(
                        calibratedDelayMs: client.calibratedDelayMs,
                        telemetry: telemetry,
                        diagnostics: diag
                    )

                    HStack(spacing: 4) {
                        Circle()
                            .fill(health.color)
                            .frame(width: 5, height: 5)
                        Text(label)
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundColor(.white.opacity(0.88))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.90))
                    )
                    .overlay(
                        Capsule()
                            .stroke(health.color.opacity(0.45), lineWidth: 0.75)
                    )
                    .fixedSize()
                    .position(arc.midpoint)
                }
            }
        }
    }
}

// MARK: - Static Mini Arcs Canvas (Client Mode)

/// Lightweight static Bezier arcs for `.mini` mode with zero `TelemetryStore` dependency.
private struct StageMiniArcsCanvas: View {
    let nodes: [StageNodeSnapshot]
    let stageSize: CGSize

    var body: some View {
        Canvas { context, _ in
            guard let master = nodes.first(where: { $0.isMaster }) else { return }
            let masterPos = StageCanvasGeometry.tileCenter(
                forBadgeCenter: StageCanvasGeometry.screenPoint(
                    x: master.x,
                    y: master.y,
                    in: stageSize,
                    isMini: true
                ),
                isMini: true
            )

            for node in nodes where !node.isMaster {
                let clientPos = StageCanvasGeometry.tileCenter(
                    forBadgeCenter: StageCanvasGeometry.screenPoint(
                        x: node.x,
                        y: node.y,
                        in: stageSize,
                        isMini: true
                    ),
                    isMini: true
                )
                let arc = StageCanvasGeometry.connectionArc(from: masterPos, to: clientPos)

                var path = Path()
                path.move(to: masterPos)
                path.addQuadCurve(to: clientPos, control: arc.control)

                context.stroke(
                    path,
                    with: .color(node.role.accentColor.opacity(0.38)),
                    style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [4, 3])
                )
            }
        }
    }
}

// MARK: - Lightweight 18 fps Live Audio Pulse Layer

/// Renders subtle concentric acoustic glow & bass ripples around active, unmuted speaker nodes.
///
/// Unmounts `TimelineView` completely when `isAnimating == false` (window hidden/occluded/minimized
/// or audio idle/muted) so background CPU usage stays strictly 0%.
private struct StageAudioPulseCanvas: View {
    let nodes: [StageNodeSnapshot]
    let stageSize: CGSize
    let isMini: Bool
    let isAnimating: Bool
    let draggingNodeId: UUID?
    let dragPreviewPoint: StageLayoutEngine.StagePoint?
    let audioLevelProvider: () -> AudioLevelSnapshot

    var body: some View {
        if isAnimating {
            TimelineView(.periodic(from: .now, by: 1.0 / 18.0)) { timeline in
                pulseCanvas(time: timeline.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private func pulseCanvas(time: TimeInterval) -> some View {
        Canvas { context, _ in
            let levels = audioLevelProvider()
            guard levels.peak > 0.01 || levels.bassEnergy > 0.01 || levels.rmsLeft > 0.01 || levels.rmsRight > 0.01 else {
                return
            }

            for node in nodes where !node.isMuted && !node.isBroadcastOnly {
                let level = effectiveLevel(for: node.role, levels: levels)
                guard level > 0.015 else { continue }

                let badgeCenter: CGPoint
                if draggingNodeId == node.id, let dragPreviewPoint {
                    badgeCenter = StageCanvasGeometry.screenPoint(
                        x: dragPreviewPoint.x,
                        y: dragPreviewPoint.y,
                        in: stageSize,
                        isMini: isMini
                    )
                } else {
                    badgeCenter = StageCanvasGeometry.screenPoint(
                        x: node.x,
                        y: node.y,
                        in: stageSize,
                        isMini: isMini
                    )
                }
                let pos = StageCanvasGeometry.tileCenter(forBadgeCenter: badgeCenter, isMini: isMini)

                let baseRadius: CGFloat = isMini ? 18 : (node.isMaster ? 26 : 23)
                let color = node.role.accentColor
                let safeLevel = level.isFinite ? max(0.0, Double(level)) : 0.0
                let normalized = CGFloat(min(1.0, sqrt(safeLevel) * 1.15))
                let breath = CGFloat(0.5 + 0.5 * sin(time * 4.2 + Double(node.x * 5.0)))

                // Soft acoustic halo
                let haloRadius = baseRadius + normalized * (isMini ? 10 : 16) + breath * 2.5
                let haloRect = CGRect(
                    x: pos.x - haloRadius,
                    y: pos.y - haloRadius,
                    width: haloRadius * 2,
                    height: haloRadius * 2
                )
                context.fill(
                    Path(ellipseIn: haloRect),
                    with: .color(color.opacity(Double(normalized) * 0.16))
                )

                // Crisp expanding acoustic ring
                let rawPhase = (time * 0.85 + node.x * 0.7).truncatingRemainder(dividingBy: 1.0)
                let phase = CGFloat(rawPhase < 0 ? rawPhase + 1.0 : rawPhase)
                let ringRadius = baseRadius + phase * (isMini ? 15 : 24) * (0.45 + 0.55 * normalized)
                let ringOpacity = Double((1.0 - phase) * normalized) * 0.48
                if ringOpacity > 0.02 {
                    let ringRect = CGRect(
                        x: pos.x - ringRadius,
                        y: pos.y - ringRadius,
                        width: ringRadius * 2,
                        height: ringRadius * 2
                    )
                    context.stroke(
                        Path(ellipseIn: ringRect),
                        with: .color(color.opacity(ringOpacity)),
                        lineWidth: (node.role == .sub || node.role == .subCenter) ? 1.8 : 1.2
                    )
                }
            }
        }
    }

    private func effectiveLevel(for role: SpeakerRole, levels: AudioLevelSnapshot) -> Float {
        switch role {
        case .sub, .subCenter:
            return max(levels.bassEnergy, (levels.rmsLeft + levels.rmsRight) * 0.40)
        case .left:
            return levels.rmsLeft
        case .right:
            return levels.rmsRight
        case .leftWithMonoBass:
            return max(levels.rmsLeft, levels.bassEnergy * 0.95)
        case .full:
            return max(levels.rmsLeft, levels.rmsRight)
        }
    }
}
