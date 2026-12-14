//! The main window's geometry and layout (`window-state.json`): saved as the
//! window moves and resizes (coalesced), restored on launch, and kept on a
//! display that still exists.

use std::path::PathBuf;
use std::time::Duration;

use gpui_kit::{
    App, AsyncApp, Bounds, Context, Pixels, Task, WeakEntity, WindowBounds, point, px, size,
};

use crate::prefs::{self, WindowState};

pub struct LayoutStore {
    pub state: WindowState,
    path: PathBuf,
    pending_save: Option<Task<()>>,
}

impl LayoutStore {
    pub fn load(path: PathBuf) -> Self {
        Self {
            state: prefs::load::<WindowState>(&path).sanitized(),
            path,
            pending_save: None,
        }
    }

    pub fn save_now(&self) {
        if let Err(e) = prefs::save(&self.path, &self.state) {
            log::error!("could not save {}: {e}", self.path.display());
        }
    }

    /// Saves after a short quiet period (window drags send many updates).
    fn save_soon(&mut self, cx: &mut Context<Self>) {
        self.pending_save = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor()
                    .timer(Duration::from_millis(400))
                    .await;
                let _ = this.update(cx, |s, _| s.save_now());
            },
        ));
    }

    /// Opens or closes the side pane.
    pub fn set_side_pane_open(&mut self, open: bool, cx: &mut Context<Self>) {
        if self.state.side_pane_open != open {
            self.state.side_pane_open = open;
            self.save_soon(cx);
            cx.notify();
        }
    }

    /// The side pane's width, as its edge is dragged.
    pub fn set_side_pane_width(&mut self, width: f32, cx: &mut Context<Self>) {
        let width = width.max(crate::prefs::SIDE_PANE_MIN_WIDTH);
        if (self.state.side_pane_width - width).abs() >= 0.5 {
            self.state.side_pane_width = width;
            self.save_soon(cx);
            cx.notify();
        }
    }

    /// The sidebar's width, as its edge is dragged or stepped (within its
    /// range; the window caps what shows, not what is kept).
    pub fn set_sidebar_width(&mut self, width: f32, cx: &mut Context<Self>) {
        let width = width.clamp(prefs::SIDEBAR_MIN_WIDTH, prefs::SIDEBAR_MAX_WIDTH);
        if self
            .state
            .sidebar_width
            .is_none_or(|kept| (kept - width).abs() >= 0.5)
        {
            self.state.sidebar_width = Some(width);
            self.save_soon(cx);
            cx.notify();
        }
    }

    /// Double-click on the sidebar's edge: back to the density's default.
    pub fn reset_sidebar_width(&mut self, cx: &mut Context<Self>) {
        if self.state.sidebar_width.take().is_some() {
            self.save_soon(cx);
            cx.notify();
        }
    }

    pub fn toggle_sidebar(&mut self, cx: &mut Context<Self>) {
        self.state.sidebar_visible = !self.state.sidebar_visible;
        self.save_soon(cx);
        cx.notify();
    }

    /// Whether the app fronted the main window last (see
    /// [`crate::windows`]): what it opens before the daemon answers.
    pub fn last_main(&self) -> bool {
        self.state.opens_main()
    }

    /// Remembers which window the app fronts now.
    pub fn set_last_main(&mut self, main: bool, cx: &mut Context<Self>) {
        if self.state.last_main != Some(main) {
            self.state.last_main = Some(main);
            self.save_soon(cx);
        }
    }

    /// Records the window's bounds as GPUI reports them.
    pub fn set_bounds(&mut self, bounds: WindowBounds, cx: &mut Context<Self>) {
        let (rect, maximized) = match bounds {
            WindowBounds::Windowed(b) => (b, false),
            WindowBounds::Maximized(b) => (b, true),
            // Full screen keeps the windowed geometry for next time.
            WindowBounds::Fullscreen(_) => return,
        };
        let next = WindowState {
            x: Some(f32::from(rect.origin.x)),
            y: Some(f32::from(rect.origin.y)),
            width: f32::from(rect.size.width),
            height: f32::from(rect.size.height),
            maximized,
            sidebar_visible: self.state.sidebar_visible,
            side_pane_open: self.state.side_pane_open,
            side_pane_width: self.state.side_pane_width,
            sidebar_width: self.state.sidebar_width,
            last_main: self.state.last_main,
        }
        .sanitized();
        if next != self.state {
            self.state = next;
            self.save_soon(cx);
        }
    }

    /// The bounds to open the window with: the saved ones if they still land
    /// on a display, else centred at the saved size.
    pub fn initial_bounds(&self, cx: &App) -> WindowBounds {
        let s = &self.state;
        let wanted = size(px(s.width), px(s.height));
        let saved = match (s.x, s.y) {
            (Some(x), Some(y)) => Some(Bounds::new(point(px(x), px(y)), wanted)),
            _ => None,
        };
        let on_screen = |b: &Bounds<Pixels>| {
            cx.displays().iter().any(|d| {
                let db = d.bounds();
                // At least a 100×40 grab area visible on some display.
                let ix = f32::from(b.right().min(db.right())) - f32::from(b.left().max(db.left()));
                let iy = f32::from(b.bottom().min(db.bottom())) - f32::from(b.top().max(db.top()));
                ix >= 100. && iy >= 40.
            })
        };
        let rect = saved
            .filter(on_screen)
            .unwrap_or_else(|| Bounds::centered(None, wanted, cx));
        if s.maximized {
            WindowBounds::Maximized(rect)
        } else {
            WindowBounds::Windowed(rect)
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;

    /// The sidebar's kept width: a drag keeps it (within its range), Hide
    /// and Show Sidebar leave it, a window moved or resized keeps it, a
    /// reset forgets it, and the file holds it across launches.
    #[gpui_kit::test]
    fn the_sidebar_width_is_kept_across_hide_show_resize_and_launches(cx: &mut TestAppContext) {
        let temp = crate::temp_dir_for_test();
        let path = temp.path().join("window-state.json");
        let store = cx.new(|_| LayoutStore::load(path.clone()));
        store.update(cx, |s, cx| {
            s.set_sidebar_width(900., cx);
            assert_eq!(s.state.sidebar_width, Some(prefs::SIDEBAR_MAX_WIDTH));
            s.set_sidebar_width(320., cx);
            s.toggle_sidebar(cx);
            s.toggle_sidebar(cx);
            s.set_bounds(
                WindowBounds::Windowed(Bounds::new(
                    point(px(40.), px(60.)),
                    size(px(900.), px(700.)),
                )),
                cx,
            );
            assert_eq!(s.state.sidebar_width, Some(320.));
            s.save_now();
        });
        assert_eq!(
            LayoutStore::load(path.clone()).state.sidebar_width,
            Some(320.)
        );
        store.update(cx, |s, cx| {
            s.reset_sidebar_width(cx);
            assert_eq!(s.state.sidebar_width, None);
        });
    }
}
