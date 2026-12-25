import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - ProcessedArtwork

/// Compact resized album artwork and its extracted two-tone accent color palette.
public struct ProcessedArtwork: Equatable, Sendable {
    public let artworkID: String
    public let jpegData: Data
    public let primaryRGB: [UInt8]
    public let secondaryRGB: [UInt8]

    public init(
        artworkID: String,
        jpegData: Data,
        primaryRGB: [UInt8],
        secondaryRGB: [UInt8]
    ) {
        self.artworkID = artworkID
        self.jpegData = jpegData
        self.primaryRGB = primaryRGB
        self.secondaryRGB = secondaryRGB
    }
}

// MARK: - ArtworkProcessor

/// Pure CoreGraphics / ImageIO / CryptoKit album artwork processor.
///
/// Decodes arbitrary cover images off the main thread without AppKit `NSImage`,
/// center-crops to a 128×128 JPEG (<= ~24 KB), and extracts a vivid two-color
/// ambient lighting palette suitable for dark-studio UI surfaces.
public enum ArtworkProcessor {
    /// Target square artwork width and height in pixels.
    public static let targetDimension: Int = 128
    /// Maximum remote download size in bytes (512 KiB).
    public static let maxDownloadBytes: Int = 512 * 1024
    /// Default JPEG compression quality for 128×128 cover thumbnails.
    public static let jpegCompressionQuality: Double = 0.72
    /// Target upper bound for encoded JPEG payload size (24 KiB).
    public static let targetMaxJPEGBytes: Int = 24 * 1024
    /// Strict network request/resource timeout for remote artwork fetches.
    public static let fetchTimeoutSeconds: TimeInterval = 4.0
    /// Strict network request/resource timeout for Spotify oEmbed metadata resolution.
    public static let oEmbedTimeoutSeconds: TimeInterval = 3.0
    /// Maximum Spotify oEmbed JSON response size in bytes (64 KiB).
    public static let maxOEmbedResponseBytes: Int = 64 * 1024

    private static let paletteSampleDimension: Int = 16
    private static let maxAllowedSourceDimension: Int = 16_384
    private static let maxDecodeThumbnailDimension: Int = 2048
    private static let maxSpotifyIDLength: Int = 64

    private static let oEmbedQueryValueAllowedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static let defaultFetchSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = fetchTimeoutSeconds
        config.timeoutIntervalForResource = fetchTimeoutSeconds
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private static let defaultOEmbedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = oEmbedTimeoutSeconds
        config.timeoutIntervalForResource = oEmbedTimeoutSeconds
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    // MARK: - Public API

    /// Computes a deterministic 16-hex-character SHA-256 prefix for cache and wire identification.
    public static func stableArtworkID(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Decodes `rawData`, center-crops to `128×128`, encodes a compact JPEG, and extracts
    /// two visually distinct dominant RGB colors. Returns `nil` for empty or corrupt data.
    public static func processImageData(_ rawData: Data, artworkID: String) -> ProcessedArtwork? {
        guard !rawData.isEmpty else { return nil }

        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cgImage = decodeBoundedImage(from: source),
              cgImage.width > 0,
              cgImage.height > 0 else {
            return nil
        }

        // Center-crop to largest centered square
        let side = min(cgImage.width, cgImage.height)
        let cropRect = CGRect(
            x: (cgImage.width - side) / 2,
            y: (cgImage.height - side) / 2,
            width: side,
            height: side
        )
        let squareImage = cgImage.cropping(to: cropRect) ?? cgImage

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? Optional(CGColorSpaceCreateDeviceRGB()) else {
            return nil
        }

        // Render opaque 128×128 sRGB bitmap
        let dim = targetDimension
        let bytesPerRow = dim * 4
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: dim, height: dim))
        context.interpolationQuality = .high
        context.draw(squareImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        guard let resizedImage = context.makeImage() else {
            return nil
        }

        guard let jpegData = encodeCompactJPEG(from: resizedImage) else {
            return nil
        }

        let (primary, secondary) = extractDominantPalette(from: resizedImage, colorSpace: colorSpace)
        return ProcessedArtwork(
            artworkID: artworkID,
            jpegData: jpegData,
            primaryRGB: primary,
            secondaryRGB: secondary
        )
    }

