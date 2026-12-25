//! The places a page (or a playing video) leaves out for what the app draws
//! over it. A native view lies above everything GPUI draws, so the model
//! picker, a popover or the button to the newest message would be under it.
//! The page's container leaves out their place instead: there the window shows
//! and takes the clicks. While a popover is open it takes all of the page's, as
//! a click beside it closes it. The page itself stays as it is.

use gpui_kit::{Bounds, Pixels, px};

use conduit_components::views::overlays::Overlay;

/// A place left out, in points from the container's top left.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Hole {
    pub bounds: Bounds<Pixels>,
    pub radius: Pixels,
}

impl Hole {
    /// Whether the point `x`, `y` from the container's top left is in it, as
    /// its round corners leave it out.
    #[cfg(any(target_os = "macos", test))]
    fn contains(&self, x: f32, y: f32) -> bool {
        let f = |p: Pixels| f32::from(p);
        let (half_w, half_h) = (
            f(self.bounds.size.width) / 2.,
            f(self.bounds.size.height) / 2.,
        );
        let from_middle = |at: f32, start: Pixels, half: f32| (at - f(start) - half).abs();
        let dx = from_middle(x, self.bounds.origin.x, half_w);
        let dy = from_middle(y, self.bounds.origin.y, half_h);
        let radius = f(self.radius);
        // How far into a corner's square, seen from where its curve turns.
        let (cx, cy) = (dx - (half_w - radius), dy - (half_h - radius));
        dx < half_w && dy < half_h && (cx <= 0. || cy <= 0. || cx.hypot(cy) < radius)
    }
}

/// What `overlays` take of a container shown at `visible` (both in the
/// window). A corner keeps its curve only where the whole overlay has room.
pub fn holes(visible: Bounds<Pixels>, overlays: &[Overlay]) -> Vec<Hole> {
    overlays
        .iter()
        .filter(|o| {
            let part = o.bounds.intersect(&visible);
            part.size.width > px(0.) && part.size.height > px(0.)
        })
        .map(|o| {
            let half = o.bounds.size.width.min(o.bounds.size.height) / 2.;
            Hole {
                bounds: Bounds::new(o.bounds.origin - visible.origin, o.bounds.size),
                radius: o.radius.min(half),
            }
        })
        .collect()
}

#[cfg(target_os = "macos")]
pub use mac::Clip;

#[cfg(target_os = "macos")]
mod mac {
    use std::cell::{Cell, RefCell};
    use std::ffi::c_void;

    use objc2::rc::Retained;
    use objc2::runtime::{AnyObject, Bool};
    use objc2::{
        DefinedClass as _, Encoding, MainThreadMarker, MainThreadOnly as _, RefEncode, class,
        define_class, msg_send,
    };
    use objc2_app_kit::NSView;
    use objc2_foundation::{NSPoint, NSRect, NSSize};

    use super::Hole;

    #[repr(C)]
    struct CgPath {
        _private: [u8; 0],
    }

    // SAFETY: an opaque Core Graphics type, only ever behind a pointer.
    unsafe impl RefEncode for CgPath {
        const ENCODING_REF: Encoding = Encoding::Pointer(&Encoding::Struct("CGPath", &[]));
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGPathCreateWithRect(rect: NSRect, transform: *const c_void) -> *const CgPath;
        fn CGPathCreateWithRoundedRect(
            rect: NSRect,
            width: f64,
            height: f64,
            transform: *const c_void,
        ) -> *const CgPath;
        fn CGPathCreateCopyBySubtractingPath(
            path: *const CgPath,
            other: *const CgPath,
            even_odd: bool,
        ) -> *const CgPath;
        fn CGPathRelease(path: *const CgPath);
    }

    /// What the container leaves out now.
    #[derive(Default)]
    pub struct Shown {
        holes: RefCell<Vec<Hole>>,
        size: Cell<NSSize>,
        /// No click is the page's.
        shielded: Cell<bool>,
        mask: RefCell<Option<Retained<AnyObject>>>,
    }

    define_class!(
        /// The clipping container of a page: what is outside it doesn't show,
        /// and neither does what is in a hole.
        // SAFETY: NSView has no subclassing requirements, and `Clip` no Drop.
        #[unsafe(super(NSView))]
        #[thread_kind = objc2::MainThreadOnly]
        #[ivars = Shown]
        pub struct Clip;

        impl Clip {
            /// A click in a hole is the window's, not the page's.
            #[unsafe(method(hitTest:))]
            fn hit_test(&self, at: NSPoint) -> *mut NSView {
                if self.ivars().shielded.get() {
                    return std::ptr::null_mut();
                }
                // SAFETY: as AppKit calls it, `at` in the superview's points.
                unsafe {
                    let above: Option<Retained<NSView>> = msg_send![self, superview];
                    let own: NSPoint = msg_send![self, convertPoint: at, fromView: above.as_deref()];
                    let (x, y) = (own.x as f32, (self.bounds().size.height - own.y) as f32);
                    let holes = self.ivars().holes.borrow();
                    if holes.iter().any(|hole| hole.contains(x, y)) {
                        return std::ptr::null_mut();
                    }
                    msg_send![super(self), hitTest: at]
                }
            }
        }
    );

