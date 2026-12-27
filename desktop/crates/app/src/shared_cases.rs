//! The core's shared case files (`packages/conduit_core/test/fixtures/`), as
//! the desktop's tests read them. A rule every UI must agree on is decided
//! in the core; where the desktop keeps a copy of one, its test runs the
//! core's cases against the copy (`AGENTS.md`, "One answer for every UI").
//!
//! [`cases`] reads a file; [`Case::take`] hands a test the fields it
//! understands and fails on one it does not, so a column added to a file is
//! noticed rather than skipped. [`verdict`] holds a rule to every case: each
//! passes, except those named in its table of expected differences (a
//! difference between the desktop and the phone, awaiting the maintainer),
//! which must still differ, so the table cannot go stale.

use std::collections::BTreeSet;
use std::path::PathBuf;

use serde_json::{Map, Value};

/// The core's fixtures folder, from this crate up to the repository.
fn fixtures() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../packages/conduit_core/test/fixtures")
}

/// The whole of case file `name` (a path under the fixtures folder).
pub fn file(name: &str) -> Value {
    let path = fixtures().join(name);
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| {
        panic!(
            "the core's case file {} could not be read ({e}): the desktop's \
             copy of its rule is held to it",
            path.display()
        )
    });
    serde_json::from_str(&text)
        .unwrap_or_else(|e| panic!("the core's case file {name} is not JSON: {e}"))
}

/// The cases of `name` under `key` (`cases` in most files).
pub fn cases_at(name: &str, key: &str) -> Vec<Case> {
    let value = file(name);
    let list = value
        .get(key)
        .and_then(Value::as_array)
        .unwrap_or_else(|| panic!("{name} has no `{key}` list"));
    assert!(!list.is_empty(), "{name}'s `{key}` is empty");
    list.iter()
        .map(|c| {
            let fields = c
                .as_object()
                .unwrap_or_else(|| panic!("a case in {name} is not an object"))
                .clone();
            let name = fields
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or_else(|| panic!("a case in {name} has no name"))
                .to_string();
            Case { name, fields }
        })
        .collect()
}

/// The cases of `name`.
pub fn cases(name: &str) -> Vec<Case> {
    cases_at(name, "cases")
}

/// One case of a file.
pub struct Case {
    pub name: String,
    fields: Map<String, Value>,
}

impl Case {
    /// The case's fields, after checking that each is one of `known` (with
    /// `name`), so a field this test does not read fails it.
    pub fn take(&self, known: &[&str]) -> &Map<String, Value> {
        let unknown: Vec<&String> = self
            .fields
            .keys()
            .filter(|k| k.as_str() != "name" && !known.contains(&k.as_str()))
            .collect();
        assert!(
            unknown.is_empty(),
            "case {:?} has fields this test does not read: {unknown:?}. The \
             core's file grew a column: teach the test what it means",
            self.name
        );
        &self.fields
    }
}

/// Checks a rule's results, one per case (`Err` says how the desktop
/// differs), against `expected`: the cases on which the desktop is known to
/// differ from the core, by name, each with why. Every other case must pass,
/// and every listed one must still fail, name a case of the file, and be
/// listed once.
pub fn verdict(file: &str, results: Vec<(String, Result<(), String>)>, expected: &[(&str, &str)]) {
    let names: BTreeSet<&str> = results.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(
        names.len(),
        results.len(),
        "{file} has two cases of one name"
    );
    let mut listed = BTreeSet::new();
    let mut problems = vec![];
    for (name, _) in expected {
        if !listed.insert(*name) {
            problems.push(format!("{name:?} is listed twice"));
        }
        if !names.contains(name) {
            problems.push(format!(
                "{name:?} is listed as a difference but {file} has no such case"
            ));
        }
    }
    for (name, result) in &results {
        match (result, listed.contains(name.as_str())) {
            (Ok(()), false) | (Err(_), true) => {}
            (Err(why), false) => problems.push(format!("{name:?} fails: {why}")),
            (Ok(()), true) => problems.push(format!(
                "{name:?} now passes: take it out of the expected differences \
                 (and its row out of docs/parity/desktop.md)"
            )),
        }
    }
    assert!(
        problems.is_empty(),
        "{file}, against the desktop's copy of its rule:\n  {}",
        problems.join("\n  ")
    );
}

/// `Ok` when `got` is `want`, else both, for [`verdict`].
pub fn same<T: PartialEq + std::fmt::Debug>(got: T, want: T) -> Result<(), String> {
    if got == want {
        Ok(())
    } else {
        Err(format!("the desktop gives {got:?}, the core {want:?}"))
    }
}

/// `field` of `case` as a string, or `None` when absent or null.
pub fn str_at<'a>(case: &'a Map<String, Value>, field: &str) -> Option<&'a str> {
    case.get(field).and_then(Value::as_str)
}

