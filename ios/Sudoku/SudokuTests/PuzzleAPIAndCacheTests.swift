import XCTest
@testable import Sudoku

final class PuzzleAPIAndCacheTests: XCTestCase {
    func testBundledReserveIsUniqueRatedAndRotatesAcrossColdStarts() throws {
        let defaults = ServiceFixtures.defaults()
        var all = Set<String>()
        for difficulty in [Difficulty.hard, .expert, .master, .extreme] {
            let choices = try XCTUnwrap(StarterPuzzles.boards[difficulty.rawValue])
            XCTAssertGreaterThanOrEqual(choices.count, 8)
            if difficulty == .extreme {
                XCTAssertTrue(choices.contains { $0.rating == 11 })
            }
            var cycle: [String] = []
            for _ in choices {
                let game = try XCTUnwrap(StarterPuzzles.next(for: difficulty, defaults: defaults))
                let board = game.getPuzzleString()
                guard case .valid = validatePuzzleString(puzzle: board) else { return XCTFail("Invalid starter") }
                let solved = try XCTUnwrap(gameFromString(puzzle: board))
                XCTAssertEqual(solved.getRatedDifficulty(), difficulty.toGameDifficulty())
                XCTAssertEqual(game.getSeRating(), solved.getSeRating())
                for i in 0..<81 {
                    let row = UInt8(i / 9), col = UInt8(i % 9)
                    XCTAssertEqual(game.getSolutionValue(row: row, col: col), solved.getSolutionValue(row: row, col: col))
                }
                XCTAssertTrue(all.insert(board).inserted)
                cycle.append(board)
            }
            XCTAssertEqual(StarterPuzzles.next(for: difficulty, defaults: defaults)?.getPuzzleString(), cycle.first)
        }
        XCTAssertNil(StarterPuzzles.next(for: .easy, defaults: defaults))
    }

