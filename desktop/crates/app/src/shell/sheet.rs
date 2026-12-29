//! Native confirmation sheets: an `NSAlert` attached to the window, for the
//! questions that must not be missed (remove an account, sign out, clear
//! local data, stop a reply to switch accounts).
//!
//! [`present_sheet`] resolves with whether the user confirmed. The confirm
//! button comes first (the default, ↩), cancel second (Esc), and a
//! destructive confirm draws red. AppKit calls back into GPUI's window
//! delegate while a sheet begins (key-window changes), so the alert is
//! started from a foreground task between GPUI borrows, never inside
//! `cx.update` or a window update, where AppKit's call back into the
//! borrowed window fails (as a `setFrame` from inside an update does).
//!
//! With no AppKit window to attach a sheet to (Windows and Linux), the
//! question goes through GPUI's own prompt instead ([`ask_in_window`]):
//! Windows' task dialog, or one GPUI draws in the window on Linux.

use std::cell::RefCell;
use std::rc::{Rc, Weak};

use futures::FutureExt as _;
use futures::channel::oneshot;
use gpui_kit::{AnyWindowHandle, App, Global, PromptButton, PromptLevel, Task, Window};

/// The questions [`present_sheet`] has up, by window: each lives while its
/// token does (the task waiting for its answer), so a question dropped
/// unanswered is gone too. With AppKit's own attached sheet, this is how
/// [`question_up`] tells a window is asking something.
#[derive(Default)]
struct OpenQuestions(Vec<(AnyWindowHandle, Weak<()>)>);

impl Global for OpenQuestions {}

/// Records a question shown on `window` until the returned token drops.
fn hold_question(window: AnyWindowHandle, cx: &mut App) -> Rc<()> {
    let token = Rc::new(());
    let open = cx.default_global::<OpenQuestions>();
    open.0.retain(|(_, alive)| alive.strong_count() > 0);
    open.0.push((window, Rc::downgrade(&token)));
    token
}

/// Whether `window` has a question up: any of ours ([`present_sheet`]) or
/// any native sheet or alert AppKit has attached to it.
pub fn question_up(window: AnyWindowHandle, cx: &mut App) -> bool {
    let ours = cx.try_global::<OpenQuestions>().is_some_and(|open| {
        open.0
            .iter()
            .any(|(handle, alive)| *handle == window && alive.strong_count() > 0)
    });
    ours || native_sheet_up(window, cx)
}

#[cfg(target_os = "macos")]
fn native_sheet_up(window: AnyWindowHandle, cx: &mut App) -> bool {
    window
        .update(cx, |_, w, _| {
            crate::shell::macos::ns_window(w).is_some_and(|ns| ns.attachedSheet().is_some())
        })
        .unwrap_or(false)
}

#[cfg(not(target_os = "macos"))]
fn native_sheet_up(_: AnyWindowHandle, _: &mut App) -> bool {
    false
}

/// Test hook: questions wait for the test's answer (each sender, in the
/// order the questions came) instead of showing, and stay up meanwhile.
#[derive(Default)]
pub struct HeldAnswers(pub Vec<oneshot::Sender<bool>>);

impl Global for HeldAnswers {}

/// Test hook: beeps are counted here instead of sounded.
#[derive(Clone, Copy, Debug, Default)]
pub struct Beeps(pub u32);

impl Global for Beeps {}

/// The system beep, as a Mac app gives a key press it can't take now.
pub fn beep(cx: &mut App) {
    if cx.has_global::<Beeps>() {
        cx.global_mut::<Beeps>().0 += 1;
    } else {
        #[cfg(target_os = "macos")]
        // SAFETY: AppKit's NSBeep takes nothing and may be called any time.
        unsafe {
            NSBeep();
        }
    }
}

#[cfg(target_os = "macos")]
#[link(name = "AppKit", kind = "framework")]
unsafe extern "C" {
    fn NSBeep();
}

