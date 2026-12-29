//! A video attached to a message, as the phone's `EnhancedVideoAttachment`
//! plays it: a tile with its name and Play Video; played, the movie is
//! fetched through the daemon's `/files` (with the server's credentials,
//! into the staging folder) and plays inline in AVKit's player, with its
//! own controls and full-screen button. Save… keeps a copy.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::kit::{Button, IconButton};
use conduit_protocol::ChatFileDto;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, FontWeight, Role, SharedString, Window, div, px,
};

use super::inline_web::{InlineWebView, inline_web_fill};
use crate::l10n::ActiveL10n as _;
use crate::stores::files::{FileRef, save_marked, stage_file};

/// A playing video's width, where the column has it.
const PLAYER_WIDTH: f32 = 560.;

/// The height of an upright film, and of one whose shape is not known.
const PLAYER_HEIGHT: f32 = 300.;

/// The size a film of this shape plays at: as wide as the player may be, the
/// height following; one that is nearly square or upright, no higher than a
/// player is.
fn player_size(film: Option<(f32, f32)>) -> (f32, f32) {
    let Some((width, height)) = film else {
        return (PLAYER_WIDTH, PLAYER_HEIGHT);
    };
    let shape = width / height;
    let most = if shape < 1. {
        PLAYER_HEIGHT
    } else {
        PLAYER_WIDTH * 9. / 16.
    };
    let height = (PLAYER_WIDTH / shape).min(most);
    (height * shape, height)
}

#[derive(Clone, Default)]
enum Phase {
    #[default]
    Idle,
    Loading,
    Playing,
    Failed,
}

/// One video's state, kept while its tile is drawn.
#[derive(Default)]
pub struct VideoState {
    phase: Phase,
    path: Option<std::path::PathBuf>,
    view: Option<Rc<InlineWebView>>,
    /// The film's width and height as it is shown, where the file says.
    film: Option<(f32, f32)>,
    save_failed: bool,
}

