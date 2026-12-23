import Foundation
import XCTest
@testable import MusicPlayer

/// Lookup's "Other" section: unofficial uploads below the official results, grouped by source.
final class LookupOtherResultsTests: XCTestCase {

    private func upload(
        _ title: String,
        by uploader: String = "leakvault",
        plays: Int = 1_000,
        duration: Double? = 180,
        source: LookupOtherSource = .youtube,
        official: Bool = false,
        id: String? = nil
    ) -> LookupOtherUpload {
        LookupOtherUpload(
            source: source,
            uploadID: id ?? "\(title)|\(uploader)",
            rawTitle: title,
            uploader: uploader,
            durationSeconds: duration,
            playCount: plays,
            artworkURL: nil,
            pageURL: URL(string: "https://example.com/upload")!,
            directAudioURL: nil,
            isOfficial: official
        )
    }

    private func song(_ title: String, _ artist: String) -> LookupSongMatch {
        LookupSongMatch(id: title, title: title, artistName: artist, albumName: nil, durationSeconds: 180, artworkURL: nil)
    }

    private func titles(_ uploads: [LookupOtherUpload], query: String, songs: [LookupSongMatch] = []) -> [String] {
        LookupOtherResultsService.selectUploads(uploads, query: query, officialSongs: songs).map(\.rawTitle)
    }

    func testShowsOnlyTheMostPlayedMatchesPerSource() {
        let uploads = [
            upload("Destroy Lonely - Alpha (Unreleased)", plays: 10),
            upload("Destroy Lonely - Bravo (Unreleased)", plays: 5_000),
            upload("Destroy Lonely - Charlie (Unreleased)", plays: 900),
            upload("Destroy Lonely - Delta (Unreleased)", plays: 70_000)
        ]
        XCTAssertEqual(titles(uploads, query: "destroy lonely"), [
            "Destroy Lonely - Delta (Unreleased)",
            "Destroy Lonely - Bravo (Unreleased)",
            "Destroy Lonely - Charlie (Unreleased)"
        ])
    }

    func testPopularButUnrelatedUploadNeverAppears() {
        let uploads = [
            upload("Destroy Lonely - Passenger (Unreleased)", plays: 300),
            upload("Some Other Rapper - Night Drive", plays: 90_000_000)
        ]
        XCTAssertEqual(titles(uploads, query: "passenger destroy"), ["Destroy Lonely - Passenger (Unreleased)"])
    }

    func testFullMatchComesBeforeMorePopularPartialMatch() {
        let uploads = [
            upload("Playboi Carti - Molly Kid", by: "carti archive", plays: 9_000_000),
            upload("Playboi Carti - Molly Kid Cudi", by: "carti archive", plays: 1_000)
        ]
        XCTAssertEqual(
            titles(uploads, query: "playboi carti molly cudi").first,
            "Playboi Carti - Molly Kid Cudi"
        )
    }

    /// What YouTube returns for "see you again ye", a popular unreleased Kanye West song.
    func testArtistNamedInTheSearchComesFirstUnderAnyName() {
        let uploads = [
            upload("Tyler, The Creator - SEE YOU AGAIN (ft. Kali Uchis)", by: "Minimal Sounds", plays: 80_830_792),
            upload("See you again by Charlie Puth Lyrics Full Version No Rap", by: "Jed Baylen", plays: 16_215_709),
            upload("Kanye West - Never See Me Again [V1]", by: "profiles", plays: 3_129_644),
            upload("Yes - Going for the One", by: "yes archive", plays: 9_000_000)
        ]
        let wiz = song("See You Again (feat. Charlie Puth)", "Wiz Khalifa")
        XCTAssertEqual(titles(uploads, query: "see you again ye", songs: [wiz]).first, "Kanye West - Never See Me Again [V1]")
        XCTAssertFalse(titles(uploads, query: "see you again ye", songs: [wiz]).contains("Yes - Going for the One"))
        // Without an artist, the most played match still leads.
        XCTAssertEqual(
            titles(uploads, query: "see you again", songs: [wiz]).first,
            "Tyler, The Creator - SEE YOU AGAIN (ft. Kali Uchis)"
        )
        XCTAssertNil(LookupOtherResultsService.artistNamed(in: "playboi carti"))
        XCTAssertNil(LookupOtherResultsService.artistNamed(in: "see you again"))
    }

