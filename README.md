<h1 align="center">Conduit</h1>

<p align="center">
  <img
    src="assets/icons/icon.png"
    alt="Conduit icon"
    width="96"
    height="96"
  />
</p>

<p align="center">
  <strong>A native iOS and Android client for Open WebUI, LibreChat, your own model endpoints, and Hermes agents, with a desktop app for macOS, Windows and Linux.</strong>
</p>

<p align="center">
  <img
    alt="Latest Release"
    src="https://img.shields.io/github/v/release/cogwheel0/conduit?display_name=tag&color=0A84FF"
  />
  <img
    alt="GitHub all downloads"
    src="https://img.shields.io/github/downloads/cogwheel0/conduit/total?style=flat-square&label=Downloads&logo=github&color=111827"
  />
  <img
    alt="License: GPL-3.0"
    src="https://img.shields.io/badge/License-GPL%203.0-16A34A"
  />
</p>

<p align="center">
  <a href="https://play.google.com/store/apps/details?id=app.cogwheel.conduit">
    <img
      src="docs/store-badges/google.webp"
      alt="Get it on Google Play"
      height="56"
    />
  </a>
  <a
    href="https://apps.apple.com/us/app/conduit-open-webui-client/id6749840287"
  >
    <img
      src="docs/store-badges/apple.webp"
      alt="Download on the App Store"
      height="56"
    />
  </a>
</p>

<p align="center">
  <a href="https://vercel.com/blog/vercel-open-source-program-fall-2025-cohort#conduit">
    <img
      alt="Vercel OSS Program"
      src="https://vercel.com/oss/program-badge.svg"
      width="240"
      height="24"
      align="middle"
    />
  </a>
  &nbsp;
  <a
    href="https://trendshift.io/repositories/15397?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-15397"
    target="_blank"
    rel="noopener noreferrer"
  >
    <img
      src="https://trendshift.io/api/badge/trendshift/repositories/15397/daily?language=Dart"
      alt="cogwheel0/conduit: #1 Dart repository of the day on Trendshift"
      width="200"
      height="44"
      align="middle"
    />
  </a>
</p>

<p align="center">
  <a href="https://conduit.mobile">Website</a> ·
  <a href="https://conduit.mobile/docs/">Setup Guides</a> ·
  <a href="#ways-to-connect">Connect</a> ·
  <a href="#what-you-get">Features</a> ·
  <a href="#getting-started">Getting Started</a> ·
  <a href="#conduit-desktop">Desktop</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="docs/BUILDING.md">Build from Source</a>
</p>

<br>

<p align="center">
  <img
    src="docs/screenshots/conduit-demo.gif"
    alt="Conduit demo: a streamed answer about a photo, code and math in a reply, and the accounts list"
    width="360"
  />
</p>

<br>

Open WebUI is excellent on the desktop. On mobile it breaks down at the edges:
authentication behind a reverse proxy, streaming that drops when the app
backgrounds, getting a screenshot into a prompt, starting a chat from the home
screen. Conduit is a real Flutter app built to close that gap, and as of 4.0 it
works with or without an Open WebUI server at all.

Your chats live on your device first. Nothing routes through a backend the
maintainer operates.

