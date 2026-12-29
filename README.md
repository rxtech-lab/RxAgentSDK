# RxAgentSDK

A Swift SDK for driving agents behind one API, with SwiftUI views for the chat surface.

![Welcome composer and workspace controls](docs/example-app/example.png)

| Chat | Client Settings |
| --- | --- |
| ![Active chat with grouped tool calls and diffs](docs/example-app/chat.png) | ![Agent client and account settings](docs/example-app/clients.png) |

| Thinking Level & Fast Mode | Multi-Provider Model Picker |
| --- | --- |
| ![Model picker popover with thinking level slider and account chip](docs/example-app/model-picker.png) | ![Grouped model list across providers](docs/example-app/model-list.png) |

Two families of agent, same `AgentClient` protocol and the same event stream:

- **Coding-agent CLIs** — **Claude Code**, **OpenAI Codex**, and any **ACP** agent.
  Each runs in a child process on macOS or Linux.
- **In-process models** — any **OpenAI-compatible** `/chat/completions` endpoint, and
  Apple's on-device **FoundationModels**. No subprocess, so these work on iOS too; the
  SDK runs the tool-calling loop itself.

```swift
let agent = Agent(
    clients: [
        ClaudeCodeClient(),
        CodexClient(),
        OpenAIChatClient(configuration: .apiKey(key, endpoint: url)),
        FoundationModelsClient(),
    ],
    tools: [.tool(GrepTool())],
    skills: [.codeReview],
    mcpServers: []
)

AgentChatView(agent: agent)
```

The Apple UI requires macOS 26 or iOS 26. The package uses Swift 6.2 or later.

## Headless clients

Select the SwiftPM product `RxAgentHeadless` on Linux or macOS. Import
`RxAgentClients`, `RxAgentCore` and `RxAgentProcess`. Linux builds target
glibc 2.34 or newer and use the same Codex, Claude Code and ACP clients as macOS.

For supervised jobs, provide an explicit executable, a complete per-account
environment and an `AgentProcessLauncher`. The launcher can wrap the final
command in a container before calling `ManagedProcess.launch`. Set
`ClaudeCodeClient.usesStdioPermissions` for approvals without desktop hooks,
or use `ACPClient.sessionPolicy = .singleJob(mcpServers: [])` to avoid pooled
sessions and callbacks into the host filesystem. Supply a permission resolver
with the request. Unhandled approvals default to denial.

---

## Tools

