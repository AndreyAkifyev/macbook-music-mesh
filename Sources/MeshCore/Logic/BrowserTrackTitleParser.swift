import Foundation

// MARK: - ParsedBrowserTrack

/// Track metadata parsed from a web browser tab title and URL.
public struct ParsedBrowserTrack: Equatable, Sendable {
    public let title: String
    public let artist: String?
    public let sourceApp: String

    public init(title: String, artist: String?, sourceApp: String) {
        self.title = title
        self.artist = artist
        self.sourceApp = sourceApp
    }
}

// MARK: - BrowserTrackTitleParser

/// Pure-Swift parser that extracts song title, artist, and streaming service name
/// from web browser tab titles and URLs (Яндекс Музыка, YouTube Music, YouTube,
/// Spotify Web, SoundCloud, VK Музыка, Apple Music, Deezer, TIDAL, Bandcamp).
public enum BrowserTrackTitleParser {
    /// Maximum length in characters for parsed `title`, `artist`, and `sourceApp` fields.
    public static let maxFieldLength: Int = 200
    private static let maxRawInputLength: Int = 4096

    // MARK: - Service Classification

    private enum MusicService {
        case yandexMusic
        case youtubeMusic
        case youtube
        case spotify
        case soundCloud
        case vkMusic
        case appleMusic
        case deezer
        case tidal
        case bandcamp

        var displayName: String {
            switch self {
            case .yandexMusic: return "Яндекс Музыка"
            case .youtubeMusic: return "YouTube Music"
            case .youtube: return "YouTube"
            case .spotify: return "Spotify"
            case .soundCloud: return "SoundCloud"
            case .vkMusic: return "VK Музыка"
            case .appleMusic: return "Apple Music"
            case .deezer: return "Deezer"
            case .tidal: return "TIDAL"
            case .bandcamp: return "Bandcamp"
            }
        }
    }

    // MARK: - Public URL Classification API

    /// Returns `true` when `urlString` points to a recognized music streaming or video playback page.
    public static func isMusicURL(_ urlString: String) -> Bool {
        musicURLPriority(urlString) > 0
    }

    /// Returns the streaming service display name (e.g. `"Яндекс Музыка"`, `"YouTube Music"`,
    /// `"Spotify"`) for a recognized music URL, or `nil` for non-music or empty URLs.
    public static func sourceAppName(forURL urlString: String?) -> String? {
        guard let urlString, let service = detectServiceFromURL(urlString) else {
            return nil
        }
        return service.displayName
    }

    /// Returns a tab-selection priority score for `urlString`.
    ///
    /// Dedicated music streaming services score `100` (Bandcamp `90`),
    /// YouTube watch pages score `50`, and non-music URLs score `0`.
    public static func musicURLPriority(_ urlString: String) -> Int {
        guard let service = detectServiceFromURL(urlString) else {
            return 0
        }
        switch service {
        case .yandexMusic,
             .youtubeMusic,
             .spotify,
             .soundCloud,
             .vkMusic,
             .appleMusic,
             .deezer,
             .tidal:
            return 100
        case .bandcamp:
            return 90
        case .youtube:
            return 50
        }
    }

    // MARK: - Public Title Parsing API

