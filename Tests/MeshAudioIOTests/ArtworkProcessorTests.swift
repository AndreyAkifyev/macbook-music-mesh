import CoreGraphics
import Foundation
import ImageIO
import MeshCore
import Testing
import UniformTypeIdentifiers
@testable import MeshAudioIO

@Suite("ArtworkProcessor & NowPlayingDetector")
struct ArtworkProcessorTests {

    // MARK: - Synthetic Image Helpers (CoreGraphics / ImageIO only)

    private static func makeSyntheticImageData(
        width: Int,
        height: Int,
        type: UTType = .png,
        draw: (CGContext, Int, Int) -> Void
    ) -> Data? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        draw(ctx, width, height)
        guard let image = ctx.makeImage(),
              let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let dest = CGImageDestinationCreateWithData(mutableData, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    private static func decodeImageDimensions(_ data: Data) -> (width: Int, height: Int, typeID: String?)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let uti = CGImageSourceGetType(source) as String?
        return (image.width, image.height, uti)
    }

    private static func rgbDistance(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == 3, b.count == 3 else { return 0 }
        let dr = Double(a[0]) - Double(b[0])
        let dg = Double(a[1]) - Double(b[1])
        let db = Double(a[2]) - Double(b[2])
        return sqrt(dr * dr + dg * dg + db * db)
    }

    // MARK: - ArtworkProcessor Tests

    @Test("stableArtworkID produces deterministic 16-char lowercase hex SHA-256 prefixes")
    func stableArtworkIDDeterminism() {
        let id1 = ArtworkProcessor.stableArtworkID(for: "https://i.scdn.co/image/abc123")
        let id2 = ArtworkProcessor.stableArtworkID(for: "https://i.scdn.co/image/abc123")
        let id3 = ArtworkProcessor.stableArtworkID(for: "https://i.scdn.co/image/xyz789")

        #expect(id1 == id2)
        #expect(id1 != id3)
        #expect(id1.count == 16)
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        #expect(id1.unicodeScalars.allSatisfy { hexChars.contains($0) })
    }

    @Test("Processes solid vibrant PNG into 128x128 compact JPEG with accurate primary and distinct secondary color")
    func solidVibrantColorProcessing() throws {
        let raw = try #require(Self.makeSyntheticImageData(width: 256, height: 256, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 240.0 / 255.0, green: 110.0 / 255.0, blue: 20.0 / 255.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })

        let processed = try #require(ArtworkProcessor.processImageData(raw, artworkID: "solid-orange"))
        #expect(processed.artworkID == "solid-orange")
        #expect(processed.jpegData.count > 100)
        #expect(processed.jpegData.count < 25 * 1024)

        let dims = try #require(Self.decodeImageDimensions(processed.jpegData))
        #expect(dims.width == ArtworkProcessor.targetDimension)
        #expect(dims.height == ArtworkProcessor.targetDimension)
        #expect(dims.typeID == UTType.jpeg.identifier)

        #expect(processed.primaryRGB.count == 3)
        #expect(processed.secondaryRGB.count == 3)
        #expect(Self.rgbDistance(processed.primaryRGB, [240, 110, 20]) < 15.0)
        #expect(Self.rgbDistance(processed.primaryRGB, processed.secondaryRGB) >= 40.0)
    }

    @Test("Extracts both vivid colors from a two-tone red/blue split image")
    func twoToneSplitColorExtraction() throws {
        let raw = try #require(Self.makeSyntheticImageData(width: 200, height: 200, type: .jpeg) { ctx, w, h in
            ctx.setFillColor(red: 230.0 / 255.0, green: 35.0 / 255.0, blue: 45.0 / 255.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
            ctx.setFillColor(red: 30.0 / 255.0, green: 95.0 / 255.0, blue: 235.0 / 255.0, alpha: 1.0)
            ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
        })

        let processed = try #require(ArtworkProcessor.processImageData(raw, artworkID: "red-blue"))
        #expect(processed.jpegData.count < 25 * 1024)

        let expectedRed: [UInt8] = [230, 35, 45]
        let expectedBlue: [UInt8] = [30, 95, 235]