Tools are ordinary [FoundationModels](https://developer.apple.com/documentation/foundationmodels)
tools. Write one the way Apple documents it, hand it to `Agent`, and any client can call
it:

```swift
@Generable
struct GrepArgs {
    @Guide(description: "Regex to search for")
    var pattern: String
    @Guide(description: "Glob restricting the search")
    var include: String?
}

struct GrepTool: Tool {
    let name = "grep_workspace"
    let description = "Search the open workspace for a regex."

    func call(arguments: GrepArgs) async throws -> String {
        // …
    }
}
```

How the tool is reached depends on who is calling. A **CLI agent** runs in a separate
process, so the SDK publishes your tools as an in-process **MCP server** and wires that
client's config to it. An **in-process client** calls your closure directly — see
[In-process clients](#in-process-clients). Either way your Swift closure is what runs.

```swift
let handle = try await LocalToolServer.shared.publish(
    tools: agent.effectiveTools,
    for: agent.thread.id,
    context: AgentToolContext(threadID: agent.thread.id, workingDirectory: cwd)
)
agent.toolServer = handle
```

`.tool(_:)` erases the tool: `parameters` is exported to JSON Schema for `tools/list`,
incoming arguments are decoded through `GeneratedContent`, and the return value comes
back as the tool result.

## Context and skills

Instructions and tools are elements of the **same builder**, so one condition can add a
rule and the tools that rule talks about:

```swift
let context = AgentContext {
    "You are working in a Swift package."
    if isEditing {
        "Match the surrounding code style."
        GrepTool()
    }
}
```

A `Skill` bundles both under a name and a "when to use this" description:

```swift
extension Skill {
    static let codeReview = Skill(
        name: "Code Review",
        description: "Use when the user asks for a review of a diff."
    ) {
        "Cite file:line. Focus on correctness and concurrency safety."
        DiffTool()
    }
}
```

> **On FoundationModels versions.** The single-builder shape comes from
> `apple/foundation-models-utilities`, which is built on FoundationModels **27.0**
> (`DynamicInstructions`, `Profile`, `SessionProperty`). Those don't exist on 26.0, and
> `Instructions` there is opaque — there is no way to read its text back, which the SDK
> needs in order to send context down a pipe. So `AgentContext` reimplements the
> ergonomics on 26.0 primitives and keeps its own raw text; `instructions()` is a
> one-way export for callers who also drive a `LanguageModelSession`.

## Multiple clients

Clients are **selectable, one active at a time**. The transcript is continuous across a
switch, and each client resumes only the session it created:

```swift
agent.select(.codex)   // same thread, Codex's own native session id
```

A client joining a thread it has not seen gets a compact summary of what happened before
(`sendsHandoffSummary`).

## Dynamic client registry

Hosts that need to add providers without adding another RxCode-specific branch can use
the SDK registry. Existing direct construction remains supported; this API is additive
and is the compatibility bridge for applications migrating from a fixed Provider enum.

```swift
let registry = try DefaultAgentClientRegistry.make()

try await registry.register(MyProviderFactory())

let descriptors = await registry.descriptors()
let client = try await registry.makeClient(
    id: .qwen,
    configuration: AgentClientConfiguration(
        clientID: .qwen,
        model: "qwen3-coder-plus",
        secret: keyFromKeychain
    )
)

let agent = Agent(clients: [client])
```

`AgentClientDescriptor` is the host-facing metadata: stable client id, display name,
wire provider, and capabilities. `AgentClientFactory` owns provider-specific validation
and construction. `AgentClientConfiguration` is deliberately generic; its `secret` is
not encoded by `Codable`, so hosts can load it from Keychain for one construction call
without putting it in synced settings.

The default registry includes:

| Client | Factory | Transport | Platform |
| --- | --- | --- | --- |
| OpenAI-compatible | `OpenAICompatibleFactory` | HTTP/SSE | macOS/iOS |
| Qwen model API | `QwenModelFactory` | DashScope HTTP/SSE | macOS/iOS |
| Claude Code | `ClaudeCodeFactory` | local CLI | macOS |
| Codex | `CodexFactory` | local app-server CLI | macOS |
| Qwen Code | `QwenCodeFactory` | `qwen --acp` | macOS |
| Google Antigravity | `AntigravityFactory` | `agy acp` | macOS |

The registry does not change existing RxCode integration. An existing host can continue
using `SDKBackendFactory` and direct clients while migrating one provider at a time.
The intended migration is:

```text
existing RxCode backend
        ↓
SDKAgentBackend (unchanged)
        ↓
AgentClientRegistry (new optional source of clients)
        ↓
any AgentClient
```

For a new provider, choose the smallest compatible layer:

1. Use `OpenAICompatibleFactory` when URL, bearer auth, model and body fields are enough.
2. Add a provider-specific factory when authentication, fields or response events differ.
3. Use `ACPClient` or add a native `AgentClient` when the provider ships a coding-agent
   CLI or another agent protocol.

Do not put provider-specific fields in `AgentSendRequest`, `AgentThread`, or RxCode's
common UI state. Keep them in the factory/configuration boundary.

### Registry configuration and persistence

Persist only non-secret configuration:

```swift
let saved = AgentClientConfiguration(
    clientID: .qwen,
    endpoint: qwenEndpoint,
    model: "qwen3-coder-plus",
    workspaceID: workspaceID
)

// At runtime, inject the secret from Keychain:
let runtime = AgentClientConfiguration(
    clientID: saved.clientID,
    endpoint: saved.endpoint,
    model: saved.model,
    workspaceID: saved.workspaceID,
    secret: keychain.read("qwen")
)
```

Never commit API keys, place them in `Package.swift`, or include them in synced
configuration. Native CLI clients should normally use the CLI's own authentication
store rather than receiving a raw API key from the host.

## Reasoning effort

Every agent has a dial for how hard the model thinks, and no two spell it the same way:
Claude Code takes `--effort`, Codex a `model_reasoning_effort` config key, an
OpenAI-compatible endpoint a `reasoning_effort` body field. The level names differ too —
Codex has a `minimal` Claude does not, Claude an `xhigh` and `max` Codex does not.

So reasoning is not an enum. A client **advertises** what it accepts and the SDK passes
the chosen value straight back through `AgentSendRequest.effort`:

```swift
await agent.refreshClientOptions()      // also refreshes availableModels
agent.availableReasoningLevels          // [low, medium, high, xhigh, max] for Claude Code
agent.effort = "xhigh"                  // cleared on select(_:) — levels are per-provider
```

A host adding its own provider declares its own list, and the SDK needs to know nothing
about the vocabulary:

```swift
ACPClient(
    npx: "@zed-industries/some-agent",
    displayName: "Some Agent",
    effortEnvVar: "SOME_AGENT_THINKING",        // where the level is delivered
    reasoningLevels: .levels("fast", "balanced", "thorough")
)

// Or with a rationale per level, which the picker surfaces as a tooltip:
OpenAIChatClient(configuration: .apiKey(
    key, endpoint: endpoint, model: "gpt-5",
    reasoningLevels: .openAIReasoningEfforts
))
```

`ClaudeCodeClient` and `CodexClient` ask the installed CLI for its models, so
`availableModels()` reflects the user's own account and CLI version. No conversation
starts and nothing counts against the user's limits, but the CLI does launch, which can
take a few seconds; answers are kept for five minutes. If the CLI isn't installed or
can't answer, you get `fallbackModels`, a fixed list that may not suit the account.
A sandboxed app's children inherit its sandbox, so such an app should call this from
wherever it already runs its agents.

Each `AgentModelOption` can report `reasoningLevels` and `fastModeDefault`.
A missing level list means unknown support. An empty list disables the effort picker.
Show a Fast mode control when the default is non-nil. Set `agent.fastMode` or
`AgentSendRequest.fastMode` to override it for Claude Code and Codex. Leave it
nil to preserve provider settings. Changing the model clears the agent's override.

Use `availableModels(workingDirectory:)` for workspace-specific discovery.
ACP probes the advertised models in a separate session without sending prompts.

ACP clients apply `agent.model` (or `AgentSendRequest.model`) before each prompt,
including turns that reuse a session. Model choices are discovered from the session's
`configOptions` model selector, including grouped options, or legacy
`models.availableModels`. The SDK sends `session/set_config_option` or
`session/set_model` as appropriate. Setting the model to `nil` restores the model
reported when the session was created. Unsupported or rejected choices fail the turn
before a prompt is sent; they do not silently fall back to another model.

Call `await client.canSteer(turn:)` before offering mid-turn input. Claude Code
and Codex advertise static support. ACP checks the active adapter and session.
Compatible Codex and Claude adapters use `_session/steering`. Antigravity 1.5+
uses an overlapping prompt. For ACP, `steerOutcome` distinguishes injection,
refusal and uncertain delivery. Only retry a refusal to avoid duplicate messages.

`AgentChatView` includes reasoning and model controls in its composer.
Hosts can also embed the standalone pickers.

```swift
AgentReasoningPicker(agent: agent)
AgentModelPicker(agent: agent)
```

Both draw **nothing** when the active client advertises no options, which is the normal
state for most ACP agents and for a gateway configured with one model.

### Building your own picker

The two pickers above are thin wrappers over a kit, and a host with its own chrome uses
the kit directly. Three pieces: `AgentPickerItem` (a row), `AgentPickerStyle` (how the
control looks), and `AgentPickerBuilder` (what it offers).

```swift
AgentPickerBuilder(style: .chip(icon: "sparkles"))
    .label("Codex · GPT-5.5")                       // or .automaticLabel(), which joins
    .models(catalog, selection: $model, title: "Model")
    .thinkingLevels(.describing(levels), selection: $effort, title: "Thinking",
                    defaultTitle: "Engine default")
    .picker()
```

Items carry an id, a title and an optional line of rationale, so the source can be any
catalogue — a host that discovers its models from a CLI is not asked to convert them into
SDK types. `.describing(_:)` decorates discovered level ids with the built-in copy where
they match and titlecases the rest, so a rediscovered list still reads like a curated one.

An app whose menu already exists — nested engine submenus, app-specific rows — embeds
just the rows instead of adopting a new control:

```swift
Menu {
    myEngineRows
    Divider()
    Menu("Thinking") {
        AgentPickerRows(items: .levels(levels), selection: $effort,
                        defaultTitle: "Engine default")
    }
} label: { … }
```

Rows are buttons with a checkmark rather than a `Picker`: a `Picker`'s selection styling
does not survive being dropped in beside unrelated rows. `nil` is always a real row —
"Auto", "Default model", "Engine default" — because "whatever the engine does by default"
is a choice a user makes deliberately.

A control standing on its own usually wants two different words for that `nil`: the chip
has to name the axis at rest, while the row has to say what clearing does.

```swift
AgentReasoningPicker(
    levels: .describing(levels), selection: $effort,
    defaultLabel: "Thinking",            // what the chip reads with nothing picked
    defaultRowTitle: "Engine default"    // what the clearing row says
)
```

## In-process clients

A CLI client delegates the hard part — deciding what to call and when — to an agent
binary. `OpenAIChatClient` has no binary, so it *is* the agent: it advertises the turn's
tools, reads back `tool_calls`, dispatches them, feeds the results in, and goes round
again until the model answers without asking for anything.

```swift
OpenAIChatClient(configuration: .apiKey(key, endpoint: URL(string: "https://api.openai.com/v1")!))
```

Two consequences follow from having no agent process:

- **History is replayed, not resumed.** There is no server-side session to hand a
  `resumeSessionID` to, so every turn re-sends the conversation from
  `AgentSendRequest.history`, which `Agent` fills from the thread. That is why
  [compaction](#compaction) matters more here than for a CLI client.
- **Tools have to be reached directly.** `AgentToolSurface` merges the host's Swift
  tools (invoked straight through `AnyAgentTool`, no socket) with the tools of every
  declared HTTP/SSE MCP server (via `MCPHTTPClient`, the mirror image of
  `LocalToolServer`). Stdio MCP servers need a subprocess and so are CLI-only.

`FoundationModelsClient` is **text-only, deliberately**: `AnyAgentTool` carries a JSON
Schema, `LanguageModelSession` wants a concrete `@Generable` arguments type, and on 26.0
there is no way to build one from a schema known at runtime. Half-supporting tool calling
with a schema translator that mangles anything beyond flat strings would be worse than
not supporting it. Its context window is a few thousand tokens shared between prompt and
response, which is less than one `tools/list` for a real application.

### Gateways behind your own auth

"An OpenAI-compatible endpoint" is not always reachable as a URL plus headers. A metered
gateway may sit behind your auth with its own token refresh, want an idempotency key per
call, and return billing information alongside the completion. Hand it the bytes instead:

```swift
OpenAIChatClient(configuration: .hosted(model: model) { body in
    let data = try await MyBackend.shared.post("ai/chat", body: body)
    applyCreditBalance(from: data)
    return data
})
```

Streaming is off for a hosted transport — a `Data`-returning closure has no deltas to
deliver.

## Tool scoping

Independent of `permissions`, and answering a different question: the resolver decides
whether a call the agent *made* goes through, while `allowedTools` decides whether the
agent is told the tool exists at all.

```swift
agent.allowedTools = MyApp.toolNames          // the entire reachable surface
agent.disallowedTools = ["Bash", "Write"]     // refused outright
```

A host whose whole tool surface is its own MCP server wants the latter — there is no
sensible approval UI for `Bash` in an app that never runs shells, and the only honest
answer to a question you cannot ask is no.

Matching is **namespace-insensitive**. A CLI agent sees a tool from an MCP server called
`myapp` as `mcp__myapp__export`; an in-process client, which speaks MCP itself, sees
`export`. Declare `export` once and it holds for both — see `MCPToolName`. For Claude the
names are expanded into every spelling and passed as `--allowedTools` /
`--disallowedTools`.

> An allowlist **replaces** `ClaudeCodeClient.preapprovedTools` rather than extending it.
> Setting one means you enumerated the surface you want reachable; silently re-adding
> `Read` and `Bash` underneath it would defeat the point.

## Permissions

Approvals are resolved through an injected protocol, so the transport never knows about
your UI:

```swift
public protocol PermissionResolving: Sendable {
    func resolve(_ request: PermissionRequest) async -> PermissionDecision
}
```

Built in: `AllowAllPermissions`, `DenyAllPermissions`,
`ReadOnlyAutoApprovePermissions` (auto-approves provably read-only Bash via
`BashSafety`), and `InteractivePermissionCoordinator`, which drives the SwiftUI sheet.

For Claude the SDK serves its `PreToolUse` HTTP hook and holds the connection open until
you answer; Codex and ACP approvals route to the same resolver.

## Queued turns

Sending during a turn **queues** rather than being dropped. Discarding a message the user
already sent is never right, and blocking the field while the agent works makes the wait
feel longer than it is.

```swift
agent.send("and also fix the timing")   // queues if a turn is running
agent.queuedTurns                       // shown and editable in the composer
agent.mergeQueuedTurns()                // answer three clarifications together
```

`stop()` discards the queue — draining it after a cancel would restart the very work the
user just interrupted.

## Compaction

Folds older turns into a rolling summary once the replayable transcript outgrows the
window. Compacted messages **stay in `messages`**: a user's scrollback is not the model's
context window, and deleting rows to save tokens is the wrong trade. Only
`replayableHistory()` shrinks, and the summary is added to the rendered context.

```swift
agent.autoCompact = .init(afterMessages: 20, keepingLast: 6)
agent.summarizer = { existing, transcript in await myModel.summarize(existing, transcript) }
```

The summarizer is injected because summarizing is a model call and `Agent` shouldn't
assume which model — a thread running on a CLI still wants its history compressed by
something cheaper than spawning a subprocess. Returning `nil` falls back to bounded
truncation, which is lossy but bounded, and bounded is the whole point.

A thread the active client is resuming natively is skipped: that client keeps a
transcript we don't own, and shrinking ours would only desync the two.

## SwiftUI

The package vends a **single product**, `RxAgentSDK`, which re-exports everything —
so one `import RxAgentSDK` is usually all you need. The view modules are also
importable individually if you want one without the rest:

| Module | What it is |
| --- | --- |
| `AgentMarkdownUI` | Streaming-aware markdown: fades only newly-appended text, throttles reparsing to ~60fps, never caches a live message. Syntax highlighting included. Depends on nothing but `RxAgentUISupport`. |
| `AgentMessageListUI` | The dynamic-spacing message list. Same — no agent machinery. |
| `AgentChatUI` | `AgentChatView`, tool-call cards, permission sheet, composer. |

### Floating composer

The input floats over the transcript instead of sitting below a divider, so the
conversation runs edge to edge and content passes behind the field as you scroll.
`AgentChatView` measures the floating chrome and hands its height to the list as
`bottomInset`; the list spends that inset **out of** its reserved tail spacing
rather than on top of it, which is what keeps a new turn pinned to the top of the
viewport instead of scrolled up behind the composer by exactly the composer's
height.

```swift
MessageList(messages: items, bottomInset: composerHeight) { … }
```

### Composer extension points

Everything app-specific enters through parameters, so the composer itself knows nothing
about your domain:

```swift
AgentChatView(
    agent: agent,
    draft: $draft,                       // host-owned, to survive switching conversations
    completions: [commands, mentions],   // `/` and `@` popups
    onDropFiles: { urls in … },
    row: { item in MyRow(item: item) },  // message kinds the SDK doesn't know about
    accessories: { EngineMenu() }        // the row under the field
)
```

Two appearance knobs live on `AgentTheme` rather than in those parameters, because they
are metrics like `cornerRadius` is:

```swift
var theme = AgentTheme.compact
theme.composerLines = 5 ... 12   // rests at 5 lines, grows to 12, then scrolls
theme.listBackground = .clear    // the default — see below
```

`listBackground` is separate from `background` and **clear by default**: the transcript
already sits on top of `background`, so painting it again buys nothing and costs you the
ability to put a material, an image, or the window's own vibrancy behind the
conversation. Set it only when the transcript wants a different ground from the rest of
the surface.

The built-in composer centers itself below the project name in an empty thread.
After the first message it moves to the bottom. The unified model pill opens a
popover with the thinking-level slider, Fast mode toggle (when supported by the
selected model), and a grouped **Select model** list spanning every configured
client. On macOS, attach `.agentClientAccounts(manager:)` (or supply a custom
`.agentModelPickerHeader`) to display the active client's account switcher chip
at the top of the popover. Use **+** to attach files or toggle Plan Mode on
supported clients. The footer shows the working directory, context usage when
reported, and the permission mode for the next turn. To add a branch and a folder
chooser, supply them from the host.

```swift
AgentChatView(agent: agent)
    .agentWorkspace(branch: currentBranch) { isChoosingDirectory = true }
    .agentClientAccounts(manager: clientManager)
```

The [macOS example](example/example/ContentView.swift) refreshes the branch
after a turn or when the app becomes active. For a standalone `AgentComposer`,
pass `agent:` to get these controls. If the host supplies its own controls,
hide the built-in ones. Token totals remain in the transcript.

```swift
AgentChatView(agent: agent, accessories: { EngineMenu() })
    .agentToolbar(.hidden)
```

A completion source is a trigger character and a query→rows function. A row either
inserts text (a mention) or runs something (a command); the popup is the same either way.
Triggers only fire at a **word boundary**, so an email address doesn't open the mention
popup and a file path doesn't open the command popup.

Enter sends, Shift+Enter inserts a newline, ↑ walks back through past prompts (only from
an empty draft, so it never eats a half-written message), Tab accepts a completion, Esc
dismisses one. On macOS the field is an `NSTextView` rather than a `TextEditor`:
`TextEditor` overrides `insertText` to enforce binding sync, which races with the input
method and drops composing Hangul and kana on commit.

### Attachments

The composer's **+** button selects files or folders. Drop either directly onto the
input field, or paste an image with Command-V. Images show a thumbnail; files and
folders show their names. Every attachment can be removed before sending, and a turn
can contain attachments without text. Draft attachments live on the `Agent`, so
switching conversations does not move them into another draft.

Images are imported as bytes (TIFF screenshots are converted to PNG), delivered as
image inputs to Codex, Claude Code, and OpenAI-compatible clients, and replayed on
later OpenAI-compatible turns. Files and folders remain local path references for
the agent's tools. Only engines with attachment support offer the file picker.

### Tool calls and diffs

The default chat groups adjacent calls in one response and across consecutive
tool-only messages. Expand the summary to see each command, its output, and
per-file changes. Successful edits contribute to the file and line counts.
Pending and failed edits still show their proposed changes in the detail view.

```swift
AgentChatView(agent: agent).agentToolCallCollapse(.consecutive(minimum: 3))
AgentChatView(agent: agent).agentToolCallCollapse(.never)
```

A custom row can render `AgentTranscriptItem.Kind.transientGroup` directly.
Use `.never` to receive the original message rows.

### Dynamic spacing

When you send a message it pins to the top of the viewport and the reply grows into
reserved space beneath it, instead of the whole list jumping. The reserved height is:

```swift
max(0, scrollViewHeight - bottomInset - activeTurnHeight - minimumPinnedTailSpacing)
```

`activeTurnHeight` comes from one size measurement of the latest user message and
all rows after it, including the streaming indicator. Earlier history remains lazy.
The measurement does not depend on scroll position or separately updated row origins,
so scrolling through history cannot consume the reserved space. It can also shrink
when tool rows collapse or text reflows, restoring the corresponding space. The
reservation remains associated with that user message after automatic pinning ends.

### Previews

Every surface previews without a CLI installed, via `PreviewAgentClient`:

```swift
#Preview("Chat / Tool use") {
    AgentChatView(agent: Agent(clients: [PreviewAgentClient(script: .toolUse)]))
}
```

Scripts: `.simpleAnswer`, `.thinking`, `.toolUse`, `.longMarkdown`, `.todos`,
`.permissionRequest`, `.failure`.

## Session history

Read and resume past Claude Code conversations from `~/.claude/projects`:

```swift
let sessions = await CLISessionStore.shared.summaries(for: workingDirectory)
let messages = await CLISessionStore.shared.load(file: sessions[0].fileURL)
```

## Events

Every client decodes into one typed stream. No client ever synthesizes another's wire
format:

```swift
public enum AgentEvent: Sendable {
    case sessionStarted(SessionStarted)
    case textDelta(String)
    case thinkingDelta(String)
    case toolCallStarted(id: String, name: String)
    case toolCallInput(id: String, input: [String: JSONValue])   // complete, keyed by call ID
    case toolCallResult(id: String, content: String, isError: Bool)
    case todos([TodoItem])
    case permissionRequested(PermissionRequest)
    case turnEnded(TurnResult)
    case failed(AgentError)
    // …
}
```

Claude streams tool arguments as JSON fragments; `PartialBlockAssembler` accumulates
them internally and emits one complete `toolCallInput`. Codex and ACP may
send a replacement input with the same call ID when a diff arrives later.
`TranscriptReducer`
folds events into `[AgentMessage]`. Both are pure value types — testable from a literal
array of events, with no process and no UI.

## Harness

`RxAgentHarness` is a coding agent that runs **in this process** against any
OpenAI-compatible `/chat/completions` endpoint — llama.cpp's `llama-server`, Ollama,
LM Studio, vLLM, or a hosted API. Its tool surface, permission rules, compaction and
system prompt follow [opencode](https://github.com/anomalyco/opencode).

```swift
let agent = HarnessAgent(configuration: HarnessConfiguration(
    store: FileHarnessSessionStore(directory: sessionsURL)   // any HarnessSessionStore
))
let model = OpenAICompatibleHarnessModel(baseURL: URL(string: "http://127.0.0.1:8080/v1")!,
                                         contextWindow: 32_768)
let input = HarnessTurnInput(sessionID: "s1", prompt: "Fix the failing test",
                             workingDirectory: repoURL, model: model, modelName: "qwen3",
                             permissionHandler: myApprovalUI)

for try await event in await agent.run(input) { … }    // streaming mode
let result = try await agent.generate(input)            // generation mode
```

- **Tools**: `bash` (streams output, timeouts, `background: true` jobs with
  `bash_output` / `bash_kill`), `read`, `write`, `edit`, `patch`, `glob`, `grep`,
  `todowrite`, `webfetch`, `question`. Tools conform to `HarnessTool` and report
  progress with `await context.emit(…)`, which arrives as `HarnessEvent.toolProgress`.
- **Permissions**: `HarnessPermissionRuleset` — `allow` / `ask` / `deny` per permission
  with wildcard patterns, last match wins (`bash: git * → allow`). Paths outside the
  working directory raise `external_directory`; three identical calls raise `doom_loop`.
  "Always" answers persist for the session. `PermissionMode` layers on top
  (plan mode is read-only, bypass allows everything not explicitly denied).
- **Compaction**: automatic once the prompt nears the context window — old tool
  output is pruned first, then older turns are summarized with opencode's checkpoint
  template. A server "context too long" error triggers the same and a retry.
- **Usage**: `HarnessEvent.usage` streams estimated output tokens while the model
  writes, then the server's measured numbers; `.contextWindow` tracks fullness.
- **Sessions**: the harness owns no storage. Pass a `HarnessSessionStore`
  (`FileHarnessSessionStore`, `InMemoryHarnessSessionStore`, or your own).
- **AgentClient**: `HarnessAgentClient` wraps a `HarnessAgent` so hosts that drive
  Claude Code, Codex and ACP through `AgentClient` get it with no new plumbing.

Live tests against a real server:
`RXAGENT_HARNESS_LIVE_URL=http://127.0.0.1:8080/v1 swift test --filter LiveHarness`.

## Managing clients on macOS

Open **Manage Clients** in the example toolbar to install, update, sign in,
sign out, or remove a client. **Installed** shows discovered CLIs and saved ACP
clients. **Catalog** offers the other supported releases for the current Mac.
The **Add Custom Client** sheet accepts an executable and one argument per line.

To use the same native sheet in your own host, keep an `AgentClientManager`
alongside your agent. The SDK umbrella exports the views and runtime APIs.

```swift
import SwiftUI
import RxAgentSDK

struct ClientSettingsButton: View {
    @State private var manager = AgentClientManager()
    @State private var presented = false

    var body: some View {
        Button("Manage Clients") { presented = true }
            .sheet(isPresented: $presented) {
                AgentClientSettingsView(manager: manager)
            }
    }
}
```

Call `await manager.refresh(checkUpdates: false)` at launch for local discovery.
Use `try manager.configuredClients()` for the native and ACP clients with the
selected accounts. Hosts that supply their own native clients can still use
`try manager.configuredACPClients()`. When `manager.revision` changes, rebuild
the list on dismissal and pass it to `agent.replaceClients(_:)`. A busy agent
returns `false`, so retry after queued work finishes. The
[example model](example/example/AgentTestbedModel.swift) demonstrates this.

### Switching accounts

Choose **Manage → Switch Account** to see the default login and saved profiles.
A checkmark marks the current selection. **Default** uses the original CLI
configuration. The submenu appears when the client has saved profiles.

**Sign In** appears only when the client has neither a default login nor saved
profiles. **Add Account** opens a sign-in sheet for a new named profile.
To sign out, open [Manage Accounts](docs/client-settings/accounts.png) and
use the menu beside the account.

```swift
let accounts = manager.accounts(for: .codex)
if let work = accounts.first(where: { $0.name == "Work" }) {
    try manager.selectAccount(work.id, for: .codex)
    agent.replaceClients(try manager.configuredClients())
}
```

Pass `nil` to select the default account. Changing the account of a client
that participated in the current thread starts a fresh conversation. Persist
`AgentThread.sessionScopes` alongside `nativeSessionIDs` when storing history,
and supply both to `load` when restoring it.

Named profiles use separate `CODEX_HOME` or `CLAUDE_CONFIG_DIR` directories.
ACP profiles have distinct home and XDG directories and separate Keychain
items for credentials entered in the form. Third-party tools that always use
a shared system login may still share that login. The official Antigravity
CLI uses a [shared Google login](https://antigravity.google/docs/install/) on
macOS and retains its single-account controls.

### Client APIs

- `NativeAgentRuntime` discovers Claude Code and Codex and manages their accounts.
  `AgentRuntimeInstaller` installs a selected release into the existing RxCode
  managed directory. Older releases may require npm. Removing a managed copy
  leaves separately installed versions on disk.
- `AntigravityRuntime` manages the official Google CLI. It verifies downloads
  with SHA-512 and supports browser and manual-link login. External installations
  use the CLI’s own updater.
- `ACPClientRegistry` downloads compatible binaries or prepares pinned npx/uvx
  commands. Custom commands have no registry update. `ACPClientStore` keeps
  profiles under the host’s Application Support folder. Sign-in form secrets go
  to Keychain. Keep secrets out of command arguments and profile metadata.
- `ACPClient` discovers authentication methods on demand. The sheet supports
  protocol, environment-variable and interactive terminal flows. Sign-out depends
  on the client’s capabilities or the presence of saved credentials. An ACP
  sign-in indicator records the last completed sign-in in this host.

These controls require a macOS host that can run child processes. The embedded
terminal uses SwiftTerm. [Screenshots and capture instructions](docs/client-settings/README.md)
show the settings with isolated sample profiles.

## Package layout

```
RxAgentCore       models, typed events, AnyAgentTool, PartialBlockAssembler, TranscriptReducer
RxAgentContext    Agent, AgentContext, Skill, the FoundationModels tool bridge
RxAgentLLM        OpenAIChatClient, FoundationModelsClient, MCPHTTPClient, AgentToolSurface
RxAgentProcess    posix_spawn, NDJSON reader, JSONRPCConnection   (macOS and Linux)
RxAgentBridge     LocalToolServer, ApprovalServer, MCP config      (macOS and Linux)
RxAgentClients    CLI clients (macOS and Linux), runtime management (macOS)
AgentManagementUI Agent avatars, actions and macOS client settings
RxAgentHarness    HarnessAgent: in-process coding agent, opencode-style tools, permissions,
                  compaction, session storage; HarnessAgentClient adapts it to AgentClient
RxAgentSessions   CLISessionStore
AgentMarkdownUI · AgentMessageListUI · AgentChatUI
```

`AnyAgentTool` lives in `RxAgentCore`, not next to the DSL that builds it, because both
consumers need it and only one can import FoundationModels: the MCP tool server publishes
tools to an external CLI, and the **in-process clients invoke the closure directly**.
Routing an in-process model's tool call out to a loopback socket and back into the same
process would be absurd. The FoundationModels half — turning a `Tool` into an erased one,
which needs the concrete `Arguments` type — stays in `RxAgentContext`.

`RxAgentLLM` spawns nothing, so it builds and runs on iOS. The process-spawning targets
compile to empty modules off macOS, so `AgentChatView` and the models build there too.

## Example app

`example/` is a macOS testbed: working-directory picker, permission-mode control, past
sessions, and a live inspector showing the normalized event stream.

```
xcodebuild -project example/example.xcodeproj -scheme example \
  -destination 'platform=macOS,arch=arm64' build
```

The app sandbox is **off** — spawning `claude`/`codex` from the login PATH and binding
loopback ports is impossible under it. Launch with `-RXAgentPreviewClient YES` to run
against scripted events with nothing installed.

For a real Qwen smoke test, keep the key outside the repository and launch the
app executable with `-RXAgentQwen YES`:

```
DASHSCOPE_API_KEY="$YOUR_DASHSCOPE_KEY" \
DASHSCOPE_ENDPOINT="https://your-workspace.cn-beijing.maas.aliyuncs.com/compatible-mode/v1" \
QWEN_MODEL="qwen3-coder-plus" \
  /path/to/example.app/Contents/MacOS/example -RXAgentQwen YES
```

The Qwen client is selected automatically. Its normalized events are visible
in the `Events` sidebar, including streaming text, tool calls, results, usage,
and errors. Without `DASHSCOPE_API_KEY`, the app shows a configuration warning
and does not send a request.

To test the native Qwen Code harness instead, authenticate Qwen Code with
`qwen` and launch:

```
/path/to/example.app/Contents/MacOS/example -RXAgentQwenCode YES
```

This starts `qwen --acp` through the SDK's existing `ACPClient`. Qwen Code
keeps its own authentication and session state under its normal configuration.

## Tests

```
swift test                    # offline: decoders, reducers, DSL, servers, views
RXAGENT_LIVE=1 swift test     # also spawns real claude / codex
RXAGENT_LIVE_ACP=1 swift test # also runs an ACP agent over npx
```

Live tests are opt-in because they need the binaries installed and spend tokens. The
default suite is fixture-driven against recorded wire output.

## visionOS

The shared SDK supports visionOS 26. SwiftUI components use material backgrounds on visionOS while retaining Liquid Glass on iOS/macOS. Unsupported keyboard-dismiss behavior is excluded on visionOS. Validate spatial interaction and presentation on a headset before shipping.
