import Foundation

/// The engine has already solved and rated each board that reaches the library.
struct PuzzleReplayData: Codable {
    let solution: String
    let seRating: Float

    init(solution: String, seRating: Float) {
        self.solution = solution
        self.seRating = seRating
    }

    init(engine: SudokuGame) {
        solution = (0..<81).map { String(engine.getSolutionValue(row: UInt8($0 / 9), col: UInt8($0 % 9))) }.joined()
        seRating = engine.getSeRating()
    }

    func makeGame(puzzle: String, difficulty: Difficulty) -> SudokuGame? {
        guard puzzle.utf8.count == 81, solution.utf8.count == 81, seRating.isFinite, seRating > 0 else { return nil }
        var rows = Array(repeating: 0, count: 9), columns = rows, boxes = rows
        for (i, pair) in zip(puzzle.utf8, solution.utf8).enumerated() {
            let (given, digit) = pair
            guard (49...57).contains(digit), given == 46 || given == 48 || given == digit else { return nil }
            let bit = 1 << (digit - 49), row = i / 9, col = i % 9, box = row / 3 * 3 + col / 3
            guard (rows[row] | columns[col] | boxes[box]) & bit == 0 else { return nil }
            rows[row] |= bit
            columns[col] |= bit
            boxes[box] |= bit
        }
        return gameFromPregenerated(puzzleString: puzzle, solutionString: solution,
                                    difficulty: difficulty.rawValue, seRating: seRating)
    }
}

/// A record of a unique puzzle that has been played
struct PuzzleRecord: Codable, Identifiable {
    /// Unique identifier (SHA-256 hash of puzzle string)
    var id: String { puzzleHash }

    /// SHA-256 hash of the puzzle string (unique identifier)
    var puzzleHash: String

    /// 81-character puzzle string (givens as digits, empty as ".")
    var puzzleString: String?

    /// Difficulty level of the puzzle
    let difficulty: Difficulty

    /// Absent in library entries written before solutions were saved.
    var replayData: PuzzleReplayData?

    /// When this puzzle was first played
    var firstPlayedAt: Date

    /// When this puzzle was last played
    var lastPlayedAt: Date

    /// Number of times this puzzle has been played
    var playCount: Int

    /// Best completion time (nil if never won)
    var bestTime: TimeInterval?

    /// Number of wins on this puzzle
    var wins: Int

    /// Number of losses on this puzzle
    var losses: Int

    /// Whether this puzzle has been completed at least once
    var hasBeenSolved: Bool { wins > 0 }

    /// Create a new puzzle record
    init(puzzleString: String, difficulty: Difficulty, now: Date = Date()) {
        self.puzzleHash = Self.generateHash(from: puzzleString)
        self.puzzleString = puzzleString
        self.difficulty = difficulty
        self.firstPlayedAt = now
        self.lastPlayedAt = now
        self.playCount = 1
        self.bestTime = nil
        self.wins = 0
        self.losses = 0
    }

    /// Generate SHA-256 hash from puzzle string
    static func generateHash(from puzzleString: String) -> String {
        canonicalPuzzleHash(puzzleString: puzzleString.replacingOccurrences(of: "0", with: "."))
    }

    /// Record a game result
    mutating func recordResult(won: Bool, time: TimeInterval?, now: Date = Date()) {
        lastPlayedAt = now

        if won {
            wins += 1
            if let time = time {
                if let currentBest = bestTime {
                    bestTime = min(currentBest, time)
                } else {
                    bestTime = time
                }
            }
        } else {
            losses += 1
        }
    }
}

/// Statistics about the puzzle library
struct PuzzleLibraryStats: Codable {
    var totalPuzzles: Int = 0
    var solvedPuzzles: Int = 0
    var totalPlays: Int = 0

    var completionRate: Double {
        guard totalPuzzles > 0 else { return 0 }
        return Double(solvedPuzzles) / Double(totalPuzzles)
    }
}
