import XCTest
@testable import MusicPlayer

/// Rows and titles below are what Apple, Deezer and YouTube Music returned for these searches.
final class OfficialCatalogSearchTests: XCTestCase {
    private func song(_ id: String, _ title: String, _ artist: String, album: String? = nil) -> LookupSongMatch {
        LookupSongMatch(id: id, title: title, artistName: artist, albumName: album, durationSeconds: 180, artworkURL: nil)
    }

    private func appleAlbum(_ id: Int, _ title: String, _ artist: String, tracks: Int, year: Int? = nil) -> ArtistReleaseItem {
        ArtistReleaseItem(
            collectionId: id, title: title, artistName: artist,
            releaseDate: year.flatMap { ISO8601DateFormatter().date(from: "\($0)-06-01T00:00:00Z") },
            releaseYearText: year.map(String.init) ?? "", artworkURL: nil,
            trackCount: tracks, genre: nil, isSingleOrEP: tracks <= 6
        )
    }

    private func deezer(
        _ id: Int, _ title: String, _ artist: String, tracks: Int, kind: String = "album", date: String? = nil
    ) -> OfficialCatalogSearch.DeezerRelease {
        var row: [String: Any] = [
            "id": id, "title": title, "nb_tracks": tracks, "record_type": kind, "artist": ["name": artist]
        ]
        row["release_date"] = date
        return OfficialCatalogSearch.deezerReleases(from: [row], defaultArtist: nil)[0]
    }

    private func added(
        _ releases: [OfficialCatalogSearch.DeezerRelease],
        apple: [ArtistReleaseItem] = [],
        query: String,
        isArtistSearch: Bool = false,
        songs: [LookupSongMatch] = [],
        ranks: [String: Int] = [:]
    ) -> [String] {
        OfficialCatalogSearch.missingAlbums(
            releases, from: apple, query: query, isArtistSearch: isArtistSearch, deezerSongs: songs, ranks: ranks
        ).map { "\($0.title) - \($0.artistName)" }
    }

    private func upload(
        _ title: String, by uploader: String, official: Bool = true, seconds: Double = 200,
        source: LookupOtherSource = .youtube
    ) -> LookupOtherUpload {
        LookupOtherUpload(
            source: source, uploadID: title + uploader, rawTitle: title, uploader: uploader, durationSeconds: seconds,
            playCount: 1_000, artworkURL: nil, pageURL: URL(string: "https://www.youtube.com/watch?v=x")!,
            directAudioURL: nil, isOfficial: official
        )
    }

    private func youTubeMusicRow(
        _ title: String, artist: String, album: String, length: String, type: String = "MUSIC_VIDEO_TYPE_ATV"
    ) -> [String: Any] {
        func column(_ runs: [[String: Any]]) -> [String: Any] {
            ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": runs]]]
        }
        let watch: [String: Any] = [
            "videoId": "id-\(title)",
            "watchEndpointMusicSupportedConfigs": ["watchEndpointMusicConfig": ["musicVideoType": type]]
        ]
        return ["musicResponsiveListItemRenderer": [
            "thumbnail": ["musicThumbnailRenderer": ["thumbnail": ["thumbnails": [
                ["url": "https://yt3.googleusercontent.com/abc=w60-h60-l90-rj"]
            ]]]],
            "flexColumns": [
                column([["text": title, "navigationEndpoint": ["watchEndpoint": watch]]]),
                column([
                    ["text": artist], ["text": " • "],
                    ["text": album, "navigationEndpoint": ["browseEndpoint": ["browseId": "MPREb_1"]]],
                    ["text": " • "], ["text": length]
                ])
            ]
        ]]
    }

    // MARK: - Songs

    func testYouTubeMusicIsAskedOnlyWhenNothingElseHasTheSong() {
        let ask = OfficialCatalogSearch.shouldAskYouTubeMusic
        XCTAssertTrue(ask("nettspend withdrawals", [song("1", "That One Song", "Nettspend")], [:]))
        XCTAssertFalse(ask("nostylist destroy lonely", [song("1", "NOSTYLIST", "Destroy Lonely")], [:]))
        XCTAssertFalse(ask("withdrawals", [], [:]))
        XCTAssertFalse(ask("Frank Ocean", [song("1", "Nights", "Frank Ocean")], [:]))
    }