/// A question [`HeldAnswers`] keeps up, answered by the test or ended by `closer`.
fn held(
    window: AnyWindowHandle,
    asked: Option<u64>,
    closer: Option<&SheetCloser>,
    cx: &mut App,
) -> Option<Task<bool>> {
    if !cx.has_global::<HeldAnswers>() {
        return None;
    }
    let (tx, rx) = oneshot::channel();
    cx.global_mut::<HeldAnswers>().0.push(tx);
    let (end, ended) = oneshot::channel();
    if let Some(closer) = closer {
        closer.0.borrow_mut().end = Some(Box::new(move || {
            let _ = end.send(());
        }));
    }
    let closer = closer.cloned();
    let token = hold_question(window, cx);
    Some(cx.spawn(async move |cx| {
        let ended = async {
            if ended.await.is_err() {
                // Nobody ends it any more.
                futures::future::pending::<()>().await;
            }
        };
        let yes = futures::select_biased! {
            yes = rx.fuse() => yes.unwrap_or(false),
            _ = std::pin::pin!(ended.fuse()) => false,
        };
        // Closed first, a yes comes too late, as in the app's own prompt.
        let yes = yes && !closer.is_some_and(|closer| closer.is_closed());
        drop(token);
        cx.update(|cx| crate::views::sheet::question_answered(asked, yes, cx));
        yes
    }))
}

/// What a sheet asks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SheetSpec {
    pub title: String,
    pub message: String,
    pub confirm: String,
    pub cancel: String,
    /// The confirm button draws as destructive (red), and Return never
    /// answers it ([`Self::cancel_default`]).
    pub destructive: bool,
    /// Return never answers yes: the Mac's alert gives the confirm button
    /// no Return, and the app's prompt opens with the keyboard on Cancel.
    pub cancel_default: bool,
}

impl SheetSpec {
    pub fn new(
        title: impl Into<String>,
        message: impl Into<String>,
        confirm: impl Into<String>,
        cancel: impl Into<String>,
    ) -> Self {
        Self {
            title: title.into(),
            message: message.into(),
            confirm: confirm.into(),
            cancel: cancel.into(),
            destructive: false,
            cancel_default: false,
        }
    }

    /// A destructive confirmation opens with Cancel, the safe choice,
    /// holding the keyboard (Return and Esc both leave things as they
    /// are); the destructive button is reached by Tab or a click.
    pub fn destructive(mut self) -> Self {
        self.destructive = true;
        self.cancel_default = true;
        self
    }

    pub fn cancel_default(mut self) -> Self {
        self.cancel_default = true;
        self
    }

    /// A notice with one button (`ok`), as Finder's "name is already
    /// taken" alert: it resolves `true` when dismissed.
    pub fn notice(
        title: impl Into<String>,
        message: impl Into<String>,
        ok: impl Into<String>,
    ) -> Self {
        Self::new(title, message, ok, String::new())
    }
}

/// Test hook: when set, sheets answer at once with this instead of
/// showing (the `--shots` pass and tests).
#[derive(Clone, Copy, Debug, Default)]
pub struct AutoAnswer(pub Option<bool>);

impl gpui_kit::Global for AutoAnswer {}

/// Ends a sheet [`present_sheet_closable`] showed, as Cancel would (it
/// resolves `false`): the question was settled somewhere else.
#[derive(Clone, Default)]
pub struct SheetCloser(Rc<RefCell<CloserState>>);

#[derive(Default)]
struct CloserState {
    closed: bool,
    end: Option<Box<dyn FnOnce()>>,
}

impl SheetCloser {
    pub fn close(&self, cx: &mut App) {
        let mut state = self.0.borrow_mut();
        state.closed = true;
        // Between GPUI borrows: AppKit calls back as the sheet ends.
        if let Some(end) = state.end.take() {
            cx.foreground_executor()
                .spawn(async move { end() })
                .detach();
        }
    }

    pub fn is_closed(&self) -> bool {
        self.0.borrow().closed
    }
}

