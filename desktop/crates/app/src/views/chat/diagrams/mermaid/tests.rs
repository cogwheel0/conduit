use conduit_protocol::DiagramGradientDto;

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

/// The protocol's own example.
fn golden() -> DiagramSceneDto {
    serde_json::from_str(include_str!(
        "../../../../../../../../packages/conduit_protocol/goldens/diagramScene.json"
    ))
    .expect("the protocol's example")
}

fn op(kind: DiagramOpKind) -> DiagramOpDto {
    serde_json::from_value(serde_json::json!({ "kind": kind })).expect("a bare op")
}

fn laid(ops: Vec<DiagramOpDto>) -> Laid {
    on(Some(0xffff_ffff), ops, false)
}

fn on(background: Option<i64>, ops: Vec<DiagramOpDto>, dark: bool) -> Laid {
    let scene = DiagramSceneDto {
        width: 100.,
        height: 40.,
        background,
        ops,
    };
    Laid::from_scene(&scene, dark).expect("a scene with a size")
}

/// The colour (`0xAARRGGBB`) of the pixel at (`x`, `y`), painted at one pixel a
/// point.
fn pixel(laid: &Laid, x: usize, y: usize) -> u32 {
    let renderer = gpui_kit::SvgRenderer::new(std::sync::Arc::new(()));
    let svg = renderer
        .parse_svg(laid.picture().as_bytes())
        .expect("markup that can be read");
    let image = renderer
        .render_parsed(
            &svg,
            SvgSize::ExactSize(pixels(laid.width, laid.height, 1.)),
        )
        .expect("a picture");
    let at = (y * laid.width as usize + x) * 4;
    let bgra = &image.as_bytes(0).expect("one frame")[at..at + 4];
    u32::from_le_bytes([bgra[0], bgra[1], bgra[2], bgra[3]])
}

#[test]
fn a_scene_is_painted_shape_by_shape() {
    let mut scene = golden();
    scene.ops.retain(|op| op.kind != DiagramOpKind::Unknown);
    let example = Laid::from_scene(&scene, false).expect("a size");
    // The ellipse's middle, and a corner with only the example's own ground.
    assert_eq!(pixel(&example, 92, 72), 0xff33_3333);
    assert_eq!(pixel(&example, 118, 94), 0xff1e_1e1e);

    // A band fades from its first colour to its last.
    let mut band = op(DiagramOpKind::Path);
    band.path = Some("M 0 10 L 100 10 L 100 30 L 0 30 Z".into());
    band.fill = Some(0xffff_0000);
    band.gradient = Some(DiagramGradientDto {
        x1: 0.,
        y1: 0.,
        x2: 100.,
        y2: 0.,
        colors: vec![0xffff_0000, 0xff00_00ff],
    });
    let faded = laid(vec![band.clone()]);
    assert!(pixel(&faded, 2, 20) & 0x00ff_00ff > 0x00f0_0000);
    assert!(pixel(&faded, 97, 20) & 0xff > 0xf0);
    band.gradient = None;
    assert_eq!(pixel(&laid(vec![band]), 97, 20), 0xffff_0000);

    // Half see-through, and a path that is no path is not drawn.
    let mut pane = op(DiagramOpKind::Rect);
    (pane.width, pane.height) = (Some(100.), Some(40.));
    pane.fill = Some(0x8000_ff00);
    let mut stray = op(DiagramOpKind::Path);
    stray.path = Some("M 0 0\"/><script>".into());
    stray.fill = Some(0xff00_0000);
    let drawn = laid(vec![pane, stray]);
    assert_eq!(pixel(&drawn, 50, 20) >> 24, 0x80);
    assert!(!drawn.picture().contains("script"));
}

