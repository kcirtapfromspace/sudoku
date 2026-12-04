import Foundation

struct FoundPuzzle: Codable, Equatable {
    let hash: String
    let givens: String
    let solution: String?
    let difficulty: Difficulty
    let rating: Float?
    var shortCode: String?

    enum CodingKeys: String, CodingKey {
        case hash, givens, solution, difficulty, rating
        case shortCode = "short_code"
    }

    init(givens: String, difficulty: Difficulty, data: PuzzleReplayData?, shortCode: String? = nil) {
        self.givens = givens.replacingOccurrences(of: "0", with: ".")
        hash = PuzzleRecord.generateHash(from: givens)
        self.difficulty = difficulty
        solution = data?.solution
        rating = data?.seRating
        self.shortCode = shortCode
    }

    init(engine: SudokuGame, difficulty: Difficulty) {
        self.init(givens: engine.getPuzzleString(), difficulty: difficulty, data: PuzzleReplayData(engine: engine), shortCode: engine.getShortCode())
    }

    func makeGame() -> SudokuGame? {
        guard let solution, let rating, rating.isFinite, rating > 0,
              hash == PuzzleRecord.generateHash(from: givens) else { return nil }
        return PuzzleReplayData(solution: solution, seRating: rating).makeGame(puzzle: givens, difficulty: difficulty)
    }

    func matches(_ request: PuzzleCache.Request) -> Bool {
        switch request {
        case .tier(let tier): return difficulty == tier
        case .rating(let target): return rating == target
        }
    }
}

/// One offline copy per canonical key. A pending entry is also the durable
/// outbox, so a crash or an offline start cannot lose a discovery.
final class FoundPuzzleIndex: @unchecked Sendable {
    struct Entry: Codable {
        let board: FoundPuzzle
        let published: Bool
        let solved: Bool
    }

    private let defaults: UserDefaults
    private let prefix = "sudoku_found_board_"
    private static let lock = NSLock()

    init(defaults: UserDefaults) { self.defaults = defaults }

    func entry(_ hash: String) -> Entry? {
        defaults.data(forKey: prefix + hash).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
    }

    func key(for input: String) -> String {
        if input.count == 64 { return input.lowercased() }
        if input.count == 8 { return defaults.string(forKey: "sudoku_found_code_" + input) ?? input }
        return PuzzleRecord.generateHash(from: input)
    }

    var entries: [Entry] {
        defaults.dictionaryRepresentation().compactMap { key, data in
            guard key.hasPrefix(prefix), let data = data as? Data else { return nil }
            return try? JSONDecoder().decode(Entry.self, from: data)
        }
    }

    func remember(_ board: FoundPuzzle, published: Bool = false, solved: Bool = false) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let old = entry(board.hash)
        var payload: FoundPuzzle
        if let existing = old?.board, existing.solution != nil,
           existing == board || board.solution == nil || existing.makeGame() != nil {
            payload = existing
        } else {
            payload = board
        }
        payload.shortCode = old?.board.shortCode ?? board.shortCode
        if let code = payload.shortCode { defaults.set(board.hash, forKey: "sudoku_found_code_" + code) }
        let won = solved || old?.solved == true
        let alreadyPublished = old?.published == true && old?.board == payload && old?.solved == won
        let acknowledged = published && payload == board && (!won || solved)
        let synced = alreadyPublished || acknowledged
        if old?.board == payload, old?.published == synced, old?.solved == won { return }
        let entry = Entry(board: payload, published: synced, solved: won)
        if let data = try? JSONEncoder().encode(entry) { defaults.set(data, forKey: prefix + board.hash) }
    }
}
