import Foundation
import Combine

// MARK: - Demo Mode (Debug)

private enum DemoMode {
    static var isEnabled: Bool {
        #if DEBUG
        // When launching via `simctl`, set env vars using the `SIMCTL_CHILD_` prefix:
        // `SIMCTL_CHILD_SUDOKU_DEMO_MODE=1 xcrun simctl launch ...`
        return ProcessInfo.processInfo.environment["SUDOKU_DEMO_MODE"] == "1"
        #else
        return false
        #endif
    }
}

/// Manages game transitions and the side effects associated with a completed game.
@MainActor
class GameManager: ObservableObject {
    @MainActor
    struct Dependencies {
        var nextPuzzle: (PuzzleCache.Request, Set<String>) async -> SudokuGame?
        var prefetch: (PuzzleCache.Request) -> Void
        var lookup: ((String) async -> FoundPuzzle?)?
        var sync: () -> Void = {}
        var authenticate: () -> Void
        var recordStart: (GameViewModel) -> Void
        var recordResult: (String, Bool, TimeInterval?) -> Void
        var submitWin: (GameViewModel, GameStatistics) -> Void
        var submitResult: (GameViewModel, Bool) -> Void
        var sleep: (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }

        static var live: Dependencies {
            connected(cache: PuzzleCache(index: GameHistoryManager.shared.index), gameCenter: .shared, history: .shared, telemetry: .shared, posthog: .shared)
        }

        static func connected(cache: PuzzleCache, gameCenter: GameCenterManager,
                              history: GameHistoryManager, telemetry: TelemetryService,
                              posthog: PostHogService = .shared, api: PuzzleAPIService = .shared) -> Dependencies {
            Dependencies(
                nextPuzzle: { await cache.getPuzzle($0, excluding: $1) },
                prefetch: { cache.prefetch($0, excluding: Set(history.puzzles.keys)) },
                lookup: { await api.lookup($0) },
                sync: { Task { await api.sync(history.index) } },
                authenticate: { gameCenter.authenticate() },
                recordStart: { game in
                    let record = history.recordStart(of: game)
                    _ = posthog.captureGameStarted(puzzleHash: record.puzzleHash, difficulty: game.difficulty.rawValue)
                },
                recordResult: { history.recordResult(puzzleHash: $0, won: $1, time: $2) },
                submitWin: { game, statistics in
                    let center = gameCenter
                    center.submitScore(time: game.elapsedTime, difficulty: game.difficulty)
                    center.submitWinStreak(statistics.currentStreak)
                    center.checkAchievements(difficulty: game.difficulty, time: game.elapsedTime,
                                             mistakes: game.mistakes, currentStreak: statistics.currentStreak,
                                             totalWins: statistics.gamesWon)
                },
                submitResult: { game, won in
                    _ = telemetry.submitResult(game: game, won: won)
                    _ = posthog.captureGameCompleted(game: game, won: won)
                }
            )
        }

        /// Offline dependencies for previews, UI automation and unit tests.
        static var isolated: Dependencies {
            let cache = PuzzleCache(index: FoundPuzzleIndex(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    fetch: { _, _ in .offline }, register: { _ in nil })
            let puzzle = "530070000600195000098000060800060003400803001700020006060000280000419005000080079"
            return Dependencies(
                nextPuzzle: { request, previous in
                    if case .tier = request, !previous.contains(PuzzleRecord.generateHash(from: puzzle)) { return gameFromString(puzzle: puzzle) }
                    return await cache.getPuzzle(request, excluding: previous)
                },
                prefetch: { _ in }, authenticate: {}, recordStart: { _ in },
                recordResult: { _, _, _ in }, submitWin: { _, _ in }, submitResult: { _, _ in }
            )
        }
    }

    @Published var currentGame: GameViewModel? {
        didSet { applyGameSettings() }
    }
    @Published var statistics: GameStatistics
    @Published var settings: GameSettings {
        didSet { applyGameSettings() }
    }
    @Published var preferredNewGameRating: Float
    enum StartError: String, Identifiable {
        case rating = "Rating unavailable"
        case newPuzzle = "Couldn't find another puzzle at this difficulty"
        case replay = "Couldn't reopen this puzzle"
        var id: Self { self }
    }
    @Published var startError: StartError?
    @Published var gameState: GameState = .menu