impl VideoState {
    fn play(&mut self, file: FileRef, name: String, window: &mut Window, cx: &mut Context<Self>) {
        self.phase = Phase::Loading;
        cx.notify();
        let staged = stage_file(file, &name, cx);
        cx.spawn_in(window, async move |this, cx| {
            let result = staged.await;
            let film = match &result {
                Ok(path) => {
                    let path = path.clone();
                    let read = cx.background_executor();
                    read.spawn(async move { film_size(&path) }).await
                }
                Err(_) => None,
            };
            let _ = this.update_in(cx, |s: &mut Self, window, cx| {
                match result {
                    Ok(path) => match InlineWebView::player(&path, window) {
                        Some(view) => {
                            view.round(cx.conduit().card_radius());
                            s.view = Some(view);
                            s.path = Some(path);
                            s.film = film;
                            s.phase = Phase::Playing;
                        }
                        None => s.phase = Phase::Failed,
                    },
                    Err(e) => {
                        log::warn!("video: {e}");
                        s.phase = Phase::Failed;
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn save(&mut self, name: String, cx: &mut Context<Self>) {
        let Some(from) = self.path.clone() else {
            return;
        };
        let dir = conduit_daemon::paths::downloads();
        let asked = cx.prompt_for_new_path(&dir, Some(&crate::stores::files::safe_name(&name)));
        cx.spawn(async move |this, cx| {
            let Ok(Ok(Some(path))) = asked.await else {
                return;
            };
            let copied = cx.background_spawn(async move { save_marked(&from, &path) });
            let failed = copied.await.is_err();
            let _ = this.update(cx, |s: &mut Self, cx| {
                s.save_failed = failed;
                cx.notify();
            });
        })
        .detach();
    }
}

/// Whether `file` is a video (by its type, else its name), which plays
/// inline.
pub fn is_video(file: &ChatFileDto) -> bool {
    if let Some(t) = &file.content_type {
        return t.to_ascii_lowercase().starts_with("video/");
    }
    let name = file.name.to_ascii_lowercase();
    [".mp4", ".mov", ".m4v", ".webm"]
        .iter()
        .any(|ext| name.ends_with(ext))
}

/// The room a picture of `size` takes, turned by the four numbers of an affine
/// transform, by whatever angle.
#[cfg(any(target_os = "macos", test))]
fn room_for((width, height): (f64, f64), [a, b, c, d]: [f64; 4]) -> (f64, f64) {
    (
        (a * width).abs() + (c * height).abs(),
        (b * width).abs() + (d * height).abs(),
    )
}

/// How wide and high the film in the file at `path` is shown, turned as it was
/// held. Reads the file.
#[cfg(target_os = "macos")]
fn film_size(path: &std::path::Path) -> Option<(f32, f32)> {
    use objc2::encode::{Encode, Encoding};
    use objc2::msg_send;
    use objc2::rc::Retained;
    use objc2::runtime::{AnyClass, AnyObject};
    use objc2_foundation::{NSSize, NSString, NSURL};

    #[repr(C)]
    struct Transform {
        a: f64,
        b: f64,
        c: f64,
        d: f64,
        tx: f64,
        ty: f64,
    }
    // SAFETY: CGAffineTransform as Core Graphics lays it out.
    unsafe impl Encode for Transform {
        const ENCODING: Encoding = Encoding::Struct("CGAffineTransform", &[f64::ENCODING; 6]);
    }

    objc2::rc::autoreleasepool(|_| {
        let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
        let asset_class = AnyClass::get(c"AVURLAsset")?;
        // SAFETY: AVFoundation's documented API, which may be asked on any
        // thread and reads the file as it is asked.
        let (size, turned): (NSSize, Transform) = unsafe {
            let asset: Option<Retained<AnyObject>> = msg_send![
                asset_class,
                URLAssetWithURL: &*url,
                options: std::ptr::null::<AnyObject>()
            ];
            // AVMediaTypeVideo.
            let kind = NSString::from_str("vide");
            let tracks: Option<Retained<AnyObject>> =
                msg_send![&*asset?, tracksWithMediaType: &*kind];
            let track: Option<Retained<AnyObject>> = msg_send![&*tracks?, firstObject];
            let track = track?;
            (
                msg_send![&*track, naturalSize],
                msg_send![&*track, preferredTransform],
            )
        };
        let (width, height) = room_for(
            (size.width, size.height),
            [turned.a, turned.b, turned.c, turned.d],
        );
        (width >= 1. && height >= 1.).then_some((width as f32, height as f32))
    })
}

#[cfg(not(target_os = "macos"))]
fn film_size(_: &std::path::Path) -> Option<(f32, f32)> {
    None
}

/// The tile for a video attached to a message.
pub fn video_tile(
    id: ElementId,
    file: FileRef,
    name: String,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let state =
        window.use_keyed_state(ElementId::Name(format!("{id}-video").into()), cx, |_, _| {
            VideoState::default()
        });
    let t = cx.conduit().clone();
    let l10n = cx.l10n().clone();
    let r = t.roles;
    let m = t.metrics;
    let label = SharedString::from(l10n.desktop_video_label(&name));
    let s = state.read(cx);
    let phase = s.phase.clone();
    let view = s.view.clone();
    let save_failed = s.save_failed;
    let (width, height) = player_size(s.film);
    match phase {
        Phase::Playing => {
            let full = view.clone();
            let save_state = state.clone();
            let save_name = name.clone();
            div()
                .id(id)
                .role(Role::Group)
                .aria_label(label)
                .w(px(width))
                .max_w_full()
                .flex()
                .flex_col()
                .gap(px(4.))
                .child(
                    div()
                        .w_full()
                        .aspect_ratio(width / height)
                        .rounded(t.card_radius())
                        .overflow_hidden()
                        .bg(gpui_kit::black())
                        .debug_selector(|| "video-player".into())
                        .children(view.map(inline_web_fill)),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(4.))
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .truncate()
                                .text_size(px(m.small))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(name.clone())),
                        )
                        .when(save_failed, |d| {
                            d.child(
                                div()
                                    .text_size(px(m.small))
                                    .text_color(r.danger)
                                    .child(SharedString::from(l10n.desktop_preview_save_failed())),
                            )
                        })
                        .child(
                            IconButton::new(
                                "video-full-screen",
                                IconName::Maximize2,
                                l10n.desktop_video_full_screen(),
                            )
                            .size(24., 12.)
                            .tooltip(l10n.desktop_video_full_screen())
                            .on_click(Rc::new(move |_, _, _| {
                                if let Some(view) = &full {
                                    view.enter_full_screen();
                                }
                            })),
                        )
                        .child(
                            IconButton::new(
                                "video-save",
                                IconName::Download,
                                l10n.desktop_preview_save(),
                            )
                            .size(24., 12.)
                            .tooltip(l10n.desktop_preview_save())
                            .on_click(Rc::new(move |_, _, cx| {
                                let name = save_name.clone();
                                save_state.update(cx, |s, cx| s.save(name, cx));
                            })),
                        ),
                )
                .into_any_element()
        }
        phase => {
            let loading = matches!(phase, Phase::Loading);
            let failed = matches!(phase, Phase::Failed);
            let play_state = state.clone();
            let play_name = name.clone();
            div()
                .id(id)
                .role(Role::Group)
                .aria_label(label)
                .w(px(300.))
                .h(px(64.))
                .px(px(12.))
                .flex()
                .items_center()
                .gap(px(10.))
                .rounded(t.card_radius())
                .border_1()
                .border_color(r.border)
                .bg(conduit_components::views::kit::raised_fill(&t))
                .child(icon(IconName::Film, 18., r.text_subtle))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .child(
                            div()
                                .truncate()
                                .text_size(px(m.control))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(r.text)
                                .child(SharedString::from(name.clone())),
                        )
                        .when(failed, |d| {
                            d.child(
                                div()
                                    .text_size(px(m.small))
                                    .text_color(r.text_subtle)
                                    .child(SharedString::from(l10n.desktop_video_load_failed())),
                            )
                        }),
                )
                .child(if loading {
                    super::blocks::spinner("video-loading", 14., r.text_subtle)
                } else {
                    Button::new(
                        "video-play",
                        if failed {
                            l10n.retry()
                        } else {
                            l10n.desktop_video_play()
                        },
                    )
                    .icon(IconName::Play)
                    .on_click(Rc::new(move |_, window, cx| {
                        let (file, name) = (file.clone(), play_name.clone());
                        play_state.update(cx, |s, cx| s.play(file, name, window, cx));
                    }))
                    .into_any_element()
                })
                .into_any_element()
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{Context, Render, TestAppContext, size};

    use super::*;
    use crate::views::chat::blocks::{FilesOf, file_list};

    /// A message's file, placed as a person's message and as an answer have it.
    struct Message {
        own: bool,
        film: Option<(f32, f32)>,
    }

    impl Render for Message {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let state =
                window.use_keyed_state(ElementId::Name("file-m-0-video".into()), cx, |_, _| {
                    VideoState::default()
                });
            let film = self.film;
            state.update(cx, |s, _| (s.phase, s.film) = (Phase::Playing, film));
            let file: ChatFileDto = serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "tide.mp4", "image": false, "contentType": "video/mp4"
            }))
            .unwrap();
            let (t, l10n) = (cx.conduit().clone(), cx.l10n().clone());
            let of = FilesOf {
                server: Some("a"),
                ..Default::default()
            };
            let files = file_list("m", &[file], of, &l10n, &t, window, cx);
            let row = div().w_full().flex().flex_col();
            if self.own {
                row.items_end().child(files.justify_end())
            } else {
                row.child(files)
            }
        }
    }

    #[test]
    fn a_turned_film_takes_the_room_around_it() {
        let film = (1920., 1080.);
        for (turned, room) in [
            ([1., 0., 0., 1.], (1920., 1080.)),
            ([0., 1., -1., 0.], (1080., 1920.)),
            ([-1., 0., 0., -1.], (1920., 1080.)),
            ([0.6, 0.8, -0.8, 0.6], (2016., 2184.)),
        ] {
            let (width, height) = room_for(film, turned);
            assert!((width - room.0).abs() < 0.01, "{turned:?}: {width}");
            assert!((height - room.1).abs() < 0.01, "{turned:?}: {height}");
        }
    }

    /// In a person's own message as in an answer, a film has its own shape, as
    /// wide as a player may be and never wider than the column.
    #[gpui_kit::test]
    fn a_film_plays_in_its_own_shape(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let cases = [
            // The column, the film, and what it is played at.
            (900., Some((1280., 720.)), (560., 315.)),
            (400., Some((1280., 720.)), (400., 225.)),
            (900., Some((640., 480.)), (420., 315.)),
            (900., Some((1080., 1920.)), (168.75, 300.)),
            (900., None, (560., 300.)),
        ];
        for own in [true, false] {
            for (column, film, (width, height)) in cases {
                let (_, vcx) = cx.add_window_view(|_, _| Message { own, film });
                vcx.simulate_resize(size(px(column), px(700.)));
                vcx.run_until_parked();
                let at = vcx.debug_bounds("video-player").expect("no player");
                let case = format!("own: {own}, {film:?} in {column}: {at:?}");
                assert!((at.size.width - px(width)).abs() <= px(1.), "{case}");
                assert!((at.size.height - px(height)).abs() <= px(1.), "{case}");
                let left = if own { column - width } else { 0. };
                assert!((at.left() - px(left)).abs() <= px(1.), "{case}");
            }
        }
    }
}
