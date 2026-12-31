# accesskit_macos 0.26.3, patched

A copy of `accesskit_macos` 0.26.3 from crates.io (MIT OR Apache-2.0, see
LICENSE-APACHE), used through `[patch.crates-io]` in `desktop/Cargo.toml`.
Only `src/`, the README, the licence and the manifest are kept. The manifest
says `publish = false`, so the licence notices list the crate once
(`packaging/notices`).

## Changes

1. `src/subclass.rs` is 0.27.2's, which leaves the view's class alone when key-value observing has
   subclassed AccessKit's subclass in turn (AccessKit/accesskit#835), without
   the panic for a view that is observed before the adapter is made: such a
   view is subclassed as in 0.26.3.

   GPUI drops the adapter as a window goes. 0.26.3 then sets the content
   view's class back to `NSView` whatever it is, which takes the observers'
   class away. On a Mac with a Touch Bar, AppKit observes `nextResponder` of
   the first responder's chain, and its next display cycle ends the app:
   "Cannot remove an observer <_NSTouchBarFinderObservation …> for the key
   path "nextResponder" from <NSView …> because it is not registered as an
   observer." Covered by `conduit-components`' `observed_content_view`.

gpui-pre-macos 0.3.11 takes accesskit 0.24 and so no accesskit_macos past
0.26. Drop this copy once GPUI takes accesskit_macos 0.27.2 or later. Windows
have to be made before anything observes them then, or 0.27.2 panics.
