import SwiftUI

enum DeductionWalkthroughMode: String, Identifiable {
    case digit, rating
    var id: Self { self }
}

struct DeductionWalkthroughView: View {
    @ObservedObject var game: GameViewModel
    let mode: DeductionWalkthroughMode
    @Environment(\.dismiss) private var dismiss
    @State private var requested = false
    @State private var frames: [DeductionFrame]?
    @State private var index = 0
    @State private var proofIndex: Int?

    var body: some View {
        NavigationStack {
            Group {
                if let frames {
                    if frames.indices.contains(index) {
                        replay(frames)
                    } else {
                        Text("A verified walkthrough is unavailable for this puzzle.")
                            .padding()
                    }
                } else if mode == .rating && !requested {
                    VStack(spacing: 16) {
                        Text(String(format: "SE %.1f", game.seRating)).font(.largeTitle.bold())
                        Text("The rating describes the hardest step on the solver’s path from the original clues. Explore that position on a read-only board.")
                        Button("Show the hardest step") { requested = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .multilineTextAlignment(.center)
                    .padding()
                } else {
                    ProgressView("Finding the deductions…")
                }
            }
            .navigationTitle(mode == .rating ? "Puzzle rating" : "How this digit was found")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: requested) {
                guard mode == .digit || requested else { return }
                let result = await game.deductionFrames(for: mode)
                if !Task.isCancelled { frames = result }
            }
        }
    }

    private func replay(_ frames: [DeductionFrame]) -> some View {
        let frame = frames[index]
        let proof = proofIndex.map { frame.steps[$0] }
        return GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let size = max(0, min(geometry.size.width * (landscape ? 0.48 : 1) - 24,
                                  geometry.size.height * (landscape ? 1 : 0.52) - 12))
            let layout = landscape ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
            layout {
                DeductionBoard(frame: frame, proof: proof, givens: game.cells, size: size)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if mode == .rating {
                            Text(frame.usesSearch ? "First use of search" : "Hardest logical step")
                                .font(.subheadline)
                            if frames.contains(where: \.usesSearch) {
                                Text("The solver used backtracking on this puzzle. You can inspect the first search position and any logical deduction shown here.")
                                    .font(.callout)
                            }
                        } else {
                            Text("Deduction \(index + 1) of \(frames.count)").font(.subheadline.monospacedDigit())
                        }
                        Text(frame.hint.technique + String(format: " · SE %.1f", frame.hint.seRating))
                            .font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        if let proof {
                            Text(proof.title).font(.headline)
                            Text(proof.explanation)
                        } else {
                            if let action = frame.steps.last {
                                Text(action.title).font(.headline)
                            }
                            Text(frame.hint.explanation)
                        }
                        if !frame.steps.isEmpty {
                            Button(proofIndex == nil ? "Explain this deduction" :
                                    (proofIndex == frame.steps.count - 1 ? "Back to deduction" : "Next proof step")) {
                                proofIndex = proofIndex == frame.steps.count - 1 ? nil : (proofIndex ?? -1) + 1
                            }
                            .buttonStyle(.bordered)
                        }
                        if index + 1 < frames.count {
                            Button(mode == .rating ? "Show search position" : "Next deduction") { move(to: index + 1) }
                                .buttonStyle(.borderedProminent)
                        } else if mode == .digit, let value = frame.hint.value {
                            Button("Place \(value)") {
                                game.placeWalkthroughDigit(frame)
                                dismiss()
                            }
                                .buttonStyle(.borderedProminent)
                        }
                        if index > 0 {
                            Button(mode == .rating ? "Show hardest logical step" : "Previous deduction") { move(to: index - 1) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom)
                }
                .id("\(index)-\(proofIndex ?? -1)")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func move(to newIndex: Int) {
        proofIndex = nil
        index = newIndex
    }
}

struct DeductionBoard: View {
    let frame: DeductionFrame
    let proof: HintStep?
    let givens: [[CellModel]]
    let size: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<9, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(0..<9, id: \.self) { col in
                        square(row: row, col: col)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .overlay(GridLines(size: size, cellSize: size / 9, highContrast: contrast == .increased).allowsHitTesting(false))
    }

    private func square(row: Int, col: Int) -> some View {
        let i = row * 9 + col
        let hint = frame.hint
        let target = row == Int(hint.row) && col == Int(hint.col)
        let mark = proof?.marks.first { Int($0.cell) == i }
        let role = GameViewModel.hintCellRole(from: frame.roles[i])
        let involved = proof == nil ? role != .none : mark != nil
        let digits = Set((1...9).filter { frame.candidates[i] & (1 << $0) != 0 })
        let removed = Set(hint.eliminate.map(Int.init))
        let strike = target && !removed.isEmpty && (proof == nil || proof == frame.steps.last)
        let value = Int(frame.values[i])
        let cell = CellModel(row: row, col: col, value: value, isGiven: givens[row][col].isGiven,
                             candidates: digits, hasConflict: false)
        let marked = mark.map { Set($0.digits.map(Int.init)) } ?? digits
        let visible = target ? digits : marked
        var highlight: HintCellRole = .none
        if target {
            highlight = .target
        } else if involved {
            highlight = role == .none ? .involved : role
        }
        let overlay: Set<Int>? = target || involved ? visible : nil
        let square = CellView(cell: cell, isSelected: false, isRelated: false, hasSameValue: false,
                              isNakedSingle: false, ghostCandidates: [], showGhosts: false, showErrors: false,
                              hintRole: highlight, hintDigits: overlay, isHintElimination: strike,
                              struckDigits: removed, size: size / 9)
        let suffix = target ? ", target" : (involved ? ", evidence" : "")
        let label = "Row \(row + 1), column \(col + 1)" + suffix
        var description = String(value)
        if value == 0 {
            description = "Candidates " + visible.sorted().map(String.init).joined(separator: ", ")
            if strike {
                description += ". Rule out " + removed.sorted().map(String.init).joined(separator: ", ")
            }
        }
        return square.accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(description))
    }
}
