//! The approval mode of a Desktop Gateway's agent.

use super::*;

/// A Desktop Gateway composer reads the approval mode once. A change shows
/// only once the gateway confirms it; one that fails says which mode the
/// gateway has, unless that is the one asked for after all.
#[gpui_kit::test]
fn the_approval_mode_is_read_once_and_a_refused_change_is_told(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some("smart".into()),
    });
    daemon.once::<methods::HermesApprovalModeSet>(Err(RpcError::new(
        conduit_protocol::ErrorCode::InvalidParams,
    )));
    let store = store(&daemon, Arc::default(), cx);
    let hermes = ComposerOptions {
        steer: true,
        hermes_paths: true,
        ..Default::default()
    };
    store.update(cx, |s, cx| {
        s.set_options(hermes.clone(), cx);
        s.set_options(hermes.clone(), cx);
    });
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 1);
    let mode = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            s.approval_mode.as_ref().and_then(|m| m.mode.clone())
        })
    };
    assert_eq!(mode(cx).as_deref(), Some("smart"));
    let seen: Arc<Mutex<Vec<Option<String>>>> = Arc::default();
    let hear = seen.clone();
    let _heard = cx.update(|cx| {
        cx.subscribe(&store, move |_, event: &ComposerEvent, _| {
            if let ComposerEvent::ApprovalModeNotChanged { kept } = event {
                hear.lock().unwrap().push(kept.clone());
            }
        })
    });
    let task = store.update(cx, |s, cx| {
        s.set_approval_mode("off", Some("0a1b2c3d:1".into()), cx)
    });
    assert_eq!(mode(cx).as_deref(), Some("smart"), "shown unconfirmed");
    assert!(store.read_with(cx, |s, _| s.approval_mode_changing()));
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(task).is_err());
    assert_eq!(mode(cx).as_deref(), Some("smart"));
    assert!(!store.read_with(cx, |s, _| s.approval_mode_changing()));
    assert_eq!(
        daemon.calls::<methods::HermesApprovalModeSet>(),
        vec![json!({"mode": "off", "connection": "0a1b2c3d:1"})]
    );
    let told = seen.clone();
    let told = move || std::mem::take(&mut *told.lock().unwrap());
    assert_eq!(told(), [Some("smart".to_string())]);
    // The answer was lost, and the change made all the same; then lost, and
    // the gateway can't be asked either.
    for (now, shown, said) in [(Some("off"), Some("off"), vec![]), (None, None, vec![None])] {
        daemon.once::<methods::HermesApprovalModeSet>(Err(RpcError::new(
            conduit_protocol::ErrorCode::InvalidParams,
        )));
        daemon.once::<methods::HermesApprovalModeGet>(match now {
            Some(now) => Ok(conduit_protocol::HermesApprovalModeDto {
                available: true,
                mode: Some(now.into()),
            }),
            None => Err(RpcError::new(conduit_protocol::ErrorCode::InvalidParams)),
        });
        let task = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(task).is_err());
        assert_eq!(mode(cx).as_deref(), shown);
        assert_eq!(told(), said, "{now:?}");
    }
    // Another model's composer has no approval mode.
    store.update(cx, |s, cx| s.set_options(ComposerOptions::default(), cx));
    assert!(mode(cx).is_none());
}

/// A failed read of the approval mode is asked again with the next
/// options, and a reconnect reads it anew.
#[gpui_kit::test]
fn the_approval_mode_is_read_again_after_a_failure_or_a_reconnect(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.once::<methods::HermesApprovalModeGet>(Err(RpcError::new(
        conduit_protocol::ErrorCode::InvalidParams,
    )));
    daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some("manual".into()),
    });
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 2);
    let mode = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            s.approval_mode.as_ref().and_then(|m| m.mode.clone())
        })
    };
    assert_eq!(mode(cx).as_deref(), Some("manual"));
    store.update(cx, |s, cx| s.reconnected(cx));
    assert!(mode(cx).is_none(), "the last daemon session's mode goes");
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 3);
}

/// Two changes answered out of order: the latest one shows.
#[gpui_kit::test]
fn only_the_latest_approval_change_shows(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some("manual".into()),
    });
    daemon.on::<methods::HermesApprovalModeSet>(|params| {
        Ok(json!({"available": true, "mode": params["mode"]}))
    });
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    let first = daemon.hold_one::<methods::HermesApprovalModeSet>(0);
    let off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
    let manual = store.update(cx, |s, cx| s.set_approval_mode("manual", None, cx));
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(manual).is_ok());
    drop(first);
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(off).is_ok());
    let mode = store.read_with(cx, |s, _| {
        s.approval_mode.as_ref().and_then(|m| m.mode.clone())
    });
    assert_eq!(
        mode.as_deref(),
        Some("manual"),
        "the earlier answer came last"
    );
}

