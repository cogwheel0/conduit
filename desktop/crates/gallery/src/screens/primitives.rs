//! The redesign's primitives, one page per family, each control in its
//! states (rest, hover, pressed, focused, disabled), for side-by-side
//! comparison with the component sheet. Render each page in light and
//! dark (`--mode`), at either density (`--variant density=comfortable`);
//! `prim-glass-opaque` draws the glass page as Windows and Linux do.
//! Every word on these pages is invented.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::focus::{key_selection_ring, pressed_fill};
use conduit_components::views::kit::{Segment, Segmented, Switch, field_frame, radio_dot};
use conduit_components::views::primitives::{
    CardRow, Demo, DiscState, GlassButton, GlassPair, HeadingAction, PairItem, SectionHeading,
    SendDisc, Status, TREE_INDENT, TitleBlock, Trailing, TreePlace, check_box, group_card,
    hairline, key_caps, settings_heading, status_dot, status_line, tree_guides,
};
use conduit_components::views::settings::popup_button;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, Div, FontWeight, SharedString, Window, div, px};

/// One page of the primitives gallery.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Page {
    /// Round glass buttons, the glass pair, the glass recipe.
    Glass,
    /// The same, drawn as Windows and Linux draw glass (opaque).
    GlassOpaque,
    /// The send disc and the title block.
    DiscAndTitle,
    /// Grouped cards and their rows, headings, key-caps, status, the
    /// native-style controls in the accent.
    Settings,
    /// Collapsible headings, tree guides, the selection wash.
    Sidebar,
}

impl Page {
    pub fn name(self) -> &'static str {
        match self {
            Page::Glass => "prim-glass",
            Page::GlassOpaque => "prim-glass-opaque",
            Page::DiscAndTitle => "prim-disc-title",
            Page::Settings => "prim-settings",
            Page::Sidebar => "prim-sidebar",
        }
    }

    pub fn size(self) -> (f32, f32) {
        match self {
            Page::Glass | Page::GlassOpaque => (980., 660.),
            Page::DiscAndTitle => (1080., 540.),
            Page::Settings => (1000., 860.),
            Page::Sidebar => (1380., 900.),
        }
    }

    /// Drawn as the Mac draws it.
    pub fn mac(self) -> bool {
        self != Page::GlassOpaque
    }
}

const STATES: [(&str, Demo); 5] = [
    ("Rest", Demo::Live),
    ("Hover", Demo::Hover),
    ("Pressed", Demo::Pressed),
    ("Focused", Demo::Focused),
    ("Disabled", Demo::Disabled),
];

fn noop() -> conduit_components::views::kit::ClickHandler {
    Rc::new(|_, _, _| {})
}

pub struct PrimitivesScreen {
    page: Page,
}

impl PrimitivesScreen {
    pub fn new(page: Page) -> Self {
        Self { page }
    }
}

fn caption(text: &'static str, cx: &App) -> Div {
    let t = cx.conduit();
    div()
        .text_size(px(11.))
        .text_color(t.roles.text_subtle)
        .child(text)
}