/// `field` of `case` as a bool, `default` when absent.
pub fn bool_at(case: &Map<String, Value>, field: &str, default: bool) -> bool {
    case.get(field).and_then(Value::as_bool).unwrap_or(default)
}

/// `field` of `case` as a list of strings (empty when absent).
pub fn strings_at(case: &Map<String, Value>, field: &str) -> Vec<String> {
    case.get(field)
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .map(|v| v.as_str().expect("a string").to_string())
                .collect()
        })
        .unwrap_or_default()
}

/// Rules whose desktop copy lives in a file another open pull request is
/// editing: their shared cases run here instead.
#[cfg(test)]
mod rules {
    use super::*;

    /// Cases on which the desktop names an answer's model differently from
    /// the core, each with its row in
    /// docs/parity/desktop.md.
    const MODEL_NAME_DIFFERENCES: &[(&str, &str)] = &[
        (
            "Open WebUI: an id is trimmed before it is looked up",
            "the desktop looks the id up as stored, spaces and all, and shows it so; \
             the core trims it first. Its row is in docs/parity/desktop.md",
        ),
        (
            "Open WebUI: a listed model named after its id loses the provider prefix",
            "the desktop shows the listed name as it is (openai/gpt-5-mini); the core \
             drops the provider prefix of a name that is the id. Its row is in docs/parity/desktop.md",
        ),
        (
            "Open WebUI: a model no longer listed shows its id without the provider prefix",
            "the desktop shows an unlisted id as it is (anthropic/claude-x); the core \
             drops the provider prefix. Its row is in docs/parity/desktop.md",
        ),
        (
            "Open WebUI: a coding agent's reply names the agent, over any stored name",
            "the desktop names a coding agent from ModelList.agentNames, which the \
             daemon fills and this case's list has none of, so it falls back to the \
             stored name; the core names it from its id. Its row is in docs/parity/desktop.md",
        ),
        (
            "kept odd case: an id that is also another model's name matches the model listed later",
            "the desktop matches the id (Bee); the core's kept odd case matches the \
             later model named b. Its row is in docs/parity/desktop.md",
        ),
        (
            "Direct through Open WebUI: the server's id for a trusted connection names the device's model, not a server model of the same id",
            "the desktop shows the server's model of that id (Server Qwen); the core \
             names the device's Direct model (lab.Qwen). Its row is in docs/parity/desktop.md",
        ),
        (
            "Hermes: a bot chat's answer shows the bot's title and matches no model",
            "the desktop's answer header has no bot title and names the model (GPT-4o); \
             the core shows the bot's title. Its row is in docs/parity/desktop.md",
        ),
    ];

