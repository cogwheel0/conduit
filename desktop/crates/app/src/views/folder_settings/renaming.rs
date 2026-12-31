//! A folder's new name and icon, when Folder Settings changed nothing else: the daemon
//! lists them at once, so the sheet goes. Refused, a notice opens it again with what was
//! chosen. Quit waits for the answer; refused then, the sheet is back at once and keeps
//! the app.

use conduit_protocol::NoticeLevel;
use futures::FutureExt as _;
use futures::channel::oneshot;
use futures::future::{LocalBoxFuture, Shared};
use gpui_kit::Global;

use super::*;
use crate::stores::toasts::Retry;

/// The name and the icon chosen before, each only where it was changed.
#[derive(Clone)]
pub(super) struct Chosen {
    name: Option<String>,
    icon: Option<Option<String>>,
}

/// The edits not answered yet, for Quit to wait for.
#[derive(Default)]
struct OnTheirWay {
    edits: Vec<Shared<oneshot::Receiver<()>>>,
    quits: bool,
}

impl Global for OnTheirWay {}

/// Has Quit wait until what is returned is dropped.
fn before_quit(cx: &mut App) -> oneshot::Sender<()> {
    if cx.try_global::<OnTheirWay>().is_none() {
        sheet::save_before_quit(cx, |cx| {
            let on_their_way = cx.global_mut::<OnTheirWay>();
            on_their_way
                .edits
                .retain(|edit| edit.clone().now_or_never().is_none());
            on_their_way.quits = !on_their_way.edits.is_empty();
            let edits = on_their_way.edits.clone();
            on_their_way.quits.then(|| {
                Box::pin(async move {
                    futures::future::join_all(edits).await;
                }) as LocalBoxFuture<'static, ()>
            })
        });
    }
    let (answered, answer) = oneshot::channel();
    let on_their_way = cx.default_global::<OnTheirWay>();
    on_their_way
        .edits
        .retain(|edit| edit.clone().now_or_never().is_none());
    on_their_way.edits.push(answer.shared());
    answered
}

impl FolderSettingsSheet {
    /// Whether the name and the icon were all there was to save. The sheet is gone then,
    /// unless another folder has the name.
    pub(super) fn renames(&mut self, window: &mut Window, cx: &mut Context<Self>) -> bool {
        let rest = FolderEdit {
            name: self.initial.name.clone(),
            icon: self.initial.icon.clone(),
            ..self.edit.clone()
        };
        if rest != self.initial {
            return false;
        }
        // What is refused here already keeps the sheet, and what is in it.
        let name = self.edit.name.trim();
        let chosen = Chosen {
            name: (name != self.initial.name.trim()).then(|| self.edit.name.clone()),
            icon: (self.edit.icon != self.initial.icon).then(|| self.edit.icon.clone()),
        };
        let list = self.stores.chat_list.read(cx);
        let parent = list
            .folder(&self.folder_id)
            .and_then(|f| f.parent_id.clone());
        if chosen.name.is_some()
            && list.folder_name_taken(name, parent.as_deref(), Some(&self.folder_id))
        {
            self.name_is_taken(window, cx);
            return true;
        }
        let (stores, before) = (self.stores.clone(), self.initial.name.clone());
        send(stores, before, chosen, self.update_request(), cx);
        sheet::dismiss(cx);
        true
    }

    /// Says that another folder has the name, under its field, and brings that into view.
    pub(super) fn name_is_taken(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.name_taken = Some(cx.l10n().folder_name_taken(self.edit.name.trim()));
        forms::focus_invalid(&self.name, window, cx);
        sheet::scroll_to(0., cx);
        cx.notify();
    }

    /// What was chosen before, over the settings as they are now.
    pub(super) fn fill_in_chosen(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(Chosen { name, icon }) = self.chosen.take() else {
            return;
        };
        if let Some(name) = name {
            self.name
                .update(cx, |s, cx| s.set_value(name.clone(), window, cx));
            self.edit.name = name;
        }
        if let Some(icon) = icon {
            self.edit.icon = icon;
        }
        cx.notify();
    }
}