/// [`present_sheet`], with a [`SheetCloser`] that takes it away unanswered.
pub fn present_sheet_closable(
    window: &Window,
    spec: SheetSpec,
    cx: &mut App,
) -> (Task<bool>, SheetCloser) {
    let closer = SheetCloser::default();
    let asked = crate::views::sheet::question_shown(window.window_handle(), cx);
    if let Some(task) = held(window.window_handle(), asked, Some(&closer), cx) {
        return (task, closer);
    }
    if let Some(answer) = cx.try_global::<AutoAnswer>().and_then(|a| a.0) {
        // The title can name a person: never logged.
        log::info!("sheet answered {answer} (auto)");
        #[cfg(feature = "harness")]
        cx.default_global::<AutoAnswered>()
            .0
            .push(spec.title.clone());
        crate::views::sheet::question_answered(asked, answer, cx);
        return (Task::ready(answer), closer);
    }
    #[cfg(target_os = "macos")]
    {
        let Some(ns_window) = conduit_components::window::macos::ns_window(window) else {
            let task = ask_in_window(
                window.window_handle(),
                spec,
                asked,
                Some(closer.clone()),
                cx,
            );
            return (task, closer);
        };
        let state = closer.clone();
        let token = hold_question(window.window_handle(), cx);
        let task = cx.spawn(async move |cx| {
            let _token = token;
            let yes = if state.is_closed() {
                false
            } else if let Some((rx, sheet)) = macos::begin(&ns_window, &spec) {
                state.0.borrow_mut().end = Some(Box::new(move || {
                    crate::shell::macos::end_sheet(&sheet);
                }));
                rx.await.unwrap_or(false)
            } else {
                false
            };
            cx.update(|cx| crate::views::sheet::question_answered(asked, yes, cx));
            yes
        });
        (task, closer)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let task = ask_in_window(
            window.window_handle(),
            spec,
            asked,
            Some(closer.clone()),
            cx,
        );
        (task, closer)
    }
}
/// Harness: the titles of the sheets [`AutoAnswer`] answered, in order, so a
/// pass can tell what was asked.
#[cfg(feature = "harness")]
#[derive(Clone, Debug, Default)]
pub struct AutoAnswered(pub Vec<String>);

#[cfg(feature = "harness")]
impl gpui_kit::Global for AutoAnswered {}

/// Shows `spec` as a sheet on `window`; resolves with `true` when the user
/// confirmed.
pub fn present_sheet(window: &Window, spec: SheetSpec, cx: &mut App) -> Task<bool> {
    let asked = crate::views::sheet::question_shown(window.window_handle(), cx);
    if let Some(task) = held(window.window_handle(), asked, None, cx) {
        return task;
    }
    if let Some(answer) = cx.try_global::<AutoAnswer>().and_then(|a| a.0) {
        // The title can name a person: never logged.
        log::info!("sheet answered {answer} (auto)");
        #[cfg(feature = "harness")]
        cx.default_global::<AutoAnswered>()
            .0
            .push(spec.title.clone());
        crate::views::sheet::question_answered(asked, answer, cx);
        return Task::ready(answer);
    }
    #[cfg(target_os = "macos")]
    {
        let Some(ns_window) = conduit_components::window::macos::ns_window(window) else {
            return ask_in_window(window.window_handle(), spec, asked, None, cx);
        };
        let token = hold_question(window.window_handle(), cx);
        cx.spawn(async move |cx| {
            let _token = token;
            // Outside any GPUI borrow: AppKit re-enters the window delegate.
            let yes = match macos::begin(&ns_window, &spec) {
                Some((rx, _)) => rx.await.unwrap_or(false),
                None => false,
            };
            cx.update(|cx| crate::views::sheet::question_answered(asked, yes, cx));
            yes
        })
    }
    #[cfg(not(target_os = "macos"))]
    ask_in_window(window.window_handle(), spec, asked, None, cx)
}

