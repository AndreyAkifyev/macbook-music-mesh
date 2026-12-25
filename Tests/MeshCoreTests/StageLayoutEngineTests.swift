import Foundation
import Testing
@testable import MeshCore

@Suite("StageLayoutEngine & v1.1.0 Models")
struct StageLayoutEngineTests {

    private func makePeer(
        name: String,
        deviceClass: DeviceClass,
        isMaster: Bool = false
    ) -> PeerIdentity {
        let model: String
        switch deviceClass {
        case .macBookPro: model = "Mac16,7"
        case .macBookAir: model = "Mac15,12"
        case .other: model = "Mac14,3"
        }
        return PeerIdentity(
            id: UUID(),
            name: name,
            deviceClass: deviceClass,
            modelIdentifier: model,
            isMaster: isMaster
        )
    }

    // MARK: - ConfigUpdateMessage v1.0.0 Backward Compatibility & v1.1.0 Round-Trip

    @Test("ConfigUpdateMessage decodes v1.0.0 legacy JSON with all v1.1.0 optional fields nil")
    func configUpdateDecodesLegacyV100JSON() throws {
        let legacyJSON = """
        {
          "speakerConfig": {
            "role": "right",
            "hpfEnabled": true,
            "crossoverHz": 140.0,
            "gainDb": -1.5,
            "delayOffsetMs": 2.0,
            "muted": false
          },
          "masterGainDb": -3.0,
          "masterMuted": false,
          "targetLatencyMs": 350
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(ConfigUpdateMessage.self, from: legacyJSON)
        #expect(decoded.speakerConfig.role == .right)
        #expect(decoded.speakerConfig.hpfEnabled == true)
        #expect(decoded.masterGainDb == -3.0)
        #expect(decoded.targetLatencyMs == 350)
        #expect(decoded.nowPlaying == nil)
        #expect(decoded.nowPlayingArtworkJPEG == nil)
        #expect(decoded.stageLayout == nil)
        #expect(decoded.locatePing == nil)
    }

    @Test("ConfigUpdateMessage v1.1.0 full TCP wire round-trip with NowPlaying, artwork, stageLayout, and locatePing")
    func configUpdateFullV110RoundTrip() throws {
        let nowPlaying = NowPlayingInfo(
            title: "Midnight City",
            artist: "M83",
            album: "Hurry Up, We're Dreaming",
            sourceApp: "Music",
            isPlaying: true,
            artworkID: "sha256:abcdef0123456789",
            accentPrimaryRGB: [212, 64, 158],
            accentSecondaryRGB: [45, 92, 224]
        )
        let artworkBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        let masterID = UUID()
        let airID = UUID()
        let layout = StageLayoutSnapshot(
            nodes: [
                StageNodeSnapshot(
                    id: masterID,
                    name: "MacBook Pro",
                    deviceClass: .macBookPro,
                    role: .leftWithMonoBass,
                    isMaster: true,
                    x: 0.26,
                    y: 0.34,
                    isMuted: false,
                    isBroadcastOnly: false,
                    calibratedDelayMs: 0.0
                ),
                StageNodeSnapshot(
                    id: airID,
                    name: "MacBook Air",
                    deviceClass: .macBookAir,
                    role: .right,
                    isMaster: false,
                    x: 0.82,
                    y: 0.44,
                    isMuted: false,
                    isBroadcastOnly: false,
                    calibratedDelayMs: 4.35
                )
            ],
            calibrated: true
        )
        let ping = LocatePingCommand(id: UUID(), serverTimeNs: 987_654_321_000)

        let msg = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true, crossoverHz: 145.0),
            masterGainDb: -2.0,
            masterMuted: false,
            targetLatencyMs: LatencyMode.music.targetLatencyMs,
            audioCodec: .aac256,
            nowPlaying: nowPlaying,
            nowPlayingArtworkJPEG: artworkBytes,
            stageLayout: layout,
            locatePing: ping
        )

        let framed = try WireCodec.encodeConfigUpdate(msg)
        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(frames[0].type == .configUpdate)

        let decoded = try WireCodec.decodeConfigUpdate(frames[0].payload)
        #expect(decoded == msg)
        #expect(decoded.nowPlaying == nowPlaying)
        #expect(decoded.nowPlayingArtworkJPEG == artworkBytes)
        #expect(decoded.stageLayout == layout)
        #expect(decoded.locatePing == ping)
    }

    // MARK: - Model Sanitization Edge Cases

    @Test("NowPlayingInfo sanitizes accent RGB arrays in init, mutation, and JSON decode")
    func nowPlayingRGBSanitization() throws {
        var info = NowPlayingInfo(
            title: "Track",
            sourceApp: "Spotify",
            accentPrimaryRGB: [255, 128], // invalid length 2
            accentSecondaryRGB: [10, 20, 30, 40] // invalid length 4
        )
        #expect(info.accentPrimaryRGB == nil)
        #expect(info.accentSecondaryRGB == nil)

        info.accentPrimaryRGB = [12, 34, 56]
        info.accentSecondaryRGB = []
        #expect(info.accentPrimaryRGB == [12, 34, 56])
        #expect(info.accentSecondaryRGB == nil)

        info.accentPrimaryRGB = [1]
        #expect(info.accentPrimaryRGB == nil)

        let badJSON = """
        {
          "title": "Song",
          "sourceApp": "Music",
          "isPlaying": true,
          "accentPrimaryRGB": [10, 20],
          "accentSecondaryRGB": [100, 150, 200]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(NowPlayingInfo.self, from: badJSON)
        #expect(decoded.accentPrimaryRGB == nil)
        #expect(decoded.accentSecondaryRGB == [100, 150, 200])
    }

    @Test("StageNodeSnapshot clamps coordinates and calibratedDelayMs in init, mutation, and decode")
    func stageNodeSnapshotSanitization() throws {
        var node = StageNodeSnapshot(
            id: UUID(),
            name: "Air",
            deviceClass: .macBookAir,
            role: .left,
            isMaster: false,
            x: -0.5,
            y: 1.75,
            calibratedDelayMs: 350.0
        )
        #expect(node.x == 0.0)
        #expect(node.y == 1.0)
        #expect(node.calibratedDelayMs == 200.0)

        node.x = .nan
        node.y = .infinity
        node.calibratedDelayMs = -999.0
        #expect(node.x == 0.5)
        #expect(node.y == 0.5)
        #expect(node.calibratedDelayMs == -200.0)

        node.calibratedDelayMs = .nan
        #expect(node.calibratedDelayMs == nil)

        let rawJSON = """
        {
          "id": "\(UUID().uuidString)",
          "name": "Pro",
          "deviceClass": "macBookPro",
          "role": "subCenter",
          "isMaster": true,
          "x": -3.0,
          "y": 5.0,
          "isMuted": false,
          "isBroadcastOnly": false,
          "calibratedDelayMs": -500.0
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(StageNodeSnapshot.self, from: rawJSON)
        #expect(decoded.x == 0.0)
        #expect(decoded.y == 1.0)
        #expect(decoded.calibratedDelayMs == -200.0)

        // Non-conforming NaN decode
        let nanJSON = """
        {
          "id": "\(UUID().uuidString)",
          "name": "Pro",
          "deviceClass": "macBookPro",
          "role": "full",
          "isMaster": true,
          "x": "NaN",
          "y": "-Inf",
          "isMuted": false,
          "isBroadcastOnly": false,
          "calibratedDelayMs": "Inf"
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf",
            negativeInfinity: "-Inf",
            nan: "NaN"
        )
        let decodedNaN = try decoder.decode(StageNodeSnapshot.self, from: nanJSON)
        #expect(decodedNaN.x == 0.5)
        #expect(decodedNaN.y == 0.5)
        #expect(decodedNaN.calibratedDelayMs == nil)
    }

    @Test("AudioLevelSnapshot clamps out-of-range and non-finite values to 0...1")
    func audioLevelSnapshotClamping() {
        #expect(AudioLevelSnapshot.silent == AudioLevelSnapshot(rmsLeft: 0, rmsRight: 0, bassEnergy: 0, peak: 0))

        let clamped = AudioLevelSnapshot(rmsLeft: -0.2, rmsRight: 1.5, bassEnergy: .nan, peak: .infinity)
        #expect(clamped.rmsLeft == 0.0)
        #expect(clamped.rmsRight == 1.0)
        #expect(clamped.bassEnergy == 0.0)
        #expect(clamped.peak == 0.0)
    }

    // MARK: - StageLayoutEngine Default Positions (1, 2, 3, 4 Macs)

    @Test("1-Mac default layout places solo Master centered at front (0.50, 0.24)")
    func oneMacDefaultLayout() {
        let pro = makePeer(name: "MacBook Pro", deviceClass: .macBookPro, isMaster: true)
        let positions = StageLayoutEngine.defaultPositions(
            master: pro,
            masterConfig: SpeakerConfig(role: .full),
            masterBroadcastOnly: false,
            peers: [],
            peerConfigs: [:]
        )

        #expect(positions.count == 1)
        #expect(positions[pro.id] == StageLayoutEngine.StagePoint(x: 0.50, y: 0.24))
    }

    @Test("2-Mac default layout places Pro (.leftWithMonoBass) on left-front and Air (.right) on right")
    func twoMacDefaultLayout() {
        let pro = makePeer(name: "MacBook Pro", deviceClass: .macBookPro, isMaster: true)
        let air = makePeer(name: "MacBook Air", deviceClass: .macBookAir)

        let positions = StageLayoutEngine.defaultPositions(
            master: pro,
            masterConfig: SpeakerConfig(role: .leftWithMonoBass),
            masterBroadcastOnly: false,
            peers: [air],
            peerConfigs: [air.id: SpeakerConfig(role: .right, hpfEnabled: true)]
        )

        #expect(positions[pro.id] == StageLayoutEngine.StagePoint(x: 0.26, y: 0.34))
        #expect(positions[air.id] == StageLayoutEngine.StagePoint(x: 0.82, y: 0.44))

        // If masterBroadcastOnly is true, Master stays centered even if role was .leftWithMonoBass
        let broadcastPositions = StageLayoutEngine.defaultPositions(
            master: pro,
            masterConfig: SpeakerConfig(role: .leftWithMonoBass),
            masterBroadcastOnly: true,
            peers: [air],
            peerConfigs: [air.id: SpeakerConfig(role: .full)]
        )
        #expect(broadcastPositions[pro.id] == StageLayoutEngine.StagePoint(x: 0.50, y: 0.24))
        #expect(broadcastPositions[air.id] == StageLayoutEngine.StagePoint(x: 0.50, y: 0.72))
    }

    @Test("3-Mac (2.1) default layout places Pro centered, Air L on left, Air R on right")
    func threeMac21DefaultLayout() {
        let pro = makePeer(name: "MacBook Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air Left", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air Right", deviceClass: .macBookAir)

        let positions = StageLayoutEngine.defaultPositions(
            master: pro,
            masterConfig: SpeakerConfig(role: .subCenter),
            masterBroadcastOnly: false,
            peers: [air1, air2],
            peerConfigs: [
                air1.id: SpeakerConfig(role: .left, hpfEnabled: true),
                air2.id: SpeakerConfig(role: .right, hpfEnabled: true)
            ]
        )

        #expect(positions.count == 3)
        #expect(positions[pro.id] == StageLayoutEngine.StagePoint(x: 0.50, y: 0.24))
        #expect(positions[air1.id] == StageLayoutEngine.StagePoint(x: 0.18, y: 0.44))
        #expect(positions[air2.id] == StageLayoutEngine.StagePoint(x: 0.82, y: 0.44))
    }

    @Test("4-Mac default layout places Pro + 3 Airs distinctly and deduplicates peers/master")
    func fourMacDefaultLayoutAndDeduplication() {
        let pro = makePeer(name: "MacBook Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)
        let air3 = makePeer(name: "Air 3", deviceClass: .macBookAir)

        // Include duplicate peer and master inside peers array to verify dedup & filtering
        let positions = StageLayoutEngine.defaultPositions(
            master: pro,
            masterConfig: SpeakerConfig(role: .subCenter),
            masterBroadcastOnly: false,
            peers: [pro, air1, air2, air1, air3, air3],
            peerConfigs: [
                air1.id: SpeakerConfig(role: .left, hpfEnabled: true),
                air2.id: SpeakerConfig(role: .right, hpfEnabled: true),
                air3.id: SpeakerConfig(role: .full, hpfEnabled: true)
            ]
        )

        #expect(positions.count == 4)
        #expect(positions[pro.id] == StageLayoutEngine.StagePoint(x: 0.50, y: 0.24))
        #expect(positions[air1.id] == StageLayoutEngine.StagePoint(x: 0.18, y: 0.44))
        #expect(positions[air2.id] == StageLayoutEngine.StagePoint(x: 0.82, y: 0.44))
        #expect(positions[air3.id] == StageLayoutEngine.StagePoint(x: 0.50, y: 0.72))

        // Additional peers sharing the same role fan downwards cleanly without overlap
        let airL2 = makePeer(name: "Air L2", deviceClass: .macBookAir)
        let airR2 = makePeer(name: "Air R2", deviceClass: .macBookAir)
        let airC2 = makePeer(name: "Air C2", deviceClass: .macBookAir)
        let airC3 = makePeer(name: "Air C3", deviceClass: .macBookAir)
        let fanned = StageLayoutEngine.defaultPositions(
            master: pro,
            masterConfig: SpeakerConfig(role: .sub),
            masterBroadcastOnly: false,
            peers: [air1, airL2, air2, airR2, air3, airC2, airC3],
            peerConfigs: [
                air1.id: SpeakerConfig(role: .left),
                airL2.id: SpeakerConfig(role: .left),
                air2.id: SpeakerConfig(role: .right),
                airR2.id: SpeakerConfig(role: .right),
                air3.id: SpeakerConfig(role: .full),
                airC2.id: SpeakerConfig(role: .full),
                airC3.id: SpeakerConfig(role: .full)
            ]
        )
        #expect(fanned[airL2.id] == StageLayoutEngine.StagePoint(x: 0.16, y: 0.72))
        #expect(fanned[airR2.id] == StageLayoutEngine.StagePoint(x: 0.84, y: 0.72))
        #expect(fanned[airC2.id] == StageLayoutEngine.StagePoint(x: 0.34, y: 0.76))
        #expect(fanned[airC3.id] == StageLayoutEngine.StagePoint(x: 0.66, y: 0.76))
    }

    // MARK: - Drag Zones & Suggested Roles

    @Test("Drag zones classify boundaries and suggest roles for Air vs Master")
    func dragZonesAndSuggestedRole() {
        #expect(StageLayoutEngine.dragZone(forX: 0.10) == .left)
        #expect(StageLayoutEngine.dragZone(forX: 0.369) == .left)
        #expect(StageLayoutEngine.dragZone(forX: 0.37) == .center)
        #expect(StageLayoutEngine.dragZone(forX: 0.50) == .center)
        #expect(StageLayoutEngine.dragZone(forX: 0.63) == .center)
        #expect(StageLayoutEngine.dragZone(forX: 0.631) == .right)
        #expect(StageLayoutEngine.dragZone(forX: 0.95) == .right)
        #expect(StageLayoutEngine.dragZone(forX: .nan) == .center)

        #expect(StageLayoutEngine.DragZone.left.displayName == "Левый канал")
        #expect(StageLayoutEngine.DragZone.center.displayName == "Полный (Центр)")
        #expect(StageLayoutEngine.DragZone.right.displayName == "Правый канал")

        // Non-master (Air) snaps to left / full / right
        #expect(StageLayoutEngine.suggestedRole(forX: 0.20, currentRole: .right, isMaster: false) == .left)
        #expect(StageLayoutEngine.suggestedRole(forX: 0.50, currentRole: .left, isMaster: false) == .full)
        #expect(StageLayoutEngine.suggestedRole(forX: 0.80, currentRole: .full, isMaster: false) == .right)

        // Master always keeps its acoustic role regardless of drag X
        for role in [SpeakerRole.subCenter, .sub, .leftWithMonoBass, .full] {
            #expect(StageLayoutEngine.suggestedRole(forX: 0.10, currentRole: role, isMaster: true) == role)
            #expect(StageLayoutEngine.suggestedRole(forX: 0.50, currentRole: role, isMaster: true) == role)
            #expect(StageLayoutEngine.suggestedRole(forX: 0.90, currentRole: role, isMaster: true) == role)
        }
    }

    // MARK: - Snapshot Builder & Custom Position Preservation

    @Test("buildSnapshot preserves custom positions, falls back to defaults, and carries calibration metadata")
    func buildSnapshotPreservesCustomPositions() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air Left", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air Right", deviceClass: .macBookAir)

        let customPositions: [UUID: StageLayoutEngine.StagePoint] = [
            air1.id: StageLayoutEngine.StagePoint(x: 0.22, y: 0.61)
        ]
        let delays: [UUID: Double] = [
            pro.id: 0.0,
            air1.id: 3.5,
            air2.id: -2.25
        ]

        let snapshot = StageLayoutEngine.buildSnapshot(
            master: pro,
            masterConfig: SpeakerConfig(role: .subCenter, muted: false),
            masterMuted: false,
            masterBroadcastOnly: false,
            peers: [air1, air2],
            peerConfigs: [
                air1.id: SpeakerConfig(role: .left, hpfEnabled: true, muted: true),
                air2.id: SpeakerConfig(role: .right, hpfEnabled: true, muted: false)
            ],
            positions: customPositions,
            calibratedDelaysMs: delays,
            isCalibrated: true
        )

        #expect(snapshot.calibrated == true)
        #expect(snapshot.nodes.count == 3)

        // Master first with default position
        #expect(snapshot.nodes[0].id == pro.id)
        #expect(snapshot.nodes[0].isMaster == true)
        #expect(snapshot.nodes[0].x == 0.50)
        #expect(snapshot.nodes[0].y == 0.24)
        #expect(snapshot.nodes[0].isMuted == false)
        #expect(snapshot.nodes[0].calibratedDelayMs == 0.0)

        // Air 1 keeps custom position and mute flag
        #expect(snapshot.nodes[1].id == air1.id)
        #expect(snapshot.nodes[1].isMaster == false)
        #expect(snapshot.nodes[1].x == 0.22)
        #expect(snapshot.nodes[1].y == 0.61)
        #expect(snapshot.nodes[1].isMuted == true)
        #expect(snapshot.nodes[1].calibratedDelayMs == 3.5)

        // Air 2 falls back to default right position
        #expect(snapshot.nodes[2].id == air2.id)
        #expect(snapshot.nodes[2].x == 0.82)
        #expect(snapshot.nodes[2].y == 0.44)
        #expect(snapshot.nodes[2].isMuted == false)
        #expect(snapshot.nodes[2].calibratedDelayMs == -2.25)
    }

    // MARK: - Clamping & Distance Delta Math

    @Test("StagePoint clamping and acoustic distance delta calculation")
    func clampingAndDistanceDeltaMath() {
        let clampedCanvas = StageLayoutEngine.StagePoint(x: 0.01, y: 0.99).clampedToStageBounds
        #expect(clampedCanvas.x == StageLayoutEngine.minStageCoordinate)
        #expect(clampedCanvas.y == StageLayoutEngine.maxStageCoordinate)

        let nanPoint = StageLayoutEngine.StagePoint(x: .nan, y: -.infinity)
        #expect(nanPoint.x == 0.5)
        #expect(nanPoint.y == 0.5)

        #expect(abs(StageLayoutEngine.estimatedDistanceDeltaMeters(delayMs: 0.0)) < 1e-9)
        #expect(abs(StageLayoutEngine.estimatedDistanceDeltaMeters(delayMs: 10.0) - 3.43) < 1e-9)
        #expect(abs(StageLayoutEngine.estimatedDistanceDeltaMeters(delayMs: -5.0) - 1.715) < 1e-9)
        #expect(StageLayoutEngine.estimatedDistanceDeltaMeters(delayMs: .nan) == 0.0)
        #expect(StageLayoutEngine.estimatedDistanceDeltaMeters(delayMs: .infinity) == 0.0)

        // StagePoint mutation clamping via didSet
        var mutablePoint = StageLayoutEngine.StagePoint(x: 0.25, y: 0.75)
        mutablePoint.x = -2.0
        mutablePoint.y = 3.0
        #expect(mutablePoint.x == 0.0)
        #expect(mutablePoint.y == 1.0)
        mutablePoint.x = .nan
        mutablePoint.y = .infinity
        #expect(mutablePoint.x == 0.5)
        #expect(mutablePoint.y == 0.5)
    }

    @Test("ConfigUpdateMessage and StageLayoutSnapshot sanitize non-finite, empty, and oversized payloads")
    func configUpdateAndStageLayoutDefensiveSanitization() throws {
        // Non-finite and out-of-range masterGainDb
        let nanGain = ConfigUpdateMessage(speakerConfig: SpeakerConfig(), masterGainDb: .nan)
        #expect(nanGain.masterGainDb == 0.0)
        var clampedGain = ConfigUpdateMessage(speakerConfig: SpeakerConfig(), masterGainDb: 50.0)
        #expect(clampedGain.masterGainDb == AudioConstants.maxGainDb)
        clampedGain.masterGainDb = -100.0
        #expect(clampedGain.masterGainDb == AudioConstants.minGainDb)
        clampedGain.masterGainDb = .infinity
        #expect(clampedGain.masterGainDb == 0.0)

        // Empty and oversized artwork JPEG blobs are rejected to nil; valid size survives
        let emptyArtwork = ConfigUpdateMessage(speakerConfig: SpeakerConfig(), nowPlayingArtworkJPEG: Data())
        #expect(emptyArtwork.nowPlayingArtworkJPEG == nil)

        let oversizedArtwork = Data(repeating: 0xAB, count: ConfigUpdateMessage.maxArtworkJPEGBytes + 1)
        let rejectedOversized = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(),
            nowPlayingArtworkJPEG: oversizedArtwork
        )
        #expect(rejectedOversized.nowPlayingArtworkJPEG == nil)

        let maxAllowedArtwork = Data(repeating: 0xCD, count: ConfigUpdateMessage.maxArtworkJPEGBytes)
        let acceptedMax = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(),
            nowPlayingArtworkJPEG: maxAllowedArtwork
        )
        #expect(acceptedMax.nowPlayingArtworkJPEG?.count == ConfigUpdateMessage.maxArtworkJPEGBytes)
        // Must still fit inside WireFrame.maxFramePayloadSize even after base64 JSON encoding
        let encodedMaxFrame = try WireCodec.encodeConfigUpdate(acceptedMax)
        #expect(encodedMaxFrame.count <= Int(WireFrame.maxFramePayloadSize) + WireFrame.headerSize)

