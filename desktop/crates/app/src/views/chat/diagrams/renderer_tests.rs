//! What the renderer's page can't do ends as the diagram's code.

use super::*;

/// A size the page could not give (an aspect ratio of almost nothing
/// makes a height of Infinity, which JSON sends as null) ends that
/// diagram as failed, never a message that cannot be read and a job
/// left in flight; a size past the limit is not drawn either.
#[test]
fn a_diagram_without_a_size_it_can_draw_fails() {
    let message: PageMessage = serde_json::from_str(
        r#"{"type":"done","id":3,"ok":true,"png":"data:image/png;base64,AA","width":640,"height":null}"#,
    )
    .expect("read, with no height");
    assert_eq!(message.id, 3);
    assert_eq!(drawable_size(message.width, message.height), None);
    assert_eq!(drawable_size(Some(640.), Some(320.)), Some((640., 320.)));
    assert_eq!(drawable_size(Some(640.), Some(1e9)), None);
    assert_eq!(drawable_size(Some(f64::INFINITY), Some(10.)), None);
    assert_eq!(drawable_size(Some(0.), Some(10.)), None);
    // Each side within the limit, the area past it.
    assert_eq!(drawable_size(Some(2400.), Some(2400.)), None);
    assert_eq!(
        drawable_size(Some(2400.), Some(1600.)),
        Some((2400., 1600.))
    );
    // The page bounds what it draws the same way.
    assert!(RENDERER_JS.contains("Number.isFinite(r)&&r>=0.2&&r<=10"));
    assert!(RENDERER_JS.contains(&format!("MAX_SIDE={MAX_SIDE},MAX_AREA={MAX_AREA};")));
    // A chart whose type does not exist registers itself before it
    // throws: whatever was registered on the canvas is destroyed.
    let chart = RENDERER_JS
        .find("try{new Chart(c,cfg);")
        .expect("built inside the try");
    let cleanup = RENDERER_JS[chart..]
        .find("finally{const made=Chart.getChart(c);if(made)made.destroy();")
        .expect("destroyed in finally");
    assert!(cleanup > 0);
    assert!(!RENDERER_JS.contains("const chart=new Chart(c,cfg);"));
}

/// A page whose rules can't be set never loads: the diagrams that wait for it
/// show their code at once, not after [`LOAD_TIMEOUT`].
#[gpui_kit::test]
fn a_refused_page_shows_the_code_at_once(cx: &mut gpui_kit::TestAppContext) {
    const WINDOW: u64 = u64::MAX - 383;
    let key = Key {
        kind: DiagramKind::Mermaid,
        code: 383,
        theme: 0,
        scale: 100,
    };
    let job = Job {
        id: 1,
        key: key.clone(),
        kind: DiagramKind::Mermaid,
        code: "graph TD".into(),
        theme: String::new(),
        scale: 1.,
    };
    CACHE.with(|c| {
        c.borrow_mut()
            .put(key.clone(), Drawn::Pending, Instant::now())
    });
    let renderer = Renderer {
        view: None,
        _refused: None,
        loaded: false,
        load_by: Instant::now() + LOAD_TIMEOUT,
        queue: VecDeque::from([job]),
        in_flight: None,
    };
    RENDERERS.with(|r| r.borrow_mut().insert(WINDOW, renderer));
    let failed = || CACHE.with(|c| matches!(c.borrow().drawn.get(&key), Some(Drawn::Failed)));

    cx.update(|cx| pump(WINDOW, cx));
    assert!(!failed(), "still loading");
    cx.update(|cx| page_refused(WINDOW, cx));
    assert!(failed());
    assert!(!RENDERERS.with(|r| r.borrow().contains_key(&WINDOW)));
    CACHE.with(|c| c.borrow_mut().remove(&key));
}