    func testOtherArtistNamesWorkForSlowedVersionsAndReuploads() {
        let slowed = upload("Kanye West - Heartless (Slowed + Reverb)", plays: 500)
        let medley = upload("Kanye West - Heartless Flashing Lights Stronger Mega Medley (Slowed)", plays: 9_000)
        XCTAssertEqual(titles([medley, slowed], query: "heartless ye slowed").first, slowed.rawTitle)

        let reupload = upload("Kanye West - Heartless (Lyrics)")
        XCTAssertTrue(LookupOtherResultsService.isReupload(reupload, of: song("Heartless", "Ye")))
        XCTAssertTrue(LookupOtherResultsService.isReupload(upload("Ye - Heartless"), of: song("Heartless", "Kanye West")))
        XCTAssertFalse(LookupOtherResultsService.isReupload(upload("Yes - Heartless"), of: song("Heartless", "Ye")))
    }

    func testReuploadIsRecognizedWhenChannelNameHasNoSpace() {
        let released = song("NOSTYLIST", "Destroy Lonely")
        XCTAssertTrue(LookupOtherResultsService.isReupload(upload("NOSTYLIST", by: "Destroylonely"), of: released))
        XCTAssertTrue(LookupOtherResultsService.isReupload(upload("DestroyLonely - NOSTYLIST .wav", by: "x"), of: released))
        XCTAssertFalse(LookupOtherResultsService.isReupload(upload("NOSTYLIST 2", by: "Destroylonely"), of: released))
    }

    func testOfficialSongsAndTheirReuploadsStayOutOfOther() {
        let official = [song("NOSTYLIST", "Destroy Lonely")]
        let uploads = [
            upload("NOSTYLIST", by: "Destroy Lonely - Topic", official: true),
            upload("Destroy Lonely - NOSTYLIST (Official Audio)", by: "rap uploads"),
            upload("Destroy Lonely - NOSTYLIST v2 (Unreleased)", by: "rap uploads")
        ]
        XCTAssertEqual(
            titles(uploads, query: "nostylist", songs: official),
            ["Destroy Lonely - NOSTYLIST v2 (Unreleased)"]
        )
    }

    func testAskingForUnreleasedKeepsSameNamedLeak() {
        let official = [song("NOSTYLIST", "Destroy Lonely")]
        let uploads = [upload("Destroy Lonely - NOSTYLIST (Unreleased)")]
        XCTAssertEqual(titles(uploads, query: "nostylist unreleased", songs: official).count, 1)
    }

    func testSongWithSameNameByAnotherArtistIsNotTreatedAsReupload() {
        XCTAssertFalse(LookupOtherResultsService.isReupload(
            upload("Ken Carson - Hello", by: "leakvault"),
            of: song("Hello", "Adele")
        ))
        XCTAssertTrue(LookupOtherResultsService.isReupload(
            upload("Adele - Hello (Lyrics)", by: "lyric channel"),
            of: song("Hello", "Adele")
        ))
        XCTAssertTrue(LookupOtherResultsService.isReupload(
            upload("Ken Carson ft. Destroy Lonely - President [HQ]", by: "lyric channel"),
            of: song("President (feat. Destroy Lonely)", "Ken Carson")
        ))
    }

    func testArtistsOwnUploadsFillLeftoverPlacesUnlessSongsHasThem() {
        let songs = [song("Big Hit", "Small Artist")]
        let uploads = [
            upload("Big Hit", by: "Small Artist - Topic", plays: 90_000, official: true),
            upload("Loosie", by: "Small Artist", plays: 50_000, official: true),
            upload("Small Artist - Leak (Unreleased)", plays: 10)
        ]
        XCTAssertEqual(
            titles(uploads, query: "small artist", songs: songs),
            ["Small Artist - Leak (Unreleased)", "Loosie"]
        )
    }

