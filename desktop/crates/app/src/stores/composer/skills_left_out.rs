//! Skills are Open WebUI's: picked before the model was changed, one can be in a
//! message whose model can't use it.

use conduit_protocol::{ComposerMentionDto, MentionKind};

use super::*;

impl ComposerStore {
    /// Whether a picked skill does something in the next message, by the core's word for
    /// its model. None until that is there, and for an `@` model, which it isn't about.
    pub fn takes_skills(&self) -> Option<bool> {
        let asked = self.channel.is_none() && self.mention.is_none();
        let options = self.answered_options().filter(|_| asked)?;
        Some(options.skills)
    }

    /// Says which skills are in the box, its `mentions`, that the model can't use: once,
    /// and anew for others. None are given while it can.
    pub fn say_skills_left_out(
        &mut self,
        mentions: Vec<ComposerMentionDto>,
        cx: &mut Context<Self>,
    ) {
        let skills = (mentions.into_iter()).filter(|m| m.kind == MentionKind::Skill);
        let names: Vec<String> = skills.map(|m| m.label).collect();
        if !names.is_empty() && names != self.skills_said {
            cx.emit(ComposerEvent::SkillsLeftOut {
                names: names.clone(),
            });
        }
        self.skills_said = names;
    }
}