fn account(stores: &Stores, cx: &App) -> Option<String> {
    stores.accounts.read(cx).active().map(|a| a.id.clone())
}

fn send(stores: Stores, before: String, chosen: Chosen, update: FolderUpdate, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let asked = account(&stores, cx);
    let answered = before_quit(cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = rpc.call::<methods::FoldersUpdate>(&update).await;
        cx.update(|cx| {
            stores.chat_list.update(cx, |c, cx| c.refresh(cx));
            let Err(e) = result else { return };
            log::warn!("folders.update: {e}");
            if account(&stores, cx) == asked {
                offer_again(stores, &before, chosen, update.id, asked, cx);
            }
        });
        drop(answered);
    })
    .detach();
}

fn offer_again(
    stores: Stores,
    before: &str,
    chosen: Chosen,
    folder_id: String,
    asked: Option<String>,
    cx: &mut App,
) {
    let text = cx.l10n().desktop_folder_edit_refused(before);
    let label = cx.l10n().desktop_folder_settings_menu();
    let about = format!("folder-edit:{folder_id}");
    let toasts = stores.toasts.clone();
    // Pressed, its window is the active one, and busy until the press is over.
    let run = Retry::new(move |cx| {
        let (stores, folder_id) = (stores.clone(), folder_id.clone());
        let (chosen, asked) = (chosen.clone(), asked.clone());
        cx.defer(move |cx| {
            let same = account(&stores, cx) == asked;
            let main = |cx: &App| cx.try_global::<crate::AppState>()?.main_window;
            let window = cx.active_window().or_else(|| main(cx));
            let Some(window) = window.filter(|_| same) else {
                return;
            };
            let _ = window.update(cx, |_, window, cx| {
                sheet::open(window, WIDTH, cx, move |w, cx| {
                    let mut settings = FolderSettingsSheet::new(stores, folder_id, w, cx);
                    settings.chosen = Some(chosen);
                    settings
                })
            });
        })
    });
    // Nobody would see a notice of an app that is quitting.
    if std::mem::take(&mut cx.default_global::<OnTheirWay>().quits) {
        return (run.0)(cx);
    }
    toasts.update(cx, |t, cx| {
        t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
    });
}

#[cfg(test)]
mod tests {
    use gpui_kit::VisualTestContext;

    use super::*;
    use crate::views::sheet::bench::bench;

