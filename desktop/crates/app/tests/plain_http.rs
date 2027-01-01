//! Plain http in the app's web views (`shell::web_gate`): runs the app's `--fixture
//! plain-http`, where a sign-in window's loads it, and a page that a model, a tool or a
//! server wrote loads none of it, neither a page nor a part of one.
//!
//! Needs a logged-in macOS session (it opens a window for some seconds, which
//! may well be behind others). Set `CONDUIT_SKIP_UI_TESTS=1` to skip on a
//! headless machine.

#![cfg(target_os = "macos")]

use std::process::Command;

#[test]
fn plain_http_loads_in_a_sign_in_window_alone() {
    if std::env::var_os("CONDUIT_SKIP_UI_TESTS").is_some() {
        eprintln!("skipped: CONDUIT_SKIP_UI_TESTS is set");
        return;
    }
    let out = Command::new(env!("CARGO_BIN_EXE_conduit-desktop"))
        .args(["--fixture", "plain-http"])
        .output()
        .expect("run conduit-desktop --fixture plain-http");
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        out.status.success() && stdout.contains("FIXTURE passed"),
        "plain http: {stdout}\nstderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
}
