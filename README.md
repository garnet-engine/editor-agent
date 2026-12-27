# Garnet Workshop agent

An optional [Agent Client Protocol](https://agentclientprotocol.com/) client for
Workshop. Click the **Agent** robot at the far right of the top bar or press
**Cmd/Ctrl + Shift + A** to toggle a resizable column beside the current mode.
The active mode lays out its docks in the space left of the divider, even
when a saved layout uses proportional widths. The robot fills with the
theme's accent color while the sidebar is open.
Switch between Scenes, Assets, Animation, Code,
Profiler and project modes without losing the chat, draft or pending review.
Hiding the column keeps the conversation running. A new approval brings it back.

## Start a conversation

1. Use a Garnet checkout with the `editor-agent` submodule. The CLI includes it
   in generated and custom editors. Set `GARNET_EDITOR_AGENT=0` to opt out.
   A profile that explicitly lists plugins must include `garnet.agent`.
2. Install and sign in to a trusted local ACP adapter. Workshop looks for
   `agy`, `codex-acp` and `claude-agent-acp` on the absolute entries of PATH.
   It can also reuse an existing single-package `npx` install of
   `@agentclientprotocol/codex-acp` or `@agentclientprotocol/claude-agent-acp`
   in the user's npm cache. Workshop never runs npm or downloads an adapter.
3. Run `garnet edit`. Click **Agent → New chat**. The dropdown beside **Send**
   starts in **Plan**. Use it to switch to **Build** or **YOLO**. You can
   change modes without losing an unsent draft. For example, select a boat in
   Scenes, click **Selection** and ask “Which system updates this boat during
   Preview?” Choose **Send** to submit the message.
4. Use **Stop** to cancel the active prompt, pending approvals and running
   tools. **New chat** opens a separate conversation in Plan. Switching
   permission modes also opens a fresh session. **Attach → Plan** can carry the
   last Plan reply into Build or YOLO.

A custom adapter can be configured in the environment that launches Workshop.
Supply an absolute executable path and a JSON array of arguments. For example,
when the adapter supports a `--stdio` flag, run the following from your project.

```sh
export GARNET_ACP_COMMAND=/absolute/path/to/your-adapter
export GARNET_ACP_ARGS='["--stdio"]'
garnet edit
```

`GARNET_ACP_AUTH` optionally names the adapter's ACP authentication method.
Avoid putting credentials in command-line arguments. Only configure trusted
adapters. A provider may send source and tool results to a remote service.
Opening the sidebar starts no adapter. **Settings** shows the local executables
and lets you forget approvals.

## Conversations

The sidebar starts on the project's **Conversations** list. A chat slides
over the list. **Back** at the top left returns to it. Each conversation
keeps its own input, attachments, queue, provider process and approvals.
Empty chats disappear. A draft stays available while Workshop is open.
The command palette's attachment actions start a draft from the list.

Ongoing work, including YOLO commands, continues when you go back.
**YOLO running** warns you when another chat can still act automatically.
The list shows pending approvals and queue counts. A request in another
chat shows **Approval needed** beside Back. Open that chat to review it.

For ACP v1 adapters offering `loadSession`, Workshop remembers up to 50
recent conversations per project under `garnet/agent/conversations` in
the user's configuration directory. Each entry contains a short title from
the first prompt, an adapter fingerprint and a session ID. Selecting an
entry after restart calls `session/load` on the matching adapter and
negotiates Plan again. Earlier messages depend on the provider's history.
Workshop does not save transcripts, attachment contents, unsent drafts,
queues or session grants in the index. **Settings → Remove from list**
closes and forgets a chat locally after confirmation. The provider controls
its own copy.

Workshop keeps the three most recent idle, reloadable Plan sessions
connected in the background. Older ones reconnect when you select them.
This limit never interrupts a running turn, queued work or an approval.

## Choose an agent, model and reasoning level

The three dropdowns immediately below the message box control the ACP
adapter, model and reasoning level. Changing adapters starts a new Plan chat
and keeps the unsent draft and attachment. The first click on **Model** or
**Reasoning**, or the first message, starts the selected adapter. Loading the
menus sends no prompt or draft.

Workshop shows the adapter's own choices. Pick the model first because it
can change the reasoning levels. **Agent Default** clears an override and
is the only entry when the adapter offers no choices. Adapters with ACP
configuration options can change settings within the same conversation.
Older adapters that only accept a model on session creation start a fresh
chat when you change models.

Workshop remembers the selected adapter per project and the model and
reasoning overrides per adapter in `.garnet/settings.json`. It checks saved
IDs against the available choices on connection. While a request is active
or messages are queued, the dropdowns stay visible and locked.

## Reading replies

Agent opens beside the active mode. Drag the divider to change its width.
The mode's own dock layout resizes with the remaining space, including when
you restore a saved scene layout.

Live and restored replies render as Markdown blocks. Workshop keeps completed
blocks in place as the agent streams. Click a table heading to sort. Fenced
code uses the Code pane's syntax theme and language aliases. An unknown or
missing language displays as plain code. Rendering never executes HTML or
fetches remote images.

You and the agent can use [Workshop references](#workshop-references) in
messages. Reply links work in paragraphs, lists and tables. Click a link in
a table heading to follow it, or click the rest of that heading to sort.
External links stay in the chat.

## Follow-up messages

Press **Enter** to send a message or **Shift+Enter** to insert a line break.
The message box stays open during a prompt, including Build approvals.
While the agent works, **Enter** queues the message.
**Queue** saves the message and its attachments together. Follow-ups run in
order as each response finishes. You can keep typing, remove a queued item
or switch Workshop views without changing what you queued.

**Send now** moves the chosen message to the front. Workshop interrupts
the current ACP v1 turn, cancels pending permissions and tools, waits for
the turn to end and sends the follow-up in the same session. When the
adapter is still connecting, the chosen message replaces the unsent prompt.
Steering does not undo completed edits or commands.

**Stop** pauses the queue. A disconnect, failed interruption or unavailable
attachment also leaves pending messages in place. Choose **Send now** to
resume. The permission dropdown is locked while work is running or queued.
**New chat** leaves the original queue in its conversation.

## Permissions

| Mode | Workshop behavior |
| --- | --- |
| Plan | Default. Exposes read-only tools and denies native permission requests. Requires an advertised read-only agent mode before sending a prompt. |
| Build | Adds file and document edits, real Bash and ACP terminals. Review proposed changes, commands and provider requests before they run. |
| YOLO | Requires explicit confirmation. The sidebar keeps a warning visible. Allows the same tools automatically, with no saved grants. |

In Build, **Allow once** covers one operation. **Allow this session** lasts
until the connection ends. **Always allow** applies to that project and
adapter on subsequent connections. **Deny** rejects the operation. The review
shows the scope. File grants cover the named file and destination (disk or
draft), document grants cover the indicated document, and shell command grants
require the same executable, arguments, working directory and supplied
environment. An opaque adapter request permits a one-time decision only.
Workshop selects only the adapter's one-time approval option. A provider
offering only permanent approval gets no grant.

Use **Settings → Forget approvals** to revoke saved and session approvals for
the selected adapter across this project's conversations. Durable grants are empty, hashed marker
files in the user's configuration directory under `garnet/agent/grants`.
A directory inside the project is ineligible. Plan ignores all grants.

**Security boundary.** [ACP permission requests](https://agentclientprotocol.com/protocol/v1/security)
cannot constrain a third-party process that acts independently. Use trusted
projects and adapters with suitable provider-side policies. Real Bash and ACP
terminals start in the project and run as your OS user. They can read or
change files outside the project, access the network and run other programs.
Commands see saved files. Their environment excludes most inherited variables,
but this is not a sandbox. Even an identical command can behave differently
after a script or dependency changes. Use one-time grants for those commands.

## Attaching context

The active Workshop mode supplies the attachment buttons and palette actions
through `EditorMode#attachment_sources`. Each turn identifies the visible tab.
The assistant can call `get_mode_context` to inspect the live selection even
in Plan. Use **Attach Selection** to pin a snapshot before switching tabs.
For background work, the assistant can pass a mode ID from `get_state` to
`get_mode_context` and `list_commands` without changing your visible tab.

| Workshop mode | Selection | File | Diagnostics |
| --- | --- | --- | --- |
| Scenes | Selected scene entities with their components | — | — |
| Assets | Selected project files and asset metadata | — | — |
| Profiler | Selected span or GPU pass, timing and matching source in the open recording | Open `.gprof` recording and timing overview | — |
| Animation | Controller nodes and transitions or selected timeline keys, markers and events | Current controller or clip draft | — |
| UI Builder | Selected widgets in the screen or component being edited | Current screen or theme draft | — |
| Materials & Shaders | Graph nodes and connected edges, or selected shader text | Current material, function, graph or shader draft | — |
| Code | Selected text | Active buffer including unsaved edits | Active file |

Choose up to six attachments across modes, with up to 64 KiB of snapshot
text in total. They stay with the draft when you switch modes. Attachments
appear together below the message and wrap onto another row as needed.
Click a paperclip to return to its source, **×** to remove it from a draft,
or **#1** to insert a link to that attachment at the caret. Removing a
reference leaves the other numbers unchanged.

If a scene selection alone exceeds 64 KiB, Workshop tries to fit it by
omitting the largest component fields, such as terrain height data. The chip
says **Summary**. Its link still selects the original entities, and the
snapshot lists each omitted field and its size in `omitted_fields`. Other
attachment types keep their full contents or report the size limit.

Sent and reopened messages show the attachment names separately from your
question. Workshop recognizes its embedded resources even when the adapter
restores them as a URI and a context block. The snapshot stays out of the
displayed message.
Linked files use ACP resource links. The snapshot is embedded when the agent
supports it and sent as text otherwise. Linking the open profile in
`.garnet` grants no additional file tool permissions.

### Workshop references

Use ordinary Markdown link syntax in a question or reply. For example,
`Compare [the hull](#1) with [its controller](#3)` refers to the numbered
attachments on that message. The agent receives the same IDs and instructions
for citing them. A later turn can reuse those numbers independently.

The agent can also link directly to things it finds in the current project.
Use the actual IDs from the editor tools and URL-encode each identifier.

| Example link | What opens |
| --- | --- |
| `[update](src/pilot.cr#L12-L18)` | Code with lines 12 through 18 selected |
| `[config](garnet://code/config.json#L3)` | A project text file in Code |
| `[boat](garnet://scenes/main/boat)` | The boat entity in the main scene |
| `[sail](garnet://assets/sail)` | An asset by ID or GUID |
| `[play](garnet://ui/hud/play)` | A widget on a UI screen |
| `[tint](garnet://materials/rock/tint)` | A material graph node |
| `[idle](garnet://animation/controller/base/idle)` | A controller, layer and state |
| `[draw](garnet://profiler/sea.gprof/6/0/draw/3.0)` | The draw span starting at 3 ms on lane 0 in frame 6 |

For a GPU sample use `gpu` as the lane and the pass index in place of the
start time. A frame range such as `3-5` or `all` restores the corresponding
scope. Encode a recording path as a single part, including any slashes.

Navigation happens only on click and leaves the chat and draft open. Code
citations also accept local Garnet shard sources such as
`[render](renderer-metal/src/garnet-renderer-metal/renderer.cr#L12)`.
Selection links check the
original byte range against the current buffer, including unsaved edits.
Old selections without offsets require a unique text match. Missing or
ambiguous targets leave the editor in place. Snapshots with no recoverable
destination, including a previous plan, appear as labels.

### Investigating a span

Open a recording, click a span and ask in Plan, “Where is this timed, what
does it do and how unusual is this frame?” **Selection** captures the
current answer inputs even if you change frames before sending. Without
an attachment the agent can call `get_profile_span_source` to read the
visible selection. With a recorded name and optional frame, lane and
start time or GPU pass index, it can follow up on a different sample.

Source context can include excerpts from open project drafts and local
Garnet engine code. Each site identifies its origin, relative path,
line, symbol and matching evidence. Several sites can share a label.
Treat current code and possible implementations as clues when explaining a
spike. Only the recorded scopes have measured durations. For example,
`render.2d` can include the CPU work of expanding nested views. Check
the paired GPU time before blaming the device.

## Project and Workshop tools

- `list_files`, `search_files`, `read_file` and `get_diagnostics` include live
  code context. Search uses the editor job pool and immutable snapshots of
  drafts. File access is limited to ordinary project files, excluding hidden
  paths and symlinks. Text must be UTF-8 and at most 1 MiB. Attachments are
  explicit snapshots of up to 64 KiB. Scans visit up to 8,000 entries and
  return at most 150 matches. Narrow searches by path or glob for large trees.
- The agent can inspect scene state, nodes, schemas, Preview, assets and
  documents. `get_profile_summary`, `get_profile_timeline`,
  `get_profile_call_tree`, `get_profile_gpu` and `get_profile_span_source`
  read the open recording or live Preview. Agent tools reject profile
  paths and cannot open arbitrary engine files. A separate loopback MCP
  endpoint uses a fresh in-memory credential. HTTP-capable agents use it
  directly. For other agents the editor executable relays stdio messages.
  The unrestricted Workshop MCP token stays private.
- Plan can discover commands and render software material previews. Build
  and YOLO add `run_command`, `reveal_reference`, scene `select`,
  `control_animation` and `compile_material`. Build requests approval and
  rejects a pending action if the visible tab or the target selection or
  revision changes. Remembered palette grants cover the command ID and
  acting tab, including future selections there. Other Workshop action
  grants cover the exact request. The agent cannot invoke its own sidebar
  commands or open the palette through this interface.
- To edit a widget or graph, inspect `get_mode_context` and `get_document`,
  check the kind's operations with `get_document_schema`, and submit
  `apply_document_operations` with the current revision. A palette action
  such as `materials.show_generated` can run while you stay in UI Builder.
  Use `reveal_reference` to bring a particular item into view.
- `write_file`, `edit_file` and ACP writes check the file and draft revision
  again after review. Changes to open files are single undoable edits. Use
  **Save** in Code to publish a draft. Closed files are written atomically to
  disk. ACP diff notifications are informational and never replayed as writes.
- `apply_operations` and `apply_document_operations` require the current
  revision and use Workshop history. `bash` and ACP terminals use a shared
  execution boundary, a two-minute deadline and bounded output. On Windows
  install Git for Windows to provide Bash.

## Development

The [Crystal ACP client](https://github.com/Qard/acp) is pinned in
[shard.yml](shard.yml). The sidebar is an editor workbench plugin. The
standalone code editor and games need no ACP dependency.

```sh
shards install
CRYSTAL_PATH="src:$(crystal env CRYSTAL_PATH)" crystal spec -Dpreview_mt -Dexecution_context
ameba
```

In a Garnet workspace use `scripts/check-composition editor-agent`. The
specs run a local test adapter over pipes and HTTP, exercise the UI through
Workshop's router, and require no account or model inference.