Conduit runs on iOS 16 and Android 7.0 or later. Step-by-step setup guides for
every kind of connection, in 14 languages, are at
[conduit.mobile/docs](https://conduit.mobile/docs/).

## Ways to connect

On first launch Conduit asks how you want to connect. Pick one, add the others
later, and skip any sign-in you don't need.

| | | |
| --- | --- | --- |
| **Open WebUI** | Your self-hosted server | Full feature set: chats, folders, notes, channels, workspace, tools, web search, image generation |
| **LibreChat** (beta) | Your self-hosted server | Synced chats, agents and model specs, web search, code, MCP tools with approvals, prompts, memories, shared links |
| **Direct** | OpenAI-compatible, Ollama, OpenRouter | Talk straight to a provider or a model on your own machine. No Open WebUI account required |
| **Apple On-Device** | Apple Intelligence | Run Apple's local model offline on eligible iOS 26 devices without an API key |
| **Apple PCC** | Apple Private Cloud Compute | Use Apple's private cloud model on eligible iOS 27 devices without an API key |
| **Hermes** | Your self-hosted agent | An agent that runs tools, asks before sensitive steps, and works on a schedule |

**Direct connections** cover OpenAI-compatible endpoints (Chat Completions or
Responses), LM Studio, Azure-style API versions, native Ollama, and first-party
OpenRouter. Bring an API key, or skip it for a local endpoint that doesn't want
one. Keys and custom headers stay in platform secure storage. Direct
connections you configured on an Open WebUI server before 0.13.4 come along
automatically. Open WebUI 0.13.4 moved direct connections to Tether, its
companion app: the models your devices offer through Tether appear with the
server's other models, labelled with the device.

**Apple On-Device** is an iOS-only Direct provider backed by Apple's local
SystemLanguageModel. It requires iOS 26 and Apple Intelligence, works offline,
and supports streaming, sampling controls, and JSON-schema responses with a 4K
context window. Image input, reasoning controls, and tool calling are not
available.

**Apple Private Cloud Compute** is an iOS-only Direct provider. It uses Apple's
Foundation Models framework, streams responses through the same chat path as
other Direct models, and requires iOS 27, Apple Intelligence availability, and
Apple's managed PCC entitlement. It supports image input, reasoning levels,
sampling and output limits, JSON-schema responses, live quota/context status,
and an optional on-device fallback for PCC network failures. Tool calling is
not enabled.

**LibreChat** (beta) signs in to your own LibreChat server, v0.8.8 or newer,
with a password, LDAP, two-step verification or single sign-on (Google sign-in
is not supported inside apps). Your chats sync to the device for offline reading
and search, and replies keep generating on the server while the app is closed.
Agents, model specs and the server's chat endpoints (not its Assistants ones)
appear in the model picker; web search, code, file search and MCP tools follow what your server and
role allow. A LibreChat account sits alongside Open WebUI accounts in Accounts.

**Hermes Agent** connects to your own Hermes server. You watch its tools work
live, approve sensitive steps before they run, and let scheduled agents run
while you sleep. Conversations and schedules get their own tab, and Conduit only
exposes the capabilities your server actually reports.

Each has a setup guide:
[Open WebUI](https://conduit.mobile/docs/open-webui/) ·
[LibreChat](https://conduit.mobile/docs/librechat/) ·
[Hermes](https://conduit.mobile/docs/hermes/) ·
[Ollama](https://conduit.mobile/docs/ollama/) ·
[LM Studio](https://conduit.mobile/docs/lm-studio/) ·
[OpenRouter](https://conduit.mobile/docs/openrouter/) ·
[OpenAI-compatible](https://conduit.mobile/docs/openai-compatible/) ·
[Apple On-Device](https://conduit.mobile/docs/apple-on-device/) ·
[Apple Private Cloud Compute](https://conduit.mobile/docs/apple-private-cloud-compute/)

## Screenshots

| Ask about a photo | Replies | Connect | Chats |
| --- | --- | --- | --- |
| <img src="docs/screenshots/ask-photo.webp" alt="A photo of a desk in the prompt and a streamed answer about it" width="200" /> | <img src="docs/screenshots/chat-reply.webp" alt="A reply with headings and lists, streaming in" width="200" /> | <img src="docs/screenshots/connect.webp" alt="The welcome screen listing Open WebUI, LibreChat, Hermes Agent and Apple's models" width="200" /> | <img src="docs/screenshots/chat-list.webp" alt="The chat list with pinned chats, folders and recent chats" width="200" /> |

| Notes | Voice | Hermes | Scheduled agents |
| --- | --- | --- | --- |
| <img src="docs/screenshots/notes.webp" alt="A note with headings and lists" width="200" /> | <img src="docs/screenshots/voice-settings.webp" alt="Voice settings: calls, speech to text and text to speech" width="200" /> | <img src="docs/screenshots/hermes-tab.webp" alt="The Hermes tab with bots, rooms and conversations" width="200" /> | <img src="docs/screenshots/hermes-schedules.webp" alt="Two scheduled Hermes agents with their next run times" width="200" /> |

## What you get

### Chat that survives mobile

Token-by-token streaming over WebSocket. The transcript holds its place while a
response grows, pinned prompts stay put, and long conversations load without
stalling the UI. Search across conversations, organize with folders, pin what
matters, or start a temporary chat that leaves nothing behind.

### Rendering that holds up on a phone

Native Flutter surfaces, not a web view wrapped in a shell:

- syntax-highlighted code blocks with copy and preview
- Mermaid diagrams rendered natively
- LaTeX and math
- expandable reasoning, tool-call, and code-execution sections
- inline citations, source cards, and follow-up suggestions
- Chart.js embeds

### A real Workspace

Models, knowledge, prompts, tools, and skills as native screens with unified
settings navigation. Sections you don't have permission for simply don't appear.

### Everything else

| Area | What's included |
| --- | --- |
| Files and media | Uploads, re-attaching previously uploaded server files, multimodal prompts, clipboard image paste, audio attachments |
| Notes | Autosave, pinning, AI-generated titles, AI enhancement, audio recording, all available offline |
| Channels | Threads and reactions, when your server enables them |
| Voice | Voice input with on-device or server speech recognition, plus a full voice-call mode |
| Home screen | Widgets on iOS and Android for new chat, mic, camera, photos, and clipboard; app quick actions; iOS App Intents and Shortcuts |
| Sharing | Share-sheet ingestion from other apps straight into a prompt |
| Terminal | Interactive sessions over WebSocket with a file browser, shown only when your server exposes it |
| Personalization | Light, dark, and system themes; five accent palettes; adaptive Material and Cupertino UI; haptics |
| Tablets and foldables | A sidebar beside the chat on iPad and Android tablets. On iPhone Duo the chat's buttons and the sections sit in the side strip, as iOS's own bars do. Half open like a book, iPhone Duo and Android foldables put the list on one side of the fold and the chat on the other |
| Languages | 14 locales: English, German, Spanish, French, Italian, Japanese, Korean, Dutch, Russian, Simplified and Traditional Chinese, Czech, Slovak, Polish |

Server-dependent features (channels, notes, web search, image generation,
toggle filters, terminal) appear only when your deployment exposes them.

Writing Open WebUI filters or tools? Conduit never runs their JavaScript, but
a filter can move the user to a new chat on another model with a documented
event: see [Open WebUI functions in Conduit](docs/open-webui-functions.md).

### Recording a long message on iPhone or iPad

Select **On Device** in Audio settings and tap the microphone in the message
field. Once the microphone is recording, you can lock the screen. Pauses do
not end the recording. Conduit sets no duration limit for on-device composer
dictation. Allow about 115 MB of local storage per hour. Server dictation
stops at ten minutes and can finish earlier after silence.

On iOS 26 and later, Conduit prefers Apple’s long-form SpeechTranscriber model
when the device and language support it. The first use may need a model download.
On devices or languages using the older SFSpeechRecognizer fallback, Apple
advises planning for one minute per recognition task. Conduit starts another
task after a final result, but a recognizer error can end the session early.
On iOS 17 and later, the recording Live Activity shows elapsed time, recent
microphone levels, and a stop button. iOS can end the Live Activity after
eight hours independently of the microphone.

A phone call can interrupt the microphone. Tap the microphone again after the
call to start a new recording. Reopen the same regular chat or
unsent draft to find **Saved Recording**. Use its menu to retry transcription
or export the audio. On-device retry requires iOS 26 or later and a supported
language. Conduit normally commits audio once a second. A crash can lose the
latest uncommitted audio. Temporary Chat keeps no recovery copy.

## Built for self-hosted reality

Most mobile clients assume a plain login form. Real deployments rarely look like
that.

- **Every auth path Open WebUI offers**: username and password, LDAP, manual JWT
  entry, SSO and OAuth providers.
- **Reverse proxies actually work**: `oauth2-proxy`, Authelia, Authentik,
  Pangolin, and Cloudflare Tunnel, by capturing the right cookies and session
  state on-device ([guide](https://conduit.mobile/docs/login-proxies/)).
- **Custom headers during setup** for environments that require `X-API-Key`,
  `Authorization`, or organization routing headers.
- **Credentials in Keychain or Keystore**, never plain-text local storage.
- **Reach a server at home** over your own Tailscale or Headscale network,
  with Conduit's inbuilt Tailscale or the Tailscale app
  ([guide](https://conduit.mobile/docs/tailscale/)).
- **Tracks upstream**: Conduit follows each Open WebUI release, 0.14.0 at the
  time of writing. A server newer than the app was tested with gets a notice
  and still connects. Older servers work too; a few features need a minimum
  version and are hidden below it.

## Getting started

Install from the [App Store](https://apps.apple.com/us/app/conduit-open-webui-client/id6749840287)
or [Google Play](https://play.google.com/store/apps/details?id=app.cogwheel.conduit),
then pick how you want to connect. The steps below are the short version; the
[setup guides](https://conduit.mobile/docs/) cover each one in full, and
[Troubleshooting](https://conduit.mobile/docs/troubleshooting/) covers what goes wrong.

<details open>
<summary><strong>Open WebUI</strong></summary>

1. Launch Conduit and choose Open WebUI.
2. Enter your instance's base URL.
3. Add any required custom headers.
4. Sign in with username and password, LDAP, JWT, SSO, or proxy auth.
5. Pick a model and start chatting.

</details>

<details>
<summary><strong>LibreChat</strong> (beta)</summary>

1. Launch Conduit and choose LibreChat.
2. Enter your server's address. It needs LibreChat v0.8.8 or newer.
3. Sign in with a password, LDAP or single sign-on, and your two-step code if
   the account has one.
4. Pick an agent, model spec or model and start chatting.

</details>

<details>
<summary><strong>Direct connection</strong></summary>

1. Launch Conduit and choose Direct connection.
2. Add an OpenAI-compatible, Ollama or OpenRouter profile with its base URL and
   any API key or custom headers.
3. Test the connection, enable it, and select a discovered or manually entered
   model.
4. Choose whether new direct chats use Open WebUI history when one is signed in,
   or stay only on this device. Existing chats keep their current location.
5. Start chatting. No Open WebUI account required.

</details>

<details>
<summary><strong>Apple On-Device</strong></summary>

1. On an eligible iOS 26 device, launch Conduit and choose Apple On-Device.
2. Conduit checks Apple Intelligence and local-model availability. No API key
   or network connection is required.
3. Start chatting. New Apple-only installations keep Direct history on the
   device unless you later enable Open WebUI history.

</details>

<details>
<summary><strong>Apple Private Cloud Compute</strong></summary>

1. On an eligible iOS 27 device, launch Conduit and choose Apple Private Cloud
   Compute.
2. Conduit checks Apple Intelligence and PCC availability. No API key is
   required.
3. Start chatting. New PCC-only installations keep Direct history on the
   device unless you later enable Open WebUI history.

</details>

<details>
<summary><strong>Hermes Agent</strong></summary>

1. Launch Conduit and choose Hermes Agent.
2. Enter your Hermes server URL and `API_SERVER_KEY`.
3. Optionally set a memory key to scope the agent's long-term memory to you. One
   is generated automatically on first chat if you leave it blank.
4. Open the Hermes tab for conversations and scheduled agents.

If you connect through Hermes' Desktop Gateway and sign in with a Hermes
password, set `HERMES_DASHBOARD_BASIC_AUTH_SECRET` on the gateway, for example
to the output of `openssl rand -base64 32`. Without it, the gateway makes a new
signing key each time it starts, so every restart signs Conduit out.

</details>

## Conduit Desktop

A native desktop app for macOS, Windows and Linux, built on the same core as
the mobile app: Open WebUI, LibreChat, direct connections and Hermes, several
accounts, `conduit://` links, Open with Conduit, and on the Mac Quick Ask
(⌘⇧Space) and a menu-bar item.

<p align="center">
  <img
    src="docs/screenshots/desktop.webp"
    alt="Conduit Desktop's first screen: Open WebUI, LibreChat, Hermes Agent or a direct connection"
    width="480"
  />
</p>

Releases are tagged `desktop-v<version>` on
[GitHub Releases](https://github.com/cogwheel0/conduit/releases).

- **macOS** (Apple Silicon, macOS 14 Sonoma or later): download
  `Conduit-<version>.dmg`, open it and drag Conduit to Applications. Builds are
  signed with a Developer ID and notarized by Apple, and installed copies
  update themselves.
- **Windows** (x64, Windows 10 or later): download
  `Conduit-<version>-windows-x64-setup.exe` and run it. It installs for your
  account only, without administrator rights, and installed copies update
  themselves. The installer is not code-signed yet, so SmartScreen asks you to
  confirm it and Smart App Control blocks it; check the download against
  `SHA256SUMS-windows.txt` first.
- **Linux** (x86_64): a `.deb` for Debian 12 or later and Ubuntu 22.04 or
  later, and an `.rpm` for Fedora and other RPM distributions. The app says
  when a newer version is out; your package manager installs it.
- Build it yourself with [docs/BUILDING-DESKTOP.md](docs/BUILDING-DESKTOP.md);
  development notes are in [desktop/README.md](desktop/README.md), and how a
  release is made is in [docs/RELEASING-DESKTOP.md](docs/RELEASING-DESKTOP.md).

## Privacy

- Chats, notes, and drafts are stored on your device. Notes and drafts stay
  available without a connection.
- Credentials use platform secure storage: Keychain on iOS, Keystore on
  Android. The desktop app keeps them in an encrypted store whose key sits in
  the macOS Keychain, Windows Credential Manager or the Linux Secret Service.
  On Linux with no Secret Service running, you can choose to keep the key in a
  file instead, which any program running as your user can read.
- No third-party analytics or advertising SDKs.
- Diagnostic logging is local and transient. On the desktop, logs stay on
  your computer (`~/Library/Logs/Conduit` on the Mac,
  `<Local AppData>\Conduit\Logs` on Windows, `$XDG_STATE_HOME/conduit/logs`
  on Linux) and are never uploaded. Besides your servers and providers, the
  desktop app contacts other hosts only for updates (the daily automatic
  check, which you can turn off; Check for Updates when you choose it; and, on
  the Mac and Windows, the download of an update you accept, from GitHub
  Releases) and for what you ask for: pictures and PDFs from other sites you
  choose to load, on-device web search for a direct model (its queries go to a
  public search engine), or, on the Mac, a speech model you download.
- No developer-operated backend receives your chats or other content. Traffic
  goes from your device to the server or provider you configured. The one
  developer-operated service is for optional push notifications on the phone:
  they are encrypted on your own server and pass through an open-source relay
  we run, which cannot read them and sees only delivery details such as your
  server's IP address and the time
  ([what each party sees](docs/push/THREAT_MODEL.md)). On Android you can use
  UnifiedPush instead and skip the relay. Conduit Desktop does not use push.
- Signing out lets you choose what stays behind. Clearing everything clears
  on-device chats too, and fails safely rather than half-deleting.
- Inbuilt Tailscale is opt-in and off by default. When it is on, Conduit joins
  your tailnet through an embedded userspace node (`tsnet`), with Tailscale's
  log uploads compiled out. The node talks to one coordination server
  (Tailscale's, or a Headscale server you set), to your tailnet's devices, and
  to the relays that server lists. It keeps its keys in platform secure storage.

Full details in [PRIVACY_POLICY.md](PRIVACY_POLICY.md).

## Build from source

See **[docs/BUILDING.md](docs/BUILDING.md)** for requirements, submodules,
codegen, verification, project layout, and troubleshooting. The desktop app has
its own guide: **[docs/BUILDING-DESKTOP.md](docs/BUILDING-DESKTOP.md)** (build,
sign, notarize, the Windows and Linux packages, updates).

```bash
git clone --recursive https://github.com/cogwheel0/conduit.git
cd conduit
flutter pub get
dart run build_runner build
flutter run -d ios   # or: flutter run -d android
```

Clone recursively and run `build_runner`. The Mermaid renderer is a submodule,
and generated Dart files are git-ignored.

## Contributing

Conduit is actively developed and feedback is welcome.

- Bugs → [GitHub Issues](https://github.com/cogwheel0/conduit/issues)
- Features, deployment notes, questions →
  [GitHub Discussions](https://github.com/cogwheel0/conduit/discussions)

Pull requests that fix a bug are welcome. A feature needs an issue or
discussion where it was agreed first, so changes line up with the roadmap.
[CONTRIBUTING.md](CONTRIBUTING.md) has the rules for a pull request, and
[the security policy](.github/SECURITY.md) says how to report a vulnerability
privately.

## Enterprise and white-label

For private distribution, internal deployment support, or a custom
enterprise/white-label build, open a discussion or reach the maintainer at
[cogwheel@cogwheel.app](mailto:cogwheel@cogwheel.app).

## Support

If Conduit is useful to you, you can support development through
[GitHub Sponsors](https://github.com/sponsors/cogwheel0) or
[Buy Me a Coffee](https://www.buymeacoffee.com/cogwheel0).

## Acknowledgements

- Supported by the [Vercel OSS Program](https://vercel.com/blog/vercel-open-source-program-fall-2025-cohort#conduit).
- Tested with BrowserStack.
- Code review provided by <a href="http://macroscope.com/?utm_source=open_source&utm_term=conduit">
    <picture>
      <source
        media="(prefers-color-scheme: dark)"
        srcset="https://macroscope.com/assets/Brand%20Kit/Macroscope%20Logos/svg/Macroscope%20Logotype%20-%20white.svg"
      />
      <img
        src="https://macroscope.com/assets/Brand%20Kit/Macroscope%20Logos/svg/Macroscope%20Logotype%20-%20black.svg"
        alt="Macroscope"
        height="16"
        align="middle"
      />
    </picture>
  </a>.

## License

Released under the [GPL-3.0 License](LICENSE).

Conduit is an independent client and is not affiliated with Open WebUI.
