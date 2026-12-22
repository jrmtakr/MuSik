import XCTest
@testable import MusicPlayer

/// The search bar on an artist page: finds any of that artist's released songs, and only theirs.
final class ArtistSongSearchTests: XCTestCase {
    private let destroyLonely = ArtistSongSearchTarget(name: "Destroy Lonely", iTunesID: 1344665482, deezerID: 14063641)

    private func catalog(_ titles: [String], artist: String = "Destroy Lonely", album: String? = "Album") -> [ArtistCatalogSong] {
        titles.compactMap {
            ArtistCatalogSong(song: ArtistTopSongItem(
                title: $0, artistName: artist, albumTitle: album, durationSeconds: 180, artworkURL: nil, previewURL: nil
            ))
        }
    }

    private func titles(_ query: String, in songs: [ArtistCatalogSong], artist: String = "Destroy Lonely") -> [String] {
        ArtistSongSearch.search(songs, query: query, artistName: artist).map(\.title)
    }

    private func iTunesRow(_ title: String, artist: String, id: Int, album: String = "Album", kind: String = "song") -> [String: Any] {
        ["kind": kind, "trackName": title, "artistName": artist, "artistId": id, "collectionName": album, "trackTimeMillis": 180_000]
    }

    func testFindsSongHoweverTheSpacesAreTyped() {
        let songs = catalog(["if looks could kill", "NOSTYLIST", "Frank Lucas"])
        for query in ["nostylist", "no stylist", "nosty", "No Styl", "stylist"] {
            XCTAssertEqual(titles(query, in: songs), ["NOSTYLIST"], query)
        }
    }

    func testIgnoresTheArtistNameWhenItIsTypedToo() {
        let songs = catalog(["NOSTYLIST", "Frank Lucas"])
        for query in ["no stylist destroy", "nostylist by destroy lonely", "destroy lonely nostylist"] {
            XCTAssertEqual(titles(query, in: songs), ["NOSTYLIST"], query)
        }
        // A title containing the artist's name still wins as typed.
        XCTAssertEqual(titles("destroy", in: catalog(["Destroy Me", "Frank Lucas"])), ["Destroy Me"])
    }

    func testForgivesSmallTyposButDoesNotGuess() {
        let songs = catalog(["Hate Sleeping Alone", "Controlla", "The Motion"])
        XCTAssertEqual(titles("hate sleping alone", in: songs), ["Hate Sleeping Alone"])
        XCTAssertEqual(titles("controla", in: songs), ["Controlla"])
        XCTAssertEqual(titles("bohemian", in: songs), [])
        XCTAssertEqual(titles("moon", in: songs), [])
    }

    func testPunctuationAndBlankQueries() {
        let songs = catalog(["Can't Take a Joke", "Déjà Vu"])
        XCTAssertEqual(titles("cant take a joke", in: songs), ["Can't Take a Joke"])
        XCTAssertEqual(titles("deja", in: songs), ["Déjà Vu"])
        XCTAssertEqual(titles("   ", in: songs), [])
        XCTAssertEqual(titles("?!", in: songs), [])
    }

    func testClosestTitleComesFirstThenPopularity() {
        let songs = catalog(["Not Over You", "Over It All", "Over", "Over Here"])
        XCTAssertEqual(titles("over", in: songs), ["Over", "Over It All", "Over Here", "Not Over You"])
    }

    func testShowsStudioVersionUnlessAnotherIsAskedFor() {
        let songs = catalog(["Love Story (Live)", "Love Story", "Love Story (Remix)", "Love Story (Mixed)", "Demo Tape (Demo)"])
        XCTAssertEqual(titles("love story", in: songs), ["Love Story"])
        XCTAssertEqual(titles("love story live", in: songs), ["Love Story (Live)"])
        // Released only as a demo, so hiding it would make the song look missing.
        XCTAssertEqual(titles("tape", in: songs), ["Demo Tape (Demo)"])
    }

    func testCollapsesRepeatsButKeepsDifferentSongs() {
        let songs = catalog([
            "Luna", "Luna", "Luna (feat. Someone)", "Luna (Bonus Track)", "Luna - Remastered 2011", "Luna (Pt. 2)"
        ])
        XCTAssertEqual(titles("luna", in: songs), ["Luna", "Luna (Pt. 2)"])
        let ids = ArtistSongSearch.search(songs, query: "luna", artistName: "Destroy Lonely").map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testExactTitleCheckDecidesWhetherToAskTheStores() {
        let songs = catalog(["NOSTYLIST", "President (feat. Ken Carson)"])
        XCTAssertTrue(ArtistSongSearch.hasExactTitle(songs, query: "no stylist", artistName: "Destroy Lonely"))
        XCTAssertTrue(ArtistSongSearch.hasExactTitle(songs, query: "president destroy", artistName: "Destroy Lonely"))
        XCTAssertFalse(ArtistSongSearch.hasExactTitle(songs, query: "pres", artistName: "Destroy Lonely"))
    }

    func testKeepsOnlySongsByOrFeaturingTheArtist() {
        let rows = [
            iTunesRow("Frank Lucas", artist: "Destroy Lonely", id: 1344665482),
            iTunesRow("No Hook", artist: "Destroy Lonely & Nezzus", id: 1344665482),
            iTunesRow("Drama (feat. Destroy Lonely)", artist: "Someone Else", id: 5),
            iTunesRow("Frank Lucas (Destroy Lonely Type Beat)", artist: "Beat Maker", id: 6),
            iTunesRow("Leaked", artist: "Destroy Lonely Archive", id: 1583994440),
            iTunesRow("Same Name", artist: "Destroy Lonely", id: 7),
            iTunesRow("Frank Lucas (Karaoke Version)", artist: "Destroy Lonely", id: 1344665482),
            iTunesRow("Frank Lucas (Cover)", artist: "Cover Band", id: 8),
            iTunesRow("Frank Lucas", artist: "Destroy Lonely", id: 1344665482, kind: "music-video")
        ]
        XCTAssertEqual(
            ArtistSongSearch.parseITunesRows(rows, target: destroyLonely).map(\.song.title),
            ["Frank Lucas", "No Hook", "Drama (feat. Destroy Lonely)"]
        )
    }

    func testKeepsTheArtistsOwnCoversAlbum() {
        let catPower = ArtistSongSearchTarget(name: "Cat Power", iTunesID: 10, deezerID: nil)
        let rows = [iTunesRow("Bad Religion", artist: "Cat Power", id: 10, album: "Covers")]
        XCTAssertEqual(ArtistSongSearch.parseITunesRows(rows, target: catPower).count, 1)
    }

    func testReadsDeezerSongsAndContributors() {
        func row(_ title: String, artist: String, id: Int, contributors: [Int] = []) -> [String: Any] {
            ["title": title, "duration": 200, "artist": ["id": id, "name": artist] as [String: Any],
             "album": ["title": "Album"], "contributors": contributors.map { ["id": $0] }]
        }
        let songs = ArtistSongSearch.parseDeezerRows([
            row("NOSTYLIST", artist: "Destroy Lonely", id: 14063641),
            row("Joint Track", artist: "Lucki", id: 9, contributors: [9, 14063641]),
            row("Unrelated", artist: "Lucki", id: 9)
        ], target: destroyLonely)
        XCTAssertEqual(songs.map(\.song.title), ["NOSTYLIST", "Joint Track"])
        XCTAssertEqual(songs.first?.song.durationSeconds, 200)
    }
}
