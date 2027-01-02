//! The items' switches: each shows the side pressed last, in the list and in its editor,
//! until the daemon has answered.

use conduit_protocol::{NoticeLevel, WorkspaceDetail, WorkspaceItem, WorkspaceToggle, methods};
use gpui_kit::{App, AsyncApp, Context, WeakEntity};

use super::{EditorView, WorkspacePane, active_account, display_name, editor, kind_of};
use crate::l10n::ActiveL10n as _;
use crate::stores::navigation::WorkspaceSection;

fn key(section: WorkspaceSection, id: &str) -> String {
    format!("{}:{id}", section.id())
}

/// The switch of the item `detail` holds.
fn side(detail: &mut WorkspaceDetail) -> Option<&mut bool> {
    None.or(detail.model.as_mut().map(|m| &mut m.active))
        .or(detail.prompt.as_mut().map(|p| &mut p.active))
        .or(detail.tool.as_mut().and_then(|t| t.active.as_mut()))
        .or(detail.skill.as_mut().map(|s| &mut s.active))
}

impl EditorView {
    /// Shows `on` in the editor, and gives the side it had.
    fn turn(&self, on: Option<bool>, cx: &mut App) -> Option<bool> {
        fn turned(detail: &mut Option<WorkspaceDetail>, on: Option<bool>) -> Option<bool> {
            let side = side(detail.as_mut()?)?;
            let had = *side;
            *side = on.unwrap_or(had);
            Some(had)
        }
        match self {
            Self::Model(e) => e.update(cx, |e, cx| {
                if let Some(on) = on {
                    e.has_active(on);
                }
                cx.notify();
                turned(&mut e.detail, on)
            }),
            Self::Prompt(e) => e.update(cx, |e, cx| {
                cx.notify();
                turned(&mut e.detail, on)
            }),
            Self::Tool(e) => e.update(cx, |e, cx| {
                cx.notify();
                turned(&mut e.detail, on)
            }),
            Self::Skill(e) => e.update(cx, |e, cx| {
                cx.notify();
                turned(&mut e.detail, on)
            }),
            Self::Knowledge(_) => None,
        }
    }
}

impl WorkspacePane {
    pub(super) fn with_pressed(
        &mut self,
        section: WorkspaceSection,
        mut items: Vec<WorkspaceItem>,
    ) -> Vec<WorkspaceItem> {
        for item in &mut items {
            if let Some(active) = &mut item.active {
                *active = self.pressed.shown(&key(section, &item.id), *active);
            }
        }
        items
    }

    /// The open editor has the side `section`'s list came with, unless it was pressed since.
    pub(super) fn editor_follows_list(&mut self, section: WorkspaceSection, cx: &mut App) {
        let Some(editor) = self.editors.get(&section).cloned() else {
            return;
        };
        let Some(id) = editor.item_id(cx) else {
            return;
        };
        let row = self.list(section).items.iter().find(|i| i.id == id);
        if let Some(on) = row.and_then(|item| item.active)
            && self.pressed.pressed(&key(section, &id)).is_none()
        {
            match &editor {
                EditorView::Model(e) => e.update(cx, |e, cx| {
                    e.active_is(on);
                    cx.notify();
                }),
                _ => {
                    editor.turn(Some(on), cx);
                }
            }
        }
    }

    /// Read anew while a press is on its way, the open editor shows that one's side.
    pub(super) fn editor_follows_press(&mut self, section: WorkspaceSection, cx: &mut App) {
        let Some(editor) = self.editors.get(&section).cloned() else {
            return;
        };
        let id = editor.item_id(cx);
        if let Some(on) = id.and_then(|id| self.pressed.pressed(&key(section, &id))) {
            editor.turn(Some(on), cx);
        }
    }

    /// Shows item `id` as `on` wherever it is drawn, and gives the side it had.
    fn show_switch(
        &mut self,
        section: WorkspaceSection,
        id: &str,
        on: Option<bool>,
        cx: &mut Context<Self>,
    ) -> Option<bool> {
        let row = self.list(section).items.iter_mut().find(|i| i.id == id);
        let listed = row.and_then(|item| item.active.as_mut()).map(|active| {
            let had = *active;
            *active = on.unwrap_or(had);
            had
        });
        if let Some(item) = self.list(section).leaving.saved(id) {
            item.active = on.or(item.active);
        }
        let editor = (self.editors.get(&section).cloned())
            .filter(|editor| editor.item_id(cx).as_deref() == Some(id));
        let edited = editor.and_then(|editor| editor.turn(on, cx));
        cx.notify();
        listed.or(edited)
    }

