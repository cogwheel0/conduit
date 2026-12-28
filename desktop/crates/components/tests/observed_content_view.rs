//! A window can go while AppKit observes its content view, as it does on a Mac
//! with a Touch Bar (patch 1 in vendor/accesskit_macos/PATCHES.md).

#[cfg(target_os = "macos")]
mod mac {
    use std::ffi::c_void;
    use std::ptr::null_mut;

    use accesskit::{ActionHandler, ActionRequest, ActivationHandler, TreeUpdate};
    use accesskit_macos::SubclassingAdapter;
    use objc2::rc::Retained;
    use objc2::runtime::{AnyObject, NSObject};
    use objc2::{AnyThread, class, define_class, msg_send};
    use objc2_foundation::NSString;

    define_class!(
        // SAFETY: NSObject asks nothing of a subclass, and this has no ivars.
        #[unsafe(super(NSObject))]
        #[name = "ConduitTestObserver"]
        struct Observer;
    );

    struct Nothing;

    impl ActivationHandler for Nothing {
        fn request_initial_tree(&mut self) -> Option<TreeUpdate> {
            None
        }
    }

    impl ActionHandler for Nothing {
        fn do_action(&mut self, _: ActionRequest) {}
    }

    /// An observer that AppKit takes off again only after the window's adapter
    /// has gone. Where it isn't registered any more, that throws, and an
    /// Objective-C exception ends the process.
    pub fn observer_outlives_the_adapter(observed_first: bool) {
        // SAFETY: on the main thread; the view, the key and the observer are
        // held to the end, and each observation is taken off again.
        unsafe {
            let view: Retained<AnyObject> = msg_send![class!(NSView), new];
            let observer: Retained<Observer> = msg_send![Observer::alloc(), init];
            let key = NSString::from_str("nextResponder");
            let observe = || {
                let _: () = msg_send![&*view, addObserver: &*observer, forKeyPath: &*key,
                    options: 0usize, context: null_mut::<c_void>()];
            };
            if observed_first {
                observe();
            }
            let pointer = Retained::as_ptr(&view).cast_mut().cast::<c_void>();
            let adapter = SubclassingAdapter::new(pointer, Nothing, Nothing);
            if !observed_first {
                observe();
            }
            drop(adapter);
            let _: () = msg_send![&*view, removeObserver: &*observer, forKeyPath: &*key];
            // The view takes another adapter.
            drop(SubclassingAdapter::new(pointer, Nothing, Nothing));
        }
    }
}

fn main() {
    #[cfg(target_os = "macos")]
    for observed_first in [false, true] {
        mac::observer_outlives_the_adapter(observed_first);
        println!("observed before the adapter: {observed_first} ... ok");
    }
}
