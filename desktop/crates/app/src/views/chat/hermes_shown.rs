//! What a Hermes agent wanted to show beside the chat: a line for each, with
//! its whole address. Hermes told the model that it is open. A web page opens
//! with a click, as a link in the answer does; what is on Hermes's computer
//! can only be copied. Where each is, the core says.

use std::rc::Rc;

use conduit_components::assets::IconName;
use conduit_components::theme::{ConduitTheme, with_alpha};
use conduit_components::views::focus::{ControlExt as _, Ring};
use conduit_protocol::{HermesShownDto, HermesShownPlaceDto, MessageBlockDto, NoticeLevel};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClipboardItem, ElementId, Role, SharedString, Window, div, px, relative,
};

use super::rows::{ACTION_SIZE, small_action};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::views::channels::link;

/// How high a line is, of its text's size.
const LINE: f32 = 1.45;

/// The lines of `block`, number `at` of the row `key`.
pub(super) fn hermes_shown_lines(
    key: &str,
    at: usize,
    block: &MessageBlockDto,
    l10n: &L10n,
    t: &ConduitTheme,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let shown = block.hermes_shown.as_deref().filter(|s| !s.is_empty())?;
    let r = t.roles;
    let lines: Vec<AnyElement> = shown
        .iter()
        .enumerate()
        .map(|(n, one)| {
            line(
                &format!("hermes-shown-{key}-{at}-{n}"),
                one,
                l10n,
                t,
                window,
                cx,
            )
        })
        .collect();
    Some(
        div()
            .w_full()
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(
                div()
                    .text_size(px(t.metrics.small))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(l10n.hermes_wanted_to_show())),
            )
            .children(lines)
            .into_any_element(),
    )
}

fn line(
    id: &str,
    shown: &HermesShownDto,
    l10n: &L10n,
    t: &ConduitTheme,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let r = t.roles;
    let m = t.metrics;
    let opens = opens(shown);
    let label = shown.label.clone().filter(|label| !label.is_empty());
    let line = m.control * LINE;
    // First and whole, so that it can be judged before it is opened.
    let address = div()
        .min_w_0()
        .text_size(px(m.control))
        .line_height(relative(LINE))
        .text_color(if opens { r.link } else { r.text })
        .child(SharedString::from(shown.target.clone()));
    let address = if opens {
        let spoken = match &label {
            Some(label) => format!("{}, {label}", shown.target),
            None => shown.target.clone(),
        };
        let shown = shown.clone();
        address
            // As a link in the answer's text: some palettes have no colour for one.
            .text_decoration_1()
            .text_decoration_color(with_alpha(r.link, 0.4))
            .id(ElementId::Name(id.to_string().into()))
            .role(Role::Link)
            .aria_label(SharedString::from(spoken))
            .cursor_pointer()
            .on_click(move |_, _, cx| open(&shown, cx))
            .keyboard_control(Ring::Outset(5.), window, cx)
            .into_any_element()
    } else {
        address.into_any_element()
    };
    let target = shown.target.clone();
    let copies = small_action(
        format!("{id}-copy"),
        IconName::Copy,
        SharedString::from(format!("{}, {}", l10n.copy(), shown.target)),
        false,
        t,
    )
    .tooltip(l10n.copy())
    .on_click(Rc::new(move |_, _, cx| copy(&target, cx)));
    div()
        .flex()
        .flex_col()
        .child(
            div()
                .flex()
                .items_start()
                .gap(px(4.))
                .child(address)
                // Beside the first line, which it makes no higher.
                .child(
                    div()
                        .flex_none()
                        .my(px((line - ACTION_SIZE) / 2.))
                        .child(copies),
                ),
        )
        .when_some(label, |d, label| {
            d.child(
                div()
                    .text_size(px(m.control))
                    .line_height(relative(LINE))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(label)),
            )
        })
        .when(shown.place == HermesShownPlaceDto::HermesComputer, |d| {
            d.child(
                div()
                    .text_size(px(m.small))
                    .line_height(relative(LINE))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(l10n.hermes_shown_on_its_computer())),
            )
        })
        .into_any_element()
}

