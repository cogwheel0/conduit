//! What a gateway answered is told under its own connection alone.

use conduit_protocol::{HermesMcpCatalogEntryDto, methods};
use gpui_kit::{App, TestAppContext, VisualTestContext, Window};
use serde_json::json;

use crate::stores::Stores;
use crate::stores::rpc::fake::{FakeDaemon, Hold};
use crate::views::settings::hermes::{CATALOG_MENU, MCP_MENU, choose};
use crate::views::sheet::bench::{LEAVING, bench, wrongly_told};
use crate::views::{hermes_connection, hermes_job, hermes_rooms, hermes_sign_in, panes, sheet};

type Press = fn(&FakeDaemon, &Stores, &mut VisualTestContext) -> Hold;

/// `call` held, and pressed. Where the daemon was given no answer it is refused.
fn held<M: conduit_protocol::RpcMethod>(
    daemon: &FakeDaemon,
    vcx: &mut VisualTestContext,
    press: impl FnOnce(&mut Window, &mut App),
) -> Hold {
    let answer = daemon.hold::<M>();
    vcx.update(press);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<M>().len(), 1, "asked");
    answer
}

fn seeds() -> HermesMcpCatalogEntryDto {
    serde_json::from_value(json!({"name": "seeds"})).unwrap()
}

fn picks_seeds(daemon: &FakeDaemon, stores: &Stores, vcx: &mut VisualTestContext) -> Hold {
    stores.hermes_admin.update(vcx, |a, _| {
        let asked = a.ask_catalog();
        assert!(a.take_catalog(&asked, vec![seeds()]));
    });
    held::<methods::HermesMcpAddFromCatalog>(daemon, vcx, |window, cx| {
        choose(stores, CATALOG_MENU, "seeds", window, cx)
    })
}

const PRESSES: [(&str, Press); 19] = [
    ("a toolset", |d, s, vcx| {
        held::<methods::HermesToolsetsSet>(d, vcx, |_, cx| {
            (s.hermes_admin).update(cx, |a, cx| a.set_toolset(s, "web", true, cx))
        })
    }),
    ("a server's switch", |d, s, vcx| {
        held::<methods::HermesMcpSetEnabled>(d, vcx, |_, cx| {
            (s.hermes_admin).update(cx, |a, cx| a.set_mcp_enabled(s, "seeds", true, cx))
        })
    }),
    ("a job's switch", |d, s, vcx| {
        held::<methods::HermesSetJobEnabled>(d, vcx, |_, cx| {
            (s.hermes_admin).update(cx, |a, cx| a.set_job_enabled(s, "j1", true, cx))
        })
    }),
    ("the skills read again", |d, s, vcx| {
        held::<methods::HermesSkillsReload>(d, vcx, |_, cx| {
            (s.hermes_admin).update(cx, |a, cx| a.reload_skills(s, cx))
        })
    }),
    ("a server that stays", |d, s, vcx| {
        held::<methods::HermesMcpRemove>(d, vcx, |window, cx| {
            choose(s, MCP_MENU, "remove:seeds", window, cx)
        })
    }),
    ("a server removed, the chats not told", |d, s, vcx| {
        let mut e = conduit_daemon::protocol::error("server.error", "");
        e.args.insert("reason".into(), "mcpNotReloaded".into());
        d.once::<methods::HermesMcpRemove>(Err(e));
        held::<methods::HermesMcpRemove>(d, vcx, |window, cx| {
            choose(s, MCP_MENU, "remove:seeds", window, cx)
        })
    }),
    ("a server tested", |d, s, vcx| {
        held::<methods::HermesMcpTest>(d, vcx, |window, cx| {
            choose(s, MCP_MENU, "test:seeds", window, cx)
        })
    }),
    ("a server's sign-in", |d, s, vcx| {
        held::<methods::HermesMcpAuthenticate>(d, vcx, |window, cx| {
            choose(s, MCP_MENU, "signIn:seeds", window, cx)
        })
    }),
    ("the catalog", |d, s, vcx| {
        held::<methods::HermesMcpCatalog>(d, vcx, |window, cx| {
            choose(s, CATALOG_MENU, "seeds", window, cx)
        })
    }),
    ("an empty catalog", |d, s, vcx| {
        d.returns::<methods::HermesMcpCatalog>(Default::default());
        held::<methods::HermesMcpCatalog>(d, vcx, |window, cx| {
            choose(s, CATALOG_MENU, "seeds", window, cx)
        })
    }),
    ("a server not added", picks_seeds),
    ("a server added", |d, s, vcx| {
        let added = json!({"servers": {"available": true}});
        d.returns::<methods::HermesMcpAddFromCatalog>(serde_json::from_value(added).unwrap());
        picks_seeds(d, s, vcx)
    }),
    ("a job not deleted", |d, s, vcx| {
        held::<methods::HermesDeleteJob>(d, vcx, |window, cx| {
            panes::hermes_jobs::confirm_delete(s, "j1", window, cx)
        })
    }),
    ("a job saved", |d, s, vcx| {
        let job = json!({"id": "j1", "name": "Watering", "prompt": "Water the seedlings",
                         "schedule": "0 9 * * *"});
        d.returns::<methods::HermesSaveJob>(
            serde_json::from_value(json!({"jobs": [job]})).unwrap(),
        );
        vcx.update(|window, cx| {
            hermes_job::open(s, Some(serde_json::from_value(job).unwrap()), window, cx)
        });
        vcx.run_until_parked();
        held::<methods::HermesSaveJob>(d, vcx, |_, cx| {
            let down = sheet::current::<hermes_job::HermesJobSheet>(cx).expect("the editor");
            let window = sheet::current_window(cx).expect("its window");
            let _ = window.update(cx, |_, window, cx| {
                down.update(cx, |s, cx| {
                    s.name
                        .update(cx, |i, cx| i.set_value("Evening watering", window, cx));
                    s.save(window, cx)
                })
            });
        })
    }),
    ("a run that failed", |d, s, vcx| {
        vcx.update(|_, cx| super::wire(s, cx));
        let read = json!({"jobs": [], "notices": [{"jobId": "j1", "kind": "runFailed"}]});
        d.returns::<methods::HermesJobs>(serde_json::from_value(read).unwrap());
        held::<methods::HermesJobs>(d, vcx, |_, cx| {
            s.hermes_admin.update(cx, |a, cx| a.refresh_jobs(cx))
        })
    }),
    ("a bot's chat", |d, s, vcx| {
        held::<methods::HermesBotsOpen>(d, vcx, |_, cx| hermes_rooms::open_bot(s, "heron", cx))
    }),
    ("a bot's chat, signed out", |d, s, vcx| {
        let mut e = conduit_daemon::protocol::error("rpc.unauthorized", "");
        e.args.insert("reason".into(), "signedOut".into());
        d.once::<methods::HermesBotsOpen>(Err(e));
        held::<methods::HermesBotsOpen>(d, vcx, |_, cx| hermes_rooms::open_bot(s, "heron", cx))
    }),
    ("a room not disbanded", |d, s, vcx| {
        held::<methods::HermesRoomsDisband>(d, vcx, |window, cx| {
            hermes_rooms::confirm_disband(s, "r1", window, cx)
        })
    }),
    ("the sign-in", |d, s, vcx| {
        held::<methods::HermesSignIn>(d, vcx, |_, cx| hermes_sign_in::again(s, None, cx))
    }),
];

