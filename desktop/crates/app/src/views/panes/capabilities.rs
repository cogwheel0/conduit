//! Capabilities: what the Hermes connection in use can do, as Hermes
//! Desktop's page of that name shows it. Tabs with their counts (Skills,
//! Toolsets, and MCP Servers on a Desktop Gateway), a search field, then
//! the tab's list with the chosen entry's detail beside it.

use std::collections::HashMap;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::assets::IconName;
use conduit_components::strings::ActiveStrings as _;
use conduit_components::views::kit::{Button, IconButton, Segment, Segmented, Switch, bare_input};
use conduit_components::views::primitives::{
    CardRow, ConnectionRow, Trailing, group_card, settings_heading,
};
use conduit_components::views::sidebar::search_pill;
use conduit_protocol::{HermesCatalog, HermesMcpServers};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, Entity, Role, SharedString, Subscription, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::hermes_admin::Loaded;
use crate::stores::hermes_admin::mcp_catalog::McpCatalogOffer;
use crate::views::settings::hermes as settings_hermes;

/// A tab of the page.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CapTab {
    Skills,
    Toolsets,
    Mcp,
}

/// One entry of a tab's list: its key (the skill's, toolset's or server's
/// name), and what search looks through.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub key: String,
    pub title: String,
    pub description: String,
}

/// The tabs shown: MCP Servers only where the connection manages them.
pub fn tabs(mcp_managed: bool) -> Vec<CapTab> {
    let mut out = vec![CapTab::Skills, CapTab::Toolsets];
    if mcp_managed {
        out.push(CapTab::Mcp);
    }
    out
}

/// How many entries `tab` holds, once its list is read.
pub fn count(
    tab: CapTab,
    catalog: Option<&HermesCatalog>,
    mcp: Option<&HermesMcpServers>,
) -> Option<usize> {
    match tab {
        CapTab::Skills => catalog.map(|c| c.skills.len()),
        CapTab::Toolsets => catalog.map(|c| c.toolsets.len()),
        CapTab::Mcp => mcp.map(|m| m.servers.len()),
    }
}

/// `tab`'s entries that `query` finds (in a name, a label or a
/// description, case aside), in the order the connection lists them.
pub fn entries(
    tab: CapTab,
    catalog: Option<&HermesCatalog>,
    mcp: Option<&HermesMcpServers>,
    query: &str,
) -> Vec<Entry> {
    let all: Vec<Entry> = match tab {
        CapTab::Skills => catalog
            .map(|c| {
                c.skills
                    .iter()
                    .map(|s| Entry {
                        key: s.name.clone(),
                        title: s.name.clone(),
                        description: s.description.clone().unwrap_or_default(),
                    })
                    .collect()
            })
            .unwrap_or_default(),
        CapTab::Toolsets => catalog
            .map(|c| {
                c.toolsets
                    .iter()
                    .map(|t| Entry {
                        key: t.name.clone(),
                        title: toolset_title(&t.label, &t.name),
                        description: t.description.clone().unwrap_or_default(),
                    })
                    .collect()
            })
            .unwrap_or_default(),
        CapTab::Mcp => mcp
            .map(|m| {
                m.servers
                    .iter()
                    .map(|s| Entry {
                        key: s.name.clone(),
                        title: s.name.clone(),
                        description: s.description.clone(),
                    })
                    .collect()
            })
            .unwrap_or_default(),
    };
    let query = query.trim().to_lowercase();
    if query.is_empty() {
        return all;
    }
    all.into_iter()
        .filter(|e| {
            [&e.key, &e.title, &e.description]
                .iter()
                .any(|text| text.to_lowercase().contains(&query))
        })
        .collect()
}

/// A toolset's name as shown: its label, or its name when it has none.
pub fn toolset_title(label: &str, name: &str) -> String {
    if label.trim().is_empty() {
        name.to_string()
    } else {
        label.to_string()
    }
}

/// The page, kept while it shows: the tab, the search, and the entry each
/// tab has chosen.
pub struct CapabilitiesPane {
    stores: Stores,
    tab: CapTab,
    chosen: HashMap<CapTab, String>,
    /// One column: the chosen entry's detail is shown over the list.
    pushed: bool,
    search: Entity<InputState>,
    _subscriptions: Vec<Subscription>,
}

