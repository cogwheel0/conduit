//! This computer's MCP servers rest while what can't go beside them is on.

use super::ComposerStore;

/// What can't go beside this computer's MCP servers
/// ([`conduit_protocol::ComposerOptions::mcp_rests_beside`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum McpRest {
    WebSearch,
    ImageGeneration,
}

impl ComposerStore {
    /// Why the MCP servers that were turned on rest. They stay picked, and go again once
    /// that is off.
    pub fn mcp_rest(&self) -> Option<McpRest> {
        let options = self.answered_options()?;
        let beside = |what: &str| options.mcp_rests_beside.iter().any(|it| it == what);
        if self.image_generation && beside("imageGeneration") {
            Some(McpRest::ImageGeneration)
        } else if self.web_search && beside("webSearch") {
            Some(McpRest::WebSearch)
        } else {
            None
        }
    }

    fn is_mcp_server(&self, id: &str) -> bool {
        self.answered_options()
            .is_some_and(|options| options.mcp_tools.iter().any(|tool| tool.id == id))
    }

    /// Whether MCP server `id` was turned on, and rests.
    pub fn mcp_server_rests(&self, id: &str) -> bool {
        self.mcp_rest().is_some() && self.tool_ids.contains(id) && self.is_mcp_server(id)
    }

    /// Turns MCP server `id` on, and off what it can't go beside: false where nothing of
    /// that is on, or `id` is no such server.
    pub(super) fn wakes_mcp_server(&mut self, id: &str) -> bool {
        if !self.is_mcp_server(id) || self.mcp_rest().is_none() {
            return false;
        }
        while let Some(rest) = self.mcp_rest() {
            match rest {
                McpRest::WebSearch => self.web_search = false,
                McpRest::ImageGeneration => self.image_generation = false,
            }
        }
        self.tool_ids.insert(id.to_string());
        true
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use conduit_protocol::{ComposerOptions, ModelList, ToolSummary, methods};
    use gpui_kit::{Entity, TestAppContext};

    use super::*;
    use crate::stores::composer::tests::{model, store};
    use crate::stores::rpc::fake::FakeDaemon;

    const OWLS: &str = "local_mcp:owls";

    /// A message box whose model A has what `beside` names beside the MCP server, and
    /// whose model B has nothing of the kind.
    fn with_server(beside: &[&str], cx: &mut TestAppContext) -> Entity<ComposerStore> {
        let daemon = FakeDaemon::new();
        let list = |selected: &str| ModelList {
            models: vec![model("a", "A"), model("b", "B")],
            selected_id: Some(selected.into()),
            ..Default::default()
        };
        daemon.returns::<methods::ModelsList>(list("a"));
        daemon.returns::<methods::ModelsSelect>(list("b"));
        let beside: Vec<String> = beside.iter().map(|it| it.to_string()).collect();
        daemon.on::<methods::ComposerOptions>(move |asked| {
            Ok(serde_json::to_value(ComposerOptions {
                web_search: true,
                image_generation: true,
                mcp_tools: vec![ToolSummary {
                    id: OWLS.into(),
                    name: "Owls".into(),
                    description: None,
                    device: false,
                    needs_sign_in: false,
                    signed_in: false,
                }],
                mcp_rests_beside: match asked["modelId"].as_str() {
                    Some("b") => vec![],
                    _ => beside.clone(),
                },
                ..Default::default()
            })
            .unwrap())
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store
    }

    /// Whether the server shows as on. A turn names it once it is picked: the service
    /// leaves it out where it rests beside the model that answers.
    fn goes(s: &ComposerStore) -> bool {
        let named = s.tool_ids.contains(OWLS);
        let owls = OWLS.to_string();
        assert_eq!(s.switches().tool_ids.contains(&owls), named);
        assert_eq!(s.turn_options(vec![]).tool_ids.contains(&owls), named);
        s.tools_on().contains(OWLS)
    }

    #[gpui_kit::test]
    fn a_server_rests_while_the_later_one_is_on(cx: &mut TestAppContext) {
        type Turn = fn(&mut ComposerStore, &mut gpui_kit::Context<ComposerStore>);
        for (what, rest, turn) in [
            (
                "webSearch",
                McpRest::WebSearch,
                ComposerStore::toggle_web_search as Turn,
            ),
            (
                "imageGeneration",
                McpRest::ImageGeneration,
                ComposerStore::toggle_image_generation,
            ),
        ] {
            let store = with_server(&["webSearch", "imageGeneration"], cx);
            store.update(cx, |s, cx| {
                s.toggle_tool(OWLS, cx);
                assert!(goes(s), "{what}");
                turn(s, cx);
                assert_eq!(s.mcp_rest(), Some(rest));
                assert!(!goes(s) && s.mcp_server_rests(OWLS), "{what}");
                turn(s, cx);
                assert!(goes(s) && !s.mcp_server_rests(OWLS), "{what}: it came back");

                // The server turned on last: the other goes off.
                turn(s, cx);
                s.toggle_tool(OWLS, cx);
                assert!(goes(s), "{what}");
                assert!(!s.web_search && !s.image_generation, "{what}");
                s.toggle_tool(OWLS, cx);
                assert!(!goes(s), "{what}");
                turn(s, cx);
                s.toggle_tool(OWLS, cx);
                assert!(
                    goes(s) && s.mcp_rest().is_none(),
                    "{what}: never picked before"
                );
            });
        }
    }

    #[gpui_kit::test]
    fn a_search_on_this_computer_goes_with_the_servers(cx: &mut TestAppContext) {
        let store = with_server(&["imageGeneration"], cx);
        store.update(cx, |s, cx| {
            s.toggle_web_search(cx);
            s.toggle_tool(OWLS, cx);
            assert!(goes(s) && s.web_search);
        });
    }

    /// It goes by the model: one that can do both has both.
    #[gpui_kit::test]
    fn another_model_has_the_server_go_again(cx: &mut TestAppContext) {
        let store = with_server(&["webSearch"], cx);
        store.update(cx, |s, cx| {
            s.toggle_tool(OWLS, cx);
            s.toggle_web_search(cx);
            assert!(!goes(s));
            s.select_model("b", cx);
            // B's options aren't here yet, and A's don't say what B can have.
            assert!(goes(s));
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(goes(s) && s.web_search));
    }
}
