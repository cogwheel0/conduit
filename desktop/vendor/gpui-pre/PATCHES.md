# gpui-pre 0.3.11, patched

A copy of `gpui-pre` 0.3.11 from crates.io (Apache-2.0, see LICENSE-APACHE),
used through `[patch.crates-io]` in `desktop/Cargo.toml`. Only `src/`,
`build.rs`, `resources/`, the README and the licence are kept; the manifest
drops the `[[example]]` targets and dev-dependencies, whose files are not
copied, and says `publish = false`, so the licence notices list the crate once
(`packaging/notices`). It is excluded from the workspace, so fmt, clippy and tests skip it.

## Changes

1. `src/window.rs`, `Window::dispatch_event`: `PlatformInput::FileDrop(_)`
   switches the input modality to `Mouse`, like `MouseMove` and `MouseDown`.

   Without it, a file dragged onto the window right after typing (the
   composer case) leaves the window in keyboard modality.
   `Hitbox::is_hovered` is false in keyboard modality, so the drop target's
   drag-over and `on_drop` handlers never run and the file is silently
   ignored.

2. `src/window/a11y/debug.rs`, `node_to_json`: each node's `bounds`
   (device pixels, window-relative), and `disabled` and `hidden` when set,
   in `Window::debug_a11y_tree_json`.

   The dump is debug output only; the desktop app's capture harness
   (`--capture`) finds controls by role and label in it and needs to know
   where they are on screen to hover, press and drag them, and the probe's
   screen dump (`tool/screen_check.dart`) judges disabled and hidden
   controls apart.