impl CapabilitiesPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let placeholder = cx.l10n().desktop_hermes_capabilities_search();
        let search = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
        let subscriptions = vec![
            cx.observe(&stores.hermes_admin, |_, _, cx| cx.notify()),
            cx.subscribe(&search, |_, _, e: &InputEvent, cx| {
                if matches!(e, InputEvent::Change) {
                    cx.notify()
                }
            }),
        ];
        // Shown: a connection list that could not be read is asked again
        // (never on a redraw; Retry asks too).
        if stores.hermes_admin.read(cx).connections_failed() {
            let admin = stores.hermes_admin.clone();
            cx.defer(move |cx| admin.update(cx, |a, cx| a.refresh_connections(cx)));
        }
        Self {
            stores,
            tab: CapTab::Skills,
            chosen: HashMap::new(),
            pushed: false,
            search,
            _subscriptions: subscriptions,
        }
    }

    pub fn tab(&self) -> CapTab {
        self.tab
    }

    pub fn show_tab(&mut self, tab: CapTab, cx: &mut Context<Self>) {
        self.tab = tab;
        self.pushed = false;
        cx.notify();
    }

    pub(crate) fn choose(&mut self, key: String, cx: &mut Context<Self>) {
        self.chosen.insert(self.tab, key);
        self.pushed = true;
        cx.notify();
    }

    fn back(&mut self, cx: &mut Context<Self>) {
        self.pushed = false;
        cx.notify();
    }
}

fn tab_label(tab: CapTab, l: &L10n) -> String {
    match tab {
        CapTab::Skills => l.hermes_capability_skills(),
        CapTab::Toolsets => l.hermes_capability_toolsets(),
        CapTab::Mcp => l.hermes_mcp_servers(),
    }
}

/// A name's plate letters: its first two words' initials, or its first two
/// letters.
fn plate(name: &str) -> String {
    let words: Vec<&str> = name
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    let letters: String = if words.len() > 1 {
        words
            .iter()
            .take(2)
            .filter_map(|w| w.chars().next())
            .collect()
    } else {
        name.chars()
            .filter(|c| c.is_alphanumeric())
            .take(2)
            .collect()
    };
    letters.to_uppercase()
}

#[track_caller]
fn note(text: String, cx: &App) -> AnyElement {
    let t = cx.conduit();
    div()
        .id(ElementId::CodeLocation(*std::panic::Location::caller()))
        .role(Role::Label)
        .px(px(12.))
        .py(px(10.))
        .text_size(px(13.))
        .text_color(t.roles.text_subtle)
        .says(text)
        .into_any_element()
}