    func testYouTubeMusicAddsOnlyTheAlbumTrackTheSearchNames() {
        let root: [String: Any] = ["contents": [
            youTubeMusicRow("withdrawals", artist: "OsamaSon & Nettspend", album: "withdrawals", length: "2:18"),
            youTubeMusicRow("10k on a dog", artist: "Nettspend", album: "HIM", length: "2:10"),
            youTubeMusicRow("withdrawals", artist: "Nettspend", album: "x", length: "2:18", type: "MUSIC_VIDEO_TYPE_UGC")
        ]]
        let tracks = OfficialCatalogSearch.parseYouTubeMusicTracks(from: root)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks.first?.song.durationSeconds, 138)
        XCTAssertEqual(tracks.first?.song.albumName, "withdrawals")
        XCTAssertEqual(tracks.first?.song.artworkURL?.absoluteString, "https://yt3.googleusercontent.com/abc=w544-h544-l90-rj")

        let query = "nettspend withdrawals"
        let missing = OfficialCatalogSearch.missingTracks(tracks, from: [], query: query, ranks: [:])
        XCTAssertEqual(missing.map(\.song.artistName), ["OsamaSon & Nettspend"])
        let listed = [song("a", "Withdrawals", "Nettspend")]
        XCTAssertTrue(OfficialCatalogSearch.missingTracks(tracks, from: listed, query: query, ranks: [:]).isEmpty)
    }

    func testLeaksOnVariousArtistsBootlegsAreNotOfficial() {
        XCTAssertTrue(OfficialCatalogSearch.isVariousArtistsCompilation(
            ["title": "Exclusive Tunes S.G. 44", "record_type": "compile", "artist": ["name": "Various Artists"]]
        ))
        XCTAssertFalse(OfficialCatalogSearch.isVariousArtistsCompilation(
            ["title": "Highlights", "record_type": "compile", "artist": ["name": "Yes"]]
        ))
        XCTAssertFalse(OfficialCatalogSearch.isVariousArtistsCompilation(["error": ["code": 4]]))

        func page(_ owner: String) -> [String: Any] {
            ["contents": [["musicResponsiveHeaderRenderer": ["straplineTextOne": ["runs": [["text": owner]]]]]]]
        }
        XCTAssertEqual(OfficialCatalogSearch.releaseOwner(from: page("LUCKI")), "LUCKI")
        XCTAssertNil(OfficialCatalogSearch.releaseOwner(from: ["responseContext": [:] as [String: Any]]))
    }

    func testWholeTitleIsNotSplitIntoTitleAndArtist() {
        XCTAssertEqual(
            TrendingArtistsService.lookupQueryMatch(title: "Acid Rap", artist: "Chance The Rapper", query: "acid rap"),
            .titleOnly
        )
    }

    // MARK: - Official uploads

    func testSongOnlyOnTheArtistsOwnChannelMovesUpIntoSongs() throws {
        let query = "loose song nettspend"
        let own = upload("Nettspend - Loose Song (Official Video)", by: "Nettspend")
        let found = OfficialCatalogSearch.songsFromOfficialUploads(
            [
                upload("Nettspend - Loose Song (Slowed)", by: "Nettspend"),
                upload("Nettspend - Loose Song (Live)", by: "Nettspend"),
                upload("Nettspend - Loose Song Snippet", by: "Nettspend"),
                upload("Nettspend - Loose Song", by: "Leak Archive"),
                upload("Nettspend - Loose Song", by: "Nettspend", official: false),
                upload("Loose Song", by: "Nettspend - Topic"),
                upload("Nettspend - Loose Song", by: "Nettspend", seconds: 20),
                upload("Nettspend - Loose Song", by: "Nettspend", source: .soundcloud),
                own
            ],
            query: query,
            existing: []
        )
        XCTAssertEqual(found.map(\.exactUpload), [own])
        let promoted = try XCTUnwrap(found.first)
        XCTAssertEqual(promoted.title, "Loose Song")
        XCTAssertEqual(promoted.artistName, "Nettspend")

        // Already in Songs, or the search doesn't name the song: nothing moves.
        XCTAssertTrue(OfficialCatalogSearch.songsFromOfficialUploads(
            [own], query: query, existing: [song("1", "Loose Song", "Nettspend")]
        ).isEmpty)
        XCTAssertTrue(OfficialCatalogSearch.songsFromOfficialUploads([own], query: "nettspend", existing: []).isEmpty)
        XCTAssertTrue(OfficialCatalogSearch.songsFromOfficialUploads([own], query: "loose song slowed", existing: []).isEmpty)

        let before = LookupCatalogResults(artists: [], albums: [], songs: [song("1", "Other Song", "Nettspend")])
        let after = before.addingOfficialUploads(found, query: query)
        XCTAssertEqual(after.songs.map(\.title), ["Loose Song", "Other Song"])
        XCTAssertEqual(after.addingOfficialUploads(found, query: query).songs.count, 2)
    }

    func testChannelHasToBelongToTheArtist() {
        XCTAssertTrue(OfficialCatalogSearch.isChannel("FrankOceanVEVO", ofArtist: "Frank Ocean"))
        XCTAssertTrue(OfficialCatalogSearch.isChannel("Yes Official", ofArtist: "Yes"))
        XCTAssertFalse(OfficialCatalogSearch.isChannel("Frank Ocean Archive", ofArtist: "Frank Ocean"))
        XCTAssertFalse(OfficialCatalogSearch.isChannel("", ofArtist: "Frank Ocean"))
    }

    // MARK: - Albums

    func testAlbumsAppleMissesAreAddedWithoutDuplicates() {
        let releases = [
            deezer(1, "NO STYLIST", "Destroy Lonely", tracks: 19),
            deezer(2, "NO STYLIST", "Destroy Lonely", tracks: 19)
        ]
        XCTAssertEqual(added(releases, query: "no stylist destroy"), ["NO STYLIST - Destroy Lonely"])
        let apple = [appleAlbum(9, "NO STYLIST", "Destroy Lonely", tracks: 19)]
        XCTAssertTrue(added(releases, apple: apple, query: "no stylist destroy").isEmpty)
        // Apple listing only the title single doesn't hide the album.
        let single = [appleAlbum(9, "NO STYLIST - Single", "Destroy Lonely", tracks: 1)]
        XCTAssertEqual(added(releases, apple: single, query: "no stylist destroy").count, 1)
    }

    func testLookalikeAlbumsAreNotAdded() {
        XCTAssertTrue(added([deezer(1, "1989 (Taylor Swift)", "Glenn Darby", tracks: 1, kind: "single")], query: "taylor swift 1989").isEmpty)
        XCTAssertTrue(added([deezer(2, "Ocean Waves to Sleep", "Frank Blonde", tracks: 20)], query: "blonde frank ocean").isEmpty)
        XCTAssertTrue(added([deezer(3, "Op.01", "Purple Rain", tracks: 7)], query: "purple rain").isEmpty)
        XCTAssertTrue(added(
            [deezer(4, "Bohemian Rhapsody", "The Queen String Quartet", tracks: 1, kind: "single")], query: "bohemian rhapsody queen"
        ).isEmpty)
        XCTAssertTrue(added([deezer(5, "Nostalgia Ultra", "Various Artists", tracks: 25)], query: "nostalgia ultra").isEmpty)
    }

    func testAlbumTitleAloneFindsTheWellKnownAlbum() {
        let releases = [deezer(1, "Acid Rap", "Chance The Rapper", tracks: 14), deezer(2, "Acid Rap", "Joes Yawar Cru", tracks: 13)]
        let songs = [
            song("1", "Acid Rain", "Chance The Rapper", album: "Acid Rap"),
            song("2", "Acid Rap", "Joes Yawar Cru", album: "Acid Rap")
        ]
        let ranks = ["acid rain|chance the rapper": 262_236, "acid rap|joes yawar cru": 9_527]
        XCTAssertEqual(added(releases, query: "acid rap", songs: songs, ranks: ranks), ["Acid Rap - Chance The Rapper"])
    }

    func testArtistSearchAddsTheArtistsOwnAlbums() {
        let releases = [
            deezer(1, "Blonde", "Frank Ocean", tracks: 17),
            deezer(2, "Moon River", "Frank Ocean", tracks: 1, kind: "single"),
            deezer(3, "Frank Ocean", "Somebody Else", tracks: 9)
        ]
        XCTAssertEqual(added(releases, query: "frank ocean", isArtistSearch: true), ["Blonde - Frank Ocean"])

        func artist(_ name: String, fans: Int) -> OfficialCatalogSearch.DeezerArtist {
            .init(match: LookupArtistMatch(name: name, genre: nil, iTunesArtistID: nil, artworkURL: nil), fanCount: fans)
        }
        XCTAssertTrue(OfficialCatalogSearch.isArtistSearch("zzqx band", deezerArtists: [artist("Zzqx Band", fans: 50_000)]))
        XCTAssertFalse(OfficialCatalogSearch.isArtistSearch("zzqx band", deezerArtists: [artist("Zzqx Band", fans: 20)]))

        let fromDeezer = [artist("Zzqx Band", fans: 50_000), artist("Zzqx", fans: 90_000)]
        XCTAssertEqual(OfficialCatalogSearch.missingArtists(fromDeezer, from: [], query: "zzqx band").map(\.name), ["Zzqx Band"])
        XCTAssertTrue(OfficialCatalogSearch.missingArtists(fromDeezer, from: [fromDeezer[0].match], query: "zzqx band").isEmpty)
        // Apple didn't answer at all.
        XCTAssertEqual(OfficialCatalogSearch.missingArtists(fromDeezer, from: nil, query: "zzqx band").count, 2)
    }

    // MARK: - Artist and album pages

    func testArtistPageMergesReleasesNewestFirst() {
        let apple = [
            appleAlbum(1, "After Hours", "The Weeknd", tracks: 14, year: 2020),
            appleAlbum(2, "Kiss Land", "The Weeknd", tracks: 12, year: 2013)
        ]
        let deezerReleases = [
            deezer(10, "After Hours", "The Weeknd", tracks: 14, date: "2020-03-20"),
            deezer(11, "Pray For Me", "The Weeknd", tracks: 1, kind: "single", date: "2018-02-02"),
            deezer(12, "Reminder (Remix)", "The Weeknd", tracks: 1, kind: "single", date: "2017-02-02"),
            deezer(13, "Fan Picks", "The Weeknd", tracks: 30, kind: "compile", date: "2019-02-02")
        ]
        let merged = OfficialCatalogSearch.mergeArtistReleases(apple: apple, deezer: deezerReleases)
        XCTAssertEqual(merged.map(\.title), ["After Hours", "Pray For Me", "Kiss Land"])
        XCTAssertEqual(merged.map(\.collectionId), [1, -11, 2])

        // A different artist with the same name shares no releases, so nothing is mixed in.
        XCTAssertEqual(OfficialCatalogSearch.mergeArtistReleases(apple: apple, deezer: [deezerReleases[1]]), apple)
        XCTAssertEqual(OfficialCatalogSearch.mergeArtistReleases(apple: [], deezer: [deezerReleases[1]]).count, 1)
    }

    func testAlbumPagesLoadFromDeezerWithTheRightEdition() {
        let deezerOnly = deezer(302, "NO STYLIST", "Destroy Lonely", tracks: 19).item
        XCTAssertEqual(OfficialCatalogSearch.deezerAlbumID(of: deezerOnly), 302)
        let apple = appleAlbum(9, "Blonde", "Frank Ocean", tracks: 17)
        XCTAssertNil(OfficialCatalogSearch.deezerAlbumID(of: apple))

        let editions = [
            deezer(1, "Blonde (Deluxe)", "Frank Ocean", tracks: 20),
            deezer(2, "Blonde", "Somebody Else", tracks: 17),
            deezer(3, "Blonde", "Frank Ocean", tracks: 17)
        ]
        XCTAssertEqual(OfficialCatalogSearch.sameRelease(as: apple, in: editions)?.collectionId, -3)
        XCTAssertNil(OfficialCatalogSearch.sameRelease(as: apple, in: [editions[0]]))

        let tracks = OfficialCatalogSearch.parseDeezerTracks([
            ["title": "Ivy", "track_position": 2, "disk_number": 1, "duration": 249, "artist": ["name": "Frank Ocean"]],
            ["title": "Nikes", "track_position": 1, "disk_number": 1, "duration": 314, "artist": ["name": "Frank Ocean"]]
        ])
        XCTAssertEqual(tracks.map(\.title), ["Nikes", "Ivy"])
        XCTAssertEqual(tracks.first?.durationSeconds, 314)
    }
}
