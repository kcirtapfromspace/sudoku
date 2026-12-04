import Foundation

/// Keeps one unplayed game ready per requested difficulty.
actor PuzzleCache {
    static let shared = PuzzleCache()

    enum Request: Hashable {
        case tier(Difficulty)
        case rating(Float)

        init(difficulty: Difficulty, seRating: Float) {
            self = DifficultyChoice.all.contains { $0.rating == seRating } ? .rating(seRating) : .tier(difficulty)
        }
    }

    private var ready: [Request: SudokuGame] = [:]
    private var pending: [Request: Task<Void, Never>] = [:]

    private let fetch: @Sendable (Difficulty) async -> SudokuGame?
    private let generate: @Sendable (Difficulty) async -> SudokuGame
    private let generateSE: @Sendable (Float) async -> SudokuGame
    private let starter: @Sendable (Difficulty) -> SudokuGame?

    init(fetch: @escaping @Sendable (Difficulty) async -> SudokuGame? = {
        await PuzzleAPIService.shared.fetchPuzzle(difficulty: $0)
    }, generate: @escaping @Sendable (Difficulty) async -> SudokuGame = { difficulty in
        await Task.detached(priority: .utility) {
            SudokuGame.newClassic(difficulty: difficulty.toGameDifficulty())
        }.value
    }, generateSE: @escaping @Sendable (Float) async -> SudokuGame = { target in
        await Task.detached(priority: .utility) {
            SudokuGame.newWithSeRating(targetSe: target)
        }.value
    }, starter: @escaping @Sendable (Difficulty) -> SudokuGame? = { StarterPuzzles.next(for: $0) }) {
        self.fetch = fetch
        self.generate = generate
        self.generateSE = generateSE
        self.starter = starter
    }

    func getPuzzle(difficulty: Difficulty) async -> SudokuGame {
        await getPuzzle(.tier(difficulty))
    }

    func getPuzzle(targetSE: Float) async -> SudokuGame {
        await getPuzzle(.rating(targetSE))
    }

    func getPuzzle(_ request: Request) async -> SudokuGame {
        while true {
            if let game = ready.removeValue(forKey: request) {
                _ = prepare(request)
                return game
            }
            let task = prepare(request)
            switch request {
            case .rating(let target):
                if let game = StarterPuzzles.next(rating: target) { return game }
            case .tier(let difficulty):
                if let game = starter(difficulty) { return game }
            }
            // Multiple callers can join a warmup, but only one takes each mutable game.
            await task.value
        }
    }

    /// A cold reserve can have just one board at a rating. Give the background
    /// generator a chance to supply another before drawing from that reserve again.
    func getPuzzle(_ request: Request, excluding previous: String?) async -> SudokuGame? {
        let first = await getPuzzle(request)
        guard let previous, first.getPuzzleString() == previous else { return first }
        for _ in 0..<3 {
            guard !Task.isCancelled else { return nil }
            await ensureCached(request)
            let next = await getPuzzle(request)
            if next.getPuzzleString() != previous { return next }
        }
        return nil
    }

    func ensureCached(_ request: Request) async {
        guard ready[request] == nil else { return }
        await prepare(request).value
    }

    private func prepare(_ request: Request) -> Task<Void, Never> {
        if let task = pending[request] { return task }
        let task = Task {
            switch request {
            case .rating(let target):
                let game = await generateSE(target)
                ready[request] = game.getSeRating() == target ? game : StarterPuzzles.next(rating: target) ?? game
            case .tier(let difficulty):
                if PuzzleAPIService.eligibleDifficulties.contains(difficulty),
                   let catalogGame = await fetch(difficulty) {
                    ready[request] = catalogGame
                } else {
                    let game = await generate(difficulty)
                    // The generator can return an easier tier when it exhausts its budget.
                    ready[request] = Difficulty.from(game.getRatedDifficulty()) == difficulty
                        ? game : starter(difficulty) ?? game
                }
            }
            pending[request] = nil
        }
        pending[request] = task
        return task
    }

    @discardableResult
    nonisolated func prefetch(_ request: Request) -> Task<Void, Never> {
        Task { await ensureCached(request) }
    }
}