impl Render for CapabilitiesPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let hint = l.desktop_hermes_capabilities_search();
        crate::views::forms::follow_placeholder(&self.search, hint, window, cx);
        settings_hermes::load_capabilities(&self.stores, cx);
        let admin = self.stores.hermes_admin.read(cx);
        let gateway = admin.active().is_some_and(|c| c.mode == "desktop");
        let catalog = admin.catalog.clone();
        let mcp = admin.mcp.clone();
        let toolsets_busy = admin.toolsets_busy.clone();
        let reloading = admin.skills_reloading;
        let mcp_busy = admin.mcp_busy.clone();
        let installing = admin.mcp_installing.clone();
        let shown = tabs(gateway);
        if !shown.contains(&self.tab) {
            self.tab = CapTab::Skills;
        }
        let ready_catalog = catalog.as_ref().and_then(Loaded::ready);
        let ready_mcp = mcp.as_ref().and_then(Loaded::ready);
        let segments: Vec<Segment> = shown
            .iter()
            .map(|&tab| {
                let name = tab_label(tab, &l);
                Segment::new(match count(tab, ready_catalog, ready_mcp) {
                    Some(n) => format!("{name} {n}"),
                    None => name,
                })
            })
            .collect();
        let selected = shown.iter().position(|t| *t == self.tab).unwrap_or(0);
        let this = cx.entity().downgrade();
        let tabs_control = Segmented::new(
            "capabilities-tabs",
            l.hermes_capabilities_title(),
            segments,
            selected,
        )
        .on_select({
            let shown = shown.clone();
            Rc::new(move |ix, _, cx| {
                if let Some(&tab) = shown.get(ix) {
                    this.update(cx, |p, cx| p.show_tab(tab, cx)).ok();
                }
            })
        });
        let query = self.search.read(cx).value().to_string();
        let search_focused =
            gpui_kit::Focusable::focus_handle(self.search.read(cx), cx).is_focused(window);
        let field = bare_input(
            &self.search,
            l.desktop_hermes_capabilities_search(),
            t.metrics.control,
        )
        .accessibility_id("capabilities-search-field")
        .into_any_element();
        // Too narrow for the list and the detail side by side: one column,
        // and the search field on its own row under the tabs.
        let one_column = stacked(crate::views::main_window::PaneWidth::of(window, cx));
        let search = search_pill(Some(field), search_focused, &t, cx.strings(), None)
            .w(px(260.))
            .max_w_full();
        let list = entries(self.tab, ready_catalog, ready_mcp, &query);
        let chosen = self
            .chosen
            .get(&self.tab)
            .filter(|k| list.iter().any(|e| &e.key == *k))
            .cloned()
            .or_else(|| list.first().map(|e| e.key.clone()));
        // The tab's list, under its heading.
        let (heading, footnote) = match self.tab {
            CapTab::Skills => (
                l.hermes_capability_skills(),
                Some(l.desktop_hermes_skills_footer()),
            ),
            CapTab::Toolsets => (
                l.hermes_capability_toolsets(),
                Some(l.hermes_toolsets_new_sessions()),
            ),
            CapTab::Mcp => (l.hermes_mcp_servers(), Some(l.desktop_hermes_mcp_footer())),
        };
        let state = match self.tab {
            CapTab::Mcp => mcp.as_ref().map(|m| match m {
                Loaded::Loading => Loaded::Loading,
                Loaded::Failed(e) => Loaded::Failed(e.clone()),
                Loaded::Ready(_) => Loaded::Ready(()),
            }),
            _ => catalog.as_ref().map(|c| match c {
                Loaded::Loading => Loaded::Loading,
                Loaded::Failed(e) => Loaded::Failed(e.clone()),
                Loaded::Ready(_) => Loaded::Ready(()),
            }),
        };
        let connections_failed = {
            let admin = self.stores.hermes_admin.read(cx);
            admin.connections.is_none() && admin.connections_failed()
        };
        let mut rows: Vec<AnyElement> = match state {
            // The connections themselves could not be read: said, with
            // Retry, rather than loading for ever.
            _ if connections_failed => {
                let admin = self.stores.hermes_admin.clone();
                vec![
                    CardRow::new("capabilities-connections-failed", l.desktop_action_failed())
                        .trailing(Trailing::Control(tagged(
                            "capabilities-connections-retry",
                            Button::new("capabilities-connections-retry", l.retry()).on_click(
                                Rc::new(move |_, _, cx| {
                                    admin.update(cx, |a, cx| a.refresh_connections(cx))
                                }),
                            ),
                        )))
                        .last(true)
                        .into_any_element(),
                ]
            }
            None | Some(Loaded::Loading) => vec![note(l.loading_short(), cx)],
            Some(Loaded::Failed(_)) => {
                let stores = self.stores.clone();
                let tab = self.tab;
                vec![
                    CardRow::new(
                        "capabilities-failed",
                        match tab {
                            CapTab::Mcp => l.desktop_hermes_mcp_load_failed(),
                            _ => l.desktop_hermes_catalog_failed(),
                        },
                    )
                    .trailing(Trailing::Control(
                        Button::new("capabilities-retry", l.retry())
                            .on_click(Rc::new(move |_, _, cx| {
                                stores.hermes_admin.update(cx, |a, cx| match tab {
                                    CapTab::Mcp => a.refresh_mcp(cx),
                                    _ => a.refresh_catalog(cx),
                                })
                            }))
                            .into_any_element(),
                    ))
                    .last(true)
                    .into_any_element(),
                ]
            }
            Some(Loaded::Ready(())) if list.is_empty() && query.trim().is_empty() => {
                vec![note(
                    match self.tab {
                        CapTab::Skills => l.hermes_no_installed_skills(),
                        CapTab::Toolsets => l.hermes_no_toolsets(),
                        CapTab::Mcp => l.desktop_hermes_mcp_empty(),
                    },
                    cx,
                )]
            }
            Some(Loaded::Ready(())) if list.is_empty() => vec![note(l.no_results(), cx)],
            Some(Loaded::Ready(())) => list
                .iter()
                .map(|e| {
                    let on = chosen.as_deref() == Some(e.key.as_str());
                    let pick = {
                        let this = cx.entity().downgrade();
                        let key = e.key.clone();
                        Rc::new(
                            move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut App| {
                                this.update(cx, |p, cx| p.choose(key.clone(), cx)).ok();
                            },
                        )
                    };
                    match self.tab {
                        CapTab::Skills => ConnectionRow::new(
                            format!("capability-skill-{}", e.key),
                            plate(&e.title),
                            format!("/{}", e.title),
                        )
                        .meta(first_line(&e.description))
                        .selected(on)
                        .on_click(pick)
                        .into_any_element(),
                        CapTab::Toolsets => {
                            let toolset = ready_catalog
                                .and_then(|c| c.toolsets.iter().find(|t| t.name == e.key));
                            let tools = toolset.map(|t| t.tools.len()).unwrap_or(0);
                            let row = ConnectionRow::new(
                                format!("capability-toolset-{}", e.key),
                                plate(&e.title),
                                e.title.clone(),
                            )
                            .meta(l.hermes_tool_count(tools as i64))
                            .selected(on)
                            .on_click(pick);
                            // On a gateway, whether new sessions get it.
                            match toolset.filter(|_| gateway) {
                                Some(t) => row.note(if t.enabled {
                                    l.desktop_hermes_mcp_tools_on()
                                } else {
                                    l.desktop_hermes_mcp_tools_off()
                                }),
                                None => row,
                            }
                            .into_any_element()
                        }
                        CapTab::Mcp => {
                            let server =
                                ready_mcp.and_then(|m| m.servers.iter().find(|s| s.name == e.key));
                            let meta = server.map(|s| mcp_meta(s, &l)).unwrap_or_default();
                            ConnectionRow::new(
                                format!("capability-mcp-{}", e.key),
                                plate(&e.title),
                                e.title.clone(),
                            )
                            .meta(meta)
                            .selected(on)
                            .on_click(pick)
                            .into_any_element()
                        }
                    }
                })
                .collect(),
        };
        // A catalog server Hermes is still building: said until it is
        // listed.
        if self.tab == CapTab::Mcp {
            for (i, (name, oauth)) in installing.iter().enumerate() {
                let text = if *oauth {
                    l.hermes_mcp_still_installing_sign_in(name)
                } else {
                    l.hermes_mcp_still_installing(name)
                };
                rows.insert(i, settings_hermes::installing_row(name, text, cx));
            }
        }
        if self.tab == CapTab::Mcp && ready_mcp.is_some() {
            let (add, catalog_add) = (self.stores.clone(), self.stores.clone());
            let offers_catalog =
                self.stores.hermes_admin.read(cx).mcp_catalog_offer != McpCatalogOffer::Removed;
            rows.push(tagged(
                "capabilities-add-mcp",
                CardRow::new("capabilities-add-mcp", l.desktop_hermes_mcp_add_ellipsis())
                    .icon(IconName::Plus)
                    .last(!offers_catalog)
                    .on_click(Rc::new(move |_, window, cx| {
                        crate::views::hermes_mcp::open_add(&add, window, cx)
                    })),
            ));
            if offers_catalog {
                rows.push(tagged(
                    "capabilities-mcp-catalog",
                    CardRow::new(
                        "capabilities-mcp-catalog",
                        l.desktop_hermes_mcp_add_from_catalog(),
                    )
                    .icon(IconName::LibraryBig)
                    .last(true)
                    .on_click(Rc::new(move |_, window, cx| {
                        settings_hermes::show_catalog(&catalog_add, window, cx)
                    })),
                ));
            }
        }
        let mut list_column = div()
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(settings_heading(
                "capabilities-heading",
                heading,
                footnote.map(SharedString::from),
                cx,
            ))
            .child(group_card(rows, cx));
        if self.tab == CapTab::Skills && gateway && ready_catalog.is_some() {
            let stores = self.stores.clone();
            list_column = list_column.child(
                div().flex().child(tagged(
                    "capabilities-reload-skills",
                    Button::new("capabilities-reload-skills", l.hermes_reload_skills())
                        .icon(IconName::RotateCw)
                        .disabled(reloading)
                        .on_click(Rc::new(move |_, _, cx| {
                            let s = stores.clone();
                            stores
                                .hermes_admin
                                .update(cx, |a, cx| a.reload_skills(&s, cx));
                        })),
                )),
            );
        }
        // The chosen entry's detail.
        let detail: Option<AnyElement> = chosen.and_then(|key| match self.tab {
            CapTab::Skills => ready_catalog
                .and_then(|c| c.skills.iter().find(|s| s.name == key))
                .map(|s| {
                    detail_head(
                        &format!("/{}", s.name),
                        &l.desktop_hermes_skills_footer(),
                        s.description.as_deref(),
                        cx,
                    )
                }),
            CapTab::Toolsets => ready_catalog
                .and_then(|c| c.toolsets.iter().find(|t| t.name == key))
                .map(|ts| {
                    let title = toolset_title(&ts.label, &ts.name);
                    let mut parts = vec![detail_head(
                        &title,
                        &l.hermes_tool_count(ts.tools.len() as i64),
                        ts.description.as_deref(),
                        cx,
                    )];
                    if gateway {
                        let (stores, name, on) = (self.stores.clone(), ts.name.clone(), ts.enabled);
                        parts.push(
                            group_card(
                                vec![
                                    CardRow::new(
                                        "capability-toolset-on",
                                        l.desktop_hermes_mcp_tools_on_title(),
                                    )
                                    .sublabel(l.hermes_toolsets_new_sessions())
                                    .trailing(Trailing::Control(tagged(
                                        "capability-toolset-switch",
                                        Switch::new("capability-toolset-switch", title.clone(), on)
                                            .disabled(toolsets_busy.contains(&ts.name))
                                            .on_click(Rc::new(move |_, _, cx| {
                                                let s = stores.clone();
                                                stores.hermes_admin.update(cx, |a, cx| {
                                                    a.set_toolset(&s, &name, !on, cx)
                                                });
                                            })),
                                    )))
                                    .last(true)
                                    .into_any_element(),
                                ],
                                cx,
                            )
                            .into_any_element(),
                        );
                    }
                    parts.push(tool_list(&ts.tools, &l, cx));
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(12.))
                        .children(parts)
                        .into_any_element()
                }),
            CapTab::Mcp => ready_mcp
                .and_then(|m| m.servers.iter().find(|s| s.name == key).map(|s| (m, s)))
                .map(|(m, s)| {
                    mcp_detail(
                        &self.stores,
                        self.stores.hermes_admin.read(cx).connection(),
                        s,
                        m.can_set_api_key,
                        mcp_busy.contains(&s.name),
                        &l,
                        cx,
                    )
                }),
        });
        // Too narrow for both: one column, the chosen entry's detail pushed
        // over the list with a way back (as Settings' deep pages).
        let tab_name = tab_label(self.tab, &l);
        let body = if !one_column {
            div()
                .flex_1()
                .min_h_0()
                .px(px(28.))
                .flex()
                .gap(px(20.))
                .child(
                    div()
                        .id("capabilities-list")
                        .w(px(390.))
                        .flex_none()
                        .overflow_y_scroll()
                        .pb(px(20.))
                        .child(list_column),
                )
                .child(
                    div()
                        .id("capabilities-detail")
                        .flex_1()
                        .min_w_0()
                        .overflow_y_scroll()
                        .pb(px(20.))
                        .children(detail),
                )
        } else if self.pushed && detail.is_some() {
            let this = cx.entity().downgrade();
            div().flex_1().min_h_0().px(px(20.)).flex().child(
                div()
                    .id("capabilities-detail")
                    .debug_selector(|| "capabilities-pushed".into())
                    .flex_1()
                    .min_w_0()
                    .overflow_y_scroll()
                    .pb(px(20.))
                    .flex()
                    .flex_col()
                    .gap(px(10.))
                    // The redesign's back control: a chevron named for where
                    // it goes, beside the list's name.
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(6.))
                            .child(tagged(
                                "capabilities-back",
                                IconButton::new(
                                    "capabilities-back",
                                    IconName::ChevronLeft,
                                    back_label(self.tab, &l),
                                )
                                .size(28., 15.)
                                .on_click(Rc::new(
                                    move |_, _, cx| {
                                        this.update(cx, |p, cx| p.back(cx)).ok();
                                    },
                                )),
                            ))
                            .child(
                                div()
                                    .text_size(px(15.))
                                    .font_weight(gpui_kit::FontWeight::SEMIBOLD)
                                    .text_color(t.roles.text)
                                    .child(tab_name.clone()),
                            ),
                    )
                    .children(detail),
            )
        } else {
            div().flex_1().min_h_0().px(px(20.)).flex().child(
                div()
                    .id("capabilities-list")
                    .debug_selector(|| "capabilities-one-column".into())
                    .flex_1()
                    .min_w_0()
                    .overflow_y_scroll()
                    .pb(px(20.))
                    .child(list_column),
            )
        };
        div()
            .id("capabilities-page")
            .size_full()
            .flex()
            .flex_col()
            .bg(t.roles.content)
            .child(
                div()
                    .flex_none()
                    .px(px(if one_column { 20. } else { 28. }))
                    .pt(px(8.))
                    .pb(px(12.))
                    .flex()
                    .when(one_column, |d| d.flex_col().items_start().gap(px(8.)))
                    .when(!one_column, |d| {
                        d.items_center().justify_between().gap(px(12.))
                    })
                    .child(tabs_control)
                    .child(search),
            )
            .child(body)
    }
}

