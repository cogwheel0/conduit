//! The main window's frame: sidebar, unified toolbar, chat column, and the
//! empty-chat greeting.

use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Div, ElementId, FontWeight, Role, SharedString, Stateful, Window, div,
    linear_color_stop, linear_gradient, px, relative,
};

use crate::assets::{IconName, icon};
use crate::chrome::{self, Chrome, ChromeStyle};
use crate::strings::ActiveStrings as _;
use crate::theme::{ActiveConduitTheme, ToolbarLayout, ui_font, with_alpha};
use crate::views::focus::{ControlExt as _, Ring};
use crate::views::kit::{IconButton, heading};
use crate::views::primitives::{GlassButton, GlassPair, PairItem, TitleBlock, hairline};
use crate::window::{TOOLBAR_HEIGHT, leading_room, trailing_room};

/// Width of the chat column's text.
pub const CHAT_COLUMN: f32 = 720.;

/// The sidebar's place in Tab order: first. The content's own header can
/// then float over the content (drawn after it, for its clicks and paint)
/// and still come before it in Tab order, in a group after this one.
pub const SIDEBAR_TAB_GROUP: isize = -2;

/// The window frame: an optional sidebar beside a content column. Overlays
/// (palette, menus, toasts) are drawn above both.
#[derive(IntoElement)]
pub struct MainWindowFrame {
    sidebar: Option<AnyElement>,
    /// How much of the sidebar shows (0…1) while it slides in or out.
    sidebar_reveal: f32,
    sidebar_width: Option<f32>,
    content: AnyElement,
    overlays: Vec<AnyElement>,
}

impl MainWindowFrame {
    pub fn new(content: impl IntoElement) -> Self {
        Self {
            sidebar: None,
            sidebar_reveal: 1.,
            sidebar_width: None,
            content: content.into_any_element(),
            overlays: vec![],
        }
    }
    pub fn sidebar(mut self, sidebar: impl IntoElement) -> Self {
        self.sidebar = Some(sidebar.into_any_element());
        self
    }
    /// Draws `reveal` (0…1) of the sidebar's width: it slides out to the
    /// leading edge, and the content beside it reflows into the room.
    pub fn sidebar_reveal(mut self, reveal: f32) -> Self {
        self.sidebar_reveal = reveal.clamp(0., 1.);
        self
    }
    /// The sidebar's width (none: the theme's): the width its edge kept.
    pub fn sidebar_width(mut self, width: f32) -> Self {
        self.sidebar_width = Some(width);
        self
    }
    pub fn overlay(mut self, overlay: impl IntoElement) -> Self {
        self.overlays.push(overlay.into_any_element());
        self
    }
}

impl RenderOnce for MainWindowFrame {
    fn render(self, _: &mut Window, cx: &mut App) -> impl IntoElement {
        let chrome = chrome::active(cx).cloned();
        let corners = chrome.as_ref().map(Chrome::corners).unwrap_or_default();
        let t = cx.conduit();
        let st = cx.strings().clone();
        let r = t.roles;
        let has_sidebar = self.sidebar.is_some();
        let width = self.sidebar_width.unwrap_or(t.metrics.sidebar_width);
        let shown = width * self.sidebar_reveal;
        let sidebar = self.sidebar.map(|sidebar| {
            if self.sidebar_reveal >= 1. {
                return sidebar;
            }
            // A clip as wide as what shows, the sidebar sliding in it and
            // fading as it goes, so its toolbar buttons are gone before
            // they pass under the traffic lights.
            let fade = ((self.sidebar_reveal - 0.25) / 0.75).clamp(0., 1.);
            div()
                .id("sidebar-slide")
                .flex_none()
                .h_full()
                .w(px(shown))
                .overflow_hidden()
                .relative()
                .child(
                    div()
                        .absolute()
                        .top_0()
                        .bottom_0()
                        .left(px(shown - width))
                        .w(px(width))
                        .opacity(fade)
                        .child(sidebar),
                )
                .into_any_element()
        });
        div()
            .relative()
            .size_full()
            .flex()
            .flex_row()
            .font_family(ui_font())
            .text_size(px(t.metrics.body))
            .text_color(r.text)
            .children(sidebar.map(|sidebar| {
                div()
                    .flex_none()
                    .h_full()
                    .tab_group()
                    .tab_index(SIDEBAR_TAB_GROUP)
                    .child(sidebar)
            }))
            .child(
                div()
                    .id("content")
                    .role(Role::Main)
                    .aria_label(st.conversation.clone())
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .flex()
                    .flex_col()
                    .bg(r.content)
                    .rounded_tr(px(corners.top_right))
                    .rounded_br(px(corners.bottom_right))
                    .when(!has_sidebar, |d| {
                        d.rounded_tl(px(corners.top_left))
                            .rounded_bl(px(corners.bottom_left))
                    })
                    .when(has_sidebar, |d| d.border_l_1().border_color(r.divider))
                    .child(self.content),
            )
            .children(chrome.map(|c| chrome::corner_controls(&c, has_sidebar)))
            .children(self.overlays)
    }
}

