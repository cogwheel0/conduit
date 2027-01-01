//! How a search of the models compares texts: case and accents make no
//! difference, as in the core (`foldForSearch`) and on the iPhone.

use unicode_normalization::UnicodeNormalization;

/// `text` as a search compares it. A letter that Unicode takes apart into one
/// and accents is that one; a letter of its own (`ø`, `ł`) stays.
pub(crate) fn fold(text: &str) -> String {
    let accent = |c: &char| ('\u{300}'..='\u{36f}').contains(c);
    let mut folded = String::with_capacity(text.len());
    for letter in text.to_lowercase().chars() {
        match letter {
            _ if letter.is_ascii() => folded.push(letter),
            _ if accent(&letter) => {}
            'ß' => folded.push_str("ss"),
            'ς' => folded.push('σ'),
            _ => {
                let mut parts = std::iter::once(letter).nfd();
                let plain = parts.next().unwrap_or(letter);
                let mut marks = parts.peekable();
                // Taken apart otherwise, as Korean is, or only another sign
                // for the same, or a sign with a stroke, it is no accented one.
                let accented =
                    plain.is_alphabetic() && marks.peek().is_some() && marks.all(|c| accent(&c));
                folded.push(if accented { plain } else { letter });
            }
        }
    }
    folded
}

#[cfg(test)]
mod tests {
    use conduit_protocol::ModelSummary;

    use super::super::match_models;
    use super::fold;
    use crate::shared_cases::{cases, file, same, str_at, strings_at, verdict};

    const FILE: &str = "more_models_search.json";

    #[test]
    fn the_models_are_found_by_the_shared_cases() {
        let models: Vec<ModelSummary> = file(FILE)["models"]
            .as_array()
            .expect("models")
            .iter()
            .map(|model| {
                // The line under a name here; a model has no tags on the Mac.
                let line = [&model["subtitle"], &model["tags"][0]]
                    .map(|text| text.as_str().unwrap_or_default())
                    .join(" ");
                serde_json::from_value(serde_json::json!({
                    "id": model["id"], "name": model["name"], "connection": line,
                }))
                .expect("a model")
            })
            .collect();
        let l10n = crate::l10n::L10n::new("en");
        let results = cases(FILE)
            .iter()
            .filter_map(|case| {
                let fields = case.take(&["query", "expected"]);
                let query = str_at(fields, "query").expect("a query").trim();
                // Without a search the picker has its sections.
                if query.is_empty() {
                    return None;
                }
                let mut found: Vec<String> = match_models(query, &models, usize::MAX, &l10n)
                    .iter()
                    .map(|model| model.id.clone())
                    .collect();
                // The best come first here, not in the list's order.
                let place = |id: &String| models.iter().position(|model| model.id == *id);
                found.sort_by_key(place);
                Some((
                    case.name.clone(),
                    same(found, strings_at(fields, "expected")),
                ))
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    #[test]
    fn every_letter_with_accents_is_the_one_it_is() {
        let shared = file(FILE);
        let letters = shared["letters"].as_object().expect("letters");
        assert!(!letters.is_empty());
        for (plain, accented) in letters {
            for letter in accented.as_str().expect("letters").chars() {
                let letter = letter.to_string();
                let capital = letter.to_uppercase();
                assert_eq!(fold(&letter), fold(plain), "{letter}");
                // Not of a long s, whose capital is that of any s.
                if capital.to_lowercase() == letter {
                    assert_eq!(fold(&capital), fold(plain), "{capital}");
                }
            }
        }
        let stays = shared["stays"].as_object().expect("signs that stay");
        assert!(!stays.is_empty());
        for sign in stays.values() {
            let sign = sign.as_str().expect("a sign");
            assert_eq!(fold(sign), sign);
        }
        // Not of these alphabets, taken apart or not.
        for other in ["한국어", "が", "नमस्ते"] {
            assert_eq!(fold(other), other);
        }
    }
}