    /// Switches item `id` on or off: shown at once, and as the server has it where that
    /// is refused.
    pub fn toggle(&mut self, section: WorkspaceSection, id: String, cx: &mut Context<Self>) {
        let on = !self.show_switch(section, &id, None, cx).unwrap_or(true);
        self.show_switch(section, &id, Some(on), cx);
        let number = self.pressed.press(&key(section, &id), on, !on);
        let call = self.rpc.call::<methods::WorkspaceToggle>(&WorkspaceToggle {
            kind: kind_of(section),
            id: id.clone(),
            active: on,
        });
        let account = active_account(&self.stores, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another account's lists now.
                if active_account(&s.stores, cx) != account {
                    return;
                }
                let key = key(section, &id);
                if let Some(on) = result.as_ref().ok().and_then(|item| item.active) {
                    s.pressed.confirmed(&key, number, on);
                }
                // Or pressed once more since.
                let Some(said) = s.pressed.answered(&key, number) else {
                    return;
                };
                match result {
                    Ok(item) => {
                        s.show_switch(section, &id, item.active, cx);
                        let row = s.list(section).items.iter_mut().find(|i| i.id == id);
                        if let Some(row) = row {
                            row.active = item.active;
                        }
                    }
                    Err(e) => {
                        log::warn!("workspace.toggle: {e}");
                        s.show_switch(section, &id, Some(said), cx);
                        let l = cx.l10n().clone();
                        let row = s.list(section).items.iter().find(|i| i.id == id);
                        let name = row.map_or_else(|| id.clone(), display_name);
                        let what = l.desktop_hermes_setting_save_failed(&name);
                        let text = editor::refused_text(&e, what, &l);
                        s.toast(NoticeLevel::Error, text, cx);
                        s.load(section, false, cx);
                    }
                }
            });
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{WorkspaceKind, WorkspacePage};
    use gpui_kit::AppContext as _;
    use serde_json::json;

    use super::*;