    func testReadsSoundCloudKeyFromPage() {
        let html = #"<script>window.__sc_hydration = [{"hydratable":"apiClient","data":{"id":"abcdefghijklmnopqrstuvwxyz012345","isExpiring":false}}];</script>"#
        XCTAssertEqual(YouTubeStreamResolver.soundCloudPageClientID(in: html), "abcdefghijklmnopqrstuvwxyz012345")
        XCTAssertNil(YouTubeStreamResolver.soundCloudPageClientID(in: "<html></html>"))
    }

    func testUnwantedKindsAreHiddenUnlessAskedFor() {
        let unwanted = [
            "Turban (Slowed + Reverb)", "Turban (Sped Up)", "Turban - Karaoke Version", "Turban (Cover)",
            "Turban Reaction", "Turban (Live)", "Turban Live at Rolling Loud", "Turban Type Beat",
            "Turban (1 Hour)", "Turban (Instrumental)"
        ]
        for title in unwanted {
            XCTAssertTrue(titles([upload(title)], query: "turban").isEmpty, title)
        }
        XCTAssertEqual(titles([upload("Turban (Slowed + Reverb)")], query: "turban slowed").count, 1)
        XCTAssertEqual(titles([upload("Turban (Cover)")], query: "turban cover").count, 1)
        // Real titles that merely contain such a word are kept.
        XCTAssertEqual(titles([upload("Live Forever (Unreleased)")], query: "live forever").count, 1)
        XCTAssertEqual(titles([upload("We Live Fast (Unreleased)")], query: "we fast").count, 1)
    }

    func testSpeedEditsComeUpWhenTheSearchNamesThem() {
        let official = [song("Blinding Lights", "The Weeknd")]
        let uploads = [
            upload("The Weeknd - Blinding Lights (Lyrics)", plays: 900_000_000),
            upload("The Weeknd - Blinding Lights (Slowed + Reverb)", plays: 40_000_000),
            upload("The Weeknd - Blinding Lights [Nightcore]", plays: 3_000_000),
            upload("The Weeknd - Blinding Lights (Sped Up)", plays: 2_000_000)
        ]
        for query in ["blinding lights slowed", "the weeknd blinding lights slowed down", "blinding lights slowed and reverb"] {
            XCTAssertEqual(
                titles(uploads, query: query, songs: official),
                ["The Weeknd - Blinding Lights (Slowed + Reverb)"],
                query
            )
        }
        for query in ["blinding lights sped up", "blinding lights night core", "weeknd blinding lights nightcore"] {
            XCTAssertEqual(
                titles(uploads, query: query, songs: official),
                ["The Weeknd - Blinding Lights [Nightcore]", "The Weeknd - Blinding Lights (Sped Up)"],
                query
            )
        }
        XCTAssertTrue(titles(uploads, query: "blinding lights", songs: official).isEmpty)
    }

    func testVersionSearchGetsOtherToItselfWithMoreResults() {
        XCTAssertTrue(LookupOtherResultsService.isVersionSearch("the weeknd starboy slowed"))
        XCTAssertTrue(LookupOtherResultsService.isVersionSearch("starboy nightcore"))
        XCTAssertFalse(LookupOtherResultsService.isVersionSearch("starboy"))
        XCTAssertFalse(LookupOtherResultsService.isVersionSearch("speed up"))
        XCTAssertFalse(LookupOtherResultsService.isVersionSearch("slow down"))

        let total = LookupOtherSource.allCases
            .map { LookupOtherResultsService.maxUploads(from: $0, query: "starboy slowed") }
            .reduce(0, +)
        XCTAssertEqual(total, 20)
        XCTAssertEqual(LookupOtherResultsService.maxUploads(from: .youtube, query: "starboy"), 3)

        // Edits by different people stay separate, and an artist's own slowed release is included.
        let uploads = [
            upload("Starboy (Slowed)", by: "a", plays: 5),
            upload("Starboy (Slowed)", by: "b", plays: 9),
            upload("Starboy (Slowed)", by: "The Weeknd - Topic", plays: 7, official: true)
        ]
        let shown = LookupOtherResultsService.selectUploads(
            uploads, query: "starboy slowed", officialSongs: [song("Starboy", "The Weeknd")], limit: 8
        )
        XCTAssertEqual(shown.map(\.playCount), [9, 7, 5])
    }