fn section(title: &'static str, note: &'static str, body: impl IntoElement, cx: &App) -> Div {
    let t = cx.conduit();
    div()
        .flex()
        .flex_col()
        .gap(px(10.))
        .child(
            div()
                .flex()
                .items_baseline()
                .gap(px(10.))
                .child(
                    div()
                        .text_size(px(15.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(t.roles.text)
                        .child(title),
                )
                .child(caption(note, cx)),
        )
        .child(body)
}

/// A row of labelled cells, each `width` wide.
fn cells(width: f32, items: Vec<(&'static str, AnyElement)>, cx: &App) -> Div {
    div()
        .flex()
        .items_end()
        .gap(px(8.))
        .children(items.into_iter().map(|(label, el)| {
            div()
                .w(px(width))
                .flex()
                .flex_col()
                .gap(px(8.))
                .child(caption(label, cx))
                .child(div().h(px(48.)).flex().items_center().child(el))
        }))
}

fn page_frame(title: &'static str, body: Vec<AnyElement>, cx: &App) -> Div {
    let t = cx.conduit();
    div()
        .size_full()
        .bg(t.roles.content)
        .text_color(t.roles.text)
        .px(px(32.))
        .py(px(26.))
        .flex()
        .flex_col()
        .gap(px(24.))
        .child(
            div()
                .flex()
                .items_baseline()
                .gap(px(12.))
                .child(
                    div()
                        .text_size(px(22.))
                        .font_weight(FontWeight::BOLD)
                        .child(title),
                )
                .child(caption(
                    if t.mac {
                        "Mac"
                    } else {
                        "Windows and Linux (opaque glass)"
                    },
                    cx,
                )),
        )
        .children(body)
}

impl Render for PrimitivesScreen {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let _ = window;
        match self.page {
            Page::Glass | Page::GlassOpaque => glass_page(cx),
            Page::DiscAndTitle => disc_title_page(cx),
            Page::Settings => settings_page(cx),
            Page::Sidebar => sidebar_page(cx),
        }
    }
}

fn glass_page(cx: &App) -> Div {
    let t = cx.conduit().clone();
    let states = |prefix: &'static str, large: bool| {
        STATES
            .iter()
            .map(|(label, demo)| {
                let mut b = GlassButton::new(
                    SharedString::from(format!("{prefix}-{label}")),
                    IconName::PanelLeft,
                    "Show Sidebar",
                )
                .demo(*demo);
                if large {
                    b = b.large();
                }
                (*label, b.into_any_element())
            })
            .collect::<Vec<_>>()
    };
    let pairs = STATES
        .iter()
        .take(4)
        .map(|(label, demo)| {
            (
                *label,
                GlassPair::new(
                    SharedString::from(format!("pair-{label}")),
                    PairItem::new(
                        SharedString::from(format!("pair-{label}-new")),
                        IconName::SquarePen,
                        "New Chat",
                    ),
                    PairItem::new(
                        SharedString::from(format!("pair-{label}-more")),
                        IconName::Ellipsis,
                        "More",
                    ),
                )
                .demo(*demo)
                .into_any_element(),
            )
        })
        .collect::<Vec<_>>();
    let g = t.glass();
    // The recipe over scrolled text: the glass's tint, line and shadow.
    let recipe = div()
        .relative()
        .w(px(420.))
        .h(px(84.))
        .rounded(px(12.))
        .overflow_hidden()
        .children((0..4).map(|_| {
            div()
                .text_size(px(15.))
                .text_color(t.roles.text)
                .child("Answer text scrolls under the glass")
        }))
        .child(hairline(
            div()
                .absolute()
                .top(px(22.))
                .left(px(110.))
                .px(px(14.))
                .h(px(32.))
                .flex()
                .items_center()
                .rounded_full()
                .bg(g.fill)
                .shadow(g.shadow.clone())
                .text_size(px(12.))
                .text_color(t.roles.text)
                .child(if t.mac {
                    "glass: tint 78% (drawn opaque: no region blur)"
                } else {
                    "glass: card grey, opaque"
                }),
            g.border,
        ));
    page_frame(
        "Glass",
        vec![
            section(
                "Round glass button",
                "32 (Comfortable 36); press scales 0.97",
                cells(96., states("glass", false), cx),
                cx,
            )
            .into_any_element(),
            section(
                "Round glass button, large",
                "44, the phone's size",
                cells(96., states("glass-large", true), cx),
                cx,
            )
            .into_any_element(),
            section(
                "Round glass button, toggled",
                "in while what it opens is open (the sidebar's search)",
                cells(
                    96.,
                    vec![
                        (
                            "Off",
                            GlassButton::new("glass-search-off", IconName::Search, "Search chats")
                                .toggled(false)
                                .into_any_element(),
                        ),
                        (
                            "On",
                            GlassButton::new("glass-search-on", IconName::Search, "Search chats")
                                .toggled(true)
                                .into_any_element(),
                        ),
                    ],
                    cx,
                ),
                cx,
            )
            .into_any_element(),
            section(
                "Glass pair",
                "compose and More in one capsule; the state is on compose",
                cells(96., pairs, cx),
                cx,
            )
            .into_any_element(),
            section("The recipe", "over content", recipe, cx).into_any_element(),
        ],
        cx,
    )
}

fn disc_title_page(cx: &App) -> Div {
    let discs: Vec<(&'static str, AnyElement)> = vec![
        (
            "Empty",
            SendDisc::new("disc-empty", DiscState::Empty, "Send").into_any_element(),
        ),
        (
            "Ready",
            SendDisc::new("disc-ready", DiscState::Ready, "Send").into_any_element(),
        ),
        (
            "Ready, hover",
            SendDisc::new("disc-hover", DiscState::Ready, "Send")
                .demo(Demo::Hover)
                .into_any_element(),
        ),
        (
            "Ready, pressed",
            SendDisc::new("disc-pressed", DiscState::Ready, "Send")
                .demo(Demo::Pressed)
                .into_any_element(),
        ),
        (
            "Ready, focused",
            SendDisc::new("disc-focused", DiscState::Ready, "Send")
                .demo(Demo::Focused)
                .into_any_element(),
        ),
        (
            "Streaming: stop",
            SendDisc::new("disc-stop", DiscState::Streaming, "Stop").into_any_element(),
        ),
        (
            "Voice call",
            SendDisc::new("disc-voice", DiscState::Voice, "End Voice Call").into_any_element(),
        ),
    ];
    let title = |id: &'static str, t: &'static str, m: &'static str| TitleBlock::new(id, t, m);
    let titles: Vec<(&'static str, AnyElement)> = vec![
        (
            "Title block",
            title("tb-rest", "Tide tables for May", "Inkling 3").into_any_element(),
        ),
        (
            "New chat",
            title("tb-new", "New Chat", "Inkling 3").into_any_element(),
        ),
        (
            "Read-only",
            title("tb-ro", "Tide tables for May", "Read-only · Inkling 3")
                .read_only(true)
                .into_any_element(),
        ),
    ];
    let title_states: Vec<(&'static str, AnyElement)> = vec![
        (
            "Hover",
            title("tb-hover", "Tide tables for May", "Inkling 3")
                .demo(Demo::Hover)
                .into_any_element(),
        ),
        (
            "Pressed",
            title("tb-pressed", "Tide tables for May", "Inkling 3")
                .demo(Demo::Pressed)
                .into_any_element(),
        ),
        (
            "Picker open",
            title("tb-open", "Tide tables for May", "Inkling 3")
                .open(true)
                .into_any_element(),
        ),
        (
            "Focused",
            title("tb-focus", "Tide tables for May", "Inkling 3")
                .demo(Demo::Focused)
                .into_any_element(),
        ),
        (
            "Disabled",
            title("tb-dis", "Tide tables for May", "Inkling 3")
                .demo(Demo::Disabled)
                .into_any_element(),
        ),
    ];
    page_frame(
        "Send disc and title block",
        vec![
            section(
                "Send disc",
                "28 (Comfortable 30); empty is grey and takes no click",
                cells(120., discs, cx),
                cx,
            )
            .into_any_element(),
            section(
                "Title block",
                "title over model; opens the model picker, so it does not scale",
                div()
                    .flex()
                    .flex_col()
                    .gap(px(12.))
                    .child(cells(240., titles, cx))
                    .child(cells(
                        400.,
                        vec![(
                            "Long title, cut at 360",
                            title(
                                "tb-long",
                                "Tide tables for May, June and the first week of July along the north coast",
                                "Inkling 3",
                            )
                            .into_any_element(),
                        )],
                        cx,
                    ))
                    .child(cells(190., title_states, cx)),
                cx,
            )
            .into_any_element(),
        ],
        cx,
    )
}

fn settings_page(cx: &App) -> Div {
    let t = cx.conduit().clone();
    let grouped_bg = conduit_components::views::kit::grouped_tones(&t).0;
    let field = field_frame(false, 22., cx).w(px(220.)).child(
        div()
            .text_size(px(13.))
            .child("https://garden.example.test"),
    );
    let rows = vec![
        CardRow::new("row-chevron", "Row with a chevron")
            .icon(IconName::CircleUser)
            .trailing(Trailing::Chevron)
            .into_any_element(),
        CardRow::new("row-value", "Row with a value")
            .icon(IconName::Globe)
            .trailing(Trailing::Value("System".into()))
            .into_any_element(),
        CardRow::new("row-switch", "Row with a switch")
            .icon(IconName::Bell)
            .trailing(Trailing::Control(
                Switch::new("sw-on", "Row with a switch", true).into_any_element(),
            ))
            .into_any_element(),
        CardRow::new("row-switch-note", "Switch, with an explanation")
            .icon(IconName::Brain)
            .sublabel("Conduit remembers facts you tell it across chats.")
            .trailing(Trailing::Control(
                Switch::new("sw-off", "Switch, with an explanation", false).into_any_element(),
            ))
            .into_any_element(),
        CardRow::new("row-long", "Erinnerungen")
            .icon(IconName::Brain)
            .sublabel(
                "Conduit merkt sich Fakten, die du ihm in Unterhaltungen erzählst, und nutzt \
                 sie in allen weiteren Unterhaltungen auf diesem und deinen anderen Geräten.",
            )
            .trailing(Trailing::Control(
                Switch::new("sw-long", "Erinnerungen", true).into_any_element(),
            ))
            .into_any_element(),
        CardRow::new("row-popup", "Row with a pop-up")
            .icon(IconName::Palette)
            .trailing(Trailing::Control(
                popup_button("popup", "Row with a pop-up", "System", cx).into_any_element(),
            ))
            .into_any_element(),
        CardRow::new("row-field", "Row with a text field")
            .icon(IconName::Link)
            .trailing(Trailing::Control(field.into_any_element()))
            .into_any_element(),
        CardRow::new("row-keys", "Shortcut row")
            .icon(IconName::Keyboard)
            .trailing(Trailing::Control(
                key_caps(["⇧", "⌘", "O"], &t).into_any_element(),
            ))
            .into_any_element(),
        CardRow::new("row-danger", "Delete All Chats…")
            .icon(IconName::Trash)
            .destructive()
            .last(true)
            .into_any_element(),
    ];
    let state_rows = STATES
        .iter()
        .enumerate()
        .map(|(i, (label, demo))| {
            CardRow::new(SharedString::from(format!("state-{label}")), *label)
                .icon(IconName::Bell)
                .trailing(Trailing::Chevron)
                .demo(*demo)
                .last(i + 1 == STATES.len())
                .into_any_element()
        })
        .collect();
    let native = div()
        .flex()
        .items_center()
        .gap(px(14.))
        .child(Switch::new("n-sw-on", "On", true))
        .child(Switch::new("n-sw-off", "Off", false))
        .child(check_box(true, &t))
        .child(check_box(false, &t))
        .child(radio_dot(true, &t))
        .child(radio_dot(false, &t))
        .child(Segmented::new(
            "n-seg",
            "Appearance",
            vec![
                Segment::new("Light"),
                Segment::new("Dark"),
                Segment::new("System"),
            ],
            2,
        ));
    let status = div()
        .flex()
        .items_center()
        .gap(px(18.))
        .child(status_line(Status::Connected, "Connected", cx))
        .child(status_line(Status::Working, "Signing in…", cx))
        .child(status_line(Status::Failed, "Failed · Retry", cx));
    page_frame(
        "Settings pieces",
        vec![
            div()
                .flex()
                .gap(px(28.))
                .child(
                    div()
                        .w(px(500.))
                        .p(px(14.))
                        .rounded(px(12.))
                        .bg(grouped_bg)
                        .flex()
                        .flex_col()
                        .gap(px(10.))
                        .child(settings_heading(
                            "heading",
                            "Memory",
                            Some("What Conduit keeps between chats. Stored on your server.".into()),
                            cx,
                        ))
                        .child(group_card(rows, cx)),
                )
                .child(
                    div()
                        .w(px(380.))
                        .flex()
                        .flex_col()
                        .gap(px(18.))
                        .child(section(
                            "Row states",
                            "hover, pressed, focused, disabled",
                            div()
                                .p(px(14.))
                                .rounded(px(12.))
                                .bg(grouped_bg)
                                .child(group_card(state_rows, cx)),
                            cx,
                        ))
                        .child(section(
                            "Native controls",
                            "the system accent on the Mac",
                            native,
                            cx,
                        ))
                        .child(section("Status", "connection and sync only", status, cx))
                        .child(section(
                            "Key-caps",
                            "height 20",
                            div()
                                .flex()
                                .gap(px(12.))
                                .child(key_caps(["⌘", "K"], &t))
                                .child(key_caps(["⌥", "⌘", "A"], &t))
                                .child(key_caps(["esc"], &t)),
                            cx,
                        )),
                )
                .into_any_element(),
        ],
        cx,
    )
}

/// A sidebar row as R3 will draw it, for the wash and the guides: `depth`
/// below the top level, `fill` its state's fill.
fn sample_row(
    title: &'static str,
    folder: bool,
    place: Option<TreePlace>,
    fill: Option<gpui_kit::Hsla>,
    ring: bool,
    cx: &App,
) -> Div {
    let t = cx.conduit();
    let r = t.roles;
    let m = t.metrics;
    let depth = place.as_ref().map_or(0, TreePlace::depth);
    let height = if folder {
        m.folder_row_height
    } else {
        m.row_height
    };
    div()
        .relative()
        .w(px(280.))
        .h(px(height))
        .flex()
        .items_center()
        .gap(px(8.))
        .pl(px(8. + depth as f32 * TREE_INDENT))
        .pr(px(8.))
        .rounded(t.row_radius())
        .when_some(fill, |d, f| d.bg(f))
        .when_some(place, |d, p| d.child(tree_guides(&p, 8., height, t)))
        .when(folder, |d| {
            d.child(icon(IconName::Folder, 16., r.text_subtle))
        })
        .child(
            div()
                .flex_1()
                .truncate()
                .text_size(px(m.row_title))
                .text_color(r.text)
                .child(title),
        )
        .when(folder, |d| {
            d.child(icon(IconName::ChevronDown, 13., r.text_faint))
        })
        .when(ring, |d| {
            d.child(key_selection_ring(f32::from(t.row_radius()), t))
        })
}

/// R3's rows and controls as the app draws them: destination, chat rows
/// with each lead mark, a nested folder with guides, the monogram's
/// faces, the search field and the backend switcher.
fn r3_rows(cx: &App) -> Div {
    use conduit_components::views::model::ChatRow;
    use conduit_components::views::sidebar::{
        AccountBadge, BackendSlot, BackendSwitcher, FolderLine, ItemLine, RowState, account_badge,
        chat_row, folder_row, item_row, search_pill,
    };
    let t = cx.conduit().clone();
    let st = conduit_components::Strings::default();
    let plain = RowState::default();
    let selected = RowState {
        selected: true,
        ..plain
    };
    let key = RowState {
        selected: true,
        keyboard: true,
        ..plain
    };
    let dest = ItemLine {
        id: "g-notes".into(),
        icon: IconName::FileText,
        title: "Notes".into(),
        detail: None,
        trailing: None,
        description: None,
        pinned: false,
        emphasized: false,
    };
    let mut unread = ChatRow::new("g-orbit", "Orbital period of a moon", "8:12 AM");
    unread.unread = true;
    let mut working = ChatRow::new("g-dough", "Sourdough hydration math", "7:40 AM");
    working.streaming = true;
    working.reduce_motion = true;
    let pinned = ChatRow::new("g-tides", "Why tides lag the moon", "Mon").pinned();
    let place = TreePlace {
        carries: vec![],
        last: true,
    };
    let folder = FolderLine {
        id: "g-seeds".into(),
        name: "Seeds".into(),
        count: Some(2),
        count_label: "2 chats".into(),
        expanded: true,
        badge: None,
        emoji: None,
    };
    div()
        .w(px(280.))
        .flex()
        .flex_col()
        .gap(px(1.))
        .p(px(8.))
        .rounded(px(12.))
        .bg(t.roles.sidebar)
        .child(item_row(&dest, plain, &t))
        .child(chat_row(
            &ChatRow::new("g-regex", "Regex for ISO dates", "9:41 AM"),
            selected,
            None,
            vec![],
            None,
            &t,
        ))
        .child(chat_row(&unread, plain, None, vec![], None, &t))
        .child(chat_row(&working, plain, None, vec![], None, &t))
        .child(chat_row(&pinned, plain, None, vec![], None, &t))
        .child(chat_row(
            &ChatRow::new("g-bike", "Bike fit notes (keyboard)", "6:05 PM"),
            key,
            None,
            vec![],
            None,
            &t,
        ))
        .child(folder_row(&folder, Some(&place), plain, None, &t))
        .child(
            div()
                .mt(px(10.))
                .flex()
                .items_center()
                .gap(px(10.))
                .child(account_badge(&AccountBadge::Initials("AT".into()), 26., cx))
                .child(account_badge(&AccountBadge::Plate("H".into()), 26., cx))
                .child(account_badge(&AccountBadge::App, 26., cx))
                .child(BackendSwitcher::new(
                    "g-switcher",
                    "History",
                    vec![
                        BackendSlot {
                            letters: "OI".into(),
                            label: "Open WebUI".into(),
                            dot: None,
                        },
                        BackendSlot {
                            letters: "H".into(),
                            label: "Hermes".into(),
                            dot: Some("Unread".into()),
                        },
                    ],
                    0,
                )),
        )
        .child(div().mt(px(10.)).child(search_pill(
            Some(div().child("tide").into_any_element()),
            true,
            &t,
            &st,
            Some(noop()),
        )))
}

fn sidebar_page(cx: &App) -> Div {
    let t = cx.conduit().clone();
    let r = t.roles;
    let headings: Vec<AnyElement> = vec![
        SectionHeading::new("h-pinned", "Pinned", true).into_any_element(),
        SectionHeading::new("h-yesterday", "Yesterday", false).into_any_element(),
        SectionHeading::new("h-conv", "Conversations", true)
            .count("23")
            .into_any_element(),
        SectionHeading::new("h-folders", "Folders", true)
            .action(HeadingAction {
                id: "h-folders-new".into(),
                icon: IconName::FolderPlus,
                label: "New Folder".into(),
                on_click: Some(noop()),
            })
            .into_any_element(),
    ];
    let heading_states: Vec<AnyElement> = STATES
        .iter()
        .skip(1)
        .take(3)
        .map(|(label, demo)| {
            div()
                .flex()
                .flex_col()
                .gap(px(4.))
                .child(caption(label, cx))
                .child(
                    SectionHeading::new(SharedString::from(format!("hs-{label}")), "Today", true)
                        .count("12")
                        .demo(*demo),
                )
                .into_any_element()
        })
        .collect();
    let place = |carries: Vec<bool>, last: bool| Some(TreePlace { carries, last });
    let tree = div()
        .flex()
        .flex_col()
        .gap(px(1.))
        .child(sample_row("Garden", true, None, None, false, cx))
        .child(sample_row(
            "Seeds",
            true,
            place(vec![], false),
            None,
            false,
            cx,
        ))
        .child(sample_row(
            "Seed starting calendar",
            false,
            place(vec![true], false),
            None,
            false,
            cx,
        ))
        .child(sample_row(
            "Germination temperatures",
            false,
            place(vec![true], false),
            Some(r.selected_material),
            false,
            cx,
        ))
        .child(sample_row(
            "Soil mix ratios",
            false,
            place(vec![true], true),
            None,
            false,
            cx,
        ))
        .child(sample_row(
            "Raised bed layout",
            false,
            place(vec![], true),
            None,
            false,
            cx,
        ))
        .child(sample_row("Home lab", true, None, None, false, cx));
    let hover = r.hover;
    let washes = div()
        .flex()
        .flex_col()
        .gap(px(6.))
        .child(caption("Rest", cx))
        .child(sample_row("Orbital period", false, None, None, false, cx))
        .child(caption("Hover (4% / 5%)", cx))
        .child(sample_row(
            "Orbital period",
            false,
            None,
            Some(hover),
            false,
            cx,
        ))
        .child(caption(
            "Selected (8% / 13%; on the material 10% / 14%)",
            cx,
        ))
        .child(sample_row(
            "Orbital period",
            false,
            None,
            Some(r.selected),
            false,
            cx,
        ))
        .child(caption("Pressed (13% / 19%)", cx))
        .child(sample_row(
            "Orbital period",
            false,
            None,
            Some(pressed_fill(hover, &t)),
            false,
            cx,
        ))
        .child(caption("Keyboard focus: the wash plus a ring", cx))
        .child(sample_row(
            "Orbital period",
            false,
            None,
            Some(r.selected),
            true,
            cx,
        ));
    page_frame(
        "Sidebar pieces",
        vec![
            div()
                .flex()
                .flex_wrap()
                .gap_x(px(40.))
                .gap_y(px(28.))
                .child(
                    div()
                        .w(px(300.))
                        .flex()
                        .flex_col()
                        .gap(px(18.))
                        .child(section(
                            "Section heading",
                            "open · closed · count · action",
                            div().flex().flex_col().children(headings),
                            cx,
                        ))
                        .child(section(
                            "States",
                            "",
                            div().flex().flex_col().gap(px(6.)).children(heading_states),
                            cx,
                        ))
                        .child(section(
                            "Status dot",
                            "connection and sync only",
                            div()
                                .flex()
                                .items_center()
                                .gap(px(10.))
                                .child(status_dot(true, &t))
                                .child(status_dot(false, &t)),
                            cx,
                        )),
                )
                .child(section(
                    "Tree guides",
                    "0.75 lines; the last child ticks",
                    tree,
                    cx,
                ))
                .child(section(
                    "Sidebar rows (R3)",
                    "each mark; the controls",
                    r3_rows(cx),
                    cx,
                ))
                .child(section("Selection wash", "", washes, cx))
                .into_any_element(),
        ],
        cx,
    )
}
