import Testing
@testable import MeshCore

@Suite("DeviceClass")
struct DeviceClassTests {

    @Test("Legacy MacBookPro and MacBookAir hw.model identifiers")
    func legacyMacBookProAndAirModelIdentifiers() {
        #expect(DeviceClass.detect(fromModelIdentifier: "MacBookPro18,2") == .macBookPro)
        #expect(DeviceClass.detect(fromModelIdentifier: "MacBookPro16,1") == .macBookPro)
        #expect(DeviceClass.detect(fromModelIdentifier: "MacBookAir10,1") == .macBookAir)
        #expect(DeviceClass.detect(fromModelIdentifier: "MacBookAir9,1") == .macBookAir)
    }

    @Test("Apple Silicon MacXX,Y hw.model identifiers")
    func appleSiliconModelIdentifiers() {
        let proModels = [
            "Mac14,5", "Mac14,6", "Mac14,7", "Mac14,9", "Mac14,10",
            "Mac15,3", "Mac15,6", "Mac15,7", "Mac15,8", "Mac15,9", "Mac15,10", "Mac15,11",
            "Mac16,1", "Mac16,5", "Mac16,6", "Mac16,7", "Mac16,8"
        ]
        for model in proModels {
            #expect(DeviceClass.detect(fromModelIdentifier: model) == .macBookPro)
        }

        let airModels = [
            "Mac14,2", "Mac14,15",
            "Mac15,12", "Mac15,13",
            "Mac16,12", "Mac16,13"
        ]
        for model in airModels {
            #expect(DeviceClass.detect(fromModelIdentifier: model) == .macBookAir)
        }
    }

    @Test("IORegistry product-name detection handles future Apple Silicon Macs")
    func productNameDetectionFutureProofing() {
        #expect(
            DeviceClass.detect(
                fromModelIdentifier: "Mac19,99",
                productName: "MacBook Pro (16-inch, Nov 2026)"
            ) == .macBookPro
        )
        #expect(
            DeviceClass.detect(
                fromModelIdentifier: "Mac19,88",
                productName: "MacBook Air (15-inch, 2026)"
            ) == .macBookAir
        )
        #expect(DeviceClass.detect(fromProductName: "MacBook Pro (14-inch, Nov 2024)") == .macBookPro)
        #expect(DeviceClass.detect(fromProductName: "MacBook Air (13-inch, M3, 2024)") == .macBookAir)
        #expect(DeviceClass.detect(fromProductName: "Mac Studio") == .other)
    }

    @Test("Desktop and unknown models resolve to .other")
    func otherDesktopModels() {
        #expect(DeviceClass.detect(fromModelIdentifier: "Mac14,3") == .other)
        #expect(DeviceClass.detect(fromModelIdentifier: "Mac14,13") == .other)
        #expect(DeviceClass.detect(fromModelIdentifier: "iMac21,1") == .other)
        #expect(DeviceClass.detect(fromModelIdentifier: "Unknown") == .other)
        #expect(DeviceClass.detect(fromModelIdentifier: "   ") == .other)
    }

    @Test("Case-insensitive model identifiers and fallback when productName is generic")
    func caseInsensitiveAndProductFallback() {
        #expect(DeviceClass.detect(fromModelIdentifier: "  mac16,7 \n") == .macBookPro)
        #expect(DeviceClass.detect(fromModelIdentifier: "mac15,12") == .macBookAir)
        #expect(
            DeviceClass.detect(
                fromModelIdentifier: "Mac16,7",
                productName: "Unknown Device"
            ) == .macBookPro
        )
        #expect(
            DeviceClass.detect(
                fromModelIdentifier: "Mac15,12",
                productName: "   "
            ) == .macBookAir
        )
    }

    @Test("Current host hardware detection matches sysctl and IORegistry")
    func currentHardwareDetection() {
        let model = DeviceClass.currentModelIdentifier()
        #expect(!model.isEmpty)
        #expect(model != "Unknown")

        let productName = DeviceClass.currentProductName()
        let detected = DeviceClass.current()
        #expect(detected == DeviceClass.detect(fromModelIdentifier: model, productName: productName))
    }

    @Test("Role, preset, and latency metadata are valid")
    func roleAndPresetMetadataNonEmpty() {
        for role in SpeakerRole.allCases {
            #expect(!role.displayName.isEmpty)
            #expect(!role.shortName.isEmpty)
        }
        for preset in LayoutPreset.allCases {
            #expect(!preset.displayName.isEmpty)
        }
        #expect(LatencyMode.music.targetLatencyMs == 350)
        #expect(LatencyMode.video.targetLatencyMs == 100)
    }
}
