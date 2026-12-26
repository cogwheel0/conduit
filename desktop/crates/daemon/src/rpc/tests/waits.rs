//! A call that waits for a person.

use super::*;

/// A send can ask a person first ("Switch to Orchard?"), who takes as long
/// as they like; only then does the call's limit run, from the start.
#[tokio::test]
async fn a_call_that_waits_for_a_person_has_no_limit_meanwhile() {
    let mut conn = connection();
    let limit = Duration::from_secs(60);
    let (mut asks, mut asked) = call("turns.send", Instant::now() + limit);
    asks.params = json!({"text": "And the first one?"});
    let (other, mut others) = call("models.list", Instant::now() + limit);
    conn.queue.extend([asks, other]);
    let mut sink = FakeSink::default();
    let mut inflight = HashMap::new();
    assert!(conn.flush_queue(&mut sink, &mut inflight).await.is_ok());
    let sent: Value = serde_json::from_str(&sink.frames[0]).unwrap();
    assert_eq!(sent["params"][WAIT_TOKEN], sent["id"]);
    let mut waits = |waits: bool, inflight: &mut HashMap<u64, Inflight>| {
        let told = json!({"jsonrpc": "2.0", "method": WAIT_NOTIFICATION,
            "params": {WAIT_TOKEN: sent["id"], "waits": waits}});
        assert!(conn.on_message(told, inflight, &mut 0, &mut None).is_none());
    };

    waits(true, &mut inflight);
    let hour = Instant::now() + Duration::from_secs(3600);
    Connection::expire_inflight(&mut inflight, hour);
    assert_eq!(code(&mut others), codes::TIMEOUT);
    assert!(matches!(
        asked.try_recv(),
        Err(oneshot::error::TryRecvError::Empty)
    ));

    waits(false, &mut inflight);
    let answered = Instant::now();
    Connection::expire_inflight(&mut inflight, answered + limit / 2);
    assert!(matches!(
        asked.try_recv(),
        Err(oneshot::error::TryRecvError::Empty)
    ));
    Connection::expire_inflight(&mut inflight, answered + limit);
    assert_eq!(code(&mut asked), codes::TIMEOUT);
}