/// The model picker's trigger.
#[derive(IntoElement)]
pub struct ModelPickerButton {
    model: SharedString,
    /// The smaller chip used in the composer footer.
    compact: bool,
    open: bool,
    label: Option<SharedString>,
    on_click: Option<crate::views::kit::ClickHandler>,
}

impl ModelPickerButton {
    pub fn new(model: impl Into<SharedString>) -> Self {
        Self {
            model: model.into(),
            compact: false,
            open: false,
            label: None,
            on_click: None,
        }
    }
    /// What VoiceOver reads (default "Model: <name>").
    pub fn label(mut self, label: impl Into<SharedString>) -> Self {
        self.label = Some(label.into());
        self
    }
    pub fn on_click(mut self, handler: crate::views::kit::ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
    pub fn compact(mut self) -> Self {
        self.compact = true;
        self
    }
    pub fn open(mut self, open: bool) -> Self {
        self.open = open;
        self
    }
}

impl RenderOnce for ModelPickerButton {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let shortcut = crate::views::focus::hints(cx).model_picker;
        div()
            .id(if self.compact {
                "model-picker-composer"
            } else {
                "model-picker"
            })
            .role(Role::Button)
            .aria_label(
                self.label
                    .clone()
                    .unwrap_or_else(|| format!("Model: {}", self.model).into()),
            )
            .aria_expanded(self.open)
            .h(px(if self.compact { 26. } else { 30. }))
            .px(px(8.))
            .flex()
            .flex_none()
            .items_center()
            .gap(px(5.))
            .rounded(t.control_radius())
            .when(self.open, |d| d.bg(r.selected))
            .hover(|s| s.bg(r.hover))
            .active(|s| s.bg(crate::views::focus::pressed_fill(r.hover, &t)))
            .cursor_pointer()
            .when_some(shortcut.clone(), |d, k| d.aria_keyshortcuts(k))
            .when(self.compact, |d| {
                d.child(icon(IconName::Sparkles, 13., r.text_subtle))
            })
            .child(
                div()
                    .text_size(px(if self.compact {
                        m.small
                    } else {
                        m.control + 1.
                    }))
                    .font_weight(if self.compact {
                        FontWeight::MEDIUM
                    } else {
                        FontWeight::SEMIBOLD
                    })
                    .text_color(if self.compact { r.text_subtle } else { r.text })
                    .child(self.model),
            )
            .child(icon(
                IconName::ChevronDown,
                if self.compact { 12. } else { 13. },
                r.text_subtle,
            ))
            .on_click(crate::views::kit::on_click_or_noop(self.on_click))
            .keyboard_control(Ring::Outset(f32::from(t.control_radius())), window, cx)
    }
}

/// A glass capsule that groups a page's own header controls (SPEC "Glass
/// Pair" generalised: the glass recipe, fully round, padding 2 around
/// round buttons). Opaque off the Mac and under Reduce Transparency, as
/// [`ConduitTheme::glass`] is.
///
/// [`ConduitTheme::glass`]: crate::ConduitTheme::glass
pub fn toolbar_capsule(t: &crate::ConduitTheme) -> Div {
    let g = t.glass();
    hairline(
        div()
            .flex()
            .items_center()
            .rounded_full()
            .bg(g.fill)
            .shadow(g.shadow),
        g.border,
    )
}

/// The main window's header metrics (SPEC.md "Header (no band)").
pub mod header {
    use crate::theme::{Density, Metrics};
    use crate::window::TOOLBAR_HEIGHT;