fn opens(shown: &HermesShownDto) -> bool {
    shown.place == HermesShownPlaceDto::Web
}

fn open(shown: &HermesShownDto, cx: &mut App) {
    if opens(shown) {
        link::clicked(&shown.target, false, cx);
    }
}

fn copy(target: &str, cx: &mut App) {
    cx.write_to_clipboard(ClipboardItem::new_string(target.to_string()));
    let said = cx.l10n().copied_to_clipboard();
    let stores = cx
        .try_global::<crate::AppState>()
        .map(|state| state.stores.clone());
    if let Some(stores) = stores {
        stores
            .toasts
            .update(cx, |t, cx| t.show(NoticeLevel::Info, said, cx));
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::shared_cases;
    use crate::views::chat::markdown::web_link;
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};

    fn shown(target: &str, place: &str) -> HermesShownDto {
        serde_json::from_value(json!({ "target": target, "place": place })).unwrap()
    }

    #[gpui_kit::test]
    fn only_a_web_page_opens_and_the_rest_is_copied(cx: &mut TestAppContext) {
        let daemon = chats();
        let (_stores, _view, vcx) = bench_on_a_chat(&daemon, cx);
        for closed in [
            shown("http://localhost:3000", "hermesComputer"),
            shown("/srv/demo/tides.html", "hermesComputer"),
            shown("intent://tides", "other"),
            shown("https://tides.example.com", "elsewhere"),
            // The same check as a link in the answer.
            shown("file:///srv/demo/tides.html", "web"),
        ] {
            vcx.update(|_, cx| open(&closed, cx));
            assert_eq!(vcx.opened_url(), None, "{closed:?}");
        }
        let page = "https://tides.example.com/today";
        vcx.update(|_, cx| open(&shown(page, "web"), cx));
        assert_eq!(vcx.opened_url().as_deref(), Some(page));

        vcx.update(|_, cx| copy("/srv/demo/tides.html", cx));
        let copied = vcx.update(|_, cx| cx.read_from_clipboard().and_then(|c| c.text()));
        assert_eq!(copied.as_deref(), Some("/srv/demo/tides.html"));
    }

    /// What hosts files call this computer, as the core has them.
    const HOSTS_FILES: [&str; 10] = [
        "localhost.localdomain",
        "localhost4",
        "localhost4.localdomain4",
        "localhost6",
        "localhost6.localdomain6",
        "ip6-localhost",
        "ip6-loopback",
        "host.docker.internal",
        "gateway.docker.internal",
        "kubernetes.docker.internal",
    ];

    /// Whether `url` is this computer's own for the parser that opens it.
    fn on_this_computer(url: &url::Url) -> bool {
        match url.host() {
            Some(url::Host::Ipv4(ip)) => ip.is_loopback() || ip.is_unspecified(),
            Some(url::Host::Ipv6(ip)) => {
                ip.is_loopback()
                    || ip.is_unspecified()
                    || ip
                        .to_ipv4()
                        .is_some_and(|ip| ip.is_loopback() || ip.is_unspecified())
            }
            Some(url::Host::Domain(name)) => {
                let name = name.trim_end_matches('.');
                name == "localhost" || name.ends_with(".localhost") || HOSTS_FILES.contains(&name)
            }
            None => false,
        }
    }

    #[test]
    fn the_core_and_what_opens_an_address_read_it_alike() {
        for case in shared_cases::cases("hermes_shown_places.json") {
            let fields = case.take(&["target", "elsewhere", "here"]);
            let target = shared_cases::str_at(fields, "target").unwrap();
            let place = shared_cases::str_at(fields, "elsewhere").unwrap();
            let url = web_link(target);
            if place == "web" {
                let url = url.unwrap_or_else(|| panic!("{}: nothing opens", case.name));
                assert!(!on_this_computer(&url), "{}: {url}", case.name);
                assert!(
                    url.username().is_empty() && url.password().is_none(),
                    "{}: {url}",
                    case.name
                );
            } else if place == "hermesComputer"
                && let Some(url) = url
            {
                assert!(on_this_computer(&url), "{}: {url}", case.name);
            }
        }
    }
}
