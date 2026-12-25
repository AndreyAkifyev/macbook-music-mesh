import Foundation

/// Pure, deterministic 2D spatial layout engine for MeshAudio's Sound Stage.
///
/// Maps speaker roles to normalized stage coordinates (`0.0...1.0`), classifies drag zones
/// for interactive channel reassignment, constructs wire-serializable `StageLayoutSnapshot`
/// payloads, and estimates acoustic distance deltas from calibrated delay measurements.
public enum StageLayoutEngine {

    // MARK: - StagePoint

    /// Normalized 2D coordinate on the Sound Stage (`x` = left..right, `y` = front..back).
    public struct StagePoint: Equatable, Sendable {
        public var x: Double {
            didSet { x = StageLayoutEngine.clampNormalized(x) }
        }
        public var y: Double {
            didSet { y = StageLayoutEngine.clampNormalized(y) }
        }

        public init(x: Double, y: Double) {
            self.x = StageLayoutEngine.clampNormalized(x)
            self.y = StageLayoutEngine.clampNormalized(y)
        }

        /// Returns a copy clamped inward to the padded interactive canvas bounds (`0.06...0.94`).
        public var clampedToStageBounds: StagePoint {
            StageLayoutEngine.clampToStageBounds(self)
        }
    }

    // MARK: - DragZone

    /// Horizontal acoustic stage zone used when dragging a speaker node to assign its channel role.
    public enum DragZone: Equatable, Sendable {
        case left
        case center
        case right

        /// Human-readable Russian zone label displayed during drag gestures.
        public var displayName: String {
            switch self {
            case .left:
                return "Левый канал"
            case .center:
                return "Полный (Центр)"
            case .right:
                return "Правый канал"
            }
        }
    }

    // MARK: - Constants

    /// Upper X boundary (exclusive) for the left channel drag zone.
    public static let leftZoneMaxX: Double = 0.37
    /// Lower X boundary (exclusive) for the right channel drag zone.
    public static let rightZoneMinX: Double = 0.63
    /// Minimum padded coordinate within the visual Sound Stage canvas.
    public static let minStageCoordinate: Double = 0.06
    /// Maximum padded coordinate within the visual Sound Stage canvas.
    public static let maxStageCoordinate: Double = 0.94
    /// Approximate speed of sound in air at room temperature, in meters per millisecond.
    private static let speedOfSoundMetersPerMs: Double = 0.343

    // MARK: - Clamping Helpers

