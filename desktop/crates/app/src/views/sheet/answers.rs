//! An answer that comes to a form (why a save failed, what a test found) is brought into
//! view where the form is taller than its window.

use gpui_kit::prelude::*;
use gpui_kit::{
    App, Bounds, Element, ElementId, EntityId, GlobalElementId, InspectorElementId, LayoutId,
    Pixels, Position, ScrollHandle, SharedString, Style, Window, WindowId, point, px, relative,
};

use super::PADDING;

/// How many frames the window keeps its height before an answer is scrolled to: a sheet
/// that has room grows with the answer, and shows it without a scroll.
const STILL: u8 = 3;

/// An answer that has come, as it was last laid out.
#[derive(Clone, Copy)]
struct Come {
    window: WindowId,
    place: Bounds<Pixels>,
    height: Pixels,
    still: u8,
    /// A frame was drawn since.
    seen: bool,
}

#[derive(Clone, Copy, Default)]
struct Coming(Option<Come>);

impl gpui_kit::Global for Coming {}

/// How often something was sent or checked, and in which window the last time.
#[derive(Clone, Copy, Default)]
struct Asked(u64, Option<WindowId>);

impl gpui_kit::Global for Asked {}

/// Something is sent, or checked before it: what the form says after counts as new, also
/// in the words of the last time. That can come before the form was drawn without it.
pub(crate) fn asked(cx: &mut App) {
    let window = cx.active_window().map(|window| window.window_id());
    let count = cx.try_global::<Asked>().map_or(0, |asked| asked.0);
    cx.set_global(Asked(count + 1, window));
}

/// The field that was refused and has the keyboard now.
#[derive(Clone, Copy, Default)]
struct Refused(Option<EntityId>);

impl gpui_kit::Global for Refused {}

pub(crate) fn field_refused(field: EntityId, cx: &mut App) {
    cx.set_global(Refused(Some(field)));
}

/// Laid over each field: brings the refused one into view with what it `says` of it. One
/// that says nothing leaves that to the form's own line.
pub(crate) fn field_place(field: EntityId, says: bool) -> impl IntoElement {
    gpui_kit::canvas(
        |_, _, _| {},
        move |place, _, window, cx| {
            if cx.try_global::<Refused>().and_then(|refused| refused.0) != Some(field) {
                return;
            }
            cx.set_global(Refused(None));
            if says {
                comes(place, window, cx);
            }
        },
    )
    .absolute()
    .inset_0()
    .size_full()
}

/// Of several that come in one frame, the first: what stood there already is below it.
fn comes(place: Bounds<Pixels>, window: &mut Window, cx: &mut App) {
    let me = window.window_handle().window_id();
    let coming = cx.try_global::<Coming>().and_then(|coming| coming.0);
    if coming.is_some_and(|come| come.window == me && !come.seen) {
        return;
    }
    cx.set_global(Coming(Some(Come {
        window: me,
        place,
        height: window.viewport_size().height,
        still: 0,
        seen: false,
    })));
    refresh_after_paint(window);
}

/// Draws the window once more: while it paints, `Window::refresh` does nothing.
pub(super) fn refresh_after_paint(window: &Window) {
    window.on_next_frame(|window, _| window.refresh());
}

/// Brings an answer that has come to the form in `scroll` into view, as far as it fits,
/// and moves nothing where it shows already. For each render of what scrolls the form.
/// What the form opens with is no answer.
pub(crate) fn show_answers(scroll: &ScrollHandle, window: &mut Window, cx: &mut App) {
    show_answers_of("answers-renders", scroll, window, cx)
}

/// [`show_answers`] where one scroll holds several pages in turn: `page` is the one shown,
/// and what it opens with is no answer either.
pub(crate) fn show_answers_of(
    page: impl Into<ElementId>,
    scroll: &ScrollHandle,
    window: &mut Window,
    cx: &mut App,
) {
    let renders = window.use_keyed_state(page, cx, |_, _| 0u8);
    let before = *renders.read(cx);
    if before < 2 {
        renders.update(cx, |renders, _| *renders += 1);
    }
    let me = window.window_handle().window_id();
    let coming = cx.try_global::<Coming>().and_then(|coming| coming.0);
    let Some(mut come) = coming.filter(|come| come.window == me) else {
        return;
    };
    let height = window.viewport_size().height;
    let kept = come.height == height;
    (come.height, come.still) = (height, if kept { come.still + 1 } else { 0 });
    come.seen = true;
    let waits = before >= 2 && come.still < STILL;
    cx.set_global(Coming(waits.then_some(come)));
    if waits {
        window.request_animation_frame();
    } else if before >= 2 {
        let y = to_show(come.place, scroll);
        scroll.set_offset(point(px(0.), y));
    }
}

