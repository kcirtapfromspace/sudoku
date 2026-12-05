//! Read-only snapshots for the two iOS walkthroughs.
use crate::{hint_steps, GameHint, HintStep, SudokuGame};
use sudoku_core::{Grid, Hint, HintType, Position, Solver, Technique};

#[derive(Debug, uniffi::Record)]
pub struct DeductionFrame {
    pub hint: GameHint,
    // Both vectors use row-major order. Candidate bit d represents digit d.
    pub values: Vec<u8>,
    pub candidates: Vec<u16>,
    pub roles: Vec<u8>,
    pub steps: Vec<HintStep>,
    pub uses_search: bool,
}

impl DeductionFrame {
    fn capture(grid: &Grid, hint: &Hint) -> Self {
        let positions = (0..81).map(|i| Position::new(i / 9, i % 9));
        Self {
            values: positions
                .clone()
                .map(|p| grid.get(p).unwrap_or(0))
                .collect(),
            candidates: positions.map(|p| grid.get_candidates(p).as_raw()).collect(),
            roles: SudokuGame::compute_hint_roles(hint, 1)
                .iter()
                .map(|role| role.to_u8())
                .collect(),
            steps: hint_steps::walkthrough(grid, hint, false),
            uses_search: hint.technique == Technique::Backtracking,
            hint: hint.clone().into(),
        }
    }
}

#[uniffi::export]
impl SudokuGame {
    /// Analysis is independent of player notes, hint counters, and undo state.
    pub fn deductions_to_next_digit(&self) -> Vec<DeductionFrame> {
        let board = self.grid.lock().unwrap().deep_clone();
        let solution = self.solution.lock().unwrap().deep_clone();
        if (0..81)
            .map(|i| Position::new(i / 9, i % 9))
            .any(|p| board.get(p).is_some() && board.get(p) != solution.get(p))
        {
            return Vec::new();
        }
        let mut frames = Vec::new();
        let placement = Solver::new().visit_next_placement(&board, |grid, hint| {
            frames.push(DeductionFrame::capture(grid, hint));
        });
        if !matches!(placement.map(|h| h.hint_type), Some(HintType::SetValue { pos, value })
            if solution.get(pos) == Some(value))
        {
            frames.clear();
        }
        frames
    }

    /// Replay from the givens. Keep the strongest logical deduction and the first
    /// search position separately, including logic found after a search placement.
    pub fn hardest_deductions(&self) -> Vec<DeductionFrame> {
        let mut board = self.grid.lock().unwrap().deep_clone();
        for i in 0..81 {
            let p = Position::new(i / 9, i % 9);
            if !board.cell(p).is_given() {
                board.set_cell_unchecked(p, None);
            }
        }
        let mut strongest: Option<(Grid, Hint)> = None;
        let mut search = None;
        let solver = Solver::new();
        while !board.is_complete() {
            let placement = solver.visit_next_placement(&board, |grid, hint| {
                if hint.technique == Technique::Backtracking {
                    if search.is_none() {
                        search = Some((grid.deep_clone(), hint.clone()));
                    }
                } else if strongest
                    .as_ref()
                    .is_none_or(|(_, best)| hint.technique.se_rating() > best.technique.se_rating())
                {
                    strongest = Some((grid.deep_clone(), hint.clone()));
                }
            });
            let Some(Hint {
                hint_type: HintType::SetValue { pos, value },
                ..
            }) = placement
            else {
                return Vec::new();
            };
            board.set_cell_unchecked(pos, Some(value));
        }
        strongest
            .into_iter()
            .chain(search)
            .map(|(board, hint)| DeductionFrame::capture(&board, &hint))
            .collect()
    }
}
