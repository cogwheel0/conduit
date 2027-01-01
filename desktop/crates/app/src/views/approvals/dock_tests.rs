//! How an answered card leaves (moved whole from `approvals.rs`).

use super::*;

#[test]
fn an_answered_card_fades_where_it_stands_then_its_room_closes() {
    let going = |p: f32| dock_motion(motion::appear_at(p, false, false), false);
    for i in 0..=20 {
        let d = going(i as f32 / 20.);
        assert_eq!((d.travel, d.anchor), (0., Anchor::Bottom), "{d:?}");
        // Visible at all: (almost) whole.
        if d.opacity > 0.15 {
            assert!(d.height > 0.95, "cut while visible: {d:?}");
        }
    }
    assert_eq!(going(1.).opacity, 1.);
    assert_eq!(going(0.45).opacity, 0.);
    assert_eq!(going(0.).height, 0.);
    // Coming in it still rises from the composer.
    let coming = dock_motion(motion::appear_at(0.5, true, false), false);
    assert_eq!(coming.anchor, Anchor::Top);
    assert!(coming.travel > 0.);
    // Reduce Motion: a fade, the room kept until it has gone.
    let reduced = dock_motion(motion::appear_at(0.5, false, true), true);
    assert_eq!((reduced.height, reduced.travel), (1., 0.));
}