        let pairMatches = (
            Self.rgbDistance(processed.primaryRGB, expectedRed) < 30.0 &&
            Self.rgbDistance(processed.secondaryRGB, expectedBlue) < 30.0
        ) || (
            Self.rgbDistance(processed.primaryRGB, expectedBlue) < 30.0 &&
            Self.rgbDistance(processed.secondaryRGB, expectedRed) < 30.0
        )
        #expect(pairMatches, "Expected red/blue pair, got primary=\(processed.primaryRGB), secondary=\(processed.secondaryRGB)")
    }

    @Test("Center-crops non-square 400x200 image to 128x128 square and preserves center artwork")
    func nonSquareCenterCrop() throws {
        // 400x200 image: black side bars (0..100 and 300..400), vivid emerald center (100..300)
        let raw = try #require(Self.makeSyntheticImageData(width: 400, height: 200, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0, alpha: 1)
            ctx.fill(CGRect(x: 100, y: 0, width: 200, height: h))
        })

        let processed = try #require(ArtworkProcessor.processImageData(raw, artworkID: "wide-crop"))
        let dims = try #require(Self.decodeImageDimensions(processed.jpegData))
        #expect(dims.width == 128)
        #expect(dims.height == 128)
        #expect(processed.jpegData.count < 25 * 1024)

        // After center-cropping out the black side bars, the entire 128x128 image is emerald green
        #expect(Self.rgbDistance(processed.primaryRGB, [30, 215, 96]) < 15.0)
    }

    @Test("Handles monochrome grey artwork gracefully with distinct synthesized secondary color")
    func monochromeGreyHandling() throws {
        let raw = try #require(Self.makeSyntheticImageData(width: 160, height: 160, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })

        let processed = try #require(ArtworkProcessor.processImageData(raw, artworkID: "mono-grey"))
        #expect(processed.primaryRGB.count == 3)
        #expect(processed.secondaryRGB.count == 3)
        #expect(processed.jpegData.count < 25 * 1024)
        #expect(Self.rgbDistance(processed.primaryRGB, processed.secondaryRGB) >= 35.0)
    }

    @Test("Rejects empty and corrupt image payloads cleanly")
    func corruptAndEmptyImageDataReturnNil() {
        #expect(ArtworkProcessor.processImageData(Data(), artworkID: "empty") == nil)
        #expect(ArtworkProcessor.processImageData(Data("not an image".utf8), artworkID: "corrupt") == nil)
        #expect(ArtworkProcessor.processImageData(Data([0xFF, 0xD8, 0x00, 0x01]), artworkID: "truncated-jpeg") == nil)
    }

    @Test("fallbackPalette returns curated 3-byte RGB pairs for all music services and default")
    func fallbackPalettes() {
        let sources = [
            "Яндекс Музыка",
            "Spotify",
            "Apple Music",
            "YouTube Music",
            "YouTube",
            "SoundCloud",
            "VLC"
        ]

        for source in sources {
            let palette = ArtworkProcessor.fallbackPalette(forSourceApp: source)
            #expect(palette.primary.count == 3)
            #expect(palette.secondary.count == 3)
            #expect(palette.primary != palette.secondary)
        }

        let yandex = ArtworkProcessor.fallbackPalette(forSourceApp: "Яндекс Музыка")
        #expect(yandex.primary == [255, 204, 0])
        #expect(yandex.secondary == [235, 94, 40])

        let spotify = ArtworkProcessor.fallbackPalette(forSourceApp: "Spotify")
        #expect(spotify.primary == [30, 215, 96])
        #expect(spotify.secondary == [16, 128, 118])
    }

    @Test("fetchAndProcess rejects invalid and non-HTTP URL schemes without making network calls")
    func fetchRejectsInvalidURLs() async {
        #expect(await ArtworkProcessor.fetchAndProcess(urlString: "") == nil)
        #expect(await ArtworkProcessor.fetchAndProcess(urlString: "file:///etc/hosts") == nil)
        #expect(await ArtworkProcessor.fetchAndProcess(urlString: "ftp://example.com/art.jpg") == nil)
        #expect(await ArtworkProcessor.fetchAndProcess(urlString: "not a url") == nil)
    }

    // MARK: - NowPlayingDetector Lifecycle & Mocked Behavior Tests

    @Test("NowPlayingDetector start/stop and setEnabled lifecycle is idempotent and triggers zero TCC prompts")
    func detectorLifecycleIdempotency() {
        let detector = NowPlayingDetector()

        // Calling stop before start is a safe no-op
        detector.stop()

        // Passing an empty allowed PID set ensures zero candidate apps and zero AppleScript calls
        detector.start(allowedPIDsProvider: { Set<pid_t>() })
        detector.start(allowedPIDsProvider: { Set<pid_t>() })
        detector.setEnabled(false)
        detector.setEnabled(true)
        detector.stop()
        detector.stop()
    }

    @Test("NowPlayingDetector emits Spotify track immediately then updates with fetched artwork and caches it")
    func detectorSpotifyArtworkFlowAndDeduplication() async throws {
        let artPNG = try #require(Self.makeSyntheticImageData(width: 128, height: 128, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 220.0 / 255.0, green: 40.0 / 255.0, blue: 160.0 / 255.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })
        let artURL = "https://example.invalid/spotify-cover.jpg"
        let expectedArtID = ArtworkProcessor.stableArtworkID(for: artURL)
        let processedArt = try #require(ArtworkProcessor.processImageData(artPNG, artworkID: expectedArtID))

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var updates: [NowPlayingUpdate] = []
            private var fetchCount: Int = 0

            func appendUpdate(_ update: NowPlayingUpdate) {
                lock.withLock { updates.append(update) }
            }

            func incrementFetchCount() {
                lock.withLock { fetchCount += 1 }
            }

            func updateCount() -> Int {
                lock.withLock { updates.count }
            }

            func snapshot() -> ([NowPlayingUpdate], Int) {
                lock.withLock { (updates, fetchCount) }
            }
        }
        let box = Box()

        let sep = "\u{001F}"
        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 101,
                        name: "Spotify",
                        bundleIdentifier: "com.spotify.client",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, bundleID in
                guard bundleID == "com.spotify.client" else { return .failed(-1, "") }
                return .success("PLAYING\(sep)Instant Crush\(sep)Daft Punk\(sep)Random Access Memories\(sep)\(artURL)")
            },
            artworkFetcher: { _ in
                box.incrementFetchCount()
                return processedArt
            }
        )

        detector.onUpdate = { update in
            box.appendUpdate(update)
        }

        detector.start(allowedPIDsProvider: { nil })
        detector.pollOnceForTesting()

        // Wait briefly for the async mock artwork task to finish and dispatch back to pollQueue
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if box.updateCount() >= 2 { break }
        }
        detector.drainQueueForTesting()

        // Polling again for the exact same track must deduplicate (no third update, no second fetch)
        detector.pollOnceForTesting()
        detector.drainQueueForTesting()

        let (updates, fetchCount) = box.snapshot()

        #expect(fetchCount == 1)
        #expect(updates.count == 2)
        #expect(updates[0].info?.title == "Instant Crush")
        #expect(updates[0].info?.artist == "Daft Punk")
        #expect(updates[0].info?.sourceApp == "Spotify")
        #expect(updates[0].info?.artworkID == expectedArtID)
        #expect(updates[0].artworkJPEG == nil)

        #expect(updates[1].info?.artworkID == expectedArtID)
        #expect(updates[1].artworkJPEG == processedArt.jpegData)
        #expect(updates[1].info?.accentPrimaryRGB == processedArt.primaryRGB)
        #expect(updates[1].info?.accentSecondaryRGB == processedArt.secondaryRGB)

        detector.stop()
    }

    @Test("NowPlayingDetector selects highest-priority music tab from Chrome helper and respects TCC -1743 denial")
    func detectorBrowserPriorityAndTCCDenial() {
        let sep = "\u{001F}"
        let recSep = "\u{001E}"

        // 1. Browser tab selection (Chrome Helper -> Yandex Music tab outranks YouTube watch & GitHub)
        var capturedBrowserUpdates: [NowPlayingUpdate] = []
        let browserDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 202,
                        name: "Google Chrome Helper (Renderer)",
                        bundleIdentifier: "com.google.Chrome.helper",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, bundleID in
                guard bundleID == "com.google.Chrome" else { return .failed(-1, "") }
                let tabs = [
                    "1\(sep)GitHub — PR #14\(sep)https://github.com/org/repo/pull/14",
                    "0\(sep)Daft Punk - Something About Us - YouTube\(sep)https://www.youtube.com/watch?v=123",
                    "0\(sep)▶ Instant Crush — Daft Punk — Яндекс Музыка\(sep)https://music.yandex.ru/album/1"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { _ in nil }
        )

        browserDetector.onUpdate = { capturedBrowserUpdates.append($0) }
        browserDetector.start(allowedPIDsProvider: { nil })
        browserDetector.pollOnceForTesting()
        browserDetector.stop()

        #expect(capturedBrowserUpdates.count == 1)
        #expect(capturedBrowserUpdates[0].info?.title == "Instant Crush")
        #expect(capturedBrowserUpdates[0].info?.artist == "Daft Punk")
        #expect(capturedBrowserUpdates[0].info?.sourceApp == "Яндекс Музыка")

        // 2. TCC -1743 denial is cached for the session and falls back gracefully to app name
        final class Counter: @unchecked Sendable {
            var scriptInvocations = 0
            var updates: [NowPlayingUpdate] = []
        }
        let counter = Counter()

        let deniedDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 303,
                        name: "Spotify",
                        bundleIdentifier: "com.spotify.client",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, _ in
                counter.scriptInvocations += 1
                return .automationDenied
            },
            artworkFetcher: { _ in nil }
        )

        deniedDetector.onUpdate = { counter.updates.append($0) }
        deniedDetector.start(allowedPIDsProvider: { nil })
        deniedDetector.pollOnceForTesting()
        deniedDetector.pollOnceForTesting()
        deniedDetector.pollOnceForTesting()
        deniedDetector.stop()

        // Script must only be attempted once; subsequent polls skip denied bundle ID immediately
        #expect(counter.scriptInvocations == 1)
        #expect(counter.updates.count == 1)
        #expect(counter.updates[0].info?.title == "Spotify")
        #expect(counter.updates[0].info?.artist == nil)
        #expect(counter.updates[0].info?.sourceApp == "Spotify")
    }

    // MARK: - Reviewer Edge-Case Tests

    private final class MockArtworkURLProtocol: URLProtocol, @unchecked Sendable {
        struct ResponseSpec: Sendable {
            let statusCode: Int
            let headers: [String: String]
            let body: Data
        }

        private static let lock = NSLock()
        private static var handlers: [String: ResponseSpec] = [:]

        static func register(url: String, spec: ResponseSpec) {
            lock.withLock { handlers[url] = spec }
        }

        static func unregister(url: String) {
            lock.withLock { _ = handlers.removeValue(forKey: url) }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let spec = Self.lock.withLock { Self.handlers[url.absoluteString] }
            guard let spec else {
                client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
                return
            }
            if let http = HTTPURLResponse(
                url: url,
                statusCode: spec.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: spec.headers
            ) {
                client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            }
            if !spec.body.isEmpty {
                client?.urlProtocol(self, didLoad: spec.body)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    @Test("fetchAndProcess enforces HTTP 2xx status codes and 512 KiB download cap")
    func fetchEnforcesHTTPStatusAndSizeCap() async throws {
        let validPNG = try #require(Self.makeSyntheticImageData(width: 160, height: 160, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.1, green: 0.8, blue: 0.4, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })

        let okURL = "https://mock-artwork.test/ok-\(UUID().uuidString).png"
        let notFoundURL = "https://mock-artwork.test/404-\(UUID().uuidString).png"
        let headerOversizeURL = "https://mock-artwork.test/header-big-\(UUID().uuidString).png"
        let streamOversizeURL = "https://mock-artwork.test/stream-big-\(UUID().uuidString).png"

        MockArtworkURLProtocol.register(
            url: okURL,
            spec: .init(statusCode: 200, headers: ["Content-Length": "\(validPNG.count)"], body: validPNG)
        )
        MockArtworkURLProtocol.register(
            url: notFoundURL,
            spec: .init(statusCode: 404, headers: [:], body: validPNG)
        )
        MockArtworkURLProtocol.register(
            url: headerOversizeURL,
            spec: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(ArtworkProcessor.maxDownloadBytes + 1)"],
                body: validPNG
            )
        )
        MockArtworkURLProtocol.register(
            url: streamOversizeURL,
            spec: .init(
                statusCode: 200,
                headers: [:],
                body: Data(repeating: 0xAA, count: ArtworkProcessor.maxDownloadBytes + 64)
            )
        )
        defer {
            MockArtworkURLProtocol.unregister(url: okURL)
            MockArtworkURLProtocol.unregister(url: notFoundURL)
            MockArtworkURLProtocol.unregister(url: headerOversizeURL)
            MockArtworkURLProtocol.unregister(url: streamOversizeURL)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockArtworkURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let ok = await ArtworkProcessor.fetchAndProcess(urlString: okURL, session: session)
        #expect(ok != nil)
        #expect(ok?.artworkID == ArtworkProcessor.stableArtworkID(for: okURL))

        #expect(await ArtworkProcessor.fetchAndProcess(urlString: notFoundURL, session: session) == nil)
        #expect(await ArtworkProcessor.fetchAndProcess(urlString: headerOversizeURL, session: session) == nil)
        #expect(await ArtworkProcessor.fetchAndProcess(urlString: streamOversizeURL, session: session) == nil)

        // Dotted Яндекс.Музыка spelling resolves to Yandex Music palette
        let yandexDotted = ArtworkProcessor.fallbackPalette(forSourceApp: "Яндекс.Музыка")
        #expect(yandexDotted.primary == [255, 204, 0])
        #expect(yandexDotted.secondary == [235, 94, 40])
    }

    @Test("NowPlayingDetector maps browser helper bundle IDs and skips closed apps before AppleScript")
    func detectorHelperBundleMappingAndRunningGuard() {
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "com.google.Chrome.helper") == "com.google.Chrome")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "com.google.Chrome.helper.renderer") == "com.google.Chrome")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "ru.yandex.desktop.yandex-browser.helper") == "ru.yandex.desktop.yandex-browser")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "company.thebrowser.Browser.helper") == "company.thebrowser.Browser")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "com.brave.Browser.Helper") == "com.brave.Browser")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "com.microsoft.edgemac.helper") == "com.microsoft.edgemac")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "com.apple.WebKit.GPU") == "com.apple.Safari")
        #expect(NowPlayingDetector.normalizedScriptableBundleID(forBundleID: "com.apple.WebKit.WebContent") == "com.apple.Safari")

        final class State: @unchecked Sendable {
            var scriptInvocations = 0
            var updates: [NowPlayingUpdate] = []
        }
        let state = State()

        // WebKit GPU playing audio when Safari is NOT running must never invoke AppleScript
        // and must not mislabel the fallback app name as "Safari".
        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 404,
                        name: "WebKit Audio Helper",
                        bundleIdentifier: "com.apple.WebKit.GPU",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, _ in
                state.scriptInvocations += 1
                return .success("")
            },
            artworkFetcher: { _ in nil },
            isAppRunning: { _ in false }
        )

        detector.onUpdate = { state.updates.append($0) }
        detector.start(allowedPIDsProvider: { nil })
        detector.pollOnceForTesting()
        detector.stop()

        #expect(state.scriptInvocations == 0)
        #expect(state.updates.count == 1)
        #expect(state.updates[0].info?.sourceApp == "WebKit Audio Helper")
    }

    @Test("NowPlayingDetector clears paused Spotify instead of flashing app name, handles setEnabled, and avoids retry storms")
    func detectorPauseSetEnabledAndFailedArtworkRetryGuard() async throws {
        let sep = "\u{001F}"
        let brokenArtURL = "https://example.invalid/broken-art.jpg"

        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var isSpotifyPlaying = true
            var updates: [NowPlayingUpdate] = []
            var fetchCount = 0

            func setPlaying(_ playing: Bool) {
                lock.withLock { isSpotifyPlaying = playing }
            }
            func playing() -> Bool {
                lock.withLock { isSpotifyPlaying }
            }
            func appendUpdate(_ u: NowPlayingUpdate) {
                lock.withLock { updates.append(u) }
            }
            func bumpFetch() {
                lock.withLock { fetchCount += 1 }
            }
            func snapshot() -> ([NowPlayingUpdate], Int) {
                lock.withLock { (updates, fetchCount) }
            }
        }
        let state = State()

        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 505,
                        name: "Spotify",
                        bundleIdentifier: "com.spotify.client",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, _ in
                if state.playing() {
                    return .success("PLAYING\(sep)Song Title\(sep)missing value\(sep)Album\(sep)\(brokenArtURL)")
                } else {
                    return .success("NOT_PLAYING")
                }
            },
            artworkFetcher: { _ in
                state.bumpFetch()
                return nil
            }
        )

        detector.onUpdate = { state.appendUpdate($0) }
        detector.start(allowedPIDsProvider: { nil })
        detector.pollOnceForTesting()

        // Allow failed artwork fetch task to complete on pollQueue
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if state.snapshot().1 >= 1 { break }
        }
        detector.drainQueueForTesting()

        // Subsequent polls for the same track must NOT retry the failed artwork URL
        detector.pollOnceForTesting()
        detector.pollOnceForTesting()
        detector.drainQueueForTesting()

        // Verify "missing value" artist was sanitized to nil
        let (midUpdates, fetchCountAfterRetries) = state.snapshot()
        #expect(fetchCountAfterRetries == 1)
        #expect(midUpdates.count == 1)
        #expect(midUpdates[0].info?.title == "Song Title")
        #expect(midUpdates[0].info?.artist == nil)
        #expect(midUpdates[0].info?.album == "Album")

        // Pausing Spotify (while CoreAudio isPlayingAudio still lingers true) must clear track cleanly
        state.setPlaying(false)
        detector.pollOnceForTesting()
        #expect(state.snapshot().0.last?.info == nil)

        // Resume playing, then disable and re-enable
        state.setPlaying(true)
        detector.pollOnceForTesting()
        #expect(state.snapshot().0.last?.info?.title == "Song Title")

        detector.setEnabled(false)
        detector.drainQueueForTesting()
        #expect(state.snapshot().0.last?.info == nil)

        detector.setEnabled(true)
        detector.drainQueueForTesting()
        #expect(state.snapshot().0.last?.info?.title == "Song Title")

        detector.stop()
    }

    @Test("NowPlayingDetector generation token drops stale artwork completion and re-entrant stop does not deadlock")
    func detectorGenerationTokenAndReentrantStop() async throws {
        let sep = "\u{001F}"
        let artA = "https://example.invalid/track-a.jpg"
        let artPNG = try #require(Self.makeSyntheticImageData(width: 128, height: 128, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })
        let processedA = try #require(
            ArtworkProcessor.processImageData(artPNG, artworkID: ArtworkProcessor.stableArtworkID(for: artA))
        )

        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            var trackIndex = 0
            var updates: [NowPlayingUpdate] = []
            var released = false
            var continuation: CheckedContinuation<Void, Never>?

            func setTrack(_ idx: Int) { lock.withLock { trackIndex = idx } }
            func currentTrack() -> Int { lock.withLock { trackIndex } }
            func append(_ u: NowPlayingUpdate) { lock.withLock { updates.append(u) } }
            func allUpdates() -> [NowPlayingUpdate] { lock.withLock { updates } }
            func releaseFetch() {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    released = true
                    defer { continuation = nil }
                    return continuation
                }
                cont?.resume()
            }
            func waitForRelease() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let shouldResumeNow: Bool = lock.withLock {
                        if released {
                            return true
                        }
                        continuation = cont
                        return false
                    }
                    if shouldResumeNow {
                        cont.resume()
                    }
                }
            }
        }
        let gate = Gate()

        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 606,
                        name: "Spotify",
                        bundleIdentifier: "com.spotify.client",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, _ in
                if gate.currentTrack() == 0 {
                    return .success("PLAYING\(sep)Track A\(sep)Artist A\(sep)Album A\(sep)\(artA)")
                } else {
                    return .success("PLAYING\(sep)Track B\(sep)Artist B\(sep)Album B\(sep)")
                }
            },
            artworkFetcher: { _ in
                await gate.waitForRelease()
                return processedA
            }
        )

        detector.onUpdate = { gate.append($0) }
        detector.start(allowedPIDsProvider: { nil })
        detector.pollOnceForTesting()

        // Wait briefly so the fetch task is suspended at gate
        try? await Task.sleep(nanoseconds: 25_000_000)

        // Rapidly switch to Track B (no artwork) before Track A's fetch resolves
        gate.setTrack(1)
        detector.pollOnceForTesting()

        // Release Track A's stale fetch and verify Track B is never overwritten with Track A's artwork
        gate.releaseFetch()
        try? await Task.sleep(nanoseconds: 25_000_000)
        detector.drainQueueForTesting()

        let updates = gate.allUpdates()
        #expect(updates.last?.info?.title == "Track B")
        #expect(updates.last?.artworkJPEG == nil)

        detector.stop()

        // Verify calling stop() synchronously inside onUpdate never deadlocks
        let reentrantDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 707,
                        name: "VLC",
                        bundleIdentifier: "org.videolan.vlc",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { _, _ in .failed(-1, "") },
            artworkFetcher: { _ in nil }
        )
        reentrantDetector.onUpdate = { _ in
            reentrantDetector.stop()
        }
        reentrantDetector.start(allowedPIDsProvider: { nil })
        reentrantDetector.pollOnceForTesting()
    }

    // MARK: - v1.1.1 Spotify oEmbed, DistributedNotificationCenter & TCC -1744 Tests

    @Test("spotifyTrackWebURL converts valid Spotify track/episode URIs and rejects invalid or malicious inputs")
    func spotifyTrackWebURLValidation() {
        #expect(
            ArtworkProcessor.spotifyTrackWebURL(fromTrackURI: "spotify:track:4cOdK2wGLETKBW3PvgPWqT")
                == "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT"
        )
        #expect(
            ArtworkProcessor.spotifyTrackWebURL(fromTrackURI: "spotify:episode:512ojhOuo1ktJprKbVcKyQ")
                == "https://open.spotify.com/episode/512ojhOuo1ktJprKbVcKyQ"
        )
        #expect(
            ArtworkProcessor.spotifyTrackWebURL(fromTrackURI: "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT")
                == "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT"
        )
        #expect(
            ArtworkProcessor.spotifyTrackWebURL(
                fromTrackURI: "https://open.spotify.com/episode/512ojhOuo1ktJprKbVcKyQ?si=abcdef1234"
            ) == "https://open.spotify.com/episode/512ojhOuo1ktJprKbVcKyQ"
        )

        // oEmbed URL percent-encodes the canonical web URL
        let oEmbedURL = ArtworkProcessor.spotifyOEmbedURL(forTrackURI: "spotify:track:4cOdK2wGLETKBW3PvgPWqT")
        #expect(
            oEmbedURL?.absoluteString
                == "https://open.spotify.com/oembed?url=https%3A%2F%2Fopen.spotify.com%2Ftrack%2F4cOdK2wGLETKBW3PvgPWqT"
        )

        // Invalid & malicious inputs must be rejected
        let invalidInputs = [
            "",
            "   ",
            "spotify:track:",
            "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M",
            "spotify:track:../etc/passwd",
            "spotify:track:abc/def",
            "spotify:track:abc?foo=bar",
            "spotify:track:abc:extra",
            "spotify:track:" + String(repeating: "a", count: 65),
            "http://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT",
            "https://evil.example.com/track/4cOdK2wGLETKBW3PvgPWqT",
            "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT/extra",
            "https://open.spotify.com/track/../admin",
            "https://open.spotify.com/track/abc%2Fdef",
            "https://user@open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT",
            "https://open.spotify.com/album/4cOdK2wGLETKBW3PvgPWqT",
            "file:///etc/passwd"
        ]
        for input in invalidInputs {
            #expect(
                ArtworkProcessor.spotifyTrackWebURL(fromTrackURI: input) == nil,
                "Expected nil for invalid URI: \(input)"
            )
        }
    }

    @Test("resolveSpotifyOEmbedArtworkURL parses thumbnail_url and enforces status, size cap, and JSON validation")
    func spotifyOEmbedResolutionAndEdgeCases() async throws {
        let validThumbPNG = try #require(Self.makeSyntheticImageData(width: 160, height: 160, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.12, green: 0.84, blue: 0.38, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })

        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let okTrackURI = "spotify:track:ok\(suffix)"
        let errTrackURI = "spotify:track:err\(suffix)"
        let oversizeHeaderURI = "spotify:track:hdr\(suffix)"
        let oversizeBodyURI = "spotify:track:big\(suffix)"
        let badJSONURI = "spotify:track:bad\(suffix)"
        let badSchemeURI = "spotify:track:file\(suffix)"

        let okEndpoint = try #require(ArtworkProcessor.spotifyOEmbedURL(forTrackURI: okTrackURI)?.absoluteString)
        let errEndpoint = try #require(ArtworkProcessor.spotifyOEmbedURL(forTrackURI: errTrackURI)?.absoluteString)
        let oversizeHeaderEndpoint = try #require(ArtworkProcessor.spotifyOEmbedURL(forTrackURI: oversizeHeaderURI)?.absoluteString)
        let oversizeBodyEndpoint = try #require(ArtworkProcessor.spotifyOEmbedURL(forTrackURI: oversizeBodyURI)?.absoluteString)
        let badJSONEndpoint = try #require(ArtworkProcessor.spotifyOEmbedURL(forTrackURI: badJSONURI)?.absoluteString)
        let badSchemeEndpoint = try #require(ArtworkProcessor.spotifyOEmbedURL(forTrackURI: badSchemeURI)?.absoluteString)

        let thumbURL = "https://mock-artwork.test/spotify-thumb-\(suffix).png"

        MockArtworkURLProtocol.register(
            url: okEndpoint,
            spec: .init(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: Data("{\"title\":\"Song\",\"thumbnail_url\":\"\(thumbURL)\"}".utf8)
            )
        )
        MockArtworkURLProtocol.register(
            url: thumbURL,
            spec: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(validThumbPNG.count)"],
                body: validThumbPNG
            )
        )
        MockArtworkURLProtocol.register(
            url: errEndpoint,
            spec: .init(statusCode: 500, headers: [:], body: Data("{\"thumbnail_url\":\"\(thumbURL)\"}".utf8))
        )
        MockArtworkURLProtocol.register(
            url: oversizeHeaderEndpoint,
            spec: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(ArtworkProcessor.maxOEmbedResponseBytes + 1)"],
                body: Data("{\"thumbnail_url\":\"\(thumbURL)\"}".utf8)
            )
        )
        MockArtworkURLProtocol.register(
            url: oversizeBodyEndpoint,
            spec: .init(
                statusCode: 200,
                headers: [:],
                body: Data(repeating: 0x20, count: ArtworkProcessor.maxOEmbedResponseBytes + 32)
            )
        )
        MockArtworkURLProtocol.register(
            url: badJSONEndpoint,
            spec: .init(statusCode: 200, headers: [:], body: Data("{not-valid-json".utf8))
        )
        MockArtworkURLProtocol.register(
            url: badSchemeEndpoint,
            spec: .init(
                statusCode: 200,
                headers: [:],
                body: Data("{\"thumbnail_url\":\"file:///etc/passwd\"}".utf8)
            )
        )

        defer {
            MockArtworkURLProtocol.unregister(url: okEndpoint)
            MockArtworkURLProtocol.unregister(url: thumbURL)
            MockArtworkURLProtocol.unregister(url: errEndpoint)
            MockArtworkURLProtocol.unregister(url: oversizeHeaderEndpoint)
            MockArtworkURLProtocol.unregister(url: oversizeBodyEndpoint)
            MockArtworkURLProtocol.unregister(url: badJSONEndpoint)
            MockArtworkURLProtocol.unregister(url: badSchemeEndpoint)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockArtworkURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let resolved = await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: okTrackURI, session: session)
        #expect(resolved == thumbURL)

        let endToEnd = await ArtworkProcessor.fetchAndProcessSpotifyURI(okTrackURI, session: session)
        #expect(endToEnd != nil)
        #expect(endToEnd?.jpegData.isEmpty == false)

        #expect(await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: errTrackURI, session: session) == nil)
        #expect(await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: oversizeHeaderURI, session: session) == nil)
        #expect(await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: oversizeBodyURI, session: session) == nil)
        #expect(await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: badJSONURI, session: session) == nil)
        #expect(await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: badSchemeURI, session: session) == nil)
        #expect(await ArtworkProcessor.resolveSpotifyOEmbedArtworkURL(trackURI: "invalid://uri", session: session) == nil)
    }

    @Test("NowPlayingDetector handles Spotify & Apple Music DistributedNotifications with zero AppleScript calls, oEmbed fetch, pause clearing, and quit cleanup")
    func detectorDistributedNotificationsFlow() async throws {
        let trackURI = "spotify:track:4cOdK2wGLETKBW3PvgPWqT"
        let expectedArtID = ArtworkProcessor.stableArtworkID(for: trackURI)
        let artPNG = try #require(Self.makeSyntheticImageData(width: 128, height: 128, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.12, green: 0.85, blue: 0.42, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })
        let processedArt = try #require(ArtworkProcessor.processImageData(artPNG, artworkID: expectedArtID))

        final class Harness: @unchecked Sendable {
            private let lock = NSLock()
            var runningBundles: Set<String> = ["com.spotify.client", "com.apple.Music"]
            var candidates: [NowPlayingDetector.CandidateApp] = [
                NowPlayingDetector.CandidateApp(
                    pid: 801,
                    name: "Spotify",
                    bundleIdentifier: "com.spotify.client",
                    isPlayingAudio: true
                )
            ]
            var scriptCalls: Int = 0
            var fetchedArtworkLocations: [String] = []
            var updates: [NowPlayingUpdate] = []

            func isRunning(_ bundleID: String) -> Bool {
                lock.withLock { runningBundles.contains(bundleID) }
            }
            func setRunning(_ bundleID: String, running: Bool) {
                lock.withLock {
                    if running {
                        runningBundles.insert(bundleID)
                    } else {
                        runningBundles.remove(bundleID)
                    }
                }
            }
            func currentCandidates() -> [NowPlayingDetector.CandidateApp] {
                lock.withLock { candidates }
            }
            func setCandidates(_ list: [NowPlayingDetector.CandidateApp]) {
                lock.withLock { candidates = list }
            }
            func recordScriptCall() {
                lock.withLock { scriptCalls += 1 }
            }
            func recordFetch(_ loc: String) {
                lock.withLock { fetchedArtworkLocations.append(loc) }
            }
            func appendUpdate(_ u: NowPlayingUpdate) {
                lock.withLock { updates.append(u) }
            }
            func snapshot() -> (scriptCalls: Int, fetched: [String], updates: [NowPlayingUpdate]) {
                lock.withLock { (scriptCalls, fetchedArtworkLocations, updates) }
            }
        }
        let harness = Harness()

        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in harness.currentCandidates() },
            appleScriptRunner: { _, _ in
                harness.recordScriptCall()
                return .automationDenied
            },
            artworkFetcher: { location in
                harness.recordFetch(location)
                return processedArt
            },
            isAppRunning: { bundleID in
                harness.isRunning(bundleID)
            },
            observeDistributedNotifications: true
        )

        detector.onUpdate = { harness.appendUpdate($0) }
        detector.start(allowedPIDsProvider: { nil })
        detector.drainQueueForTesting()

        // 1. Spotify Playing notification updates track immediately & triggers oEmbed fetch with ZERO AppleScript calls!
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Playing",
                "Name": "Never Gonna Give You Up",
                "Artist": "Rick Astley",
                "Album": "Whenever You Need Somebody",
                "Track ID": trackURI
            ]
        )

        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if harness.snapshot().updates.count >= 2 { break }
        }
        detector.drainQueueForTesting()

        let afterSpotifyPlay = harness.snapshot()
        #expect(afterSpotifyPlay.scriptCalls == 0)
        #expect(afterSpotifyPlay.fetched == [trackURI])
        #expect(afterSpotifyPlay.updates.count == 2)
        #expect(afterSpotifyPlay.updates[0].info?.title == "Never Gonna Give You Up")
        #expect(afterSpotifyPlay.updates[0].info?.artist == "Rick Astley")
        #expect(afterSpotifyPlay.updates[0].info?.album == "Whenever You Need Somebody")
        #expect(afterSpotifyPlay.updates[0].info?.sourceApp == "Spotify")
        #expect(afterSpotifyPlay.updates[0].info?.artworkID == expectedArtID)
        #expect(afterSpotifyPlay.updates[1].artworkJPEG == processedArt.jpegData)

        // 2. Spotify Paused notification clears track immediately and suppresses "Spotify" audio fallback
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Paused",
                "Name": "Never Gonna Give You Up"
            ]
        )
        detector.drainQueueForTesting()

        let afterSpotifyPause = harness.snapshot()
        #expect(afterSpotifyPause.scriptCalls == 0)
        #expect(afterSpotifyPause.updates.last?.info == nil)

        // 3. Spotify resumes, then quits -> cached distributed track is cleared on poll tick
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Playing",
                "Name": "Together Forever",
                "Artist": "Rick Astley"
            ]
        )
        detector.drainQueueForTesting()
        #expect(harness.snapshot().updates.last?.info?.title == "Together Forever")

        harness.setRunning("com.spotify.client", running: false)
        harness.setCandidates([])
        detector.pollOnceForTesting()
        #expect(harness.snapshot().updates.last?.info == nil)

        // When Spotify later reappears as a candidate without a new notification, old track must NOT resurrect
        harness.setRunning("com.spotify.client", running: true)
        harness.setCandidates([
            NowPlayingDetector.CandidateApp(
                pid: 802,
                name: "Spotify",
                bundleIdentifier: "com.spotify.client",
                isPlayingAudio: true
            )
        ])
        detector.pollOnceForTesting()
        // Falls back to AppleScript (which returns .automationDenied) -> fallback "Spotify", NOT stale "Together Forever"
        #expect(harness.snapshot().updates.last?.info?.title == "Spotify")
        #expect(harness.snapshot().scriptCalls == 1)

        // Even after Automation was denied for Spotify, a fresh DistributedNotification STILL works!
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Playing",
                "Name": "After Denial Track",
                "Artist": "Artist X"
            ]
        )
        detector.drainQueueForTesting()
        #expect(harness.snapshot().updates.last?.info?.title == "After Denial Track")
        #expect(harness.snapshot().scriptCalls == 1)

        // 4. Apple Music Playing and Paused via DistributedNotificationCenter (zero AppleScript calls)
        let scriptCallsBeforeAppleMusic = harness.snapshot().scriptCalls
        harness.setCandidates([
            NowPlayingDetector.CandidateApp(
                pid: 901,
                name: "Music",
                bundleIdentifier: "com.apple.Music",
                isPlayingAudio: true
            )
        ])
        detector.handleDistributedNotification(
            name: "com.apple.Music.playerInfo",
            userInfo: [
                "Player State": "Playing",
                "Name": "Around the World",
                "Artist": "Daft Punk",
                "Album": "Homework"
            ]
        )
        detector.drainQueueForTesting()

        let afterAMPlay = harness.snapshot()
        #expect(afterAMPlay.scriptCalls == scriptCallsBeforeAppleMusic)
        #expect(afterAMPlay.updates.last?.info?.title == "Around the World")
        #expect(afterAMPlay.updates.last?.info?.artist == "Daft Punk")
        #expect(afterAMPlay.updates.last?.info?.album == "Homework")
        #expect(afterAMPlay.updates.last?.info?.sourceApp == "Apple Music")

        detector.handleDistributedNotification(
            name: "com.apple.Music.playerInfo",
            userInfo: [
                "Player State": "Stopped"
            ]
        )
        detector.drainQueueForTesting()
        #expect(harness.snapshot().updates.last?.info == nil)
        #expect(harness.snapshot().scriptCalls == scriptCallsBeforeAppleMusic)

        detector.stop()
    }

    @Test("NowPlayingDetector classifies both -1743 and -1744 AppleScript errors as automationDenied")
    func detectorClassifies1743And1744AsAutomationDenied() {
        #expect(
            NowPlayingDetector.classifyAppleScriptError(
                errorNumber: -1743,
                message: "Not authorized to send Apple events"
            ) == .automationDenied
        )
        #expect(
            NowPlayingDetector.classifyAppleScriptError(
                errorNumber: -1744,
                message: "User consent required"
            ) == .automationDenied
        )
        #expect(
            NowPlayingDetector.classifyAppleScriptError(
                errorNumber: -600,
                message: "Application isn't running"
            ) == .failed(-600, "Application isn't running")
        )
    }

    @Test("NowPlayingDetector emits Spotify/Apple Music notification immediately during CoreAudio lag while strictly respecting allowedPIDs, grace expiry, and stopped state")
    func detectorDistributedNotificationCoreAudioLagAndAllowedPIDs() {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var allowedPIDs: Set<pid_t>? = nil
            var candidates: [NowPlayingDetector.CandidateApp] = []
            var updates: [NowPlayingUpdate] = []
            var clockNs: UInt64 = 10_000_000_000

            func setAllowed(_ pids: Set<pid_t>?) { lock.withLock { allowedPIDs = pids } }
            func getAllowed() -> Set<pid_t>? { lock.withLock { allowedPIDs } }
            func setCandidates(_ list: [NowPlayingDetector.CandidateApp]) { lock.withLock { candidates = list } }
            func getCandidates() -> [NowPlayingDetector.CandidateApp] { lock.withLock { candidates } }
            func appendUpdate(_ u: NowPlayingUpdate) { lock.withLock { updates.append(u) } }
            func allUpdates() -> [NowPlayingUpdate] { lock.withLock { updates } }
            func advanceClock(byNs delta: UInt64) { lock.withLock { clockNs += delta } }
            func nowNs() -> UInt64 { lock.withLock { clockNs } }
        }
        let state = State()

        let spotifyPID: pid_t = 9101
        let chromePID: pid_t = 9102
        let appleMusicPID: pid_t = 9103

        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in state.getCandidates() },
            appleScriptRunner: { _, _ in .automationDenied },
            artworkFetcher: { _ in nil },
            isAppRunning: { bundleID in
                bundleID == "com.spotify.client" || bundleID == "com.apple.Music"
            },
            pidBundleResolver: { pid in
                switch pid {
                case spotifyPID: return "com.spotify.client"
                case chromePID: return "com.google.Chrome"
                case appleMusicPID: return "com.apple.Music"
                default: return nil
                }
            },
            nowUptimeNs: { state.nowNs() },
            observeDistributedNotifications: false
        )
        detector.onUpdate = { state.appendUpdate($0) }

        // 0. Notification arriving BEFORE start() must be ignored and never leak into state.
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Playing",
                "Name": "Stale Before Start",
                "Artist": "Ghost"
            ]
        )
        detector.drainQueueForTesting()
        #expect(state.allUpdates().isEmpty)

        detector.start(allowedPIDsProvider: { state.getAllowed() })
        detector.pollOnceForTesting()
        #expect(state.allUpdates().isEmpty)

        // 1. allowedPIDs == nil ("Весь звук"): Spotify Playing arrives BEFORE CoreAudio reports isPlayingAudio.
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Playing",
                "Name": "Instant Start Track",
                "Artist": "Spotify Artist",
                "Track ID": "spotify:track:4cOdK2wGLETKBW3PvgPWqT"
            ]
        )
        detector.drainQueueForTesting()
        #expect(state.allUpdates().last?.info?.title == "Instant Start Track")
        #expect(state.allUpdates().last?.info?.sourceApp == "Spotify")

        // 2. Restrict allowedPIDs to Chrome ONLY -> Spotify notification must be suppressed.
        state.setAllowed([chromePID])
        detector.pollOnceForTesting()
        #expect(state.allUpdates().last?.info == nil)

        // 3. Restrict allowedPIDs to Spotify's PID (even while CoreAudio candidates is still empty) -> emits immediately.
        state.setAllowed([spotifyPID])
        detector.pollOnceForTesting()
        #expect(state.allUpdates().last?.info?.title == "Instant Start Track")

        // 4. Both Spotify and Apple Music report Playing under allowedPIDs == nil:
        //    most recent notification wins when neither has CoreAudio output yet,
        //    and actively outputting CoreAudio player wins when one is outputting.
        state.setAllowed(nil)
        detector.handleDistributedNotification(
            name: "com.apple.Music.playerInfo",
            userInfo: [
                "Player State": "Playing",
                "Name": "Newer Apple Music Track",
                "Artist": "Apple Artist"
            ]
        )
        detector.drainQueueForTesting()
        #expect(state.allUpdates().last?.info?.title == "Newer Apple Music Track")

        state.setCandidates([
            NowPlayingDetector.CandidateApp(
                pid: spotifyPID,
                name: "Spotify",
                bundleIdentifier: "com.spotify.client",
                isPlayingAudio: true
            )
        ])
        detector.pollOnceForTesting()
        #expect(state.allUpdates().last?.info?.title == "Instant Start Track")

        // 5. Once CoreAudio stops outputting Spotify AND grace window expires for unconfirmed Apple Music,
        //    neither lingers as a phantom track.
        state.setCandidates([])
        state.advanceClock(byNs: NowPlayingDetector.distributedCoreAudioLagGraceNs + 1_000_000)
        detector.pollOnceForTesting()
        #expect(state.allUpdates().last?.info == nil)

        // 6. Stop detector and verify a late notification does not stick when restarted.
        detector.stop()
        detector.handleDistributedNotification(
            name: "com.spotify.client.PlaybackStateChanged",
            userInfo: [
                "Player State": "Playing",
                "Name": "Late After Stop"
            ]
        )
        detector.drainQueueForTesting()

        state.setCandidates([])
        detector.start(allowedPIDsProvider: { nil })
        detector.pollOnceForTesting()
        #expect(state.allUpdates().last?.info?.title != "Late After Stop")

        detector.stop()
    }

    // MARK: - v1.1.2 Browser navigator.mediaSession.metadata, Pause & JS-Disabled Hint Tests

    @Test("NowPlayingDetector reads Chromium & Safari navigator.mediaSession.metadata JSON, normalizes protocol-relative artwork, fetches cover art, and clears hints")
    func detectorBrowserMediaSessionChromiumAndSafari() async throws {
        let sep = "\u{001F}"
        let recSep = "\u{001E}"
        let yandexRelativeArt = "//avatars.yandex.net/get-music-content/12345/abcdef/400x400"
        let expectedYandexArtURL = "https://avatars.yandex.net/get-music-content/12345/abcdef/400x400"
        let expectedYandexArtID = ArtworkProcessor.stableArtworkID(for: expectedYandexArtURL)

        let safariArtURL = "https://lh3.googleusercontent.com/ytmusic-cover-512"
        let expectedSafariArtID = ArtworkProcessor.stableArtworkID(for: safariArtURL)

        let artPNG = try #require(Self.makeSyntheticImageData(width: 128, height: 128, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.95, green: 0.72, blue: 0.08, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })
        let processedYandexArt = try #require(ArtworkProcessor.processImageData(artPNG, artworkID: expectedYandexArtID))
        let processedSafariArt = try #require(ArtworkProcessor.processImageData(artPNG, artworkID: expectedSafariArtID))

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var scripts: [String] = []
            var fetchedURLs: [String] = []
            var updates: [NowPlayingUpdate] = []

            func recordScript(_ s: String) { lock.withLock { scripts.append(s) } }
            func recordFetch(_ u: String) { lock.withLock { fetchedURLs.append(u) } }
            func appendUpdate(_ u: NowPlayingUpdate) { lock.withLock { updates.append(u) } }
            func snapshot() -> (scripts: [String], fetchedURLs: [String], updates: [NowPlayingUpdate]) {
                lock.withLock { (scripts, fetchedURLs, updates) }
            }
        }

        // 1. Chromium (Chrome Helper) with Yandex Music tab + protocol-relative artwork URL
        let chromeBox = Box()
        let chromeDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1101,
                        name: "Google Chrome Helper (Renderer)",
                        bundleIdentifier: "com.google.Chrome.helper",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, bundleID in
                chromeBox.recordScript(source)
                guard bundleID == "com.google.Chrome" else { return .failed(-1, "") }
                if source.contains("execute tab 2 of window 1 javascript") {
                    return .success(
                        #"{"t":"Кукушка","a":"Кино","al":"Чёрный альбом","img":"\#(yandexRelativeArt)"}"#
                    )
                }
                let tabs = [
                    "0\(sep)1\(sep)1\(sep)GitHub\(sep)https://github.com/meshaudio/app",
                    "1\(sep)1\(sep)2\(sep)Яндекс Музыка — собираем музыку и подкасты\(sep)https://music.yandex.ru/home"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { urlString in
                chromeBox.recordFetch(urlString)
                return processedYandexArt
            }
        )

        chromeDetector.onUpdate = { chromeBox.appendUpdate($0) }
        chromeDetector.start(allowedPIDsProvider: { nil })
        chromeDetector.pollOnceForTesting()

        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if chromeBox.snapshot().updates.count >= 2 { break }
        }
        chromeDetector.drainQueueForTesting()
        chromeDetector.stop()

        let chromeSnap = chromeBox.snapshot()
        #expect(chromeSnap.scripts.contains { $0.contains("execute tab 2 of window 1 javascript") })
        #expect(chromeSnap.fetchedURLs == [expectedYandexArtURL])
        #expect(chromeSnap.updates.count == 2)
        #expect(chromeSnap.updates[0].info?.title == "Кукушка")
        #expect(chromeSnap.updates[0].info?.artist == "Кино")
        #expect(chromeSnap.updates[0].info?.album == "Чёрный альбом")
        #expect(chromeSnap.updates[0].info?.sourceApp == "Яндекс Музыка")
        #expect(chromeSnap.updates[0].info?.artworkID == expectedYandexArtID)
        #expect(chromeSnap.updates[0].hint == nil)
        #expect(chromeSnap.updates[1].artworkJPEG == processedYandexArt.jpegData)
        #expect(chromeSnap.updates[1].hint == nil)

        // 2. Safari with YouTube Music tab + https:// artwork URL
        let safariBox = Box()
        let safariDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1102,
                        name: "Safari Web Content",
                        bundleIdentifier: "com.apple.WebKit.WebContent",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, bundleID in
                safariBox.recordScript(source)
                guard bundleID == "com.apple.Safari" else { return .failed(-1, "") }
                if source.contains("do JavaScript") && source.contains("in tab 3 of window 2") {
                    return .success(
                        #"{"t":"Resonance","a":"HOME","al":"Odyssey","img":"\#(safariArtURL)"}"#
                    )
                }
                let tabs = [
                    "1\(sep)1\(sep)1\(sep)Docs\(sep)https://developer.apple.com/",
                    "0\(sep)2\(sep)3\(sep)YouTube Music\(sep)https://music.youtube.com/watch?v=xyz"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { urlString in
                safariBox.recordFetch(urlString)
                return processedSafariArt
            }
        )

        safariDetector.onUpdate = { safariBox.appendUpdate($0) }
        safariDetector.start(allowedPIDsProvider: { nil })
        safariDetector.pollOnceForTesting()

        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if safariBox.snapshot().updates.count >= 2 { break }
        }
        safariDetector.drainQueueForTesting()
        safariDetector.stop()

        let safariSnap = safariBox.snapshot()
        #expect(safariSnap.scripts.contains { $0.contains("do JavaScript") && $0.contains("in tab 3 of window 2") })
        #expect(safariSnap.fetchedURLs == [safariArtURL])
        #expect(safariSnap.updates.count == 2)
        #expect(safariSnap.updates[0].info?.title == "Resonance")
        #expect(safariSnap.updates[0].info?.artist == "HOME")
        #expect(safariSnap.updates[0].info?.album == "Odyssey")
        #expect(safariSnap.updates[0].info?.sourceApp == "YouTube Music")
        #expect(safariSnap.updates[0].info?.artworkID == expectedSafariArtID)
        #expect(safariSnap.updates[0].hint == nil)
        #expect(safariSnap.updates[1].artworkJPEG == processedSafariArt.jpegData)
    }

    @Test("NowPlayingDetector handles __PAUSED__ by checking second music tab and clearing track when all music tabs are paused")
    func detectorBrowserMediaSessionPausedFallbackAndClear() {
        let sep = "\u{001F}"
        let recSep = "\u{001E}"

        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var secondTabPaused = false
            var updates: [NowPlayingUpdate] = []

            func setSecondPaused(_ paused: Bool) { lock.withLock { secondTabPaused = paused } }
            func isSecondPaused() -> Bool { lock.withLock { secondTabPaused } }
            func append(_ u: NowPlayingUpdate) { lock.withLock { updates.append(u) } }
            func all() -> [NowPlayingUpdate] { lock.withLock { updates } }
        }
        let state = State()

        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1201,
                        name: "Google Chrome",
                        bundleIdentifier: "com.google.Chrome",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, _ in
                if source.contains("execute tab 1 of window 1 javascript") {
                    return .success("__PAUSED__")
                }
                if source.contains("execute tab 2 of window 1 javascript") {
                    if state.isSecondPaused() {
                        return .success("__PAUSED__")
                    }
                    return .success(#"{"t":"Strobe","a":"deadmau5","al":"","img":""}"#)
                }
                let tabs = [
                    "1\(sep)1\(sep)1\(sep)Яндекс Музыка\(sep)https://music.yandex.ru/home",
                    "0\(sep)1\(sep)2\(sep)SoundCloud\(sep)https://soundcloud.com/deadmau5/strobe"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { _ in nil }
        )

        detector.onUpdate = { state.append($0) }
        detector.start(allowedPIDsProvider: { nil })

        // Tab 1 (active Yandex Music) is __PAUSED__ -> skips to Tab 2 (SoundCloud) and picks up its playing track
        detector.pollOnceForTesting()
        #expect(state.all().last?.info?.title == "Strobe")
        #expect(state.all().last?.info?.artist == "deadmau5")
        #expect(state.all().last?.info?.sourceApp == "SoundCloud")
        #expect(state.all().last?.hint == nil)

        // When Tab 2 also pauses, ALL music tabs are paused -> clears track cleanly (does NOT fall back to "Google Chrome")
        state.setSecondPaused(true)
        detector.pollOnceForTesting()
        #expect(state.all().last?.info == nil)
        #expect(state.all().last?.hint == nil)

        detector.stop()
    }

    @Test("NowPlayingDetector handles __JS_ERR__ with Russian hint, clean Yandex Music fallback, 6s retry cooldown, and automatic recovery")
    func detectorBrowserJSDisabledHintCooldownAndAutoRecovery() async throws {
        let sep = "\u{001F}"
        let recSep = "\u{001E}"
        let artURL = "https://avatars.yandex.net/get-music-content/999/cover/400x400"
        let artPNG = try #require(Self.makeSyntheticImageData(width: 128, height: 128, type: .png) { ctx, w, h in
            ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        })
        let processedArt = try #require(
            ArtworkProcessor.processImageData(artPNG, artworkID: ArtworkProcessor.stableArtworkID(for: artURL))
        )

        final class Harness: @unchecked Sendable {
            private let lock = NSLock()
            var clockNs: UInt64 = 1_000_000_000
            var jsEnabled = false
            var jsExecCalls = 0
            var updates: [NowPlayingUpdate] = []

            func nowNs() -> UInt64 { lock.withLock { clockNs } }
            func advance(byNs delta: UInt64) { lock.withLock { clockNs += delta } }
            func setJSEnabled(_ enabled: Bool) { lock.withLock { jsEnabled = enabled } }
            func isJSEnabled() -> Bool { lock.withLock { jsEnabled } }
            func bumpJSCall() { lock.withLock { jsExecCalls += 1 } }
            func append(_ u: NowPlayingUpdate) { lock.withLock { updates.append(u) } }
            func snapshot() -> (jsCalls: Int, updates: [NowPlayingUpdate]) {
                lock.withLock { (jsExecCalls, updates) }
            }
        }
        let harness = Harness()

        let detector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1301,
                        name: "Google Chrome Helper (Renderer)",
                        bundleIdentifier: "com.google.Chrome.helper",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, _ in
                if source.contains("execute tab 1 of window 1 javascript") {
                    harness.bumpJSCall()
                    if !harness.isJSEnabled() {
                        return .success(
                            "__JS_ERR__:12:Executing JavaScript through AppleScript is turned off. To turn it on, from the menu bar, go to View > Developer > Allow JavaScript from Apple Events."
                        )
                    }
                    return .success(
                        #"{"t":"Звезда по имени Солнце","a":"Кино","al":"","img":"\#(artURL)"}"#
                    )
                }
                let tabs = [
                    "1\(sep)1\(sep)1\(sep)Яндекс Музыка — собираем музыку и подкасты для вас\(sep)https://music.yandex.ru/home"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { _ in processedArt },
            nowUptimeNs: { harness.nowNs() }
        )

        detector.onUpdate = { harness.append($0) }
        detector.start(allowedPIDsProvider: { nil })

        // Poll 1: JS disabled -> emits clean "Яндекс Музыка" fallback (NOT "Google Chrome") + exact Chrome hint
        detector.pollOnceForTesting()
        let expectedHint = "Для трека и обложки в Google Chrome: Вид → Разработчикам → Разрешить JavaScript из Apple Events"
        let snap1 = harness.snapshot()
        #expect(snap1.jsCalls == 1)
        #expect(snap1.updates.count == 1)
        #expect(snap1.updates[0].info?.title == "Яндекс Музыка")
        #expect(snap1.updates[0].info?.sourceApp == "Яндекс Музыка")
        #expect(snap1.updates[0].info?.accentPrimaryRGB == [255, 204, 0])
        #expect(snap1.updates[0].info?.accentSecondaryRGB == [235, 94, 40])
        #expect(snap1.updates[0].hint == expectedHint)

        // Polls 2 & 3 inside the 6 s cooldown window must NOT hammer JS AppleScript, and must keep hint stable (zero churn)
        harness.advance(byNs: 2_000_000_000)
        detector.pollOnceForTesting()
        harness.advance(byNs: 2_000_000_000)
        detector.pollOnceForTesting()

        let snap2 = harness.snapshot()
        #expect(snap2.jsCalls == 1)
        #expect(snap2.updates.count == 1)

        // User enables "Allow JavaScript from Apple Events" and cooldown expires (>6 s) -> automatic recovery!
        harness.setJSEnabled(true)
        harness.advance(byNs: 3_000_000_000)
        detector.pollOnceForTesting()
        // Immediately after the recovery poll (before the 150 ms startup timer fires), exactly 2 JS calls occurred
        #expect(harness.snapshot().jsCalls == 2)

        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if harness.snapshot().updates.count >= 3 { break }
        }
        detector.drainQueueForTesting()

        let snap3 = harness.snapshot()
        #expect(snap3.jsCalls >= 2)
        #expect(snap3.updates.count == 3)
        #expect(snap3.updates[1].info?.title == "Звезда по имени Солнце")
        #expect(snap3.updates[1].info?.artist == "Кино")
        #expect(snap3.updates[1].info?.sourceApp == "Яндекс Музыка")
        #expect(snap3.updates[1].hint == nil)
        #expect(snap3.updates[2].artworkJPEG == processedArt.jpegData)
        #expect(snap3.updates[2].hint == nil)

        // Verify Safari hint string format too
        #expect(
            NowPlayingDetector.browserJavaScriptHint(bundleID: NowPlayingDetector.safariBundleID)
                == "Для трека и обложки в Safari включите: Разработка → Разрешить JavaScript из Apple Events"
        )
        #expect(
            NowPlayingDetector.browserJavaScriptHint(bundleID: "ru.yandex.desktop.yandex-browser")
                == "Для трека и обложки в Яндекс Браузер: Вид → Разработчикам → Разрешить JavaScript из Apple Events"
        )

        detector.stop()
    }

    @Test("NowPlayingDetector handles transient -1728 tab-closed errors, >30-tab active tab (tIdx=0), 3rd playing music tab, and stop() cooldown reset")
    func detectorBrowserEdgeCasesTransientErrorActiveTabAndThirdTab() {
        // 1. JS snippet must remain strictly AppleScript-double-quote-safe (no ", \, or newlines)
        let js = NowPlayingDetector.mediaSessionJavaScript
        #expect(!js.contains("\""))
        #expect(!js.contains("\\"))
        #expect(!js.contains("\n"))

        // 2. Transient -1728 ("Can't get tab") is NOT a JS-disabled error, while code 12 and localized JS messages ARE
        #expect(!NowPlayingDetector.isJavaScriptAppleEventsDisabledError(code: -1728, message: "Can't get tab 2 of window 1."))
        #expect(NowPlayingDetector.isJavaScriptAppleEventsDisabledError(code: 12, message: "Executing JavaScript through AppleScript is turned off."))
        #expect(NowPlayingDetector.isJavaScriptAppleEventsDisabledError(code: -10000, message: "You must enable 'Allow JavaScript from Apple Events'"))
        #expect(NowPlayingDetector.isJavaScriptAppleEventsDisabledError(code: -10000, message: "Включите Разрешить JavaScript из Apple Events"))

        let sep = "\u{001F}"
        let recSep = "\u{001E}"

        // 3. Transient -1728 on Tab 1 must NOT emit a false JS-disabled hint and must continue to Tab 2
        var transientUpdates: [NowPlayingUpdate] = []
        let transientDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1401,
                        name: "Google Chrome",
                        bundleIdentifier: "com.google.Chrome",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, _ in
                if source.contains("execute tab 1 of window 1 javascript") {
                    return .success("__JS_ERR__:-1728:Can't get tab 1 of window 1.")
                }
                if source.contains("execute tab 2 of window 1 javascript") {
                    return .success(#"{"t":"Around the World","a":"Daft Punk","al":"Homework","img":""}"#)
                }
                let tabs = [
                    "1\(sep)1\(sep)1\(sep)Яндекс Музыка\(sep)https://music.yandex.ru/home",
                    "0\(sep)1\(sep)2\(sep)YouTube Music\(sep)https://music.youtube.com/watch?v=123"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { _ in nil }
        )
        transientDetector.onUpdate = { transientUpdates.append($0) }
        transientDetector.start(allowedPIDsProvider: { nil })
        transientDetector.pollOnceForTesting()
        transientDetector.stop()

        #expect(transientUpdates.last?.info?.title == "Around the World")
        #expect(transientUpdates.last?.hint == nil)

        // 4. Active tab beyond tab #30 emitted with tIdx=0 uses `execute active tab of window 1 javascript`
        final class ScriptBox: @unchecked Sendable {
            private let lock = NSLock()
            var scripts: [String] = []
            func append(_ s: String) { lock.withLock { scripts.append(s) } }
            func all() -> [String] { lock.withLock { scripts } }
        }
        let activeTabScripts = ScriptBox()
        var activeTabUpdates: [NowPlayingUpdate] = []
        let overflowDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1402,
                        name: "Google Chrome",
                        bundleIdentifier: "com.google.Chrome",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, _ in
                activeTabScripts.append(source)
                if source.contains("execute active tab of window 1 javascript") {
                    return .success(#"{"t":"Digital Love","a":"Daft Punk","al":"Discovery","img":""}"#)
                }
                let tabs = [
                    "0\(sep)1\(sep)1\(sep)GitHub\(sep)https://github.com/meshaudio/app",
                    "1\(sep)1\(sep)0\(sep)Яндекс Музыка\(sep)https://music.yandex.ru/home"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { _ in nil }
        )
        overflowDetector.onUpdate = { activeTabUpdates.append($0) }
        overflowDetector.start(allowedPIDsProvider: { nil })
        overflowDetector.pollOnceForTesting()
        overflowDetector.stop()

        #expect(activeTabScripts.all().contains { $0.contains("execute active tab of window 1 javascript") })
        #expect(activeTabUpdates.last?.info?.title == "Digital Love")
        #expect(activeTabUpdates.last?.info?.sourceApp == "Яндекс Музыка")

        // 5. 3 music tabs: tabs 1 & 2 are __PAUSED__, tab 3 is a playing YouTube track -> Fallback 1 resolves tab 3
        var thirdTabUpdates: [NowPlayingUpdate] = []
        let thirdTabDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1403,
                        name: "Google Chrome",
                        bundleIdentifier: "com.google.Chrome",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, _ in
                if source.contains("execute tab 1 of window 1 javascript")
                    || source.contains("execute tab 2 of window 1 javascript") {
                    return .success("__PAUSED__")
                }
                let tabs = [
                    "1\(sep)1\(sep)1\(sep)Яндекс Музыка\(sep)https://music.yandex.ru/home",
                    "0\(sep)1\(sep)2\(sep)Spotify\(sep)https://open.spotify.com/track/123",
                    "0\(sep)1\(sep)3\(sep)Daft Punk - Instant Crush - YouTube\(sep)https://www.youtube.com/watch?v=abc"
                ].joined(separator: recSep)
                return .success(tabs)
            },
            artworkFetcher: { _ in nil }
        )
        thirdTabDetector.onUpdate = { thirdTabUpdates.append($0) }
        thirdTabDetector.start(allowedPIDsProvider: { nil })
        thirdTabDetector.pollOnceForTesting()
        thirdTabDetector.stop()

        #expect(thirdTabUpdates.last?.info?.title == "Instant Crush")
        #expect(thirdTabUpdates.last?.info?.artist == "Daft Punk")
        #expect(thirdTabUpdates.last?.info?.sourceApp == "YouTube")

        // 6. stop() clears jsDisabledCooldownUntilNs so restarting re-probes JS immediately
        final class RestartBox: @unchecked Sendable {
            private let lock = NSLock()
            var jsCalls = 0
            func bump() { lock.withLock { jsCalls += 1 } }
            func count() -> Int { lock.withLock { jsCalls } }
        }
        let restartBox = RestartBox()
        let restartDetector = NowPlayingDetector(
            pollIntervalSeconds: 60.0,
            audioAppsProvider: { _ in
                [
                    NowPlayingDetector.CandidateApp(
                        pid: 1404,
                        name: "Google Chrome",
                        bundleIdentifier: "com.google.Chrome",
                        isPlayingAudio: true
                    )
                ]
            },
            appleScriptRunner: { source, _ in
                if source.contains("execute tab 1 of window 1 javascript") {
                    restartBox.bump()
                    return .success("__JS_ERR__:12:Executing JavaScript through AppleScript is turned off.")
                }
                return .success("1\(sep)1\(sep)1\(sep)Яндекс Музыка\(sep)https://music.yandex.ru/home")
            },
            artworkFetcher: { _ in nil },
            nowUptimeNs: { 5_000_000_000 }
        )
        restartDetector.start(allowedPIDsProvider: { nil })
        restartDetector.pollOnceForTesting()
        restartDetector.pollOnceForTesting() // Inside cooldown -> skipped
        #expect(restartBox.count() == 1)

        restartDetector.stop()
        restartDetector.start(allowedPIDsProvider: { nil })
        restartDetector.pollOnceForTesting() // Cooldown was cleared on stop() -> re-probes immediately
        #expect(restartBox.count() == 2)
        restartDetector.stop()
    }
}