/// The core gives a light diagram white where it brings no ground of its own.
#[test]
fn a_diagram_stands_on_the_ground_it_brings() {
    for (background, dark, seen) in [
        (Some(0xffff_ffff), false, None),
        (None, true, None),
        (Some(0xffff_ffff), true, Some("#ffffff")),
        (Some(0xff33_3333), false, Some("#333333")),
    ] {
        let drawn = on(background, vec![], dark);
        let case = format!("{background:?}, dark: {dark}");
        let argb = background.filter(|_| seen.is_some()).unwrap_or(0) as u32;
        assert_eq!(pixel(&drawn, 99, 39), argb, "{case}");
        // All of the page, also below a small diagram.
        let page = seen.map(|colour| format!("html,body{{background:{colour}}}"));
        let markup = drawn.in_page();
        assert_eq!(markup.contains("html,body"), page.is_some(), "{case}");
        assert!(page.is_none_or(|rule| markup.contains(&rule)), "{case}");
    }
}

#[test]
fn words_stand_in_their_box_line_by_line_and_escaped() {
    let mut label = op(DiagramOpKind::Text);
    (label.x, label.y) = (Some(10.), Some(0.));
    (label.width, label.height) = (Some(80.), Some(40.));
    label.text = Some("<b>Tide</b> & \u{0}moon\nebb".into());
    label.font_size = Some(10.);
    label.fill = Some(0xff00_0000);
    let markup = laid(vec![label.clone()]).in_page();
    assert!(markup.contains(">&lt;b&gt;Tide&lt;/b&gt; &amp; moon</text>"));
    // Two lines of 12 about the middle of 40, their letters 3.5 below.
    assert!(
        markup.contains("x=\"50\" y=\"17.5\"") && markup.contains("x=\"50\" y=\"29.5\""),
        "{markup}"
    );
    label.align = Some(DiagramTextAlign::Right);
    label.rotation = Some(90.);
    let markup = laid(vec![label.clone()]).picture();
    assert!(markup.contains("text-anchor=\"end\"") && markup.contains("x=\"90\""));
    assert!(markup.contains("transform=\"rotate(90 50 20)\""));
    // A label without a colour isn't seen, nor is one the core gave none.
    label.fill = None;
    assert_eq!(laid(vec![label]).body, "");
}

#[test]
fn a_large_diagram_gets_fewer_pixels_and_no_size_no_picture() {
    let sides = |w, h, scale| {
        let size = pixels(w, h, scale);
        (i32::from(size.width), i32::from(size.height))
    };
    assert_eq!(sides(600., 400., 2.), (1200, 800));
    // Wider than any column, it is made for one.
    assert_eq!(sides(8000., 2000., 2.), (2400, 600));
    let (w, h) = sides(674., 6246., 2.);
    assert_eq!(h, 8192);
    assert!((880..=884).contains(&w), "{w}");
    let mut scene = golden();
    scene.height = 0.;
    assert!(Laid::from_scene(&scene, false).is_none());
}

/// Each diagram is asked for once, for the light and the dark; what the core
/// refuses stays refused, and what it could not answer is asked again later.
#[gpui_kit::test]
fn the_core_is_asked_once_and_again_only_when_it_could_not_answer(
    cx: &mut gpui_kit::TestAppContext,
) {
    let daemon = FakeDaemon::default();
    let known = |code: &str| SCENES.with(|s| s.borrow().all.get(&(hash_of(code), true)).cloned());
    let request = |code: &str, cx: &mut gpui_kit::TestAppContext| {
        cx.update(|cx| ask((hash_of(code), true), code, daemon.rpc(), cx));
        assert!(matches!(known(code), Some(Scene::Asked)));
        assert!(!cx.update(|cx| settled(PreviewKind::Mermaid, code, true, cx)));
        cx.run_until_parked();
        assert!(cx.update(|cx| settled(PreviewKind::Mermaid, code, true, cx)));
    };
    daemon.once::<methods::DiagramsRender>(Ok(golden()));
    request("graph LR; Wp575Dock --> Isle", cx);
    assert!(matches!(
        known("graph LR; Wp575Dock --> Isle"),
        Some(Scene::Laid(_))
    ));
    assert_eq!(
        daemon.calls::<methods::DiagramsRender>(),
        [serde_json::json!({ "code": "graph LR; Wp575Dock --> Isle", "dark": true })]
    );

    let refused = |code| conduit_daemon::protocol::error(code, "synthetic");
    for (n, code) in [codes::INVALID_PARAMS, codes::TIMEOUT].iter().enumerate() {
        let diagram = format!("graph LR; Wp575Refused{n}");
        daemon.once::<methods::DiagramsRender>(Err(refused(code)));
        request(&diagram, cx);
        cx.executor().advance_clock(ASK_AGAIN * 2);
        cx.run_until_parked();
        assert!(matches!(known(&diagram), Some(Scene::Refused)));
        assert_eq!(
            cx.update(|cx| stage(PreviewKind::Mermaid, &diagram, true, cx)),
            4
        );
    }

    daemon.once::<methods::DiagramsRender>(Err(refused(codes::METHOD_NOT_FOUND)));
    request("graph LR; Wp575Away", cx);
    assert!(matches!(
        known("graph LR; Wp575Away"),
        Some(Scene::Unanswered { due: false })
    ));
    cx.executor().advance_clock(ASK_AGAIN);
    cx.run_until_parked();
    assert!(matches!(
        known("graph LR; Wp575Away"),
        Some(Scene::Unanswered { due: true })
    ));
}