    func testSelectionPagesPastSeenBoardsAndRestoresByHash() async throws {
        let boards = StarterPuzzles.matching(.tier(.hard))
        let seen = boards[0], next = boards[1]
        let page1 = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(repeating: seen, count: 32)))
        let page2 = try JSONSerialization.jsonObject(with: JSONEncoder().encode([next]))
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(next))
        let session = ServiceURLProtocol.session { request in
            if request.url?.lastPathComponent == next.hash { return try ServiceFixtures.response(request, body: payload) }
            XCTAssertEqual(request.url?.path, "/api/v1/catalog/unsolved")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertTrue(items.contains(URLQueryItem(name: "difficulty", value: "Hard")))
            return try ServiceFixtures.response(request, body: items.contains(URLQueryItem(name: "after", value: seen.hash)) ? page2 : page1)
        }
        let api = PuzzleAPIService(session: session, defaults: ServiceFixtures.defaults())
        guard case .found(let selected) = await api.next(.tier(.hard), excluding: [seen.hash]) else { return XCTFail() }
        XCTAssertEqual(selected, next)
        let restored = await api.lookup(next.hash)
        XCTAssertEqual(restored, next)
    }

    func testCatalogPrecedesGenerationAndDedupIncludesAbandonedGames() async throws {
        let boards = StarterPuzzles.matching(.tier(.expert))
        let seen = Set(boards.prefix(2).map(\.hash))
        let cache = PuzzleCache(index: FoundPuzzleIndex(defaults: ServiceFixtures.defaults()), fetch: { _, history in
            XCTAssertTrue(seen.isSubset(of: history))
            return .found(boards.first { !history.contains($0.hash) }!)
        }, register: { _ in XCTFail(); return nil }, generate: { _ in XCTFail(); return ServiceFixtures.game() })
        async let a = cache.getPuzzle(.tier(.expert), excluding: seen)
        async let b = cache.getPuzzle(.tier(.expert), excluding: seen)
        let (first, second) = await (a, b)
        let keys = Set([first, second].compactMap { $0.map { PuzzleRecord.generateHash(from: $0.getPuzzleString()) } })
        XCTAssertEqual(keys.count, 2)
        XCTAssertTrue(keys.isDisjoint(with: seen))
    }

    func testOfflineReserveAndGeneratedDuplicatesRespectHistoryAndGlobalWins() async throws {
        let boards = StarterPuzzles.matching(.tier(.hard))
        let store = FoundPuzzleIndex(defaults: ServiceFixtures.defaults())
        store.remember(boards[0], solved: true)
        let cache = PuzzleCache(index: store, fetch: { _, _ in .exhausted }, register: { board in
            .init(created: false, solved: board.hash == boards[1].hash)
        }, generate: { _ in boards[2].makeGame()! }, reserves: { _ in Array(boards.prefix(2)) })
        let next = await cache.getPuzzle(.tier(.hard), excluding: [])
        XCTAssertEqual(next?.getPuzzleString(), boards[2].givens)
        let exhausted = await cache.getPuzzle(.tier(.hard), excluding: [boards[2].hash])
        XCTAssertNil(exhausted)
        let offline = PuzzleCache(index: store, fetch: { _, _ in .offline }, register: { _ in XCTFail(); return nil },
                                  generate: { _ in boards[2].makeGame()! }, reserves: { _ in [] })
        let local = await offline.getPuzzle(.tier(.hard), excluding: [])
        XCTAssertEqual(local?.getPuzzleString(), boards[2].givens)
    }

    func testWarmBoardIsRecheckedWhenAnotherPlayerWins() async {
        actor Catalog {
            var firstAlreadyWon = false
            func win() { firstAlreadyWon = true }
            func next(_ boards: [FoundPuzzle], excluding: Set<String>) -> PuzzleAPIService.Selection {
                let pool = firstAlreadyWon ? Array(boards.dropFirst()) : boards
                return pool.first { !excluding.contains($0.hash) }.map(PuzzleAPIService.Selection.found) ?? .exhausted
            }
        }
        let catalog = Catalog()
        let boards = StarterPuzzles.matching(.tier(.expert))
        let cache = PuzzleCache(index: FoundPuzzleIndex(defaults: ServiceFixtures.defaults()),
                                fetch: { _, seen in await catalog.next(boards, excluding: seen) })
        await cache.prefetch(.tier(.expert), excluding: []).value
        await catalog.win()
        let game = await cache.getPuzzle(.tier(.expert), excluding: [])
        XCTAssertEqual(game?.getPuzzleString(), boards[1].givens)
    }

    func testOfflineDiscoveryAndSubsequentWinSurviveRelaunchUntilAcknowledged() async {
        let defaults = ServiceFixtures.defaults()
        let index = FoundPuzzleIndex(defaults: defaults)
        let board = FoundPuzzle(engine: ServiceFixtures.game(), difficulty: .medium)
        index.remember(board)
        let offline = PuzzleAPIService(session: ServiceURLProtocol.session { _ in throw URLError(.notConnectedToInternet) })
        await offline.sync(index)
        let reopened = FoundPuzzleIndex(defaults: defaults)
        XCTAssertFalse(reopened.entry(board.hash)!.published)
        let live = PuzzleAPIService(session: ServiceURLProtocol.session { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            let won = request.url?.query == "won=true"
            return try ServiceFixtures.response(request, body: ["created": false, "solved": won])
        })
        await live.sync(reopened)
        XCTAssertTrue(reopened.entry(board.hash)!.published)
        index.remember(board, solved: true)
        // A response to a discovery that began before the win cannot acknowledge the win.
        index.remember(board, published: true)
        XCTAssertFalse(reopened.entry(board.hash)!.published)
        await live.sync(reopened)
        XCTAssertTrue(reopened.entry(board.hash)!.published)
        XCTAssertTrue(reopened.entry(board.hash)!.solved)
    }

    func testSyncFillsLegacyLibraryEntriesForOfflineReplay() async throws {
        let index = FoundPuzzleIndex(defaults: ServiceFixtures.defaults())
        let board = FoundPuzzle(engine: ServiceFixtures.game(), difficulty: .medium)
        index.remember(FoundPuzzle(givens: board.givens, difficulty: .medium, data: nil))
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(board))
        let api = PuzzleAPIService(session: ServiceURLProtocol.session { request in
            XCTAssertEqual(request.url?.lastPathComponent, board.hash)
            if request.httpMethod == "PUT" {
                return try ServiceFixtures.response(request, body: ["created": false, "solved": false])
            }
            return try ServiceFixtures.response(request, body: payload)
        })
        await api.sync(index)
        let entry = try XCTUnwrap(index.entry(board.hash))
        XCTAssertEqual(entry.board.makeGame()?.getPuzzleString(), board.givens)
        XCTAssertTrue(entry.published)
    }
}