    /// The toggle's and the pair's distance from the pane's edges.
    pub const EDGE: f32 = 14.;
    /// The glass buttons' top.
    pub const GLASS_TOP: f32 = 12.;
    /// Between the toggle and the title block, and the least drag room
    /// between the title block and the trailing controls.
    pub const TITLE_GAP: f32 = 8.;
    /// Between trailing glass controls.
    pub const TRAILING_GAP: f32 = 8.;
    /// Below the title block, where the model picker hangs (SPEC "Model
    /// Picker": 7 below it).
    pub const PICKER_GAP: f32 = 7.;

    /// The header row's height for glass buttons `glass` tall: the
    /// window-drag strip the controls sit in. As tall as the sidebar's top
    /// row (52), so the traffic lights centre in both.
    pub fn height(glass: f32) -> f32 {
        (GLASS_TOP + glass + 8.).max(TOOLBAR_HEIGHT)
    }

    /// The header row's height at the theme's density.
    pub fn height_for(m: &Metrics) -> f32 {
        height(m.glass_button)
    }

    /// The title block's top: 10 (Comfortable 11).
    pub fn title_top(density: Density) -> f32 {
        match density {
            Density::Comfortable => 11.,
            _ => 10.,
        }
    }

    /// The scroll-edge fade under the header: its height (SPEC: 64,
    /// Comfortable 80) and the fraction of it that stays the solid page
    /// colour. Solid down past the title block and the glass buttons, so
    /// nothing scrolled under the header reads behind its controls, then
    /// clear by the fade's end. (SPEC's 40% / 55% stopped at 26 / 44, half
    /// way down the title block.)
    pub fn fade(m: &Metrics, density: Density) -> (f32, f32) {
        let height = match density {
            Density::Comfortable => 80.,
            _ => 64.,
        };
        let controls = (title_top(density) + title_height(m)).max(GLASS_TOP + m.glass_button);
        (height, (controls.ceil() + 1.) / height)
    }

    /// The title block's height: its padding and two lines at 1.25.
    pub fn title_height(m: &Metrics) -> f32 {
        6. + (m.title + m.model_line) * 1.25
    }

    /// Where the model picker hangs from a title block whose header leads
    /// at `inset`: its leading edge and its top.
    pub fn picker_origin(inset: f32, m: &Metrics, density: Density) -> (f32, f32) {
        (
            inset + m.glass_button + TITLE_GAP,
            title_top(density) + title_height(m) + PICKER_GAP,
        )
    }

    /// The leading inset with `covered` points of the traffic lights' room
    /// (`room`) covered by the sliding sidebar; none covered while it is
    /// hidden whole, all of it once it shows.
    pub fn leading_inset(room: f32, covered: f32) -> f32 {
        (room + TITLE_GAP - covered).max(EDGE)
    }
}

/// The main window's header (SPEC "Header (no band)"): a glass sidebar
/// toggle at the leading edge, the title block 8 after it, and the
/// trailing glass controls 14 from the trailing edge, in a row the window
/// is dragged by between them (each OS's way: [`chrome::header_drag`]).
///
/// [`MainHeader::floating`] draws it over the content under it (the chat's
/// transcript), over the scroll-edge fade; the fade is paint only, so
/// clicks below the row reach the content. In the flow (a page's header)
/// it takes its row's height.
#[derive(IntoElement)]
pub struct MainHeader {
    id: &'static str,
    label: SharedString,
    floating: bool,
    /// The sidebar's room covered (none: the sidebar shows whole).
    covered: Option<f32>,
    inset: Option<f32>,
    leading: Option<AnyElement>,
    leading_opacity: f32,
    title: Option<AnyElement>,
    trailing: Vec<AnyElement>,
}

impl MainHeader {
    pub fn new(id: &'static str, label: impl Into<SharedString>) -> Self {
        Self {
            id,
            label: label.into(),
            floating: false,
            covered: None,
            inset: None,
            leading: None,
            leading_opacity: 1.,
            title: None,
            trailing: vec![],
        }
    }
    /// Over the content under it, with the scroll-edge fade.
    pub fn floating(mut self, floating: bool) -> Self {
        self.floating = floating;
        self
    }
    /// The sidebar is not whole: `covered` points of the window controls'
    /// room are under it (0 while it is hidden), and the header leads
    /// after the rest.
    pub fn sidebar_cover(mut self, covered: f32) -> Self {
        self.covered = Some(covered);
        self
    }
    /// A leading inset of its own (the gallery's fixed shots).
    pub fn inset(mut self, inset: f32) -> Self {
        self.inset = Some(inset);
        self
    }
    /// The sidebar toggle.
    pub fn leading(mut self, control: impl IntoElement) -> Self {
        self.leading = Some(control.into_any_element());
        self
    }
    pub fn leading_opacity(mut self, opacity: f32) -> Self {
        self.leading_opacity = opacity.clamp(0., 1.);
        self
    }
    /// The title block (or a page's own title control).
    pub fn title(mut self, title: impl IntoElement) -> Self {
        self.title = Some(title.into_any_element());
        self
    }
    /// A trailing control, after those added before it.
    pub fn trailing(mut self, control: impl IntoElement) -> Self {
        self.trailing.push(control.into_any_element());
        self
    }
}

