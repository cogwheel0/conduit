//! A new turn's parameters as the composer gives them (`turns.send`,
//! `queue.add`), the switches a regenerate or an edit takes, and an empty
//! queue.

use std::rc::Rc;

use conduit_protocol::{
    ComposerMentionDto, ContextAttachmentDto, KnowledgeSummary, QueueAdd, QueueState, SendTurn,
};
use gpui_kit::App;

/// The composer's switches and tools, which a regenerate or an edit takes
/// as a send does.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct TurnSwitches {
    pub web_search: bool,
    pub image_generation: bool,
    pub code_interpreter: bool,
    pub tool_ids: Vec<String>,
}

/// Reads the composer's switches and tools now (none once it is gone).
pub type ReadSwitches = Rc<dyn Fn(&App) -> Option<TurnSwitches>>;

/// The parameters of a new turn, from the composer.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct TurnOptions {
    pub model: Option<String>,
    pub tool_ids: Vec<String>,
    pub filter_ids: Vec<String>,
    pub knowledge: Vec<KnowledgeSummary>,
    /// Notes, knowledge files, web pages and transcripts.
    pub context: Vec<ContextAttachmentDto>,
    /// `@` users and channels and `$` skills in the text.
    pub mentions: Vec<ComposerMentionDto>,
    pub web_search: bool,
    pub image_generation: bool,
    pub code_interpreter: bool,
    pub file_ids: Vec<String>,
    /// Compare Models: the two models to answer side by side.
    pub compare_models: Vec<String>,
    /// A new chat made in this folder (New Chat in Folder).
    pub folder_id: Option<String>,
    /// The model picked by hand in its message box ([`SendTurn::picked`]).
    pub picked: Option<String>,
    /// A new chat's own settings (Chat Settings on a new chat).
    pub chat_params: Option<serde_json::Value>,
    /// It is what the draft stored for its message box holds.
    pub from_draft: bool,
}

/// A chat's queue with nothing in it.
pub fn empty_queue(chat_id: String) -> QueueState {
    QueueState {
        chat_id,
        drafts: vec![],
        phase: conduit_protocol::QueuePhase::Idle,
        admission_failed: false,
        refusal: None,
        refusal_args: None,
        held: false,
        send_now_offered: false,
        offer: false,
        answering: false,
        stop: false,
        hermes: conduit_protocol::QueueHermes::None,
        kept: false,
        first_in_session: false,
    }
}

impl TurnOptions {
    pub fn into_turn(self, text: String, chat_id: Option<String>, temporary: bool) -> SendTurn {
        SendTurn {
            chat_id,
            model: self.model,
            text,
            tool_ids: self.tool_ids,
            knowledge: self.knowledge,
            web_search: self.web_search,
            image_generation: self.image_generation,
            code_interpreter: self.code_interpreter,
            file_ids: self.file_ids,
            context: self.context,
            mentions: self.mentions,
            filter_ids: self.filter_ids,
            // A temporary chat is never compared: the server stores no
            // second answer for it.
            compare_models: if temporary {
                vec![]
            } else {
                self.compare_models
            },
            temporary,
            folder_id: self.folder_id,
            picked: self.picked,
            chat_params: self.chat_params,
            // Only the phone's app has an open chat of its own.
            open_chat: false,
            shown_tray: None,
            follow_up: false,
            from_draft: self.from_draft,
            earlier_messages: None,
        }
    }

    /// The same message queued behind the running answer of `chat_id`. Its
    /// knowledge bases go as context, as the core attaches a whole base (a
    /// knowledge entry with no file). The switches and tools are the chat's
    /// own when the queue sends it.
    pub fn into_queued(self, text: String, chat_id: String) -> QueueAdd {
        let mut context = self.context;
        context.extend(self.knowledge.into_iter().map(|k| ContextAttachmentDto {
            id: k.id,
            kind: conduit_protocol::ContextAttachmentKind::Knowledge,
            name: k.name,
            url: None,
            content: k.description,
            collection_name: None,
            file_id: None,
        }));
        QueueAdd {
            chat_id,
            text,
            mentions: self.mentions,
            file_ids: self.file_ids,
            context,
            from_draft: self.from_draft,
            open_chat: false,
            shown_tray: None,
        }
    }
}
