//! What another window's message box hands over: Quick Ask's, to the main window's.

use super::*;

impl ComposerStore {
    /// Takes attachments another window's composer hands over (Quick Ask's
    /// Open in Conduit), under this window's ids.
    pub fn adopt_attachments(&mut self, attachments: Vec<Attachment>, cx: &mut Context<Self>) {
        for a in attachments {
            let a = self.adopted(a);
            self.attachments.push(a);
        }
        // Where this window's next message goes decides them.
        self.release_held(cx);
        cx.notify();
    }

    /// `used`, for a box that has back whatever was sent from it: whichever
    /// composition that was, it is of the one shown now.
    pub fn for_this_box(&self, mut used: OneShot) -> OneShot {
        if self.takes_back(&used) {
            used.draft = self.draft_round;
        }
        used
    }

    /// `used` up in another window's composer, under this one's ids: that has let go
    /// of it.
    pub fn take_over(&mut self, used: OneShot) -> OneShot {
        let files = used.attachments.into_iter().map(|a| self.adopted(a));
        OneShot {
            attachments: files.collect(),
            scope: self.scope,
            draft: 0,
            along: Along::default(),
            from_outside: false,
            hermes: None,
            ..used
        }
    }

    fn adopted(&mut self, mut a: Attachment) -> Attachment {
        self.next_id += 1;
        a.local_id = self.next_id;
        // Held under another composer's rounds: held again here (under
        // the same hold key, so the daemon keeps one copy).
        if a.to == Some(UploadTo::HermesGateway)
            && a.bytes.is_some()
            && matches!(a.state, UploadState::Done { .. })
        {
            a.attempt = 1;
            a.state = UploadState::Reading;
        }
        a
    }
}