/// The offset of `scroll` that shows `part`, as it was just laid out: its top before its
/// end.
pub(super) fn to_show(part: Bounds<Pixels>, scroll: &ScrollHandle) -> Pixels {
    let seen = scroll.bounds();
    let above = part.top() - seen.top();
    let below = part.bottom() + px(PADDING / 2.) - seen.bottom();
    let down = below.max(px(0.)).min(above);
    (scroll.offset().y - down).clamp(-scroll.max_offset().y, px(0.))
}

/// Laid over an answer in a form: tells [`show_answers`] of a new one. `attempt` is that
/// of [`conduit_components::announce::LiveText::attempt`]: one that counts tells by
/// itself what is new, whatever was asked meanwhile. `of` tells it from others of one
/// parent.
pub(crate) fn answer_place(
    of: impl Into<ElementId>,
    text: SharedString,
    attempt: u64,
) -> AnswerPlace {
    AnswerPlace {
        of: of.into(),
        now: (text, attempt),
    }
}

/// What was said, and how often something had been asked by then.
type Shown = ((SharedString, u64), u64);

pub(crate) struct AnswerPlace {
    of: ElementId,
    now: (SharedString, u64),
}

impl IntoElement for AnswerPlace {
    type Element = Self;

    fn into_element(self) -> Self {
        self
    }
}

impl Element for AnswerPlace {
    type RequestLayoutState = ();
    type PrepaintState = ();

    fn id(&self) -> Option<ElementId> {
        Some(self.of.clone())
    }

