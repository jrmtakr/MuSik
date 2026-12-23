import XCTest
@testable import FolderTest

final class PlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let mb = 1_048_576

    private func member(_ id: String, seen: TimeInterval = 0, joined: TimeInterval = 0) -> MemberFile {
        MemberFile(id: id, name: id, joinedAt: now.addingTimeInterval(joined - 1000), key: Data(repeating: UInt8(id.utf8.first!), count: 16),
                   seenAt: now.addingTimeInterval(-seen))
    }

    private func song(_ by: String, size: Int = 3_000_000, age: TimeInterval = 0) -> GroupSong {
        let pieces = (size + GroupSong.pieceSize - 1) / GroupSong.pieceSize
        return GroupSong(id: UUID(), title: "Song", fileExtension: "m4a", size: size, checks: Array(repeating: 1, count: pieces),
                         addedAt: now.addingTimeInterval(-age), addedBy: by)
    }

    private func plan(_ state: GroupState, _ files: Set<FolderPiece> = [], full: Bool = false, waited: TimeInterval = 0) -> FolderPlan {
        var since: [PieceID: Date] = [:]
        if waited > 0 { _ = FolderPlan.make(state, inFolder: files, neededSince: &since, isFull: full, now: now) }
        return FolderPlan.make(state, inFolder: files, neededSince: &since, isFull: full, now: now.addingTimeInterval(waited))
    }

    func testASongGoesInOnlyWhileSomeoneNeedsIt() {
        var state = GroupState(me: member("a"))
        let song = song("a")
        state.me.songs = [song]
        state.me.have = [song.id]
        XCTAssertEqual(plan(state), FolderPlan(), "nobody else is there yet")

        state.others["b"] = member("b")
        let piece = PieceID(song: song.id, index: 0)
        XCTAssertEqual(plan(state).upload, [piece])

        let copy = FolderPiece(piece, from: "a")
        XCTAssertEqual(plan(state, [copy]), FolderPlan(), "it's there and still needed")

        state.others["b"]!.have = [song.id]
        XCTAssertEqual(plan(state, [copy]).delete, [copy], "everyone has it")
    }

    func testTheFolderNeverGoesOverItsLimit() {
        // Three phones add far too much at the same moment, without knowing of each other's files.
        let ids = ["a", "b", "c"]
        var members = Dictionary(uniqueKeysWithValues: ids.map { ($0, member($0)) })
        for id in ids {
            members[id]!.songs = (0..<60).map { song(id, size: ($0 % 5 + 1) * 7 * mb, age: Double($0)) }
            members[id]!.have = Set(members[id]!.songs.map(\.id))
        }
        var total = 0
        for id in ids {
            var state = GroupState(me: members[id]!)
            state.others = members.filter { $0.key != id }
            let songs = Dictionary(uniqueKeysWithValues: state.songs.map { ($0.id, $0) })
            let mine = plan(state).upload.reduce(0) { $0 + songs[$1.song]!.pieceLength($1.index) }
            XCTAssertGreaterThan(mine, 60 * mb)
            total += mine
        }
        XCTAssertLessThanOrEqual(total, 250 * mb)
    }

    func testANewSongTakesTheSpaceOfTheOldest() {
        var state = GroupState(me: member("a"))
        state.me.limitMB = 32
        state.others["b"] = member("b")
        let old = (0..<2).map { song("a", size: 8 * mb, age: 100 + Double($0)) }
        state.me.songs = old
        state.me.have = Set(old.map(\.id))
        let inFolder = Set(old.map { FolderPiece(PieceID(song: $0.id, index: 0), from: "a") })
        XCTAssertEqual(plan(state, inFolder), FolderPlan())

        let new = song("a", size: 8 * mb)
        state.me.songs.append(new)
        state.me.have.insert(new.id)
        let next = plan(state, inFolder)
        XCTAssertEqual(next.upload.map(\.song), [new.id])
        XCTAssertEqual(next.delete.map(\.piece.song), [old[1].id])
    }

    func testABigVideoPassesThroughASmallFolder() {
        var a = GroupState(me: member("a"))
        a.me.limitMB = 50
        a.others["b"] = member("b")
        let video = song("a", size: 700 * mb)
        a.me.songs = [video]
        a.me.have = [video.id]
        var files: Set<FolderPiece> = []
        var got: Set<Int> = []
        var rounds = 0
        while got.count < video.pieceCount, rounds < 200 {
            rounds += 1
            let step = plan(a, files)
            files.subtract(step.delete)
            files.formUnion(step.upload.map { FolderPiece($0, from: "a") })
            XCTAssertLessThanOrEqual(files.count * GroupSong.pieceSize, 50 * mb)
            got.formUnion(files.map(\.piece.index))
            a.others["b"]!.partly[video.id] = got
        }
        XCTAssertEqual(got.count, video.pieceCount)
    }

    func testABigVideoDoesNotHoldUpSongs() {
        var state = GroupState(me: member("a"))
        state.others["b"] = member("b")
        let songs = [song("a", size: 700 * mb, age: 0)] + (0..<10).map { song("a", age: 10 + Double($0)) }
        state.me.songs = songs
        state.me.have = Set(songs.map(\.id))
        XCTAssertEqual(Set(plan(state).upload.prefix(14).map(\.song)).count, 11)
    }

    func testSomeoneAwayForLongDoesNotFillTheFolderAndGetsEverythingOnceBack() {
        var state = GroupState(me: member("a"))
        let song = song("a")
        state.me.songs = [song]
        state.me.have = [song.id]
        state.others["b"] = member("b", seen: 8 * 86400)
        let copy = FolderPiece(PieceID(song: song.id, index: 0), from: "a")
        XCTAssertEqual(plan(state, [copy]).delete, [copy])
        state.others["b"]!.seenAt = now
        XCTAssertEqual(plan(state).upload, [copy.piece])
    }

    func testAnotherPhoneStepsInWhenTheAdderIsOff() {
        let song = song("a")
        var adder = member("a")
        adder.songs = [song]
        adder.have = [song.id]
        var state = GroupState(me: member("b"))
        state.me.have = [song.id]
        state.others = ["a": adder, "c": member("c")]
        XCTAssertEqual(plan(state).upload, [], "the adder goes first")
        XCTAssertEqual(plan(state, waited: 61).upload.map(\.song), [song.id])

        // Both put it in after all: one copy goes again.
        let piece = PieceID(song: song.id, index: 0)
        let both: Set = [FolderPiece(piece, from: "a"), FolderPiece(piece, from: "b")]
        XCTAssertEqual(plan(state, both).delete, [FolderPiece(piece, from: "b")])
    }

    func testARemovedSongLeavesAndAnUnknownOneStays() {
        var state = GroupState(me: member("a"))
        let song = song("b")
        state.others["b"] = member("b")
        state.others["b"]!.songs = [song]
        let copy = FolderPiece(PieceID(song: song.id, index: 0), from: "b")
        XCTAssertEqual(plan(state, [copy]).fetch, [copy])
        state.me.removed = [song.id]
        XCTAssertEqual(plan(state, [copy]).delete, [copy])
        XCTAssertTrue(state.songs.isEmpty)
        let unknown = FolderPiece(PieceID(song: UUID(), index: 0), from: "b")
        XCTAssertEqual(plan(state, [unknown]), FolderPlan())
    }

    func testNothingGoesInWhenItsFull() {
        var state = GroupState(me: member("a"))
        state.others["b"] = member("b")
        let song = song("a")
        state.me.songs = [song]
        state.me.have = [song.id]
        XCTAssertEqual(plan(state, full: true), FolderPlan())
    }

    func testEveryoneAgreesOnTheKeyAndTheLimit() {
        var a = member("a", joined: 5), b = member("b", joined: 2)
        a.limitMB = 100
        a.limitSetAt = now
        b.limitMB = 500
        b.limitSetAt = now.addingTimeInterval(-10)
        let one = GroupState(me: a, others: ["b": b]), two = GroupState(me: b, others: ["a": a])
        XCTAssertEqual(one.key, b.key)
        XCTAssertEqual(two.key, b.key)
        XCTAssertEqual(one.limitMB, 100)
        XCTAssertEqual(two.limitMB, 100)
    }

    func testNamesAndListsSurviveTheTrip() throws {
        let piece = FolderPiece(PieceID(song: UUID(), index: 12), from: UUID().uuidString)
        XCTAssertEqual(FolderPiece(name: piece.name), piece)
        XCTAssertNil(FolderPiece(name: "holiday.jpg"))
        XCTAssertEqual(Set((0..<300).map { PieceID(song: piece.piece.song, index: $0).direct }).count, 300)

        var file = member("a")
        let song = song("a", size: 20 * mb)
        file.songs = [song]
        file.partly = [song.id: [0, 2]]
        file.arrivals[song.id] = Arrival(at: now, way: .folder, wake: .text, wokeAt: now, listedAt: now, wasLocked: true)
        XCTAssertEqual(try JSONDecoder().decode(MemberFile.self, from: JSONEncoder().encode(file)), file)
    }

    func testWaitsAreCountedFromTheRightMoment() {
        let song = song("a", age: 1000)
        func arrival(_ wake: Arrival.Wake, woke: TimeInterval) -> Arrival {
            Arrival(at: now, way: .folder, wake: wake, wokeAt: now.addingTimeInterval(-woke), listedAt: now, wasLocked: true)
        }
        XCTAssertEqual(WaitSummary.wait(arrival(.opened, woke: 20), song: song, texted: nil), 20)
        XCTAssertEqual(WaitSummary.wait(arrival(.opened, woke: 5000), song: song, texted: nil), 1000, "it was already open")
        XCTAssertEqual(WaitSummary.wait(arrival(.text, woke: 5), song: song, texted: now.addingTimeInterval(-8)), 8)
        XCTAssertEqual(WaitSummary.wait(arrival(.checkIn, woke: 5), song: song, texted: nil), 1000)

        var state = GroupState(me: member("a"))
        state.me.songs = [song]
        state.others["b"] = member("b")
        state.others["b"]!.arrivals[song.id] = arrival(.checkIn, woke: 5)
        let all = WaitSummary.all(state)
        XCTAssertEqual(all, [WaitSummary(wake: .checkIn, waits: [1000])])
        XCTAssertFalse(all[0].passes)
    }
}
