# Superapp token-usage optimization plan

Status: phase 1 merged in PR #94. Phase 2 implemented in this PR. Phases 3-4 are follow-up work.

## Baseline

Smart-router log sample from 2026-12-23 (`logs/routes.jsonl`, 1222 requests):

| Metric | Value |
|---|---|
| Prompt tokens | 185.0 M |
| Completion tokens | 1.6 M |
| Fresh input tokens | 8.5 M (95.4% cache-read) |
| Median / p90 / max prompt | 120 k / 385 k / 575 k |
| Requests over 48 k | 882 (72%) |
| Cost | $7.18 |
| Largest session | 210 requests, median 440 k, $2.83 (39% of cost) |

Output is small: median 360 tokens. The input context is the problem.

The automatic compressor starts from the model window times
`triggerInputRatio` (0.8). Cloud models expose a 1 M window, and unknown
models fall back to 1,048,576 tokens. Long chats therefore grow to hundreds
of thousands of tokens before compaction starts.

## Decision

Use **128 k tokens** as the default automatic-compression budget ceiling.

- Compaction starts at 128 k estimated input, even when the model window is
  larger.
- The budget is a ceiling, not a target. The existing `triggerInputRatio` still
  applies when the model window is smaller than the budget.
- `contextBudgetTokens = 0` disables the ceiling.
- The value is stored in `CompressionConfig`, so conversation overrides and
  compression recipes inherit it like other settings.

Measured impact of a 128 k ceiling on the baseline log: 41.9% fewer prompt
tokens. A 200 k ceiling removes 26.4%, and a 256 k ceiling removes 20.2%.

## Phase 1 (this PR)

- Add `contextBudgetTokens` to `CompressionConfig` with default 128000.
- Make `CompressionInputBudget` use `min(model-window threshold, budget)`.
- Use the same threshold for the request pre-check and for compaction targets.
- Unit tests for defaults, overrides, validation, and trigger behavior.

Not in this PR: a settings UI row. The default applies immediately, and the
value can already be changed through config serialization.

## Phase 2 (this PR): remove dead weight inside the context

1. **Replace consumed tool results with reference handles.** Keep the two most
   recent tool rounds full. Swap older consumed results for
   `read_chat_context` handles. `replaceConsumedTools` now defaults to on, and
   a one-time settings migration applies the new default to old profiles.
2. **Cap shell output per call.** Device shell streams return at most 16 KB
   head and tail each (32 KB per call) with a run-narrower-command hint.
   Workspace shell already offloads output over 32 KB to an `outputs/*.txt`
   file and returns a head and tail preview plus the file handle.
3. **Stop replaying old reasoning.** Chat Completions history now keeps
   reasoning only for the two most recent assistant turns and the active tool
   loop. Signed reasoning blocks stay intact. Model replay defaults are
   unchanged, so providers that require full replay keep it.
4. **Reuse image references across turns.** When the same local image file
   appears more than once in one request, only the first occurrence sends
   pixels. Later occurrences become a text reference to the earlier handle.
   Provider file-ID reuse remains a later step.

## Phase 3: router and cache

- Raise smart-router `local_max_context_tokens` from 48 k to 128 k. Earlier
  replay estimated about 49% cloud-cost saving.
- Keep memory and time suffixes at the tail of the request. Do not break the
  cached prefix between turns. Keep the cache hit rate near 95%.
- Compact rarely. Each compaction changes the prefix and starts a new cache.

## Phase 4: visibility

- Show the active context budget in the compression settings page.
- Add a per-request token and cache-hit panel to the stats page.
- Track prompt tokens per request, compaction count, and cache hit rate.

## Test plan

Automated checks in this PR:

- `test/core/models/compression_config_test.dart`
  - default budget, JSON round trip, override inheritance, zero disables,
    negative values rejected;
  - large model window triggers at 128 k, not at the window ratio;
  - small model window keeps the ratio threshold;
  - custom budget and target calculation.
- Existing compression model, repository, widget, and chat controller tests
  run in the PR Checks matrix.

Phase 2 tests added in this PR:

- `test/core/services/chat/chat_context_reader_test.dart`: the two newest tool
  rounds stay full and older consumed results become resolvable handles.
- `test/core/models/compression_config_test.dart`: consumed tool references
  default on and explicit off persists.
- `test/core/services/workspace/output_buffer_test.dart` and
  `test/features/home/local_tools_shizuku_test.dart`: UTF-8 safe 16 KB
  head-and-tail cap for device shell output.
- `test/openai_deepseek_compat_test.dart`: old reasoning beyond the two newest
  assistant turns is omitted while recent reasoning stays.
- `test/core/services/api/request_image_context_test.dart`: repeated local
  images reuse one pixel payload and later occurrences become references.

## Verification plan

1. Run the PR Checks matrix on AWS. Confirm format, l10n, analyze, and all 12
   test shards pass.
2. Replay `logs/routes.jsonl` with a 128 k cap. Compare prompt-token total,
   p50/p90 prompt size, cloud share, and cost against the baseline table.
3. Install the signed fork APK on the S23.
4. Run one long chat past 128 k tokens. Confirm:
   - automatic compression starts at about 128 k, not near the model window;
   - the summary preserves recent turns and key decisions;
   - the next request keeps a stable prefix and high cache-read ratio.
5. Check the stats page and router `/router/stats` after the run. Expect
   prompt tokens per request to fall by about 40%, with no quality complaint.
6. Rollback: set `contextBudgetTokens = 0` or revert this commit. The setting
   is additive and old stored configs still load.