    fn source_location(&self) -> Option<&'static std::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, ()) {
        let mut style = Style {
            position: Position::Absolute,
            ..Style::default()
        };
        style.inset.top = px(0.).into();
        style.inset.left = px(0.).into();
        style.size.width = relative(1.).into();
        style.size.height = relative(1.).into();
        (window.request_layout(style, None, cx), ())
    }

    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        _: Bounds<Pixels>,
        _: &mut (),
        _: &mut Window,
        _: &mut App,
    ) {
    }

    fn paint(
        &mut self,
        id: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        place: Bounds<Pixels>,
        _: &mut (),
        _: &mut (),
        window: &mut Window,
        cx: &mut App,
    ) {
        let Some(id) = id else {
            return;
        };
        let now = &self.now;
        let Asked(mut asked, by) = cx.try_global().copied().unwrap_or_default();
        if now.1 > 0 {
            asked = 0;
        }
        let here = by.is_none_or(|by| by == window.window_handle().window_id());
        let new = window.with_element_state(id, |before: Option<Shown>, _| {
            let same =
                (before.as_ref()).is_some_and(|(said, at)| said == now && (*at == asked || !here));
            (!same, (now.clone(), asked))
        });
        if new {
            comes(place, window, cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{Entity, TestAppContext, VisualTestContext, WindowBounds, WindowOptions, size};
    use serde_json::json;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::add_account::AddAccountSheet;
    use crate::views::direct::editor::DirectEditorSheet;
    use crate::views::direct::form::DirectNote;
    use crate::views::sheet;
    use crate::views::sheet::bench::{bench, drawn, frame, in_view, scrolled};
    use conduit_protocol::methods;

    /// The first field, which goes up as the form is scrolled.
    fn top(vcx: &mut VisualTestContext) -> Pixels {
        vcx.debug_bounds("form-field-box").expect("a field").top()
    }

    /// A saved connection's editor, in its window `height` tall.
    fn editor(
        height: f32,
        cx: &mut TestAppContext,
    ) -> (Entity<DirectEditorSheet>, &mut VisualTestContext) {
        let (_, sheet, vcx) = editor_of(height, true, cx);
        (sheet, vcx)
    }

    fn editor_of(
        height: f32,
        key: bool,
        cx: &mut TestAppContext,
    ) -> (
        FakeDaemon,
        Entity<DirectEditorSheet>,
        &mut VisualTestContext,
    ) {
        let (daemon, stores, vcx) = bench(cx);
        let saved = serde_json::from_value(json!({
            "id": "c1", "name": "Lab", "kind": "openai", "baseUrl": "https://llm.example/v1",
            "hasApiKey": key, "customHeaderNames": [], "manualModelIds": [],
            "allowSelfSignedCertificates": false, "openRouter": false, "ollamaCloud": false,
            "openWebUi": false, "compatible": true, "tags": [],
        }))
        .unwrap();
        let sheet = vcx.update(|window, cx| {
            let changed = std::rc::Rc::new(|_: &mut App| {});
            DirectEditorSheet::open(stores, Some(saved), false, changed, window, cx)
        });
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let vcx = VisualTestContext::from_window(window, vcx).into_mut();
        vcx.simulate_resize(size(px(600.), px(height)));
        drawn(vcx);
        (daemon, sheet.expect("the editor"), vcx)
    }

    /// The same words again are an answer to the next press: each is brought into view, also
    /// where it came before the form was drawn without the last one.
    #[gpui_kit::test]
    fn the_same_answer_again_comes_into_view_again(cx: &mut TestAppContext) {
        let (daemon, sheet, vcx) = editor_of(320., true, cx);
        let form = sheet.read_with(vcx, |s, _| s.form.clone());
        let opened = top(vcx);
        let refused = || conduit_daemon::protocol::error("net.connectionFailed", "refused");
        for (place, refuses) in [("form-answer", false), ("direct-error", true)] {
            if refuses {
                daemon.on::<methods::DirectTest>(move |_| Err(refused()));
            } else {
                daemon.on::<methods::DirectTest>(|_| Ok(json!({"reachable": false})));
            }
            for press in 1..=3 {
                // Nothing is drawn between the press and the answer.
                form.update_in(vcx, |f, window, cx| {
                    let last = (f.note.clone(), f.error.clone());
                    f.test(window, cx);
                    (f.note, f.error) = last;
                });
                drawn(vcx);
                assert!(in_view(place, vcx), "{place}, press {press}");
                scrolled(0., vcx);
                assert_eq!(top(vcx), opened, "{place}, press {press}: pulled back");
            }
        }
        assert_eq!(daemon.calls::<methods::DirectTest>().len(), 6);
    }

    /// Refused before anything is sent, the field takes the keyboard and says why itself:
    /// it comes into view with its words, on every press.
    #[gpui_kit::test]
    fn a_refused_field_comes_into_view(cx: &mut TestAppContext) {
        let (daemon, sheet, vcx) = editor_of(200., false, cx);
        let form = sheet.read_with(vcx, |s, _| s.form.clone());
        form.update(vcx, |f, cx| {
            f.auth = crate::views::direct::form::Auth::Bearer;
            cx.notify();
        });
        drawn(vcx);
        let opened = top(vcx);
        for press in 1..=2 {
            form.update_in(vcx, |f, window, cx| f.test(window, cx));
            drawn(vcx);
            assert!(in_view("field-refused", vcx), "press {press}");
            form.update_in(vcx, |f, window, cx| {
                let key = gpui_kit::Focusable::focus_handle(f.api_key.read(cx), cx);
                assert!(key.is_focused(window), "press {press}");
            });
            scrolled(0., vcx);
            assert_eq!(top(vcx), opened, "press {press}: pulled back");
        }
        assert!(daemon.calls::<methods::DirectTest>().is_empty());
    }

    /// What a test found and why a save failed are in view in a form taller than its
    /// window, also the second time; from then on the form is the person's to scroll.
    #[gpui_kit::test]
    fn an_answer_below_the_fold_comes_into_view(cx: &mut TestAppContext) {
        let (sheet, vcx) = editor(320., cx);
        let form = sheet.read_with(vcx, |s, _| s.form.clone());
        let opened = top(vcx);
        for (place, said) in [
            ("form-answer", true),
            ("direct-error", false),
            ("form-answer", true),
        ] {
            form.update(vcx, |f, cx| {
                f.note = said.then_some(DirectNote::Saved);
                f.error = (!said).then(|| "No such model".into());
                cx.notify();
            });
            drawn(vcx);
            let answer = vcx.debug_bounds(place).expect(place);
            let end = vcx.debug_bounds("sheet-footer").expect("its buttons").top();
            assert!(
                answer.top() >= px(0.) && answer.bottom() <= end,
                "{place}: {answer:?}, {end:?}"
            );
            assert!(top(vcx) < opened, "the premise: it lay below");
            scrolled(0., vcx);
            assert_eq!(top(vcx), opened, "{place}: scrolled back to");
            form.update(vcx, |f, cx| {
                (f.note, f.error) = (None, None);
                cx.notify();
            });
            drawn(vcx);
        }
    }

    /// A Save can fail while the line of the Test before it stands under the form.
    #[gpui_kit::test]
    fn a_new_error_counts_and_not_the_note_that_stood_there(cx: &mut TestAppContext) {
        let (sheet, vcx) = editor(320., cx);
        let form = sheet.read_with(vcx, |s, _| s.form.clone());
        form.update(vcx, |f, cx| {
            f.note = Some(DirectNote::Saved);
            cx.notify();
        });
        drawn(vcx);
        scrolled(0., vcx);
        form.update(vcx, |f, cx| {
            asked(cx);
            f.error = Some("No such model".into());
            cx.notify();
        });
        drawn(vcx);
        assert!(in_view("direct-error", vcx));
        assert!(!in_view("form-answer", vcx), "it went on to the old note");
    }

    #[gpui_kit::test]
    fn a_form_that_shows_its_answer_stays_where_it_is(cx: &mut TestAppContext) {
        let (sheet, vcx) = editor(900., cx);
        let before = top(vcx);
        sheet
            .read_with(vcx, |s, _| s.form.clone())
            .update(vcx, |f, cx| {
                f.note = Some(DirectNote::Saved);
                cx.notify();
            });
        drawn(vcx);
        assert!(vcx.debug_bounds("form-answer").is_some());
        assert_eq!(top(vcx), before);
    }

    /// Room comes as the answer does: the window grows by it, and nothing is scrolled.
    #[gpui_kit::test]
    fn a_window_that_grows_with_the_answer_is_not_scrolled(cx: &mut TestAppContext) {
        let (sheet, vcx) = editor(320., cx);
        let before = top(vcx);
        sheet
            .read_with(vcx, |s, _| s.form.clone())
            .update(vcx, |f, cx| {
                f.note = Some(DirectNote::Saved);
                cx.notify();
            });
        // The window takes a moment to grow.
        for _ in 0..2 {
            assert!(frame(vcx), "nothing would bring it into view");
        }
        assert_eq!(top(vcx), before, "up, to come down again");
        vcx.simulate_resize(size(px(600.), px(900.)));
        drawn(vcx);
        assert_eq!(top(vcx), before);
    }

    /// A form that opens with why its last save failed, as a refused event's does: no
    /// answer to anything done here.
    #[gpui_kit::test]
    fn what_a_form_opens_with_is_not_scrolled_to(cx: &mut TestAppContext) {
        let (_daemon, stores, vcx) = bench(cx);
        // Low from the start: in a tall one all would have settled before it is low.
        let low = Bounds::new(point(px(0.), px(0.)), size(px(520.), px(300.)));
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(low)),
            ..Default::default()
        };
        let window = vcx.update(|_, cx| {
            cx.open_window(options, |window, cx| {
                cx.new(|cx| {
                    let sheet = AddAccountSheet::new(stores, window, cx);
                    sheet.form.update(cx, |f, _| {
                        f.advanced = true;
                        f.error = Some("Couldn't connect".into());
                    });
                    sheet
                })
            })
        });
        let window = window.expect("its window").into();
        let vcx = VisualTestContext::from_window(window, vcx).into_mut();
        drawn(vcx);
        let said = vcx.debug_bounds("server-error").expect("what it says");
        assert!(said.bottom() > px(300.), "it opened scrolled: {said:?}");
    }

    /// Add Account scrolls by itself, not as a sheet's body.
    #[gpui_kit::test]
    fn add_account_shows_why_it_failed(cx: &mut TestAppContext) {
        let (_daemon, stores, vcx) = bench(cx);
        let (sheet, vcx) =
            (vcx.cx).add_window_view(move |window, cx| AddAccountSheet::new(stores, window, cx));
        vcx.simulate_resize(size(px(520.), px(300.)));
        sheet.update(vcx, |s, cx| {
            s.form.update(cx, |f, cx| {
                f.advanced = true;
                cx.notify();
            })
        });
        drawn(vcx);
        sheet.update(vcx, |s, cx| {
            s.form.update(cx, |f, cx| {
                f.error = Some("Couldn't connect".into());
                cx.notify();
            })
        });
        drawn(vcx);
        let answer = vcx.debug_bounds("server-error").expect("the answer");
        assert!(
            answer.top() >= px(0.) && answer.bottom() <= px(300.),
            "{answer:?}"
        );
    }
}
