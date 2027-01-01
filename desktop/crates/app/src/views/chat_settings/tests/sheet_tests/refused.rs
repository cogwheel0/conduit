//! What a Save of a chat's settings was refused for, in a window too low for them.

use conduit_protocol::{ChatSettingMode, ChatSettingsState, methods};
use gpui_kit::{TestAppContext, VisualTestContext, px, size};

use super::{bench, open, state};
use crate::views::sheet;
use crate::views::sheet::bench::{drawn, in_view};

/// Saved before the check of what was typed has answered: what the save was
/// refused for, in a window too low for the form.
#[gpui_kit::test]
fn a_refused_setting_comes_into_view(cx: &mut TestAppContext) {
    for (key, place) in [
        ("temperature", "field-refused"),
        ("reasoning_effort", "part-error"),
    ] {
        let (daemon, stores, vcx) = bench(cx);
        let with = |error: Option<&str>| {
            let mut all: serde_json::Value = serde_json::to_value(state("0.3")).unwrap();
            let mut fields = vec![serde_json::json!({
                "key": key, "kind": if key == "temperature" { "decimal" } else { "choice" },
                "mode": "custom", "text": "9", "choices": ["low", "high"],
            })];
            if let Some(error) = error {
                fields[0]["error"] = error.into();
            }
            for n in [
                "top_p",
                "top_k",
                "min_p",
                "frequency_penalty",
                "presence_penalty",
                "max_tokens",
                "seed",
            ] {
                fields.push(serde_json::json!({"key": n, "kind": "decimal", "mode": "inherit"}));
            }
            all["parameters"] = fields.into();
            all["saved"] = false.into();
            serde_json::from_value::<ChatSettingsState>(all).unwrap()
        };
        daemon.returns::<methods::ChatSettingsGet>(with(None));
        daemon.returns::<methods::ChatSettingsCheck>(with(Some("outOfRange")));
        daemon.returns::<methods::ChatSettingsSave>(with(Some("outOfRange")));
        let sheet = open(&stores, vcx);
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let vcx = VisualTestContext::from_window(window, vcx).into_mut();
        vcx.simulate_resize(size(px(600.), px(260.)));
        drawn(vcx);
        sheet.update_in(vcx, |s, window, cx| {
            s.set_edit(key, ChatSettingMode::Custom, "10".into(), cx);
            crate::views::sheet::scroll_to(1., cx);
            s.save(window, cx);
        });
        drawn(vcx);
        assert_eq!(daemon.calls::<methods::ChatSettingsSave>().len(), 1);
        assert!(in_view(place, vcx), "{key}");
        vcx.update(|_, cx| sheet::dismiss(cx));
    }
}