/// A server's action from its detail, drawn while `drawn_for` was the
/// connection in use.
pub fn mcp_action(
    stores: &Stores,
    drawn_for: Option<&str>,
    action: &str,
    name: &str,
    window: &mut Window,
    cx: &mut App,
) {
    // Drawn for another connection than the one in use now: nothing (the
    // same name may be another server there).
    if stores.hermes_admin.read(cx).connection().as_deref() != drawn_for {
        return;
    }
    settings_hermes::choose(
        stores,
        settings_hermes::MCP_MENU,
        &format!("{action}:{name}"),
        window,
        cx,
    )
}

/// The pushed detail's back control's name: back to the tab's list.
pub fn back_label(tab: CapTab, l: &L10n) -> String {
    l.desktop_back_to(&tab_label(tab, l))
}

/// The label for where a server is: its address, or what Hermes runs.
pub fn address_label(description: &str, l: &L10n) -> String {
    // Hermes says an address, else a command, else only the transport,
    // and not which: a word with no path or argument claims nothing.
    let d = description.trim();
    if d.starts_with("http://") || d.starts_with("https://") {
        l.server_url()
    } else if d.contains(char::is_whitespace) || d.contains('/') {
        l.desktop_hermes_mcp_by_command()
    } else {
        l.desktop_details()
    }
}