impl RenderOnce for MainHeader {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let m = t.metrics;
        let density = t.prefs.density;
        let style = chrome::style(cx);
        // The row takes presses as the title bar's (the Mac's drag and
        // double-click, Windows' caption, GNOME's drag), so each control in
        // it blocks that on every platform: a press on a control is the
        // control's alone.
        let inset = self.inset.unwrap_or_else(|| match self.covered {
            Some(covered) => header::leading_inset(leading_room(cx), covered),
            None => header::EDGE,
        });
        let end = header::EDGE + trailing_room(self.covered.is_none(), cx);
        let height = header::height_for(&m);
        let has_leading = self.leading.is_some();
        let row = chrome::header_drag(self.id, style, window, cx)
            .role(Role::Toolbar)
            .aria_label(self.label)
            // Over the transcript, the row is the window's: a press between
            // its controls drags the window and never also starts a
            // selection in the text under it.
            .when(self.floating && style != Some(ChromeStyle::Windows), |d| {
                d.occlude()
            })
            .relative()
            .h(px(height))
            .flex_none()
            .flex()
            .items_start()
            .pl(px(inset))
            .pr(px(end))
            .when_some(self.leading, |d, leading| {
                d.child(
                    div()
                        .debug_selector(|| "header-leading".into())
                        .mt(px(header::GLASS_TOP))
                        .flex_none()
                        .opacity(self.leading_opacity)
                        .occlude()
                        .child(leading),
                )
            })
            .when_some(self.title, |d, title| {
                d.child(
                    div()
                        .debug_selector(|| "header-title".into())
                        .when(has_leading, |d| d.ml(px(header::TITLE_GAP)))
                        .mt(px(header::title_top(density)))
                        // A one-line title centres where two lines sit.
                        .h(px(header::title_height(&m)))
                        .min_w_0()
                        .flex_shrink(1.)
                        .flex()
                        .items_center()
                        .occlude()
                        .child(title),
                )
            })
            // The window-drag room between the title and the trailing
            // controls.
            .child(div().flex_1().min_w(px(header::TITLE_GAP)))
            .when(!self.trailing.is_empty(), |d| {
                d.child(
                    div()
                        .debug_selector(|| "header-trailing".into())
                        .mt(px(header::GLASS_TOP))
                        .flex_none()
                        .flex()
                        .items_center()
                        .gap(px(header::TRAILING_GAP))
                        .children(
                            self.trailing
                                .into_iter()
                                .map(|el| div().flex_none().occlude().child(el)),
                        ),
                )
            });
        if !self.floating {
            return row.into_any_element();
        }
        let page = t.roles.content;
        let (fade, solid) = header::fade(&m, density);
        div()
            .absolute()
            .top_0()
            .left_0()
            .right_0()
            .h(px(fade))
            // Paint only (no listeners): the content under the fade keeps
            // its clicks and its text selection.
            .child(
                div()
                    .absolute()
                    .top_0()
                    .left_0()
                    .right_0()
                    .h(px(fade))
                    .bg(linear_gradient(
                        180.,
                        linear_color_stop(page, solid),
                        linear_color_stop(with_alpha(page, 0.), 1.),
                    )),
            )
            .child(row)
            .into_any_element()
    }
}

