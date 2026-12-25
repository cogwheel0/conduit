//! What a test tells a console of its shell, in its socket's place.

use conduit_daemon::terminal::{ShellAsk, TerminalEnd};
use gpui_kit::Context;

use super::{Console, Wake};

impl Console {
    /// What the socket's thread tells of the shell last connected to.
    pub fn link_opened(&mut self, cx: &mut Context<Self>) {
        self.contact.hear();
        self.on_wake(self.generation, Wake::Opened, cx);
    }

    pub fn link_said(&mut self, cx: &mut Context<Self>) {
        self.link_heard();
        self.link_drawn(cx);
    }

    /// Its thread heard output, which the window draws later.
    pub fn link_heard(&mut self) {
        self.contact.hear();
    }

    pub fn link_drawn(&mut self, cx: &mut Context<Self>) {
        self.on_wake(self.generation, Wake::Output, cx);
    }

    pub fn link_named(&mut self, shell: &str, keeps: bool, cx: &mut Context<Self>) {
        self.on_wake(self.generation, Wake::Shell(shell.into(), keeps), cx);
    }

    pub fn ask(&self) -> Option<&ShellAsk> {
        self.ask.as_ref()
    }

    pub fn link_ended(&mut self, end: TerminalEnd, cx: &mut Context<Self>) {
        self.on_wake(self.generation, Wake::Closed(end), cx);
    }
}