    /// Parses a browser tab title and optional URL into a `ParsedBrowserTrack`.
    ///
    /// Returns `nil` for idle/catalog pages (e.g. `"Яндекс Музыка"`, `"Моя волна"`,
    /// `"Spotify – Web Player"`) and for non-music browser tabs (e.g. GitHub, Gmail).
    public static func parse(
        tabTitle: String,
        urlString: String?,
        fallbackAppName: String
    ) -> ParsedBrowserTrack? {
        let sanitizedRaw = sanitizeControlAndWhitespace(tabTitle, maxLength: maxRawInputLength)
        let cleaned = cleanLeadingDecorations(sanitizedRaw)
        guard !cleaned.isEmpty else { return nil }

        let trimmedURL = urlString?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExplicitURL = !(trimmedURL ?? "").isEmpty
        let urlService = trimmedURL.flatMap { detectServiceFromURL($0) }

        let service: MusicService
        if let urlService {
            service = urlService
        } else if let vkGeneral = trimmedURL, isVKHost(vkGeneral) {
            // Allow vk.com pages whose title explicitly carries VK music formatting
            service = .vkMusic
        } else if !hasExplicitURL, let titleService = detectServiceFromTitle(cleaned) {
            service = titleService
        } else if let titleService = detectStrongTitleSuffixService(cleaned) {
            // Even when a browser tab URL is unusual/redirected, explicit service suffixes match
            service = titleService
        } else {
            return nil
        }

        let safeFallback = sanitizeControlAndWhitespace(fallbackAppName, maxLength: maxFieldLength)
        let resolvedSource = service.displayName.isEmpty ? safeFallback : service.displayName

        let parsed: ParsedBrowserTrack?
        switch service {
        case .yandexMusic:
            parsed = parseYandexMusic(cleaned, sourceApp: resolvedSource)
        case .youtubeMusic:
            parsed = parseYouTubeMusic(cleaned, sourceApp: resolvedSource)
        case .youtube:
            parsed = parseYouTube(cleaned, sourceApp: resolvedSource)
        case .spotify:
            parsed = parseSpotify(cleaned, sourceApp: resolvedSource)
        case .soundCloud:
            parsed = parseSoundCloud(cleaned, sourceApp: resolvedSource)
        case .vkMusic:
            let isExplicitVKMusicPath = trimmedURL.map { isVKMusicURL($0) } ?? false
            parsed = parseVKMusic(cleaned, allowSinglePart: isExplicitVKMusicPath, sourceApp: resolvedSource)
        case .appleMusic:
            parsed = parseGenericMusicSite(
                cleaned,
                suffixes: [" — Apple Music", " – Apple Music", " - Apple Music", " | Apple Music", " on Apple Music"],
                idleTitles: ["apple music", "home", "browse", "radio", "library", "search", "главная", "обзор", "радио", "медиатека"],
                artistFirst: false,
                sourceApp: resolvedSource
            )
        case .deezer:
            parsed = parseGenericMusicSite(
                cleaned,
                suffixes: [" — Deezer", " – Deezer", " - Deezer", " | Deezer"],
                idleTitles: ["deezer", "home", "explore", "favorites", "search"],
                artistFirst: false,
                sourceApp: resolvedSource
            )
        case .tidal:
            parsed = parseGenericMusicSite(
                cleaned,
                suffixes: [" — TIDAL", " – TIDAL", " - TIDAL", " | TIDAL", " on TIDAL"],
                idleTitles: ["tidal", "home", "explore", "my collection", "search"],
                artistFirst: false,
                sourceApp: resolvedSource
            )
        case .bandcamp:
            parsed = parseGenericMusicSite(
                cleaned,
                suffixes: [" | Bandcamp", " — Bandcamp", " - Bandcamp"],
                idleTitles: ["bandcamp", "discover", "feed", "collection"],
                artistFirst: false,
                sourceApp: resolvedSource
            )
        }

        guard let parsed else { return nil }
        return finalizeParsedTrack(parsed)
    }

    // MARK: - URL Detection Helpers