/// The later of two changes is refused before the earlier one is
/// confirmed: the mode shown is the one the gateway kept.
#[gpui_kit::test]
fn a_refused_approval_change_shows_an_earlier_one_confirmed_after_it(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some("smart".into()),
    });
    daemon.on::<methods::HermesApprovalModeSet>(|params| {
        if params["mode"] == "manual" {
            return Err(RpcError::new(conduit_protocol::ErrorCode::InvalidParams));
        }
        Ok(json!({"available": true, "mode": params["mode"]}))
    });
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    let mode = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            s.approval_mode.as_ref().and_then(|m| m.mode.clone())
        })
    };
    let first = daemon.hold_one::<methods::HermesApprovalModeSet>(0);
    let off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
    let manual = store.update(cx, |s, cx| s.set_approval_mode("manual", None, cx));
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(manual).is_err());
    assert_eq!(mode(cx).as_deref(), Some("smart"), "the last confirmed");
    daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some("off".into()),
    });
    drop(first);
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(off).is_ok());
    assert_eq!(mode(cx).as_deref(), Some("off"), "the gateway kept Off");
}

/// An earlier change is confirmed while the gateway is asked what it kept
/// after a refused one: that answer can be of before it, so it is asked again.
#[gpui_kit::test]
fn a_reading_from_before_an_earlier_approval_change_is_taken_again(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let says = |mode: &str| conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some(mode.into()),
    };
    daemon.returns::<methods::HermesApprovalModeGet>(says("smart"));
    daemon.on::<methods::HermesApprovalModeSet>(|params| {
        if params["mode"] == "manual" {
            return Err(RpcError::new(conduit_protocol::ErrorCode::InvalidParams));
        }
        Ok(json!({"available": true, "mode": params["mode"]}))
    });
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    let kept: Arc<Mutex<Vec<Option<String>>>> = Arc::default();
    let hear = kept.clone();
    let _heard = cx.update(|cx| {
        cx.subscribe(&store, move |_, event: &ComposerEvent, _| {
            if let ComposerEvent::ApprovalModeNotChanged { kept } = event {
                hear.lock().unwrap().push(kept.clone());
            }
        })
    });
    daemon.once::<methods::HermesApprovalModeGet>(Ok(says("smart")));
    let first = daemon.hold_one::<methods::HermesApprovalModeSet>(0);
    let reading = daemon.hold_one::<methods::HermesApprovalModeGet>(0);
    let _off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
    let _manual = store.update(cx, |s, cx| s.set_approval_mode("manual", None, cx));
    cx.run_until_parked();
    daemon.returns::<methods::HermesApprovalModeGet>(says("off"));
    drop(first);
    cx.run_until_parked();
    drop(reading);
    cx.run_until_parked();
    let mode = store.read_with(cx, |s, _| {
        s.approval_mode.as_ref().and_then(|m| m.mode.clone())
    });
    assert_eq!(mode.as_deref(), Some("off"));
    assert_eq!(*kept.lock().unwrap(), [Some("off".to_string())]);
}

/// A change confirmed late shows neither for a model that isn't Hermes nor
/// over what the gateway said since.
#[gpui_kit::test]
fn an_approval_change_confirmed_late_replaces_nothing_newer(cx: &mut TestAppContext) {
    for leaves in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
            available: true,
            mode: Some("manual".into()),
        });
        daemon.on::<methods::HermesApprovalModeSet>(|params| {
            if params["mode"] == "manual" {
                return Err(RpcError::new(conduit_protocol::ErrorCode::InvalidParams));
            }
            Ok(json!({"available": true, "mode": params["mode"]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        let first = daemon.hold_one::<methods::HermesApprovalModeSet>(0);
        let _off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
        let _lost =
            (!leaves).then(|| store.update(cx, |s, cx| s.set_approval_mode("manual", None, cx)));
        if leaves {
            store.update(cx, |s, cx| s.set_options(ComposerOptions::default(), cx));
        }
        cx.run_until_parked();
        drop(first);
        cx.run_until_parked();
        let mode = store.read_with(cx, |s, _| {
            s.approval_mode.as_ref().and_then(|m| m.mode.clone())
        });
        assert_eq!(mode.as_deref(), (!leaves).then_some("manual"));
    }
}

/// While a change of the mode is out, the menu's read waits: its answer
/// could be of before the change and come after the change's own.
#[gpui_kit::test]
fn the_approval_mode_is_not_read_while_a_change_is_out(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
        available: true,
        mode: Some("smart".into()),
    });
    daemon.on::<methods::HermesApprovalModeSet>(|params| {
        Ok(json!({"available": true, "mode": params["mode"]}))
    });
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
    cx.run_until_parked();
    let held = daemon.hold::<methods::HermesApprovalModeSet>();
    let off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.refresh_approval_mode(cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 1);
    drop(held);
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(off).is_ok());
    let mode = store.read_with(cx, |s, _| {
        s.approval_mode.as_ref().and_then(|m| m.mode.clone())
    });
    assert_eq!(mode.as_deref(), Some("off"));
    // Answered: the menu reads again.
    store.update(cx, |s, cx| s.refresh_approval_mode(cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 2);
}
