# Settings pages described by the core

On phones, Settings is to be described once, by the core, and drawn by a
generic renderer on each platform: which pages there are, their rows, what
each row shows and what it does. The Mac app does not use this; its Settings
is built by hand.

The Flutter app reads a subset of the core's pages in process.
Its [adapter](../../lib/features/settings/pages/core_settings_pages.dart)
selects the pages it owns and maps them for the iPhone's native sheet over
Pigeon and for Flutter's own Settings pages. A page available through the
protocol can still have a separate Flutter implementation. The native sheet
reading the core itself is owed in `docs/parity/iphone.md`.

The pages the core describes so far are in
[`settings_pages.dart`](../../packages/conduit_core/lib/features/settings_pages/settings_pages.dart).
Profile editing, sign-in and account flows, and Calendar are screens, not
descriptions, and stay out of it.

## The core words these pages

Everywhere else the core sends a key or a code and each UI words it, because
the core has no locale (`RpcError`, `CoreErrorCode`). Settings pages are the
one exception: a page arrives with its text already in the app's language.
A renderer that draws rows by kind would otherwise need every Settings
string, on every platform, to draw a page it knows nothing about.

- The text comes from
  [`core_strings.dart`](../../packages/conduit_core/lib/l10n/core_strings.dart),
  which `tool/generate_core_strings.dart` writes from the ARB files for the
  keys in `core_strings_keys.txt` beside it. Plurals go through the same
  `Intl.pluralLogic` call Flutter's generated localizations make, so a string
  reads the same from either.
- The core's language is the one chosen in the app, else the device's,
  resolved by the rule the app uses for its own strings
  (`coreStringsLocaleFor`). A host must supply both: `appLanguageTagProvider`
  and `systemLanguageTagsProvider`.
- Text a server wrote (a model's or a tool's name) is sent as it is.
- A refused file is worded from the same table, in English only
  (`fileRefusalStoredText`), where there is room for text and nothing else: an
  answer's stored error, which Open WebUI's own pages show too, and a queue's
  refusal in the protocol, beside its code, for a UI that does not know the
  code. A UI words both itself wherever it can.
- Do not widen the exception. Errors, questions and everything outside
  `settingsPages.*` still travel as keys and codes.

`conduitd` uses each window’s handshake locale as its system language.
A language chosen through `settings.setApp` applies to every window until
cleared. Send the system locale at handshake so clearing returns to it.
The shared Flutter host follows the app’s language providers directly.

Both hosts serve the same page descriptions. The protocol has iOS and
Android presentation profiles. Only Android includes the assistant trigger.
The daemon delegates speech, calls, Apple models and location to window
bridges, while a shared Flutter container keeps its own platform services.
A described row does not grant an OS permission or install a platform
service. Clients still check host capabilities and the row’s disabled state.

## Core first, then a thin service

App Store builds carry no protocol client, so the Flutter app is to read
these pages from the core directly, in process. Everything about a page therefore
lives in `conduit_core`: the model, the rules, the text, what a row does, and
the substitution below. `SettingsPagesService` only keeps which session has
which page open, turns the core's page into the protocol's, and sends
`settingsPages.changed`. A rule added to the service is a rule the Flutter
app does not get.

## Traps

- **A page is sent whole, and again on every change**, including one the
  client caused. A renderer must take a page equal to what it already shows
  without redrawing: a row the person is dragging, or a switch mid-flip,
  would otherwise jump.
- **A host says when a page comes on screen** (`SettingsPages.opened`),
  each time, before it watches the page. The core keeps what it read
  while anything listens, so without this a page showing a server's record
  (a model's own prompt) would show one read earlier, and a save from it
  would overwrite a newer one.
- **A client names the row kinds it draws** when it opens a page. The core
  replaces any other kind with the nearest simpler one that holds the same
  value, or with the row's title and a line saying this version cannot show
  it (`settingsRowFor`). A new kind therefore needs no client check.
- **A symbol is one of the core's `SettingsSymbol`s**, an SF Symbol name
  that the iPhone draws as it is and Flutter maps to a Material icon. A
  new one goes in
  [`settings_symbols.json`](../../packages/conduit_core/test/fixtures/settings_symbols.json)
  too, and each renderer's test fails until it draws it. The wire still
  carries a plain string.
- **A protocol action belongs to the session and account that sent it.**
  A switch away and back while the edit waits still cancels it. If the
  reply is refused, the window receives any changed page that the reply
  would have carried. Device preferences such as the palette remain shared.
- **Chat Data Controls bind to the account at open.** Reopen after a
  switch. Each file action needs both a native picker and the matching
  read or staging callback in `ChatDataFiles`. The picker runs on a tap,
  so these rows accept no paths from the renderer. Import confirms the
  exact preview held for that visit. A desktop window with its own picker
  uses `data.*` instead. Read `data.summary` first in that same window,
  then preview before import. A new summary retires the old preview.
- **Row ids are the core's.** A client sends one back and reads nothing from
  it. Where a row leads is its `opens`, not its id.
- **Text being typed is the renderer's**, because typing cannot wait for a
  round trip. A text row sends its text when the person commits it, and a
  page sent again must keep what is being typed in a row whose value did
  not change. A page that saves its fields together (Tailscale's Save)
  holds what was committed in the core (`settingsDraftProvider`), which
  lives while the page is watched and starts empty on each visit and when
  the signed-in Open WebUI user or server changes, the account
  `SettingsPages.act` checks; a LibreChat switch does not reset it. A
  change sent on one visit and still waiting when the page is opened again
  is dropped. Each daemon window has its own draft and notices for each visit.
  Leaving or reopening releases them. The saved node configuration remains
  shared. A secret in it is never put on a page: its field stays empty, and
  its placeholder says one is there. Flutter's adapter, which sends other
  committed text straight back to the renderer, does not send a secret's.
- **A page has no subtitle.** Today's renderers draw a page that is one list
  with its subtitle as the group's footer and its destructive rows in a
  group of their own; the core lays that out (`settingsListPage`), so no
  renderer repeats the rule.
- **A row is one platform's** by a rule in the core that reads the client's
  platform, never by a check in a renderer.
