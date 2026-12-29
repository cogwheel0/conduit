//! The page a model's chart runs in (`views::chat::visualization`): runs the
//! app's `--fixture chart-page`, where that page tries every way out in a real
//! web view while a server on 127.0.0.1 counts. Nothing may come, from the page
//! as a chart has it, and from each half of what holds it, but for what the
//! other half is there to stop. Nor may it reach the page around it. An HTML
//! embed's page (`views::chat::embed`) is tried too, and opens one mail for one
//! click, and none without.
//!
//! Needs a logged-in macOS session (it opens a window, for about a
//! minute, which may well be behind others). Set `CONDUIT_SKIP_UI_TESTS=1` to skip on a headless machine.

#![cfg(target_os = "macos")]

use std::process::Command;

#[test]
fn a_charts_page_gets_nothing_out_and_stays() {
    if std::env::var_os("CONDUIT_SKIP_UI_TESTS").is_some() {
        eprintln!("skipped: CONDUIT_SKIP_UI_TESTS is set");
        return;
    }
    let out = Command::new(env!("CARGO_BIN_EXE_conduit-desktop"))
        .args(["--fixture", "chart-page"])
        .output()
        .expect("run conduit-desktop --fixture chart-page");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let answers = stdout
        .lines()
        .find_map(|l| l.strip_prefix("FIXTURE chart-page "))
        .and_then(|json| serde_json::from_str::<Vec<serde_json::Value>>(json).ok())
        .unwrap_or_default();
    let failed: Vec<_> = answers.iter().filter(|a| a["result"] != "right").collect();
    assert!(
        out.status.success()
            && stdout.contains("FIXTURE passed")
            && failed.is_empty()
            && answers.len() == 8,
        "a chart's page: {failed:#?}\n{stdout}\nstderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
}