/// `el`, findable by `selector` (the tests click it).
fn tagged(selector: &'static str, el: impl IntoElement) -> AnyElement {
    div()
        .debug_selector(move || selector.into())
        .child(el)
        .into_any_element()
}

/// Below this width (the page's own) the list and the detail don't fit
/// side by side: the page is one column, the chosen item's detail pushed
/// over the list with a back control.
pub const STACK_BELOW: f32 = 28. * 2. + 390. + 20. + 320.;

/// Whether the page, `width` wide, is one column.
pub fn stacked(width: f32) -> bool {
    width < STACK_BELOW
}

/// A description's first line, for a row's second line.
fn first_line(text: &str) -> String {
    text.lines().next().unwrap_or_default().trim().to_string()
}

/// An MCP server's row line: where it is, its tools, how it signs in.
fn mcp_meta(s: &conduit_protocol::HermesMcpServerDto, l: &L10n) -> String {
    let mut parts = vec![if s.enabled {
        l.desktop_hermes_mcp_tools_on()
    } else {
        l.desktop_hermes_mcp_tools_off()
    }];
    if !s.tools.is_empty() {
        parts.push(l.hermes_tool_count(s.tools.len() as i64));
    }
    if let Some(auth) = s.auth.as_ref().filter(|a| !a.trim().is_empty()) {
        parts.push(auth.clone());
    }
    parts.join(" · ")
}

