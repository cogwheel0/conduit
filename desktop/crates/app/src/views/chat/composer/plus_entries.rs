//! The + menu's rows as AppKit's menu takes them.

use super::{ComposerMenu, PlusRow};
use crate::shell::continuity_camera::Entry;

/// `rows` as entries, and what each entry's `action` stands for. A locked row keeps
/// its tick: the machine a folder fixes is on, and can't be changed.
pub(super) fn entries(rows: Vec<PlusRow>) -> (Vec<Entry>, Vec<ComposerMenu>) {
    let mut actions = vec![];
    let entries = rows
        .into_iter()
        .map(|row| match row {
            PlusRow::Item {
                label,
                disabled,
                checked,
                action,
            } => Entry::Item {
                label,
                disabled,
                checked: checked.unwrap_or(false),
                action: (!disabled).then(|| {
                    actions.push(action);
                    actions.len() - 1
                }),
            },
            PlusRow::Separator => Entry::Separator,
            PlusRow::ImportFromDevice => Entry::ImportFromDevice,
        })
        .collect();
    (entries, actions)
}
