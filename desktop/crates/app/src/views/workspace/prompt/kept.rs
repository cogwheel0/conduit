//! The edits of a prompt, for [`super::super::kept`].

use super::*;

pub struct Edits {
    pub id: Option<String>,
    detail: Option<WorkspaceDetail>,
    initial: PromptForm,
    form: PromptForm,
    commit: String,
    production: bool,
    command_typed: bool,
}

impl PromptEditor {
    pub fn edits(&self, cx: &App) -> Edits {
        Edits {
            id: self.id.clone(),
            detail: self.detail.clone(),
            initial: self.initial.clone(),
            form: self.form(cx),
            commit: self.commit.read(cx).value().to_string(),
            production: self.production,
            command_typed: self.command_typed,
        }
    }

    pub fn take_edits(&mut self, edits: Edits, window: &mut Window, cx: &mut Context<Self>) {
        // They are of the prompt as it was read then.
        self._load = None;
        let form = edits.form;
        for (field, value) in [
            (&self.name, form.name),
            (&self.command, form.command),
            (&self.tags, form.tags),
            (&self.commit, edits.commit),
        ] {
            field.update(cx, |s, cx| s.set_value(value, window, cx));
        }
        self.content
            .update(cx, |s, cx| s.set_value(form.content, window, cx));
        self.id = edits.id;
        self.detail = edits.detail;
        self.initial = edits.initial;
        self.production = edits.production;
        self.command_typed = edits.command_typed;
        self.load_history(cx);
        cx.notify();
    }
}

#[cfg(test)]
impl Edits {
    pub fn words(&self) -> String {
        self.form.content.clone()
    }
}
