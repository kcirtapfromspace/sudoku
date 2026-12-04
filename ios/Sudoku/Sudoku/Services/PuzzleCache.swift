import Foundation

/// Prepares one unseen catalog board per difficulty, generating only after a miss.
actor PuzzleCache {
    enum Request: Hashable {
        case tier(Difficulty)
        case rating(Float)

        init(difficulty: Difficulty, seRating: Float) {
            self = DifficultyChoice.all.contains { $0.rating == seRating } ? .rating(seRating) : .tier(difficulty)
        }
    }

    private let index: FoundPuzzleIndex
    private let fetch: @Sendable (Request, Set<String>) async -> PuzzleAPIService.Selection
    private let register: @Sendable (FoundPuzzle) async -> PuzzleAPIService.Receipt?
    private let generate: @Sendable (Request) async -> SudokuGame
    private let reserves: @Sendable (Request) -> [FoundPuzzle]
    private var ready: [Request: FoundPuzzle] = [:]
    private var pending: [Request: Task<Bool, Never>] = [:]
    private var handedOut = Set<String>()

    init(index: FoundPuzzleIndex, fetch: @escaping @Sendable (Request, Set<String>) async -> PuzzleAPIService.Selection = {
        await PuzzleAPIService.shared.next($0, excluding: $1)
    }, register: @escaping @Sendable (FoundPuzzle) async -> PuzzleAPIService.Receipt? = {
        await PuzzleAPIService.shared.register($0)
    }, generate: @escaping @Sendable (Request) async -> SudokuGame = { request in
        await Task.detached(priority: .utility) {
            switch request {
            case .tier(let difficulty): return SudokuGame.newClassic(difficulty: difficulty.toGameDifficulty())
            case .rating(let target): return SudokuGame.newWithSeRating(targetSe: target)
            }
        }.value
    }, reserves: @escaping @Sendable (Request) -> [FoundPuzzle] = { StarterPuzzles.matching($0) }) {
        self.index = index
        self.fetch = fetch
        self.register = register
        self.generate = generate
        self.reserves = reserves
    }

    func getPuzzle(_ request: Request, excluding history: Set<String>) async -> SudokuGame? {
        var recheck = ready[request] != nil || pending[request] != nil
        while !Task.isCancelled {
            let excluded = history.union(handedOut)
            if var board = ready.removeValue(forKey: request) {
                guard !excluded.contains(board.hash) else { continue }
                if recheck {
                    // A warm board can outlive a win or a period without connectivity.
                    switch await fetch(request, excluded) {
                    case .found(let fresh):
                        board = fresh
                        index.remember(board, published: true)
                    case .exhausted:
                        guard await available(board, offline: false) else { continue }
                    case .offline:
                        break
                    }
                }
                guard !Task.isCancelled, !history.contains(board.hash), !handedOut.contains(board.hash),
                      index.entry(board.hash)?.solved != true, board.matches(request),
                      let game = board.makeGame() else { continue }
                handedOut.insert(board.hash)
                _ = prepare(request, excluding: history.union(handedOut))
                return game
            }
            recheck = pending[request] != nil
            if !(await prepare(request, excluding: excluded).value) { return nil }
        }
        return nil
    }

    @discardableResult
    nonisolated func prefetch(_ request: Request, excluding history: Set<String>) -> Task<Void, Never> {
        Task { await self.warm(request, excluding: history) }
    }

    private func warm(_ request: Request, excluding history: Set<String>) async {
        guard ready[request] == nil else { return }
        _ = await prepare(request, excluding: history.union(handedOut)).value
    }

    private func prepare(_ request: Request, excluding history: Set<String>) -> Task<Bool, Never> {
        if let task = pending[request] { return task }
        let task = Task {
            let board = await select(request, excluding: history)
            ready[request] = board
            pending[request] = nil
            return board != nil
        }
        pending[request] = task
        return task
    }

    private func select(_ request: Request, excluding history: Set<String>) async -> FoundPuzzle? {
        var checked = history
        var selection = await fetch(request, checked)
        while case .found(let board) = selection, checked.insert(board.hash).inserted {
            if board.matches(request), board.makeGame() != nil, index.entry(board.hash)?.solved != true {
                index.remember(board, published: true)
                return board
            }
            selection = await fetch(request, checked)
        }
        let offline: Bool
        if case .offline = selection { offline = true } else { offline = false }
        let local = index.entries.filter { !$0.solved && (offline || !$0.published) && $0.board.matches(request) }
        for board in local.map(\.board) + reserves(request) {
            guard checked.insert(board.hash).inserted, board.makeGame() != nil else { continue }
            if await available(board, offline: offline) { return board }
        }
        for _ in 0..<6 {
            let game = await generate(request)
            let board = FoundPuzzle(engine: game, difficulty: Difficulty.from(game.getRatedDifficulty()))
            index.remember(board)
            guard checked.insert(board.hash).inserted else { continue }
            let isAvailable = await available(board, offline: offline)
            if board.matches(request), isAvailable { return board }
        }
        return nil
    }

    private func available(_ board: FoundPuzzle, offline: Bool) async -> Bool {
        guard index.entry(board.hash)?.solved != true else { return false }
        index.remember(board)
        if !offline, let receipt = await register(board) {
            index.remember(board, published: true, solved: receipt.solved)
            return !receipt.solved
        }
        return true
    }
}