    func testVersionSearchPutsTheSongBeforeMedleysAndSkipsUnrelatedUploads() {
        let uploads = [
            upload("SZA - All the Stars + Heartless + One Kiss + Blinding Lights (Slowed)", plays: 4_000_000),
            upload("Blinding Lights (slowed)", by: "Pablito", plays: 700_000),
            upload("the weeknd - blinding lights (slowed + reverb)", by: "Xitoes", plays: 40_000),
            upload("KillBurn - ppap slowed", by: "The Weeknd fan", plays: 9_000_000)
        ]
        let shown = LookupOtherResultsService.selectUploads(
            uploads, query: "the weeknd blinding lights slowed", officialSongs: [], limit: 8
        )
        XCTAssertEqual(shown.map(\.uploader), ["Xitoes", "Pablito"])
        XCTAssertEqual(
            LookupOtherResultsService.selectUploads(
                uploads, query: "blinding lights slowed", officialSongs: [], limit: 8
            ).map(\.uploader),
            ["Pablito", "Xitoes", "leakvault"]
        )
    }

    /// A saved edit or leak must never play in place of the released song, or the other way round.
    func testSavedEditsAndLeaksAreNotTakenForTheReleasedSong() {
        func matches(_ saved: LookupOtherUpload, _ title: String, _ artist: String) -> Bool {
            let labels = saved.trackLabels
            return ArtistDatabase.matchesOfflineCatalogTrack(
                itemTitle: labels.title,
                itemArtist: labels.artist,
                itemFileName: labels.title,
                targetTitle: title,
                targetArtist: artist
            )
        }
        let slowed = upload("The Weeknd - Starboy (Slowed + Reverb).mp3")
        XCTAssertEqual(slowed.trackLabels.artist, "The Weeknd")
        XCTAssertTrue(LookupOtherResultsService.speedEdits(in: slowed.trackLabels.title) == [.slowed])
        XCTAssertFalse(slowed.trackLabels.title.contains("mp3"))
        XCTAssertFalse(matches(slowed, "Starboy", "The Weeknd"))
        XCTAssertTrue(matches(slowed, slowed.trackLabels.title, "The Weeknd"))
        XCTAssertFalse(matches(upload("The Weeknd - Starboy (Sped Up)"), "Starboy", "The Weeknd"))
        XCTAssertFalse(matches(upload("The Weeknd - Starboy [Nightcore]"), "Starboy", "The Weeknd"))
        XCTAssertFalse(matches(upload("Destroy Lonely - NOSTYLIST (Unreleased)"), "NOSTYLIST", "Destroy Lonely"))
        XCTAssertTrue(matches(upload("The Weeknd - Starboy (Official Audio)"), "Starboy", "The Weeknd"))
    }

    func testPreviewsAndHourLongUploadsAreHidden() {
        XCTAssertTrue(titles([upload("Turban", duration: 30)], query: "turban").isEmpty)
        XCTAssertTrue(titles([upload("Turban", duration: 3_600)], query: "turban").isEmpty)
        XCTAssertEqual(titles([upload("Turban", duration: 95)], query: "turban").count, 1)
    }

    func testCopiesOfTheSameLeakCollapseToMostPlayed() {
        let uploads = [
            upload("Destroy Lonely - Turban (Unreleased)", by: "a", plays: 50),
            upload("Destroy Lonely - Turban [LEAK]", by: "b", plays: 5_000),
            upload("Destroy Lonely - Turban v2", by: "c", plays: 10)
        ]
        XCTAssertEqual(titles(uploads, query: "turban"), ["Destroy Lonely - Turban [LEAK]", "Destroy Lonely - Turban v2"])
    }