/// The content column's toolbar, per [`ToolbarLayout`].
#[derive(IntoElement)]
pub struct ChatToolbar {
    title: SharedString,
    model: SharedString,
    /// Draw a hairline under the toolbar (content scrolled beneath it).
    scrolled: bool,
    temporary: bool,
    /// Leave room for the traffic lights (no sidebar).
    inset_for_traffic_lights: bool,
    picker_open: bool,
    /// Without the trailing buttons (the app draws its own).
    bare: bool,
    /// A control before the title (the app's Show sidebar button when the
    /// sidebar is hidden).
    leading: Option<AnyElement>,
    /// While the sidebar slides: the leading padding (the traffic lights'
    /// room left uncovered) and how far the leading control has faded in.
    leading_reveal: Option<(f32, f32)>,
    /// A short status beside the trailing edge ("Read-only" for a chat
    /// shared with the user).
    note: Option<SharedString>,
    /// The centred capsule ([`ToolbarLayout::Pill`]).
    pill: Option<AnyElement>,
    /// Controls at the trailing edge, grouped in one capsule.
    trailing: Vec<AnyElement>,
}

impl ChatToolbar {
    pub fn new(title: impl Into<SharedString>, model: impl Into<SharedString>) -> Self {
        Self {
            title: title.into(),
            model: model.into(),
            scrolled: false,
            temporary: false,
            inset_for_traffic_lights: false,
            picker_open: false,
            bare: false,
            leading: None,
            leading_reveal: None,
            note: None,
            pill: None,
            trailing: vec![],
        }
    }
    /// The centred title capsule ([`TitlePill`]).
    pub fn pill(mut self, pill: impl IntoElement) -> Self {
        self.pill = Some(pill.into_any_element());
        self
    }
    /// A control at the trailing edge; they share one capsule.
    pub fn trailing(mut self, control: impl IntoElement) -> Self {
        self.trailing.push(control.into_any_element());
        self
    }
    /// A short status pill at the trailing edge, read out as a status.
    pub fn note(mut self, label: impl Into<SharedString>) -> Self {
        self.note = Some(label.into());
        self
    }
    /// A control before the title, after the traffic lights' inset.
    pub fn leading(mut self, control: impl IntoElement) -> Self {
        self.leading = Some(control.into_any_element());
        self
    }
    /// Leaves out the temporary/share/more buttons.
    pub fn bare(mut self) -> Self {
        self.bare = true;
        self
    }
    pub fn scrolled(mut self, scrolled: bool) -> Self {
        self.scrolled = scrolled;
        self
    }
    pub fn temporary(mut self, temporary: bool) -> Self {
        self.temporary = temporary;
        self
    }
    pub fn inset_for_traffic_lights(mut self) -> Self {
        self.inset_for_traffic_lights = true;
        self
    }
    /// While the sidebar slides over the traffic lights: `inset` points of
    /// leading padding and the leading control at `opacity`.
    pub fn leading_reveal(mut self, inset: f32, opacity: f32) -> Self {
        self.leading_reveal = Some((inset, opacity.clamp(0., 1.)));
        self
    }
    pub fn picker_open(mut self, open: bool) -> Self {
        self.picker_open = open;
        self
    }
}