const SIGN_OUT: (&str, Press) = ("the sign-out", |d, s, vcx| {
    vcx.update(|window, cx| hermes_connection::open(s, Some("a".into()), window, cx));
    vcx.run_until_parked();
    held::<methods::HermesSignOut>(d, vcx, |_, cx| {
        let down = sheet::current::<hermes_connection::HermesConnectionSheet>(cx).expect("it");
        let window = sheet::current_window(cx).expect("its window");
        let _ = window.update(cx, |_, window, cx| {
            down.update(cx, |s, cx| s.sign_out(window, cx))
        });
    })
});

/// What was asked of a gateway is told while its connection is in use: a switch on its
/// way cuts it, and its words can name what the next one hasn't.
#[gpui_kit::test]
fn an_answer_is_told_only_under_its_own_connection(cx: &mut TestAppContext) {
    let mut wrong = vec![];
    for (what, press) in PRESSES.into_iter().chain([SIGN_OUT]) {
        for leaving in LEAVING {
            let (daemon, stores, vcx) = bench(cx);
            vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
            let found = wrongly_told(&daemon, &stores, leaving, vcx, |vcx| {
                press(&daemon, &stores, vcx)
            });
            wrong.extend(found.map(|found| format!("{what}, {found}")));
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

/// That Hermes had its answer already is told under that Hermes alone.
#[gpui_kit::test]
fn an_answer_too_late_is_told_under_its_own_connection(cx: &mut TestAppContext) {
    use conduit_protocol::{HermesDecisionResult, HermesDecisionStatus};
    use methods::HermesDecisionsAnswer;

    use crate::views::approvals::ApprovalsView;
    for leaving in LEAVING {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<HermesDecisionsAnswer>(HermesDecisionResult {
            status: HermesDecisionStatus::Settled,
        });
        let of = stores.clone();
        let (view, _) = vcx.add_window_view(move |window, cx| ApprovalsView::new(of, window, cx));
        let wrong = wrongly_told(&daemon, &stores, leaving, vcx, |vcx| {
            let secret = json!({
                "requestId": "s", "kind": "hermesSecret", "messageCode": "hermes.secret",
                "messageArgs": {}, "detail": {}, "defaultChoice": "none",
            });
            (stores.ui_requests).update(vcx, |u, cx| {
                u.on_request(serde_json::from_value(secret).unwrap(), cx)
            });
            vcx.run_until_parked();
            held::<HermesDecisionsAnswer>(&daemon, vcx, |_, cx| {
                assert!(view.update(cx, |v, cx| v.deny(cx)), "the card is skipped");
            })
        });
        assert_eq!(wrong, None);
    }
}