    func testQueryCoverageHandlesSpacingTyposAndUnfinishedWords() {
        func coverage(_ query: String, _ text: String) -> Double {
            LookupOtherResultsService.queryCoverage(query: query, text: text)
        }
        XCTAssertEqual(coverage("no stylist destroy", "Destroy Lonely NOSTYLIST"), 1)
        XCTAssertEqual(coverage("nostylist", "Destroy Lonely - No Stylist"), 1)
        XCTAssertEqual(coverage("destory lonely", "Destroy Lonely"), 0.5)
        XCTAssertEqual(coverage("destro lonley", "Destroy Lonely"), 0.5)
        XCTAssertEqual(coverage("pasenger", "Passenger"), 1)
        XCTAssertEqual(coverage("アイドル", "YOASOBI「アイドル」"), 1)
        XCTAssertEqual(coverage("frank ocean", "Billy Ocean"), 0.5)
        XCTAssertEqual(coverage("", "Anything"), 0)
    }

    func testSectionsKeepSourceOrderAndSkipEmptySources() {
        let sections = LookupOtherResultsService.sections(from: [
            .internetArchive: [upload("C", source: .internetArchive)],
            .soundcloud: [],
            .youtube: [upload("A")]
        ])
        XCTAssertEqual(sections.map(\.source), [.youtube, .internetArchive])
    }

    func testMoreLinksOpenTheSameSearchOnEachSite() {
        XCTAssertEqual(
            LookupOtherSource.youtube.searchPageURL(for: "tom & jerry c++")?.absoluteString,
            "https://m.youtube.com/results?search_query=tom%20%26%20jerry%20c%2B%2B"
        )
        XCTAssertEqual(
            LookupOtherSource.soundcloud.searchPageURL(for: " destroy lonely ")?.absoluteString,
            "https://soundcloud.com/search/sounds?q=destroy%20lonely"
        )
        XCTAssertNil(LookupOtherSource.youtube.searchPageURL(for: "  "))
    }

    func testPlayCountText() {
        XCTAssertNil(LookupOtherResultsService.playCountText(0))
        XCTAssertEqual(LookupOtherResultsService.playCountText(1), "1 play")
        XCTAssertEqual(LookupOtherResultsService.playCountText(999), "999 plays")
        XCTAssertEqual(LookupOtherResultsService.playCountText(1_000), "1K plays")
        XCTAssertEqual(LookupOtherResultsService.playCountText(12_345), "12.3K plays")
        XCTAssertEqual(LookupOtherResultsService.playCountText(999_999), "999K plays")
        XCTAssertEqual(LookupOtherResultsService.playCountText(1_250_000), "1.2M plays")
    }

    func testParsesYouTubeSearchResponse() {
        func video(_ id: String, _ title: String, owner: String, length: String?, views: String, badge: String? = nil) -> [String: Any] {
            var renderer: [String: Any] = [
                "videoId": id,
                "title": ["runs": [["text": title]]],
                "ownerText": ["runs": [["text": owner]]],
                "viewCountText": ["simpleText": views]
            ]
            if let length { renderer["lengthText"] = ["simpleText": length] }
            if let badge { renderer["ownerBadges"] = [["metadataBadgeRenderer": ["style": badge]]] }
            return ["videoRenderer": renderer]
        }
        let root: [String: Any] = ["contents": ["sectionListRenderer": ["contents": [["itemSectionRenderer": ["contents": [
            video("aaa", "Turban (Unreleased)", owner: "leakvault", length: "3:05", views: "1,234,567 views"),
            video("bbb", "Turban", owner: "Destroy Lonely", length: "3:05", views: "10 views", badge: "BADGE_STYLE_TYPE_VERIFIED_ARTIST"),
            video("ccc", "Turban", owner: "DestroyLonelyVEVO", length: "3:05", views: "No views"),
            video("eee", "Mission (Unreleased)", owner: "fan", length: "3:05", views: "10 views", badge: "BADGE_STYLE_TYPE_VERIFIED_ARTIST"),
            video("ddd", "24/7 Radio", owner: "stream", length: nil, views: "5 watching"),
            video("aaa", "Turban (Unreleased)", owner: "leakvault", length: "3:05", views: "1,234,567 views")
        ]]]]]]]
        let uploads = LookupOtherResultsService.parseYouTubeUploads(from: root)
        XCTAssertEqual(uploads.map(\.uploadID), ["aaa", "bbb", "ccc", "eee"])
        XCTAssertEqual(uploads.map(\.isOfficial), [false, true, true, false])
        XCTAssertEqual(uploads.first?.playCount, 1_234_567)
        XCTAssertEqual(uploads.first?.durationSeconds, 185)
        XCTAssertEqual(uploads.first?.youTubeVideoID, "aaa")
    }