    let historyManager: GameHistoryManager
    private let defaults: UserDefaults
    private let dependencies: Dependencies
    private let now: () -> Date
    private let statisticsKey = "sudoku_statistics"
    private let settingsKey = "sudoku_settings"
    private let preferredRatingKey = "sudoku_preferred_new_game_se"
    private let savedGameKey = "sudoku_saved_game"
    private var generationTask: Task<Void, Never>?
    private var automaticallyPaused = false
    #if DEBUG
    private var demoTask: Task<Void, Never>?
    #endif

    init(defaults: UserDefaults = .standard, dependencies: Dependencies? = nil,
         historyManager: GameHistoryManager? = nil, authenticateOnLaunch: Bool = true,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        let history = historyManager ?? GameHistoryManager(defaults: defaults)
        self.historyManager = history
        self.dependencies = dependencies ?? .connected(cache: PuzzleCache(index: history.index), gameCenter: .shared, history: history, telemetry: .shared, posthog: .shared)
        self.now = now
        self.preferredNewGameRating = (defaults.object(forKey: preferredRatingKey) as? NSNumber)?.floatValue ?? 3.0
        self.statistics = defaults.data(forKey: statisticsKey)
            .flatMap { try? JSONDecoder().decode(GameStatistics.self, from: $0) } ?? GameStatistics()
        self.settings = defaults.data(forKey: settingsKey)
            .flatMap { try? JSONDecoder().decode(GameSettings.self, from: $0) } ?? GameSettings()
        loadSavedGame()
        self.dependencies.sync()
        if authenticateOnLaunch && !DemoMode.isEnabled { self.dependencies.authenticate() }
        #if DEBUG
        if dependencies == nil { startDemoIfNeeded() }
        #endif
    }

    private func applyGameSettings() {
        currentGame?.configureMistakeLimit(enabled: settings.mistakeLimitEnabled, limit: settings.mistakeLimit)
        currentGame?.configureAutoClearNotes(enabled: settings.autoClearNotes)
    }

    @discardableResult
    func newGame(matching game: GameViewModel) -> Task<Void, Never> {
        newGame(.init(difficulty: game.difficulty, seRating: game.seRating), excluding: game.getPuzzleFingerprint())
    }

    @discardableResult
    func newGame(difficulty: Difficulty) -> Task<Void, Never> {
        newGame(.tier(difficulty))
    }

    @discardableResult
    func newGameWithSE(targetSE: Float) -> Task<Void, Never> {
        newGame(.rating(targetSE))
    }

    private func newGame(_ request: PuzzleCache.Request, excluding previous: String? = nil) -> Task<Void, Never> {
        generationTask?.cancel()
        let previousState = gameState
        currentGame?.pause()
        gameState = .loading
        let task = Task {
            var excluded = Set(historyManager.puzzles.keys)
            if let previous { excluded.insert(PuzzleRecord.generateHash(from: previous)) }
            let puzzle = await dependencies.nextPuzzle(request, excluded)
            guard !Task.isCancelled else { return }
            guard let puzzle, !historyManager.hasPlayed(puzzleString: puzzle.getPuzzleString()),
                  !excluded.contains(PuzzleRecord.generateHash(from: puzzle.getPuzzleString())) else {
                gameState = previousState == .lost ? .lost : .menu
                startError = .newPuzzle
                return
            }
            switch request {
            case .tier(let difficulty):
                start(puzzle, difficulty: difficulty)
            case .rating(let target):
                guard puzzle.getSeRating() == target else {
                    gameState = .menu
                    startError = .rating
                    return
                }
                preferredNewGameRating = target
                defaults.set(target, forKey: preferredRatingKey)
                start(puzzle, difficulty: DifficultyChoice(rating: target).difficulty)
            }
        }
        generationTask = task
        return task
    }

    func retryCurrentGame() {
        guard gameState == .lost, let game = currentGame else { return }
        generationTask?.cancel()
        let givens = game.getPuzzleFingerprint()
        if let puzzle = game.replayData.makeGame(puzzle: givens, difficulty: game.difficulty) {
            startReplay(puzzle, difficulty: game.difficulty)
        } else {
            replay(PuzzleRecord(puzzleString: givens, difficulty: game.difficulty))
        }
    }