/// A diagram in a row.
struct Row(&'static str);

impl gpui_kit::Render for Row {
    fn render(
        &mut self,
        window: &mut Window,
        cx: &mut gpui_kit::Context<Self>,
    ) -> impl gpui_kit::IntoElement {
        use gpui_kit::{InteractiveElement as _, ParentElement as _, Styled as _, div, px};
        let block =
            super::super::diagram_block("a1", 0, DiagramKind::Mermaid, self.0, false, window, cx);
        div()
            .flex()
            .flex_col()
            .child(div().w(px(480.)).child(block))
            .child(div().debug_selector(|| "row-below".into()).size(px(10.)))
    }
}

/// While the core can't be asked, a diagram stands as its code, also each time
/// it is asked again, and the row below it stays where it is. Its answer is
/// drawn.
#[gpui_kit::test]
fn a_diagram_asked_for_again_keeps_its_height(cx: &mut gpui_kit::TestAppContext) {
    let daemon = FakeDaemon::default();
    daemon.on::<methods::DiagramsRender>(|_| {
        Err(conduit_daemon::protocol::error(
            codes::METHOD_NOT_FOUND,
            "synthetic",
        ))
    });
    cx.update(|cx| {
        crate::views::test_globals(cx);
        cx.set_global(DiagramDaemon(daemon.rpc()));
    });
    let (_, vcx) = cx.add_window_view(|_, _| Row("graph LR; Wp13Jetty --> Reef"));
    vcx.run_until_parked();
    let below = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.debug_bounds("row-below").expect("a row").origin.y
    };
    let at = below(vcx);
    for asked in 2..=3 {
        let held = daemon.hold::<methods::DiagramsRender>();
        vcx.executor().advance_clock(ASK_AGAIN);
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::DiagramsRender>().len(), asked);
        assert_eq!(below(vcx), at, "while it is asked again");
        held.release();
        vcx.run_until_parked();
        assert_eq!(below(vcx), at, "after no answer");
    }
    daemon.returns::<methods::DiagramsRender>(golden());
    vcx.executor().advance_clock(ASK_AGAIN);
    vcx.run_until_parked();
    let key = (hash_of("graph LR; Wp13Jetty --> Reef"), false);
    SCENES.with(|s| assert!(matches!(s.borrow().all.get(&key), Some(Scene::Laid(_)))));
}

/// More refused diagrams than scenes are kept on screen: none of the refused is
/// forgotten for the scenes, which make room among themselves.
#[test]
fn scenes_make_room_among_themselves() {
    let mut scenes = Scenes::default();
    scenes.put((0, false), Scene::Refused);
    for n in 1..=KEPT as u64 + 1 {
        scenes.put((n, false), Scene::Laid(Rc::new(laid(vec![]))));
    }
    assert!(scenes.all.contains_key(&(0, false)));
    assert!(!scenes.all.contains_key(&(1, false)));
    assert_eq!(scenes.all.len(), KEPT + 1);
}
