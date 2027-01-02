//! The edits of a skill, for [`super::super::kept`].

use super::*;

pub struct Edits {
    pub id: Option<String>,
    detail: Option<WorkspaceDetail>,
    initial: SkillForm,
    form: SkillForm,
    id_typed: bool,
}

impl SkillEditor {
    pub fn edits(&self, cx: &App) -> Edits {
        Edits {
            id: self.id.clone(),
            detail: self.detail.clone(),
            initial: self.initial.clone(),
            form: self.form(cx),
            id_typed: self.id_typed,
        }
    }

    pub fn take_edits(&mut self, edits: Edits, window: &mut Window, cx: &mut Context<Self>) {
        // They are of the skill as it was read then.
        self._load = None;
        let form = edits.form;
        for (field, value) in [
            (&self.name, form.name),
            (&self.skill_id, form.id),
            (&self.description, form.description),
        ] {
            field.update(cx, |s, cx| s.set_value(value, window, cx));
        }
        self.content
            .update(cx, |s, cx| s.set_value(form.content, window, cx));
        self.id = edits.id;
        self.detail = edits.detail;
        self.initial = edits.initial;
        self.id_typed = edits.id_typed;
        cx.notify();
    }
}

#[cfg(test)]
impl Edits {
    pub fn words(&self) -> String {
        self.form.content.clone()
    }
}