    /// The list and the open editor show the side pressed last, each press names the
    /// side it wants, and a refusal shows the server's again.
    #[gpui_kit::test]
    fn an_item_goes_over_with_the_press(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let skill =
            |on: bool| json!({"kind": "skills", "id": "tides", "name": "Tides", "active": on});
        let page = |on: bool| -> WorkspacePage {
            serde_json::from_value(json!({"kind": "skills", "items": [skill(on)], "total": 1}))
                .unwrap()
        };
        let item = |on: bool| -> WorkspaceItem { serde_json::from_value(skill(on)).unwrap() };
        daemon.returns::<methods::WorkspaceList>(page(true));
        daemon.returns::<methods::WorkspaceGet>(editor::bench::detail(
            WorkspaceKind::Skills,
            json!({"id": "tides", "name": "Tides", "active": true}),
        ));
        let pane = vcx.update(|window, cx| {
            let stores = stores.clone();
            cx.new(|cx| WorkspacePane::new(stores, WorkspaceSection::Skills, window, cx))
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| {
                p.open_now(WorkspaceSection::Skills, Some("tides".into()), window, cx)
            })
        });
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.update(vcx, |p, cx| {
                let editor = p.editors[&WorkspaceSection::Skills].clone();
                let row = p.list(WorkspaceSection::Skills).items[0].active;
                (row, editor.turn(None, cx))
            })
        };
        let press = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.update(vcx, |p, cx| {
                p.toggle(WorkspaceSection::Skills, "tides".into(), cx)
            });
        };
        assert_eq!(shown(vcx), (Some(true), Some(true)));

        daemon.returns::<methods::WorkspaceToggle>(item(false));
        let held = daemon.hold::<methods::WorkspaceToggle>();
        for on in [false, true, false] {
            press(vcx);
            assert_eq!(shown(vcx), (Some(on), Some(on)));
        }
        let asked: Vec<_> = (daemon.calls::<methods::WorkspaceToggle>().iter())
            .map(|call| call["active"].clone())
            .collect();
        assert_eq!(asked, [json!(false), json!(true), json!(false)]);
        pane.update(vcx, |p, cx| p.load(WorkspaceSection::Skills, false, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx).0, Some(false), "a list from before it");
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), (Some(false), Some(false)));

        daemon.returns::<methods::WorkspaceList>(page(false));
        daemon.once::<methods::WorkspaceToggle>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        press(vcx);
        assert_eq!(shown(vcx), (Some(true), Some(true)));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), (Some(false), Some(false)), "refused");

        // On goes through, off is refused, and the list comes later.
        daemon.returns::<methods::WorkspaceList>(page(true));
        daemon.once::<methods::WorkspaceToggle>(Ok(item(true)));
        daemon.once::<methods::WorkspaceToggle>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        let list = daemon.hold::<methods::WorkspaceList>();
        press(vcx);
        press(vcx);
        assert_eq!(shown(vcx), (Some(false), Some(false)));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), (Some(true), Some(true)), "as confirmed before");
        list.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), (Some(true), Some(true)));

        // Another device switched it: the list says so, and the editor with it.
        daemon.returns::<methods::WorkspaceList>(page(false));
        pane.update(vcx, |p, cx| p.load(WorkspaceSection::Skills, false, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), (Some(false), Some(false)));
    }

    /// A model's switch pressed in the list leaves its open editor with nothing to save, also
    /// once that was refused, and one with changes of its own as it was.
    #[gpui_kit::test]
    fn a_press_in_the_list_is_no_change_of_the_open_model(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let model = json!({"id": "tides", "name": "Tides", "active": true});
        let row =
            |on: bool| json!({"kind": "models", "id": "tides", "name": "Tides", "active": on});
        let page: WorkspacePage =
            serde_json::from_value(json!({"kind": "models", "items": [row(true)], "total": 1}))
                .unwrap();
        daemon.returns::<methods::WorkspaceList>(page);
        daemon
            .returns::<methods::WorkspaceGet>(editor::bench::detail(WorkspaceKind::Models, model));
        let pane = vcx.update(|window, cx| {
            let stores = stores.clone();
            cx.new(|cx| WorkspacePane::new(stores, WorkspaceSection::Models, window, cx))
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| {
                p.open_now(WorkspaceSection::Models, Some("tides".into()), window, cx)
            })
        });
        vcx.run_until_parked();
        let editor = pane.read_with(vcx, |p, _| p.editors[&WorkspaceSection::Models].clone());
        let EditorView::Model(open) = &editor else {
            panic!("a model's editor")
        };
        // The side its switch draws, and whether there is something to save.
        let state = |vcx: &mut gpui_kit::VisualTestContext| {
            let drawn = open.read_with(vcx, |e, _| e.model.active);
            let had = vcx.update(|_, cx| editor.turn(None, cx));
            assert_eq!(had, Some(drawn));
            (drawn, vcx.update(|_, cx| editor.is_dirty(cx)))
        };
        let refused = || Err(conduit_daemon::protocol::error("server.error", "refused"));
        let press = |vcx: &mut gpui_kit::VisualTestContext| {
            daemon.once::<methods::WorkspaceToggle>(refused());
            pane.update(vcx, |p, cx| {
                p.toggle(WorkspaceSection::Models, "tides".into(), cx)
            });
        };
        assert_eq!(state(vcx), (true, false));
        press(vcx);
        assert_eq!(state(vcx), (false, false), "pressed");
        vcx.run_until_parked();
        assert_eq!(state(vcx), (true, false), "refused");

        open.update(vcx, |e, _| e.model.hidden = !e.model.hidden);
        assert_eq!(state(vcx), (true, true), "changed");
        press(vcx);
        assert_eq!(state(vcx), (false, true), "and pressed");
        vcx.run_until_parked();
        assert_eq!(state(vcx), (true, true), "and refused");

        // The switch changed in the editor stays unsaved over a list read again, and is
        // nothing to save any more once the server has it so.
        open.update(vcx, |e, _| {
            e.model.hidden = !e.model.hidden;
            e.model.active = false;
        });
        for (listed, dirty) in [(true, true), (false, false)] {
            daemon.returns::<methods::WorkspaceList>(
                serde_json::from_value(json!({
                    "kind": "models", "items": [row(listed)], "total": 1
                }))
                .unwrap(),
            );
            pane.update(vcx, |p, cx| p.load(WorkspaceSection::Models, false, cx));
            vcx.run_until_parked();
            assert!(!open.read_with(vcx, |e, _| e.model.active));
            assert_eq!(vcx.update(|_, cx| editor.is_dirty(cx)), dirty);
        }
    }

    /// The item read by its editor from before the press shows the side pressed all the same.
    #[gpui_kit::test]
    fn a_late_read_shows_the_side_pressed(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let skill =
            |on: bool| json!({"kind": "skills", "id": "tides", "name": "Tides", "active": on});
        daemon.returns::<methods::WorkspaceList>(
            serde_json::from_value(json!({"kind": "skills", "items": [skill(true)], "total": 1}))
                .unwrap(),
        );
        daemon.returns::<methods::WorkspaceGet>(editor::bench::detail(
            WorkspaceKind::Skills,
            json!({"id": "tides", "name": "Tides", "active": true}),
        ));
        daemon.returns::<methods::WorkspaceToggle>(serde_json::from_value(skill(false)).unwrap());
        let pane = vcx.update(|window, cx| {
            let stores = stores.clone();
            cx.new(|cx| WorkspacePane::new(stores, WorkspaceSection::Skills, window, cx))
        });
        vcx.run_until_parked();
        let read = daemon.hold::<methods::WorkspaceGet>();
        let answer = daemon.hold::<methods::WorkspaceToggle>();
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| {
                p.open_now(WorkspaceSection::Skills, Some("tides".into()), window, cx);
                p.toggle(WorkspaceSection::Skills, "tides".into(), cx);
            })
        });
        vcx.run_until_parked();
        read.release();
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.update(vcx, |p, cx| {
                let editor = p.editors[&WorkspaceSection::Skills].clone();
                editor.turn(None, cx)
            })
        };
        assert_eq!(shown(vcx), Some(false));
        answer.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some(false));
    }
}