    @discardableResult
    func replay(_ record: PuzzleRecord) -> Task<Void, Never> {
        generationTask?.cancel()
        currentGame?.pause()
        let key = record.puzzleHash
        let local = historyManager.index.entry(key)?.board
        let current = currentGame.flatMap { game in
            game.puzzleHash == key ? FoundPuzzle(givens: game.getPuzzleFingerprint(), difficulty: game.difficulty, data: game.replayData) : nil
        }
        gameState = .loading
        let task = Task {
            guard !Task.isCancelled else { return }
            let puzzle: SudokuGame?
            if let cached = local?.makeGame() ?? current?.makeGame() {
                puzzle = cached
            } else if let board = await dependencies.lookup?(key), board.hash == key {
                historyManager.index.remember(board, published: true)
                puzzle = board.makeGame()
            } else {
                puzzle = nil
            }
            guard !Task.isCancelled else { return }
            guard let puzzle else {
                gameState = .menu
                startError = .replay
                return
            }
            startReplay(puzzle, difficulty: record.difficulty)
        }
        generationTask = task
        return task
    }

    private func startReplay(_ puzzle: SudokuGame, difficulty: Difficulty) {
        start(puzzle, difficulty: difficulty)
        dependencies.prefetch(.init(difficulty: difficulty, seRating: puzzle.getSeRating()))
    }

    private func start(_ puzzle: SudokuGame, difficulty: Difficulty, imported: ImportedPuzzleData? = nil) {
        let game = GameViewModel(cachedGame: puzzle, difficulty: difficulty, now: now)
        game.configureMistakeLimit(enabled: settings.mistakeLimitEnabled, limit: settings.mistakeLimit)
        game.configureAutoClearNotes(enabled: settings.autoClearNotes)
        if settings.autoFillCandidates && imported?.isContinuing != true {
            game.fillAllCandidates()
        } else {
            game.clearAllCandidates()
        }
        if let imported, imported.isContinuing {
            for move in imported.playerMoves {
                game.applyImportedMove(row: move.index / 9, col: move.index % 9, value: move.digit)
            }
            for note in imported.playerNotes {
                game.applyImportedNotes(row: note.index / 9, col: note.index % 9, notes: note.notes)
            }
        }
        game.resetUndoHistory()
        currentGame = game
        automaticallyPaused = false
        gameState = .playing
        saveCurrentGame()
        dependencies.recordStart(game)
        dependencies.sync()
    }

    @discardableResult
    func loadSharedPuzzle(_ input: String) -> Task<Void, Never>? {
        openPuzzle(input, imported: nil)
    }

    @discardableResult
    func loadImportedPuzzle(_ data: ImportedPuzzleData) -> Task<Void, Never>? {
        openPuzzle(data.givensString, imported: data)
    }

    private func openPuzzle(_ input: String, imported: ImportedPuzzleData?) -> Task<Void, Never>? {
        guard PuzzleLink.extract(from: input) == input else { return nil }
        let index = historyManager.index
        let key = index.key(for: input)
        let local = index.entry(key)?.board
        func play(_ game: SudokuGame) {
            start(game, difficulty: Difficulty.from(game.getRatedDifficulty()), imported: imported)
        }
        generationTask?.cancel()
        if let game = local?.makeGame() {
            play(game)
            return nil
        }
        guard let lookup = dependencies.lookup else {
            if local == nil, input.count != 64, let game = Self.decodeNew(input) { play(game) }
            return nil
        }
        currentGame?.pause()
        gameState = .loading
        let task = Task {
            let game: SudokuGame?
            if let board = await lookup(key) {
                index.remember(board, published: true)
                game = board.makeGame()
            } else if local == nil, input.count != 64 {
                game = await Task.detached(priority: .userInitiated) { Self.decodeNew(input) }.value
            } else {
                game = nil
            }
            guard !Task.isCancelled else { return }
            if let game { play(game) } else {
                gameState = .menu
                startError = .replay
            }
        }
        generationTask = task
        return task
    }

    private nonisolated static func decodeNew(_ input: String) -> SudokuGame? {
        input.count == 8 ? gameFromShortCode(code: input) : gameFromString(puzzle: input)
    }

    func resumeGame() {
        guard let game = currentGame, !game.isComplete, !game.isGameOver else { return }
        automaticallyPaused = false
        game.resume()
        gameState = .playing
    }

    func pauseGame() {
        guard let game = currentGame, gameState == .playing else { return }
        game.pause()
        gameState = .paused
        saveCurrentGame()
    }

    func sceneBecameInactive() {
        guard gameState == .playing else { return }
        if let game = currentGame, game.isComplete || game.isGameOver {
            endGame(won: game.isComplete)
            return
        }
        pauseGame()
        automaticallyPaused = true
    }

    func sceneBecameActive() {
        dependencies.sync()
        guard automaticallyPaused else { return }
        resumeGame()
    }

