# What Exact still owes

The shipping [Flutter routes](../../lib/core/router/app_router.dart),
[chat controls](../../lib/features/chat/widgets/) and
[settings pages](../../lib/features/settings/pages/) set the baseline.
Each row names outstanding work. Remove it when the affected platforms
and backends have the feature.

## Shared screens

| Surface | Owes |
| --- | --- |
| Message Actions | Verify drag reordering on iPhone, iPad and Mac, and the full settings and answer flow on iPad. |
| Sign-in | Server discovery, SSO and proxy authentication, recovery, certificate and connection options, and a way back from connection errors. |
| Sidebar | Persistent folder expansion, multiple selections, shares, account-scoped search filters, and full archived history. |
| Folder pages | Sharing and access changes, offline knowledge availability and verification of scheduled task run times and failures. Check the blank system prompt label and knowledge search field with TalkBack on both Android builds. |
| Chat | Model details, terminal agents, public links and export. |
| Model comparisons | Reduce delays after fast replies in long chats. Show structured source text in the merge picker when it differs from the answer body. Regenerate and merge on a different column when the core permits it. |
| Answer versions | Independent preview action eligibility. |
| Answers | Inline citations and source navigation, math, syntax highlighting, code actions, tool approvals, status history and interactive content. |
| Saved chat files | Legacy inline images, documents, previews outside Open WebUI, offline access and Android reconnect checks. |
| Photo viewer | Standalone Play library save, checks for abandoned previews after mobile interruption and keeping the viewer open after dismissing Mac sharing. |
| Composer | Physical camera capture, sending from system photo selection, image conversion, per-file upload progress and cancellation, real provider PDF verification and reasons for server upload failures, recordings, mentions, prompt and tool selection, expanded editing, and queue recovery with files. |
| Voice | Dictation, playback, calls, device routing and background controls where the host provides them. |
| Notes | Previews and downloads, upload progress and cancellation, recordings, conflict resolution, sharing, permission changes and offline editing. |
| Quick Actions | Check web, image and filter toggles with a configured Open WebUI server, their behavior on queued turns and comparisons, and iPad layout. |
| Settings | The core's page descriptions, account and chat data, appearance and accessibility, the image model setting on iPad, privacy, notifications and integrations. |
| Connectivity | Show live-update health from chat as well as Settings, report sync state and surface conflicts and queued sends across conversations. |
| Navigation | Tablet and split-view layouts, including two controls reported covered on the unfolded iPhone Duo empty chat list. Keyboard and focus navigation, deep links, large type, screen-reader navigation and long-list performance across screens. |

## Backends

| Backend | Owes |
| --- | --- |
| Open WebUI | Channels, Workspace, knowledge, prompts, models, skills, tools, personal connections, automations, calendar, webhooks and Terminal including Computer and port previews. |
| LibreChat | Browser sign-in, agents, memories, presets, tools, files, shared links and endpoint-specific composer controls. |
| Direct | Unconfirmed Open WebUI saves after a disconnect, custom headers, TLS and routing, provider-specific validation, real Ollama Cloud verification and OpenRouter options, MCP servers, tools, and local data management. |
| Apple | Verify real on-device generation on eligible iPhones, iPads and Macs. Private Cloud Compute eligibility, consent and host integration remain outstanding. |
| Hermes | Native and dashboard sign-in, profiles, session actions, group chats, branching, checkpoints, approvals, jobs, tools, administration and voice. |

## Platform entry points

| Platform | Owes |
| --- | --- |
| iPhone and iPad | Share extension, widgets, quick actions, App Intents and Shortcuts, CarPlay, notification delivery and opening the target conversation. |
| Android | Share and Process Text intents, widgets, Quick Settings tiles, assistant and voice services, background streaming, notification handling, UnifiedPush on both builds and the Play messaging and speech bridges. |
| macOS | Desktop menus and shortcuts, multiwindow behavior, file drops, system sharing, notifications, and full keyboard and accessibility coverage. |
