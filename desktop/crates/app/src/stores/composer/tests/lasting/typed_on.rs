//! What waited in the last daemon's queues comes into the box that is open, though
//! something is typed there just as the next daemon answers.

use conduit_protocol::ErrorCode;

use super::*;

/// Chat `a` with "Half a thought" in its box, and a daemon that keeps a message for it
/// from now on.
struct OpenBox {
    daemon: FakeDaemon,
    store: Entity<ComposerStore>,
    keeps: Keeps,
    seen: Arc<Mutex<Vec<ComposerEvent>>>,
}

impl OpenBox {
    fn open(cx: &mut TestAppContext) -> Self {
        let disk = Disk::default();
        let (daemon, store, _slow) = disk.run(chat("a"), cx);
        let keeps = Keeps::default();
        keeps.answer(&daemon, &disk);
        let seen = events(&store, cx);
        let this = Self {
            daemon,
            store,
            keeps,
            seen,
        };
        this.type_words("Half a thought", cx);
        this.keeps.0.lock().unwrap().1 = true;
        this
    }

    fn type_words(&self, words: &str, cx: &mut TestAppContext) {
        self.store.update(cx, |s, cx| s.save_typed(words, cx));
        cx.run_until_parked();
    }

    fn reconnected(&self, cx: &mut TestAppContext) {
        self.store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
    }

    /// The words that came into the box, each time some did.
    fn came(&self) -> Vec<String> {
        let seen = self.seen.lock().unwrap();
        let loaded = seen.iter().filter_map(|event| match event {
            ComposerEvent::DraftLoaded { words, .. } => Some(words.to_string()),
            _ => None,
        });
        loaded.collect()
    }

    /// What waited is in the box once, with its file, and the daemon knows.
    fn has_what_waited(&self, own: &str, case: &str, cx: &mut TestAppContext) {
        assert_eq!(self.came(), [WAITED], "{case}");
        assert_eq!(names(&self.store, cx), ["waited.txt"], "{case}");
        assert_eq!(
            self.keeps.shown("a"),
            format!("{own}\n\n{WAITED}"),
            "{case}"
        );
        assert!(!self.keeps.0.lock().unwrap().1, "{case}");
    }
}

fn pass(seconds: u64, cx: &mut TestAppContext) {
    for _ in 0..seconds {
        cx.executor().advance_clock(Duration::from_secs(1));
        cx.run_until_parked();
    }
}

/// Ordering: the words typed last are on their way as the daemon ends, and the next one
/// refuses them at first, as its account is still signing in. They are stored a moment
/// later, and what waited is read after that.
#[gpui_kit::test]
fn what_waited_comes_though_the_last_words_were_refused_at_first(cx: &mut TestAppContext) {
    for refused in [1, 2] {
        let it = OpenBox::open(cx);
        (it.daemon).once::<methods::DraftsSave>(Err(RpcError::new(ErrorCode::Timeout)));
        it.type_words("Half a thought, typed on", cx);
        for _ in 0..refused {
            let refusal = RpcError::new(ErrorCode::SessionExpired);
            it.daemon.once::<methods::DraftsSave>(Err(refusal));
        }
        it.reconnected(cx);
        assert!(it.came().is_empty());
        // Tried again after 2 seconds, and 5 after that.
        pass([4, 10][refused - 1], cx);
        it.has_what_waited(
            "Half a thought, typed on",
            &format!("refused {refused} times"),
            cx,
        );
    }
}

/// Ordering: the read is out as the words in the box change and are stored, before or
/// after the daemon looked at the draft. Its answer can't be told from those words, so
/// it is asked for again.
#[gpui_kit::test]
fn what_waited_comes_though_something_is_typed_while_it_is_read(cx: &mut TestAppContext) {
    for typed in ["Half a thought, typed on", "Half a", ""] {
        for stored_first in [false, true] {
            let it = OpenBox::open(cx);
            if stored_first {
                (it.keeps.0.lock().unwrap().0).insert("a".into(), typed.into());
            }
            let read = it.daemon.hold_one::<methods::DraftsGet>(0);
            it.reconnected(cx);
            it.type_words(typed, cx);
            read.release();
            cx.run_until_parked();
            pass(3, cx);
            let case = format!("{typed:?}, stored first: {stored_first}");
            it.has_what_waited(typed, &case, cx);
        }
    }
}

/// The daemon can't say for a while what is stored.
#[gpui_kit::test]
fn what_waited_comes_once_the_read_goes_through(cx: &mut TestAppContext) {
    let it = OpenBox::open(cx);
    for _ in 0..4 {
        let not_yet = RpcError::new(ErrorCode::Timeout);
        it.daemon.once::<methods::DraftsGet>(Err(not_yet));
    }
    it.reconnected(cx);
    pass(17, cx);
    assert!(it.came().is_empty());
    pass(12, cx);
    it.has_what_waited("Half a thought", "read late", cx);
}

/// Another person's chat, whose draft nothing stores: its words are saved once more after
/// a new daemon, and not again and again.
#[gpui_kit::test]
fn words_that_nothing_stores_are_not_saved_for_ever(cx: &mut TestAppContext) {
    let it = OpenBox::open(cx);
    let nothing = |_: &serde_json::Value| Ok(serde_json::json!({"text": "", "stored": false}));
    it.daemon.on::<methods::DraftsSave>(nothing);
    it.daemon.on::<methods::DraftsGet>(nothing);
    it.type_words("Half a thought, typed on", cx);
    let saves = |it: &OpenBox| it.daemon.calls::<methods::DraftsSave>().len();
    let before = saves(&it);
    it.reconnected(cx);
    pass(5, cx);
    // As the daemon answers, and 2 seconds later.
    assert_eq!(saves(&it), before + 2);
    pass(120, cx);
    assert_eq!(saves(&it), before + 2);
    assert!(it.came().is_empty());
}