    func endGame(won: Bool) {
        guard let game = currentGame, gameState == .playing || gameState == .paused,
              won ? game.isComplete : game.isGameOver else { return }
        game.pause()
        let time = game.elapsedTime
        if won {
            statistics.recordWin(difficulty: game.difficulty, time: time)
            gameState = .won
            dependencies.submitWin(game, statistics)
        } else {
            statistics.recordLoss(time: time)
            gameState = .lost
        }
        dependencies.submitResult(game, won)
        dependencies.recordResult(game.puzzleHash, won, won ? time : nil)
        dependencies.sync()
        saveStatistics()
        clearSavedGame()
    }

    func returnToMenu() {
        generationTask?.cancel()
        currentGame?.pause()
        saveCurrentGame()
        automaticallyPaused = false
        gameState = .menu
    }

    func quitGame() {
        generationTask?.cancel()
        clearSavedGame()
        currentGame = nil
        automaticallyPaused = false
        gameState = .menu
    }

    private func saveStatistics() {
        if let data = try? JSONEncoder().encode(statistics) { defaults.set(data, forKey: statisticsKey) }
    }

    func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: settingsKey) }
    }

    func saveCurrentGame() {
        guard let game = currentGame, gameState != .won, gameState != .lost else { return }
        defaults.set(game.serialize(), forKey: savedGameKey)
    }

    private func loadSavedGame() {
        guard let json = defaults.string(forKey: savedGameKey) else { return }
        currentGame = GameViewModel.deserialize(json, now: now)
        applyGameSettings()
        if let game = currentGame, game.isComplete || game.isGameOver {
            gameState = .playing
            endGame(won: game.isComplete)
        }
    }

    private func clearSavedGame() { defaults.removeObject(forKey: savedGameKey) }

    func resetStatistics() {
        statistics = GameStatistics()
        saveStatistics()
    }

    func unlockEasterEgg() {
        statistics.activateEasterEgg()
        saveStatistics()
    }

    var hasSavedGame: Bool {
        guard let game = currentGame else { return false }
        return !game.isComplete && !game.isGameOver
    }

    // MARK: - Demo Mode (Debug)

    #if DEBUG
    @discardableResult
    func startDemoIfNeeded(enabled: Bool? = nil) -> Task<Void, Never>? {
        guard enabled ?? DemoMode.isEnabled else { return nil }

        // Make demo recordings predictable and free of modals.
        clearSavedGame()
        currentGame = nil
        gameState = .menu

        // Settings that read well on video.
        settings.theme = .light
        settings.hapticsEnabled = false
        settings.timerVisible = true
        settings.ghostHintsEnabled = true
        settings.highlightValidCells = true
        settings.highlightRelatedCells = true
        settings.highlightSameNumbers = true
        settings.autoFillCandidates = false // keep ghost hints visible by default
        settings.autoClearNotes = true
        settings.celebrationsEnabled = true
        settings.showErrorsImmediately = true
        saveSettings()

        demoTask?.cancel()
        demoTask = Task { [weak self] in
            await self?.runDemoSequence()
        }
        return demoTask
    }

    private func runDemoSequence() async {
        await newGame(difficulty: .beginner).value
        guard !Task.isCancelled, let game = currentGame else { return }

        func nap(_ seconds: Double) async {
            await dependencies.sleep(seconds)
        }

        // Give the UI a beat to settle.
        await nap(0.8)

        // Drive a short, varied sequence of actions.
        game.selectCell(row: 4, col: 4)
        await nap(0.5)

        for _ in 0..<4 {
            if Task.isCancelled { return }
            game.getHint()
            await nap(0.7)
            game.applyHint()
            await nap(0.5)
        }

        // Show notes features briefly.
        game.inputMode = .candidate
        await nap(0.4)
        game.fillAllCandidates()
        await nap(0.9)
        game.checkNotes()
        await nap(0.8)
        game.clearAllCandidates()
        await nap(0.5)
        game.inputMode = .normal

        // Undo/redo to show history.
        game.undo()
        await nap(0.5)
        game.redo()
        await nap(0.7)

        // Pause overlay.
        pauseGame()
        await nap(1.1)
        resumeGame()
        await nap(0.8)

        // Flip to high contrast for a moment.
        settings.theme = .highContrast
        saveSettings()
        await nap(1.0)

        // Finish by rapidly applying hints until complete (or we run out of time).
        let deadline = now().addingTimeInterval(9.0)
        while !Task.isCancelled, !game.isComplete, now() < deadline {
            game.getHint()
            game.applyHint()
            await nap(0.15)
        }
    }
    #endif
}
