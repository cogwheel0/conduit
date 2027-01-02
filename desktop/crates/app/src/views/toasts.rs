//! Toasts: `notify.show` and the window's own notices, each with a dismiss
//! button. VoiceOver hears each as the store shows it
//! ([`crate::stores::toasts`]), not from here.
//!
//! In a chat they dock above the composer, and under any other page of the
//! main window, or the setup window's, in a strip of their own: in the layout, so a toast covers no
//! text and no message box. Two exceptions, where they float over the
//! bottom edge: a terminal's console, whose rows must not change, above its
//! ports, and a page with an approval card up, above the card. While the main window has no session to show
//! they float centred under the toolbar. A toast is as wide as its message
//! (at least [`TOAST_MIN_WIDTH`]) and wraps only past [`TOAST_WIDTH`]. An
//! error whose change can be sent again offers "Try Again", with
//! [`TOAST_ACTION_ROOM`] more for it.
//!
//! A toast fades in over 200 ms, travelling 8 pt into place (down from the
//! toolbar, up from the bottom), and fades out over 150 ms where it was
//! (`motion::specs::TOAST_*`); its height opens and closes with it, so the
//! others slide rather than jump. Under Reduce Motion they only crossfade.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::motion::{self, Reveal, specs};
use conduit_components::theme::legible_text;
use conduit_components::views::kit::{Button, IconButton};
use conduit_components::views::overlays::card_marker;
use conduit_protocol::NoticeLevel;
use gpui_kit::prelude::*;
use gpui_kit::{App, Div, ElementId, Entity, Role, Window, div, px, relative};

use crate::l10n::ActiveL10n as _;
use crate::stores::toasts::{Toast, ToastStore};

/// The widest a toast gets before its message wraps: room for a sentence
/// and a button on one line (a 360 pt toast wrapped most errors).
pub const TOAST_WIDTH: f32 = 480.;

/// The narrowest a toast gets, so short notices keep one shape.
pub const TOAST_MIN_WIDTH: f32 = 240.;

/// What Try Again takes beside the message: a toast with it may be this
/// much wider, so its message wraps no sooner than one without.
pub const TOAST_ACTION_ROOM: f32 = 100.;

/// How tall the words of a toast that stays get before they scroll: about
/// five lines. More are added while it stands ([`ToastStore::add_line`]).
const TOAST_LINES: f32 = 91.;

/// How far a toast travels into place: down from the toolbar when it
/// floats there, up from the bottom of the page otherwise.
const TRAVEL: f32 = 8.;

/// One toast as drawn. Its `slot` keys its motion: the id of the toast that
/// opened it.
#[derive(Clone)]
struct DrawnToast {
    slot: u64,
    toast: Toast,
    leaving: bool,
}

/// The toasts as last drawn, in order, with the ones on their way out.
#[derive(Default)]
struct Drawn {
    toasts: Vec<DrawnToast>,
}

impl Drawn {
    /// Takes in the store's toasts, each as it is now: gone ones stay in their
    /// place, leaving, and new ones join at the end. A new one about the same thing as one
    /// that is leaving, or in the same words, replaced it: it takes its slot, with
    /// no fade between, unless that one only made room ([`ToastStore::pushed_out`]).
    fn sync(&mut self, live: &[Toast], pushed_out: &[u64]) {
        for drawn in &mut self.toasts {
            drawn.leaving = !live.iter().any(|t| t.id == drawn.toast.id);
        }
        for toast in live {
            if let Some(drawn) = self.toasts.iter_mut().find(|d| d.toast.id == toast.id) {
                drawn.toast = toast.clone();
                continue;
            }
            let replaced = self.toasts.iter_mut().find(|d| {
                d.leaving
                    && !pushed_out.contains(&d.toast.id)
                    && d.toast.about == toast.about
                    && (d.toast.about.is_some() || d.toast.message == toast.message)
            });
            match replaced {
                Some(drawn) => {
                    drawn.toast = toast.clone();
                    drawn.leaving = false;
                }
                None => self.toasts.push(DrawnToast {
                    slot: toast.id,
                    toast: toast.clone(),
                    leaving: false,
                }),
            }
        }
    }
}