/// Asks `spec` through GPUI's prompt on `window`, started between GPUI
/// borrows as the AppKit sheet is; resolves with whether the first button
/// was chosen. A `closer` settles it as Cancel, and takes down the app's
/// own prompt ([`crate::shell::app_prompt`], Windows and Linux). A prompt
/// the platform draws (the Mac's NSAlert for a window with no NSWindow)
/// stays up until answered, and that answer is dropped.
fn ask_in_window(
    window: AnyWindowHandle,
    spec: SheetSpec,
    asked: Option<u64>,
    closer: Option<SheetCloser>,
    cx: &mut App,
) -> Task<bool> {
    let token = hold_question(window, cx);
    cx.spawn(async move |cx| {
        let _token = token;
        let level = if spec.destructive {
            PromptLevel::Warning
        } else {
            PromptLevel::Info
        };
        let mut buttons = vec![PromptButton::ok(spec.confirm.clone())];
        if !spec.cancel.is_empty() {
            buttons.push(PromptButton::cancel(spec.cancel.clone()));
        }
        let (closed_tx, closed) = oneshot::channel::<()>();
        let open = match &closer {
            Some(closer) if closer.is_closed() => false,
            Some(closer) => {
                closer.0.borrow_mut().end = Some(Box::new(move || {
                    let _ = closed_tx.send(());
                }));
                true
            }
            None => true,
        };
        let shown = open
            .then(|| {
                window
                    .update(cx, |_, window, cx| {
                        let before = crate::shell::app_prompt::shown_on(window.window_handle(), cx);
                        if spec.cancel_default {
                            crate::shell::app_prompt::focus_cancel_next(cx);
                        }
                        let answer =
                            window.prompt(level, &spec.title, Some(&spec.message), &buttons, cx);
                        // Spent by the app's prompt; a platform one leaves it.
                        crate::shell::app_prompt::focus_cancel_next_off(cx);
                        // Weak: a window closed unanswered drops its prompt,
                        // and with it the answer's sender (Cancel).
                        let drawn = crate::shell::app_prompt::shown_on(window.window_handle(), cx)
                            .filter(|p| Some(p) != before.as_ref())
                            .map(|p| p.downgrade());
                        (answer, drawn)
                    })
                    .map_err(|e| log::warn!("sheet not shown: {e}"))
                    .ok()
            })
            .flatten();
        let yes = match shown {
            Some((answer, drawn)) => {
                // Only a close settles it: a closer dropped unused does not.
                let closed = async {
                    if closed.await.is_err() {
                        std::future::pending::<()>().await;
                    }
                };
                let chose = futures::select! {
                    answer = answer.fuse() => answer == Ok(0),
                    () = closed.fuse() => {
                        if let Some(prompt) = drawn.and_then(|p| p.upgrade()) {
                            cx.update(|cx| prompt.update(cx, |p, cx| p.dismiss(cx)));
                        }
                        false
                    }
                };
                // A close settles it at once, though its signal comes later:
                // an answer that won the race after it is still Cancel.
                chose && !closer.as_ref().is_some_and(SheetCloser::is_closed)
            }
            None => false,
        };
        cx.update(|cx| crate::views::sheet::question_answered(asked, yes, cx));
        yes
    })
}

#[cfg(target_os = "macos")]
mod macos {
    use std::cell::RefCell;

    use block2::RcBlock;
    use futures::channel::oneshot;
    use objc2::MainThreadMarker;
    use objc2::rc::Retained;
    use objc2_app_kit::{
        NSAlert, NSAlertFirstButtonReturn, NSAlertStyle, NSModalResponse, NSWindow,
    };
    use objc2_foundation::NSString;

    use super::SheetSpec;

    /// Starts the alert; the receiver gets the answer. With it, the alert's
    /// own window (which ends it unanswered).
    pub fn begin(
        window: &Retained<NSWindow>,
        spec: &SheetSpec,
    ) -> Option<(oneshot::Receiver<bool>, Retained<NSWindow>)> {
        let mtm = MainThreadMarker::new()?;
        let alert = NSAlert::new(mtm);
        alert.setMessageText(&NSString::from_str(&spec.title));
        alert.setInformativeText(&NSString::from_str(&spec.message));
        alert.setAlertStyle(if spec.destructive {
            NSAlertStyle::Warning
        } else {
            NSAlertStyle::Informational
        });
        let confirm = alert.addButtonWithTitle(&NSString::from_str(&spec.confirm));
        if spec.destructive {
            confirm.setHasDestructiveAction(true);
        }
        if spec.cancel_default {
            confirm.setKeyEquivalent(&NSString::from_str(""));
        }
        // Esc cancels; ↩ stays on the first button. A notice has no cancel.
        if !spec.cancel.is_empty() {
            let cancel = alert.addButtonWithTitle(&NSString::from_str(&spec.cancel));
            cancel.setKeyEquivalent(&NSString::from_str("\u{1b}"));
        }
        let (tx, rx) = oneshot::channel::<bool>();
        let tx = RefCell::new(Some(tx));
        // The block keeps the alert alive until it is answered.
        let keep = alert.clone();
        let handler = RcBlock::new(move |response: NSModalResponse| {
            let _ = &keep;
            if let Some(tx) = tx.borrow_mut().take() {
                let _ = tx.send(response == NSAlertFirstButtonReturn);
            }
        });
        alert.beginSheetModalForWindow_completionHandler(window, Some(&handler));
        Some((rx, alert.window()))
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use gpui_kit::prelude::*;
    use gpui_kit::{Context, TestAppContext, VisualTestContext, div, px};

    use super::*;

    struct Blank;

    impl Render for Blank {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
        }
    }

