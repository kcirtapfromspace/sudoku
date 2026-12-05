import SwiftUI

struct GridView: View {
    @EnvironmentObject var gameManager: GameManager
    @ObservedObject var game: GameViewModel
    let size: CGFloat
    var forceShowErrors: Bool = false  // When true, forces errors to show even if setting is off

    private var cellSize: CGFloat { size / 9 }

    // Track wiggle animation state per cell
    @State private var wiggleProgress: [String: CGFloat] = [:]

    var body: some View {
        ZStack {
            // Background
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(uiColor: .systemBackground))

            // Cells
            VStack(spacing: 0) {
                ForEach(0..<9, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<9, id: \.self) { col in
                            CellView(
                                cell: game.cells[row][col],
                                isSelected: game.selectedCell?.row == row && game.selectedCell?.col == col,
                                isRelated: game.currentHint == nil && gameManager.settings.highlightRelatedCells && game.isRelated(to: (row, col)),
                                hasSameValue: game.currentHint == nil && gameManager.settings.highlightSameNumbers && game.hasSameValue(as: (row, col)),
                                isNakedSingle: game.currentHint == nil && gameManager.settings.highlightValidCells && game.isNakedSingle(row: row, col: col),
                                ghostCandidates: gameManager.settings.ghostHintsEnabled ? game.getValidCandidates(row: row, col: col) : [],
                                showGhosts: gameManager.settings.ghostHintsEnabled,
                                showErrors: forceShowErrors || gameManager.settings.showErrorsImmediately,
                                hintRole: game.hintCellRole(row: row, col: col),
                                hintDigits: game.hintDigits[row * 9 + col],
                                isHintElimination: game.isHintConclusion && game.currentHint?.value == nil,
                                highlightedNumber: game.selectedValue,
                                size: cellSize
                            )
                            .modifier(WiggleEffect(
                                progress: wiggleProgress["\(row)-\(col)"] ?? 0
                            ))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                game.selectCell(row: row, col: col)
                                hapticFeedback(.light)
                            }
                            .onLongPressGesture(minimumDuration: 0.5) {
                                // Long press enters temporary note mode
                                game.selectCell(row: row, col: col)
                                game.enterTemporaryNoteMode()
                                hapticFeedback(.medium)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Row \(row + 1), column \(col + 1)")
                            .accessibilityValue(cellDescription(row: row, col: col))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAddTraits(game.selectedCell?.row == row && game.selectedCell?.col == col ? .isSelected : [])
                            .accessibilityIdentifier("Cell_\(row)_\(col)")
                            .accessibilityAction {
                                game.selectCell(row: row, col: col)
                            }
                        }
                    }
                }
            }

            // Grid lines (allow touches to pass through)
            GridLines(
                size: size,
                cellSize: cellSize,
                highContrast: gameManager.settings.theme == .highContrast
            )
                .allowsHitTesting(false)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.1), radius: 8, x: 0, y: 4)
        .onChange(of: game.celebratingCells) { newCells in
            // Advance one cycle. Resetting to zero and one in the same render
            // transaction is coalesced by SwiftUI, suppressing later wiggles.
            for cellKey in newCells {
                withAnimation(.easeOut(duration: 0.5)) {
                    wiggleProgress[cellKey, default: 0] += 1
                }
            }
        }
    }

    private func cellDescription(row: Int, col: Int) -> String {
        let cell = game.cells[row][col]
        let value = cell.accessibilityValue(showErrors: forceShowErrors || gameManager.settings.showErrorsImmediately)
        let role = game.hintCellRole(row: row, col: col)
        guard role != .none else { return value }
        let label = role == .target ? "Hint target" : "Hint evidence"
        guard cell.isEmpty, let digits = game.hintDigits[row * 9 + col], !digits.isEmpty else {
            return value + ". " + label
        }
        let action = game.isHintConclusion && game.currentHint?.value == nil ? "Rule out" : "Candidates"
        return "\(label). \(action) " + digits.sorted().map(String.init).joined(separator: ", ")
    }

    private func hapticFeedback(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard gameManager.settings.hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

// MARK: - Wiggle Effect

struct WiggleEffect: GeometryEffect {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let phase = progress - progress.rounded(.down)
        let scale = 1.0 + sin(phase * .pi) * 0.08 * (1 - phase)
        let offsetX = size.width / 2 * (1 - scale)
        let offsetY = size.height / 2 * (1 - scale)
        return ProjectionTransform(
            CGAffineTransform(translationX: offsetX, y: offsetY)
                .scaledBy(x: scale, y: scale)
        )
    }
}

// MARK: - Grid Lines

struct GridLines: View {
    let size: CGFloat
    let cellSize: CGFloat
    let highContrast: Bool

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, size in
            // Use `primary` instead of `secondary` for grid lines: `secondary` + low opacity
            // becomes too faint on iOS, especially on bright screens.
            // Prefer a runtime accessibility signal over SwiftUI's `accessibilityContrast` env key
            // to keep compatibility with the project's current iOS deployment target.
            let isHighContrast = highContrast || UIAccessibility.isDarkerSystemColorsEnabled

            let thinLineWidth: CGFloat = isHighContrast ? 1.0 : 0.75
            let thickLineWidth: CGFloat = isHighContrast ? 3.0 : 2.0

            // Slightly darker to make helper grid lines easier to see on iOS.
            let thinColor = Color.primary.opacity(isHighContrast ? 0.42 : 0.30)
            let thickColor = Color.primary.opacity(isHighContrast ? 0.88 : 0.70)

            let thinStyle = StrokeStyle(lineWidth: thinLineWidth, lineCap: .square, lineJoin: .miter)
            let thickStyle = StrokeStyle(lineWidth: thickLineWidth, lineCap: .square, lineJoin: .miter)

            func alignToPixel(_ value: CGFloat) -> CGFloat {
                (value * displayScale).rounded() / displayScale
            }

            // Thin lines
            for i in 1..<9 {
                if i % 3 != 0 {
                    let pos = alignToPixel(CGFloat(i) * cellSize)

                    // Vertical
                    var vPath = Path()
                    vPath.move(to: CGPoint(x: pos, y: 0))
                    vPath.addLine(to: CGPoint(x: pos, y: size.height))
                    context.stroke(vPath, with: .color(thinColor), style: thinStyle)

                    // Horizontal
                    var hPath = Path()
                    hPath.move(to: CGPoint(x: 0, y: pos))
                    hPath.addLine(to: CGPoint(x: size.width, y: pos))
                    context.stroke(hPath, with: .color(thinColor), style: thinStyle)
                }
            }

            // Thick lines (3x3 boxes)
            for i in 0...3 {
                let pos = alignToPixel(CGFloat(i) * cellSize * 3)

                // Vertical
                var vPath = Path()
                vPath.move(to: CGPoint(x: pos, y: 0))
                vPath.addLine(to: CGPoint(x: pos, y: size.height))
                context.stroke(vPath, with: .color(thickColor), style: thickStyle)

                // Horizontal
                var hPath = Path()
                hPath.move(to: CGPoint(x: 0, y: pos))
                hPath.addLine(to: CGPoint(x: size.width, y: pos))
                context.stroke(hPath, with: .color(thickColor), style: thickStyle)
            }
        }
    }
}

#Preview {
    GridView(game: GameViewModel(difficulty: .medium), size: 350)
        .environmentObject(GameManager())
        .padding()
}
