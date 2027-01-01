use super::*;
use gpui_kit::rgb;

fn accent() -> Hsla {
    rgb(DEFAULT_SYSTEM_ACCENT).into()
}

#[test]
fn embedded_palettes_parse_with_every_token() {
    let set = palettes();
    assert_eq!(set.default_id, "conduit");
    let ids: Vec<&str> = set.ids().collect();
    // Exactly the phone's palettes, in its order.
    assert_eq!(
        ids,
        ["conduit", "claude", "t3_chat", "catppuccin", "tangerine"]
    );
    assert_eq!(ColorTokens::KEYS.len(), 33);
    assert_eq!(SurfaceTokens::KEYS.len(), 17);

    // The Rust token lists must match what the Dart exporter declares, so a
    // token added on the Dart side cannot be silently dropped here.
    let doc: serde_json::Value = serde_json::from_str(palette::PALETTES_JSON).unwrap();
    let names = |key: &str| -> Vec<String> {
        doc[key]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect()
    };
    assert_eq!(names("colorTokens"), ColorTokens::KEYS);
    assert_eq!(names("surfaceTokens"), SurfaceTokens::KEYS);

    for p in &set.palettes {
        for v in [&p.light, &p.dark] {
            assert_eq!(v.colors.entries().len(), 33, "{}", p.id);
            assert_eq!(v.surfaces.entries().len(), 17, "{}", p.id);
            assert!(v.radius > 0., "{}", p.id);
            // Colour tokens are opaque; a 0 alpha would render invisibly.
            for (name, color) in v.raw_colors.entries() {
                assert!(
                    (color.a - 1.).abs() < 1e-3,
                    "{}.{name} is translucent",
                    p.id
                );
            }
        }
        assert_eq!(p.preview.len(), 3);
    }
}

#[test]
fn unknown_palette_falls_back_to_conduit() {
    assert_eq!(palettes().get("no-such").id, "conduit");
    // The retired desktop-only palette too.
    assert_eq!(palettes().get("zai").id, "conduit");
    let t = ConduitTheme::new("no-such", false, DesignPrefs::default(), accent());
    assert_eq!(t.palette_id.as_ref(), "conduit");
}

#[test]
fn accessible_adjustments_are_applied() {
    let conduit = palettes().get("conduit");
    assert_eq!(conduit.light.adjusted, vec!["destructive".to_string()]);
    assert_ne!(
        conduit.light.colors.destructive,
        conduit.light.raw_colors.destructive
    );
    assert_eq!(
        palette::to_hex(conduit.light.colors.destructive),
        "#C33838FF",
        "matches the Dart accessibleColors output"
    );
}

#[test]
fn colour_round_trip() {
    for hex in ["#000000FF", "#FFFFFFFF", "#0D0D0D0D", "#BE2929FF"] {
        assert_eq!(palette::to_hex(palette::parse_color(hex).unwrap()), hex);
    }
    assert!(palette::parse_color("BE2929").is_none());
    assert!(palette::parse_color("#BE29").is_none());
}