    /// `hole` in a container `height` tall whose points run up.
    fn rect(hole: &Hole, height: f64) -> NSRect {
        let f = |p: gpui_kit::Pixels| f64::from(f32::from(p));
        let (o, s) = (hole.bounds.origin, hole.bounds.size);
        NSRect::new(
            NSPoint::new(f(o.x), height - f(o.y) - f(s.height)),
            NSSize::new(f(s.width), f(s.height)),
        )
    }

    impl Clip {
        pub fn new(mtm: MainThreadMarker) -> Retained<Self> {
            let this = Self::alloc(mtm).set_ivars(Shown::default());
            let frame = NSRect::new(NSPoint::new(0., 0.), NSSize::new(0., 0.));
            // SAFETY: NSView's designated initializer.
            unsafe { msg_send![super(this), initWithFrame: frame] }
        }

        /// Leaves out `holes` from now on, and every click while `shielded`.
        /// The layer is touched only when they change: a page that moves or
        /// plays is drawn on undisturbed.
        pub fn leave_out(&self, holes: Vec<Hole>, shielded: bool) {
            let shown = self.ivars();
            shown.shielded.set(shielded);
            let size = self.bounds().size;
            let same = *shown.holes.borrow() == holes && shown.size.get() == size;
            if same || holes.is_empty() && shown.holes.borrow().is_empty() {
                return;
            }
            shown.size.set(size);
            // SAFETY: Core Animation and Core Graphics calls on the main
            // thread; the layers retain what they are given.
            unsafe {
                let layer: *mut AnyObject = msg_send![self, layer];
                if layer.is_null() {
                    return;
                }
                let _: () = msg_send![class!(CATransaction), begin];
                let _: () = msg_send![class!(CATransaction), setDisableActions: Bool::YES];
                if holes.is_empty() {
                    let _: () = msg_send![layer, setMask: std::ptr::null_mut::<AnyObject>()];
                } else {
                    let whole = self.bounds();
                    let flipped: Bool = msg_send![layer, contentsAreFlipped];
                    let mut path = CGPathCreateWithRect(whole, std::ptr::null());
                    for hole in &holes {
                        let mut r = rect(hole, whole.size.height);
                        if flipped.as_bool() {
                            r.origin.y = whole.size.height - r.origin.y - r.size.height;
                        }
                        let radius = f64::from(f32::from(hole.radius));
                        let out = CGPathCreateWithRoundedRect(r, radius, radius, std::ptr::null());
                        let rest = CGPathCreateCopyBySubtractingPath(path, out, false);
                        CGPathRelease(out);
                        CGPathRelease(path);
                        path = rest;
                    }
                    let mask: Retained<AnyObject> = shown
                        .mask
                        .borrow_mut()
                        .get_or_insert_with(|| msg_send![class!(CAShapeLayer), layer])
                        .clone();
                    let _: () = msg_send![&*mask, setFrame: whole];
                    let _: () = msg_send![&*mask, setPath: path];
                    CGPathRelease(path);
                    let _: () = msg_send![layer, setMask: &*mask];
                }
                let _: () = msg_send![class!(CATransaction), commit];
            }
            *shown.holes.borrow_mut() = holes;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui_kit::{point, size};

    #[test]
    fn a_page_leaves_out_what_lies_over_its_shown_part() {
        let at =
            |x: f32, y: f32, w: f32, h: f32| Bounds::new(point(px(x), px(y)), size(px(w), px(h)));
        let over = |bounds, radius| Overlay {
            bounds,
            radius: px(radius),
            popover: false,
        };
        let page = at(100., 50., 400., 300.);
        let holes = holes(
            page,
            &[
                over(at(60., 40., 200., 100.), 12.),
                over(at(280., 300., 36., 36.), 999.),
                over(at(0., 0., 100., 400.), 0.),
                over(at(100., 350., 400., 20.), 0.),
            ],
        );
        let hole = |bounds, radius| Hole {
            bounds,
            radius: px(radius),
        };
        assert_eq!(
            holes,
            [
                hole(at(-40., -10., 200., 100.), 12.),
                hole(at(180., 250., 36., 36.), 18.),
            ],
            "not the two beside it"
        );
    }

    /// A click takes the hole as it is drawn: in the corner beside a round
    /// button the page shows, and has the click.
    #[test]
    fn a_click_takes_a_holes_round_corners() {
        let hole = |w: f32, h: f32, radius: f32| Hole {
            bounds: Bounds::new(point(px(100.), px(50.)), size(px(w), px(h))),
            radius: px(radius),
        };
        let button = hole(36., 36., 18.);
        let card = hole(200., 100., 12.);
        for (hole, x, y, inside) in [
            (button, 118., 68., true),
            (button, 101., 68., true),
            (button, 103., 53., false),
            (button, 133., 83., false),
            (button, 99., 68., false),
            (card, 102., 52., false),
            (card, 104., 54., true),
            (card, 113., 50.5, true),
            (card, 298., 148., false),
            (card, 200., 151., false),
            (hole(200., 100., 0.), 100.5, 50.5, true),
        ] {
            assert_eq!(hole.contains(x, y), inside, "{hole:?} at {x}, {y}");
        }
    }
}
