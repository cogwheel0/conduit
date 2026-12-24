# Holding a long-lived provider

A provider that works for as long as the app runs, such as the reminder
scheduler or the shortcuts, must be held by a listener, not started with
`ref.read`. `keepAlive: true` does not hold it: that only keeps its state.

Its own `ref.watch` and `ref.listen` count only while somebody listens to it.
`ref.read` listens for a moment, and its end puts everything the provider
listens to until then to sleep. A sleeping listener still hears a value that is
set (`state =`), but a value worked out from other providers is not worked out
again until somebody awake listens to it or reads it. So the fault shows only
for some of what a provider listens to, and only while no page happens to use
the same value.

- In the app, hold it with `_keepAlive` in `AppStartupFlow`, or with
  `ref.listenManual` in `main.dart` when it has to start before the first frame.
- In `conduitd`, use `container.listen`.
- A widget's `ref.watch` does not hold it: it stops counting while an opaque
  page covers the widget.
- In a test, start such a provider the way the app does. A test that listens to
  what the provider listens to keeps it awake, and passes where the app fails.