/// A notice's glyph and its colour.
pub fn toast_glyph(
    level: NoticeLevel,
    r: &conduit_components::theme::Roles,
) -> (IconName, gpui_kit::Hsla) {
    match level {
        NoticeLevel::Success => (IconName::CircleCheck, r.text_subtle),
        NoticeLevel::Warning => (IconName::CircleAlert, r.text_subtle),
        NoticeLevel::Error => (IconName::CircleAlert, r.danger),
        _ => (IconName::Info, r.text_subtle),
    }
}

/// Toasts floating centred under the toolbar, for screens without a
/// composer to dock them over.
pub fn toast_overlay(store: &Entity<ToastStore>, window: &mut Window, cx: &mut App) -> Option<Div> {
    let (cards, _) = toast_column(store, "toasts-floating", -TRAVEL, window, cx)?;
    Some(
        div()
            .absolute()
            .top(px(conduit_components::views::shell::header::height_for(
                &cx.conduit().metrics,
            ) + 4.))
            .left_0()
            .right_0()
            .px(px(16.))
            .flex()
            .justify_center()
            .child(cards),
    )
}

/// Toasts centred at the bottom of what they are put under: the chat's
/// column, or another page, with `above` between it and them. The space
/// around them opens and closes as they do, so what is above never jumps.
pub fn toast_dock(
    store: &Entity<ToastStore>,
    above: f32,
    window: &mut Window,
    cx: &mut App,
) -> Option<Div> {
    let (cards, open) = toast_column(store, "toasts-docked", TRAVEL, window, cx)?;
    Some(
        div()
            .w_full()
            .pt(px(above * open))
            .pb(px(4. * open))
            .flex()
            .justify_center()
            .child(cards),
    )
}