impl RenderOnce for ChatToolbar {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let st = cx.strings().clone();
        let r = t.roles;
        let m = t.metrics;
        let has_title = !self.title.is_empty();
        let style = chrome::style(cx);
        // Off the Mac the toolbar takes presses as the title bar's (Windows'
        // caption; GNOME's drag and double-click), so each control in it
        // blocks that. GNOME draws its header bar flat.
        let blocks = style.is_some();
        let gnome = style == Some(ChromeStyle::Gnome);
        let sidebar_hidden = self.inset_for_traffic_lights || self.leading_reveal.is_some();
        let lead_room = leading_room(cx);
        let trailing_pad = trailing_room(!sidebar_hidden, cx);
        if t.prefs.toolbar == ToolbarLayout::Pill {
            // The redesign's header: the title block beside the toggle, the
            // glass pair at the trailing edge, over the content.
            let shown_title = if has_title {
                self.title.clone()
            } else {
                st.new_chat.clone()
            };
            let model_line: SharedString = match &self.note {
                Some(note) => format!("{note} \u{b7} {}", self.model).into(),
                None => self.model.clone(),
            };
            let mut header = MainHeader::new("chat-toolbar", st.chat_toolbar.clone())
                .floating(true)
                .leading(self.leading.unwrap_or_else(|| {
                    GlassButton::new(
                        "show-sidebar",
                        IconName::PanelLeft,
                        if sidebar_hidden {
                            st.show_sidebar.clone()
                        } else {
                            st.hide_sidebar.clone()
                        },
                    )
                    .into_any_element()
                }))
                .title(
                    TitleBlock::new("model-picker", shown_title, model_line)
                        .read_only(self.note.is_some())
                        .open(self.picker_open),
                );
            header = match self.leading_reveal {
                // The sidebar is sliding or hidden: the trailing end keeps the
                // room the window's controls and ☰ take then.
                Some((inset, opacity)) => header
                    .sidebar_cover(0.)
                    .inset(inset)
                    .leading_opacity(opacity),
                None if self.inset_for_traffic_lights => header.sidebar_cover(0.),
                None => header,
            };
            if !self.trailing.is_empty() {
                for control in self.trailing {
                    header = header.trailing(control);
                }
            } else if !self.bare {
                header = header.trailing(GlassPair::new(
                    "chat-pair",
                    PairItem::new("new-chat-toolbar", IconName::SquarePen, st.new_chat.clone()),
                    PairItem::new(
                        "chat-more",
                        if gnome {
                            IconName::EllipsisVertical
                        } else {
                            IconName::Ellipsis
                        },
                        st.more.clone(),
                    )
                    .opens_menu(),
                ));
            }
            return header.into_any_element();
        }
        let leading: AnyElement = match t.prefs.toolbar {
            ToolbarLayout::Pill => unreachable!("drawn above"),
            ToolbarLayout::Model => div()
                .flex()
                .items_center()
                .min_w_0()
                .gap(px(4.))
                .child(ModelPickerButton::new(self.model.clone()).open(self.picker_open))
                .when(has_title, |d| {
                    d.child(
                        div()
                            .min_w_0()
                            .truncate()
                            .text_size(px(m.control))
                            .text_color(r.text_subtle)
                            .child(self.title.clone()),
                    )
                })
                .into_any_element(),
            ToolbarLayout::Title => div()
                .min_w_0()
                .px(px(6.))
                .truncate()
                .text_size(px(m.control + 1.))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(if has_title { r.text } else { r.text_subtle })
                .child(if has_title {
                    self.title.clone()
                } else {
                    st.new_chat.clone()
                })
                .into_any_element(),
        };
        chrome::header_drag("chat-toolbar", style, window, cx)
            .role(Role::Toolbar)
            .aria_label(st.chat_toolbar.clone())
            .h(px(TOOLBAR_HEIGHT))
            .flex_none()
            .flex()
            .items_center()
            .gap(px(8.))
            .pl(px(match self.leading_reveal {
                Some((inset, _)) if style.is_some() => inset,
                _ if self.inset_for_traffic_lights => lead_room + 8.,
                _ => 10.,
            }))
            .pr(px(12. + trailing_pad))
            .when(self.scrolled, |d| d.border_b_1().border_color(r.divider))
            .map(|d| {
                if blocks {
                    d.children(self.leading.map(|l| div().flex_none().occlude().child(l)))
                        .child(div().min_w_0().occlude().child(leading))
                } else {
                    d.children(self.leading).child(leading)
                }
            })
            .child(div().flex_1())
            .when_some(self.note, |d, note| {
                d.child(
                    div()
                        .id("chat-note")
                        .role(Role::Status)
                        .aria_label(note.clone())
                        .h(px(24.))
                        .px(px(8.))
                        .flex()
                        .items_center()
                        .gap(px(5.))
                        .rounded_full()
                        .bg(r.selected)
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(icon(IconName::Users, 13., r.text_subtle))
                        .child(note),
                )
            })
            .when(self.bare && self.temporary, |d| {
                d.child(
                    div()
                        .id("temporary-badge")
                        .role(Role::Status)
                        .aria_label(st.temporary_chat.clone())
                        .h(px(24.))
                        .px(px(8.))
                        .flex()
                        .items_center()
                        .gap(px(5.))
                        .rounded_full()
                        .bg(r.selected)
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(icon(IconName::ClockFading, 13., r.text_subtle))
                        .child(st.temporary_chat.clone()),
                )
            })
            .when(!self.bare, |d| {
                let button = |b: IconButton| div().when(blocks, |d| d.occlude()).child(b);
                d.child(button(
                    IconButton::new(
                        "temporary-chat",
                        IconName::ClockFading,
                        st.temporary_chat.clone(),
                    )
                    .active(self.temporary),
                ))
                .child(button(IconButton::new(
                    "share-chat",
                    IconName::Share,
                    st.share_chat.clone(),
                )))
                .child(button(IconButton::new(
                    "chat-more",
                    IconName::Ellipsis,
                    st.more.clone(),
                )))
            })
            .into_any_element()
    }
}