3. `src/window.rs`, `Window::set_focus_reveal_inset` and
   `Window::reveal_focused`, called from `Interactivity::prepaint`
   (`src/elements/div.rs`) for a focused element: once per focus change
   (`focus_generation`), the element taking keyboard focus requests an
   autoscroll of its bounds grown by the inset, so the `List` it is in
   scrolls it into view (AppKit's `scrollRectToVisible:` for the key view).
   Only when the last input was the keyboard: a click's focus never
   scrolls, or the control moved from under the pointer between press and
   release and the click was lost. Off unless a window sets an inset.

   Without it, Tab and Shift-Tab into an earlier answer's buttons left the
   focused control and its ring off screen: the app could only scroll the
   whole row into view, not the control.

   In `src/elements/list.rs`, `ListState::prepaint_items` and `List::prepaint`:
   an autoscroll the list accepts pauses tail-following
   (`FollowMode::Tail`), which resumes once the list is back at the bottom;
   before, the retry put the anchor back at the end and the focused control
   stayed off screen while an answer streamed. A focused item outside the
   visible range, which the list draws after the visible items at a stand-in
   position, is revealed from the top when its index is above the viewport,
   so Shift-Tab into the row above scrolls by that row, not a whole page.
   `conduit-components`' `focus_reveal` tests cover both.

   A list goes to one place in a frame. A focused element whose request came
   after another was taken asks once more in the next frame
   (`Window::reveal_focused_again`); it asks once per focus change, so its
   control stayed out of view. The chat's transcript moves its list for what
   comes above the words read (its `asked_place` tests).

4. `src/elements/div.rs`, `InteractiveElement::aria_live` and
   `Interactivity::write_a11y_info`: an element can be a live region
   (AccessKit's `Node::set_live`); `src/gpui.rs` re-exports `Live`.

   GPUI had no way to mark a node live, and AccessKit's Windows (UIA
   LiveRegionChanged) and Unix (AT-SPI announcement) adapters speak only
   live nodes. The desktop app's announcements off the Mac
   (`conduit-components`' `announce`) are a live node per announcement.

5. `src/window.rs`, `Window::bounds_changed` and the accessibility
   activation task in `Window::new`: call
   `PlatformWindow::a11y_update_window_bounds` as the window moves or
   resizes, and as a screen reader activates the tree.

   gpui-pre-linux implements it (X11 hands AccessKit's AT-SPI adapter the
   window's outer and inner bounds; Wayland exposes no position), but
   nothing in gpui-pre called it, so the adapter kept its default bounds
   and every AT-SPI extent was window-relative: Orca's pointer review and
   GNOME Zoom's focus tracking looked in the wrong place. The other
   platforms' implementation is the default no-op.

6. `src/elements/list.rs`, `ListState::prepaint_items`: an autoscroll
   (a revealed match, a keyboard-focused control) counts a target in the
   list's top padding as out of view and scrolls it to the padding's
   edge, as it already did for one above the list.

   The desktop chat's header (and its Find bar) float over the
   transcript, whose top padding is their height: without it, a Find
   match or a Tab stop under them counted as on screen and stayed hidden.

7. `src/elements/list.rs`, `ListState::prepaint_items`: an autoscroll
   counts a target in the list's bottom padding as out of view and scrolls
   it up to the padding's edge (the scroll it computes already left the
   padding out).

   The desktop chat's composer floats over the transcript, whose bottom
   padding is its height: without it, a Tab stop or a Find match under the
   composer counted as on screen and stayed hidden. Patch 6 does the same
   for the top padding.

8. `src/window.rs`, `Window::transact`, and `src/window/a11y.rs`,
   `A11yNodeBuilder::checkpoint` / `rewind`: a prepaint that is discarded
   and run again (a list's autoscroll retry, the only caller) also
   discards what it gave the accessibility tree: the nodes it pushed, the
   parent's child entries, and the focus and active descendant it claimed.
   Action listeners come in paint, and the focusable and bounds maps are
   keyed, so nothing else doubles.

   With an accessibility client active (VoiceOver), the retry pushed every
   row's node a second time and claimed focus twice: a debug build panicked
   ("Duplicate a11y node id", then "set_focus called more than once"); a
   release build dropped the retry's nodes, so the tree kept the first
   pass's rows at their pre-scroll bounds, and logged a warning for the
   focus. Patch 7 made the retry happen whenever Tab reached a control
   under the chat's floating composer; patch 6 reaches it at the top.

9. `src/window.rs`, `Window::simulate_a11y_activation` (test-support only):
   turns a window's accessibility on, as a client's activation does, so a
   test can draw with the tree built (the test platform has no adapter).
   `crates/components/tests/focus_reveal_bottom.rs` uses it for patch 8.

10. `src/elements/div.rs`, the tooltip's mouse handlers: a press on the
    element while it is hovered puts its tooltip in a new
    `ActiveTooltip::Suppressed` state, which the next mouse moves leave
    alone until the pointer is off the element; then it is cleared and
    the tooltip can show again on the next hover.

    Upstream, a press only clears the tooltip, and the next move over the
    still-hovered element schedules it again. Off the Mac and Windows a
    control's menu is drawn in the window, under the pointer, so the
    control's tooltip came back on top of the menu it had just opened
    (Linux, lab check of 0.2.3 and R7a). AppKit's tooltips wait for the
    pointer to leave and return, as this does. Covered by
    `conduit-components`' `a_pressed_controls_tooltip_waits_for_the_pointer_to_leave`.

11. `src/elements/div.rs`, the tooltip's mouse handlers: when the pointer
    leaves an element whose tooltip is showing, the time is kept (a
    thread-local, `TOOLTIP_LEFT_AT`). An element whose hover would start a
    tooltip's delay within `TOOLTIP_NEIGHBOUR_GRACE` (300 ms) of that
    shows its tooltip at once instead.

    Upstream, every tooltip waits its full delay, so moving along a row of
    toolbar buttons waits again at each one. AppKit, and the app's motion
    spec, wait only for the first. Covered by `conduit-components`'
    `a_neighbouring_tooltip_shows_at_once`.

12. `src/elements/div.rs`, `InteractiveElement::a11y_read_first`, with
    `Element::a11y_read_first` (`src/element.rs`, forwarded by `Div` and
    `Stateful`): an element can ask for its accessibility nodes to be read
    before those of its earlier siblings. In `Drawable::prepaint`
    (`src/element.rs`), `A11yNodeBuilder::begin_lead` / `end_lead`
    (`src/window/a11y.rs`) move the children it added to the nearest node
    above it to the front of that node's children, after any earlier
    leading element's. Only the accessibility tree changes: paint,
    hit-testing and Tab order are as drawn. Patch 8's checkpoint now keeps
    the parent's children whole, not a count, so a retry inside a leading
    element rewinds them correctly.

    The tree is built in prepaint order, which is paint order. The desktop
    chat's header is drawn after the transcript so that it floats over it,
    so VoiceOver read the header's toolbar last, after every message and
    the composer. Covered by the app's
    `the_headers_toolbar_is_read_before_the_messages`.

13. `src/elements/div.rs`, `StatefulInteractiveElement::aria_modal` and
    `Interactivity::write_a11y_info`: an element can be a modal dialog
    (AccessKit's `Node::set_modal`, which the macOS adapter reports as
    `AXModal`). `src/window/a11y/debug.rs`, `node_to_json`, adds
    `modal: true` to the node's `aria` in `Window::debug_a11y_tree_json`.

    GPUI had no way to mark a node modal, so with the command palette or
    the model picker open (drawn in the window, over the chat), VoiceOver's
    cursor could leave the dialog for the transcript behind it while the
    keyboard stayed inside. The app marks its dialogs modal only while
    they are open; each is out of the tree once it closes. Covered by the
    app's `the_palette_is_modal_only_while_open` and
    `the_model_picker_is_modal_only_while_open`.

14. `src/window.rs`, a modifier tapped on its own (`pending_modifier`):
    a change of the window's active state, a modifier that went down while
    the window was not active, a mouse press or release, a drag, the wheel
    and a touch each mean it was not a tap, as a key already did.

    Windows keeps Alt+Tab's Tab to itself, so the window hears of Alt
    alone, and `WM_ACTIVATE` reports a held Alt as newly down before the
    window is active. Switching windows therefore read as a tap of Alt and
    opened the desktop app's main menu. Covered by `conduit-components`'
    `switching_windows_with_alt_tab_leaves_the_menu_shut` and
    `alt_with_the_mouse_leaves_the_menu_shut`.

    `Window::alts_dropped_in_switches` counts the lone Alts dropped because
    of a switch. The app's own activations inject an Alt and wait for it
    (`chrome/activation.rs`), and must learn that it was dropped. Covered by
    `an_injected_alt_dropped_in_the_switch_is_no_longer_owed`.

15. `src/app.rs`, `App::clipboard_writes`: how many times the app has
    written the clipboard, counted in `App::write_to_clipboard`.

    A copy that waits for its words must not write over one made since, and
    ⌘C on selected text and in a text field, and a code block's button, are
    written by views that know nothing of it. Covered by the app's
    `a_waiting_copy_gives_way_to_what_came_after_it`.

16. `src/elements/text.rs`, `watch_text` and `TextPlace`: runs a prepaint and
    tells each text it placed: what it says, a hash of that, and its bounds. In
    `src/window.rs`, `Window::transact` drops those of a discarded prepaint.

    The desktop chat holds the first words on its page while a message gets
    something above them. It finds them again by what they say, and nothing
    else tells where a paragraph inside a text view stands. Outside
    `watch_text` it costs one look at a thread-local for each text. Covered by
    the app's `what_one_reads_stays_whatever_comes_above_it`.

17. `src/elements/list.rs`, `ListState::prepaint_items`: the items are laid out
    under a content mask of the list's bounds, as they are placed.

    A long answer in the desktop chat keeps the height of its pieces that are
    far from the page, and has to know in layout whether the page still is as
    wide as when they were measured. The mask there was the window's, which a
    side pane beside the list doesn't change, so they kept a wrong height for
    one frame. Covered by the app's
    `what_one_reads_stays_as_the_page_gets_narrower`.

18. `src/window.rs`, `Window::set_undrawn_focus_home`: while the focused
    element isn't drawn, or nothing has focus, keys and actions start at the
    element with this handle. Off unless a window sets one.

    Upstream, they start at the window's first element alone, which lies
    outside the view's own root, so none of its handlers is asked. In the
    desktop chat, a question open for editing keeps the keyboard when it is
    scrolled off the page; Esc then didn't stop the answer, and the Chat menu
    was greyed. Covered by the app's
    `a_field_scrolled_off_the_page_leaves_the_commands`.

19. `src/app.rs`, `App::key_window`: the window that has the keyboard.
    `App::is_action_available`, which the menu bar asks, and
    `App::dispatch_action`, which its picks go through, ask that window.
    Both are called from outside a window's update: a window that is being
    updated, as in an action's handler, can't be asked and isn't found, so
    the method stays inside the crate. The test platform's `active_window`
    (`src/platform/test`) leaves panels out, as the Mac does.

    Upstream, both ask `active_window`, on the Mac the application's main
    window. A panel or a sheet never is one: with Quick Ask in front its
    commands were greyed, and with a sheet down the menu offered, and sent
    its picks to, the window under it. Covered by the app's
    `the_menu_bar_offers_only_what_works_in_quick_ask`.

To update: copy the new release's `src/`, `build.rs`, `resources/`,
README and licence over this one, re-apply the changes above, and keep the
manifest edits. Drop a patch once upstream carries it.
