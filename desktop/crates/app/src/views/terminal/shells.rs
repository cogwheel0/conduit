//! Shells: those of a terminal page that run on the server, whether or not
//! the page shows one, then those of the account's other chats, each newest
//! first and each to open here or to end.
//!
//! A shell goes on without its page (Open Terminal 0.16.2 and later), so
//! this is where one that was left is found and ended. Opened from the
//! terminal's toolbar.

use std::collections::HashSet;
use std::rc::Rc;

use chrono::Local;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, grouped, heading, text};
use conduit_protocol::{
    NoticeLevel, TerminalHandleRef, TerminalShellChat, TerminalShellDto, TerminalShellRef, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, AnyWindowHandle, App, Context, ElementId, FocusHandle, FontWeight, Role,
    SharedString, Task, WeakEntity, Window, div, px,
};

use super::pane::TerminalPane;
use super::viewer::SESSION_ENDED;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::views::dates;
use crate::views::sheet::{self, SheetBody};

const WIDTH: f32 = 480.;

/// What the sheet knows of the shells.
#[derive(Clone, Debug, PartialEq)]
pub enum Listed {
    Loading,
    Failed,
    Shells(Vec<TerminalShellDto>),
}

pub struct ShellsSheet {
    stores: Stores,
    pane: WeakEntity<TerminalPane>,
    handle: String,
    /// The page's window.
    page: AnyWindowHandle,
    /// The shell chosen last could not be shown.
    pub failed: bool,
    began: InSession,
    pub listed: Listed,
    /// Shells begun elsewhere, or by others, may run and aren't listed.
    only_begun_here: bool,
    /// The shells being ended, which aren't shown.
    ending: HashSet<String>,
    /// Bumped by each read: an older one's answer is dropped.
    round: u64,
    focus: FocusHandle,
    _load: Option<Task<()>>,
}

/// Opens Shells for `pane`'s terminal, `handle`; with `failed`, it says that
/// the one chosen could not be shown.
pub fn open(
    stores: Stores,
    pane: WeakEntity<TerminalPane>,
    handle: String,
    failed: bool,
    window: &mut Window,
    cx: &mut App,
) {
    let page = window.window_handle();
    let _ = sheet::open(window, WIDTH, cx, move |window, cx| {
        let mut sheet = ShellsSheet::new(stores, pane, handle, page, window, cx);
        sheet.failed = failed;
        sheet
    });
}

/// A shell's name: what runs in it, where the server says.
fn name(shell: &TerminalShellDto, l: &L10n) -> String {
    let program = shell.program.as_deref().unwrap_or_default().trim();
    match program.is_empty() {
        true => l.terminal_shell_unnamed(),
        false => super::names::undisguised_name(program),
    }
}

/// The chat a shell of another page is of; none for the page's own.
pub fn chat_of(shell: &TerminalShellDto, l: &L10n) -> Option<String> {
    Some(match shell.chat_kind.as_ref()? {
        TerminalShellChat::Saved => match shell.chat_title.as_deref().map(str::trim) {
            None | Some("") => l.terminal_shell_another_chat(),
            Some(title) => super::names::undisguised_name(title),
        },
        TerminalShellChat::Deleted => l.terminal_shell_deleted_chat(),
        TerminalShellChat::Temporary => l.temporary_chat(),
        TerminalShellChat::None => l.terminal_shell_no_chat(),
        _ => l.terminal_shell_elsewhere(),
    })
}

/// Whether a page can show `shell`: the server lets nobody join one whose chat
/// is gone.
pub fn opens(shell: &TerminalShellDto) -> bool {
    shell.chat_kind != Some(TerminalShellChat::Deleted)
}

impl ShellsSheet {
    fn new(
        stores: Stores,
        pane: WeakEntity<TerminalPane>,
        handle: String,
        page: AnyWindowHandle,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        // Another account by now: these are the last one's.
        cx.observe(&stores.accounts, |s: &mut Self, _, cx| {
            if !s.began.lasts(cx) {
                s.done(cx);
            }
        })
        .detach();
        let mut sheet = Self {
            began: InSession::now(&stores.accounts, cx),
            stores,
            pane,
            handle,
            page,
            failed: false,
            listed: Listed::Loading,
            only_begun_here: false,
            ending: HashSet::new(),
            round: 0,
            focus,
            _load: None,
        };
        sheet.load(cx);
        sheet
    }