/// A transcript column: messages in a centred column that start at the top
/// while they fit and keep the newest at the bottom once they do not (as the
/// app's transcript), the composer docked below with a fade, and an optional
/// card docked above the composer (approvals).
#[derive(IntoElement)]
pub struct ChatColumn {
    messages: Vec<AnyElement>,
    composer: AnyElement,
    docked: Option<AnyElement>,
}

impl ChatColumn {
    pub fn new(messages: Vec<AnyElement>, composer: impl IntoElement) -> Self {
        Self {
            messages,
            composer: composer.into_any_element(),
            docked: None,
        }
    }
    pub fn docked(mut self, card: impl IntoElement) -> Self {
        self.docked = Some(card.into_any_element());
        self
    }
}

impl RenderOnce for ChatColumn {
    fn render(self, _: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit();
        let st = cx.strings().clone();
        let r = t.roles;
        let content = r.content;
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .child(
                div()
                    .id("transcript")
                    .role(Role::Log)
                    .aria_label(st.messages.clone())
                    .relative()
                    .flex_1()
                    .min_h_0()
                    .overflow_hidden()
                    .flex()
                    .flex_col()
                    .justify_end()
                    .items_center()
                    .px(px(32.))
                    // At least as tall as the column: short, the messages
                    // sit at its top; taller, `justify_end` keeps its end
                    // in view and the top is clipped.
                    .child(
                        div()
                            .w_full()
                            .max_w(px(CHAT_COLUMN))
                            .min_h(relative(1.))
                            .flex_none()
                            .flex()
                            .flex_col()
                            .gap(px(24.))
                            // Clear of the header floating over it.
                            .pt(px(header::height_for(&t.metrics) - 4.))
                            .pb(px(16.))
                            .children(self.messages),
                    ),
            )
            .child(
                div()
                    .relative()
                    .flex_none()
                    .flex()
                    .flex_col()
                    .items_center()
                    .px(px(32.))
                    .pb(px(18.))
                    .child(
                        div()
                            .absolute()
                            .top(px(-24.))
                            .left_0()
                            .right_0()
                            .h(px(24.))
                            .bg(linear_gradient(
                                180.,
                                linear_color_stop(with_alpha(content, 0.), 0.),
                                linear_color_stop(content, 1.),
                            )),
                    )
                    .child(
                        div()
                            .w_full()
                            .max_w(px(CHAT_COLUMN + 40.))
                            .flex()
                            .flex_col()
                            .gap(px(8.))
                            .children(self.docked)
                            .child(self.composer),
                    ),
            )
    }
}

/// The empty chat as the phone draws it: the greeting in the middle of the
/// page and the composer at the bottom, where every chat has it. (The
/// phone offers no starter prompts; `suggestions` are not drawn.)
pub fn empty_chat(
    greeting: impl Into<SharedString>,
    composer: impl IntoElement,
    _suggestions: Vec<(IconName, SharedString)>,
    cx: &App,
) -> Div {
    let t = cx.conduit().clone();
    let r = t.roles;
    div()
        .flex_1()
        .min_h_0()
        .flex()
        .flex_col()
        .child(
            div()
                .flex_1()
                .min_h_0()
                .flex()
                .items_center()
                .justify_center()
                .px(px(32.))
                .child(heading(
                    "greeting",
                    greeting,
                    1,
                    28.,
                    FontWeight::BOLD,
                    r.text,
                )),
        )
        .child(
            div()
                .flex_none()
                .flex()
                .justify_center()
                .px(px(32.))
                .pb(px(16.))
                .child(div().w_full().max_w(px(CHAT_COLUMN + 40.)).child(composer)),
        )
}

#[allow(dead_code)]
fn suggestion_pill(
    i: usize,
    ic: IconName,
    label: SharedString,
    t: &crate::ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    div()
        .id(ElementId::NamedInteger("suggestion".into(), i as u64))
        .role(Role::Button)
        .aria_label(label.clone())
        .h(px(32.))
        .px(px(12.))
        .flex()
        .items_center()
        .gap(px(7.))
        .rounded_full()
        .border_1()
        .border_color(r.border)
        .bg(r.content)
        .cursor_pointer()
        .hover(|s| s.bg(r.hover))
        .text_size(px(t.metrics.control))
        .text_color(r.text_subtle)
        .child(icon(ic, 14., r.text_subtle))
        .child(label)
        .on_click(|_, _, _| {})
}

#[cfg(test)]
mod tests;
