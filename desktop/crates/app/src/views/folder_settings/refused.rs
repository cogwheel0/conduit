//! Says that the server refused a change of a folder that was answered as saved
//! (`folders.changeRefused`), and offers it again: the words are kept nowhere else.

use std::cell::{Cell, RefCell};

use conduit_protocol::{Event, FolderChangeRefused, events};

use super::renaming::{Chosen, about, account, offer_again};
use super::*;
use crate::stores::connection::ConnectionEvent;
use crate::views::notes::refused_delete::on_another_owner;

pub fn install(stores: &Stores, cx: &mut App) {
    let told = Rc::new(RefCell::new(Vec::<String>::new()));
    let (toasts, dropped) = (stores.toasts.clone(), told.clone());
    on_another_owner(
        stores,
        move |cx| {
            for folder in dropped.take() {
                toasts.update(cx, |t, cx| t.dismiss_about(&about(&folder), cx));
            }
        },
        cx,
    );
    let all = stores.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| {
        let ConnectionEvent::Daemon(event) = event else {
            return;
        };
        let Event::FoldersChangeRefused(refused) = event.as_ref() else {
            return;
        };
        told.borrow_mut().push(refused.change.id.clone());
        say(&all, refused, cx);
    })
    .detach();
    // After the listener, and once it is known who is in charge, as for the chats.
    let (connection, asked) = (stores.connection.clone(), Cell::new(false));
    cx.observe(&stores.accounts, move |accounts, cx| {
        if accounts.read(cx).list.is_some() && !asked.replace(true) {
            connection.update(cx, |c, _| {
                c.subscribe("refused-folders", &[events::FOLDERS_CHANGE_REFUSED], vec![])
            });
        }
    })
    .detach();
}

fn say(stores: &Stores, refused: &FolderChangeRefused, cx: &mut App) {
    let text = cx.l10n().folder_change_refused(&refused.name);
    let change = refused.change.clone();
    let chosen = Chosen {
        system_prompt: change.system_prompt,
        model_ids: change.model_ids,
        knowledge: change.knowledge,
        said: Some(text.clone()),
        ..Default::default()
    };
    let asked = account(stores, cx);
    offer_again(stores.clone(), text, chosen, change.id, asked, cx);
}

#[cfg(test)]
mod tests {
    use conduit_protocol::methods;

    use super::*;
    use crate::views::sheet::bench::bench;

    /// The notice names the folder, and its button opens Folder Settings with the prompt
    /// that was refused, over what the server has, and says why.
    #[gpui_kit::test]
    fn a_refused_prompt_is_said_and_can_be_had_back(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Trips", "systemPrompt": "As it was.",
                "canRename": true, "canWrite": true, "canEditSystemPrompt": true
            }))
            .unwrap(),
        );
        vcx.update(|_, cx| install(&stores, cx));
        let event: FolderChangeRefused = serde_json::from_value(serde_json::json!({
            "name": "Trips", "change": {"id": "f1", "systemPrompt": "Plan by train."}
        }))
        .unwrap();
        stores.connection.update(vcx, |_, cx| {
            cx.emit(ConnectionEvent::Daemon(Box::new(
                Event::FoldersChangeRefused(event),
            )))
        });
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
        let settings = vcx
            .update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
            .expect("Folder Settings");
        settings.read_with(vcx, |s, _| {
            assert_eq!(s.edit.system_prompt, "Plan by train.");
            assert_eq!(s.initial.system_prompt, "As it was.");
            assert_eq!(s.failure.as_deref(), Some(toast.message.as_str()));
        });
    }
}
