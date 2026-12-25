import Combine
import Foundation
import MeshAudioIO
import MeshCore
import MeshNet
import Testing
@testable import MeshAudioApp

@Suite("MeshCoordinator v1.1.0 Stage, Locate Ping & Now Playing")
@MainActor
struct MeshCoordinatorV11Tests {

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

    // MARK: - Interactive 2D Sound Stage Drag & Role Reassignment

    @Test("moveStageNode previews without broadcast on drag, then switches Air role on drop while preserving DSP trims")
    func moveStageNodeDragPreviewAndRoleSwitch() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air Left", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air Right", deviceClass: .macBookAir)

        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1, air2], isRunning: true)

        // Confirm initial Auto 2.1 layout: Pro = subCenter, Air 1 = left (HPF on), Air 2 = right (HPF on).
        #expect(coordinator.layoutPreset == .auto)
        #expect(coordinator.speakerConfigs[master.id]?.role == .subCenter)
        #expect(coordinator.speakerConfigs[air1.id]?.role == .left)
        #expect(coordinator.speakerConfigs[air2.id]?.role == .right)

        // Apply custom per-speaker trims/delays/HPF to Air 1 to verify they survive stage dragging.
        coordinator.updateSpeakerConfig(for: air1.id) { cfg in
            cfg.gainDb = -3.5
            cfg.delayOffsetMs = 6.2
            cfg.muted = true
        }
        let preservedHpf = coordinator.speakerConfigs[air1.id]?.hpfEnabled
        let preservedCrossover = coordinator.speakerConfigs[air1.id]?.crossoverHz
        #expect(preservedHpf == true)

        var dispatched: [(UUID, ConfigUpdateMessage)] = []
        coordinator.onMasterConfigDispatchForTesting = { peerId, msg in
            dispatched.append((peerId, msg))
        }

        // Seed artwork on Master to verify stage drags NEVER re-send JPEG artwork bytes.
        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0xFF, 0xD9])
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(
                info: NowPlayingInfo(
                    title: "Track One",
                    artist: "Artist",
                    sourceApp: "Spotify",
                    artworkID: "art-1"
                ),
                artworkJPEG: sampleJPEG
            )
        )
        dispatched.removeAll()

        // 1. Active drag (isFinished: false) -> updates local stage snapshot ONLY, zero network spam, role unchanged.
        coordinator.moveStageNode(
            peerId: air1.id,
            to: StageLayoutEngine.StagePoint(x: 0.85, y: 0.55),
            isFinished: false
        )
        #expect(dispatched.isEmpty)
        #expect(coordinator.speakerConfigs[air1.id]?.role == .left)
        #expect(coordinator.layoutPreset == .auto)
        let previewNode = coordinator.stageLayoutSnapshot.nodes.first(where: { $0.id == air1.id })
        #expect(previewNode?.x == 0.85)
        #expect(previewNode?.y == 0.55)

        // 2. Finish drag in right zone -> Air 1 switches .left -> .right, layoutPreset -> .manual, trims preserved.
        coordinator.moveStageNode(
            peerId: air1.id,
            to: StageLayoutEngine.StagePoint(x: 0.88, y: 0.60),
            isFinished: true
        )
        let afterRight = coordinator.speakerConfigs[air1.id]
        #expect(afterRight?.role == .right)
        #expect(afterRight?.hpfEnabled == preservedHpf)
        #expect(afterRight?.crossoverHz == preservedCrossover)
        #expect(afterRight?.gainDb == -3.5)
        #expect(afterRight?.delayOffsetMs == 6.2)
        #expect(afterRight?.muted == true)
        #expect(coordinator.layoutPreset == .manual)
        #expect(dispatched.count == 2)
        #expect(dispatched.allSatisfy { $0.1.nowPlayingArtworkJPEG == nil })
        #expect(dispatched.allSatisfy { $0.1.stageLayout == coordinator.stageLayoutSnapshot })

        // 3. Finish drag in center zone -> Air 1 switches .right -> .full while preserving trims.
        dispatched.removeAll()
        coordinator.moveStageNode(
            peerId: air1.id,
            to: StageLayoutEngine.StagePoint(x: 0.50, y: 0.72),
            isFinished: true
        )
        let afterCenter = coordinator.speakerConfigs[air1.id]
        #expect(afterCenter?.role == .full)
        #expect(afterCenter?.hpfEnabled == preservedHpf)
        #expect(afterCenter?.gainDb == -3.5)
        #expect(afterCenter?.delayOffsetMs == 6.2)
        #expect(afterCenter?.muted == true)
        #expect(dispatched.count == 2)

        // 4. Finish drag in left zone with out-of-bounds coordinates -> clamps to 0.06...0.94 and switches to .left.
        coordinator.moveStageNode(
            peerId: air1.id,
            to: StageLayoutEngine.StagePoint(x: 0.0, y: 1.0),
            isFinished: true
        )
        #expect(coordinator.speakerConfigs[air1.id]?.role == .left)
        #expect(coordinator.stagePositions[air1.id]?.x == StageLayoutEngine.minStageCoordinate)
        #expect(coordinator.stagePositions[air1.id]?.y == StageLayoutEngine.maxStageCoordinate)

        // 5. Unknown peer UUID is ignored safely.
        dispatched.removeAll()
        let unknownID = UUID()
        coordinator.moveStageNode(
            peerId: unknownID,
            to: StageLayoutEngine.StagePoint(x: 0.2, y: 0.2),
            isFinished: true
        )
        #expect(coordinator.stagePositions[unknownID] == nil)
        #expect(dispatched.isEmpty)
    }

    @Test("Dragging Master updates visual position without changing Master role or layout preset")
    func moveStageNodeMasterKeepsRole() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1, air2], isRunning: true)
        #expect(coordinator.speakerConfigs[master.id]?.role == .subCenter)
        #expect(coordinator.layoutPreset == .auto)

        var dispatchedCount = 0
        coordinator.onMasterConfigDispatchForTesting = { _, _ in
            dispatchedCount += 1
        }

        // Drag Master far right — role must remain .subCenter and preset must stay .auto.
        coordinator.moveStageNode(
            peerId: master.id,
            to: StageLayoutEngine.StagePoint(x: 0.88, y: 0.30),
            isFinished: true
        )

        #expect(coordinator.speakerConfigs[master.id]?.role == .subCenter)
        #expect(coordinator.layoutPreset == .auto)
        #expect(coordinator.stagePositions[master.id] == StageLayoutEngine.StagePoint(x: 0.88, y: 0.30))
        #expect(coordinator.stageLayoutSnapshot.nodes.first(where: { $0.id == master.id })?.x == 0.88)
        #expect(dispatchedCount == 2)
    }

    @Test("resetStagePositions restores defaults, peer disconnect prunes stale IDs, and calibration reflects in snapshot")
    func resetStagePositionsPruningAndCalibration() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1, air2], isRunning: true)

        let expectedDefaults = StageLayoutEngine.defaultPositions(
            master: master,
            masterConfig: coordinator.speakerConfigs[master.id]!,
            masterBroadcastOnly: false,
            peers: [air1, air2],
            peerConfigs: coordinator.speakerConfigs
        )
        #expect(coordinator.stagePositions == expectedDefaults)

        // Move Master & Air 1 away from defaults.
        coordinator.moveStageNode(peerId: master.id, to: StageLayoutEngine.StagePoint(x: 0.30, y: 0.40), isFinished: true)
        coordinator.moveStageNode(peerId: air1.id, to: StageLayoutEngine.StagePoint(x: 0.25, y: 0.80), isFinished: true)
        #expect(coordinator.stagePositions[master.id] != expectedDefaults[master.id])

        // Reset restores deterministic default positions and broadcasts.
        var resetDispatched: [(UUID, ConfigUpdateMessage)] = []
        coordinator.onMasterConfigDispatchForTesting = { peerId, msg in
            resetDispatched.append((peerId, msg))
        }
        coordinator.resetStagePositions()
        #expect(coordinator.stagePositions == expectedDefaults)
        #expect(resetDispatched.count == 2)

        // Apply calibrated delays -> stageLayoutSnapshot becomes calibrated with per-node delays.
        coordinator.setCalibrationAppliedDelaysForTesting([master.id: 0.0, air1.id: 3.4, air2.id: 5.1])
        #expect(coordinator.stageLayoutSnapshot.calibrated == true)
        #expect(coordinator.stageLayoutSnapshot.nodes.first(where: { $0.id == air1.id })?.calibratedDelayMs == 3.4)

        // Disconnect Air 2 -> pruned from stagePositions and stageLayoutSnapshot.
        coordinator.simulatePeerDisconnectedForTesting(air2)
        #expect(coordinator.stagePositions[air2.id] == nil)
        #expect(coordinator.stageLayoutSnapshot.nodes.contains(where: { $0.id == air2.id }) == false)
    }

    // MARK: - Targeted Speaker Locate Ping

    @Test("pingSpeaker sends one-shot locatePing only to target Air without artwork and highlights node")
    func pingSpeakerTargetedOneShot() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1, air2], isRunning: true)

        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0xFF, 0xD9])
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(
                info: NowPlayingInfo(title: "Song", sourceApp: "Music", artworkID: "art-ping"),
                artworkJPEG: sampleJPEG
            )
        )

        var dispatched: [(UUID, ConfigUpdateMessage)] = []
        coordinator.onMasterConfigDispatchForTesting = { peerId, msg in
            dispatched.append((peerId, msg))
        }

        // Ping Air 1 -> ONLY Air 1 receives a message, carrying locatePing and nil artwork.
        coordinator.pingSpeaker(peerId: air1.id)
        #expect(coordinator.highlightedStageNodeId == air1.id)
        #expect(coordinator.stageHighlightToken == 1)
        #expect(dispatched.count == 1)
        #expect(dispatched[0].0 == air1.id)
        #expect(dispatched[0].1.locatePing != nil)
        #expect(dispatched[0].1.nowPlayingArtworkJPEG == nil)

        // Subsequent regular config push must NOT persist locatePing.
        dispatched.removeAll()
        coordinator.setMasterMuted(true)
        #expect(dispatched.count == 2)
        #expect(dispatched.allSatisfy { $0.1.locatePing == nil })

        // Pinging Master highlights Master locally with zero peer network messages.
        dispatched.removeAll()
        coordinator.pingSpeaker(peerId: master.id)
        #expect(coordinator.highlightedStageNodeId == master.id)
        #expect(coordinator.stageHighlightToken == 2)
        #expect(dispatched.isEmpty)

        coordinator.stopAll()
        #expect(coordinator.highlightedStageNodeId == nil)
    }

    // MARK: - Master Now Playing & Artwork-Once-Per-Track Broadcast

    @Test("Master broadcasts artwork JPEG once per track change, omits on regular updates, and sends to newly joined Air")
    func masterNowPlayingArtworkOncePerTrack() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1], isRunning: true)

        var dispatched: [(UUID, ConfigUpdateMessage)] = []
        coordinator.onMasterConfigDispatchForTesting = { peerId, msg in
            dispatched.append((peerId, msg))
        }

        let jpeg1 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xAA, 0xBB, 0xFF, 0xD9])
        let track1Pending = NowPlayingInfo(
            title: "Midnight City",
            artist: "M83",
            sourceApp: "Spotify",
            artworkID: "art-m83",
            accentPrimaryRGB: [20, 40, 80],
            accentSecondaryRGB: [10, 20, 40]
        )
        let track1WithArt = NowPlayingInfo(
            title: "Midnight City",
            artist: "M83",
            sourceApp: "Spotify",
            artworkID: "art-m83",
            accentPrimaryRGB: [220, 64, 150],
            accentSecondaryRGB: [40, 80, 200]
        )

        // 1. Metadata arrives before artwork fetch finishes -> artworkJPEG nil.
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track1Pending, artworkJPEG: nil))
        #expect(dispatched.count == 1)
        #expect(dispatched[0].1.nowPlaying == track1Pending)
        #expect(dispatched[0].1.nowPlayingArtworkJPEG == nil)

        // 2. Artwork fetch completes -> broadcasts JPEG once to Air 1.
        dispatched.removeAll()
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track1WithArt, artworkJPEG: jpeg1))
        #expect(dispatched.count == 1)
        #expect(dispatched[0].1.nowPlaying == track1WithArt)
        #expect(dispatched[0].1.nowPlayingArtworkJPEG == jpeg1)

        // 3. Duplicate identical update -> zero redundant broadcasts.
        dispatched.removeAll()
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track1WithArt, artworkJPEG: jpeg1))
        #expect(dispatched.isEmpty)

        // 4. Regular config update (mute toggle) -> metadata stays present, artworkJPEG is nil!
        coordinator.setMasterMuted(true)
        #expect(dispatched.count == 1)
        #expect(dispatched[0].1.nowPlaying == track1WithArt)
        #expect(dispatched[0].1.nowPlayingArtworkJPEG == nil)

        // 5. Newly joined Air 2 connects -> Air 2 gets artwork JPEG, already-connected Air 1 gets nil JPEG,
        //    and BOTH receive a stageLayoutSnapshot that ALREADY includes Air 2!
        dispatched.removeAll()
        coordinator.simulatePeerConnectedForTesting(air2)
        let toAir1 = dispatched.first(where: { $0.0 == air1.id })?.1
        let toAir2 = dispatched.first(where: { $0.0 == air2.id })?.1
        #expect(toAir1?.nowPlaying == track1WithArt)
        #expect(toAir1?.nowPlayingArtworkJPEG == nil)
        #expect(toAir2?.nowPlaying == track1WithArt)
        #expect(toAir2?.nowPlayingArtworkJPEG == jpeg1)
        #expect(toAir1?.stageLayout?.nodes.contains(where: { $0.id == air2.id }) == true)
        #expect(toAir2?.stageLayout?.nodes.contains(where: { $0.id == air2.id }) == true)

        // 6. Track A -> Track B arrives FIRST with artworkJPEG: nil (pending fetch) -> clears Master & sends nil JPEG,
        //    then 300ms later Track B's artwork arrives -> broadcasts Track B's JPEG once!
        dispatched.removeAll()
        let track2Pending = NowPlayingInfo(
            title: "Starlight",
            artist: "Muse",
            sourceApp: "Spotify",
            artworkID: "art-muse",
            accentPrimaryRGB: [20, 40, 80],
            accentSecondaryRGB: [10, 20, 40]
        )
        let track2WithArt = NowPlayingInfo(
            title: "Starlight",
            artist: "Muse",
            sourceApp: "Spotify",
            artworkID: "art-muse",
            accentPrimaryRGB: [180, 120, 240],
            accentSecondaryRGB: [30, 50, 140]
        )
        let jpeg2 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xCC, 0xDD, 0xFF, 0xD9])
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track2Pending, artworkJPEG: nil))
        #expect(coordinator.masterNowPlaying == track2Pending)
        #expect(coordinator.masterNowPlayingArtwork == nil)
        #expect(dispatched.count == 2)
        #expect(dispatched.allSatisfy { $0.1.nowPlaying == track2Pending && $0.1.nowPlayingArtworkJPEG == nil })

        dispatched.removeAll()
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track2WithArt, artworkJPEG: jpeg2))
        #expect(coordinator.masterNowPlaying == track2WithArt)
        #expect(coordinator.masterNowPlayingArtwork == jpeg2)
        #expect(dispatched.count == 2)
        #expect(dispatched.allSatisfy { $0.1.nowPlaying == track2WithArt && $0.1.nowPlayingArtworkJPEG == jpeg2 })

        // 7. Disabling Now Playing sync clears Master state and notifies all peers with nowPlaying == nil;
        //    re-enabling accepts fresh updates cleanly.
        dispatched.removeAll()
        coordinator.setNowPlayingSyncEnabled(false)
        #expect(coordinator.masterNowPlaying == nil)
        #expect(coordinator.masterNowPlayingArtwork == nil)
        #expect(dispatched.count == 2)
        #expect(dispatched.allSatisfy { $0.1.nowPlaying == nil && $0.1.nowPlayingArtworkJPEG == nil })

        dispatched.removeAll()
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track2WithArt, artworkJPEG: jpeg2))
        #expect(coordinator.masterNowPlaying == nil)
        #expect(dispatched.isEmpty)

        coordinator.setNowPlayingSyncEnabled(true)
        coordinator.applyNowPlayingUpdateForTesting(NowPlayingUpdate(info: track2WithArt, artworkJPEG: jpeg2))
        #expect(coordinator.masterNowPlaying == track2WithArt)
        #expect(coordinator.masterNowPlayingArtwork == jpeg2)
        #expect(dispatched.count == 2)
        #expect(dispatched.allSatisfy { $0.1.nowPlayingArtworkJPEG == jpeg2 })
    }

    @Test("Capture filter shadow state tracks captureAllSystem vs selectedAppPIDs thread-safely")
    func captureFilterShadowStateTracking() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        coordinator.configureMasterForTesting(masterIdentity: master, peers: [], isRunning: false)

        #expect(coordinator.allowedCapturePIDsForTesting() == nil)

        coordinator.toggleSelectedApp(1234)
        coordinator.toggleSelectedApp(5678)
        // Still capturing all system audio -> nil.
        #expect(coordinator.allowedCapturePIDsForTesting() == nil)

        coordinator.setCaptureAllSystem(false)
        // Switching to selectedApps refreshes running apps; re-select test PIDs directly after.
        coordinator.toggleSelectedApp(4242)
        #expect(coordinator.allowedCapturePIDsForTesting()?.contains(4242) == true)

        coordinator.setCaptureAllSystem(true)
        #expect(coordinator.allowedCapturePIDsForTesting() == nil)
    }

    // MARK: - Client Artwork Caching, Locate Deduplication, Stage Layout & Reset

    @Test("Client caches artwork across same-artworkID updates, clears on track change, and clears on nil nowPlaying")
    func clientArtworkCacheLifecycle() {
        let coordinator = MeshCoordinator()
        coordinator.mode = .client

        let jpegA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x0A, 0x0B, 0xFF, 0xD9])
        let trackA = NowPlayingInfo(
            title: "Track A",
            artist: "Band A",
            sourceApp: "Spotify",
            artworkID: "art-A",
            accentPrimaryRGB: [200, 100, 50],
            accentSecondaryRGB: [40, 20, 10]
        )
        let trackB = NowPlayingInfo(
            title: "Track B",
            artist: "Band B",
            sourceApp: "Spotify",
            artworkID: "art-B",
            accentPrimaryRGB: [30, 120, 210],
            accentSecondaryRGB: [15, 60, 105]
        )

        // 1. Initial update carries nowPlaying + artwork JPEG -> cached.
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true),
                nowPlaying: trackA,
                nowPlayingArtworkJPEG: jpegA
            )
        )
        #expect(coordinator.clientNowPlaying == trackA)
        #expect(coordinator.clientNowPlayingArtwork == jpegA)

        // 2. Subsequent volume/gain update has nowPlayingArtworkJPEG == nil and same artworkID -> preserves cached JPEG!
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true, gainDb: -2.0),
                masterGainDb: -1.5,
                nowPlaying: trackA,
                nowPlayingArtworkJPEG: nil
            )
        )
        #expect(coordinator.clientNowPlaying == trackA)
        #expect(coordinator.clientNowPlayingArtwork == jpegA)

        // 3. New track with different artworkID and nil JPEG (artwork pending/absent) -> clears stale cover.
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true),
                nowPlaying: trackB,
                nowPlayingArtworkJPEG: nil
            )
        )
        #expect(coordinator.clientNowPlaying == trackB)
        #expect(coordinator.clientNowPlayingArtwork == nil)

        // 4. Playback stops (nowPlaying: nil) -> clears both metadata and artwork.
        let jpegB = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x0C, 0x0D, 0xFF, 0xD9])
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true),
                nowPlaying: trackB,
                nowPlayingArtworkJPEG: jpegB
            )
        )
        #expect(coordinator.clientNowPlayingArtwork == jpegB)

        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true),
                nowPlaying: nil,
                nowPlayingArtworkJPEG: nil
            )
        )
        #expect(coordinator.clientNowPlaying == nil)
        #expect(coordinator.clientNowPlayingArtwork == nil)
    }

    @Test("Client deduplicates LocatePingCommand by ID and resets stage/nowPlaying/flash cleanly on disconnect and stopAll")
    func clientLocateDeduplicationStageAndReset() {
        let coordinator = MeshCoordinator()
        coordinator.mode = .client

        let masterID = UUID()
        let stage = StageLayoutSnapshot(
            nodes: [
                StageNodeSnapshot(
                    id: masterID,
                    name: "Studio Pro",
                    deviceClass: .macBookPro,
                    role: .subCenter,
                    isMaster: true,
                    x: 0.50,
                    y: 0.24
                )
            ],
            calibrated: true
        )
        let pingID1 = UUID()
        let pingID2 = UUID()

        // First ping + stage layout -> activates flash and increments token to 1.
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .left),
                nowPlaying: NowPlayingInfo(title: "Live Track", sourceApp: "Music", artworkID: "id-1"),
                nowPlayingArtworkJPEG: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                stageLayout: stage,
                locatePing: LocatePingCommand(id: pingID1, serverTimeNs: 1_000_000)
            )
        )
        #expect(coordinator.clientStageLayout == stage)
        #expect(coordinator.clientLocateFlashActive == true)
        #expect(coordinator.clientLocateFlashToken == 1)

        // Duplicate ping with same ID -> ignored, token stays 1.
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .left),
                stageLayout: nil,
                locatePing: LocatePingCommand(id: pingID1, serverTimeNs: 1_000_000)
            )
        )
        #expect(coordinator.clientLocateFlashToken == 1)
        // Existing clientStageLayout is preserved when a message omits stageLayout.
        #expect(coordinator.clientStageLayout == stage)

        // New ping ID -> increments token to 2.
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .left),
                locatePing: LocatePingCommand(id: pingID2, serverTimeNs: 2_000_000)
            )
        )
        #expect(coordinator.clientLocateFlashToken == 2)

        // disconnectClient() clears all v1.1 client state cleanly.
        coordinator.disconnectClient()
        #expect(coordinator.clientNowPlaying == nil)
        #expect(coordinator.clientNowPlayingArtwork == nil)
        #expect(coordinator.clientStageLayout == nil)
        #expect(coordinator.clientLocateFlashActive == false)

        // After disconnect, receiving pingID2 again on a fresh session triggers cleanly (lastHandledLocatePingID was reset).
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .left),
                stageLayout: stage,
                locatePing: LocatePingCommand(id: pingID2, serverTimeNs: 3_000_000)
            )
        )
        #expect(coordinator.clientLocateFlashActive == true)
        #expect(coordinator.clientLocateFlashToken == 3)
        #expect(coordinator.clientStageLayout == stage)

        // stopAll() also clears all v1.1 client state cleanly.
        coordinator.stopAll()
        #expect(coordinator.clientNowPlaying == nil)
        #expect(coordinator.clientNowPlayingArtwork == nil)
        #expect(coordinator.clientStageLayout == nil)
        #expect(coordinator.clientLocateFlashActive == false)
    }

    // MARK: - Edge Cases: Zero @Published Churn, Calibration Bypass & Calibration Reset

    @Test("moveStageNode and resetStagePositions avoid redundant @Published emissions when unchanged")
    func stageMutationsAvoidRedundantPublishedChurn() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1], isRunning: true)

        // Move to boundary first so clamped coordinate is pinned at (0.06, 0.94).
        coordinator.moveStageNode(
            peerId: air1.id,
            to: StageLayoutEngine.StagePoint(x: 0.0, y: 1.0),
            isFinished: false
        )

        var changeCount = 0
        let cancellable = coordinator.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        // Repeating out-of-bounds drag frame clamps to the identical coordinate -> zero @Published churn!
        coordinator.moveStageNode(
            peerId: air1.id,
            to: StageLayoutEngine.StagePoint(x: 0.01, y: 0.99),
            isFinished: false
        )
        #expect(changeCount == 0)

        // Resetting once updates stagePositions & stageLayoutSnapshot; resetting a second time emits zero changes.
        coordinator.resetStagePositions()
        #expect(changeCount > 0)
        changeCount = 0

        var resetBroadcasts = 0
        coordinator.onMasterConfigDispatchForTesting = { _, _ in
            resetBroadcasts += 1
        }
        coordinator.resetStagePositions()
        #expect(changeCount == 0)
        #expect(resetBroadcasts == 0)
    }

    @Test("Calibration snapshot clears when calibrated peers disconnect or calibration resets")
    func calibrationSnapshotClearsOnDisconnectOrReset() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        coordinator.masterBroadcastOnly = true
        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1, air2], isRunning: true)

        coordinator.setCalibrationAppliedDelaysForTesting([air1.id: 0.0, air2.id: 4.2])
        #expect(coordinator.stageLayoutSnapshot.calibrated == true)
        #expect(coordinator.stageLayoutSnapshot.nodes.first(where: { $0.id == air2.id })?.calibratedDelayMs == 4.2)

        // Disconnect both calibrated Airs -> zero active calibrated nodes remain -> snapshot becomes uncalibrated.
        coordinator.simulatePeerDisconnectedForTesting(air1)
        #expect(coordinator.stageLayoutSnapshot.calibrated == true)
        coordinator.simulatePeerDisconnectedForTesting(air2)
        #expect(coordinator.stageLayoutSnapshot.calibrated == false)
        #expect(coordinator.stageLayoutSnapshot.nodes.allSatisfy { $0.calibratedDelayMs == nil })

        // Reconnect & re-apply calibration, then runAcousticCalibration fails pre-flight (<2 active speakers when only 1 Air)
        // -> must clear stageLayoutSnapshot.calibrated immediately!
        coordinator.simulatePeerConnectedForTesting(air1)
        coordinator.setCalibrationAppliedDelaysForTesting([air1.id: 1.5])
        #expect(coordinator.stageLayoutSnapshot.calibrated == true)
        coordinator.runAcousticCalibration()
        #expect(coordinator.calibrationAppliedDelays.isEmpty)
        #expect(coordinator.stageLayoutSnapshot.calibrated == false)
        #expect(coordinator.stageLayoutSnapshot.nodes.allSatisfy { $0.calibratedDelayMs == nil })
    }

    @Test("Locate pings are suppressed during calibrationBypassActive on both ClientHotPathState and UI, and reset on reconnect")
    func locatePingSuppressedDuringCalibrationAndResetOnReconnect() {
        let hotState = ClientHotPathState()
        let ping1 = LocatePingCommand(id: UUID(), serverTimeNs: 1_000_000)
        let ping2 = LocatePingCommand(id: UUID(), serverTimeNs: 2_000_000)

        // During calibrationBypassActive == true -> hot-path suppresses chime trigger.
        hotState.applyRemoteConfig(
            ConfigUpdateMessage(speakerConfig: SpeakerConfig(), calibrationBypassActive: true),
            to: nil
        )
        #expect(hotState.shouldTriggerLocatePing(ping1) == false)

        // Exiting calibration bypass -> same suppressed ping ID still deduplicated; new ping ID triggers once.
        hotState.applyRemoteConfig(
            ConfigUpdateMessage(speakerConfig: SpeakerConfig(), calibrationBypassActive: false),
            to: nil
        )
        #expect(hotState.shouldTriggerLocatePing(ping1) == false)
        #expect(hotState.shouldTriggerLocatePing(ping2) == true)
        #expect(hotState.shouldTriggerLocatePing(ping2) == false)

        // Resetting on reconnect allows ping2 again on a fresh session.
        hotState.resetLocatePingDeduplication()
        #expect(hotState.shouldTriggerLocatePing(ping2) == true)

        // Verify @MainActor client flash also suppresses during calibrationBypassActive.
        let coordinator = MeshCoordinator()
        coordinator.mode = .client
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .left),
                calibrationBypassActive: true,
                locatePing: ping1
            )
        )
        #expect(coordinator.clientLocateFlashActive == false)
        #expect(coordinator.clientLocateFlashToken == 0)

        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(role: .left),
                calibrationBypassActive: false,
                locatePing: ping2
            )
        )
        #expect(coordinator.clientLocateFlashActive == true)
        #expect(coordinator.clientLocateFlashToken == 1)
        coordinator.stopAll()
    }

    @Test("Client clears inline artwork when transitioning between two nil-artworkID tracks")
    func clientNilArtworkIDTransitionClearsStaleCover() {
        let coordinator = MeshCoordinator()
        coordinator.mode = .client

        let inlineJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x42, 0x42, 0xFF, 0xD9])
        let track1 = NowPlayingInfo(title: "Inline Track 1", sourceApp: "VLC", artworkID: nil)
        let track2 = NowPlayingInfo(title: "Inline Track 2", sourceApp: "VLC", artworkID: nil)

        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(),
                nowPlaying: track1,
                nowPlayingArtworkJPEG: inlineJPEG
            )
        )
        #expect(coordinator.clientNowPlayingArtwork == inlineJPEG)

        // Same nil-ID track on volume update -> preserves inline artwork.
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(gainDb: -1.0),
                nowPlaying: track1,
                nowPlayingArtworkJPEG: nil
            )
        )
        #expect(coordinator.clientNowPlayingArtwork == inlineJPEG)

        // Different nil-ID track without artwork -> clears stale inline cover!
        coordinator.applyClientConfigUpdateForTesting(
            ConfigUpdateMessage(
                speakerConfig: SpeakerConfig(),
                nowPlaying: track2,
                nowPlayingArtworkJPEG: nil
            )
        )
        #expect(coordinator.clientNowPlaying == track2)
        #expect(coordinator.clientNowPlayingArtwork == nil)
    }

    // MARK: - Zero-@Published Audio Level Sampling

    @Test("sampleCurrentAudioLevels returns silent safely without active playback")
    func sampleCurrentAudioLevelsWhenIdle() {
        let coordinator = MeshCoordinator()
        #expect(coordinator.sampleCurrentAudioLevels() == .silent)

        coordinator.mode = .master
        #expect(coordinator.sampleCurrentAudioLevels() == .silent)

        coordinator.mode = .client
        #expect(coordinator.sampleCurrentAudioLevels() == .silent)
    }

    // MARK: - v1.1.2 Now Playing Browser Hint Propagation & Clearing

    @Test("Master propagates nowPlayingHint equality-guarded and clears it on sync disable, nil update, and stopAll")
    func nowPlayingHintPropagationAndClearing() {
        let coordinator = MeshCoordinator()
        let master = makePeer(name: "Studio Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        coordinator.configureMasterForTesting(masterIdentity: master, peers: [air1], isRunning: true)

        #expect(coordinator.nowPlayingHint == nil)

        let hintText = "Для трека и обложки в Google Chrome: Вид → Разработчикам → Разрешить JavaScript из Apple Events"
        let yandexFallback = NowPlayingInfo(
            title: "Яндекс Музыка",
            sourceApp: "Яндекс Музыка",
            accentPrimaryRGB: [255, 204, 0],
            accentSecondaryRGB: [235, 94, 40]
        )

        var dispatchedCount = 0
        coordinator.onMasterConfigDispatchForTesting = { _, _ in
            dispatchedCount += 1
        }

        // 1. Applying update with hint sets nowPlayingHint and broadcasts track info
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(info: yandexFallback, artworkJPEG: nil, hint: hintText)
        )
        #expect(coordinator.nowPlayingHint == hintText)
        #expect(coordinator.masterNowPlaying == yandexFallback)
        #expect(dispatchedCount == 1)

        // 2. Identical repeat update causes zero @Published churn and zero extra network broadcasts
        var changeCount = 0
        let cancellable = coordinator.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        dispatchedCount = 0
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(info: yandexFallback, artworkJPEG: nil, hint: hintText)
        )
        #expect(changeCount == 0)
        #expect(dispatchedCount == 0)

        // 3. Clearing hint when real track arrives updates nowPlayingHint to nil
        let realTrack = NowPlayingInfo(
            title: "Группа крови",
            artist: "Кино",
            sourceApp: "Яндекс Музыка"
        )
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(info: realTrack, artworkJPEG: nil, hint: nil)
        )
        #expect(coordinator.nowPlayingHint == nil)
        #expect(coordinator.masterNowPlaying == realTrack)

        // 4. Re-setting hint and then disabling Now Playing sync clears nowPlayingHint immediately
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(info: yandexFallback, artworkJPEG: nil, hint: hintText)
        )
        #expect(coordinator.nowPlayingHint == hintText)

        coordinator.setNowPlayingSyncEnabled(false)
        #expect(coordinator.nowPlayingHint == nil)
        #expect(coordinator.masterNowPlaying == nil)

        // Updates arriving while sync is disabled are ignored
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(info: yandexFallback, artworkJPEG: nil, hint: hintText)
        )
        #expect(coordinator.nowPlayingHint == nil)

        // 5. Re-enabling, applying hint, then calling stopAll() clears nowPlayingHint
        coordinator.setNowPlayingSyncEnabled(true)
        coordinator.applyNowPlayingUpdateForTesting(
            NowPlayingUpdate(info: yandexFallback, artworkJPEG: nil, hint: hintText)
        )
        #expect(coordinator.nowPlayingHint == hintText)

        coordinator.stopAll()
        #expect(coordinator.nowPlayingHint == nil)
        #expect(coordinator.masterNowPlaying == nil)
    }
}