/// The detail's heading card: a plate, the name, a line under it, and the
/// description.
fn detail_head(title: &str, line: &str, description: Option<&str>, cx: &App) -> AnyElement {
    let t = cx.conduit();
    let r = t.roles;
    let card = group_card(
        vec![
            div()
                .px(px(14.))
                .py(px(12.))
                .flex()
                .items_center()
                .gap(px(12.))
                .child(
                    div()
                        .size(px(40.))
                        .flex_none()
                        .rounded_full()
                        .bg(conduit_components::theme::with_alpha(r.text, 0.12))
                        .flex()
                        .items_center()
                        .justify_center()
                        .text_size(px(13.))
                        .font_weight(gpui_kit::FontWeight::BOLD)
                        .text_color(r.text)
                        .child(plate(title)),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .gap(px(2.))
                        .child(conduit_components::views::kit::heading(
                            "capability-detail-title",
                            SharedString::from(title.to_string()),
                            2,
                            15.,
                            gpui_kit::FontWeight::SEMIBOLD,
                            r.text,
                        ))
                        .child(
                            div()
                                .text_size(px(12.))
                                .text_color(r.text_subtle)
                                .child(line.to_string()),
                        ),
                )
                .into_any_element(),
        ]
        .into_iter()
        // Its description, in the card under the name.
        .chain(
            description
                .map(str::trim)
                .filter(|d| !d.is_empty())
                .map(|text| {
                    div()
                        .px(px(14.))
                        .pb(px(12.))
                        .text_size(px(13.))
                        .line_height(gpui_kit::relative(1.45))
                        .text_color(r.text)
                        .child(text.to_string())
                        .into_any_element()
                }),
        )
        .collect(),
        cx,
    );
    card.into_any_element()
}