    /// The sheet goes with the press. Refused, a notice names the folder, and its button
    /// brings the sheet back with the name and the icon chosen.
    #[gpui_kit::test]
    fn a_new_icon_alone_closes_the_sheet_and_a_refusal_offers_it_again(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Trips", "systemPrompt": "Plan trips.",
                "canRename": true, "canWrite": true, "canEditSystemPrompt": true
            }))
            .unwrap(),
        );
        vcx.update(|window, cx| super::super::open(stores.clone(), "f1", window, cx));
        vcx.run_until_parked();
        let open = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
        };
        let held = daemon.hold::<methods::FoldersUpdate>();
        let settings = open(vcx).expect("Folder Settings");
        settings.update_in(vcx, |s, window, cx| {
            s.set_icon(Some("rocket".into()), cx);
            s.save(window, cx);
        });
        vcx.run_until_parked();
        assert!(open(vcx).is_none(), "it waited");
        let asked = &daemon.calls::<methods::FoldersUpdate>()[0];
        assert_eq!(asked["icon"], "rocket");

        // No answer was given: refused.
        held.release();
        vcx.run_until_parked();
        let toast = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.last().cloned())
            .expect("a notice");
        assert!(toast.message.contains("Trips"), "{}", toast.message);
        vcx.update(|window, cx| {
            window.activate_window();
            (toast.retry.expect("a button").0)(cx)
        });
        vcx.run_until_parked();
        let settings = open(vcx).expect("Folder Settings again");
        settings.read_with(vcx, |s, _| {
            assert_eq!(s.edit.icon.as_deref(), Some("rocket"));
            assert_eq!(s.edit.name, "Trips");
            assert!(s.is_dirty());
        });
    }

    /// Quit waits for an edit on its way. Refused then, the sheet is there again with what
    /// was chosen, over the folder as it is by now, and the app stays.
    #[gpui_kit::test]
    fn quit_waits_for_an_edit_and_a_refusal_keeps_the_app(cx: &mut gpui_kit::TestAppContext) {
        use std::cell::Cell;
        let (daemon, stores, vcx) = bench(cx);
        let folder = |name: &str| {
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": name, "canRename": true, "canWrite": true
            }))
            .unwrap()
        };
        let quits = Rc::new(Cell::new(0));
        vcx.update(|window, _| window.activate_window());
        for refused in [false, true] {
            daemon.returns::<methods::FoldersGet>(folder("Trips"));
            vcx.update(|window, cx| super::super::open(stores.clone(), "f1", window, cx));
            vcx.run_until_parked();
            let open = |vcx: &mut VisualTestContext| {
                vcx.update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
            };
            if !refused {
                daemon.once::<methods::FoldersUpdate>(Ok(folder("Trips")));
            }
            let held = daemon.hold::<methods::FoldersUpdate>();
            open(vcx)
                .expect("Folder Settings")
                .update_in(vcx, |s, window, cx| {
                    s.set_icon(Some("rocket".into()), cx);
                    s.save(window, cx);
                });
            vcx.run_until_parked();
            quits.set(0);
            let counted = quits.clone();
            vcx.update(|_, cx| {
                sheet::quit_with(cx, Rc::new(move |_| counted.set(counted.get() + 1)))
            });
            vcx.run_until_parked();
            assert_eq!(quits.get(), 0, "it didn't wait");
            // Another device renamed it meanwhile.
            daemon.returns::<methods::FoldersGet>(folder("Holidays"));
            held.release();
            vcx.run_until_parked();
            assert_eq!(quits.get(), usize::from(!refused));
            let Some(settings) = open(vcx) else {
                assert!(!refused, "the sheet is not back");
                continue;
            };
            settings.read_with(vcx, |s, _| {
                assert_eq!(s.edit.name, "Holidays");
                let update = s.update_request();
                assert_eq!((update.name, update.icon), (None, Some("rocket".into())));
            });
        }
    }

    /// A name another folder has is said under its field, also to who scrolled away from
    /// it, in the sheet, which stays with what was typed, and nothing is sent.
    #[gpui_kit::test]
    fn a_name_that_is_taken_keeps_the_sheet(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Trips", "canRename": true, "canWrite": true
            }))
            .unwrap(),
        );
        let list = serde_json::from_value(serde_json::json!({
            "chats": [],
            "folders": [{"id": "f1", "name": "Trips"}, {"id": "f2", "name": "Recipes"}],
        }))
        .unwrap();
        stores.chat_list.update(vcx, |c, _| c.list = Some(list));
        vcx.update(|window, cx| super::super::open(stores.clone(), "f1", window, cx));
        vcx.run_until_parked();
        let open = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
        };
        let settings = open(vcx).expect("Folder Settings");
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let low = &mut VisualTestContext::from_window(window, vcx);
        low.simulate_resize(gpui_kit::size(px(WIDTH), px(300.)));
        // Laid out, scrolled as asked for, and laid out there.
        let name_at = |low: &mut VisualTestContext| {
            for _ in 0..3 {
                low.update(|window, cx| window.draw(cx).clear(cx));
            }
            low.debug_bounds("form-field-box").unwrap().top()
        };
        low.update(|_, cx| sheet::scroll_to(1., cx));
        assert!(name_at(low) < px(0.), "the premise");
        settings.update_in(low, |s, window, cx| {
            s.name
                .update(cx, |n, cx| n.set_value("recipes", window, cx));
            s.edit.name = "recipes".into();
            s.save(window, cx);
        });
        vcx.run_until_parked();
        assert!(open(vcx).is_some(), "it went");
        assert!(name_at(low) > px(0.), "it is out of sight");
        settings.read_with(vcx, |s, _| {
            assert!(s.name_taken.as_ref().unwrap().contains("recipes"));
            assert_eq!(s.edit.name, "recipes");
        });
        assert!(daemon.calls::<methods::FoldersUpdate>().is_empty());
    }
}
