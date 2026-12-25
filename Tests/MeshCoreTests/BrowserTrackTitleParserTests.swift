import Foundation
import Testing
@testable import MeshCore

@Suite("BrowserTrackTitleParser")
struct BrowserTrackTitleParserTests {

    // MARK: - Yandex Music

    @Test("Parses Yandex Music RU/EN tab titles with glyphs, badges, and suffixes")
    func yandexMusicParsing() {
        let yandexURL = "https://music.yandex.ru/album/12345/track/67890"

        let direct = BrowserTrackTitleParser.parse(
            tabTitle: "Instant Crush — Daft Punk",
            urlString: yandexURL,
            fallbackAppName: "Google Chrome"
        )
        #expect(direct == ParsedBrowserTrack(
            title: "Instant Crush",
            artist: "Daft Punk",
            sourceApp: "Яндекс Музыка"
        ))

        let withRuSuffix = BrowserTrackTitleParser.parse(
            tabTitle: "Группа крови — Кино — Яндекс Музыка",
            urlString: nil,
            fallbackAppName: "Яндекс Браузер"
        )
        #expect(withRuSuffix == ParsedBrowserTrack(
            title: "Группа крови",
            artist: "Кино",
            sourceApp: "Яндекс Музыка"
        ))

        let withListenOnline = BrowserTrackTitleParser.parse(
            tabTitle: "Midnight City — M83. Слушать онлайн на Яндекс Музыке",
            urlString: yandexURL,
            fallbackAppName: "Safari"
        )
        #expect(withListenOnline == ParsedBrowserTrack(
            title: "Midnight City",
            artist: "M83",
            sourceApp: "Яндекс Музыка"
        ))

        let withPlayGlyph = BrowserTrackTitleParser.parse(
            tabTitle: "▶ Track — Artist — Яндекс Музыка",
            urlString: yandexURL,
            fallbackAppName: "Google Chrome"
        )
        #expect(withPlayGlyph == ParsedBrowserTrack(
            title: "Track",
            artist: "Artist",
            sourceApp: "Яндекс Музыка"
        ))

        let withNotificationBadge = BrowserTrackTitleParser.parse(
            tabTitle: "(2) Track — Artist",
            urlString: "https://music.yandex.com/home",
            fallbackAppName: "Arc"
        )
        #expect(withNotificationBadge == ParsedBrowserTrack(
            title: "Track",
            artist: "Artist",
            sourceApp: "Яндекс Музыка"
        ))

        let withCombinedDecorations = BrowserTrackTitleParser.parse(
            tabTitle: "[12] 🔊 ♪ Starlight — Muse — Yandex Music",
            urlString: nil,
            fallbackAppName: "Google Chrome"
        )
        #expect(withCombinedDecorations == ParsedBrowserTrack(
            title: "Starlight",
            artist: "Muse",
            sourceApp: "Яндекс Музыка"
        ))

        let singlePart = BrowserTrackTitleParser.parse(
            tabTitle: "Interlude — Яндекс Музыка",
            urlString: yandexURL,
            fallbackAppName: "Google Chrome"
        )
        #expect(singlePart == ParsedBrowserTrack(
            title: "Interlude",
            artist: nil,
            sourceApp: "Яндекс Музыка"
        ))
    }

    @Test("Ignores idle and generic Yandex Music pages")
    func yandexMusicIdlePagesReturnNil() {
        let yandexURL = "https://music.yandex.ru/home"
        let idleTitles = [
            "Яндекс Музыка",
            "Yandex Music",
            "Моя волна",
            "Моя волна — Яндекс Музыка",
            "Главная — Яндекс Музыка",
            "Коллекция — Яндекс Музыка",
            "Поиск — Яндекс Музыка",
            "Подкасты и книги — Яндекс Музыка",
            "Яндекс Музыка — собираем музыку и подкасты",
            "   ▶ (1) Яндекс Музыка   "
        ]

        for title in idleTitles {
            let parsed = BrowserTrackTitleParser.parse(
                tabTitle: title,
                urlString: yandexURL,
                fallbackAppName: "Google Chrome"
            )
            #expect(parsed == nil, "Expected nil for idle Yandex Music title: \(title)")
        }
    }

    // MARK: - YouTube Music & YouTube

    @Test("Parses YouTube Music titles and ignores idle page")
    func youtubeMusicParsing() {
        let url = "https://music.youtube.com/watch?v=abc123"

        let track = BrowserTrackTitleParser.parse(
            tabTitle: "Blinding Lights - The Weeknd - YouTube Music",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(track == ParsedBrowserTrack(
            title: "Blinding Lights",
            artist: "The Weeknd",
            sourceApp: "YouTube Music"
        ))

        let emDash = BrowserTrackTitleParser.parse(
            tabTitle: "► Resonance — HOME — YouTube Music",
            urlString: nil,
            fallbackAppName: "Safari"
        )
        #expect(emDash == ParsedBrowserTrack(
            title: "Resonance",
            artist: "HOME",
            sourceApp: "YouTube Music"
        ))

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "YouTube Music",
            urlString: "https://music.youtube.com/",
            fallbackAppName: "Google Chrome"
        ) == nil)
    }

    @Test("Parses YouTube watch titles with Artist - Track convention")
    func youtubeWatchParsing() {
        let url = "https://www.youtube.com/watch?v=a5uQMwRMHcs"

        let parsed = BrowserTrackTitleParser.parse(
            tabTitle: "Daft Punk - Instant Crush - YouTube",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(parsed == ParsedBrowserTrack(
            title: "Instant Crush",
            artist: "Daft Punk",
            sourceApp: "YouTube"
        ))

        let withBadge = BrowserTrackTitleParser.parse(
            tabTitle: "(1) Radiohead — Creep - YouTube",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(withBadge == ParsedBrowserTrack(
            title: "Creep",
            artist: "Radiohead",
            sourceApp: "YouTube"
        ))

        let singleTitle = BrowserTrackTitleParser.parse(
            tabTitle: "Lofi Hip Hop Radio - YouTube",
            urlString: url,
            fallbackAppName: "Safari"
        )
        #expect(singleTitle == ParsedBrowserTrack(
            title: "Lofi Hip Hop Radio",
            artist: nil,
            sourceApp: "YouTube"
        ))

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "YouTube",
            urlString: "https://www.youtube.com/",
            fallbackAppName: "Google Chrome"
        ) == nil)
    }

    // MARK: - Spotify Web, SoundCloud, VK Music

    @Test("Parses Spotify Web bullet and dash formats and ignores idle web player")
    func spotifyWebParsing() {
        let url = "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT"

        let bullet = BrowserTrackTitleParser.parse(
            tabTitle: "Veridis Quo • Daft Punk",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(bullet == ParsedBrowserTrack(
            title: "Veridis Quo",
            artist: "Daft Punk",
            sourceApp: "Spotify"
        ))

        let dash = BrowserTrackTitleParser.parse(
            tabTitle: "▶ Get Lucky - Daft Punk",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(dash == ParsedBrowserTrack(
            title: "Get Lucky",
            artist: "Daft Punk",
            sourceApp: "Spotify"
        ))

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "Spotify – Web Player: Music for everyone",
            urlString: "https://open.spotify.com/",
            fallbackAppName: "Google Chrome"
        ) == nil)
        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "Spotify",
            urlString: "https://open.spotify.com/",
            fallbackAppName: "Google Chrome"
        ) == nil)
    }

    @Test("Parses SoundCloud titles including 'by' in track name")
    func soundCloudParsing() {
        let url = "https://soundcloud.com/artist/track"

        let standard = BrowserTrackTitleParser.parse(
            tabTitle: "Strobe by deadmau5 | Listen online for free on SoundCloud",
            urlString: url,
            fallbackAppName: "Safari"
        )
        #expect(standard == ParsedBrowserTrack(
            title: "Strobe",
            artist: "deadmau5",
            sourceApp: "SoundCloud"
        ))

        let withStreamAndByInTitle = BrowserTrackTitleParser.parse(
            tabTitle: "Stream Stand by Me by Ben E. King | Listen online for free on SoundCloud",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(withStreamAndByInTitle == ParsedBrowserTrack(
            title: "Stand by Me",
            artist: "Ben E. King",
            sourceApp: "SoundCloud"
        ))

        let simple = BrowserTrackTitleParser.parse(
            tabTitle: "Ambient Mix on SoundCloud",
            urlString: url,
            fallbackAppName: "Google Chrome"
        )
        #expect(simple == ParsedBrowserTrack(
            title: "Ambient Mix",
            artist: nil,
            sourceApp: "SoundCloud"
        ))
    }

    @Test("Parses VK Music titles and ignores generic VK pages")
    func vkMusicParsing() {
        let parsedRU = BrowserTrackTitleParser.parse(
            tabTitle: "Кино — Перемен | ВКонтакте",
            urlString: "https://vk.com/audios12345",
            fallbackAppName: "Яндекс Браузер"
        )
        #expect(parsedRU == ParsedBrowserTrack(
            title: "Перемен",
            artist: "Кино",
            sourceApp: "VK Музыка"
        ))

        let parsedEN = BrowserTrackTitleParser.parse(
            tabTitle: "Zemfira - Iskala | VK",
            urlString: "https://vk.com/music",
            fallbackAppName: "Google Chrome"
        )
        #expect(parsedEN == ParsedBrowserTrack(
            title: "Iskala",
            artist: "Zemfira",
            sourceApp: "VK Музыка"
        ))

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "Музыка | ВКонтакте",
            urlString: "https://vk.com/music",
            fallbackAppName: "Google Chrome"
        ) == nil)
        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "ВКонтакте",
            urlString: "https://vk.com/feed",
            fallbackAppName: "Google Chrome"
        ) == nil)
    }

    // MARK: - Non-Music Tabs & URL Priority

    @Test("Returns nil for non-music tabs and empty inputs")
    func nonMusicTabsReturnNil() {
        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "GitHub — Pull Request #14",
            urlString: "https://github.com/meshaudio/app/pull/14",
            fallbackAppName: "Google Chrome"
        ) == nil)

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "Google",
            urlString: "https://www.google.com/",
            fallbackAppName: "Safari"
        ) == nil)

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "(3) Inbox - user@example.com - Gmail",
            urlString: "https://mail.google.com/mail/u/0/#inbox",
            fallbackAppName: "Google Chrome"
        ) == nil)

        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "   ▶   ",
            urlString: "https://music.yandex.ru/home",
            fallbackAppName: "Google Chrome"
        ) == nil)
    }

    @Test("isMusicURL and musicURLPriority rank dedicated services above YouTube watch and non-music URLs")
    func urlClassificationAndPriorityOrdering() {
        let dedicatedURLs = [
            "https://music.yandex.ru/home",
            "https://music.yandex.com/album/42",
            "https://music.yandex.kz/track/99",
            "https://music.youtube.com/watch?v=123",
            "https://open.spotify.com/playlist/abc",
            "https://soundcloud.com/discover",
            "https://vk.com/audios100500",
            "https://vk.com/music/playlist/1",
            "https://music.apple.com/us/album/test",
            "https://listen.tidal.com/album/123",
            "https://www.deezer.com/en/track/456",
            "https://artist.bandcamp.com/track/song"
        ]

        let youtubeWatch = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        let nonMusicURLs = [
            "https://github.com/apple/swift",
            "https://www.google.com/search?q=music",
            "https://www.youtube.com/",
            "https://www.youtube.com/feed/subscriptions",
            "https://vk.com/feed",
            "https://vk.com/im",
            ""
        ]

        #expect(BrowserTrackTitleParser.isMusicURL(youtubeWatch))
        let ytPriority = BrowserTrackTitleParser.musicURLPriority(youtubeWatch)
        #expect(ytPriority == 50)

        for url in dedicatedURLs {
            #expect(BrowserTrackTitleParser.isMusicURL(url), "Expected music URL: \(url)")
            let priority = BrowserTrackTitleParser.musicURLPriority(url)
            #expect(priority > ytPriority, "Dedicated host should outrank YouTube watch: \(url)")
        }

        for url in nonMusicURLs {
            #expect(!BrowserTrackTitleParser.isMusicURL(url), "Expected non-music URL: \(url)")
            #expect(BrowserTrackTitleParser.musicURLPriority(url) == 0, "Expected 0 priority for: \(url)")
        }
    }

    // MARK: - Edge Cases: Dotted Yandex, Hyphens in Titles, Control Chars & Length Clamping

    @Test("Handles Яндекс.Музыка dotted spelling, hyphens inside titles, and Unicode dashes")
    func yandexDottedAndHyphenatedTitles() {
        let dottedTrack = BrowserTrackTitleParser.parse(
            tabTitle: "Группа крови — Кино — Яндекс.Музыка",
            urlString: nil,
            fallbackAppName: "Яндекс Браузер"
        )
        #expect(dottedTrack == ParsedBrowserTrack(
            title: "Группа крови",
            artist: "Кино",
            sourceApp: "Яндекс Музыка"
        ))

        let dottedListenOnline = BrowserTrackTitleParser.parse(
            tabTitle: "Starlight — Muse. Слушать онлайн на Яндекс.Музыке",
            urlString: "https://music.yandex.ru/track/1",
            fallbackAppName: "Safari"
        )
        #expect(dottedListenOnline == ParsedBrowserTrack(
            title: "Starlight",
            artist: "Muse",
            sourceApp: "Яндекс Музыка"
        ))

        // Idle dotted Yandex pages return nil
        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "Яндекс.Музыка",
            urlString: "https://music.yandex.ru/",
            fallbackAppName: "Safari"
        ) == nil)
        #expect(BrowserTrackTitleParser.parse(
            tabTitle: "Яндекс.Музыка — Моя волна",
            urlString: "https://music.yandex.ru/",
            fallbackAppName: "Safari"
        ) == nil)

        // Hyphenated song and artist names + ASCII " - " inside title with " — " delimiter
        let remastered = BrowserTrackTitleParser.parse(
            tabTitle: "Bohemian Rhapsody - Remastered 2011 — Queen — Яндекс Музыка",
            urlString: "https://music.yandex.ru/album/1/track/2",
            fallbackAppName: "Google Chrome"
        )
        #expect(remastered == ParsedBrowserTrack(
            title: "Bohemian Rhapsody - Remastered 2011",
            artist: "Queen",
            sourceApp: "Яндекс Музыка"
        ))

        let enDashWithHyphens = BrowserTrackTitleParser.parse(
            tabTitle: "Spider-Man - Main Theme – Hans-Zimmer",
            urlString: "https://music.yandex.ru/album/2/track/3",
            fallbackAppName: "Google Chrome"
        )
        #expect(enDashWithHyphens == ParsedBrowserTrack(
            title: "Spider-Man - Main Theme",
            artist: "Hans-Zimmer",
            sourceApp: "Яндекс Музыка"
        ))

        // Real song whose title matches a catalog word should still parse when paired with an artist
        let navWordSong = BrowserTrackTitleParser.parse(
            tabTitle: "Поиск — Кино",
            urlString: "https://music.yandex.ru/album/3/track/4",
            fallbackAppName: "Google Chrome"
        )
        #expect(navWordSong == ParsedBrowserTrack(
            title: "Поиск",
            artist: "Кино",
            sourceApp: "Яндекс Музыка"
        ))
    }

    @Test("Sanitizes control/bidi characters, NBSP, and clamps excessively long titles and artists")
    func sanitizesControlCharactersAndClampsLength() {
        let dirtyTitle = "Track\u{0000}\n\t\u{202E}Name\u{00A0}—\u{00A0}Artist\r\u{0007}Name — Яндекс Музыка"
        let cleaned = BrowserTrackTitleParser.parse(
            tabTitle: dirtyTitle,
            urlString: "https://music.yandex.ru/track/42",
            fallbackAppName: "Google Chrome"
        )
        #expect(cleaned == ParsedBrowserTrack(
            title: "Track Name",
            artist: "Artist Name",
            sourceApp: "Яндекс Музыка"
        ))

        let longTitle = String(repeating: "A", count: 350)
        let longArtist = String(repeating: "B", count: 350)
        let clamped = BrowserTrackTitleParser.parse(
            tabTitle: "\(longTitle) — \(longArtist)",
            urlString: "https://music.yandex.ru/track/99",
            fallbackAppName: "Google Chrome"
        )
        #expect(clamped != nil)
        #expect(clamped?.title.count == BrowserTrackTitleParser.maxFieldLength)
        #expect(clamped?.artist?.count == BrowserTrackTitleParser.maxFieldLength)
    }

    // MARK: - v1.1.2 sourceAppName(forURL:) & Yandex SEO Title Filtering

    @Test("sourceAppName(forURL:) resolves all streaming services and returns nil for non-music URLs")
    func sourceAppNameForURLMapping() {
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://music.yandex.ru/home") == "Яндекс Музыка")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://music.yandex.com/album/42") == "Яндекс Музыка")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://music.yandex.kz/track/99") == "Яндекс Музыка")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://music.youtube.com/watch?v=abc") == "YouTube Music")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ") == "YouTube")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://open.spotify.com/track/123") == "Spotify")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://soundcloud.com/artist/track") == "SoundCloud")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://vk.com/audios12345") == "VK Музыка")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://m.vk.com/music/playlist/1") == "VK Музыка")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://music.apple.com/us/album/test") == "Apple Music")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://www.deezer.com/en/track/456") == "Deezer")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://listen.tidal.com/album/123") == "TIDAL")
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://artist.bandcamp.com/track/song") == "Bandcamp")

        // Non-music and invalid inputs return nil
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: nil) == nil)
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "") == nil)
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://github.com/meshaudio/app") == nil)
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://www.youtube.com/") == nil)
        #expect(BrowserTrackTitleParser.sourceAppName(forURL: "https://vk.com/feed") == nil)
    }

    @Test("Rejects Yandex Music SEO and playlist marketing copy titles cleanly")
    func rejectsYandexMusicSEOMarketingTitles() {
        let yandexURL = "https://music.yandex.ru/users/yamusic-daily/playlists/12345"
        let seoTitles = [
            "Плейлист дня — слушайте бесплатно музыку онлайн на Яндекс Музыке",
            "Яндекс Музыка — собираем музыку и подкасты для вас",
            "Топ-100 хитов — слушать бесплатно",
            "Плейлист — слушать онлайн на Яндекс Музыке бесплатно",
            "Новинки недели — собираем музыку по вашему вкусу"
        ]

        for title in seoTitles {
            let parsed = BrowserTrackTitleParser.parse(
                tabTitle: title,
                urlString: yandexURL,
                fallbackAppName: "Google Chrome"
            )
            #expect(parsed == nil, "Expected nil for Yandex SEO title: \(title)")
        }

        // Real track with standard trailing ". Слушать онлайн на Яндекс Музыке" suffix still parses cleanly
        let realTrack = BrowserTrackTitleParser.parse(
            tabTitle: "Midnight City — M83. Слушать онлайн на Яндекс Музыке",
            urlString: "https://music.yandex.ru/album/1/track/2",
            fallbackAppName: "Google Chrome"
        )
        #expect(realTrack == ParsedBrowserTrack(
            title: "Midnight City",
            artist: "M83",
            sourceApp: "Яндекс Музыка"
        ))
    }
}
