//! A window's frame on screen where GPUI leaves it short on Windows: the
//! size of a dialog's content, and a window kept inside its display's work
//! area.
//!
//! GPUI's Windows backend turns a content size into a frame by the gap
//! between the two it measured as the window was created. A `Dialog`
//! window (`WS_POPUP`) is created 0×0, so that gap reads as nothing, and
//! every size asked of it (its opening size, `Window::resize`) lands on its
//! outer frame: the content comes out short by the caption and borders (at
//! 100%, 39 points tall and 16 wide), and each resize to the content's own
//! width takes another 16 off. And GPUI centres a window's content in the
//! work area, so the caption above it can start above the screen. Here the
//! gap is measured on the window as it is.

use gpui_kit::{App, Pixels, Size, Window};

/// A rectangle in device pixels, as Win32 gives it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Frame {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl Frame {
    pub const fn new(x: i32, y: i32, width: i32, height: i32) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }
}

/// The frame that holds content `content` (device pixels) for a window
/// whose frame is `outer` around content `inner` now: the same edges
/// around it, its top where it is and its centre where it was.
pub fn around_content(outer: Frame, inner: (i32, i32), content: (i32, i32)) -> Frame {
    let width = content.0 + (outer.width - inner.0);
    let height = content.1 + (outer.height - inner.1);
    Frame::new(outer.x - (width - outer.width) / 2, outer.y, width, height)
}

/// `frame` moved, and cut where it is larger, so that all of it is inside
/// `work`: a caption off the screen can't be dragged, nor a button there
/// pressed.
pub fn inside(frame: Frame, work: Frame) -> Frame {
    let width = frame.width.min(work.width);
    let height = frame.height.min(work.height);
    Frame::new(
        frame.x.clamp(work.x, work.x + work.width - width),
        frame.y.clamp(work.y, work.y + work.height - height),
        width,
        height,
    )
}

/// Gives `window`'s content `size` (points), its frame inside its display's
/// work area. Off Windows, GPUI's own resize does it (X11 sizes the
/// content, and the window manager frames it).
pub fn set_content_size(window: &mut Window, size: Size<Pixels>, cx: &App) {
    #[cfg(target_os = "windows")]
    if let Some(hwnd) = win32::Hwnd::of(window) {
        let scale = window.scale_factor();
        let content = (
            (f32::from(size.width) * scale).round() as i32,
            (f32::from(size.height) * scale).round() as i32,
        );
        // After this update: Windows calls back into GPUI as it resizes.
        cx.foreground_executor()
            .spawn(async move { win32::place(hwnd, Some(content)) })
            .detach();
        return;
    }
    let _ = cx;
    window.resize(size);
}

/// Moves `window` so that all of its frame is inside its display's work
/// area (Windows; elsewhere the window manager keeps it there). A maximized
/// or full-screen window is left as it is.
pub fn keep_inside_work_area(window: &Window, cx: &App) {
    #[cfg(target_os = "windows")]
    if !window.is_fullscreen()
        && !window.is_maximized()
        && let Some(hwnd) = win32::Hwnd::of(window)
    {
        cx.foreground_executor()
            .spawn(async move { win32::place(hwnd, None) })
            .detach();
    }
    #[cfg(not(target_os = "windows"))]
    let _ = (window, cx);
}

#[cfg(target_os = "windows")]
mod win32 {
    use super::{Frame, around_content, inside};
    use windows::Win32::Foundation::{HWND, RECT};
    use windows::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        GetClientRect, GetWindowRect, IsZoomed, SWP_NOACTIVATE, SWP_NOZORDER, SetWindowPos,
    };

    /// A GPUI window's HWND, kept as a number so a task can carry it.
    #[derive(Clone, Copy)]
    pub struct Hwnd(isize);

    impl Hwnd {
        pub fn of(window: &gpui_kit::Window) -> Option<Self> {
            use raw_window_handle::{HasWindowHandle, RawWindowHandle};
            let handle = HasWindowHandle::window_handle(window).ok()?;
            let RawWindowHandle::Win32(win32) = handle.as_raw() else {
                return None;
            };
            Some(Self(win32.hwnd.get()))
        }
    }

    fn frame(r: RECT) -> Frame {
        Frame::new(r.left, r.top, r.right - r.left, r.bottom - r.top)
    }

    /// Sizes the window's content to `content` (device pixels) when given,
    /// then keeps its frame inside the work area of its display. A window
    /// closed meanwhile is left (its rectangles can't be read).
    pub fn place(hwnd: Hwnd, content: Option<(i32, i32)>) {
        let hwnd = HWND(hwnd.0 as *mut _);
        let (mut outer, mut client) = (RECT::default(), RECT::default());
        // SAFETY: plain Win32 calls on a window handle; on a window that has
        // gone they fail, and nothing is moved.
        unsafe {
            if IsZoomed(hwnd).as_bool()
                || GetWindowRect(hwnd, &mut outer).is_err()
                || GetClientRect(hwnd, &mut client).is_err()
            {
                return;
            }
            let now = frame(outer);
            let mut want = match content {
                Some(content) => around_content(
                    now,
                    (client.right - client.left, client.bottom - client.top),
                    content,
                ),
                None => now,
            };
            let mut info = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            if GetMonitorInfoW(monitor, &mut info).as_bool() {
                want = inside(want, frame(info.rcWork));
            }
            if want != now {
                let _ = SetWindowPos(
                    hwnd,
                    None,
                    want.x,
                    want.y,
                    want.width,
                    want.height,
                    SWP_NOZORDER | SWP_NOACTIVATE,
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The dialog Windows opened for Add Account: asked for 480 × 330, it
    /// took that as its frame, its content 16 narrower and 39 shorter.
    const OPENED: Frame = Frame::new(272, 64, 480, 330);
    const CONTENT: (i32, i32) = (464, 291);

    #[test]
    fn a_content_size_becomes_the_frame_around_it() {
        let fitted = around_content(OPENED, CONTENT, (480, 364));
        assert_eq!(fitted.width, 496, "the borders go around the content");
        assert_eq!(fitted.height, 403, "the caption goes above the content");
        assert_eq!(fitted.y, OPENED.y, "the top stays");
        assert_eq!(
            fitted.x + fitted.width / 2,
            OPENED.x + OPENED.width / 2,
            "the centre stays"
        );
    }

    #[test]
    fn the_same_content_size_leaves_the_frame_as_it_is() {
        assert_eq!(around_content(OPENED, CONTENT, CONTENT), OPENED);
    }

    /// Settings at 1024 × 768 with a 48-pixel taskbar: its content centred
    /// in the 720-pixel work area put its caption 19 pixels above the screen.
    #[test]
    fn a_frame_above_the_work_area_comes_down_into_it() {
        let work = Frame::new(0, 0, 1024, 720);
        let settings = Frame::new(74, -19, 876, 759);
        let placed = inside(settings, work);
        assert_eq!(placed, Frame::new(74, 0, 876, 720));
    }

    #[test]
    fn a_frame_past_the_right_and_bottom_edges_moves_back() {
        let work = Frame::new(1920, 0, 1280, 984);
        let placed = inside(Frame::new(3000, 900, 400, 300), work);
        assert_eq!(placed, Frame::new(2800, 684, 400, 300));
    }

    #[test]
    fn a_frame_inside_the_work_area_stays() {
        let work = Frame::new(0, 0, 1024, 720);
        let frame = Frame::new(100, 40, 600, 400);
        assert_eq!(inside(frame, work), frame);
    }
}