/// A toolset's or a server's tools, one row each.
fn tool_list(tools: &[String], l: &L10n, cx: &App) -> AnyElement {
    if tools.is_empty() {
        return div().into_any_element();
    }
    let n = tools.len();
    let rows = tools
        .iter()
        .enumerate()
        .map(|(i, tool)| {
            CardRow::new(
                SharedString::from(format!("capability-tool-{i}")),
                tool.clone(),
            )
            .icon(IconName::Wrench)
            .last(i + 1 == n)
            .into_any_element()
        })
        .collect();
    div()
        .flex()
        .flex_col()
        .gap(px(8.))
        .child(settings_heading("capability-tools", l.tools(), None, cx))
        .child(group_card(rows, cx))
        .into_any_element()
}

/// An MCP server's detail: what is known of it, its tools, and what can be
/// done to it (the actions Settings › Hermes offered, as there).
fn mcp_detail(
    stores: &Stores,
    drawn_for: Option<String>,
    s: &conduit_protocol::HermesMcpServerDto,
    can_set_key: bool,
    busy: bool,
    l: &L10n,
    cx: &App,
) -> AnyElement {
    let act = |action: &'static str| {
        let (stores, name, drawn_for) = (stores.clone(), s.name.clone(), drawn_for.clone());
        Rc::new(
            move |_: &gpui_kit::ClickEvent, window: &mut Window, cx: &mut App| {
                mcp_action(&stores, drawn_for.as_deref(), action, &name, window, cx)
            },
        ) as conduit_components::views::kit::ClickHandler
    };
    // One request at a time per server: what it is doing (testing, signing
    // in, removing) finishes first.
    let demo = |busy: bool| {
        if busy {
            conduit_components::views::primitives::Demo::Disabled
        } else {
            conduit_components::views::primitives::Demo::Live
        }
    };
    let mut facts = vec![];
    if !s.description.trim().is_empty() {
        facts.push(
            CardRow::new("capability-mcp-address", address_label(&s.description, l))
                .icon(IconName::Link)
                .trailing(Trailing::Control(
                    div()
                        .max_w(px(260.))
                        .truncate()
                        .text_size(px(13.))
                        .text_color(cx.conduit().roles.text_subtle)
                        .child(s.description.clone())
                        .into_any_element(),
                ))
                .into_any_element(),
        );
    }
    if let Some(auth) = s.auth.as_ref().filter(|a| !a.trim().is_empty()) {
        facts.push(
            CardRow::new("capability-mcp-auth", l.desktop_direct_authentication())
                .icon(IconName::KeyRound)
                .trailing(Trailing::Control(
                    div()
                        .text_size(px(13.))
                        .text_color(cx.conduit().roles.text_subtle)
                        .child(auth.clone())
                        .into_any_element(),
                ))
                .into_any_element(),
        );
    }
    facts.push(
        CardRow::new(
            "capability-mcp-tools-on",
            l.desktop_hermes_mcp_tools_on_title(),
        )
        .icon(IconName::Wrench)
        .trailing(Trailing::Control(tagged(
            "capability-mcp-tools-switch",
            Switch::new(
                "capability-mcp-tools-switch",
                l.desktop_hermes_mcp_tools_on_title(),
                s.enabled,
            )
            .disabled(busy)
            .on_click(act(if s.enabled { "disable" } else { "enable" })),
        )))
        .last(!can_set_key)
        .into_any_element(),
    );
    if can_set_key {
        facts.push(tagged(
            "capability-mcp-key",
            CardRow::new("capability-mcp-key", l.api_key())
                .icon(IconName::KeyRound)
                .trailing(Trailing::Chevron)
                .last(true)
                .on_click(act("key")),
        ));
    }
    let actions = vec![
        tagged(
            "capability-mcp-test",
            CardRow::new("capability-mcp-test", l.desktop_test_connection())
                .icon(IconName::Zap)
                .trailing(Trailing::Chevron)
                .demo(demo(busy))
                .on_click(act("test")),
        ),
        tagged(
            "capability-mcp-sign-in",
            CardRow::new("capability-mcp-sign-in", l.desktop_hermes_mcp_sign_in())
                .icon(IconName::LogOut)
                .trailing(Trailing::Chevron)
                .demo(demo(busy))
                .on_click(act("signIn")),
        ),
        tagged(
            "capability-mcp-remove",
            CardRow::new(
                "capability-mcp-remove",
                l.desktop_hermes_mcp_remove_ellipsis(),
            )
            .icon(IconName::Trash)
            .destructive()
            .last(true)
            .demo(demo(busy))
            .on_click(act("remove")),
        ),
    ];
    div()
        .flex()
        .flex_col()
        .gap(px(12.))
        .child(detail_head(&s.name, &mcp_meta(s, l), None, cx))
        .child(group_card(facts, cx))
        .child(tool_list(&s.tools, l, cx))
        .child(group_card(actions, cx))
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn catalog() -> HermesCatalog {
        serde_json::from_value(serde_json::json!({
            "skills": [
                {"name": "tide-tables", "description": "Reads the tide table for a harbour"},
                {"name": "buoy-watch", "description": "Wave height from a buoy"},
                {"name": "notes"},
            ],
            "toolsets": [
                {"name": "web", "label": "Web Search", "enabled": true, "tools": ["search", "fetch"]},
                {"name": "files", "label": "", "description": "Harbour files", "enabled": false, "tools": []},
            ],
            "commands": [],
        }))
        .expect("a synthetic catalog")
    }

    fn servers() -> HermesMcpServers {
        serde_json::from_value(serde_json::json!({
            "available": true,
            "servers": [
                {"name": "harbour-notes", "description": "https://notes.example.test/mcp", "enabled": true, "tools": ["read_note"]},
                {"name": "tide-feed", "description": "npx tide-feed", "enabled": false},
            ],
        }))
        .expect("synthetic servers")
    }

    /// The back control says where it goes.
    #[test]
    fn the_back_control_names_the_list() {
        let l = L10n::new("en");
        assert_eq!(back_label(CapTab::Mcp, &l), "Back to MCP Servers");
    }

    /// A command is not called an address.
    #[test]
    fn a_command_is_not_called_an_address() {
        let l = L10n::new("en");
        assert_eq!(
            address_label("https://notes.example.test/mcp", &l),
            l.server_url()
        );
        assert_eq!(
            address_label("npx tide-feed", &l),
            l.desktop_hermes_mcp_by_command()
        );
        assert_eq!(
            address_label("/usr/bin/python3", &l),
            l.desktop_hermes_mcp_by_command()
        );
        // Neither an address nor a command (the transport, when Hermes says
        // nothing else): no claim about what it is.
        assert_eq!(address_label("stdio", &l), l.desktop_details());
    }

    /// Side by side while the list, the gap, the padding and a usable
    /// detail fit; one column below that, so nothing is ever clipped.
    #[test]
    fn a_narrow_page_is_one_column() {
        assert!(!stacked(1000.), "a wide page");
        // The supported narrowest window leaves about 444 for the page.
        assert!(stacked(444.), "the narrowest window");
        assert!(
            stacked(700.),
            "list 390 + gap 20 + padding 56 leaves the detail too little"
        );
        assert!(!stacked(800.));
    }

    #[test]
    fn the_tabs_count_their_entries_and_search_finds_them() {
        let (c, m) = (catalog(), servers());
        assert_eq!(tabs(true), [CapTab::Skills, CapTab::Toolsets, CapTab::Mcp]);
        assert_eq!(tabs(false), [CapTab::Skills, CapTab::Toolsets]);
        assert_eq!(count(CapTab::Skills, Some(&c), None), Some(3));
        assert_eq!(count(CapTab::Toolsets, Some(&c), None), Some(2));
        assert_eq!(count(CapTab::Mcp, None, Some(&m)), Some(2));
        assert_eq!(count(CapTab::Skills, None, None), None, "not read yet");
        let keys = |tab, query| -> Vec<String> {
            entries(tab, Some(&c), Some(&m), query)
                .into_iter()
                .map(|e| e.key)
                .collect()
        };
        assert_eq!(
            keys(CapTab::Skills, ""),
            ["tide-tables", "buoy-watch", "notes"]
        );
        // A name, a description, case aside.
        assert_eq!(keys(CapTab::Skills, "TIDE"), ["tide-tables"]);
        assert_eq!(keys(CapTab::Skills, "wave"), ["buoy-watch"]);
        // A toolset by its label, or its name when it has none.
        assert_eq!(keys(CapTab::Toolsets, "web search"), ["web"]);
        let files = entries(CapTab::Toolsets, Some(&c), None, "harbour");
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].title, "files");
        // A server by its address.
        assert_eq!(keys(CapTab::Mcp, "example.test"), ["harbour-notes"]);
        assert!(keys(CapTab::Mcp, "nothing like it").is_empty());
    }
}
