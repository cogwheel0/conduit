use conduit_protocol::ToolCountDto;
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::chat::{ChatStore, Role, RowItem, Subscribe, empty_block};
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::chat::rows::{RowFlags, RowHost, RowSink};

fn block(kind: MessageBlockKind, extra: serde_json::Value) -> MessageBlockDto {
    let mut json = serde_json::to_value(empty_block(kind)).unwrap();
    let fields = json.as_object_mut().unwrap();
    fields.extend(extra.as_object().unwrap().clone());
    serde_json::from_value(json).unwrap()
}

/// Reasoning, two calls (the second as `second` says) and a code run, in one
/// group that sums up as `group` does.
fn blocks(second: serde_json::Value, group: serde_json::Value) -> Vec<MessageBlockDto> {
    let mut asks = serde_json::json!({
        "id": "c2", "name": "harbour_log", "arguments": "{}", "done": true,
    });
    let fields = asks.as_object_mut().unwrap();
    fields.extend(second.as_object().unwrap().clone());
    let calls = [
        serde_json::json!({"id": "c1", "name": "tide_table", "arguments": "{}", "done": true}),
        asks,
    ];
    vec![
        block(
            MessageBlockKind::Reasoning,
            serde_json::json!({"done": true, "body": "High water first.", "group": group}),
        ),
        block(
            MessageBlockKind::ToolCalls,
            serde_json::json!({"calls": calls, "group": group}),
        ),
        block(
            MessageBlockKind::CodeInterpreter,
            serde_json::json!({"done": true, "code": "print(1)", "group": group}),
        ),
    ]
}

#[test]
fn the_line_names_what_runs_and_then_sums_up() {
    let l = L10n::new("en");
    let blocks = blocks(serde_json::json!({}), serde_json::json!({"id": "0"}));
    let refs: Vec<&MessageBlockDto> = blocks.iter().collect();
    let tool = |name: &str, count: i64| ToolCountDto {
        name: name.into(),
        count,
    };
    let group = SectionGroupDto {
        id: "0".into(),
        step: None,
        tools: vec![tool("tide_table", 2), tool("", 1)],
        analyses: 1,
        failed: 1,
        denied: 0,
    };
    assert_eq!(
        title(&group, &refs, &l),
        "Explored Tide Table (2), tool, 1 analysis, 1 failed"
    );
    // Each call counts on its own: the reasoning, the two calls, the run.
    for (step, said) in [
        (0, reasoning_title(&blocks[0], &l)),
        (2, l.desktop_tool_used("Harbour Log")),
        (3, code_title(&blocks[2], &l)),
    ] {
        let running = SectionGroupDto {
            step: Some(step),
            ..group.clone()
        };
        assert_eq!(title(&running, &refs, &l), said, "step {step}");
    }
    let thoughts = SectionGroupDto {
        tools: vec![],
        analyses: 0,
        failed: 0,
        ..group
    };
    assert_eq!(title(&thoughts, &refs, &l), l.thoughts());
}

/// Blocks of one group are drawn under one line, closed at first. A call that
/// waits on the person stays in sight; a block with no group, or another one,
/// has its own.
#[gpui_kit::test]
fn a_group_is_one_line_until_it_is_opened(cx: &mut TestAppContext) {
    cx.update(crate::views::test_globals);
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = std::rc::Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let waits = serde_json::json!({"done": false, "status": "pending", "waiting": true});
    let mut shown = blocks(waits, serde_json::json!({"id": "0"}));
    shown.push(block(
        MessageBlockKind::ToolCalls,
        serde_json::json!({"calls": [
            {"id": "c3", "name": "berths", "arguments": "{}", "done": true}
        ]}),
    ));
    let item = RowItem {
        key: "a1".into(),
        role: Role::Assistant,
        blocks: shown,
        ..Default::default()
    };
    let (row, vcx) = cx.add_window_view(|_, _| AssistantRow::new(host, item, RowFlags::default()));
    vcx.run_until_parked();
    let numbers = row.read_with(vcx, |r, _| {
        let numbers = super::super::blocks::block_numbers(&r.item.blocks);
        (numbers[1].0, numbers[3].0)
    });
    let line = |i: usize, j: usize| format!("tool-a1-{i}-{j}");
    let drawn = |id: String, vcx: &mut gpui_kit::VisualTestContext| {
        vcx.debug_bounds(Box::leak(id.into_boxed_str())).is_some()
    };
    let lines = |vcx: &mut gpui_kit::VisualTestContext| {
        [
            drawn("group-a1-0".into(), vcx),
            drawn(line(numbers.0, 0), vcx),
            drawn(line(numbers.0, 1), vcx),
            drawn(line(numbers.1, 0), vcx),
        ]
    };
    assert_eq!(lines(vcx), [true, false, true, true]);
    row.update(vcx, |r, cx| r.toggle("g0", cx));
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(1));
    vcx.run_until_parked();
    assert_eq!(lines(vcx), [true, true, true, true]);
}