    fn load(&mut self, cx: &mut Context<Self>) {
        self.round += 1;
        let round = self.round;
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<methods::TerminalShells>(&TerminalHandleRef {
            handle: self.handle.clone(),
        });
        self._load = Some(cx.spawn(async move |this, cx| {
            let answer = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.round != round {
                    return;
                }
                s.listed = match answer {
                    Ok(listed) => {
                        s.only_begun_here = listed.only_begun_here;
                        Listed::Shells(listed.shells)
                    }
                    Err(e) => {
                        log::warn!("terminal.shells: {e}");
                        Listed::Failed
                    }
                };
                cx.notify();
            });
        }));
    }

    /// What stands below the list.
    pub fn note(&self, l: &L10n) -> String {
        let note = l.terminal_shells_note();
        match self.only_begun_here {
            true => format!("{} {note}", l.terminal_shells_note_direct()),
            false => note,
        }
    }

    /// Shows `shell` on the page: the page joins it, or none.
    pub fn show(&mut self, shell: String, cx: &mut Context<Self>) {
        self.done(cx);
        let (pane, handle, page) = (self.pane.clone(), self.handle.clone(), self.page);
        // Once the sheet has gone, which gives its window the focus back.
        cx.defer(move |cx| {
            let _ = page.update(cx, |_, window, cx| {
                pane.update(cx, |p, cx| p.join_shell(&handle, shell, window, cx))
            });
        });
    }

    /// The shells to show: not those being ended.
    pub fn shown(&self) -> Option<Vec<TerminalShellDto>> {
        let Listed::Shells(shells) = &self.listed else {
            return None;
        };
        let stays = |s: &&TerminalShellDto| !self.ending.contains(&s.id);
        Some(shells.iter().filter(stays).cloned().collect())
    }

    /// End Shell: asks first, then ends `shell` with whatever runs in it. Its row goes
    /// at once, and is back where that is refused.
    pub fn end(&mut self, shell: String, window: &mut Window, cx: &mut Context<Self>) {
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.terminal_end_shell_title(),
            l.terminal_end_shell_message(),
            l.terminal_end_shell(),
            l.cancel(),
        )
        .destructive();
        let answer = sheet::ask_for_account(&self.stores, window, spec, cx);
        let (stores, began) = (self.stores.clone(), self.began.clone());
        let asked = TerminalShellRef {
            handle: self.handle.clone(),
            shell_id: shell,
        };
        cx.spawn(async move |this, cx| {
            if !answer.await || !cx.update(|cx| began.lasts(cx)) {
                return;
            }
            let _ = this.update(cx, |s, cx| {
                s.ending.insert(asked.shell_id.clone());
                cx.notify();
            });
            let rpc = cx.update(|cx| stores.connection.read(cx).rpc());
            let ended = rpc.call::<methods::TerminalEndShell>(&asked).await;
            let gone = ended.is_ok();
            if let Err(e) = ended {
                log::warn!("terminal.endShell: {e}");
                cx.update(|cx| {
                    if began.lasts(cx) && e.code.as_str() != SESSION_ENDED {
                        let text = cx.l10n().terminal_end_shell_failed();
                        stores
                            .toasts
                            .update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
                    }
                });
            }
            // A list opened since, which left the shell out, has it again too.
            cx.update(|cx| {
                if !gone
                    && let Some(open) = sheet::current::<Self>(cx)
                    && open.entity_id() != this.entity_id()
                {
                    open.update(cx, |s, cx| s.load(cx));
                }
            });
            let _ = this.update(cx, |s, cx| {
                s.ending.remove(&asked.shell_id);
                if gone && let Listed::Shells(shells) = &mut s.listed {
                    shells.retain(|shell| shell.id != asked.shell_id);
                }
                cx.notify();
                s.load(cx)
            });
        })
        .detach();
    }

    fn done(&mut self, cx: &mut Context<Self>) {
        cx.defer(|cx| {
            if sheet::current::<ShellsSheet>(cx).is_some() {
                sheet::dismiss(cx);
            }
        });
    }

    fn row(&self, i: usize, shell: &TerminalShellDto, cx: &mut Context<Self>) -> AnyElement {
        let t = cx.conduit().clone();
        let (r, m) = (t.roles, t.metrics);
        let l = cx.l10n().clone();
        let name = name(shell, &l);
        let when = shell.started_at_ms.map(|ms| {
            let (when, _) = dates::stamp(ms, &Local::now(), &l);
            l.terminal_shell_started(&when)
        });
        let chat = chat_of(shell, &l);
        let spoken = [Some(name.clone()), chat.clone(), when.clone()]
            .into_iter()
            .flatten()
            .chain(shell.shown.then(|| l.terminal_shell_shown()))
            .collect::<Vec<_>>()
            .join(", ");
        let button = |id: &str, label: String| {
            Button::new(
                ElementId::Name(format!("terminal-shell-{id}-{i}").into()),
                label,
            )
        };
        let (show, end) = (shell.id.clone(), shell.id.clone());
        let (view, ending) = (cx.entity().downgrade(), cx.entity().downgrade());
        div()
            .id(ElementId::Name(format!("terminal-shell-{i}").into()))
            .role(Role::ListItem)
            .aria_label(SharedString::from(spoken))
            .px(px(12.))
            .py(px(8.))
            .flex()
            .items_center()
            .gap(px(8.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(
                        text(name, m.control, r.text)
                            .font_weight(FontWeight::MEDIUM)
                            .truncate(),
                    )
                    .children(chat.map(|chat| text(chat, m.small, r.text_subtle).truncate()))
                    .children(when.map(|when| text(when, m.small, r.text_subtle))),
            )
            .children(match shell.shown {
                true => {
                    Some(text(l.terminal_shell_shown(), m.small, r.text_subtle).into_any_element())
                }
                false => opens(shell).then(|| {
                    button("open", l.desktop_terminal_open())
                        .on_click(Rc::new(move |_, _, cx| {
                            view.update(cx, |s, cx| s.show(show.clone(), cx)).ok();
                        }))
                        .into_any_element()
                }),
            })
            .child(
                button("end", l.terminal_end_shell())
                    .danger()
                    .on_click(Rc::new(move |_, window, cx| {
                        ending
                            .update(cx, |s, cx| s.end(end.clone(), window, cx))
                            .ok();
                    })),
            )
            .into_any_element()
    }
}

