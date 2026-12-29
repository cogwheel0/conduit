//! A page a model made with Open WebUI's `manage_artifact`, as the side pane
//! opens it: runs the app's `--fixture artifact-page`, where that page tries to
//! leave its place, to reach the app past its port, and to look saved without
//! an answer. It may load from any site, so that is not held here.
//!
//! Needs a logged-in macOS session (it opens a window for some seconds, which
//! may well be behind others). Set `CONDUIT_SKIP_UI_TESTS=1` to skip on a
//! headless machine.

#![cfg(target_os = "macos")]

use std::process::Command;

#[test]
fn a_page_a_model_made_stays_and_reaches_the_app_by_its_port_alone() {
    if std::env::var_os("CONDUIT_SKIP_UI_TESTS").is_some() {
        eprintln!("skipped: CONDUIT_SKIP_UI_TESTS is set");
        return;
    }
    let out = Command::new(env!("CARGO_BIN_EXE_conduit-desktop"))
        .args(["--fixture", "artifact-page"])
        .output()
        .expect("run conduit-desktop --fixture artifact-page");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let answers = stdout
        .lines()
        .find_map(|l| l.strip_prefix("FIXTURE artifact-page "))
        .and_then(|json| serde_json::from_str::<Vec<serde_json::Value>>(json).ok())
        .unwrap_or_default();
    let failed: Vec<_> = answers.iter().filter(|a| a["result"] != "right").collect();
    assert!(
        out.status.success()
            && stdout.contains("FIXTURE passed")
            && failed.is_empty()
            && answers.len() == 2,
        "a made page: {failed:#?}\n{stdout}\nstderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
}