    func testParsesInternetArchiveItem() {
        let item: [String: Any] = [
            "metadata": ["creator": ["Destroy Lonely"]],
            "files": [
                ["name": "cover.jpg"],
                ["name": "01 Intro.mp3", "title": "Intro", "length": "60.0"],
                ["name": "disc 1/02 Turban.mp3", "title": "Turban", "length": "3:05"]
            ]
        ]
        let uploads = LookupOtherResultsService.parseInternetArchiveItem(
            item, identifier: "leaks-2024", downloads: 42, query: "turban destroy lonely"
        )
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(uploads.first?.rawTitle, "Turban")
        XCTAssertEqual(uploads.first?.durationSeconds, 185)
        XCTAssertEqual(uploads.first?.playCount, 42)
        XCTAssertEqual(
            uploads.first?.directAudioURL?.absoluteString,
            "https://archive.org/download/leaks-2024/disc%201/02%20Turban.mp3"
        )
        XCTAssertNil(uploads.first?.youTubeVideoID)
    }

    func testParsesSoundCloudTrackAndRejectsPreviews() {
        func track(policy: String = "MONETIZE", snipped: Bool = false, isrc: String? = nil) -> [String: Any] {
            var track: [String: Any] = [
                "id": 123_456,
                "title": "Turban",
                "permalink_url": "https://soundcloud.com/leakvault/turban",
                "full_duration": 185_000,
                "duration": 185_000,
                "policy": policy,
                "playback_count": 9_001,
                "artwork_url": "https://i1.sndcdn.com/artworks-abc-large.jpg",
                "user": ["username": "leakvault"],
                "media": ["transcodings": [[
                    "url": "https://api-v2.soundcloud.com/media/soundcloud:tracks:123456/x/stream/progressive",
                    "duration": 185_000,
                    "snipped": snipped,
                    "format": ["protocol": "progressive", "mime_type": "audio/mpeg"]
                ]]]
            ]
            if let isrc { track["publisher_metadata"] = ["isrc": isrc] }
            return track
        }
        let parsed = YouTubeStreamResolver.soundCloudUpload(from: track())
        XCTAssertEqual(parsed?.id, "soundcloud:123456")
        XCTAssertEqual(parsed?.uploader, "leakvault")
        XCTAssertEqual(parsed?.durationSeconds, 185)
        XCTAssertEqual(parsed?.playCount, 9_001)
        XCTAssertEqual(parsed?.artworkURL?.absoluteString, "https://i1.sndcdn.com/artworks-abc-t300x300.jpg")
        XCTAssertEqual(parsed?.isOfficial, false)
        XCTAssertNil(parsed?.youTubeVideoID)
        XCTAssertEqual(YouTubeStreamResolver.soundCloudUpload(from: track(isrc: "USUG12200001"))?.isOfficial, true)
        XCTAssertNotNil(YouTubeStreamResolver.soundCloudUpload(from: track(policy: "ALLOW")))
        XCTAssertNil(YouTubeStreamResolver.soundCloudUpload(from: track(policy: "BLOCK")))
        XCTAssertNil(YouTubeStreamResolver.soundCloudUpload(from: track(policy: "SNIP")))
        XCTAssertNil(YouTubeStreamResolver.soundCloudUpload(from: track(snipped: true)))
    }
}
