# Subagents: from one loop to an agent swarm

Goal: let an assistant delegate parts of a task to short-lived helper agents.
A helper agent runs its own tool loop in a clean context window and returns
one text result to the lead agent.

The first release is an **orchestrator-worker** pattern: the lead agent holds
the conversation and owns the final answer. Helpers are tools.

A later release adds **swarm handoffs** between helpers. Swarm handoffs need a
shared artifact store and a handoff contract. Do not build them before the
worker path works.

Status: M1 is merged (PR #85). M2 is in progress. M3 to M5 are plan only.

## Why this shape

- Parallel helpers help most on read-heavy, breadth-first work. They spend
  separate context windows and return short summaries.
- Parallel writers conflict. Keep writes on one thread until a verifier can
  check them.
- A multi-agent run can spend about 15x the tokens of a chat. Route helpers
  with a cheaper model alias, such as Smart Router `auto-cheap` or the local
  `qwen4-35b-a3b`.
- Helpers must never ask the user a question. A helper returns text or an
  error. Only the lead agent talks to the user.

## What exists today

| Piece | Where | State |
|---|---|---|
| Model -> tool -> model loop | `lib/core/services/api/generation/tool_loop_runner.dart` | works; one HTTP chat message owns it |
| Parallel look-only tools, max 8 | `parallelSafeToolNames`, `maxParallelToolCalls` in the same file | works, no model call inside |
| Headless one-shot call with tools | `ChatApiService.generateMessage(config, modelId, messages, tools, onToolCall, ...)` | works; tool loop runs inside each provider |
| Detached text-only call, no tools | `ChatApiService.generateText` | works |
| Headless conversation runner | `lib/features/scheduled_tasks/scheduled_task_runner.dart` | creates a hidden conversation with `activate: false` and calls `sendScheduledMessage` |
| Conversation extras | `conversation_rows.extras_json`, key prefix rule in `app_database.dart` | free hook for `subagent.parent_id` |
| Live progress rows | `session_todo`, `extension_entity_rows` | template for a subagent status row |
| Per-conversation busy gate | `_isConversationBusy`, `_sendInFlightClaims` | one active generation per conversation |
| Tool handler | `ToolHandlerService`, reads providers through a `BuildContext` | bound to the widget tree |
| Approval and ask-user | `ToolApprovalService`, `AskUserInteractionService` | both wait for UI |

## Gaps to close

1. **No headless agent loop.** `generateMessage` can run tools, but the
   `onToolCall` handler it needs comes from `GenerationController`, which is
   owned by the chat page. A helper needs the same handler without a page.
2. **Context-bound tool handler.** `ToolHandlerService` takes a
   `BuildContext`. Extract the provider reads behind one interface so a
   headless job can pass providers directly.
3. **No child-conversation record.** A helper needs its own message list, its
   parent link, and a hidden flag. The sidebar, search, stats, and backup
   restore must all skip child rows.
4. **No `subagent` tool.** It needs a schema, a group in
   `BuiltInToolCatalog`, a local-tool toggle row, labels, icons, and l10n keys.
5. **No parallel worker pool.** `parallelSafeToolNames` only runs instant
   tools. Worker calls need a semaphore and a timeout.
6. **No progress surface.** The user must see each helper running, done, or
   failed, and must be able to cancel one helper.

## Milestones

Each milestone is one PR. Merge in order. Stop after M1 if helpers do not
beat a single agent on a small real task set.

### M1. Headless agent runner (read-only, no UI)

Add `lib/core/services/subagent/subagent_runner.dart`:

```dart
class SubagentTask {
  final String objective;
  final String? outputFormat;
  final List<String> allowedTools; // subset of read-only tools
  final String? modelAlias;        // default: inherit lead model
}

class SubagentResult {
  final String status;   // done | failed | cancelled | timeout
  final String text;
  final String? error;
  final int toolCalls;
  final Duration elapsed;
}
```

- `SubagentRunner.run(task, {parentConversationId, assistant, cancel})` builds
  a static two-message request: a helper system prompt plus the task text.
  Then it calls `ChatApiService.generateMessage` with `tools` filtered to
  `allowedTools` and a `ToolHandlerService` built from a provider record, not
  a `BuildContext`.
- The helper system prompt states: no questions to the user, no final answer
  longer than the stated limit, cite tool results, stop when the objective is
  met.
- Allowed tools in M1: `read_file`, `list_dir`, `glob`, `grep`, `search_web`,
  `fetch_url`, `view_image`, `read_chat_context`, memory read tools. No write
  tools, no shell, no device tools, no media tools.
- Tool calls are capped (default 12) and wall time is capped (default 120 s).
  Both limits return a result, not an exception.
- Add `UsagePurpose.subagent` and one l10n label in
  `lib/features/stats/widgets/stats_labels.dart`, so stats show helper spend
  apart from chat.
- Tests in `test/core/services/subagent/subagent_runner_test.dart` with a fake
  `ChatApiService` transport: success, tool round, tool cap, timeout, cancel,
  a blocked tool name is rejected, no l10n/UI dependency.

Acceptance: a widget-free test runs a helper with two tool rounds and returns
its final text.

### M2. `subagent` tool and settings

- Add `LocalToolNames.subagent` (`'subagent'`) in
  `lib/features/home/services/local_tools_service.dart`. Add its schema,
  dispatcher branch, and platform availability (all platforms).
- Schema fields: `objective` (required), `output_format`, `tools` (enum of
  allowed read-only names), `model` (optional alias).
- Add it to `BuiltInToolNames.functions`, `BuiltInToolCatalog` (new group
  `subagent` or existing `local`), `localToolLabels.dart` (icon: `Lucide.Bot`),
  and one `_LocalToolRow` in
  `assistant_settings_edit_local_tools_tab.dart`.
- Add `l10n` keys `subagentTitle` and `subagentSubtitle` to `app_en.arb` and
  `app_zh.arb`, then run `python3 tool/l10n/translate.py sync` and `check`.
- The dispatcher runs `SubagentRunner` with the parent conversation id and the
  assistant from the call. It returns JSON: `{status, text, tool_calls,
  elapsed_ms}`. A failure returns `{status: "failed", error}` as tool content,
  not a thrown error.
- Chat card: show one collapsed row per call, "Subagent: <objective head>".
  Click opens the helper transcript. Add the card renderer next to the
  `session_todo` card in `chat_message_widget.dart`.
- Tests: dispatcher test with a fake runner; tool catalog entry exists;
  approval list does not include `subagent`.

Acceptance: in text chat, enabling the tool on one assistant and asking a
breadth question makes the lead agent call `subagent` and use the result.

### M3. Parallel workers and child records

- Put `subagent` in `parallelSafeToolNames` only after worker calls are
  idempotent (they are: read-only). Add `maxParallelSubagents = 4` as a
  semaphore inside the runner.
- Persist each helper run as a hidden conversation:
  - `createConversation(activate: false)` with extras
    `{"subagent.parent_id": "<lead id>"}`.
  - Set `title` to the objective head; store the model and status in extras.
  - Store the final text as the helper's last assistant message.
  - The helper's tool cards live on those messages and render with the same
    widgets.
- Exclusions (each is a test):
  - `getAllConversations` and the sidebar exclude conversations with
    `subagent.parent_id`.
  - Conversation search and message FTS exclude child rows.
  - `deleteConversation` on the lead deletes children in the same transaction.
  - Backup export includes children with the parent link; restore remaps the
    parent id.
  - Assistant delete cancels and removes the children.
- Add a `subagent` extension row kind for live status (like `sessionTodo`):
  `{parentConversationId, callId, objective, status, startedAt}`. Update it on
  start and finish. A provider watches it for the lead page.
- Cancel: stopping the lead generation cancels all children through
  `ToolCallCancellation`. A child tool call that already started must report
  an unknown outcome, not retry.

Acceptance: one lead turn starts 3 helpers; the UI shows 3 live rows; cancel
leaves no running child and no orphan row.

### M4. Evaluation gate

- Add 20 real breadth tasks from the user's own chats and papers, with clear
  answers. Do not hand-write toy questions.
- Compare: lead alone, lead + 1 helper, lead + 3 helpers, with the same lead
  model. Record correctness, wall time, and tokens per task.
- Use Smart Router aliases for helpers: `auto-cheap` first, then the local
  `qwen4-35b-a3b`, then the lead model. Pick the cheapest alias that keeps
  correctness within 2 points of the lead model.
- Write the result table to `docs/subagent-eval.md`. Keep the feature off by
  default if it does not win on time or correctness per token.

Acceptance: the table exists with real numbers, and the default helper model
is set from the table.

### M5. Swarm handoffs (later, only after M4 passes)

- Swarm means helpers pass work to each other without going through the lead.
- Prerequisite: a shared artifact store. Use workspace files:
  `workspace/subagents/<run_id>/<agent>.md`. A helper returns a file path and a
  100-token summary, not the full text.
- Add a `handoff` field to a helper result: `{to: <agent name>, task: ...}`.
  The runner follows the chain with a hop cap (default 3) and a total token
  cap.
- Define a fixed roster per run (names and prompts given by the lead), not an
  open-ended agent registry. A free roster produced runaway spawning in
  published systems.
- Keep writes on the lead. Swarm helpers stay read-only. A helper that must
  write proposes a patch as text; the lead applies it.

Acceptance: a 3-hop read-only research run finishes under the hop cap, and
every hop has a readable transcript.

## Out of scope

- Group chats between user-facing assistants.
- Helper-to-helper live messages during a run.
- Subagents inside the voice agent lane (`lib/features/agent/`). Voice turns
  already cap tool calls at 8. Add it only after M3.
- Parallel writes to one conversation, one workspace file, or one device.

## Design rules

- One runner for text chat, voice, and scheduled tasks. Do not copy the tool
  loop into a subagent class.
- A helper never calls `ask_user_input_v0`, `phone_control`, `device_shell`,
  `browser`, `generate_image`, `generate_video`, `generate_music`, or
  `session_todo`. Reject those names in the dispatcher even if the model
  requests them.
- The prompt carries only the task, not the lead history, unless the task
  asks for it. Pass `read_chat_context` source ids for the few messages that
  matter.
- Never let a helper start another `subagent` call. Depth is one.
- Store every helper result in the DB before returning it to the lead, so a
  reload or fork keeps the same content.

## Risks

| Risk | Mitigation |
|---|---|
| Token cost 10-15x chat | `auto-cheap` default, tool cap, time cap, per-turn helper budget (default 4) |
| Duplicate work between helpers | Lead must give each helper an objective and a boundary; prompt states this |
| Helper asks the user something | Blocked tool name and a system prompt rule |
| Orphan child rows after delete or crash | Same-transaction delete, startup sweep like `MessageFavoritesProvider` |
| Long lead turn blocks UI | Live status rows from M3; cancel stops children |
| Child rows leak into search or backup | Each exclusion has a test, listed in M3 |
