//! What a model is called in a chat, and what the picker and the `@` menu say beside
//! its name.

use super::*;

/// What the core says of `model`, in the app's language: of the Hermes agent it
/// offers itself (`kHermesDefaultModelId`) and of Apple's models.
fn core_description(model: &ModelSummary, l10n: &crate::l10n::L10n) -> Option<String> {
    if model.id == "hermes:agent:default" {
        Some(l10n.model_picker_hermes_subtitle())
    } else if is_apple_on_device(model) {
        Some(l10n.model_picker_apple_on_device_subtitle())
    } else if model.connection.is_some() && model.capabilities.iter().any(|c| c == "apple_pcc") {
        Some(l10n.model_picker_apple_pcc_subtitle())
    } else {
        None
    }
}

/// `model`'s description, as the `@` menu shows it ([`core_description`]).
pub fn model_description(model: &ModelSummary, l10n: &crate::l10n::L10n) -> String {
    core_description(model, l10n)
        .or_else(|| model.description.clone())
        .unwrap_or_default()
}

/// The line under `model`'s name in the picker: where it runs, as on the phone
/// (Apple's model, a coding agent, a device's model), else its connection.
pub fn picker_row_line(model: &ModelSummary, l10n: &crate::l10n::L10n) -> String {
    if is_apple_on_device(model) {
        return l10n.desktop_apple_on_this_mac();
    }
    model_place(model)
        .or_else(|| model.connection.clone())
        .unwrap_or_default()
}

/// Models whose name, id, or a line the picker or the `@` menu shows with them
/// matches `query` (a server's own description of one doesn't count): those
/// that start with it first, and last those only a line names. Case and accents
/// make no difference.
pub fn match_models<'a>(
    query: &str,
    models: &'a [ModelSummary],
    limit: usize,
    l10n: &crate::l10n::L10n,
) -> Vec<&'a ModelSummary> {
    let query = search::fold(query);
    let (mut starts, mut contains, mut beside) = (vec![], vec![], vec![]);
    for m in models {
        let (name, id) = (search::fold(&m.name), search::fold(&m.id));
        if name.starts_with(&query) || id.starts_with(&query) {
            starts.push(m);
        } else if name.contains(&query) || id.contains(&query) {
            contains.push(m);
        } else if m
            .connection
            .iter()
            .cloned()
            .chain([picker_row_line(m, l10n)])
            .chain(core_description(m, l10n))
            .any(|at| search::fold(&at).contains(&query))
        {
            beside.push(m);
        }
    }
    starts.extend(contains);
    starts.extend(beside);
    starts.truncate(limit);
    starts
}

impl ComposerStore {
    /// What [`Self::selected_model`] is called: a chat on another Hermes
    /// connection than the one in use says its own.
    pub fn selected_model_name(&self) -> Option<String> {
        let model = self.selected_model()?;
        let list = self.models.as_ref()?;
        let own = (list.selected_name.clone())
            .filter(|_| list.selected_id.as_deref() == Some(model.id.as_str()));
        Some(own.unwrap_or_else(|| model_label(model)))
    }
}
