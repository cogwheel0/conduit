//! Which of a window's visualizations have a page. Each page is a native view
//! and a web process of its own, so only the [`MOST`] nearest to the middle of
//! the window have one; the others keep their place.

use std::cell::RefCell;
use std::collections::HashMap;

use gpui_kit::{App, Bounds, EntityId, Pixels, WeakEntity, Window};

use super::VisualizationView;

/// How many pages a window has at most.
pub const MOST: usize = 6;

/// How much nearer to the middle another must be to take a page away.
const STAYS: f32 = 120.;

struct Drawn {
    view: WeakEntity<VisualizationView>,
    /// From the middle of the window, in points.
    away: f32,
}

#[derive(Default)]
struct Charts {
    /// Those drawn in this frame.
    drawn: HashMap<EntityId, Drawn>,
    /// Those with a page, or one on its way.
    awake: HashMap<EntityId, WeakEntity<VisualizationView>>,
}

thread_local! {
    static WINDOWS: RefCell<HashMap<u64, Charts>> = RefCell::new(HashMap::new());
}

/// Notes that `view` is drawn at `bounds` in this frame.
pub fn drawn(
    id: EntityId,
    view: WeakEntity<VisualizationView>,
    bounds: Bounds<Pixels>,
    window: &Window,
) {
    let middle = f32::from(window.viewport_size().height) / 2.;
    let away = (f32::from(bounds.center().y) - middle).abs();
    WINDOWS.with(|w| {
        let mut windows = w.borrow_mut();
        let charts = windows
            .entry(window.window_handle().window_id().as_u64())
            .or_default();
        charts.drawn.insert(id, Drawn { view, away });
    });
}

/// The ids to have a page, of those `drawn` at a distance: the nearest, where
/// one that is awake stays unless another is clearly nearer.
fn nearest(drawn: impl Iterator<Item = (EntityId, f32, bool)>) -> Vec<EntityId> {
    let mut drawn: Vec<(f32, EntityId)> = drawn
        .map(|(id, away, awake)| (if awake { away - STAYS } else { away }, id))
        .collect();
    drawn.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
    drawn.into_iter().take(MOST).map(|(_, id)| id).collect()
}

/// At the end of a frame: wakes the nearest once it is drawn, and lets the
/// others go.
pub fn frame_ended(window: &mut Window, cx: &mut App) {
    let key = window.window_handle().window_id().as_u64();
    let change = WINDOWS.with(|w| {
        let mut windows = w.borrow_mut();
        let charts = windows.get_mut(&key)?;
        let drawn = std::mem::take(&mut charts.drawn);
        let awake = &mut charts.awake;
        let wanted = nearest(
            drawn
                .iter()
                .map(|(id, d)| (*id, d.away, awake.contains_key(id))),
        );
        let sleep: Vec<_> = awake
            .iter()
            .filter(|(id, _)| !wanted.contains(id))
            .map(|(_, view)| view.clone())
            .collect();
        // Those awake are told too: one may have let its page go by itself.
        let wake: Vec<_> = wanted.iter().map(|id| drawn[id].view.clone()).collect();
        *awake = wanted
            .into_iter()
            .map(|id| (id, drawn[&id].view.clone()))
            .collect();
        if awake.is_empty() {
            windows.remove(&key);
        }
        Some((wake, sleep))
    });
    let Some((wake, sleep)) = change else {
        return;
    };
    let wake: Vec<_> = wake
        .into_iter()
        .filter(|view| view.upgrade().is_some_and(|v| v.read(cx).wants_page()))
        .collect();
    if wake.is_empty() && sleep.is_empty() {
        return;
    }
    // A frame is no place to make a native view.
    window.defer(cx, move |window, cx| {
        for view in sleep {
            let _ = view.update(cx, |v, cx| v.sleep(cx));
        }
        for view in wake {
            let _ = view.update(cx, |v, cx| v.wake(window, cx));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_nearest_to_the_middle_have_a_page() {
        let id = |n: u64| EntityId::from(n);
        let at = |ways: &[(u64, f32, bool)]| {
            let mut ids: Vec<u64> = nearest(ways.iter().map(|(n, a, w)| (id(*n), *a, *w)))
                .into_iter()
                .map(|id| id.as_u64() & 0xffff_ffff)
                .collect();
            ids.sort();
            ids
        };
        let asleep: Vec<_> = (1..=9).map(|n| (n, n as f32 * 100., false)).collect();
        assert_eq!(at(&asleep), [1, 2, 3, 4, 5, 6]);
        // The sixth is awake: the seventh doesn't take its place by a hair.
        let mut close = asleep.clone();
        close[5] = (6, 660., true);
        close[6] = (7, 640., false);
        assert_eq!(at(&close), [1, 2, 3, 4, 5, 6]);
        close[5].1 = 800.;
        assert_eq!(at(&close), [1, 2, 3, 4, 5, 7]);
        assert_eq!(at(&asleep[..2]), [1, 2]);
    }
}
