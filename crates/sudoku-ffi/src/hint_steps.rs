//! Read-only board annotations for the deduction returned by the solver.
use crate::SudokuGame;
use sudoku_core::{
    ArithmeticRequirement, ForcingSource, Grid, Hint, HintType, LinkType, Polarity, Position,
    ProofCertificate, Solver, Technique,
};

#[derive(Debug, Clone, uniffi::Record)]
pub struct HintMark {
    pub cell: u8,
    /// Temporary pencil marks for an empty cell. Filled cells retain their value.
    pub digits: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct HintStep {
    pub title: String,
    pub explanation: String,
    pub marks: Vec<HintMark>,
}

fn mark(cell: usize, digits: impl IntoIterator<Item = u8>) -> HintMark {
    HintMark {
        cell: cell as u8,
        digits: digits.into_iter().collect(),
    }
}

fn step(
    title: impl Into<String>,
    explanation: impl Into<String>,
    marks: Vec<HintMark>,
) -> HintStep {
    HintStep {
        title: title.into(),
        explanation: explanation.into(),
        marks,
    }
}

fn position(cell: usize) -> Position {
    Position::new(cell / 9, cell % 9)
}
fn location(cell: usize) -> String {
    format!("r{}c{}", cell / 9 + 1, cell % 9 + 1)
}
fn sector_name(sector: usize) -> String {
    format!(
        "{} {}",
        ["row", "column", "box"][sector / 9],
        sector % 9 + 1
    )
}
fn digits_text(digits: &[u8]) -> String {
    digits
        .iter()
        .map(u8::to_string)
        .collect::<Vec<_>>()
        .join(", ")
}
fn candidates(grid: &Grid, cell: usize) -> Vec<u8> {
    grid.get_candidates(position(cell)).iter().collect()
}
fn pencil_marks(grid: &Grid, cells: &[usize]) -> Vec<HintMark> {
    cells
        .iter()
        .map(|&cell| mark(cell, candidates(grid, cell)))
        .collect()
}

fn single_steps(grid: &Grid, cell: usize, digit: u8, technique: Technique) -> Vec<HintStep> {
    let pos = position(cell);
    let sectors = [pos.row, 9 + pos.col, 18 + pos.box_index()];
    if technique == Technique::NakedSingle && candidates(grid, cell) == [digit] {
        if grid.compute_candidates(pos) != grid.get_candidates(pos) {
            return vec![step(
                "Check the remaining candidate",
                format!(
                    "Earlier deductions leave only {digit} in {}.",
                    location(cell)
                ),
                vec![mark(cell, [digit])],
            )];
        }
        let mut remaining: Vec<_> = (1..=9).collect();
        let mut steps = Vec::new();
        for sector in sectors {
            let mut removed = Vec::new();
            let mut marks = Vec::new();
            for peer in SudokuGame::sector_cells(sector) {
                if let Some(value) = grid.get(position(peer)) {
                    if remaining.contains(&value) {
                        removed.push(value);
                        remaining.retain(|&d| d != value);
                        marks.push(mark(peer, []));
                    }
                }
            }
            if !removed.is_empty() {
                removed.sort_unstable();
                marks.push(mark(cell, remaining.clone()));
                let name = sector_name(sector);
                steps.push(step(
                    format!("Check {name}"),
                    format!(
                    "Cross off {} at {}. Those digits already appear in {name}. That leaves {}.",
                    digits_text(&removed), location(cell), digits_text(&remaining)
                ),
                    marks,
                ));
            }
        }
        return steps;
    }
    if technique == Technique::HiddenSingle {
        // The engine visits rows, then columns, then boxes. Match its first witness.
        for sector in sectors {
            let unit = SudokuGame::sector_cells(sector);
            let open: Vec<_> = unit
                .iter()
                .copied()
                .filter(|&c| grid.get(position(c)).is_none())
                .collect();
            let possible: Vec<_> = open
                .iter()
                .copied()
                .filter(|&c| candidates(grid, c).contains(&digit))
                .collect();
            if possible != [cell] {
                continue;
            }
            let name = sector_name(sector);
            let mut steps = vec![step(
                format!("Find {digit} in {name}"),
                format!(
                    "Look at the {} empty squares in {name}. One must contain {digit}.",
                    open.len()
                ),
                open.iter().map(|&c| mark(c, [])).collect(),
            )];
            for other in open.into_iter().filter(|&c| c != cell) {
                let p = position(other);
                if let Some(witness) = [p.row, 9 + p.col, 18 + p.box_index()]
                    .into_iter()
                    .flat_map(SudokuGame::sector_cells)
                    .find(|&peer| grid.get(position(peer)) == Some(digit))
                {
                    steps.push(step(
                        format!("Rule out {}", location(other)),
                        format!(
                            "{} sees the {digit} at {}, so it cannot hold another {digit}.",
                            location(other),
                            location(witness)
                        ),
                        vec![mark(other, []), mark(witness, [])],
                    ));
                }
            }
            return steps;
        }
    }
    Vec::new()
}

/// Chained placements can rely on eliminations that the core doesn't return.
/// Check alternate digits against the actual board before claiming they fail.
fn search_steps(grid: &Grid, cell: usize, value: u8) -> Vec<HintStep> {
    let digits = candidates(grid, cell);
    let mut steps = vec![step(
        "Check the possible digits",
        format!(
            "{} allows {} before checking the rest of the puzzle.",
            location(cell),
            digits_text(&digits)
        ),
        vec![mark(cell, digits.clone())],
    )];
    for other in digits.into_iter().filter(|&d| d != value) {
        let mut trial = grid.deep_clone();
        trial.set_cell_unchecked(position(cell), Some(other));
        let explanation = if Solver::new().count_solutions(&trial, 1) == 0 {
            format!(
                "Trying {other} at {} leaves no valid completion.",
                location(cell)
            )
        } else {
            format!("{other} at {} also allows a completion. The solver's chosen completion uses {value}.", location(cell))
        };
        steps.push(step(
            format!("Try {other}"),
            explanation,
            vec![mark(cell, [other])],
        ));
    }
    steps
}

fn pattern_steps(grid: &Grid, hint: &Hint, cell: usize) -> Vec<HintStep> {
    let mut steps = Vec::new();
    match &hint.proof {
        Some(ProofCertificate::Fish {
            digit,
            base_sectors,
            cover_sectors,
            fins,
        }) => {
            for (sectors, title) in [
                (base_sectors, "Find the base"),
                (cover_sectors, "Trace the cover"),
            ] {
                let names = sectors
                    .iter()
                    .map(|&s| sector_name(s))
                    .collect::<Vec<_>>()
                    .join(", ");
                let mut cells: Vec<_> = sectors
                    .iter()
                    .flat_map(|&s| SudokuGame::sector_cells(s))
                    .filter(|&c| grid.get_candidates(position(c)).contains(*digit))
                    .collect();
                cells.sort_unstable();
                cells.dedup();
                steps.push(step(
                    title,
                    format!("Follow the possible positions for {digit} in {names}."),
                    cells.into_iter().map(|c| mark(c, [*digit])).collect(),
                ));
            }
            if !fins.is_empty() {
                steps.push(step(
                    "Locate the fins",
                    format!("These extra positions for {digit} also constrain the elimination."),
                    fins.iter().map(|&c| mark(c, [*digit])).collect(),
                ));
            }
        }
        Some(ProofCertificate::Aic { chain, link_types }) => {
            #[allow(deprecated)] // The engine still returns this SE-rated technique.
            if hint.technique == Technique::ThreeDMedusa {
                // Medusa stores a colored component, not an ordered path.
                for (index, polarity) in [Polarity::On, Polarity::Off].into_iter().enumerate() {
                    let marks = chain
                        .iter()
                        .filter(|node| node.2 == polarity)
                        .map(|&(c, d, _)| mark(c, [d]))
                        .collect();
                    steps.push(step(format!("Trace color group {}", index + 1),
                            "The candidates in this group take the same truth value. Strong links give the other group the opposite value.", marks));
                }
            } else {
                for (nodes, link) in chain.windows(2).zip(link_types) {
                    let (a, x, _) = nodes[0];
                    let (b, y, _) = nodes[1];
                    let rule = match link {
                        LinkType::Strong => "Exactly one of these candidates must be true.",
                        LinkType::WeakInference => "At most one of these candidates can be true.",
                    };
                    steps.push(step(
                        "Follow the link",
                        format!(
                            "Compare {x} at {} and {y} at {}. {rule}",
                            location(a),
                            location(b)
                        ),
                        vec![mark(a, [x]), mark(b, [y])],
                    ));
                }
            }
        }
        Some(ProofCertificate::Als {
            als_chain,
            rcc_values,
            ..
        }) => {
            for (i, group) in als_chain.iter().enumerate() {
                let explanation = format!(
                    "In {}, this set of {} uses the candidates {}.",
                    sector_name(group.sector),
                    group.cells.len(),
                    digits_text(&group.candidates)
                );
                steps.push(step(
                    format!("Inspect set {}", i + 1),
                    explanation,
                    pencil_marks(grid, &group.cells),
                ));
            }
            for &digit in rcc_values {
                let cells: std::collections::BTreeSet<_> = als_chain
                    .iter()
                    .flat_map(|group| &group.cells)
                    .filter(|&&c| grid.get_candidates(position(c)).contains(digit))
                    .copied()
                    .collect();
                if !cells.is_empty() {
                    steps.push(step(format!("Trace shared digit {digit}"),
                            format!("The solver links sets through {digit}. Follow its highlighted candidate positions."),
                            cells.into_iter().map(|c| mark(c, [digit])).collect()));
                }
            }
        }
        Some(ProofCertificate::Uniqueness {
            pattern,
            floor_cells,
            roof_cells,
        }) => {
            for (cells, title) in [
                (floor_cells, "Inspect the floor"),
                (roof_cells, "Inspect the roof"),
            ] {
                if !cells.is_empty() {
                    steps.push(step(title, format!("Compare the marked candidates in the {pattern} pattern. The puzzle must have a unique solution."), pencil_marks(grid, cells)));
                }
            }
        }
        Some(ProofCertificate::Forcing { source, branches }) => {
            let (text, marks) = match source {
                ForcingSource::Cell(c) => (
                    format!(
                        "All {branches} candidate branches at {} give the same deduction.",
                        location(*c)
                    ),
                    pencil_marks(grid, &[*c]),
                ),
                ForcingSource::Region { sector, digit } => (
                    format!(
                        "The solver checks {branches} branches for {digit} in {}.",
                        sector_name(*sector)
                    ),
                    SudokuGame::sector_cells(*sector)
                        .into_iter()
                        .filter(|&c| candidates(grid, c).contains(digit))
                        .map(|c| mark(c, [*digit]))
                        .collect(),
                ),
                ForcingSource::Nishio { cell, digit } => (
                    format!(
                        "Assuming {digit} at {} leads to a contradiction.",
                        location(*cell)
                    ),
                    vec![mark(*cell, [*digit])],
                ),
            };
            steps.push(step("Test the alternatives", text, marks));
        }
        Some(ProofCertificate::Arithmetic(proof)) => {
            for term in &proof.terms {
                let (source, marks) = match term.requirement {
                    ArithmeticRequirement::Cell { cell } => (
                        format!("one digit in {}", location(cell)),
                        pencil_marks(grid, &[cell]),
                    ),
                    ArithmeticRequirement::SectorDigit { sector, digit } => (
                        format!("one {digit} in {}", sector_name(sector)),
                        SudokuGame::sector_cells(sector)
                            .into_iter()
                            .filter(|&c| candidates(grid, c).contains(&digit))
                            .map(|c| mark(c, [digit]))
                            .collect(),
                    ),
                };
                steps.push(step(
                    "Count the candidates",
                    format!(
                        "The calculation counts {source} with weight {}.",
                        term.weight
                    ),
                    marks,
                ));
            }
        }
        _ => {}
    }
    if steps.is_empty() {
        let involved: Vec<_> = hint
            .involved_cells
            .iter()
            .map(|p| p.row * 9 + p.col)
            .collect();
        let (cells, rule) = match hint.technique {
                Technique::NakedPair | Technique::NakedTriple | Technique::NakedQuad => (
                    involved.iter().copied().filter(|&c| c != cell).collect(),
                    "These squares have as many candidates between them as there are squares. They reserve those digits for themselves."
                ),
                Technique::HiddenPair | Technique::HiddenTriple | Technique::HiddenQuad => (
                    involved, "Those digits fit only in the highlighted squares. Other candidates in those squares can be ruled out."
                ),
                _ => (involved, ""),
            };
        steps.push(step(
            "Inspect the pattern",
            [hint.explanation.as_str(), rule].join(" ").trim_end(),
            pencil_marks(grid, &cells),
        ));
    }
    steps
}

pub(super) fn walkthrough(grid: &Grid, hint: &Hint, chained: bool) -> Vec<HintStep> {
    let (pos, digits, placement) = match &hint.hint_type {
        HintType::SetValue { pos, value } => (*pos, vec![*value], true),
        HintType::EliminateCandidates { pos, values } => (*pos, values.clone(), false),
    };
    let cell = pos.row * 9 + pos.col;
    let mut conclusion = hint.explanation.clone();
    let mut steps = Vec::new();
    if placement {
        steps = single_steps(grid, cell, digits[0], hint.technique);
        if steps.is_empty() && (chained || hint.technique == Technique::Backtracking) {
            steps = search_steps(grid, cell, digits[0]);
            conclusion = format!(
                "The solver verified a completion with {} at {}.",
                digits[0],
                location(cell)
            );
        }
    }
    if steps.is_empty() {
        steps = pattern_steps(grid, hint, cell);
    }
    let action = if placement {
        format!("Place {} in {}", digits[0], location(cell))
    } else {
        format!("Rule out {} in {}", digits_text(&digits), location(cell))
    };
    steps.push(step(action, conclusion, vec![mark(cell, digits)]));
    steps
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn naked_single_crosses_off_only_digits_visible_in_marked_peers() {
        let grid = Grid::from_string(
            "530070000600195000098000060800060003400803001700020006060000280000419005000080079",
        )
        .unwrap();
        let hint = Solver::new().get_hint(&grid).unwrap();
        assert_eq!(hint.technique, Technique::NakedSingle);
        let HintType::SetValue { pos, value } = hint.hint_type else {
            panic!("expected a placement")
        };
        let target = (pos.row * 9 + pos.col) as u8;
        let mut remaining: Vec<_> = (1..=9).collect();
        let steps = walkthrough(&grid, &hint, false);
        for step in &steps[..steps.len() - 1] {
            for mark in step.marks.iter().filter(|mark| mark.cell != target) {
                let peer = position(mark.cell.into());
                assert!(
                    pos.row == peer.row
                        || pos.col == peer.col
                        || pos.box_index() == peer.box_index()
                );
                let seen = grid.get(peer).unwrap();
                assert!(remaining.contains(&seen));
                remaining.retain(|&digit| digit != seen);
            }
            let focus = step.marks.iter().find(|m| m.cell == target).unwrap();
            assert_eq!(focus.digits, remaining);
        }
        assert_eq!(remaining, [value]);
    }

    #[test]
    fn hidden_single_shows_a_placed_witness_for_each_excluded_square() {
        let grid = Grid::from_string(
            "000000010400000000020000000000000407008000300001090000300400200050100000000806000",
        )
        .unwrap();
        let hint = Solver::new().get_hint(&grid).unwrap();
        assert_eq!(hint.technique, Technique::HiddenSingle);
        let steps = walkthrough(&grid, &hint, false);
        let column = SudokuGame::sector_cells(15);
        let open: Vec<_> = column
            .into_iter()
            .filter(|&c| grid.get(position(c)).is_none())
            .collect();
        assert_eq!(steps[0].marks.len(), open.len());
        let last = steps.last().unwrap();
        assert_eq!(last.marks[0].cell, 78);
        assert_eq!(last.marks[0].digits, [1]);
        let mut ruled_out = Vec::new();
        for step in &steps[1..steps.len() - 1] {
            let other = position(step.marks[0].cell.into());
            let witness = position(step.marks[1].cell.into());
            assert_eq!(grid.get(witness), Some(1));
            assert!(
                other.row == witness.row
                    || other.col == witness.col
                    || other.box_index() == witness.box_index()
            );
            ruled_out.push(usize::from(step.marks[0].cell));
        }
        assert_eq!(
            ruled_out,
            open.into_iter().filter(|&c| c != 78).collect::<Vec<_>>()
        );
    }

    #[test]
    fn elimination_marks_match_the_solver_and_preview_replaces_them() {
        let game = crate::game_from_string(
            "034008002000190048108040000809060003400000790010920800061030000000000635000006000"
                .into(),
        )
        .unwrap();
        let hint = game.get_hint().unwrap();
        assert!(!hint.eliminate.is_empty());
        let steps = game.get_hint_steps();
        assert!(steps[0].marks.len() > 1);
        let result = &steps.last().unwrap().marks[0];
        assert_eq!(result.cell, hint.row * 9 + hint.col);
        assert_eq!(result.digits, hint.eliminate);
        let preview = game.preview_placement_hint().unwrap();
        let steps = game.get_hint_steps();
        let placed = &steps.last().unwrap().marks[0];
        assert_eq!(placed.cell, preview.row * 9 + preview.col);
        assert_eq!(placed.digits, [preview.value.unwrap()]);
        assert_eq!(game.get_hints_used(), 1);
        game.clear_hint();
        assert!(game.get_hint_steps().is_empty());
    }
}