    private static func normalizedURLComponents(_ urlString: String) -> (host: String, path: String)? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "https://\(trimmed)"
        }

        guard let url = URL(string: candidate),
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }

        var host = rawHost
        if host.hasPrefix("www.") {
            host = String(host.dropFirst(4))
        }
        let path = url.path.lowercased()
        return (host, path)
    }

    private static func detectServiceFromURL(_ urlString: String) -> MusicService? {
        guard let (host, path) = normalizedURLComponents(urlString) else {
            return nil
        }

        if host.hasPrefix("music.yandex.") && host.count > "music.yandex.".count {
            return .yandexMusic
        }
        if host == "music.youtube.com" {
            return .youtubeMusic
        }
        if host == "open.spotify.com" {
            return .spotify
        }
        if host == "soundcloud.com" || host.hasSuffix(".soundcloud.com") {
            return .soundCloud
        }
        if (host == "vk.com" || host == "m.vk.com") &&
            (path == "/audios" || path.hasPrefix("/audios") || path == "/music" || path.hasPrefix("/music")) {
            return .vkMusic
        }
        if host == "music.apple.com" {
            return .appleMusic
        }
        if host == "tidal.com" || host.hasSuffix(".tidal.com") {
            return .tidal
        }
        if host == "deezer.com" || host.hasSuffix(".deezer.com") {
            return .deezer
        }
        if host == "bandcamp.com" || host.hasSuffix(".bandcamp.com") {
            return .bandcamp
        }
        if (host == "youtube.com" || host == "m.youtube.com") &&
            (path == "/watch" || path.hasPrefix("/watch/")) {
            return .youtube
        }
        return nil
    }

    private static func isVKHost(_ urlString: String) -> Bool {
        guard let (host, _) = normalizedURLComponents(urlString) else { return false }
        return host == "vk.com" || host == "m.vk.com"
    }

    private static func isVKMusicURL(_ urlString: String) -> Bool {
        detectServiceFromURL(urlString) == .vkMusic
    }

    private static func detectServiceFromTitle(_ cleaned: String) -> MusicService? {
        if let strong = detectStrongTitleSuffixService(cleaned) {
            return strong
        }
        let lowered = cleaned.lowercased()
        if lowered.contains("яндекс музык") || lowered.contains("яндекс.музык") || lowered.contains("yandex music") {
            return .yandexMusic
        }
        if lowered == "youtube music" {
            return .youtubeMusic
        }
        if lowered == "youtube" {
            return .youtube
        }
        if lowered.hasPrefix("spotify – web player")
            || lowered.hasPrefix("spotify — web player")
            || lowered.hasPrefix("spotify - web player") {
            return .spotify
        }
        return nil
    }

    private static func detectStrongTitleSuffixService(_ cleaned: String) -> MusicService? {
        let lowered = cleaned.lowercased()

        let yandexSuffixes = [
            ". слушать онлайн на яндекс музыке",
            " — слушать онлайн на яндекс музыке",
            ". слушать онлайн на яндекс.музыке",
            " — слушать онлайн на яндекс.музыке",
            " — яндекс музыка",
            " – яндекс музыка",
            " - яндекс музыка",
            " | яндекс музыка",
            " — яндекс.музыка",
            " – яндекс.музыка",
            " - яндекс.музыка",
            " | яндекс.музыка",
            " — yandex music",
            " – yandex music",
            " - yandex music",
            " | yandex music"
        ]
        if yandexSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return .yandexMusic
        }

        let ytMusicSuffixes = [
            " - youtube music",
            " — youtube music",
            " – youtube music",
            " | youtube music"
        ]
        if ytMusicSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return .youtubeMusic
        }

        let ytSuffixes = [
            " - youtube",
            " — youtube",
            " – youtube"
        ]
        if ytSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return .youtube
        }

        let scSuffixes = [
            " | listen online for free on soundcloud",
            " | free listening on soundcloud",
            " on soundcloud",
            " - soundcloud",
            " — soundcloud",
            " | soundcloud"
        ]
        if scSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return .soundCloud
        }

        let vkSuffixes = [
            " | вконтакте",
            " | vk",
            " — вконтакте",
            " - вконтакте"
        ]
        if vkSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return .vkMusic
        }

        return nil
    }

    // MARK: - Service-Specific Parsers

    private static func parseYandexMusic(_ cleaned: String, sourceApp: String) -> ParsedBrowserTrack? {
        let suffixes = [
            ". Слушать онлайн на Яндекс Музыке",
            " — Слушать онлайн на Яндекс Музыке",
            ". Слушать онлайн на Яндекс.Музыке",
            " — Слушать онлайн на Яндекс.Музыке",
            " — Яндекс Музыка",
            " – Яндекс Музыка",
            " - Яндекс Музыка",
            " | Яндекс Музыка",
            " — Яндекс.Музыка",
            " – Яндекс.Музыка",
            " - Яндекс.Музыка",
            " | Яндекс.Музыка",
            " — Yandex Music",
            " – Yandex Music",
            " - Yandex Music",
            " | Yandex Music"
        ]

        let stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }

        let lowered = stripped.lowercased()
        let brandTitles: Set<String> = [
            "яндекс музыка",
            "яндекс.музыка",
            "yandex music"
        ]
        let idleTitles: Set<String> = [
            "яндекс музыка",
            "яндекс.музыка",
            "yandex music",
            "моя волна",
            "главная",
            "коллекция",
            "поиск",
            "подкасты и книги",
            "подкасты",
            "книги",
            "детям",
            "потоки",
            "чарт",
            "треки",
            "альбомы",
            "исполнители",
            "плейлисты",
            "мне нравится"
        ]

        if idleTitles.contains(lowered)
            || lowered.contains("собираем музыку")
            || lowered.contains("слушайте бесплатно")
            || lowered.contains("слушать бесплатно")
            || lowered.contains("слушать онлайн на яндекс")
            || lowered.hasPrefix("яндекс музыка —")
            || lowered.hasPrefix("яндекс музыка –")
            || lowered.hasPrefix("яндекс музыка -")
            || lowered.hasPrefix("яндекс.музыка —")
            || lowered.hasPrefix("яндекс.музыка –")
            || lowered.hasPrefix("яндекс.музыка -")
            || lowered.hasPrefix("yandex music —")
            || lowered.hasPrefix("yandex music –")
            || lowered.hasPrefix("yandex music -") {
            return nil
        }

        if let (lhs, rhs) = splitFirstDash(stripped) {
            let lhsLower = lhs.lowercased()
            let rhsLower = rhs.lowercased()
            if brandTitles.contains(lhsLower)
                || brandTitles.contains(rhsLower)
                || (idleTitles.contains(lhsLower) && idleTitles.contains(rhsLower)) {
                return nil
            }
            return ParsedBrowserTrack(title: lhs, artist: rhs, sourceApp: sourceApp)
        }

        return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
    }

    private static func parseYouTubeMusic(_ cleaned: String, sourceApp: String) -> ParsedBrowserTrack? {
        let suffixes = [
            " - YouTube Music",
            " — YouTube Music",
            " – YouTube Music",
            " | YouTube Music"
        ]
        let stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }

        let idleTitles: Set<String> = [
            "youtube music",
            "home",
            "explore",
            "library",
            "search",
            "главная",
            "навигатор",
            "библиотека",
            "поиск"
        ]
        if idleTitles.contains(stripped.lowercased()) {
            return nil
        }

        if let (lhs, rhs) = splitFirstDash(stripped) {
            return ParsedBrowserTrack(title: lhs, artist: rhs, sourceApp: sourceApp)
        }
        return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
    }

    private static func parseYouTube(_ cleaned: String, sourceApp: String) -> ParsedBrowserTrack? {
        let suffixes = [
            " - YouTube",
            " — YouTube",
            " – YouTube"
        ]
        let stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }

        let idleTitles: Set<String> = [
            "youtube",
            "home",
            "subscriptions",
            "shorts",
            "library",
            "history",
            "главная",
            "подписки"
        ]
        if idleTitles.contains(stripped.lowercased()) {
            return nil
        }

        if let (artist, title) = splitFirstDash(stripped) {
            return ParsedBrowserTrack(title: title, artist: artist, sourceApp: sourceApp)
        }
        return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
    }

    private static func parseSpotify(_ cleaned: String, sourceApp: String) -> ParsedBrowserTrack? {
        let suffixes = [
            " - Spotify",
            " — Spotify",
            " – Spotify",
            " | Spotify"
        ]
        let stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }

        let lowered = stripped.lowercased()
        let idleTitles: Set<String> = [
            "spotify",
            "spotify – web player",
            "spotify - web player",
            "spotify — web player",
            "web player: music for everyone",
            "spotify – search",
            "spotify – home",
            "spotify – your library",
            "search",
            "home",
            "your library",
            "главная",
            "поиск",
            "моя медиатека"
        ]
        if idleTitles.contains(lowered)
            || lowered.hasPrefix("spotify – web player")
            || lowered.hasPrefix("spotify - web player")
            || lowered.hasPrefix("spotify — web player") {
            return nil
        }

        // Spotify Web uses "Track • Artist" (U+2022) or "Track · Artist" (U+00B7)
        for separator in [" • ", " · "] {
            if let (lhs, rhs) = splitFirst(stripped, separator: separator) {
                return ParsedBrowserTrack(title: lhs, artist: rhs, sourceApp: sourceApp)
            }
        }
        if let (lhs, rhs) = splitFirstDash(stripped) {
            return ParsedBrowserTrack(title: lhs, artist: rhs, sourceApp: sourceApp)
        }
        return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
    }

    private static func parseSoundCloud(_ cleaned: String, sourceApp: String) -> ParsedBrowserTrack? {
        let suffixes = [
            " | Listen online for free on SoundCloud",
            " | Free Listening on SoundCloud",
            " on SoundCloud",
            " - SoundCloud",
            " — SoundCloud",
            " | SoundCloud"
        ]
        var stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }

        let lowered = stripped.lowercased()
        let idleTitles: Set<String> = [
            "soundcloud",
            "discover",
            "stream",
            "library",
            "feed",
            "search",
            "home",
            "discover the top streamed music and songs online on soundcloud"
        ]
        if idleTitles.contains(lowered) {
            return nil
        }

        // Strip leading "Stream " often prepended on SoundCloud track pages
        if stripped.lowercased().hasPrefix("stream "), stripped.count > 7 {
            let candidate = String(stripped.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                stripped = candidate
            }
        }

        // Prefer splitting on last " by " so titles like "Stand by Me by Ben E. King" parse cleanly
        if let (title, artist) = splitLastCaseInsensitive(stripped, separator: " by ") {
            return ParsedBrowserTrack(title: title, artist: artist, sourceApp: sourceApp)
        }
        if let (artist, title) = splitFirstDash(stripped) {
            return ParsedBrowserTrack(title: title, artist: artist, sourceApp: sourceApp)
        }
        return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
    }

    private static func parseVKMusic(
        _ cleaned: String,
        allowSinglePart: Bool,
        sourceApp: String
    ) -> ParsedBrowserTrack? {
        let suffixes = [
            " | ВКонтакте",
            " | VK",
            " — ВКонтакте",
            " - ВКонтакте",
            " — VK",
            " - VK"
        ]
        let stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }

        let idleTitles: Set<String> = [
            "вконтакте",
            "vk",
            "музыка",
            "музыка вконтакте",
            "vk музыка",
            "аудиозаписи",
            "мои аудиозаписи",
            "новости",
            "мессенджер",
            "сообщения",
            "друзья",
            "сообщества"
        ]
        if idleTitles.contains(stripped.lowercased()) {
            return nil
        }

        if let (artist, title) = splitFirstDash(stripped) {
            return ParsedBrowserTrack(title: title, artist: artist, sourceApp: sourceApp)
        }
        if allowSinglePart {
            return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
        }
        return nil
    }

    private static func parseGenericMusicSite(
        _ cleaned: String,
        suffixes: [String],
        idleTitles: Set<String>,
        artistFirst: Bool,
        sourceApp: String
    ) -> ParsedBrowserTrack? {
        let stripped = stripTrailingSuffixes(cleaned, suffixes: suffixes)
        guard !stripped.isEmpty else { return nil }
        if idleTitles.contains(stripped.lowercased()) {
            return nil
        }
        if let (lhs, rhs) = splitFirstDash(stripped) {
            return artistFirst
                ? ParsedBrowserTrack(title: rhs, artist: lhs, sourceApp: sourceApp)
                : ParsedBrowserTrack(title: lhs, artist: rhs, sourceApp: sourceApp)
        }
        return ParsedBrowserTrack(title: stripped, artist: nil, sourceApp: sourceApp)
    }

    // MARK: - String Cleaning & Splitting Helpers

    private static let leadingPlaybackGlyphs: Set<Unicode.Scalar> = [
        "\u{25B6}", // ▶
        "\u{25BA}", // ►
        "\u{25B7}", // ▷
        "\u{25B8}", // ▸
        "\u{23F8}", // ⏸
        "\u{1F50A}", // 🔊
        "\u{1F509}", // 🔉
        "\u{1F508}", // 🔈
        "\u{1F3B5}", // 🎵
        "\u{1F3B6}", // 🎶
        "\u{266A}", // ♪
        "\u{266B}", // ♫
        "\u{2022}", // •
        "\u{00B7}", // ·
        "\u{FE0E}", // text variation selector
        "\u{FE0F}", // emoji variation selector
        "\u{200E}", // LTR mark
        "\u{200F}", // RTL mark
        "\u{FEFF}"  // BOM / zero-width no-break space
    ]

    private static func cleanLeadingDecorations(_ raw: String) -> String {
        var current = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        var changed = true
        while changed && !current.isEmpty {
            changed = false

            // 1. Strip leading whitespace and playback/audio indicator glyphs
            var scalars = current.unicodeScalars[...]
            while let first = scalars.first {
                if CharacterSet.whitespacesAndNewlines.contains(first) || leadingPlaybackGlyphs.contains(first) {
                    scalars = scalars.dropFirst()
                    changed = true
                } else {
                    break
                }
            }
            if changed {
                current = String(scalars)
            }

            // 2. Strip leading notification counter badges such as "(1) " or "[23] "
            if let afterBadge = stripLeadingNumericBadge(current) {
                current = afterBadge
                changed = true
            }
        }

        return current.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripLeadingNumericBadge(_ input: String) -> String? {
        guard let first = input.first, first == "(" || first == "[" else {
            return nil
        }
        let closing: Character = (first == "(") ? ")" : "]"
        var idx = input.index(after: input.startIndex)
        var digitCount = 0
        while idx < input.endIndex {
            let ch = input[idx]
            if ch.isASCII && ch.isNumber {
                digitCount += 1
                idx = input.index(after: idx)
            } else if ch == closing, digitCount > 0 {
                let afterClose = input.index(after: idx)
                return String(input[afterClose...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                return nil
            }
        }
        return nil
    }

    private static func stripTrailingSuffixes(_ input: String, suffixes: [String]) -> String {
        var current = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed && !current.isEmpty {
            changed = false
            for suffix in suffixes {
                if current.count >= suffix.count,
                   let range = current.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) {
                    current = String(current[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        return current
    }

    private static func splitFirstDash(_ input: String) -> (String, String)? {
        // Prefer higher-precedence typographic dashes (" — ", then " – ") over ASCII " - "
        // so tracks like "Bohemian Rhapsody - Remastered 2011 — Queen" split cleanly on " — ".
        let separators = [" — ", " – ", " - "]
        for sep in separators {
            if let range = input.range(of: sep) {
                let lhs = String(input[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rhs = String(input[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !lhs.isEmpty && !rhs.isEmpty {
                    return (lhs, rhs)
                }
            }
        }
        return nil
    }

    private static func finalizeParsedTrack(_ track: ParsedBrowserTrack) -> ParsedBrowserTrack? {
        let safeTitle = clampField(track.title)
        guard !safeTitle.isEmpty else { return nil }
        let safeArtist = track.artist.flatMap { raw -> String? in
            let clamped = clampField(raw)
            return clamped.isEmpty ? nil : clamped
        }
        let safeSource = clampField(track.sourceApp)
        return ParsedBrowserTrack(
            title: safeTitle,
            artist: safeArtist,
            sourceApp: safeSource
        )
    }

    private static func clampField(_ value: String) -> String {
        let cleaned = sanitizeControlAndWhitespace(value, maxLength: maxFieldLength)
        return cleaned
    }

    /// Strips ASCII/C1 control characters and Unicode bidi override controls, converts
    /// newlines/tabs/NBSP into ordinary spaces, collapses runs of whitespace, and caps length.
    private static func sanitizeControlAndWhitespace(_ raw: String, maxLength: Int) -> String {
        guard !raw.isEmpty, maxLength > 0 else { return "" }

        let maxScalars = maxLength * 4
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength * 2))
        var lastWasSpace = true

        for scalar in raw.unicodeScalars {
            if scalars.count >= maxScalars {
                break
            }
            let v = scalar.value
            // Convert CR, LF, TAB, NBSP, and general whitespace into a single ASCII space
            if v == 0x0009 || v == 0x000A || v == 0x000D || v == 0x00A0
                || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            // Strip C0/DEL/C1 control characters and Unicode bidi override/isolate controls
            if v < 0x0020 || (v >= 0x007F && v <= 0x009F)
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            scalars.append(scalar)
            lastWasSpace = false
        }

        if lastWasSpace && !scalars.isEmpty {
            scalars.removeLast()
        }

        let cleaned = String(String.UnicodeScalarView(scalars))
        if cleaned.count <= maxLength {
            return cleaned
        }
        return String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitFirst(_ input: String, separator: String) -> (String, String)? {
        guard let range = input.range(of: separator) else { return nil }
        let lhs = String(input[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = String(input[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return nil }
        return (lhs, rhs)
    }

    private static func splitLastCaseInsensitive(_ input: String, separator: String) -> (String, String)? {
        guard let range = input.range(of: separator, options: [.caseInsensitive, .backwards]) else {
            return nil
        }
        let lhs = String(input[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = String(input[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return nil }
        return (lhs, rhs)
    }
}
