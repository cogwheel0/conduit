//! What a composer tells the view that shows it.

use super::*;

#[derive(Clone, Debug, PartialEq)]
pub enum ComposerEvent {
    /// The account in charge has other stored drafts now ([`same_drafts`]).
    DraftsReplaced,
    /// A file could not be added or uploaded (`id`: its chip, if it has
    /// one; `https_only`: for the server's address, as
    /// [`Retry::HttpsOnly`]; `said`: [`UploadError::said`]).
    AttachmentFailed {
        id: Option<u64>,
        name: String,
        https_only: Option<HttpsOnly>,
        said: Option<Box<RpcError>>,
    },
    /// A file attached for another model (or held for another destination)
    /// stays out of the next message, which goes elsewhere now: Try Again
    /// attaches it for where it goes.
    LeftOutForAnotherModel { id: u64, name: String },
    /// Where the next message's files go could not be read: they wait,
    /// and it is asked again.
    VerdictUnavailable,
    /// Files were offered in a Hermes chat whose connection takes none (an
    /// API server, an older gateway).
    HermesFilesRefused,
    /// Files were offered for a Hermes agent in a chat that is not a Hermes
    /// chat of its own: stored on its server, with its files.
    HermesFilesOnlyInHermesChats,
    /// Files were offered for a message the core says would be refused
    /// ([`Files::Refused`]).
    FilesRefusedForMessage,
    /// The same, as it would start a temporary chat the account may not have.
    FilesRefusedForTemporaryChat,
    /// Files were refused, as the account may add none.
    FilesNotAllowed,
    /// A file for a Direct (or Apple) model was refused by the core's limits
    /// (its reason, `DirectAttachmentRefusal`, with the limit it met).
    DirectFileRefused {
        id: u64,
        name: String,
        reason: String,
        limit: Option<u64>,
    },
    /// Something is wrong with a file itself ([`Refusal::File`]).
    FileRefused {
        id: u64,
        name: String,
        reason: String,
        limit: Option<u64>,
    },
    /// A comparison was chosen beside a file held on this computer
    /// ([`ComposerStore::compares_held_files`]): nothing was sent.
    HeldFilesNotCompared,
    /// Several models were chosen where only one may answer now: the message
    /// went to `answers`, the first of them.
    ComparisonOff { answers: String },
    /// An MCP item's text was given up: the field holds too much for it.
    ContentTooLarge,
    /// A folder saved models to compare that can't all be used: its new chat
    /// starts with fewer of them.
    FolderModelsLeftOut,
    /// The message may not be queued ([`ComposerStore::queueable`]) and stays
    /// in the box until the answer ends, or (`waits`) has been sent.
    KeptForAnswer { waits: bool },
    /// `#` context (`names`: knowledge bases, then notes, files and pages)
    /// stays out of the next message, whose model takes none
    /// ([`ComposerStore::context_left_out`]): Send waits for its removal.
    ContextLeftOut { names: Vec<String> },
    /// Skills picked that the message's model can't use: their names go as text.
    SkillsLeftOut { names: Vec<String> },
    /// The model can use them again, or none is left: what
    /// [`Self::SkillsLeftOut`] said goes too.
    SkillsBack,
    /// The context left out goes with the message again, or is gone: what
    /// [`Self::ContextLeftOut`] said goes too.
    ContextBack,
    /// A file's chip left the composer (removed, sent, tried again, or its
    /// draft gone): what was said about it goes too.
    FileGone { id: u64 },
    /// A tool's sign-in did not finish (no error: no window to show it in).
    ToolSignInFailed(Option<RpcError>),
    /// A tool's sign-in page can't be shown: a list of saved servers could
    /// not be read.
    ToolSignInServersUnread,
    /// A tool's sign-in led to a page its window does not load, at this host.
    ToolSignInBlocked(String),
    /// Another sign-in began: what was said about the last goes.
    ToolSignInBegun,
    /// `models.setControl` or `models.setReasoningEffort` was refused: the
    /// picker shows what still goes out.
    ControlNotSaved(String),
    /// `models.select` was refused.
    ModelNotSelected(String),
    /// `models.setPinned` was refused: the model is as it was.
    PinNotSaved,
    /// Hermes didn't change its approval mode: the one it has, None when that
    /// can't be read either.
    ApprovalModeNotChanged { kept: Option<String> },
    /// The chat's models couldn't be read, and none are held for it.
    ModelsNotRead(conduit_protocol::ErrorCode, Option<String>),
    /// Send, in a new chat that has no model: why.
    NoModelChosen(NoModel),
    /// Send, while a file waits for a model, in a chat whose own is gone.
    OwnModelGone,
    /// The chat has a model by now: what was said of it goes.
    ModelChosen,
    /// Another change of the approval mode was asked for: what was said of
    /// the last one is over.
    ApprovalModeChangeBegun,
    /// What came from outside is left for another chat: the box still shows it
    /// ([`ComposerStore::leave_mentions`]).
    OutsideLeft,
    /// Another chat's draft is now the composer's: what it showed goes.
    DraftSwitched,
    /// The draft for [`DraftKey`] was read: the composer shows it.
    DraftLoaded { key: DraftKey, words: DraftWords },
    /// The draft read ended, however it ended (read, failed, another chat
    /// or account): what waited for it goes on. After [`Self::DraftLoaded`]
    /// when it was read.
    DraftReadEnded,
    /// New Chat shows this text now, in place of what the box holds: its draft
    /// that was put aside, or what came from outside.
    DraftBack(String, Vec<ComposerMentionDto>),
    /// A file, a knowledge base or a page was removed by hand.
    ItemRemoved,
}

impl ComposerEvent {
    /// It says nothing itself: what was said of the same thing goes.
    pub fn takes_back(&self) -> bool {
        matches!(
            self,
            Self::FileGone { .. }
                | Self::ContextBack
                | Self::SkillsBack
                | Self::ModelChosen
                | Self::ApprovalModeChangeBegun
                | Self::ToolSignInBegun
        )
    }
}
