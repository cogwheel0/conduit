//! The transcript's vertical rhythm, as Messages and the chat apps group a
//! turn: a question sits close over its answer, and turns stand a constant
//! [`TURN_GAP`] apart, whether or not an answer's action
//! row is showing (its room is kept, inside that gap).

/// From a question's bubble to its answer's first line (the answer has
/// no header over it in a one-model chat; `v3-chat-light` sets it 14).
pub const QUESTION_TO_ANSWER: f32 = 14.;
/// From the end of an answer's text (or of a list under its actions) to
/// the next question.
pub const TURN_GAP: f32 = 40.;
/// Between an answer's blocks (text, images, files).
pub const BLOCK_GAP: f32 = 10.;
/// Between a run of activity lines and the text before or after it
/// (the first heading).
pub const ACTIVITY_RUN: f32 = 12.;
/// From an answer's last block to its action row.
pub const ACTIONS_GAP: f32 = 2.;
/// The action row's height (its 28 pt buttons).
pub const ACTIONS_HEIGHT: f32 = 28.;
/// A question row's room above its bubble: what is left of the turn
/// gap under the answer before it.
pub const QUESTION_TOP: f32 = TURN_GAP - ACTIONS_GAP - ACTIONS_HEIGHT;
pub const QUESTION_BOTTOM: f32 = 12.;
pub const ANSWER_TOP: f32 = QUESTION_TO_ANSWER - QUESTION_BOTTOM;
/// Under a list that follows the action row (sources), so the next
/// question still sits a turn gap from its last line (whose row keeps
/// ~6 pt of its own under the text).
pub const AFTER_LIST: f32 = TURN_GAP - QUESTION_TOP - 6.;