    struct Focused(gpui_kit::FocusHandle);

    impl Render for Focused {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div().size_full().track_focus(&self.0)
        }
    }

    fn ask(
        vcx: &mut VisualTestContext,
        closable: bool,
    ) -> (Rc<Cell<Option<bool>>>, Option<SheetCloser>) {
        let spec = SheetSpec::new(
            "Remove the account?",
            "Its chats leave this computer.",
            "Remove",
            "Cancel",
        )
        .destructive();
        let (task, closer) = vcx.update(|window, cx| {
            if closable {
                let (task, closer) = present_sheet_closable(window, spec, cx);
                (task, Some(closer))
            } else {
                (present_sheet(window, spec, cx), None)
            }
        });
        let answer = Rc::new(Cell::new(None));
        let seen = answer.clone();
        vcx.update(|_, cx| cx.spawn(async move |_| seen.set(Some(task.await))).detach());
        vcx.run_until_parked();
        (answer, closer)
    }

    /// The app's own prompt (Windows and Linux), with the app's Esc bound
    /// as `menus::bind_keys` binds it: no context, before the prompt's keys.
    /// The returned count is how often Esc reached Stop Generating instead.
    fn app_prompts(cx: &mut TestAppContext) -> Rc<Cell<u32>> {
        cx.update(crate::views::test_globals);
        let stops = Rc::new(Cell::new(0));
        let seen = stops.clone();
        cx.update(|cx| {
            crate::shell::app_prompt::install(cx);
            cx.bind_keys([gpui_kit::KeyBinding::new(
                "escape",
                crate::actions::StopGenerating,
                None,
            )]);
            cx.bind_keys(crate::shell::app_prompt::bindings());
            cx.on_action(move |_: &crate::actions::StopGenerating, _| seen.set(seen.get() + 1));
        });
        stops
    }

    fn prompt_up(vcx: &mut VisualTestContext) -> bool {
        vcx.update(|window, _| window.has_active_prompt())
    }

    /// Off the Mac the app draws the question itself: the confirm button
    /// has the keyboard, Tab and Shift-Tab move between the buttons and
    /// stay in the prompt, Return and Space answer the focused one, Esc
    /// answers Cancel (a notice's only button) and goes nowhere else.
    #[gpui_kit::test]
    fn an_app_prompt_answers_from_the_keyboard(cx: &mut TestAppContext) {
        let stops = app_prompts(cx);
        let (_, vcx) = cx.add_window_view(|_, _| Blank);
        // A destructive question (Remove) opens on Cancel: Return, Space
        // and Esc all leave things as they are; Tab reaches Remove.
        for (keys, yes) in [
            ("enter", false),
            ("space", false),
            ("escape", false),
            ("tab enter", true),
            ("tab tab enter", false),
            ("shift-tab enter", true),
            ("left space", true),
        ] {
            let (answer, _) = ask(vcx, false);
            assert!(prompt_up(vcx), "{keys}: not drawn");
            assert_eq!(answer.get(), None, "{keys}: answered before a key");
            vcx.simulate_keystrokes(keys);
            vcx.run_until_parked();
            assert_eq!(answer.get(), Some(yes), "{keys}");
            assert!(!prompt_up(vcx), "{keys}: still drawn");
        }
        assert_eq!(stops.get(), 0, "Esc went past the prompt");

        // A question that changes nothing for good opens on its confirm.
        let answer = Rc::new(Cell::new(None));
        let seen = answer.clone();
        vcx.update(|window, cx| {
            let spec = SheetSpec::new("Keep editing?", "", "Keep", "Discard Later");
            let task = present_sheet(window, spec, cx);
            cx.spawn(async move |_| seen.set(Some(task.await))).detach();
        });
        vcx.run_until_parked();
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(true), "Return on a plain question");

        // A notice has one button, which Return and Esc both answer.
        let answer = Rc::new(Cell::new(None));
        let seen = answer.clone();
        vcx.update(|window, cx| {
            let task = present_sheet(
                window,
                SheetSpec::notice("Name taken", "Pick another name.", "OK"),
                cx,
            );
            cx.spawn(async move |_| seen.set(Some(task.await))).detach();
        });
        vcx.run_until_parked();
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(true));
        assert!(!prompt_up(vcx));
    }

    /// While a question is up, the app's chords act on nothing behind it:
    /// Ctrl+Shift+Enter doesn't allow a waiting tool request (off the Mac;
    /// the Mac's sheets are AppKit's).
    #[gpui_kit::test]
    fn a_prompt_keeps_the_apps_chords_from_what_it_covers(cx: &mut TestAppContext) {
        app_prompts(cx);
        let allowed = Rc::new(Cell::new(0));
        let seen = allowed.clone();
        cx.update(|cx| {
            use crate::keymap::{KeyOs, Keymap, app_chords};
            // As `menus::bind_keys` binds them off the Mac.
            cx.bind_keys([gpui_kit::KeyBinding::new(
                "ctrl-shift-enter",
                crate::actions::AllowRequest,
                None,
            )]);
            cx.on_action(move |_: &crate::actions::AllowRequest, _| seen.set(seen.get() + 1));
            let chords = app_chords(&Keymap::default(), None, KeyOs::Linux);
            let guard = crate::shell::app_prompt::guard_bindings(&chords, KeyOs::Linux, cx);
            cx.bind_keys(guard);
        });
        // A focused view behind, as the main window has (with nothing
        // focused, no key reaches any handler).
        let (behind, vcx) = cx.add_window_view(|_, cx| Focused(cx.focus_handle()));
        vcx.update(|window, cx| {
            let focus = behind.read(cx).0.clone();
            window.focus(&focus, cx);
        });
        let (answer, _) = ask(vcx, false);
        vcx.simulate_keystrokes("ctrl-shift-enter");
        vcx.run_until_parked();
        assert_eq!(allowed.get(), 0, "allowed the request behind the question");
        assert!(prompt_up(vcx));
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(false));
        // With no question up, the chord allows.
        vcx.simulate_keystrokes("ctrl-shift-enter");
        vcx.run_until_parked();
        assert_eq!(allowed.get(), 1);
    }

    /// A message longer than the window scrolls inside the prompt: the
    /// buttons stay in the window and answer, and the keys scroll it.
    #[gpui_kit::test]
    fn a_long_message_scrolls_and_the_buttons_stay_in_view(cx: &mut TestAppContext) {
        app_prompts(cx);
        let (_, vcx) = cx.add_window_view(|_, _| Blank);
        let height = px(320.);
        vcx.simulate_resize(gpui_kit::size(px(480.), height));
        let answer = Rc::new(Cell::new(None));
        let seen = answer.clone();
        vcx.update(|window, cx| {
            let detail = "A synthetic sentence that makes the message long. ".repeat(80);
            let spec = SheetSpec::new("Clear the synthetic data?", detail, "Clear", "Cancel");
            let task = present_sheet(window, spec, cx);
            cx.spawn(async move |_| seen.set(Some(task.await))).detach();
        });
        vcx.run_until_parked();
        let bounds = |vcx: &mut VisualTestContext, selector| {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.debug_bounds(selector)
                .unwrap_or_else(|| panic!("{selector} not drawn"))
        };
        let buttons = bounds(vcx, "prompt-buttons");
        assert!(
            buttons.bottom() <= height,
            "the buttons end at {:?}, below the window",
            buttons.bottom()
        );
        let message = bounds(vcx, "prompt-message");
        assert!(message.top() >= px(0.) && message.bottom() <= buttons.top());
        let top = |vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.debug_bounds("prompt-detail").map(|b| b.top())
        };
        let before = top(vcx);
        vcx.simulate_keystrokes("pagedown");
        vcx.run_until_parked();
        assert!(top(vcx) < before, "Page Down scrolls the message");
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(true));
    }

    /// A window closed with the question unanswered settles it as Cancel,
    /// so nothing waits on it for good.
    #[gpui_kit::test]
    fn a_window_closed_unanswered_settles_its_question(cx: &mut TestAppContext) {
        app_prompts(cx);
        let (_, vcx) = cx.add_window_view(|_, _| Blank);
        let (answer, _closer) = ask(vcx, true);
        assert!(prompt_up(vcx));
        vcx.update(|window, _| window.remove_window());
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(false));
    }

    /// A question settled somewhere else (an account change) is taken down
    /// at once, as Cancel, and the next question is asked and answered.
    #[gpui_kit::test]
    fn an_app_prompt_settled_elsewhere_is_taken_down(cx: &mut TestAppContext) {
        app_prompts(cx);
        let (_, vcx) = cx.add_window_view(|_, _| Blank);
        let (answer, closer) = ask(vcx, true);
        assert!(prompt_up(vcx));
        vcx.update(|_, cx| closer.unwrap().close(cx));
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(false));
        assert!(!prompt_up(vcx), "still drawn after the close");

        let (answer, _) = ask(vcx, false);
        assert!(prompt_up(vcx));
        vcx.simulate_keystrokes("tab enter");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(true));

        // Closed before it could be drawn: never drawn.
        let (answer, closer) = vcx.update(|window, cx| {
            let spec = SheetSpec::new("Sign out?", "", "Sign Out", "Cancel");
            let (task, closer) = present_sheet_closable(window, spec, cx);
            closer.close(cx);
            let answer = Rc::new(Cell::new(None));
            let seen = answer.clone();
            cx.spawn(async move |_| seen.set(Some(task.await))).detach();
            (answer, closer)
        });
        vcx.run_until_parked();
        assert!(closer.is_closed());
        assert_eq!(answer.get(), Some(false));
        assert!(!prompt_up(vcx));
    }

    /// One a test holds is closed as the others are, also where the test has said
    /// yes before the close is heard.
    #[gpui_kit::test]
    fn a_held_question_closed_first_takes_no_yes(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        cx.set_global(HeldAnswers::default());
        let (_, vcx) = cx.add_window_view(|_, _| Blank);
        for closed in [true, false] {
            let (answer, closer) = ask(vcx, true);
            vcx.update(|_, cx| {
                if closed {
                    closer.unwrap().close(cx);
                }
                let held = cx.global_mut::<HeldAnswers>().0.remove(0);
                let _ = held.send(true);
            });
            vcx.run_until_parked();
            assert_eq!(answer.get(), Some(!closed));
        }
    }

    /// With no native sheet to attach it to (Windows and Linux, or a window
    /// with no NSWindow), a question is still asked, through GPUI's own
    /// prompt, and takes the button chosen: it never answers Cancel unseen.
    #[gpui_kit::test]
    fn a_question_without_a_native_sheet_is_still_asked(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let (_, vcx) = cx.add_window_view(|_, _| Blank);
        for (closable, button, yes) in [
            (false, "Remove", true),
            (false, "Cancel", false),
            (true, "Remove", true),
            (true, "Cancel", false),
        ] {
            let (answer, _) = ask(vcx, closable);
            assert_eq!(answer.get(), None, "answered before it was asked");
            assert_eq!(
                vcx.pending_prompt(),
                Some((
                    "Remove the account?".to_string(),
                    "Its chats leave this computer.".to_string()
                ))
            );
            vcx.simulate_prompt_answer(button);
            vcx.run_until_parked();
            assert_eq!(answer.get(), Some(yes), "{button}");
            assert!(!vcx.has_pending_prompt());
        }

        // Settled somewhere else: Cancel. GPUI's prompt stays up until
        // answered, and that answer changes nothing.
        let (answer, closer) = ask(vcx, true);
        assert!(vcx.has_pending_prompt());
        vcx.update(|_, cx| closer.unwrap().close(cx));
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(false));
        vcx.simulate_prompt_answer("Remove");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(false));

        // A confirmation that comes after the close, before anything ran
        // between them: still Cancel.
        let (answer, closer) = ask(vcx, true);
        vcx.update(|_, cx| closer.unwrap().close(cx));
        vcx.simulate_prompt_answer("Remove");
        vcx.run_until_parked();
        assert_eq!(answer.get(), Some(false), "confirmed after the close");
    }
}
