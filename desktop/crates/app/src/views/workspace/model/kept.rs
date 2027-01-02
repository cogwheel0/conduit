//! The edits of a model, for [`super::super::kept`].

use super::*;

/// The form, with the JSON of its parameters and of its built-in tools as it is typed.
type Form = (WorkspaceModelDto, String, String);

pub struct Edits {
    pub id: Option<String>,
    detail: Option<WorkspaceDetail>,
    initial: Form,
    form: Form,
    id_typed: bool,
    image: Option<Arc<Image>>,
    image_removed: bool,
}

impl ModelEditor {
    pub fn edits(&self, cx: &App) -> Edits {
        Edits {
            id: self.id.clone(),
            detail: self.detail.clone(),
            initial: (
                self.initial.clone(),
                self.initial_params.clone(),
                self.initial_builtin.clone(),
            ),
            form: self.form(cx),
            id_typed: self.id_typed,
            image: self.image.clone(),
            image_removed: self.image_removed,
        }
    }

    pub fn take_edits(&mut self, edits: Edits, window: &mut Window, cx: &mut Context<Self>) {
        // They are of the model as it was read then.
        self._load = None;
        let (model, params, builtin) = edits.form;
        for (field, value) in [
            (&self.name, model.name.clone()),
            (&self.model_id, model.id.clone()),
            (&self.description, model.description.clone()),
            (&self.tags, model.tags.join(", ")),
            (&self.stop, model.stop.join(", ")),
            (&self.terminal, model.terminal_id.clone()),
            (&self.voice, model.tts_voice.clone()),
        ] {
            field.update(cx, |s, cx| s.set_value(value, window, cx));
        }
        for (field, value) in [
            (&self.system, model.system.clone()),
            (&self.params, params),
            (&self.builtin_tools, builtin),
        ] {
            field.update(cx, |s, cx| s.set_value(value, window, cx));
        }
        self.set_suggestions(&model.suggestion_prompts, window, cx);
        self.model = model;
        self.id = edits.id;
        self.detail = edits.detail;
        (self.initial, self.initial_params, self.initial_builtin) = edits.initial;
        self.id_typed = edits.id_typed;
        self.image = edits.image;
        self.image_removed = edits.image_removed;
        cx.notify();
    }
}

#[cfg(test)]
impl Edits {
    pub fn words(&self) -> String {
        self.form.0.system.clone()
    }
}