/// The toasts, each in a slot that opens and closes with it; `key` keeps
/// the floating and the docked stacks' state apart. With how far the stack
/// is open (0…1).
fn toast_column(
    store: &Entity<ToastStore>,
    key: &'static str,
    travel: f32,
    window: &mut Window,
    cx: &mut App,
) -> Option<(Div, f32)> {
    let (live, pushed_out) = {
        let store = store.read(cx);
        (store.toasts.clone(), store.pushed_out.clone())
    };
    let drawn = window.use_keyed_state(key, cx, |_, _| Drawn::default());
    drawn.update(cx, |d, _| d.sync(&live, &pushed_out));
    let mut toasts = vec![];
    for drawn in drawn.read(cx).toasts.clone() {
        let shown = motion::appear(
            ElementId::NamedInteger("toast-motion".into(), drawn.slot),
            !drawn.leaving,
            specs::TOAST_IN,
            specs::TOAST_OUT,
            window,
            cx,
        );
        if shown.visible {
            toasts.push((drawn, shown));
        }
    }
    // Forget the ones that have faded out.
    let kept: Vec<u64> = toasts.iter().map(|(d, _)| d.slot).collect();
    drawn.update(cx, |d, _| d.toasts.retain(|d| kept.contains(&d.slot)));
    if toasts.is_empty() {
        return None;
    }
    let reduce = cx.reduce_motion();
    let open = if reduce {
        1.
    } else {
        toasts.iter().fold(0., |o: f32, (_, s)| o.max(s.progress))
    };
    let t = cx.conduit().clone();
    let r = t.roles;
    let dismiss_label = cx.l10n().desktop_release_dismiss();
    let try_again = cx.l10n().desktop_try_again();
    Some((
        div()
            .w_full()
            .max_w(px(TOAST_WIDTH + TOAST_ACTION_ROOM))
            .flex()
            .flex_col()
            .items_center()
            .children(toasts.into_iter().map(
                |(
                    DrawnToast {
                        slot: key, toast, ..
                    },
                    shown,
                )| {
                    let (glyph, tone) = toast_glyph(toast.level, &r);
                    // SPEC "Toast": the page with Glass effects.
                    let glass = t.glass();
                    let bg = glass.fill;
                    let tone = legible_text(tone, r.text, bg, 3.0);
                    let id = toast.id;
                    let store = store.clone();
                    let card = div()
                        .id(ElementId::NamedInteger("toast".into(), id))
                        .debug_selector(|| "toast".into())
                        // Over a terminal there is something under it to
                        // press. Only the press: a drag from the terminal
                        // that ends here still has to end there.
                        .on_any_mouse_down(|_, _, cx| cx.stop_propagation())
                        // One that stays scrolls its words, before this
                        // hears of it.
                        .when(toast.stays, |d| {
                            d.on_scroll(|_, _, cx| cx.stop_propagation())
                        })
                        .role(if toast.level == NoticeLevel::Error {
                            Role::Alert
                        } else {
                            Role::Status
                        })
                        .aria_label(toast.message.clone())
                        // As wide as the message, wrapping only at the widest.
                        .min_w(px(TOAST_MIN_WIDTH))
                        .max_w(px(TOAST_WIDTH
                            + if toast.retry.is_some() {
                                TOAST_ACTION_ROOM
                            } else {
                                0.
                            }))
                        // SPEC: 40 tall, padding [0,6,0,14], gap 10, radius 12;
                        // a long message wraps and the toast grows.
                        .min_h(px(40.))
                        .pl(px(14.))
                        .pr(px(6.))
                        .py(px(4.))
                        .flex()
                        .items_center()
                        .gap(px(10.))
                        .rounded(px(12.))
                        .bg(bg)
                        .border(px(conduit_components::theme::HAIRLINE))
                        .border_color(glass.border)
                        .shadow(glass.shadow.clone())
                        // Whole over the sidebar's faded list, too.
                        .child(card_marker(px(12.)))
                        .child(icon(glyph, 15., tone))
                        .child(
                            // Sized by its text (not a 0 basis), so the toast
                            // hugs a short message; min_w_0: a long one wraps
                            // inside the toast instead of running past its edge.
                            div()
                                .id(ElementId::NamedInteger("toast-words".into(), id))
                                .flex_grow(1.)
                                .flex_shrink_1()
                                .min_w_0()
                                .when(toast.stays, |d| {
                                    d.max_h(px(TOAST_LINES)).overflow_y_scroll()
                                })
                                .text_size(px(13.))
                                .line_height(relative(1.4))
                                .text_color(r.text)
                                .child(toast.message.clone()),
                        )
                        .when_some(toast.retry.clone(), |d, retry| {
                            let store = store.clone();
                            d.child(
                                div()
                                    .debug_selector(|| "toast-action".into())
                                    .flex_none()
                                    .child(
                                        Button::new(
                                            ElementId::NamedInteger("toast-retry".into(), id),
                                            toast
                                                .action_label
                                                .clone()
                                                .unwrap_or_else(|| try_again.clone()),
                                        )
                                        .on_click(Rc::new(
                                            move |_, _, cx| {
                                                store.update(cx, |s, cx| s.dismiss(id, cx));
                                                (retry.0)(cx);
                                            },
                                        )),
                                    ),
                            )
                        })
                        .child(
                            IconButton::new(
                                ElementId::NamedInteger("toast-dismiss".into(), id),
                                IconName::X,
                                dismiss_label.clone(),
                            )
                            .size(20., 12.)
                            .on_click(Rc::new(move |_, _, cx| {
                                store.update(cx, |s, cx| s.dismiss(id, cx));
                            })),
                        );
                    // The gap travels with the toast, so the stack closes up
                    // evenly as one leaves.
                    let slot = div()
                        .w_full()
                        .flex()
                        .justify_center()
                        .pb(px(8.))
                        .relative()
                        .top(px(shown.offset(travel)))
                        .opacity(shown.opacity)
                        .child(card);
                    // The toast's shadow (12 pt down, 32 pt blur) is drawn whole,
                    // not cut off at the slot's edges.
                    Reveal::new(
                        ElementId::NamedInteger("toast-slot".into(), key),
                        if reduce { 1. } else { shown.progress },
                        slot.into_any_element(),
                    )
                    .bleed(48.)
                },
            )),
        open,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn toast(id: u64, about: Option<&str>) -> Toast {
        Toast {
            id,
            level: NoticeLevel::Error,
            message: format!("Message {id}"),
            retry: None,
            action_label: None,
            about: about.map(Into::into),
            stays: false,
            outlasts: false,
        }
    }

    /// A message that replaces one about the same thing is drawn in its
    /// place, in its motion; any other joins at the end while the gone one
    /// leaves.
    #[test]
    fn a_replaced_toast_is_drawn_once_in_its_place() {
        let mut drawn = Drawn::default();
        let shown = |d: &Drawn| -> Vec<(u64, u64, bool)> {
            d.toasts
                .iter()
                .map(|t| (t.slot, t.toast.id, t.leaving))
                .collect()
        };
        drawn.sync(&[toast(1, Some("microphone")), toast(2, None)], &[]);
        drawn.sync(&[toast(2, None), toast(3, Some("microphone"))], &[]);
        assert_eq!(shown(&drawn), [(1, 3, false), (2, 2, false)]);
        // Again, before anything moved.
        drawn.sync(&[toast(2, None), toast(4, Some("microphone"))], &[]);
        assert_eq!(shown(&drawn), [(1, 4, false), (2, 2, false)]);
        // About nothing, or something else: beside the one that leaves.
        drawn.sync(&[toast(5, None), toast(6, Some("file"))], &[]);
        assert_eq!(
            shown(&drawn),
            [(1, 4, true), (2, 2, true), (5, 5, false), (6, 6, false)]
        );
        // The same words again, about nothing.
        let mut again = toast(8, None);
        again.message = "Message 5".into();
        drawn.sync(&[toast(6, Some("file")), again], &[]);
        assert_eq!(shown(&drawn)[2..], [(5, 8, false), (6, 6, false)]);
        // Two about one thing at once (two notifications of one chat) are two.
        drawn.sync(&[toast(6, Some("file")), toast(7, Some("file"))], &[]);
        assert!(shown(&drawn).ends_with(&[(6, 6, false), (7, 7, false)]));
    }

    /// A line more is the same toast: drawn in its place under its id, so
    /// what is scrolled in it stays scrolled.
    #[gpui_kit::test]
    fn a_line_more_keeps_the_toast(cx: &mut gpui_kit::TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        let mut drawn = Drawn::default();
        store.update(cx, |t, cx| {
            t.add_line(NoticeLevel::Warning, "garden", "First", cx);
            t.show(NoticeLevel::Info, "Copied", cx);
            drawn.sync(&t.toasts, &t.pushed_out);
            t.add_line(NoticeLevel::Warning, "garden", "Second", cx);
            drawn.sync(&t.toasts, &t.pushed_out);
        });
        let now: Vec<_> = (drawn.toasts.iter())
            .map(|d| (d.toast.id, d.toast.message.as_str(), d.leaving))
            .collect();
        assert_eq!(now, [(1, "Second\nFirst", false), (2, "Copied", false)]);
    }

    /// The notices over something that scrolls, as over a terminal.
    struct Over {
        store: Entity<ToastStore>,
        scrolled_under: Rc<std::cell::Cell<u32>>,
        renders: u32,
    }

    impl Render for Over {
        fn render(
            &mut self,
            window: &mut Window,
            cx: &mut gpui_kit::Context<Self>,
        ) -> impl IntoElement {
            self.renders += 1;
            let under = self.scrolled_under.clone();
            div()
                .relative()
                .size_full()
                .child(
                    div()
                        .id("under")
                        .size_full()
                        .on_scroll(move |_, _, _| under.set(under.get() + 1)),
                )
                .child(div().absolute().bottom_0().w_full().children(toast_dock(
                    &self.store,
                    0.,
                    window,
                    cx,
                )))
        }
    }

    /// Scrolling a notice that stays scrolls its words, and nothing under it.
    /// One that goes by itself has nothing to scroll and lets it through.
    #[gpui_kit::test]
    fn a_scroll_on_a_notice_that_stays_is_its_own(cx: &mut gpui_kit::TestAppContext) {
        for stays in [false, true] {
            cx.update(crate::views::test_globals);
            let store = cx.new(|_| ToastStore::new());
            let scrolled_under = Rc::new(std::cell::Cell::new(0));
            let (shown, under) = (store.clone(), scrolled_under.clone());
            let (view, vcx) = cx.add_window_view(move |_, _| Over {
                store: shown,
                scrolled_under: under,
                renders: 0,
            });
            store.update(vcx, |t, cx| {
                if stays {
                    for i in 0..12 {
                        t.add_line(NoticeLevel::Warning, "garden", &format!("Line {i}"), cx);
                    }
                } else {
                    t.show(NoticeLevel::Info, "Copied", cx);
                }
            });
            for _ in 0..30 {
                view.update(vcx, |_, cx| cx.notify());
                vcx.run_until_parked();
                vcx.executor()
                    .advance_clock(std::time::Duration::from_millis(20));
            }
            vcx.run_until_parked();
            let card = vcx.debug_bounds("toast").expect("the notice");
            // On its words, and on its edge beside them.
            let edge = gpui_kit::point(card.left() + px(4.), card.center().y);
            for (at, on_words) in [(card.center(), true), (edge, false)] {
                let before = view.read_with(vcx, |v, _| v.renders);
                scrolled_under.set(0);
                vcx.simulate_event(gpui_kit::ScrollEvent {
                    position: at,
                    delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(px(0.), px(-30.))),
                    ..Default::default()
                });
                vcx.run_until_parked();
                let case = format!("stays {stays}, on the words {on_words}");
                assert_eq!(scrolled_under.get(), u32::from(!stays), "{case}");
                // Words that move are drawn again.
                let drawn = view.read_with(vcx, |v, _| v.renders) > before;
                assert_eq!(drawn, stays && on_words, "{case}");
            }
        }
    }

    /// One that only made room is not replaced: the new one joins at the
    /// end, as in the store. One that was replaced is, whatever made room
    /// before the next frame.
    #[gpui_kit::test]
    fn only_a_replaced_toast_gives_its_place(cx: &mut gpui_kit::TestAppContext) {
        let banner = |t: &mut ToastStore, about: &str, cx: &mut gpui_kit::Context<ToastStore>| {
            let open = crate::stores::toasts::Retry::new(|_| {});
            t.show_with_action(NoticeLevel::Info, about, "Open", open, about, cx)
        };
        // What comes in one frame, on top of [1 garden, 2 kiln, 3 tides].
        for (replace_first, shown) in [
            (false, vec![(1, true), (2, false), (3, false), (4, false)]),
            (true, vec![(4, false), (2, true), (3, false), (5, false)]),
        ] {
            let store = cx.new(|_| ToastStore::new());
            let mut drawn = Drawn::default();
            store.update(cx, |t, cx| {
                for about in ["garden", "kiln", "tides"] {
                    banner(t, about, cx);
                }
                drawn.sync(&t.toasts, &t.pushed_out);
                if replace_first {
                    t.show_about(NoticeLevel::Info, "garden", "Newer", cx);
                    banner(t, "coast", cx);
                } else {
                    banner(t, "garden", cx);
                }
                drawn.sync(&t.toasts, &t.pushed_out);
            });
            let now: Vec<_> = drawn
                .toasts
                .iter()
                .map(|d| (d.toast.id, d.leaving))
                .collect();
            assert_eq!(now, shown, "replaced first: {replace_first}");
        }
    }

    /// Green and red are for connection and sync state (the maintainer's
    /// status colour rule): a success notice's check is in the neutral
    /// tone; a warning keeps the warning colour; an error stays red.
    #[test]
    fn a_notice_is_green_only_for_nothing() {
        let t = conduit_components::theme::ConduitTheme::new(
            "conduit",
            false,
            Default::default(),
            gpui_kit::black(),
        );
        let r = t.roles;
        assert_eq!(
            toast_glyph(NoticeLevel::Success, &r).1,
            r.text_subtle,
            "success"
        );
        assert_eq!(toast_glyph(NoticeLevel::Info, &r).1, r.text_subtle, "info");
        assert_eq!(
            toast_glyph(NoticeLevel::Warning, &r).1,
            r.text_subtle,
            "warning"
        );
        assert_eq!(toast_glyph(NoticeLevel::Error, &r).1, r.danger, "error");
    }
}
