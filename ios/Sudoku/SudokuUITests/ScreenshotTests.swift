import XCTest

/// Captures only after asserting each important screen/interaction.
final class ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private let puzzle = "530070000600195000098000060800060003400803001700020006060000280000419005000080079"
    private let almostComplete = "034678912672195348198342567859761423426853791713924856961537284287419635345286179"

    private var hintReferences: XCUIElementQuery {
        // SwiftUI exposes Link as a button on older iOS runtimes.
        app.descendants(matching: .any).matching(identifier: "HintReference")
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
    }

    private func launch(puzzle: String? = nil, reset: Bool = true) {
        app.launchArguments = ["--ui-testing"]
        if reset { app.launchArguments.append("--reset-state") }
        if let puzzle { app.launchArguments += ["--puzzle", puzzle] }
        app.launch()
    }

    func testHardwareKeyboardEditsSelectedCell() {
        launch(puzzle: puzzle)
        let cell = app.buttons["Cell_0_2"]
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        cell.tap()
        app.typeKey("4", modifierFlags: [])
        XCTAssertEqual(cell.value as? String, "4")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(cell.value as? String, "Empty")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(cell.value as? String, "4")
        app.typeKey("0", modifierFlags: [])
        XCTAssertEqual(cell.value as? String, "Empty")
    }

    func testPlaceThePreviewedHintCompletesThePuzzle() {
        launch(puzzle: almostComplete)
        let hint = app.buttons["Hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 10))
        hint.tap()
        let placement = app.buttons["HintAction"]
        XCTAssertTrue(placement.waitForExistence(timeout: 5))
        XCTAssertEqual(placement.label, "Place 5")
        placement.tap()
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 10))
    }

    func testDigitWalkthroughShowsOrderedDeductionsAndDismissesBackToHint() {
        launch(puzzle: "8...5......36....5.75.9.2...5...7.......457.....1..53.5.1....68..85...1..9....45.")
        XCTAssertTrue(app.buttons["Hint"].waitForExistence(timeout: 10))
        let originalBoard = puzzleGridFrame
        app.buttons["Hint"].tap()
        app.buttons["ShowDigitWalkthrough"].tap()
        let progress = app.staticTexts["Deduction 1 of 26"]
        XCTAssertTrue(progress.waitForExistence(timeout: 30))
        XCTAssertEqual(puzzleGridFrame, originalBoard)
        app.buttons["Explain this deduction"].tap()
        XCTAssertTrue(app.buttons["Next proof step"].exists)
        app.buttons["Next deduction"].tap()
        XCTAssertTrue(app.staticTexts["Deduction 2 of 26"].exists)
        XCTAssertTrue(app.staticTexts["Rule out 9 in r2c7"].exists)
        XCTAssertEqual(puzzleGridFrame, originalBoard)
        app.buttons["Previous deduction"].tap()
        XCTAssertTrue(progress.exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["ShowDigitWalkthrough"].exists)
        XCTAssertEqual(puzzleGridFrame, originalBoard)
    }

    func testRatingShowsLogicalAndSearchPositionsOnAReadOnlyBoard() {
        launch(puzzle: "8..........36...7..7..9.2...5...7.......457.....1...3...1....68..85...1..9....4..")
        let original = app.buttons["Cell_0_1"].value as? String
        app.buttons["PuzzleRating"].tap()
        app.buttons["Show the hardest step"].tap()
        XCTAssertTrue(app.staticTexts["Hardest logical step"].waitForExistence(timeout: 90))
        app.buttons["Show search position"].tap()
        XCTAssertTrue(app.staticTexts["First use of search"].exists)
        XCTAssertTrue(app.staticTexts["Backtracking · SE 11.0"].exists)
        app.buttons["Show hardest logical step"].tap()
        app.buttons["Done"].tap()
        XCTAssertEqual(app.buttons["Cell_0_1"].value as? String, original)
    }

    func testLibraryReplayAndRetryOpenTheOriginalBoard() {
        launch(puzzle: puzzle)
        let cell = app.buttons["Cell_0_2"]
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        cell.tap()
        app.buttons["Digit4"].tap()
        app.buttons["Pause"].tap()
        app.buttons["Save & Exit"].tap()
        app.buttons["Progress"].tap()
        app.tabBars.buttons["Library"].tap()
        app.buttons["Replay puzzle"].tap()
        XCTAssertTrue(cell.waitForExistence(timeout: 5))
        XCTAssertEqual(cell.value as? String, "Empty")
        XCTAssertEqual(app.buttons["Cell_0_0"].value as? String, "5. Given")

        for action in ["Try Again", "New Game"] {
            cell.tap()
            for digit in [1, 2, 3] { app.buttons["Digit\(digit)"].tap() }
            XCTAssertTrue(app.buttons[action].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["New Game"].exists)
            app.buttons[action].tap()
            XCTAssertTrue(cell.waitForExistence(timeout: 10))
            if action == "Try Again" {
                XCTAssertEqual(cell.value as? String, "Empty")
                XCTAssertEqual(app.buttons["Cell_0_0"].value as? String, "5. Given")
            } else {
                let unchanged = puzzle.enumerated().allSatisfy { index, digit in
                    let value = app.buttons["Cell_\(index / 9)_\(index % 9)"].value as? String
                    return value == (digit == "0" ? "Empty" : "\(digit). Given")
                }
                XCTAssertFalse(unchanged)
            }
        }
    }

    func testCaptureAllScreenshots() {
        launch(puzzle: puzzle)
        XCTAssertTrue(app.buttons["Cell_0_2"].waitForExistence(timeout: 10))
        capture("Gameplay Portrait")
        app.buttons["Cell_0_2"].tap()
        app.buttons["NotesMode"].tap()
        app.buttons["Digit2"].tap()
        XCTAssertTrue((app.buttons["Cell_0_2"].value as? String)?.contains("Notes 2") == true)
        capture("Manual Notes")
        app.buttons["SharePuzzle"].tap()
        XCTAssertTrue(app.staticTexts["Share This Puzzle"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue((app.buttons["Cell_0_2"].value as? String)?.contains("Notes 2") == true)
        app.buttons["Pause"].tap()
        XCTAssertTrue(app.buttons["Resume"].waitForExistence(timeout: 5))
        let hiddenBoard = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == NO"), object: app.buttons["Cell_0_2"])
        XCTAssertEqual(XCTWaiter.wait(for: [hiddenBoard], timeout: 5), .completed, app.debugDescription)
        XCTAssertFalse(app.buttons["Digit2"].exists)
        capture("Paused")
        app.buttons["Save & Exit"].tap()
        app.terminate()
        launch(reset: false)
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 10))
        app.buttons["Continue"].tap()
        XCTAssertTrue((app.buttons["Cell_0_2"].value as? String)?.contains("Notes 2") == true)
        app.buttons["Cell_0_2"].tap()
        app.buttons["KeypadErase"].tap()
        XCTAssertEqual(app.buttons["Cell_0_2"].value as? String, "Empty")
        app.buttons["Undo"].tap()
        XCTAssertTrue((app.buttons["Cell_0_2"].value as? String)?.contains("Notes 2") == true)
    }

    func testCaptureWinScreen() {
        launch(puzzle: almostComplete)
        XCTAssertTrue(app.buttons["Cell_0_0"].waitForExistence(timeout: 10))
        app.buttons["Cell_0_0"].tap()
        app.buttons["Digit5"].tap()
        let continueButton = app.buttons["Continue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 5))
        continueButton.tap()
        XCTAssertTrue(app.staticTexts["Game Stats"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["View Leaderboard"].exists)
        capture("Completed Game")
    }

    private var puzzleGridFrame: CGRect {
        let cells = app.descendants(matching: .any)
        return cells["Cell_0_0"].firstMatch.frame.union(cells["Cell_8_8"].firstMatch.frame)
    }

    func testHintKeepsPuzzleGridInPlace() {
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            launch(puzzle: puzzle)
            let keypad = app.buttons["Digit1"]
            XCTAssertTrue(keypad.waitForExistence(timeout: 10))
            let board = puzzleGridFrame
            app.buttons["Hint"].tap()
            let steps = app.buttons["Show steps"]
            XCTAssertTrue(steps.waitForExistence(timeout: 5))
            XCTAssertEqual(puzzleGridFrame, board, "Opening a hint moved the grid")
            steps.tap()
            XCTAssertEqual(puzzleGridFrame, board, "Showing evidence moved the grid")
            app.buttons["Dismiss hint"].tap()
            XCTAssertTrue(keypad.isHittable)
            XCTAssertEqual(puzzleGridFrame, board, "Dismissing a hint moved the grid")
            app.terminate()
        }
    }

    func testLandscapeKeepsNumberEntryAndHintsReachable() {
        launch(puzzle: puzzle)
        XCTAssertTrue(app.buttons["Digit1"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        for digit in 1...9 {
            let key = app.buttons["Digit\(digit)"]
            let reachable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == YES"), object: key)
            XCTAssertEqual(XCTWaiter.wait(for: [reachable], timeout: 5), .completed, "Digit \(digit) must remain reachable in landscape")
        }
        app.buttons["Cell_0_2"].tap()
        app.buttons["Digit4"].tap()
        XCTAssertEqual(app.buttons["Cell_0_2"].value as? String, "4")
        app.buttons["Hint"].tap()
        let showSteps = app.buttons["Show steps"]
        XCTAssertTrue(showSteps.waitForExistence(timeout: 5))
        XCTAssertEqual(hintReferences.count, 1)
        showSteps.tap()
        let progress = app.staticTexts["HintProgress"]
        XCTAssertTrue(progress.label.hasPrefix("Step 1 of "))
        let first = app.staticTexts["HintExplanation"].label
        app.buttons["Next step"].tap()
        XCTAssertTrue(progress.label.hasPrefix("Step 2 of "))
        XCTAssertNotEqual(app.staticTexts["HintExplanation"].label, first)
        capture("Gameplay Landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(progress.label.hasPrefix("Step 2 of "))
        app.buttons["Back"].tap()
        XCTAssertEqual(app.staticTexts["HintExplanation"].label, first)
        capture("Gameplay Portrait With Hint")
        app.buttons["Dismiss hint"].tap()
        XCTAssertTrue(app.buttons["Digit4"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["Cell_0_2"].value as? String, "4")
    }

    func testHintScrollsToReferenceAtAccessibilityTextSize() {
        app.launchArguments = ["--ui-testing", "--reset-state", "--puzzle", puzzle,
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        let hint = app.buttons["Hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 10))
        hint.tap()
        let scroll = app.scrollViews["HintScroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        let showSteps = app.buttons["Show steps"]
        for _ in 0..<8 where !showSteps.isHittable { scroll.swipeUp() }
        showSteps.tap()
        let text = app.staticTexts["HintExplanation"]
        XCTAssertTrue(text.label.contains("That leaves"))
        let reference = hintReferences.firstMatch
        // A landscape phone must scroll. A tablet can fit the whole explanation.
        if app.frame.height < 500 {
            XCTAssertFalse(reference.isHittable)
        }
        for _ in 0..<12 where !reference.isHittable { scroll.swipeUp() }
        XCTAssertTrue(reference.isHittable)
        XCTAssertEqual(hintReferences.count, 1)
    }

    func testMenuSettingsAndStatisticsScreens() {
        launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.switches["Mistake Limit"].waitForExistence(timeout: 5))
        capture("Settings")
        app.buttons["Done"].tap()
        app.buttons["Progress"].tap()
        XCTAssertTrue(app.navigationBars["Statistics"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Games Played"].exists)
        capture("Statistics")
    }

    @available(iOS 16.4, *)
    func testSharedLinkOpensPuzzleAndQuitRequiresConfirmation() {
        launch()
        app.launchArguments = ["--ui-testing"]
        app.open(URL(string: "https://ukodus.now/play/?p=invalid")!)
        XCTAssertTrue(app.buttons["New Game"].waitForExistence(timeout: 5))
        app.open(URL(string: "https://ukodus.now/play/?p=" + puzzle)!)
        XCTAssertTrue(app.buttons["Cell_0_2"].waitForExistence(timeout: 10))
        app.buttons["Cell_0_2"].tap()
        app.buttons["Digit4"].tap()
        XCTAssertEqual(app.buttons["Cell_0_2"].value as? String, "4")
        app.buttons["Pause"].tap()
        app.buttons["Quit Game"].tap()
        XCTAssertTrue(app.buttons["Quit"].waitForExistence(timeout: 5))
        app.staticTexts["PAUSED"].tap()
        XCTAssertFalse(app.buttons["Quit"].exists)
        XCTAssertTrue(app.buttons["Resume"].exists)
        app.buttons["Resume"].tap()
        XCTAssertEqual(app.buttons["Cell_0_2"].value as? String, "4")
        app.buttons["Pause"].tap()
        app.buttons["Quit Game"].tap()
        app.buttons["Quit"].tap()
        XCTAssertTrue(app.buttons["New Game"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Continue"].exists)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