    /// Returns a curated dark-studio two-color accent palette for a given music source app.
    public static func fallbackPalette(forSourceApp sourceApp: String) -> (primary: [UInt8], secondary: [UInt8]) {
        let normalized = sourceApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized.contains("яндекс музык")
            || normalized.contains("яндекс.музык")
            || normalized.contains("yandex music") {
            return ([255, 204, 0], [235, 94, 40])
        }
        if normalized.contains("spotify") {
            return ([30, 215, 96], [16, 128, 118])
        }
        if normalized == "apple music" || normalized == "music" || normalized == "музыка" {
            return ([250, 45, 72], [110, 64, 201])
        }
        if normalized.contains("youtube") {
            return ([255, 45, 65], [175, 42, 130])
        }
        if normalized.contains("soundcloud") {
            return ([255, 85, 0], [215, 130, 25])
        }
        return ([99, 102, 241], [56, 189, 248])
    }

    /// Downloads remote artwork over HTTP(S) with a strict 4-second timeout and 512 KiB size cap,
    /// then resizes and extracts its palette. Returns `nil` cleanly on any error or timeout.
    public static func fetchAndProcess(
        urlString: String,
        session: URLSession? = nil
    ) async -> ProcessedArtwork? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: fetchTimeoutSeconds)
        request.httpMethod = "GET"

        let activeSession = session ?? defaultFetchSession

        do {
            let (asyncBytes, response) = try await activeSession.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            if response.expectedContentLength > Int64(maxDownloadBytes) {
                return nil
            }

            let initialCapacity: Int
            if response.expectedContentLength > 0 {
                initialCapacity = min(Int(response.expectedContentLength), maxDownloadBytes)
            } else {
                initialCapacity = 16_384
            }

            var buffer = Data()
            buffer.reserveCapacity(initialCapacity)

            for try await byte in asyncBytes {
                if Task.isCancelled {
                    return nil
                }
                if buffer.count >= maxDownloadBytes {
                    return nil
                }
                buffer.append(byte)
            }

            guard !buffer.isEmpty else { return nil }
            let artworkID = stableArtworkID(for: trimmed)
            return processImageData(buffer, artworkID: artworkID)
        } catch {
            return nil
        }
    }

    // MARK: - Spotify URI & oEmbed Artwork Resolution

    private struct SpotifyOEmbedResponse: Decodable {
        let thumbnail_url: String?
    }

    /// Converts a Spotify track or episode URI (or validated `open.spotify.com` web URL)
    /// into a canonical `https://open.spotify.com/<track|episode>/<id>` URL string.
    ///
    /// Strictly validates that the Spotify identifier is ASCII alphanumeric with no path
    /// traversal, extra path segments, or injection characters.
    public static func spotifyTrackWebURL(fromTrackURI trackURI: String) -> String? {
        let trimmed = trackURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("spotify:") {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            let kind = parts[1].lowercased()
            let identifier = String(parts[2])
            guard (kind == "track" || kind == "episode"),
                  isValidSpotifyIdentifier(identifier) else {
                return nil
            }
            return "https://open.spotify.com/\(kind)/\(identifier)"
        }

        guard lowered.hasPrefix("https://"),
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "open.spotify.com",
              components.user == nil,
              components.password == nil,
              components.port == nil else {
            return nil
        }

        let rawPath = components.percentEncodedPath
        guard !rawPath.contains(".."),
              !rawPath.contains("%"),
              !rawPath.contains("\\") else {
            return nil
        }

        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        // Expect exact "/track/<id>" or "/episode/<id>" -> ["", kind, id]
        guard segments.count == 3, segments[0].isEmpty else {
            return nil
        }
        let kind = segments[1].lowercased()
        let identifier = String(segments[2])
        guard (kind == "track" || kind == "episode"),
              isValidSpotifyIdentifier(identifier) else {
            return nil
        }
        return "https://open.spotify.com/\(kind)/\(identifier)"
    }

    /// Builds the Spotify oEmbed endpoint URL (`https://open.spotify.com/oembed?url=...`)
    /// for a validated Spotify track/episode URI or web URL.
    public static func spotifyOEmbedURL(forTrackURI trackURI: String) -> URL? {
        guard let webURL = spotifyTrackWebURL(fromTrackURI: trackURI),
              let encodedWebURL = webURL.addingPercentEncoding(withAllowedCharacters: oEmbedQueryValueAllowedCharacters) else {
            return nil
        }
        return URL(string: "https://open.spotify.com/oembed?url=\(encodedWebURL)")
    }

    /// Resolves a Spotify track/episode URI to its cover thumbnail HTTP(S) URL via
    /// Spotify's public oEmbed endpoint with a strict 3.0-second timeout and 64 KiB cap.
    public static func resolveSpotifyOEmbedArtworkURL(
        trackURI: String,
        session: URLSession? = nil
    ) async -> String? {
        guard let endpointURL = spotifyOEmbedURL(forTrackURI: trackURI) else {
            return nil
        }

        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: oEmbedTimeoutSeconds
        )
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let activeSession = session ?? defaultOEmbedSession

        do {
            let (asyncBytes, response) = try await activeSession.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            if response.expectedContentLength > Int64(maxOEmbedResponseBytes) {
                return nil
            }

            let initialCapacity: Int
            if response.expectedContentLength > 0 {
                initialCapacity = min(Int(response.expectedContentLength), maxOEmbedResponseBytes)
            } else {
                initialCapacity = 2048
            }

            var buffer = Data()
            buffer.reserveCapacity(initialCapacity)

            for try await byte in asyncBytes {
                if Task.isCancelled {
                    return nil
                }
                if buffer.count >= maxOEmbedResponseBytes {
                    return nil
                }
                buffer.append(byte)
            }

            guard !buffer.isEmpty else { return nil }
            let payload = try JSONDecoder().decode(SpotifyOEmbedResponse.self, from: buffer)
            guard let rawThumbnail = payload.thumbnail_url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let thumbURL = URL(string: rawThumbnail),
                  let scheme = thumbURL.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = thumbURL.host,
                  !host.isEmpty else {
                return nil
            }
            return rawThumbnail
        } catch {
            return nil
        }
    }

    /// Resolves a Spotify track/episode URI via oEmbed and downloads/processes its cover image.
    public static func fetchAndProcessSpotifyURI(
        _ trackURI: String,
        session: URLSession? = nil
    ) async -> ProcessedArtwork? {
        guard let thumbnailURL = await resolveSpotifyOEmbedArtworkURL(
            trackURI: trackURI,
            session: session
        ) else {
            return nil
        }
        return await fetchAndProcess(urlString: thumbnailURL, session: session)
    }

    private static func isValidSpotifyIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maxSpotifyIDLength else {
            return false
        }
        return value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)      // 0-9
                || (v >= 0x41 && v <= 0x5A)      // A-Z
                || (v >= 0x61 && v <= 0x7A)      // a-z
        }
    }

    // MARK: - Bounded Image Decoding & JPEG Encoding

    private static func decodeBoundedImage(from source: CGImageSource) -> CGImage? {
        var pixelWidth = 0
        var pixelHeight = 0
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            if pixelWidth > maxAllowedSourceDimension || pixelHeight > maxAllowedSourceDimension {
                return nil
            }
        }

        let maxPixelSize: Int
        if pixelWidth > 0, pixelHeight > 0 {
            let minSide = min(pixelWidth, pixelHeight)
            let maxSide = max(pixelWidth, pixelHeight)
            if minSide > targetDimension {
                let neededForCrop = Int(ceil(Double(maxSide) * Double(targetDimension) / Double(minSide)))
                maxPixelSize = min(maxSide, min(max(neededForCrop, targetDimension), maxDecodeThumbnailDimension))
            } else {
                maxPixelSize = min(maxSide, maxDecodeThumbnailDimension)
            }
        } else {
            maxPixelSize = maxDecodeThumbnailDimension
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func encodeCompactJPEG(from image: CGImage) -> Data? {
        let qualities: [Double] = [jpegCompressionQuality, 0.58, 0.45, 0.32]
        var lastEncoded: Data?

        for quality in qualities {
            guard let data = encodeJPEG(from: image, quality: quality), !data.isEmpty else {
                continue
            }
            lastEncoded = data
            if data.count <= targetMaxJPEGBytes {
                return data
            }
        }
        return lastEncoded
    }

    private static func encodeJPEG(from image: CGImage, quality: Double) -> Data? {
        guard let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(
                mutableData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
              ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    // MARK: - Dominant Two-Color Palette Extraction

    private struct ColorBucket {
        var sumR: Double = 0
        var sumG: Double = 0
        var sumB: Double = 0
        var count: Int = 0
    }

    private struct ScoredColor {
        let rgb: [UInt8]
        let hue: Double        // 0...360
        let saturation: Double // 0...1
        let value: Double      // 0...1
        let score: Double
    }

    private static func extractDominantPalette(
        from image: CGImage,
        colorSpace: CGColorSpace
    ) -> ([UInt8], [UInt8]) {
        let dim = paletteSampleDimension
        let pixelCount = dim * dim
        var pixels = [UInt8](repeating: 0, count: pixelCount * 4)

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: dim,
                    height: dim,
                    bitsPerComponent: 8,
                    bytesPerRow: dim * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: dim, height: dim))
            return true
        }

        guard drawn else {
            return ([99, 102, 241], [56, 189, 248])
        }

        // Quantize pixels into 4-bit-per-channel RGB clusters (preserving exact centroids)
        var buckets: [Int: ColorBucket] = [:]
        buckets.reserveCapacity(64)

        for i in 0..<pixelCount {
            let offset = i * 4
            let r = pixels[offset]
            let g = pixels[offset + 1]
            let b = pixels[offset + 2]
            let key = (Int(r >> 4) << 8) | (Int(g >> 4) << 4) | Int(b >> 4)

            var bucket = buckets[key] ?? ColorBucket()
            bucket.sumR += Double(r)
            bucket.sumG += Double(g)
            bucket.sumB += Double(b)
            bucket.count += 1
            buckets[key] = bucket
        }

        var candidates: [ScoredColor] = []
        candidates.reserveCapacity(buckets.count)

        for bucket in buckets.values {
            guard bucket.count > 0 else { continue }
            let countD = Double(bucket.count)
            let avgR = bucket.sumR / countD
            let avgG = bucket.sumG / countD
            let avgB = bucket.sumB / countD

            let rUnit = avgR / 255.0
            let gUnit = avgG / 255.0
            let bUnit = avgB / 255.0
            let (h, s, v) = rgbToHSV(r: rUnit, g: gUnit, b: bUnit)
            let luminance = 0.2126 * rUnit + 0.7152 * gUnit + 0.0722 * bUnit

            // Sub-linear frequency so vivid accents beat huge dark/muddy backgrounds
            let freqWeight = sqrt(countD / Double(pixelCount))

            // Strongly favor vivid colors over muddy greys
            let satWeight = 0.12 + 0.88 * pow(s, 1.35)

            // Comfort luminance curve: avoid near-black (< 0.10) and washed-out near-white (> 0.92)
            let lumWeight: Double
            if luminance < 0.08 {
                lumWeight = 0.12
            } else if luminance < 0.22 {
                lumWeight = 0.12 + ((luminance - 0.08) / 0.14) * 0.88
            } else if luminance <= 0.80 {
                lumWeight = 1.0
            } else if luminance < 0.94 {
                lumWeight = 1.0 - ((luminance - 0.80) / 0.14) * 0.78
            } else {
                lumWeight = 0.22
            }

            let score = freqWeight * satWeight * lumWeight
            let rgb: [UInt8] = [
                clampByte(avgR.rounded()),
                clampByte(avgG.rounded()),
                clampByte(avgB.rounded())
            ]
            candidates.append(
                ScoredColor(
                    rgb: rgb,
                    hue: h,
                    saturation: s,
                    value: v,
                    score: score
                )
            )
        }

        candidates.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.saturation != rhs.saturation {
                return lhs.saturation > rhs.saturation
            }
            if lhs.rgb[0] != rhs.rgb[0] { return lhs.rgb[0] > rhs.rgb[0] }
            if lhs.rgb[1] != rhs.rgb[1] { return lhs.rgb[1] > rhs.rgb[1] }
            return lhs.rgb[2] > rhs.rgb[2]
        }

        guard let primary = candidates.first else {
            return ([99, 102, 241], [56, 189, 248])
        }

        // Pick highest-scoring distinct secondary color
        let secondaryCandidate = candidates.dropFirst().first { candidate in
            let dist = rgbDistance(primary.rgb, candidate.rgb)
            if dist >= 75.0 {
                return true
            }
            if primary.saturation >= 0.20 && candidate.saturation >= 0.20 {
                let hueDiff = circularHueDistance(primary.hue, candidate.hue)
                return hueDiff >= 38.0 && dist >= 48.0
            }
            return false
        }

        if let secondaryCandidate {
            return (primary.rgb, secondaryCandidate.rgb)
        }

        // Monochrome or single-color cover: synthesize a harmonious, visually distinct companion color
        let derivedSecondary = deriveHarmoniousSecondary(from: primary)
        return (primary.rgb, derivedSecondary)
    }

    private static func deriveHarmoniousSecondary(from primary: ScoredColor) -> [UInt8] {
        if primary.saturation >= 0.15 {
            // Shift hue by +45° and adjust value/saturation for depth
            let shiftedHue = (primary.hue + 45.0).truncatingRemainder(dividingBy: 360.0)
            let shiftedSat = min(max(primary.saturation * 0.88, 0.35), 0.95)
            let shiftedVal: Double = primary.value > 0.65
                ? max(primary.value - 0.20, 0.30)
                : min(primary.value + 0.22, 0.90)
            return hsvToRGB(h: shiftedHue, s: shiftedSat, v: shiftedVal)
        }

        // Monochrome cover: lift dark shades or deepen bright shades with a subtle cool studio tint
        let baseLum = (Double(primary.rgb[0]) + Double(primary.rgb[1]) + Double(primary.rgb[2])) / (3.0 * 255.0)
        if baseLum < 0.45 {
            return hsvToRGB(h: 222.0, s: 0.34, v: min(baseLum + 0.38, 0.82))
        } else {
            return hsvToRGB(h: 230.0, s: 0.32, v: max(baseLum - 0.32, 0.22))
        }
    }

    private static func rgbDistance(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let dr = Double(a[0]) - Double(b[0])
        let dg = Double(a[1]) - Double(b[1])
        let db = Double(a[2]) - Double(b[2])
        return sqrt(dr * dr + dg * dg + db * db)
    }

    private static func circularHueDistance(_ h1: Double, _ h2: Double) -> Double {
        let diff = abs(h1 - h2).truncatingRemainder(dividingBy: 360.0)
        return min(diff, 360.0 - diff)
    }

    private static func rgbToHSV(r: Double, g: Double, b: Double) -> (h: Double, s: Double, v: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC

        let v = maxC
        let s = maxC > 1e-6 ? (delta / maxC) : 0.0

        var h = 0.0
        if delta > 1e-6 {
            if maxC == r {
                h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == g {
                h = 60.0 * (((b - r) / delta) + 2.0)
            } else {
                h = 60.0 * (((r - g) / delta) + 4.0)
            }
            if h < 0 {
                h += 360.0
            }
        }
        return (h, s, v)
    }

    private static func hsvToRGB(h: Double, s: Double, v: Double) -> [UInt8] {
        let c = v * s
        let normalizedH = ((h.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let x = c * (1.0 - abs((normalizedH / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = v - c

        let (r1, g1, b1): (Double, Double, Double)
        switch normalizedH {
        case 0..<60: (r1, g1, b1) = (c, x, 0)
        case 60..<120: (r1, g1, b1) = (x, c, 0)
        case 120..<180: (r1, g1, b1) = (0, c, x)
        case 180..<240: (r1, g1, b1) = (0, x, c)
        case 240..<300: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }

        return [
            clampByte(((r1 + m) * 255.0).rounded()),
            clampByte(((g1 + m) * 255.0).rounded()),
            clampByte(((b1 + m) * 255.0).rounded())
        ]
    }

    @inline(__always)
    private static func clampByte(_ value: Double) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8(min(max(value, 0.0), 255.0))
    }
}
