import Foundation
import Testing
@testable import MeshCore

@Suite("AutoLayoutPlanner")
struct AutoLayoutPlannerTests {

    // MARK: - Helpers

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

    // MARK: - Auto Mode: 1 Pro + N Air

    @Test("Auto: 1 Pro + 0 Air -> Full, HPF off")
    func autoOneProZeroAir() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let plan = AutoLayoutPlanner.plan(
            peers: [pro],
            masterBroadcastOnly: false,
            crossoverHz: 140.0,
            preset: .auto
        )

        #expect(plan[pro.id]?.role == .full)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[pro.id]?.muted == false)
        #expect(plan[pro.id]?.crossoverHz == 140.0)
    }

    @Test("Auto: 1 Pro + 1 Air -> Pro Left+MonoBass, Air Right + HPF")
    func autoOneProOneAir() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1],
            masterBroadcastOnly: false,
            crossoverHz: 150.0,
            preset: .auto
        )

        #expect(plan[pro.id]?.role == .leftWithMonoBass)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.role == .right)
        #expect(plan[air1.id]?.hpfEnabled == true)
        #expect(plan[air1.id]?.crossoverHz == 150.0)
    }

    @Test("Auto: 1 Pro + 2 Air -> Pro Sub+Center, Airs Left/Right + HPF")
    func autoOneProTwoAir() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            crossoverHz: 140.0,
            preset: .auto
        )

        #expect(plan[pro.id]?.role == .subCenter)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.role == .left)
        #expect(plan[air1.id]?.hpfEnabled == true)
        #expect(plan[air2.id]?.role == .right)
        #expect(plan[air2.id]?.hpfEnabled == true)
    }

    @Test("Auto: 1 Pro + 3 Air preserves deterministic Air ordering")
    func autoOneProThreeAirAndDeterministicOrdering() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)
        let air3 = makePeer(name: "Air 3", deviceClass: .macBookAir)

        let before = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            preset: .auto
        )
        let after = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2, air3],
            masterBroadcastOnly: false,
            preset: .auto,
            existingConfigs: before
        )

        #expect(after[pro.id]?.role == .subCenter)
        #expect(after[pro.id]?.hpfEnabled == false)
        #expect(after[air1.id]?.role == .left)
        #expect(after[air1.id]?.hpfEnabled == true)
        #expect(after[air2.id]?.role == .right)
        #expect(after[air2.id]?.hpfEnabled == true)
        #expect(after[air3.id]?.role == .full)
        #expect(after[air3.id]?.hpfEnabled == true)
    }

    // MARK: - Auto Mode: Broadcast-Only Master (0 Active Pro)

    @Test("Auto: Broadcast-only Pro + 1 Air -> Air Full, HPF off")
    func autoBroadcastOnlyProWithOneAir() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1],
            masterBroadcastOnly: true,
            preset: .auto
        )

        #expect(plan[pro.id]?.muted == true)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.role == .full)
        #expect(plan[air1.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.muted == false)
    }

    @Test("Auto: Broadcast-only Pro + 2 Air -> Left/Right, HPF off")
    func autoBroadcastOnlyProWithTwoAir() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: true,
            preset: .auto
        )

        #expect(plan[pro.id]?.muted == true)
        #expect(plan[air1.id]?.role == .left)
        #expect(plan[air1.id]?.hpfEnabled == false)
        #expect(plan[air2.id]?.role == .right)
        #expect(plan[air2.id]?.hpfEnabled == false)
    }

    @Test("Auto: Broadcast-only Pro + 3 Air -> Left/Right/Full, HPF off")
    func autoBroadcastOnlyProWithThreeAir() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)
        let air3 = makePeer(name: "Air 3", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2, air3],
            masterBroadcastOnly: true,
            preset: .auto
        )

        #expect(plan[pro.id]?.muted == true)
        #expect(plan[air1.id]?.role == .left)
        #expect(plan[air1.id]?.hpfEnabled == false)
        #expect(plan[air2.id]?.role == .right)
        #expect(plan[air2.id]?.hpfEnabled == false)
        #expect(plan[air3.id]?.role == .full)
        #expect(plan[air3.id]?.hpfEnabled == false)
    }

    // MARK: - Auto Mode: Air as Master

    @Test("Auto: Air as master + 1 Air client -> Left/Right, HPF off")
    func autoAirAsMasterWithOneAirClient() {
        let airMaster = makePeer(name: "Air Master", deviceClass: .macBookAir, isMaster: true)
        let airClient = makePeer(name: "Air Client", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [airMaster, airClient],
            masterBroadcastOnly: false,
            preset: .auto
        )

        #expect(plan[airMaster.id]?.role == .left)
        #expect(plan[airMaster.id]?.hpfEnabled == false)
        #expect(plan[airClient.id]?.role == .right)
        #expect(plan[airClient.id]?.hpfEnabled == false)
    }

    @Test("Auto: Air as master + Pro client + Air client -> Pro gets Sub+Center")
    func autoAirAsMasterWithProClient() {
        let airMaster = makePeer(name: "Air Master", deviceClass: .macBookAir, isMaster: true)
        let proClient = makePeer(name: "Pro Client", deviceClass: .macBookPro)
        let airClient = makePeer(name: "Air Client", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [airMaster, proClient, airClient],
            masterBroadcastOnly: false,
            preset: .auto
        )

        #expect(plan[proClient.id]?.role == .subCenter)
        #expect(plan[proClient.id]?.hpfEnabled == false)
        #expect(plan[airMaster.id]?.role == .left)
        #expect(plan[airMaster.id]?.hpfEnabled == true)
        #expect(plan[airClient.id]?.role == .right)
        #expect(plan[airClient.id]?.hpfEnabled == true)
    }

    // MARK: - Explicit Presets

    @Test("Preset: system21 assigns Sub to Pro and Left/Right/Full+HPF to satellites")
    func presetSystem21() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)
        let air3 = makePeer(name: "Air 3", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2, air3],
            masterBroadcastOnly: false,
            crossoverHz: 160.0,
            preset: .system21
        )

        #expect(plan[pro.id]?.role == .sub)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.role == .left)
        #expect(plan[air1.id]?.hpfEnabled == true)
        #expect(plan[air2.id]?.role == .right)
        #expect(plan[air2.id]?.hpfEnabled == true)
        #expect(plan[air3.id]?.role == .full)
        #expect(plan[air3.id]?.hpfEnabled == true)
    }

    @Test("Preset: stereoWithBass assigns Left+MonoBass to Pro and Right/Full+HPF to others")
    func presetStereoWithBass() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            crossoverHz: 130.0,
            preset: .stereoWithBass
        )

        #expect(plan[pro.id]?.role == .leftWithMonoBass)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.role == .right)
        #expect(plan[air1.id]?.hpfEnabled == true)
        #expect(plan[air2.id]?.role == .full)
        #expect(plan[air2.id]?.hpfEnabled == true)
    }

    @Test("Preset: allFull assigns Full with HPF off to all active peers")
    func presetAllFull() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            preset: .allFull
        )

        for peer in [pro, air1, air2] {
            #expect(plan[peer.id]?.role == .full)
            #expect(plan[peer.id]?.hpfEnabled == false)
        }
    }

    @Test("Preset: manual preserves existing roles, HPF, gain, delay, and mute")
    func presetManualPreservesRolesAndHPF() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let existing: [UUID: SpeakerConfig] = [
            pro.id: SpeakerConfig(role: .sub, hpfEnabled: false, crossoverHz: 120, gainDb: 3.0, delayOffsetMs: -2.0, muted: false),
            air1.id: SpeakerConfig(role: .right, hpfEnabled: true, crossoverHz: 120, gainDb: -1.5, delayOffsetMs: 5.0, muted: true)
        ]

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            crossoverHz: 175.0,
            preset: .manual,
            existingConfigs: existing
        )

        #expect(plan[pro.id]?.role == .sub)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[pro.id]?.gainDb == 3.0)
        #expect(plan[pro.id]?.delayOffsetMs == -2.0)
        #expect(plan[pro.id]?.crossoverHz == 175.0)

        #expect(plan[air1.id]?.role == .right)
        #expect(plan[air1.id]?.hpfEnabled == true)
        #expect(plan[air1.id]?.gainDb == -1.5)
        #expect(plan[air1.id]?.delayOffsetMs == 5.0)
        #expect(plan[air1.id]?.muted == true)

        // New peer without existing config defaults to full/unmuted
        #expect(plan[air2.id]?.role == .full)
        #expect(plan[air2.id]?.hpfEnabled == false)
        #expect(plan[air2.id]?.muted == false)
    }

    // MARK: - User Trim / Delay / Mute Preservation

    @Test("Preserves delayOffsetMs, gainDb, and muted across auto replans")
    func preservesDelayOffsetGainDbAndMuteAcrossReplan() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let existing: [UUID: SpeakerConfig] = [
            pro.id: SpeakerConfig(role: .full, hpfEnabled: false, crossoverHz: 140, gainDb: 2.5, delayOffsetMs: -4.0, muted: false),
            air1.id: SpeakerConfig(role: .right, hpfEnabled: true, crossoverHz: 140, gainDb: -3.0, delayOffsetMs: 8.5, muted: true)
        ]

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            crossoverHz: 145.0,
            preset: .auto,
            existingConfigs: existing
        )

        #expect(plan[pro.id]?.role == .subCenter)
        #expect(plan[pro.id]?.gainDb == 2.5)
        #expect(plan[pro.id]?.delayOffsetMs == -4.0)
        #expect(plan[pro.id]?.muted == false)

        #expect(plan[air1.id]?.role == .left)
        #expect(plan[air1.id]?.gainDb == -3.0)
        #expect(plan[air1.id]?.delayOffsetMs == 8.5)
        #expect(plan[air1.id]?.muted == true)
    }

    // MARK: - Edge Cases

    @Test("Broadcast-only toggle ON then OFF cleanly unmutes master and restores active role")
    func broadcastOnlyToggleOnThenOffUnmutesMaster() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let initial = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            crossoverHz: 140.0,
            preset: .auto,
            existingConfigs: [
                pro.id: SpeakerConfig(gainDb: 1.5, delayOffsetMs: -3.0, muted: false),
                air1.id: SpeakerConfig(gainDb: -2.0, delayOffsetMs: 4.0, muted: true)
            ]
        )
        #expect(initial[pro.id]?.role == .subCenter)
        #expect(initial[pro.id]?.muted == false)

        let broadcastOnly = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: true,
            crossoverHz: 140.0,
            preset: .auto,
            existingConfigs: initial
        )
        #expect(broadcastOnly[pro.id]?.muted == true)
        #expect(broadcastOnly[air1.id]?.role == .left)
        #expect(broadcastOnly[air1.id]?.hpfEnabled == false)
        #expect(broadcastOnly[air1.id]?.muted == true)

        // Turning broadcast-only OFF must NOT leave master stuck muted!
        let restored = AutoLayoutPlanner.plan(
            peers: [pro, air1, air2],
            masterBroadcastOnly: false,
            crossoverHz: 140.0,
            preset: .auto,
            existingConfigs: broadcastOnly
        )
        #expect(restored[pro.id]?.role == .subCenter)
        #expect(restored[pro.id]?.muted == false)
        #expect(restored[pro.id]?.gainDb == 1.5)
        #expect(restored[pro.id]?.delayOffsetMs == -3.0)
        // Non-master manual mute remains preserved
        #expect(restored[air1.id]?.muted == true)
        #expect(restored[air1.id]?.hpfEnabled == true)
        #expect(restored[air2.id]?.role == .right)
        #expect(restored[air2.id]?.hpfEnabled == true)
    }

    @Test("Normal replan with wasMasterBroadcastOnly: false preserves explicit manual master mute")
    func normalReplanPreservesExplicitManualMasterMute() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)

        let existing: [UUID: SpeakerConfig] = [
            pro.id: SpeakerConfig(role: .leftWithMonoBass, hpfEnabled: false, crossoverHz: 140, muted: true)
        ]

        let replanned = AutoLayoutPlanner.plan(
            peers: [pro, air1],
            masterBroadcastOnly: false,
            crossoverHz: 160.0,
            preset: .auto,
            existingConfigs: existing,
            wasMasterBroadcastOnly: false
        )
        #expect(replanned[pro.id]?.muted == true)
        #expect(replanned[pro.id]?.crossoverHz == 160.0)

        let unmutedAfterBroadcastToggle = AutoLayoutPlanner.plan(
            peers: [pro, air1],
            masterBroadcastOnly: false,
            crossoverHz: 160.0,
            preset: .auto,
            existingConfigs: existing,
            wasMasterBroadcastOnly: true
        )
        #expect(unmutedAfterBroadcastToggle[pro.id]?.muted == false)
    }

    @Test("Manual preset preserves role and HPF across broadcast-only ON then OFF")
    func manualPresetPreservesRoleAndHPFAcrossBroadcastOnlyToggle() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)

        let manualExisting: [UUID: SpeakerConfig] = [
            pro.id: SpeakerConfig(role: .left, hpfEnabled: true, crossoverHz: 130, gainDb: 2.0, delayOffsetMs: 1.5, muted: false),
            air1.id: SpeakerConfig(role: .right, hpfEnabled: true, crossoverHz: 130, gainDb: -1.0, delayOffsetMs: 0.0, muted: false)
        ]

        let broadcast = AutoLayoutPlanner.plan(
            peers: [pro, air1],
            masterBroadcastOnly: true,
            crossoverHz: 130,
            preset: .manual,
            existingConfigs: manualExisting
        )
        #expect(broadcast[pro.id]?.muted == true)
        #expect(broadcast[pro.id]?.role == .left)
        #expect(broadcast[pro.id]?.hpfEnabled == true)

        let restored = AutoLayoutPlanner.plan(
            peers: [pro, air1],
            masterBroadcastOnly: false,
            crossoverHz: 130,
            preset: .manual,
            existingConfigs: broadcast
        )
        #expect(restored[pro.id]?.muted == false)
        #expect(restored[pro.id]?.role == .left)
        #expect(restored[pro.id]?.hpfEnabled == true)
        #expect(restored[pro.id]?.gainDb == 2.0)
        #expect(restored[pro.id]?.delayOffsetMs == 1.5)
    }

    @Test("Duplicate peer IDs are deduplicated without corrupting roles")
    func duplicatePeerIDsAreDeduplicated() {
        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)

        let plan = AutoLayoutPlanner.plan(
            peers: [pro, pro, air1, air1],
            masterBroadcastOnly: false,
            preset: .auto
        )

        #expect(plan.count == 2)
        #expect(plan[pro.id]?.role == .leftWithMonoBass)
        #expect(plan[pro.id]?.hpfEnabled == false)
        #expect(plan[air1.id]?.role == .right)
        #expect(plan[air1.id]?.hpfEnabled == true)
    }

    @Test("Zero peers and master-only broadcast-only edge cases")
    func zeroPeersAndBroadcastOnlyMasterOnly() {
        let empty = AutoLayoutPlanner.plan(peers: [], masterBroadcastOnly: false, preset: .auto)
        #expect(empty.isEmpty)

        let pro = makePeer(name: "Pro", deviceClass: .macBookPro, isMaster: true)
        let soloMuted = AutoLayoutPlanner.plan(
            peers: [pro],
            masterBroadcastOnly: true,
            crossoverHz: Double.nan,
            preset: .auto
        )
        #expect(soloMuted.count == 1)
        #expect(soloMuted[pro.id]?.muted == true)
        #expect(soloMuted[pro.id]?.role == .full)
        #expect(soloMuted[pro.id]?.crossoverHz == AudioConstants.defaultCrossoverHz)
    }

    @Test("Auto: 2 Pros + 0 Airs and 2 Pros + 2 Airs")
    func autoTwoProsLayouts() {
        let proMaster = makePeer(name: "Pro Master", deviceClass: .macBookPro, isMaster: true)
        let pro2 = makePeer(name: "Pro 2", deviceClass: .macBookPro)
        let air1 = makePeer(name: "Air 1", deviceClass: .macBookAir)
        let air2 = makePeer(name: "Air 2", deviceClass: .macBookAir)

        let twoProsOnly = AutoLayoutPlanner.plan(
            peers: [pro2, proMaster],
            masterBroadcastOnly: false,
            preset: .auto
        )
        // Master Pro is prioritized as primary (.left), second Pro gets .right
        #expect(twoProsOnly[proMaster.id]?.role == .left)
        #expect(twoProsOnly[proMaster.id]?.hpfEnabled == false)
        #expect(twoProsOnly[pro2.id]?.role == .right)
        #expect(twoProsOnly[pro2.id]?.hpfEnabled == false)

        let twoProsTwoAirs = AutoLayoutPlanner.plan(
            peers: [proMaster, pro2, air1, air2],
            masterBroadcastOnly: false,
            preset: .auto
        )
        #expect(twoProsTwoAirs[proMaster.id]?.role == .subCenter)
        #expect(twoProsTwoAirs[proMaster.id]?.hpfEnabled == false)
        #expect(twoProsTwoAirs[air1.id]?.role == .left)
        #expect(twoProsTwoAirs[air1.id]?.hpfEnabled == true)
        #expect(twoProsTwoAirs[air2.id]?.role == .right)
        #expect(twoProsTwoAirs[air2.id]?.hpfEnabled == true)
        #expect(twoProsTwoAirs[pro2.id]?.role == .full)
        #expect(twoProsTwoAirs[pro2.id]?.hpfEnabled == false)
    }
}