    /// The core's shared cases (`transcript/model_names.json`, the core's
    /// `transcriptRowModelPresentation`) against the desktop's
    /// [`answer_model_name`](crate::stores::composer::answer_model_name),
    /// as an answer's header calls it: the message's model, its stored name
    /// as the fallback, nothing without a model. The matched model's id is
    /// not covered: the desktop's rule gives only the name.
    #[test]
    fn the_core_shared_model_name_cases() {
        use base64::Engine as _;
        use conduit_protocol::{ModelList, ModelSummary};

        let all = file("transcript/model_names.json");
        let model = |id: String, name: &str| -> ModelSummary {
            serde_json::from_value(serde_json::json!({"id": id, "name": name})).unwrap()
        };
        // The Direct models first, in profile order, as the core mints them;
        // then the server's.
        let mut models = vec![];
        for profile in all["directProfiles"].as_array().unwrap() {
            let p = profile["id"].as_str().unwrap();
            for m in profile["models"].as_array().unwrap() {
                let raw = m["id"].as_str().unwrap();
                let id = format!(
                    "direct:{p}:{}",
                    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw)
                );
                models.push(model(id, m["name"].as_str().unwrap()));
            }
        }
        for m in all["models"].as_array().unwrap() {
            models.push(model(
                m["id"].as_str().unwrap().into(),
                m["name"].as_str().unwrap(),
            ));
        }
        let list: ModelList =
            serde_json::from_value(serde_json::json!({ "models": models })).unwrap();
        let results = cases("transcript/model_names.json")
            .iter()
            .map(|case| {
                let f = case.take(&["message", "modelsLoaded", "botTitle", "expected"]);
                let message = f["message"].as_object().unwrap();
                let fallback = message.get("metadata").and_then(|m| {
                    m.get("modelName")
                        .or_else(|| m.get("model_name"))
                        .and_then(Value::as_str)
                });
                let loaded = bool_at(f, "modelsLoaded", true);
                let got = str_at(message, "model").map(|id| {
                    crate::stores::composer::answer_model_name(
                        loaded.then_some(&list),
                        id,
                        fallback,
                    )
                });
                let want = str_at(&f["expected"].as_object().unwrap().clone(), "displayName")
                    .map(str::to_string);
                (case.name.clone(), same(got, want))
            })
            .collect();
        verdict(
            "transcript/model_names.json",
            results,
            MODEL_NAME_DIFFERENCES,
        );
    }

    /// The core's shared cases (`hermes_connection_summary.json`) against
    /// the desktop's Settings › Hermes summary line
    /// (`settings::hermes::connection_summary`): its kind and host. Whether
    /// the credentials travel unencrypted is the daemon's answer
    /// (`HermesConnectionDto.plainHttp`), given to it here as the case says.
    #[test]
    fn the_core_shared_connection_summary_cases() {
        use conduit_protocol::HermesConnectionDto;

        let l = crate::l10n::L10n::new("en");
        let results = cases("hermes_connection_summary.json")
            .iter()
            .map(|case| {
                let f = case.take(&["baseUrl", "mode", "desktopGateway", "host", "plainHttp"]);
                let plain = bool_at(f, "plainHttp", false);
                let c: HermesConnectionDto = serde_json::from_value(serde_json::json!({
                    "id": "c1",
                    "name": "",
                    "baseUrl": str_at(f, "baseUrl").unwrap(),
                    "mode": str_at(f, "mode").unwrap(),
                    "plainHttp": plain,
                }))
                .unwrap();
                let mut want = vec![if bool_at(f, "desktopGateway", false) {
                    l.hermes_desktop_gateway()
                } else {
                    l.desktop_hermes_mode_api()
                }];
                let host = str_at(f, "host").unwrap();
                if !host.is_empty() {
                    want.push(host.to_string());
                }
                if plain {
                    want.push(l.hermes_not_encrypted());
                }
                (
                    case.name.clone(),
                    same(
                        crate::views::settings::hermes::connection_summary(&c, &l),
                        want.join(" \u{b7} "),
                    ),
                )
            })
            .collect();
        verdict("hermes_connection_summary.json", results, &[]);
    }

    /// The core's shared cases (`reading_direction.json`, the core's
    /// `readsRightToLeft`) against the transcript's
    /// [`first_letter_right_to_left`](crate::views::chat::rows::first_letter_right_to_left).
    #[test]
    fn the_core_shared_reading_direction_cases() {
        let results = cases("reading_direction.json")
            .iter()
            .map(|case| {
                let f = case.take(&["text", "rightToLeft"]);
                let got = crate::views::chat::rows::first_letter_right_to_left(
                    str_at(f, "text").unwrap(),
                );
                (case.name.clone(), same(got, f["rightToLeft"].as_bool()))
            })
            .collect();
        verdict("reading_direction.json", results, &[]);
    }

    /// The core's shared cases (`dictation_auto_send.json`, the core's
    /// `sendsDictation`) against the message box's
    /// [`sends_dictation`](crate::views::chat::composer::sends_dictation).
    #[test]
    fn the_core_shared_dictation_auto_send_cases() {
        let results = cases("dictation_auto_send.json")
            .iter()
            .map(|case| {
                let f = case.take(&["base", "text", "cancelled", "autoSend", "sends"]);
                let got = crate::views::chat::composer::sends_dictation(
                    str_at(f, "base"),
                    str_at(f, "text").unwrap(),
                    bool_at(f, "cancelled", false),
                    bool_at(f, "autoSend", false),
                );
                (case.name.clone(), same(got, bool_at(f, "sends", false)))
            })
            .collect();
        verdict("dictation_auto_send.json", results, &[]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn results(outcomes: &[(&str, bool)]) -> Vec<(String, Result<(), String>)> {
        outcomes
            .iter()
            .map(|(n, ok)| {
                (
                    n.to_string(),
                    if *ok { Ok(()) } else { Err("differs".into()) },
                )
            })
            .collect()
    }

    #[test]
    fn a_listed_difference_that_still_differs_passes() {
        verdict(
            "f",
            results(&[("a", true), ("b", false)]),
            &[("b", "awaiting the maintainer")],
        );
    }

    #[test]
    #[should_panic(expected = "now passes")]
    fn a_listed_difference_that_passes_fails() {
        verdict("f", results(&[("a", true)]), &[("a", "why")]);
    }

    #[test]
    #[should_panic(expected = "\"b\" fails")]
    fn an_unlisted_failure_fails() {
        verdict("f", results(&[("a", true), ("b", false)]), &[]);
    }

    #[test]
    #[should_panic(expected = "has no such case")]
    fn a_listed_case_the_file_lacks_fails() {
        verdict("f", results(&[("a", true)]), &[("gone", "why")]);
    }

    #[test]
    #[should_panic(expected = "does not read")]
    fn an_unknown_field_fails() {
        let case = Case {
            name: "c".into(),
            fields: serde_json::from_str(r#"{"name":"c","new":1}"#).unwrap(),
        };
        case.take(&[]);
    }

    #[test]
    #[should_panic(expected = "could not be read")]
    fn a_missing_file_fails() {
        file("no_such_file.json");
    }
}
