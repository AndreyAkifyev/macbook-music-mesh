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
                guard bundleID == "com.spotify.client" else { return .failed(-1) }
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
                guard bundleID == "com.google.Chrome" else { return .failed(-1) }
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
            appleScriptRunner: { _, _ in .failed(-1) },
            artworkFetcher: { _ in nil }
        )
        reentrantDetector.onUpdate = { _ in
            reentrantDetector.stop()
        }
        reentrantDetector.start(allowedPIDsProvider: { nil })
        reentrantDetector.pollOnceForTesting()
    }
}