/// Every pair the views use for body or control text meets WCAG AA (4.5:1),
/// in every palette and mode, and icon/hint colours meet 3:1.
#[test]
fn text_pairs_meet_wcag_aa() {
    let mut failures = vec![];
    for p in &palettes().palettes {
        for dark in [false, true] {
            for (policy, sidebar) in [
                (AccentPolicy::Mono, SidebarStyle::Material),
                (AccentPolicy::Mono, SidebarStyle::Surface),
                (AccentPolicy::System, SidebarStyle::Material),
                (AccentPolicy::System, SidebarStyle::Surface),
            ] {
                let system_accent = accent();
                let prefs = DesignPrefs {
                    accent: policy,
                    sidebar,
                    ..Default::default()
                };
                // The Mac's: only it draws a material sidebar (elsewhere the
                // Surface rows cover the solid one).
                let t = ConduitTheme::new_on(&p.id, dark, prefs, system_accent, true);
                let c = &t.colors;
                let s = &t.surfaces;
                let r = &t.roles;
                let mode = if dark { "dark" } else { "light" };
                let mut check = |name: &str, fg: Hsla, bg: Hsla, min: f32| {
                    let ratio = contrast_ratio(fg, bg);
                    if ratio + 1e-3 < min {
                        failures.push(format!(
                            "{} {mode} {policy:?} {sidebar:?} {}: {name} = {ratio:.2} < {min}",
                            p.id,
                            palette::to_hex(system_accent)
                        ));
                    }
                };
                for (layer, bg) in [
                    ("panel", s.panel),
                    ("window", s.window),
                    ("menu", s.menu),
                    ("card", c.card),
                ] {
                    check(&format!("text on {layer}"), r.text, bg, 4.5);
                    check(&format!("subtle on {layer}"), r.text_subtle, bg, 4.5);
                    check(&format!("faint on {layer}"), r.text_faint, bg, 3.0);
                }
                // The overlays' 11 pt labels and meta on their page fill.
                check(
                    "overlay caption on the page",
                    crate::views::overlays::overlay_caption(&t),
                    r.content,
                    4.5,
                );
                // Secondary text (dates, section headers, captions, tool
                // arguments) on everything it is drawn on.
                let raised = composite(r.raised, s.panel);
                for (layer, bg) in [
                    ("raised block", raised),
                    (
                        "table head or chip on raised",
                        composite(r.raised_hover, s.panel),
                    ),
                    ("menu row hover", composite(r.overlay_hover, s.menu)),
                    ("hovered row", composite(r.hover, s.panel)),
                    ("hovered raised row", composite(r.hover, raised)),
                ] {
                    check(&format!("subtle on {layer}"), r.text_subtle, bg, 4.5);
                }
                // The focus ring (SPEC #8E8E93, 2 pt) at 3:1 on what it is
                // drawn over and inside: the page and the window, the
                // sidebar's surface or material, and a selected row's wash
                // on each (a key list rings its selected row inside it).
                let ring = crate::views::focus::ring_color(&t);
                let mut ring_layers = vec![
                    ("page", r.content),
                    ("window", r.window),
                    ("sidebar", c.sidebar_background),
                ];
                if sidebar == SidebarStyle::Material {
                    ring_layers.push(("sidebar material", material_backdrop(dark)));
                }
                for (layer, bg) in ring_layers {
                    check(&format!("focus ring on {layer}"), ring, bg, 3.0);
                    check(
                        &format!("focus ring in a selected row on {layer}"),
                        ring,
                        composite(r.selected, bg),
                        3.0,
                    );
                    check(
                        &format!("focus ring in a selected sidebar row on {layer}"),
                        ring,
                        composite(r.selected_material, bg),
                        3.0,
                    );
                }
                check("text on sidebar", r.sidebar_text, c.sidebar_background, 4.5);
                let mut sidebar_layers = vec![("sidebar", c.sidebar_background)];
                if sidebar == SidebarStyle::Material {
                    sidebar_layers.push(("sidebar material", material_backdrop(dark)));
                }
                for (layer, bg) in sidebar_layers {
                    check(
                        &format!("subtle on {layer}"),
                        r.sidebar_text_subtle,
                        bg,
                        4.5,
                    );
                    check(
                        &format!("subtle on a hovered row on {layer}"),
                        r.sidebar_text_subtle,
                        composite(r.hover, bg),
                        4.5,
                    );
                    check(
                        &format!("subtle on a selected row on {layer}"),
                        r.selected_text_subtle,
                        composite(r.selected, bg),
                        4.5,
                    );
                    check(
                        &format!("text on a selected row on {layer}"),
                        r.sidebar_text,
                        composite(r.selected, bg),
                        4.5,
                    );
                    // A focused list's darker selection.
                    let key = crate::views::focus::selection_fill(&t, true);
                    let on_key = |c| crate::views::focus::on_selection(c, &t, true);
                    check(
                        &format!("subtle on a key list's selected row on {layer}"),
                        on_key(r.selected_text_subtle),
                        composite(key, bg),
                        4.5,
                    );
                    check(
                        &format!("text on a key list's selected row on {layer}"),
                        on_key(r.sidebar_text),
                        composite(key, bg),
                        4.5,
                    );
                }
                check(
                    "text on selected row",
                    r.text,
                    composite(r.selected, c.sidebar_background),
                    4.5,
                );
                check(
                    "text on hovered row",
                    r.text,
                    composite(r.hover, c.sidebar_background),
                    4.5,
                );
                check("text in bubble", r.text, r.bubble, 4.5);
                check(
                    "text on raised block",
                    r.text,
                    composite(r.raised, s.panel),
                    4.5,
                );
                check("primary button", r.primary_foreground, r.primary, 4.5);
                check("secondary button", r.secondary_foreground, r.secondary, 4.5);
                check("danger text", r.danger, s.panel, 4.5);
                for (on, fill) in [
                    ("a card", crate::views::primitives::group_tones(&t).0),
                    ("raised content", crate::views::kit::grouped_tones(&t).1),
                    ("a raised chip", crate::views::kit::on_raised_fill(&t)),
                    ("an attachment", c.card),
                ] {
                    check(&format!("danger text on {on}"), r.danger, fill, 4.5);
                }
                check("danger button", r.danger_foreground, r.danger_fill, 4.5);
                check("checked control", r.checked_foreground, r.checked, 3.0);
                check("link on panel", r.link, s.panel, 4.5);
                check("focus ring on panel", r.focus, s.panel, 1.5);
                // Lighter or darker, never greyer than the palette's readable red.
                if r.danger.s + 0.01 < c.destructive.s {
                    failures.push(format!("{} dark {dark}: danger is greyed", p.id));
                }
            }
        }
    }
    // The system accent is the user's choice: a bright one, which white
    // text and a light panel both fail on, still gives a readable checked
    // control and link.
    for p in &palettes().palettes {
        for dark in [false, true] {
            let prefs = DesignPrefs {
                accent: AccentPolicy::System,
                ..Default::default()
            };
            let t = ConduitTheme::new(&p.id, dark, prefs, rgb(0xFFCC00).into());
            let r = &t.roles;
            for (name, fg, bg, min) in [
                ("checked control", r.checked_foreground, r.checked, 3.0),
                ("link on panel", r.link, t.surfaces.panel, 4.5),
            ] {
                let ratio = contrast_ratio(fg, bg);
                if ratio + 1e-3 < min {
                    failures.push(format!(
                        "{} {} #FFCC00: {name} = {ratio:.2} < {min}",
                        p.id,
                        if dark { "dark" } else { "light" }
                    ));
                }
            }
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// Secondary text keeps the palette's hue and saturation: only its
/// lightness moves, and only as far as AA needs.
#[test]
fn secondary_text_keeps_the_palette_hue() {
    for p in &palettes().palettes {
        for dark in [false, true] {
            let t = ConduitTheme::new(&p.id, dark, DesignPrefs::default(), accent());
            let raw = t.surfaces.foreground_subtle;
            for (name, role) in [
                ("text_subtle", t.roles.text_subtle),
                ("sidebar_text_subtle", t.roles.sidebar_text_subtle),
                ("selected_text_subtle", t.roles.selected_text_subtle),
            ] {
                assert!(
                    (role.h - raw.h).abs() < 1e-4 && (role.s - raw.s).abs() < 1e-4,
                    "{} {dark}: {name} changed hue or saturation",
                    p.id
                );
                // Moved away from the page, never toward it.
                if dark {
                    assert!(role.l >= raw.l - 1e-4, "{} {name}", p.id);
                } else {
                    assert!(role.l <= raw.l + 1e-4, "{} {name}", p.id);
                }
            }
        }
    }
    // A grey that already reads is left alone.
    let fine: Hsla = rgb(0x555555).into();
    assert_eq!(
        legible_lightness(fine, &[rgb(0xffffff).into()], false, 4.5),
        fine
    );
}

/// The selection is clearly heavier than a hover, in every palette.
#[test]
fn selection_is_well_apart_from_hover() {
    for p in &palettes().palettes {
        for dark in [false, true] {
            let t = ConduitTheme::new(&p.id, dark, DesignPrefs::default(), accent());
            let r = t.roles;
            // The component sheet: hover 4% / 5%, selection 8% / 13%.
            assert!(
                r.selected.a >= 2. * r.hover.a,
                "{} {dark}: selected {} vs hover {}",
                p.id,
                r.selected.a,
                r.hover.a
            );
        }
    }
}

#[test]
fn accent_policy_only_moves_selection_and_focus() {
    let mono = ConduitTheme::new("conduit", false, DesignPrefs::default(), accent());
    let system = ConduitTheme::new(
        "conduit",
        false,
        DesignPrefs {
            accent: AccentPolicy::System,
            ..Default::default()
        },
        accent(),
    );
    assert_ne!(mono.roles.selected, system.roles.selected);
    assert_ne!(mono.roles.focus, system.roles.focus);
    assert_ne!(mono.roles.checked, system.roles.checked);
    // The strong colour (send, primary buttons) stays the palette's.
    assert_eq!(mono.roles.primary, system.roles.primary);
    assert_eq!(mono.roles.text, system.roles.text);
    assert_eq!(mono.roles.content, system.roles.content);
}

#[test]
fn sidebar_style_controls_the_sidebar_fill() {
    let material = ConduitTheme::new_on("conduit", true, DesignPrefs::default(), accent(), true);
    assert_eq!(material.roles.sidebar.a, 0.);
    // Off the Mac nothing shows through a material sidebar: it is solid.
    let elsewhere = ConduitTheme::new_on("conduit", true, DesignPrefs::default(), accent(), false);
    assert_eq!(elsewhere.roles.sidebar, elsewhere.colors.sidebar_background);
    let surface = ConduitTheme::new(
        "conduit",
        true,
        DesignPrefs {
            sidebar: SidebarStyle::Surface,
            ..Default::default()
        },
        accent(),
    );
    assert_eq!(surface.roles.sidebar, surface.colors.sidebar_background);
}

#[test]
fn density_sets_row_and_body_sizes() {
    // The redesign's default: body 15 / 1.5, rows 32, row titles 14,
    // controls 13, captions 12, micro 11, code 13.
    let standard = Metrics::for_density(Density::default());
    assert_eq!(
        (
            standard.row_height,
            standard.body,
            standard.leading,
            standard.row_title,
            standard.control,
            standard.small,
            standard.caption,
            standard.code,
            standard.section,
        ),
        (32., 15., 1.5, 14., 13., 12., 11., 13., 12.)
    );
    assert_eq!(standard.sidebar_width, 280.);
    // Comfortable: the phone's sizes (body and row titles 17, rows 44,
    // section headings 15).
    let comfortable = Metrics::for_density(Density::Comfortable);
    assert_eq!(
        (
            comfortable.row_height,
            comfortable.body,
            comfortable.row_title,
            comfortable.section,
        ),
        (44., 17., 17., 15.)
    );
    assert_eq!(
        (comfortable.leading, comfortable.sidebar_width),
        (1.29, 300.)
    );
}

#[test]
fn dark_raised_content_is_a_real_step_up_from_the_black_column() {
    let dark = ConduitTheme::new("conduit", true, DesignPrefs::default(), accent());
    let level = |c: Hsla| {
        let c: gpui_kit::Rgba = c.into();
        (
            (c.r * 255.).round(),
            (c.g * 255.).round(),
            (c.b * 255.).round(),
        )
    };
    // The column stays #000; code, tables, cards and the composer sit on
    // #181818 (inside #161616–#1C1C1C), a table head or chip on #232323.
    assert_eq!(level(dark.surfaces.panel), (0., 0., 0.));
    assert_eq!(
        level(composite(dark.roles.raised, dark.surfaces.panel)),
        (24., 24., 24.)
    );
    assert_eq!(level(dark.roles.raised_hover), (35., 35., 35.));
    assert_eq!(crate::views::kit::raised_fill(&dark), dark.roles.raised);
    // Light keeps the palette's own wash over white.
    let light = ConduitTheme::new("conduit", false, DesignPrefs::default(), accent());
    assert_eq!(light.roles.raised, light.surfaces.surface);
    assert_eq!(crate::views::kit::raised_fill(&light), light.surfaces.panel);
}

fn level(c: Hsla) -> (f32, f32, f32) {
    let c: gpui_kit::Rgba = c.into();
    (
        (c.r * 255.).round(),
        (c.g * 255.).round(),
        (c.b * 255.).round(),
    )
}

#[test]
fn dark_surfaces_are_one_neutral_ramp_around_the_black_column() {
    let t = ConduitTheme::new("conduit", true, DesignPrefs::default(), accent());
    let step = |n| level(dark_step(t.surfaces.panel, t.roles.text, n));
    assert_eq!(
        [step(0), step(1), step(2), step(3)],
        [
            (0., 0., 0.),
            (24., 24., 24.),
            (35., 35., 35.),
            (47., 47., 47.)
        ]
    );
    let r = &t.roles;
    let kit = crate::views::kit::grouped_tones(&t);
    // Every surface is one of the four steps: the column, Settings' and
    // the setup window's page and every window's backdrop on 0; what is
    // raised (the composer, cards, Settings' groups, menus) on 1; a field
    // or button on it on 2; tooltips and hovered fields on 3.
    for (name, c, n) in [
        ("content", r.content, 0),
        ("window", r.window, 0),
        ("grouped page", kit.0, 0),
        ("raised", r.raised, 1),
        ("grouped card", kit.1, 1),
        ("overlay", r.overlay, 1),
        ("raised fill", crate::views::kit::raised_fill(&t), 1),
        ("raised hover", r.raised_hover, 2),
        ("field", crate::views::kit::field_fill(&t), 2),
        ("on raised", crate::views::kit::on_raised_fill(&t), 2),
        ("overlay hover", r.overlay_hover, 3),
        ("field hover", crate::views::kit::field_fill_hover(&t), 3),
    ] {
        assert_eq!(level(c), step(n), "{name}");
    }
    // Neutral: no blue cast anywhere on the ramp.
    for n in 0..4 {
        let (red, green, blue) = step(n);
        assert!(red == green && green == blue, "step {n}");
    }
    // Light mode is untouched by it.
    let light = ConduitTheme::new("conduit", false, DesignPrefs::default(), accent());
    assert_eq!(light.roles.window, light.surfaces.window);
    assert_eq!(light.roles.overlay, light.surfaces.menu);
}

#[test]
fn off_controls_keep_a_three_to_one_edge_in_dark() {
    for p in &palettes().palettes {
        let t = ConduitTheme::new(&p.id, true, DesignPrefs::default(), accent());
        let s = &t.surfaces;
        let r = &t.roles;
        for (layer, bg) in [
            ("column", s.panel),
            ("raised card", composite(r.raised, s.panel)),
            ("field", composite(r.raised_hover, s.panel)),
        ] {
            let ratio = contrast_ratio(r.control_edge, bg);
            assert!(
                ratio + 1e-3 >= 3.0,
                "{} radio edge on {layer}: {ratio:.2}",
                p.id
            );
        }
    }
    // Conduit's dark radio ring is a mid grey now, not #3D3D3D (1.5:1).
    let t = ConduitTheme::new("conduit", true, DesignPrefs::default(), accent());
    assert!(level(t.roles.control_edge).0 >= 100.);
}

#[test]
fn settings_text_reads_on_its_dark_groups_and_fields() {
    for p in &palettes().palettes {
        let t = ConduitTheme::new(&p.id, true, DesignPrefs::default(), accent());
        let (page, card) = crate::views::kit::grouped_tones(&t);
        let field = composite(crate::views::kit::field_fill(&t), card);
        let r = &t.roles;
        for (layer, bg) in [("page", page), ("group", card), ("field", field)] {
            for (what, fg, min) in [
                ("text", r.text, 4.5),
                ("secondary", r.text_subtle, 4.5),
                ("placeholder", r.text_faint, 3.0),
            ] {
                let ratio = contrast_ratio(fg, bg);
                assert!(
                    ratio + 1e-3 >= min,
                    "{} {what} on {layer}: {ratio:.2}",
                    p.id
                );
            }
        }
    }
}

/// Every colour of highlighted code reads on its panel, on the page and in a
/// bubble. In the dark the highlighter's own do.
#[test]
fn every_colour_of_code_reads_on_its_panel() {
    use gpui_kit::component::highlighter::HighlightTheme;
    let names = [
        "attribute",
        "boolean",
        "comment",
        "constant",
        "constructor",
        "embedded",
        "function",
        "keyword",
        "link_text",
        "link_uri",
        "number",
        "property",
        "string",
        "string.escape",
        "string.special",
        "tag",
        "text.literal",
        "title",
        "type",
        "variable",
        "variable.special",
    ];
    let mut dim = vec![];
    for p in &palettes().palettes {
        for dark in [false, true] {
            let t = ConduitTheme::new(&p.id, dark, DesignPrefs::default(), accent());
            let kit = if dark {
                HighlightTheme::default_dark()
            } else {
                HighlightTheme::default_light()
            };
            for name in names {
                let Some(own) = kit.style.syntax.style(name).and_then(|s| s.color) else {
                    assert!(dark, "{name} has no colour in the light");
                    continue;
                };
                let color = t.code_color(own);
                assert!(!dark || color == own, "{} dark: {name} moved", p.id);
                for in_bubble in [false, true] {
                    let ratio = contrast_ratio(color, t.code_fill(in_bubble));
                    if ratio < 4.49 {
                        dim.push(format!("{} {dark} {in_bubble}: {name} {ratio:.2}", p.id));
                    }
                }
            }
        }
    }
    assert!(dim.is_empty(), "{dim:#?}");
}

/// A user's message reads as a bubble on the transcript in every palette,
/// light and dark, including one whose cards are the page's own colour, and so
/// does the panel of code, on the page and in the bubble.
#[test]
fn a_bubble_and_the_code_panel_stand_apart_from_their_ground() {
    let mut flat = vec![];
    for p in &palettes().palettes {
        for dark in [false, true] {
            let t = ConduitTheme::new(&p.id, dark, DesignPrefs::default(), accent());
            let (page, bubble) = (t.roles.content, t.roles.bubble);
            for (what, fill, ground) in [
                ("bubble", bubble, page),
                ("code", t.code_fill(false), page),
                ("code in a bubble", t.code_fill(true), bubble),
            ] {
                let ratio = contrast_ratio(fill, ground);
                if ratio < 1.05 {
                    flat.push(format!(
                        "{} {}: {what} {} on {} is {ratio:.3}:1",
                        p.id,
                        if dark { "dark" } else { "light" },
                        palette::to_hex(fill),
                        palette::to_hex(ground),
                    ));
                }
            }
        }
    }
    assert!(flat.is_empty(), "{flat:#?}");
}

#[test]
fn an_off_switch_track_stands_apart_from_its_knob() {
    let light = ConduitTheme::new("conduit", false, DesignPrefs::default(), accent());
    let card = crate::views::kit::grouped_tones(&light).1;
    let track = composite(crate::views::kit::switch_track(false, &light), card);
    // About System Settings' off track (#D1D1D1), not the old #E0E0E0.
    let (red, _, _) = level(track);
    assert!((205. ..=213.).contains(&red), "{:?}", level(track));
}

/// Off the Mac nothing shows through a material sidebar: it is solid, and
/// the Mac keeps what it asked for.
#[test]
fn off_the_mac_the_sidebar_is_solid() {
    let material = DesignPrefs {
        sidebar: SidebarStyle::Material,
        ..DesignPrefs::default()
    };
    assert_eq!(material.for_os(false).sidebar, SidebarStyle::Surface);
    assert_eq!(material.for_os(true).sidebar, SidebarStyle::Material);
    let surface = DesignPrefs {
        sidebar: SidebarStyle::Surface,
        ..DesignPrefs::default()
    };
    assert_eq!(surface.for_os(true), surface);
}

/// Windows' code font is Cascadia Mono where installed, else Consolas; the
/// UI keeps the system alias (Segoe UI). Linux takes fontconfig's families
/// when installed, else a desktop's usual ones, never a proportional face
/// for code.
#[test]
fn fonts_come_from_what_is_installed() {
    let installed = |names: &[&str]| names.iter().map(|n| n.to_string()).collect::<Vec<_>>();
    assert_eq!(
        fonts_for(&FontSystem::Windows, &installed(&["Segoe UI", "Consolas"])),
        (UI_FONT.to_string(), "Consolas".to_string())
    );
    assert_eq!(
        fonts_for(
            &FontSystem::Windows,
            &installed(&["Segoe UI", "Cascadia Mono", "Consolas"])
        )
        .1,
        "Cascadia Mono"
    );
    let gnome = FontSystem::Linux {
        sans: Some("Adwaita Sans".into()),
        mono: Some("Adwaita Mono".into()),
    };
    assert_eq!(
        fonts_for(&gnome, &installed(&["Adwaita Sans", "Adwaita Mono"])),
        ("Adwaita Sans".to_string(), "Adwaita Mono".to_string())
    );
    // fontconfig names a family that is not there: the next installed.
    let odd = FontSystem::Linux {
        sans: Some("Missing Sans".into()),
        mono: None,
    };
    assert_eq!(
        fonts_for(&odd, &installed(&["Noto Sans", "DejaVu Sans Mono"])),
        ("Noto Sans".to_string(), "DejaVu Sans Mono".to_string())
    );
    // No family on the lists: an installed one named as monospaced, else
    // the UI's; never one that isn't installed.
    assert_eq!(
        fonts_for(&odd, &installed(&["Noto Sans", "Fira Code"])).1,
        "Fira Code"
    );
    assert_eq!(
        fonts_for(&odd, &installed(&["Noto Sans", "Iosevka"])).1,
        "Iosevka"
    );
    // A name's whole words only: Monotype Corsiva is a script face.
    assert_eq!(
        fonts_for(
            &odd,
            &installed(&["Noto Sans", "Monotype Corsiva", "Fira Code"])
        )
        .1,
        "Fira Code"
    );
    // A joined word counts when it ends in Mono or starts with a code
    // family's name.
    for family in ["JetBrainsMono Nerd Font", "IosevkaTerm Nerd Font"] {
        assert_eq!(
            fonts_for(&odd, &installed(&["Noto Sans", family])).1,
            family
        );
    }
    assert_eq!(
        fonts_for(&odd, &installed(&["Noto Sans"])),
        ("Noto Sans".to_string(), "Noto Sans".to_string())
    );
    assert_eq!(
        fonts_for(&odd, &[]),
        (UI_FONT.to_string(), UI_FONT.to_string())
    );
    // Until resolved (the Mac), the system aliases.
    assert_eq!(mono_font(), MONO_FONT);
    assert_eq!(ui_font(), UI_FONT);
}

/// Switches, checkboxes and radios take the system accent on every OS
/// (the maintainer's answer 1; SPEC "Native controls": Windows' and
/// GNOME's switches are on in the accent too); everything else stays
/// monochrome.
#[test]
fn native_controls_take_the_system_accent_on_every_os() {
    let blue = accent();
    let white: Hsla = rgb(0xffffff).into();
    for dark in [false, true] {
        let mac = ConduitTheme::new_on("conduit", dark, DesignPrefs::default(), blue, true);
        let on = crate::views::kit::switch_track(true, &mac);
        assert_eq!(on, legible_fill(blue, white, 3.0), "dark {dark}");
        assert_eq!(mac.roles.control_accent_foreground, white);
        // The rest of the Mac app is untouched by the accent.
        let elsewhere = ConduitTheme::new_on("conduit", dark, DesignPrefs::default(), blue, false);
        assert_eq!(mac.roles.selected, elsewhere.roles.selected);
        assert_eq!(mac.roles.focus, elsewhere.roles.focus);
        assert_eq!(mac.roles.primary, elsewhere.roles.primary);
        assert_eq!(mac.roles.link, elsewhere.roles.link);
        assert_eq!(mac.roles.checked, elsewhere.roles.checked);
        // Off the Mac too, in the system accent.
        assert_eq!(
            crate::views::kit::switch_track(true, &elsewhere),
            legible_fill(blue, white, 3.0),
            "off the Mac, dark {dark}"
        );
        assert_eq!(elsewhere.roles.control_accent_foreground, white);
    }
}

/// A selected row's secondary text (a date, "Pinned", a count) reads at AA
/// on the selection wherever a list draws one: the sidebar's surface or
/// material, the page, the window and an overlay (the palette, a picker),
/// under any system accent, a pale or warm one too.
#[test]
fn a_selected_rows_secondary_text_reads_under_any_accent() {
    let mut failures = vec![];
    for p in &palettes().palettes {
        for dark in [false, true] {
            for sidebar in [SidebarStyle::Material, SidebarStyle::Surface] {
                for hex in [
                    DEFAULT_SYSTEM_ACCENT,
                    0xD8D8D8,
                    0xE0E0E0,
                    0x8C8C8C,
                    0xFFC600,
                    0xF7821B,
                ] {
                    for policy in [AccentPolicy::System, AccentPolicy::Mono] {
                        let prefs = DesignPrefs {
                            accent: policy,
                            sidebar,
                            ..Default::default()
                        };
                        let t = ConduitTheme::new_on(&p.id, dark, prefs, rgb(hex).into(), true);
                        let (c, r) = (&t.colors, &t.roles);
                        let mut sidebar_layers = vec![c.sidebar_background];
                        if sidebar == SidebarStyle::Material {
                            sidebar_layers.push(material_backdrop(dark));
                        }
                        let on = |fill: Hsla, layers: &[Hsla]| -> Vec<Hsla> {
                            layers.iter().map(|bg| composite(fill, *bg)).collect()
                        };
                        let selections = on(r.selected, &[r.content, r.window, r.overlay])
                            .into_iter()
                            .chain(on(r.selected, &sidebar_layers))
                            .chain(on(r.selected_material, &sidebar_layers));
                        for bg in selections {
                            let ratio = contrast_ratio(r.selected_text_subtle, bg);
                            if ratio + 1e-3 < 4.5 {
                                failures.push(format!(
                                    "{} {} {policy:?} {sidebar:?} {}: {ratio:.2} on {}",
                                    p.id,
                                    if dark { "dark" } else { "light" },
                                    palette::to_hex(rgb(hex).into()),
                                    palette::to_hex(bg),
                                ));
                            }
                        }
                    }
                }
            }
        }
    }
    assert!(
        failures.is_empty(),
        "{} below 4.5:1:\n{}",
        failures.len(),
        failures.join("\n")
    );
}