    /// Clamps a coordinate to `0.0...1.0`, mapping NaN/Infinity safely to `0.5`.
    public static func clampNormalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0.0), 1.0)
    }

    /// Clamps a coordinate to the padded stage canvas bounds (`0.06...0.94`), mapping NaN/Infinity to `0.5`.
    public static func clampStageCoordinate(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, minStageCoordinate), maxStageCoordinate)
    }

    /// Clamps both axes of `point` into the padded stage canvas bounds (`0.06...0.94`).
    public static func clampToStageBounds(_ point: StagePoint) -> StagePoint {
        StagePoint(
            x: clampStageCoordinate(point.x),
            y: clampStageCoordinate(point.y)
        )
    }

    // MARK: - Drag Zone & Role Suggestion

    /// Classifies a normalized horizontal coordinate into `.left`, `.center`, or `.right`.
    public static func dragZone(forX x: Double) -> DragZone {
        guard x.isFinite else { return .center }
        if x < leftZoneMaxX {
            return .left
        }
        if x > rightZoneMinX {
            return .right
        }
        return .center
    }

    /// Returns the recommended `SpeakerRole` when a node is dropped at normalized horizontal position `x`.
    ///
    /// Dragging the Master node updates its visual stage position without altering its
    /// acoustic role (e.g. `.subCenter`, `.sub`, or `.leftWithMonoBass`).
    public static func suggestedRole(
        forX x: Double,
        currentRole: SpeakerRole,
        isMaster: Bool
    ) -> SpeakerRole {
        if isMaster {
            return currentRole
        }
        switch dragZone(forX: x) {
        case .left:
            return .left
        case .right:
            return .right
        case .center:
            return .full
        }
    }

    // MARK: - Default Placement

    private static let leftRoleAnchors: [StagePoint] = [
        StagePoint(x: 0.18, y: 0.44),
        StagePoint(x: 0.16, y: 0.72),
        StagePoint(x: 0.28, y: 0.76),
        StagePoint(x: 0.14, y: 0.86)
    ]

    private static let rightRoleAnchors: [StagePoint] = [
        StagePoint(x: 0.82, y: 0.44),
        StagePoint(x: 0.84, y: 0.72),
        StagePoint(x: 0.72, y: 0.76),
        StagePoint(x: 0.86, y: 0.86)
    ]

    private static let centerRoleAnchors: [StagePoint] = [
        StagePoint(x: 0.50, y: 0.72),
        StagePoint(x: 0.34, y: 0.76),
        StagePoint(x: 0.66, y: 0.76),
        StagePoint(x: 0.50, y: 0.86)
    ]

    /// Computes deterministic default 2D stage positions for the Master and all connected peers.
    ///
    /// Duplicate peer IDs and any peer entry matching `master.id` are ignored cleanly.
    public static func defaultPositions(
        master: PeerIdentity,
        masterConfig: SpeakerConfig,
        masterBroadcastOnly: Bool,
        peers: [PeerIdentity],
        peerConfigs: [UUID: SpeakerConfig]
    ) -> [UUID: StagePoint] {
        var result: [UUID: StagePoint] = [:]
        result.reserveCapacity(peers.count + 1)

        // Master placement
        if masterConfig.role == .leftWithMonoBass && !masterBroadcastOnly {
            result[master.id] = StagePoint(x: 0.26, y: 0.34)
        } else {
            result[master.id] = StagePoint(x: 0.50, y: 0.24)
        }

        // Deduplicate peers and exclude master.id, preserving deterministic input order
        let uniquePeers = deduplicatedClientPeers(peers: peers, masterID: master.id)

        var leftIndex = 0
        var rightIndex = 0
        var centerIndex = 0

        for peer in uniquePeers {
            let role = peerConfigs[peer.id]?.role ?? .full
            switch role {
            case .left, .leftWithMonoBass:
                result[peer.id] = leftPosition(at: leftIndex)
                leftIndex += 1
            case .right:
                result[peer.id] = rightPosition(at: rightIndex)
                rightIndex += 1
            case .full, .sub, .subCenter:
                result[peer.id] = centerPosition(at: centerIndex)
                centerIndex += 1
            }
        }

        return result
    }

    // MARK: - Snapshot Builder

    /// Builds an ordered `StageLayoutSnapshot` with Master first followed by unique client peers.
    ///
    /// Existing custom coordinates in `positions` are preserved (clamped to valid normalized bounds);
    /// nodes missing from `positions` fall back deterministically to `defaultPositions(...)`.
    public static func buildSnapshot(
        master: PeerIdentity,
        masterConfig: SpeakerConfig,
        masterMuted: Bool,
        masterBroadcastOnly: Bool,
        peers: [PeerIdentity],
        peerConfigs: [UUID: SpeakerConfig],
        positions: [UUID: StagePoint],
        calibratedDelaysMs: [UUID: Double]?,
        isCalibrated: Bool
    ) -> StageLayoutSnapshot {
        let defaults = defaultPositions(
            master: master,
            masterConfig: masterConfig,
            masterBroadcastOnly: masterBroadcastOnly,
            peers: peers,
            peerConfigs: peerConfigs
        )
        let uniquePeers = deduplicatedClientPeers(peers: peers, masterID: master.id)

        var nodes: [StageNodeSnapshot] = []
        nodes.reserveCapacity(uniquePeers.count + 1)

        let masterPoint = positions[master.id] ?? defaults[master.id] ?? StagePoint(x: 0.50, y: 0.24)
        nodes.append(
            StageNodeSnapshot(
                id: master.id,
                name: master.name,
                deviceClass: master.deviceClass,
                role: masterConfig.role,
                isMaster: true,
                x: masterPoint.x,
                y: masterPoint.y,
                isMuted: masterMuted || masterConfig.muted,
                isBroadcastOnly: masterBroadcastOnly,
                calibratedDelayMs: calibratedDelaysMs?[master.id]
            )
        )

        for peer in uniquePeers {
            let config = peerConfigs[peer.id] ?? SpeakerConfig()
            let point = positions[peer.id] ?? defaults[peer.id] ?? StagePoint(x: 0.50, y: 0.72)
            nodes.append(
                StageNodeSnapshot(
                    id: peer.id,
                    name: peer.name,
                    deviceClass: peer.deviceClass,
                    role: config.role,
                    isMaster: false,
                    x: point.x,
                    y: point.y,
                    isMuted: masterMuted || config.muted,
                    isBroadcastOnly: false,
                    calibratedDelayMs: calibratedDelaysMs?[peer.id]
                )
            )
        }

        return StageLayoutSnapshot(nodes: nodes, calibrated: isCalibrated)
    }

    // MARK: - Distance Estimation

    /// Estimates the acoustic path-length delta in meters corresponding to `delayMs` (`|delayMs| * 0.343`).
    ///
    /// Returns `0.0` for non-finite inputs.
    public static func estimatedDistanceDeltaMeters(delayMs: Double) -> Double {
        guard delayMs.isFinite else { return 0.0 }
        return abs(delayMs) * speedOfSoundMetersPerMs
    }

    // MARK: - Internal Helpers

    private static func deduplicatedClientPeers(
        peers: [PeerIdentity],
        masterID: UUID
    ) -> [PeerIdentity] {
        var seen = Set<UUID>()
        seen.insert(masterID)
        seen.reserveCapacity(peers.count + 1)

        var unique: [PeerIdentity] = []
        unique.reserveCapacity(peers.count)
        for peer in peers where seen.insert(peer.id).inserted {
            unique.append(peer)
        }
        return unique
    }

    private static func leftPosition(at index: Int) -> StagePoint {
        if index < leftRoleAnchors.count {
            return leftRoleAnchors[index]
        }
        let extra = index - leftRoleAnchors.count
        let x = 0.14 + Double(extra % 3) * 0.07
        let y = min(0.90, 0.56 + Double(extra / 3) * 0.14)
        return clampToStageBounds(StagePoint(x: x, y: y))
    }

    private static func rightPosition(at index: Int) -> StagePoint {
        if index < rightRoleAnchors.count {
            return rightRoleAnchors[index]
        }
        let extra = index - rightRoleAnchors.count
        let x = 0.86 - Double(extra % 3) * 0.07
        let y = min(0.90, 0.56 + Double(extra / 3) * 0.14)
        return clampToStageBounds(StagePoint(x: x, y: y))
    }

    private static func centerPosition(at index: Int) -> StagePoint {
        if index < centerRoleAnchors.count {
            return centerRoleAnchors[index]
        }
        let extra = index - centerRoleAnchors.count
        let offsets = [0.0, -0.11, 0.11]
        let x = 0.50 + offsets[extra % offsets.count]
        let y = min(0.90, 0.60 + Double(extra / offsets.count) * 0.14)
        return clampToStageBounds(StagePoint(x: x, y: y))
    }
}