impl SheetBody for ShellsSheet {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.done(cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        cx.l10n().terminal_shells().into()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let view = cx.entity().downgrade();
        Some(
            div()
                .w_full()
                .flex()
                .justify_end()
                .child(
                    Button::new("terminal-shells-done", l.done())
                        .primary()
                        .on_click(Rc::new(move |_, _, cx| {
                            view.update(cx, |s, cx| s.done(cx)).ok();
                        })),
                )
                .into_any_element(),
        )
    }
}

impl Render for ShellsSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let (r, m) = (t.roles, t.metrics);
        let l = cx.l10n().clone();
        let word = |words: String| {
            div()
                .id("terminal-shells-word")
                .role(Role::Status)
                .aria_label(SharedString::from(words.clone()))
                .py(px(16.))
                .child(text(words, m.control, r.text_subtle))
                .into_any_element()
        };
        let body = match self.shown() {
            None if self.listed == Listed::Loading => word(l.desktop_loading()),
            None => word(l.terminal_shells_failed()),
            Some(shells) if shells.is_empty() => word(l.terminal_shells_none()),
            Some(shells) => {
                let (mut own, mut others) = (vec![], vec![]);
                for (i, shell) in shells.iter().enumerate() {
                    let group = match shell.chat_kind {
                        None => &mut own,
                        Some(_) => &mut others,
                    };
                    group.push(self.row(i, shell, cx));
                }
                let own = match own.is_empty() {
                    true => word(l.terminal_shells_none()),
                    false => grouped(own, cx).into_any_element(),
                };
                let others = (!others.is_empty()).then(|| {
                    let title = heading(
                        "terminal-shells-others",
                        l.terminal_shells_other_chats(),
                        2,
                        m.small,
                        FontWeight::SEMIBOLD,
                        r.text_subtle,
                    );
                    [
                        div().pt(px(16.)).pb(px(6.)).child(title).into_any_element(),
                        grouped(others, cx).into_any_element(),
                    ]
                });
                div()
                    .id("terminal-shells")
                    .role(Role::List)
                    .aria_label(SharedString::from(l.terminal_shells()))
                    .max_h(px(360.))
                    .overflow_y_scroll()
                    .child(own)
                    .children(others.into_iter().flatten())
                    .into_any_element()
            }
        };
        div()
            .id("terminal-shells-sheet")
            .track_focus(&self.focus)
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(heading(
                "terminal-shells-title",
                l.terminal_shells(),
                1,
                m.body + 2.,
                FontWeight::SEMIBOLD,
                r.text,
            ))
            .children(self.failed.then(|| {
                let words = l.terminal_open_shell_failed();
                div()
                    .id("terminal-shells-failed")
                    .role(Role::Status)
                    .aria_label(SharedString::from(words.clone()))
                    .child(text(words, m.control, r.danger))
            }))
            .child(body)
            .child(text(self.note(&l), m.small, r.text_subtle))
    }
}
