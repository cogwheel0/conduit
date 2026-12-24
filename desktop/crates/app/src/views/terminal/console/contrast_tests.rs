use conduit_components::theme::{ConduitTheme, DesignPrefs, contrast_ratio};

use super::super::emulator::{Emulator, GridSize};
use super::*;

/// Text in every ANSI colour reads at WCAG AA (4.5:1) on what is
/// painted under it: every background a cell can have (the console's
/// own, and each ANSI colour set as a cell background, black on bright
/// green among them), and each of those under the selection, a Find
/// match and the current match. In light and dark, in every palette,
/// as the console paints the cell.
#[test]
fn ansi_text_meets_wcag_aa_on_every_cell_background() {
    let backgrounds: Vec<(String, String)> = std::iter::once(("default".into(), "49".into()))
        .chain((0..16).map(|b| {
            let code = if b < 8 { 40 + b } else { 100 + b - 8 };
            (format!("ANSI {b}"), code.to_string())
        }))
        .collect();
    let mut low = vec![];
    let ids: Vec<&str> = conduit_components::theme::palettes().ids().collect();
    assert!(ids.len() > 1, "{ids:?}");
    for (id, dark) in ids.iter().flat_map(|id| [(*id, false), (*id, true)]) {
        let t = ConduitTheme::new(id, dark, DesignPrefs::default(), gpui_kit::black());
        let p = palette(&t);
        let h = Highlights::of(&t);
        let fg = contrast_ratio(hsla(p.foreground), hsla(p.background));
        assert!(fg >= 4.5, "{id} dark={dark}: foreground {fg:.2}");
        let e = Emulator::new(GridSize {
            cols: 20,
            rows: backgrounds.len() + 1,
        });
        for (row, (_, bg)) in backgrounds.iter().enumerate() {
            for f in 0..16 {
                let fg = if f < 8 { 30 + f } else { 90 + f - 8 };
                e.feed(format!("\x1b[{};{}H\x1b[0;{fg};{bg}mX", row + 1, f + 1).as_bytes());
            }
        }
        let mut check = |cell: &CellView, case: &str, f: usize, name: &str| {
            let (text, under) = (cell_text(cell, &h), painted_background(cell, &h));
            let r = contrast_ratio(hsla(text), hsla(under));
            if r < 4.5 {
                low.push(format!(
                    "{id} dark={dark}: ANSI {f} on {name}{case}: {text:?} on {under:?} is {r:.2}:1"
                ));
            }
        };
        let frame = e.frame(&p, &[], None);
        for (row, (name, _)) in backgrounds.iter().enumerate() {
            for (f, cell) in frame.row(row).iter().take(16).enumerate() {
                check(cell, "", f, name);
                for (case, mark) in [
                    (", selected", 0),
                    (", a Find match", 1),
                    (", the current match", 2),
                ] {
                    let mut c = *cell;
                    c.style.selected = mark == 0;
                    c.style.matched = mark >= 1;
                    c.style.current = mark == 2;
                    check(&c, case, f, name);
                }
            }
        }
        // What the grid paints under each cell is what its text was
        // kept legible on: one fill per cell, neighbours merged only
        // when their fills are equal (a selection over a black cell
        // and a white one paints each its own).
        let mixed = Emulator::new(GridSize { cols: 8, rows: 2 });
        mixed.feed(b"\x1b[0;37;40mA\x1b[0;30;47mB\x1b[0;31;40mC\x1b[0;32;47mD\x1b[0mE");
        mixed.select_all();
        let painted = |frame: &Frame, label: &str, low: &mut Vec<String>| {
            for (row, col, cells, color) in fill_spans(frame, &h) {
                for at in col..col + cells {
                    let cell = frame.row(row)[at];
                    if painted_background(&cell, &h) != color {
                        low.push(format!("{id} dark={dark}: {label} ({row}, {at}) painted {color:?}, reckoned {:?}", painted_background(&cell, &h)));
                    }
                    let r = contrast_ratio(hsla(cell_text(&cell, &h)), hsla(color));
                    if cell.ch != ' ' && r < 4.5 {
                        low.push(format!(
                            "{id} dark={dark}: {label} ({row}, {at}) text on its fill is {r:.2}:1"
                        ));
                    }
                }
            }
            let covered: usize = fill_spans(frame, &h).iter().map(|s| s.2).sum();
            if covered != frame.size.cols * frame.size.rows {
                low.push(format!(
                    "{id} dark={dark}: {label} fills cover {covered} cells"
                ));
            }
        };
        let mut fills_low = vec![];
        painted(
            &mixed.frame(&p, &[], None),
            "selected mixed cells",
            &mut fills_low,
        );
        // A background the terminal sets (OSC 11) is the one painted
        // and reckoned against, under Find's highlight too.
        let set = Emulator::new(GridSize { cols: 8, rows: 2 });
        set.feed(b"\x1b]11;rgb:66/66/66\x1b\\found");
        let found_matches = set.search("found");
        let frame = set.frame(&p, &found_matches, Some(0));
        assert_eq!(
            frame.background,
            Rgb {
                r: 0x66,
                g: 0x66,
                b: 0x66
            },
            "{id} dark={dark}"
        );
        painted(&frame, "OSC 11 background, found", &mut fills_low);
        // The emulator marks them so: Find's matches, the current one,
        // and a selection over everything.
        let matches = e.search("x");
        assert_eq!(matches.len(), 16 * backgrounds.len(), "{id} dark={dark}");
        e.select_all();
        let found = e.frame(&p, &matches, Some(0));
        let first = found.row(0)[0].style;
        assert!(
            first.current && first.matched && first.selected,
            "{first:?}"
        );
        for (row, (name, _)) in backgrounds.iter().enumerate() {
            for (f, cell) in found.row(row).iter().take(16).enumerate() {
                assert!(
                    cell.style.matched,
                    "{id}: ANSI {f} on {name} not marked found"
                );
                check(cell, ", found and selected", f, name);
            }
        }
        low.extend(fills_low);
    }
    assert!(low.is_empty(), "{low:#?}");
}