        // Oversized artwork in JSON decode is also dropped cleanly
        let oversizedJSON = """
        {
          "speakerConfig": {
            "role": "full",
            "hpfEnabled": false,
            "crossoverHz": 140.0,
            "gainDb": 0.0,
            "delayOffsetMs": 0.0,
            "muted": false
          },
          "masterGainDb": 99.0,
          "masterMuted": false,
          "targetLatencyMs": 350,
          "nowPlayingArtworkJPEG": "\(oversizedArtwork.base64EncodedString())"
        }
        """.data(using: .utf8)!
        let decodedOversized = try JSONDecoder().decode(ConfigUpdateMessage.self, from: oversizedJSON)
        #expect(decodedOversized.masterGainDb == AudioConstants.maxGainDb)
        #expect(decodedOversized.nowPlayingArtworkJPEG == nil)

        // StageLayoutSnapshot caps oversized node arrays in init, mutation, and decode
        let manyNodes = (0..<(StageLayoutSnapshot.maxNodeCount + 10)).map { idx in
            StageNodeSnapshot(
                id: UUID(),
                name: "Node \(idx)",
                deviceClass: .macBookAir,
                role: .full,
                isMaster: idx == 0,
                x: 0.5,
                y: 0.5
            )
        }
        var snapshot = StageLayoutSnapshot(nodes: manyNodes, calibrated: true)
        #expect(snapshot.nodes.count == StageLayoutSnapshot.maxNodeCount)
        snapshot.nodes = manyNodes
        #expect(snapshot.nodes.count == StageLayoutSnapshot.maxNodeCount)
    }

    @Test("buildSnapshot handles empty peers, duplicate/master peers, masterBroadcastOnly, non-finite delays, and overflow fanning")
    func buildSnapshotEdgeCasesAndOverflowFanning() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)

        // 1. Empty peers + masterBroadcastOnly + masterMuted
        let soloBroadcast = StageLayoutEngine.buildSnapshot(
            master: pro,
            masterConfig: SpeakerConfig(role: .leftWithMonoBass, muted: false),
            masterMuted: true,
            masterBroadcastOnly: true,
            peers: [],
            peerConfigs: [:],
            positions: [:],
            calibratedDelaysMs: [pro.id: .nan],
            isCalibrated: false
        )
        #expect(soloBroadcast.nodes.count == 1)
        #expect(soloBroadcast.nodes[0].x == 0.50)
        #expect(soloBroadcast.nodes[0].y == 0.24)
        #expect(soloBroadcast.nodes[0].isMuted == true)
        #expect(soloBroadcast.nodes[0].isBroadcastOnly == true)
        #expect(soloBroadcast.nodes[0].calibratedDelayMs == nil)

        // 2. Duplicate peers, master included in peers list, non-finite & out-of-range delays, >4 peers per role
        let leftPeers = (0..<6).map { makePeer(name: "L\($0)", deviceClass: .macBookAir) }
        let rightPeers = (0..<6).map { makePeer(name: "R\($0)", deviceClass: .macBookAir) }
        let centerPeers = (0..<6).map { makePeer(name: "C\($0)", deviceClass: .macBookAir) }
        let allPeers = [pro] + leftPeers + [leftPeers[0]] + rightPeers + [pro] + centerPeers + [centerPeers[2]]

        var configs: [UUID: SpeakerConfig] = [:]
        for p in leftPeers { configs[p.id] = SpeakerConfig(role: .left) }
        for p in rightPeers { configs[p.id] = SpeakerConfig(role: .right) }
        for p in centerPeers { configs[p.id] = SpeakerConfig(role: .full) }

        let delays: [UUID: Double] = [
            pro.id: 500.0,
            leftPeers[0].id: .infinity,
            rightPeers[0].id: -450.0,
            centerPeers[0].id: .nan
        ]

        let snap = StageLayoutEngine.buildSnapshot(
            master: pro,
            masterConfig: SpeakerConfig(role: .subCenter),
            masterMuted: false,
            masterBroadcastOnly: false,
            peers: allPeers,
            peerConfigs: configs,
            positions: [:],
            calibratedDelaysMs: delays,
            isCalibrated: true
        )

        #expect(snap.nodes.count == 1 + 18)
        #expect(snap.nodes[0].id == pro.id)
        #expect(snap.nodes[0].calibratedDelayMs == StageNodeSnapshot.maxCalibratedDelayMs)
        #expect(snap.nodes.first(where: { $0.id == leftPeers[0].id })?.calibratedDelayMs == nil)
        #expect(snap.nodes.first(where: { $0.id == rightPeers[0].id })?.calibratedDelayMs == StageNodeSnapshot.minCalibratedDelayMs)
        #expect(snap.nodes.first(where: { $0.id == centerPeers[0].id })?.calibratedDelayMs == nil)

        // Every generated coordinate stays within padded stage bounds
        for node in snap.nodes {
            #expect(node.x >= StageLayoutEngine.minStageCoordinate && node.x <= StageLayoutEngine.maxStageCoordinate)
            #expect(node.y >= StageLayoutEngine.minStageCoordinate && node.y <= StageLayoutEngine.maxStageCoordinate)
        }
    }
}
