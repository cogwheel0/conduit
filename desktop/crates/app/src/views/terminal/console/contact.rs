//! What became of the console's shell, and whether it was lost with the
//! connection to the daemon.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use conduit_daemon::terminal::{ShellAsk, TerminalEnd};

use super::Console;

/// How often the window had the daemon back, and at which of these a shell was
/// last heard of. The socket's thread notes it as it hears: what it heard
/// before the daemon went may be drawn only after that is back.
#[derive(Clone, Default)]
pub(super) struct Contact {
    returns: Arc<AtomicU64>,
    heard: Arc<AtomicU64>,
}

impl Contact {
    /// Of a shell asked for now.
    pub(super) fn anew(&self) -> Self {
        let next = Self {
            returns: self.returns.clone(),
            heard: Arc::default(),
        };
        next.hear();
        next
    }

    pub(super) fn hear(&self) {
        let now = self.returns.load(Ordering::SeqCst);
        self.heard.fetch_max(now, Ordering::SeqCst);
    }

    pub(super) fn silent_since_return(&self) -> bool {
        self.heard.load(Ordering::SeqCst) < self.returns.load(Ordering::SeqCst)
    }

    /// The window has the daemon again.
    pub(super) fn is_back(&self) {
        self.returns.fetch_add(1, Ordering::SeqCst);
    }
}

impl Console {
    /// Whether the last shell's socket went, and not the shell.
    pub fn lost(&self) -> bool {
        self.end.as_ref().is_some_and(TerminalEnd::is_lost)
    }

    /// Whether the daemon has the last shell's terminal no longer.
    pub fn taken_back(&self) -> bool {
        self.end == Some(TerminalEnd::Closed(Some(4404)))
    }

    /// The window has the daemon again.
    pub fn daemon_is_back(&mut self) {
        self.contact.is_back();
    }

    /// Whether the shell was lost with the connection to the daemon that is
    /// back since: nothing was heard of it after that.
    pub fn lost_before_return(&self) -> bool {
        self.lost() && self.contact.silent_since_return()
    }

    /// The shell connected to last, once it was heard of, where the server
    /// keeps it when it is left.
    pub fn kept_shell(&self) -> Option<&str> {
        self.shell.as_deref().filter(|_| self.keeps)
    }

    /// The shell somebody chose, while it is still to be heard of.
    pub fn choosing(&self) -> Option<String> {
        match &self.ask {
            Some(ShellAsk::Chosen(id)) if self.end.is_none() => Some(id.clone()),
            _ => None,
        }
    }

    /// Whether the shell somebody chose ended before it was heard of. No other
    /// takes its place: what is typed next is meant for that one.
    pub fn choice_failed(&self) -> bool {
        self.end.is_some() && matches!(self.ask, Some(ShellAsk::Chosen(_)))
    }
}
