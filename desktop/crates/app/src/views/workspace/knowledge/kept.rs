//! The edits of a knowledge base, for [`super::super::kept`].

use super::*;

pub struct Edits {
    pub id: Option<String>,
    detail: Option<WorkspaceDetail>,
    initial: KnowledgeForm,
    form: KnowledgeForm,
}

impl KnowledgeEditor {
    pub fn edits(&self, cx: &App) -> Edits {
        Edits {
            id: self.id.clone(),
            detail: self.detail.clone(),
            initial: self.initial.clone(),
            form: self.form(cx),
        }
    }

    pub fn take_edits(&mut self, edits: Edits, window: &mut Window, cx: &mut Context<Self>) {
        // They are of the base as it was read then.
        self._load = None;
        let form = edits.form;
        for (field, value) in [
            (&self.name, form.name),
            (&self.description, form.description),
            (&self.max_files, form.max_files),
            (&self.max_size, form.max_size),
        ] {
            field.update(cx, |s, cx| s.set_value(value, window, cx));
        }
        self.id = edits.id;
        self.detail = edits.detail;
        self.initial = edits.initial;
        cx.notify();
    }
}

#[cfg(test)]
impl Edits {
    pub fn words(&self) -> String {
        self.form.description.clone()
    }
}
