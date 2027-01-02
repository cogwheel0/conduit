//! NotePane's toolbar, its overflow menu and the format bar, moved out of pane.rs whole.

use super::*;

impl NotePane {
    /// The toolbar's buttons for this note (the area pane draws them at its
    /// trailing edge).
    pub fn toolbar(&mut self, t: &ConduitTheme, cx: &mut Context<Self>) -> Option<AnyElement> {
        if self.load != Load::Ready {
            return None;
        }
        let l = self.l(cx);
        let editable = self.editable();
        let id = self.id.clone();
        let dictating = self.dictation.read(cx).is_active();
        let menu_button = |key: &'static str, glyph: IconName, label: String, menu: MenuBuilder| {
            IconButton::new(key, glyph, label)
                .size(28., 16.)
                .on_click(Rc::new(
                    move |e: &ClickEvent, window: &mut Window, cx: &mut App| {
                        let position = e.position();
                        menu(window, cx).show(position, window, cx);
                    },
                ))
        };
        let note_id = id.clone();
        let ai_menu: MenuBuilder = {
            let l = l.clone();
            Rc::new(move |_, _| {
                NativeMenu::new()
                    .menu(
                        l.generate_title(),
                        Box::new(PaneCommand {
                            note_id: note_id.clone(),
                            command: Command::GenerateTitle,
                        }),
                    )
                    .menu(
                        l.enhance_note(),
                        Box::new(PaneCommand {
                            note_id: note_id.clone(),
                            command: Command::Enhance,
                        }),
                    )
            })
        };
        let summary = self.detail.as_ref().map(|d| d.summary.clone());
        let more_menu: MenuBuilder = {
            let l = l.clone();
            Rc::new(move |_, _| match &summary {
                Some(s) => super::super::note_menu(s, &l),
                None => NativeMenu::new(),
            })
        };
        let pages = self.pages().to_vec();
        let page_title = pages
            .iter()
            .find(|p| p.id == self.page_id)
            .map(|p| p.title.clone());
        let pages_menu: MenuBuilder = {
            let (note_id, current) = (id.clone(), self.page_id.clone());
            let pages = pages.clone();
            Rc::new(move |_, _| {
                let mut menu = NativeMenu::new();
                for page in &pages {
                    let indent = "    ".repeat(page.depth.max(0) as usize);
                    menu = menu.menu_with_check(
                        format!("{indent}{}", page.title),
                        page.id == current,
                        Box::new(PaneCommand {
                            note_id: note_id.clone(),
                            command: Command::ShowPage(page.id.clone()),
                        }),
                    );
                }
                menu
            })
        };
        let entity = cx.entity().downgrade();
        let act = |command: Command| -> ClickHandler {
            let entity = entity.clone();
            Rc::new(move |_, window, cx| {
                let command = command.clone();
                entity.update(cx, |p, cx| p.run(command, window, cx)).ok();
            })
        };
        let can_share = self.detail.as_ref().is_some_and(|d| d.summary.can_share);
        let share: ClickHandler = {
            let (stores, id) = (self.stores.clone(), id.clone());
            Rc::new(move |_, window, cx| {
                super::super::run(&stores, &id, super::super::NoteCommand::Share, window, cx)
            })
        };
        let r = t.roles;
        Some(
            div()
                .flex()
                .items_center()
                .gap(px(2.))
                .when(!pages.is_empty(), |d| {
                    d.child(
                        Button::new("note-pages", page_title.unwrap_or_else(|| l.note_pages()))
                            .ghost()
                            .icon(IconName::Layers)
                            .on_click({
                                let pages_menu = pages_menu.clone();
                                Rc::new(move |e: &ClickEvent, window: &mut Window, cx: &mut App| {
                                    let position = e.position();
                                    pages_menu(window, cx).show(position, window, cx)
                                })
                            }),
                    )
                })
                .when(editable, |d| {
                    d.child(
                        IconButton::new(
                            "note-attach",
                            IconName::Paperclip,
                            l.desktop_attach_file(),
                        )
                        .size(28., 16.)
                        .on_click(act(Command::AttachFile)),
                    )
                    .child(
                        IconButton::new(
                            "note-dictate",
                            if dictating {
                                IconName::CircleStop
                            } else {
                                IconName::Mic
                            },
                            if dictating {
                                l.desktop_stop_dictation()
                            } else {
                                l.start_dictation()
                            },
                        )
                        .size(28., 16.)
                        .active(dictating)
                        .shortcut(conduit_components::views::focus::hints(cx).dictate.clone())
                        .on_click(act(Command::Dictate)),
                    )
                    .child(
                        IconButton::new("note-record", IconName::AudioLines, l.record_audio())
                            .size(28., 16.)
                            .disabled(self.recorder.is_some())
                            .on_click(act(Command::RecordAudio)),
                    )
                    .child(menu_button(
                        "note-ai",
                        IconName::Sparkles,
                        l.desktop_note_ai_actions(),
                        ai_menu,
                    ))
                })
                // In the place of the button that started it.
                .when(self.ai == Some(AiAction::Enhance), |d| {
                    d.child(
                        IconButton::new(
                            "note-ai",
                            IconName::CircleStop,
                            l.desktop_stop_generating(),
                        )
                        .size(28., 16.)
                        .active(true)
                        .shortcut(conduit_components::views::focus::hints(cx).stop.clone())
                        .on_click(act(Command::StopEnhancing)),
                    )
                })
                .when(can_share, |d| {
                    d.child(
                        IconButton::new(
                            "note-share",
                            IconName::Users,
                            l.desktop_share_access_ellipsis(),
                        )
                        .size(28., 16.)
                        .on_click(share),
                    )
                })
                .child(menu_button(
                    "note-more",
                    IconName::Ellipsis,
                    l.more(),
                    more_menu,
                ))
                .child(
                    div()
                        .w(px(2.))
                        .h(px(16.))
                        .bg(r.divider)
                        .mx(px(2.))
                        .opacity(0.),
                )
                .into_any_element(),
        )
    }

    /// The toolbar's width as [`Self::toolbar`] draws it: its known sizes
    /// (28 pt buttons 2 apart in a capsule padded 2, the Pages button's
    /// label measured), for deciding when a narrow header folds it.
    pub fn toolbar_width(&self, window: &Window, cx: &App) -> f32 {
        if self.load != Load::Ready {
            return 0.;
        }
        let editable = self.editable();
        let can_share = self.detail.as_ref().is_some_and(|d| d.summary.can_share);
        let stops = self.ai == Some(AiAction::Enhance);
        let buttons = 1 + if editable { 4 } else { usize::from(stops) } + usize::from(can_share);
        let pages = (!self.pages().is_empty()).then(|| {
            let l = self.l(cx);
            let label = self
                .pages()
                .iter()
                .find(|p| p.id == self.page_id)
                .map(|p| p.title.clone())
                .unwrap_or_else(|| l.note_pages());
            let m = cx.conduit().metrics;
            12. + 14.
                + 6.
                + crate::views::panes::text_width(&label, m.control, FontWeight::MEDIUM, window)
                + 12.
        });
        // The buttons, the Pages button, the hidden 6 pt spacer at the end.
        let items = buttons + usize::from(pages.is_some()) + 1;
        buttons as f32 * 28. + pages.unwrap_or(0.) + 6. + 2. * (items - 1) as f32 + 4.
    }

    /// The toolbar's controls as menu entries, for the header's More once a
    /// narrow header folds them: Pages, Attach File, Dictation, Record
    /// Audio, AI Actions, Share Access, then the note's own menu, each
    /// doing what its button does.
    pub fn toolbar_menu(&self, cx: &App) -> Option<NativeMenu> {
        if self.load != Load::Ready {
            return None;
        }
        let l = self.l(cx);
        let id = self.id.clone();
        let command = |command: Command| -> Box<dyn gpui_kit::Action> {
            Box::new(PaneCommand {
                note_id: id.clone(),
                command,
            })
        };
        let mut menu = NativeMenu::new();
        let pages = self.pages().to_vec();
        if !pages.is_empty() {
            let mut sub = NativeMenu::new();
            for page in &pages {
                let indent = "    ".repeat(page.depth.max(0) as usize);
                sub = sub.menu_with_check(
                    format!("{indent}{}", page.title),
                    page.id == self.page_id,
                    command(Command::ShowPage(page.id.clone())),
                );
            }
            menu = menu.submenu(l.note_pages(), sub);
        }
        if self.editable() {
            let dictating = self.dictation.read(cx).is_active();
            menu = menu
                .menu(l.desktop_attach_file(), command(Command::AttachFile))
                .menu(
                    if dictating {
                        l.desktop_stop_dictation()
                    } else {
                        l.start_dictation()
                    },
                    command(Command::Dictate),
                )
                .menu_with_disabled(
                    l.record_audio(),
                    self.recorder.is_some(),
                    command(Command::RecordAudio),
                )
                .submenu(
                    l.desktop_note_ai_actions(),
                    NativeMenu::new()
                        .menu(l.generate_title(), command(Command::GenerateTitle))
                        .menu(l.enhance_note(), command(Command::Enhance)),
                );
        }
        if self.ai == Some(AiAction::Enhance) {
            menu = menu.menu(l.desktop_stop_generating(), command(Command::StopEnhancing));
        }
        if let Some(d) = self.detail.as_ref() {
            if d.summary.can_share {
                menu = menu.menu(
                    l.desktop_share_access_ellipsis(),
                    Box::new(super::super::NoteMenu {
                        note_id: id.clone(),
                        command: super::super::NoteCommand::Share,
                    }),
                );
            }
            menu = menu
                .separator()
                .submenu(l.more(), super::super::note_menu(&d.summary, &l));
        }
        Some(menu)
    }

    /// There from the first time the note can be edited on, and then only disabled while
    /// it can't be: gone, it would pull the text up.
    pub(super) fn format_bar(
        &mut self,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let editable = self.editable();
        self.format_bar_shown |= editable;
        if !self.format_bar_shown {
            return None;
        }
        let l = self.l(cx);
        let r = t.roles;
        let marks = self.editor.read(cx).active_marks();
        let kind = self.editor.read(cx).active_kind();
        let editor = self.editor.downgrade();
        let mark = |m: Mark| -> ClickHandler {
            let editor = editor.clone();
            Rc::new(move |_, window, cx| {
                editor
                    .update(cx, |e, cx| {
                        e.toggle_mark(m, cx);
                        let f = e.focus.clone();
                        window.focus(&f, cx);
                    })
                    .ok();
            })
        };
        let style = |k: BlockKind| -> ClickHandler {
            let editor = editor.clone();
            Rc::new(move |_, window, cx| {
                editor
                    .update(cx, |e, cx| {
                        e.toggle_kind(k, cx);
                        let f = e.focus.clone();
                        window.focus(&f, cx);
                    })
                    .ok();
            })
        };
        let link: ClickHandler = {
            let editor = editor.clone();
            Rc::new(move |_, _, cx| {
                editor.update(cx, |e, cx| e.request_link(cx)).ok();
            })
        };
        let button = |key: &'static str,
                      glyph: IconName,
                      label: String,
                      chord: &str,
                      on: bool,
                      h: ClickHandler| {
            IconButton::new(key, glyph, label)
                .size(28., 15.)
                .active(on)
                .disabled(!editable)
                .shortcut(Some(SharedString::from(chord.to_string())))
                .on_click(h)
        };
        // The chords as this OS writes them, from the table the editor's
        // keys follow.
        let keys =
            |key: crate::keymap::AreaKey| crate::keymap::shown(&crate::keymap::area_stroke(key));
        let style_label = match kind {
            BlockKind::Heading(1) => l.desktop_note_style_title(),
            BlockKind::Heading(2) => l.desktop_note_style_heading(),
            BlockKind::Heading(_) => l.desktop_note_style_subheading(),
            _ => l.desktop_note_style_body(),
        };
        let note_id = self.id.clone();
        let style_menu = move |e: &ClickEvent, window: &mut Window, cx: &mut App| {
            let l = cx.l10n().clone();
            let item = |label: String, k: BlockKind| (label, k);
            let mut menu = NativeMenu::new();
            for (label, k) in [
                item(l.desktop_note_style_title(), BlockKind::Heading(1)),
                item(l.desktop_note_style_heading(), BlockKind::Heading(2)),
                item(l.desktop_note_style_subheading(), BlockKind::Heading(3)),
                item(l.desktop_note_style_body(), BlockKind::Paragraph),
            ] {
                menu = menu.menu_with_check(
                    label,
                    kind.same_style(k)
                        || (k == BlockKind::Paragraph && !matches!(kind, BlockKind::Heading(_))),
                    Box::new(PaneCommand {
                        note_id: note_id.clone(),
                        command: Command::Style(k),
                    }),
                );
            }
            menu.show(e.position(), window, cx);
        };
        let bar = div()
            .id("note-format-bar")
            .role(Role::Toolbar)
            .aria_label(l.desktop_note_format())
            .w_full()
            .flex()
            .items_center()
            .justify_center()
            .gap(px(2.))
            .px(px(16.))
            .py(px(4.))
            .border_b_1()
            .border_color(r.divider)
            .child(
                Button::new("note-style", style_label)
                    .ghost()
                    .disabled(!editable)
                    .on_click(Rc::new(style_menu)),
            )
            .child(div().w(px(1.)).h(px(16.)).mx(px(4.)).bg(r.divider))
            .child(button(
                "note-bold",
                IconName::Bold,
                l.desktop_note_bold(),
                &keys(crate::keymap::AreaKey::Bold),
                marks.bold,
                mark(Mark::Bold),
            ))
            .child(button(
                "note-italic",
                IconName::Italic,
                l.desktop_note_italic(),
                &keys(crate::keymap::AreaKey::Italic),
                marks.italic,
                mark(Mark::Italic),
            ))
            .child(button(
                "note-strike",
                IconName::Strikethrough,
                l.desktop_note_strikethrough(),
                &keys(crate::keymap::AreaKey::Strikethrough),
                marks.strike,
                mark(Mark::Strike),
            ))
            .child(button(
                "note-code",
                IconName::Code,
                l.desktop_note_code(),
                &keys(crate::keymap::AreaKey::Code),
                marks.code,
                mark(Mark::Code),
            ))
            .child(button(
                "note-link",
                IconName::Link,
                l.desktop_note_link(),
                &keys(crate::keymap::AreaKey::Link),
                marks.link.is_some(),
                link,
            ))
            .child(div().w(px(1.)).h(px(16.)).mx(px(4.)).bg(r.divider))
            .child(button(
                "note-bullets",
                IconName::List,
                l.desktop_note_bulleted_list(),
                &keys(crate::keymap::AreaKey::BulletedList),
                kind == BlockKind::Bullet,
                style(BlockKind::Bullet),
            ))
            .child(button(
                "note-numbers",
                IconName::ListOrdered,
                l.desktop_note_numbered_list(),
                &keys(crate::keymap::AreaKey::NumberedList),
                kind == BlockKind::Ordered,
                style(BlockKind::Ordered),
            ))
            .child(button(
                "note-checklist",
                IconName::ListTodo,
                l.desktop_note_checklist(),
                &keys(crate::keymap::AreaKey::Checklist),
                matches!(kind, BlockKind::Check(_)),
                style(BlockKind::Check(false)),
            ))
            .child(button(
                "note-quote",
                IconName::TextQuote,
                l.desktop_note_quote(),
                &keys(crate::keymap::AreaKey::Quote),
                kind == BlockKind::Quote,
                style(BlockKind::Quote),
            ))
            .child(button(
                "note-code-block",
                IconName::SquareCode,
                l.desktop_note_code_block(),
                &keys(crate::keymap::AreaKey::CodeBlock),
                kind == BlockKind::Code,
                style(BlockKind::Code),
            ))
            .into_any_element();
        Some(bar)
    }
}
