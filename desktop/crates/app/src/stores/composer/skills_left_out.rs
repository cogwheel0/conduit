//! Skills are Open WebUI's: picked before the model was changed, one can be in a
//! message whose model can't use it.

use conduit_protocol::{ComposerMentionDto, MentionKind};

use super::*;

impl ComposerStore {
    /// Whether a picked skill does something in the next message, by the core's word for
    /// the model it goes to ([`Self::next_model`]). None until that is there.
    pub fn takes_skills(&self) -> Option<bool> {
        if self.channel.is_some() {
            return None;
        }
        if self.mention.is_some() {
            return self.mention_answer().map(|m| m.skills);
        }
        self.answered_options().map(|o| o.skills)
    }

    /// Says which skills are in the box, its `mentions`, that the model can't use: once,
    /// and anew for others. None are given while it can: what was said goes then.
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
        } else if names.is_empty() && !self.skills_said.is_empty() {
            cx.emit(ComposerEvent::SkillsBack);
        }
        self.skills_said = names;
    }
}
