//! What a channel is called in its pane while an edit of it is on its way, where the list
//! has no row of it.

use super::*;

/// A name and a description.
pub type Named = (String, Option<String>);

/// The edits under way.
#[derive(Default)]
pub(super) struct Naming {
    /// What the server was asked for and has not answered, oldest first.
    asked: Vec<Named>,
    /// What the channel is called as far as the server is known to have it.
    held: Option<Named>,
}

impl ChannelStore {
    fn called(&self) -> Option<Named> {
        let channel = &self.details.as_ref()?.channel;
        Some((channel.name.clone(), channel.description.clone()))
    }

    fn call(&mut self, named: Named, cx: &mut Context<Self>) {
        let Some(details) = self.details.as_mut() else {
            return;
        };
        let channel = &mut details.channel;
        // A direct message is titled by the people in it.
        if channel.title == channel.name {
            channel.title = named.0.clone();
        }
        (channel.name, channel.description) = named;
        cx.notify();
    }

    /// The server is asked to call the channel `named`: it is called so at once.
    pub fn name(&mut self, named: Named, cx: &mut Context<Self>) {
        let Some(now) = self.called() else {
            return;
        };
        if !self.naming.asked.contains(&now) {
            self.naming.held = Some(now);
        }
        self.naming.asked.push(named.clone());
        self.call(named, cx);
    }

    /// The server has answered for `named`. Refused, the channel is called as it is by then:
    /// as the last edit under way has it, or else as the server does. One that it is not
    /// called by any more changes nothing.
    pub fn named(&mut self, named: &Named, taken: bool, cx: &mut Context<Self>) {
        let naming = &mut self.naming;
        let Some(at) = naming.asked.iter().position(|asked| asked == named) else {
            return;
        };
        naming.asked.remove(at);
        if taken {
            naming.held = Some(named.clone());
            return;
        }
        let instead = naming.asked.last().or(naming.held.as_ref()).cloned();
        if let Some(instead) = instead
            && self.called().as_ref() == Some(named)
        {
            self.call(instead, cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::super::tests::{details, open};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A channel edited from its pane is called so at once. Refused, it is called as the
    /// server has it, never by another name that it was only asked for; or by a newer one.
    #[gpui_kit::test]
    fn a_name_the_server_refuses_goes_back_to_one_that_holds(cx: &mut TestAppContext) {
        const OWN: &str = "garden-club";
        let named = |name: &str| (name.to_string(), None);
        // The answers, in their order, and what it is called after each.
        for (what, answers) in [
            ("one refused", vec![("plots", false, OWN)]),
            (
                "both refused",
                vec![("plots", false, "beds"), ("beds", false, OWN)],
            ),
            (
                "both refused, the second first",
                vec![("beds", false, "plots"), ("plots", false, OWN)],
            ),
            (
                "the second refused",
                vec![("plots", true, "beds"), ("beds", false, "plots")],
            ),
            (
                "the first refused",
                vec![("plots", false, "beds"), ("beds", true, "beds")],
            ),
        ] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChannelsOpen>(details("c1"));
            let (store, _) = open(&daemon, cx);
            cx.run_until_parked();
            let shown = |cx: &mut TestAppContext| {
                store.read_with(cx, |s, _| {
                    let channel = &s.details.as_ref().unwrap().channel;
                    assert_eq!(channel.title, channel.name);
                    channel.name.clone()
                })
            };
            assert_eq!(shown(cx), OWN);
            for name in ["plots", "beds"].into_iter().take(answers.len()) {
                store.update(cx, |s, cx| s.name(named(name), cx));
                assert_eq!(shown(cx), name, "{what}");
            }
            for (name, taken, now) in answers {
                store.update(cx, |s, cx| s.named(&named(name), taken, cx));
                assert_eq!(shown(cx), now, "{what}: {name}");
            }

            // The server says something newer meanwhile.
            store.update(cx, |s, cx| s.name(named("sheds"), cx));
            store.update(cx, |s, _| {
                let channel = &mut s.details.as_mut().unwrap().channel;
                (channel.name, channel.title) = ("orchard".into(), "orchard".into());
            });
            store.update(cx, |s, cx| s.named(&named("sheds"), false, cx));
            assert_eq!(shown(cx), "orchard", "{what}");
        }
    }
}
