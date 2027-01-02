# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.0.4] - 2027-01-02

### Added

- Embedded `read`, `write`, and `edit` tools backed by `haha/file/read`, `haha/file/write`, and `haha/file/edit` host functions and new Zig modules `src/fuzzy_replace.zig`, `src/edit_helpers.zig`, and `src/file_tools.zig`.
- `read` tool: required `offset`/`limit` validation with hints, right-aligned 1-indexed line numbers, negative offsets, 2000-line cap, 500-byte line cuts (8192 bytes for `limit=1`), CRLF stripping, truncation and cut notes, and missing/directory/invalid-UTF-8 errors; registers its sections-only prompt hint.
- `write` tool: required `path`/`content`, optional `append`, parent-directory creation, trailing-newline preservation on overwrite, append with updated file size, byte-count messages, and the active plan-file guard.
- `edit` tool: full `fuzzy_replace` strategy order (exact, line-trimmed, whitespace-normalized, indentation-flexible, escape-normalized, trimmed-boundary, context-aware), reindent/drift handling, `replace_all`, CRLF/LF preservation, shift notes, approximate-match warning, `+added -removed` diff-stat annotation, and argument aliases (`file_path`, `old`, `new`) with JSON-null handling.
- Sub-agents via the embedded `task` tool with `description`, `prompt`, `subagent_type` (`research` default / `general`), optional `output_schema`, `background`, `resume`, and option-gated `model_tier`/`model` fields. Supporting embedded tools `task_message` (queued/interrupt steering) and `task_stop` are registered main-only.
- Tool and prompt-hint audiences (`main`, `research_sub`, `general_sub`, `sub`, `model`, `all`) with filtering of definitions, lookup/execution, and hints; `plan_write` and task tools are main-only, while research/general keep `bash`, `skill`, and `todo_write` (documented research/bash caveat).
- Parallel per-task Janet runtimes: each registry VM is portable across threads via saved VM snapshots with thread-local execution, targeted per-VM interrupts, and cooperative cancellation including cancellable child-process polling in `haha/run`.
- Sub-agent runtime with per-role system prompts, structured-output `structured_output` tool and JSON-Schema subset validator (`src/schema.zig`), schema/validation nudge retries, stats, atomic checkpoints saved per round (`src/checkpoint.zig`), resume, claim checks, and `keep_days` expiry.
- Per-chat `TaskManager` (`src/tasks.zig`) with foreground/background execution, `max_concurrent` semaphore queueing, foreground detach to background, task status/event/result sinks, and permission-broker hooks; shared permission manager across parent and sub-agent threads with locked session/config rule mutations.
- Turn control (`agent.TurnControl`) with cancellation, interruption, and steering-message injection after tool rounds; tool results and compaction preserve message ownership for checkpoints.
- TUI task UI (`src/task_ui.zig`): `/tasks` and `Ctrl+X` picker, running-first rows with status/duration/type/stats and `Ctrl+R` filter, per-task transcript tabs with streaming entries, per-task steering input, `Ctrl+S` stop, `Ctrl+D` delete, `Ctrl+B` detach, `N tasks · Ctrl+X` hint, ticker redraw while tasks run, and quit confirmation with running tasks.
- Multi-request TUI permission broker routing concurrent worker/task asks by id, task-labelled permission prompts, and background result delivery (inject into active turn, start new turn when idle, queue otherwise).
- Line-mode task support: foreground task tool execution, background result drains between lines/after input ends, `/tasks` snapshot output, and unattended denial preserved.
- Live sub-agent rows in the parent transcript (`[subagents] live`, default true): each running/queued task renders up to `live_lines` (1..12, default 3) most recent activity rows nested under its spawning `task` tool block, updates on task events, expands to all steps with `Ctrl+O`, and disappears on completion.
- New `[subagents]` table in `providers.toml` (`max_concurrent`, `keep_days`, `live`, `live_lines`, `allow_background`, `allow_model`, `allow_model_tier`, `default_tier`) with validation, model tier resolution/capping, reusable `resolveModel`, and exact-model gating.
- Offline tests for audiences, schema validation, checkpoints, model tier resolution, sub-agent execution/nudges/steering/permissions, task manager lifecycle/semaphore/detach/stop/resume/expiry, permission broker, TUI task state/background delivery, and line-mode task flows.

### Changed

- Embedded tool load order is now `bash`, `skill`, `todo_write`, `plan_write`, `task`, `task_message`, `task_stop`, `read`, `write`, `edit`; embedded tool count/order and prompt hint tests were updated.
- `read`, `write`, and `edit` prompt by default with their target path as a permission scope (not built-in allows; deny rules still win), and plan-mode auto-allow applies only when the path matches the active plan file. `write`/`edit` are available to `main`/`general_sub` while `read` is available to all model audiences (including research sub-agents).
- `BASE_SYSTEM_PROMPT` now mentions the `read`, `write`, `edit`, and `bash` tools, and `RESEARCH_SUBAGENT_PROMPT` mentions the `read` tool while keeping its no-modification instruction.
- `Registry` now shares a parent permission manager pointer instead of always initializing its own, with mutex-protected `allowAlways` and `describe` snapshots.
- TUI quit (Esc/Ctrl+C) asks for a second press while sub-agent tasks are running, then stops them.
- Sub-agent checkpoints are scoped to a persistent per-workspace chat id derived from the working directory instead of `default`, so restarts keep listing and resuming that workspace's checkpoints; concurrent chats in the same workspace share checkpoint files, but each chat has its own task manager so live task state and controls are not shared, while abandoned workspaces' checkpoints still expire via `keep_days`.

### Fixed

- Per-task live rows now render under the spawning task tool block instead of a shared transcript tail region, so concurrent task output is no longer interleaved or detached from its task call.
- Live task rows are keyed by a unique invocation id rather than the provider call id, so reused call ids keep their own rows, and active background task blocks stay visible when a turn fails or `/clear` clears the transcript.
- Steering and background-result messages queued during a turn now either start another round or are rejected clearly once the turn closes, instead of being silently dropped when the turn finishes; compaction turns no longer expose a turn control to injection.
- Shutting down the task manager (process exit or failure teardown) no longer marks running sub-agent tasks as intentional user stops: it cancels them, preserves their checkpoints for resume, and delivers a failed completion result.
- Task tabs accept steering while the parent prompt is locked and keep their scrollback across new events; delayed status events no longer revive completed live rows, and `allow_background = false` blocks `Ctrl+B`/detach.
- Hardened sub-agent state and tooling: bounded workspace checkpoint directory names, saturated `keep_days` expiry arithmetic, cancellation-safe permission registration, race-free task receipt/status snapshots, stream-read error reporting in `haha/run`, reserved `structured_output` tool name, no idle steering interrupt leakage into later Janet operations, and turn controllers that stay open across sub-agent nudge rounds.
- Additional sub-agent review fixes: drained steering survives compaction and interrupted streams retire announced tools with `ToolSkipped`, consumed background completions are requeued when a turn fails, `/clear` is refused while a parent turn runs, revised resumes ignore stale structured capture, `task` results report a `resumable` flag and gate the resume hint on it, and task stop/shutdown/expiry races, checkpoint cleanup, Janet active-interrupt expiry, and partial checkpoint decode leaks were fixed.

## [0.0.3] - 2027-01-01

### Added

- Plan mode (`Ctrl+P`, `/plan`, and `--plan`) with a per-session plan file under `<state-dir>/plans/` (`<adj>-<adj>-<noun>.md`), a build/plan prompt-hint segment, and persistent plan state across build/plan switches.
- Plan-mode prompt injection appended to each non-compaction request (so it survives compaction and `/compact`) with a plan-file-only workflow adapted to haha's tools.
- Embedded `plan_write` tool and `haha/plan/write` host function, plus plan-mode host filesystem guards that allow writes/appends only to the canonical active plan path and block `mkdir`/`remove`/`rename` with `write restricted to plan file in plan mode`.
- Plan-mode permissions: deny rules always win, `plan_write` and built-in plan-file writes are auto-allowed, built-in tools keep their existing flow, and user Janet tools become opaque (requiring an exact tool-name allow rule; wildcard/default-allow/yolo do not bypass).
- Plan revision display (`plan>` markdown entries) after successful plan-mode turns and a docked TUI plan review form (` Plan complete `) with **Refine plan**, **Clear context and implement**, and **Implement plan**, `Up`/`Down`/`Enter`/`Esc`/`Ctrl+G`/`Ctrl+C` handling, a `Plan · Ctrl+G` dismissed hint, and automatic reopening on new revisions.
- Embedded `todo_write` tool, prompt hint, and `haha/todo/update` host function for structured multi-step todo lists (replace-all semantics, status aliases, sanitized item content, summary output, and `N todos` call headers).
- TUI todo panel docked above the prompt with status-styled markers, a `Ctrl+T` hide/show toggle, a compact leading `todos done/total · Ctrl+T` segment in the prompt hint while hidden, automatic hiding for empty lists, and retirement of finished lists only after a normally completed turn; `/clear` also clears the list.
- Compaction prompts now preserve the todo list: the summary repeats it with each item's status and the continuation restores it with `todo_write`.
- Permission system for tool calls: a global `<config-dir>/permissions.toml` with `default`, `always_yolo`, per-tool defaults, and `allow`/`deny` rules over whole-tool or scoped patterns; shell-aware bash command segmentation with forced prompts for complex constructs; default prompt for `bash` and user tools with built-in allows for `skill` and `todo_write`; and fail-closed handling of config faults.
- TUI permission panel with `y` (allow once), `s` (session), `a` (always, persisted), `n`/`Esc` (deny), and `Ctrl+C` (deny and quit), blocking prompt input while a request is pending.
- `/yolo` slash command, `--yolo` CLI flag, `always_yolo` config seed, `/permissions` policy view, and unattended calls denied with an explanatory result in line mode.
- Embedded `bash` tool registers a `:scope` hook (`(get input :command)`) and user tools can declare an optional `:scope` function for permission matching.

### Changed

- The full-screen TUI now runs on libvaxis 0.6.0: the hand-rolled terminal backend is replaced by vaxis windows and an event loop, prompt input moves to its own module, and terminal sanitization helpers move to `src/text.zig` (dropping the Zellij frame-repair hook).
- TUI colors now come from semantic theme styles: tool headers render the tool name and argument in separate colors, tool success and error indicators use dedicated indicator colors, permission prompt keys and descriptions use distinct colors, the active `yolo` hint prefix is red while the rest of the hint stays dim, and plan mode uses a `mode_plan` hint/panel style.
- Line mode `/plan` toggles plan mode and reports `plan mode on (<path>)` / `plan mode off`; `/clear` resets plan state and allocates a fresh plan path while plan mode remains active.
- The embedded tool list now includes `plan_write` after `todo_write`; existing embedded-tool ordering/count tests were updated accordingly.

### Fixed

- Starting plan implementation from the review form while a turn is still running now shows `wait for the current turn to finish` and keeps the plan state and context intact.
- The todo panel clips oversized grapheme widths before narrowing so wide graphemes cannot overflow or panic while drawing.
- Compaction now frees the messages replaced by the compacted summary.
- Pending todo lists are stored in registry storage so the in-progress list survives across turns.

## [0.0.2] - 2027-01-01

### Added

- Embedded Janet 1.43.1 tool engine (vendored C amalgamation compiled by Zig's bundled clang, with no external package or C compiler dependency).
- Janet-defined tools with `haha/register-tool`, schema/normalization and prompt hints, synchronous `header` summaries, and host namespaces for command execution, filesystem access, environment lookup, JSON conversion, output truncation, and tool context. User tools are loaded from `<config-dir>/tools/*.janet` with per-file error isolation and rollback.
- `haha/run`/`haha/exec` shell execution through the same `/bin/sh -c` primitive with working-directory and timeout options.
- Streaming tool calls now emit a pending event as soon as the tool name streams, so the TUI shows the tool block before its arguments finish. Providers that omit tool-call ids get synthetic ids, and unnamed calls get a placeholder name.
- Retryable provider failures (`429` and `5xx`) are retried with bounded exponential backoff when nothing has streamed yet, configured per provider with `max_retries`, `retry_base_ms`, and `retry_max_ms`.
- Skills support: `SKILL.md` discovery from user, home compatibility, and project roots (`.haha`, `.claude`, `.opencode`, `.agents`), minimal YAML frontmatter parsing, and a standalone Zig skills engine with replaceable discovery/index/retriever/renderer/loader policies, `catalog`/`on_demand`/`lexical` presets, deterministic catalog renderers, and lexical BM25F retrieval with trigram fallback.
- Embedded `skill` tool and `haha/skills/{info,catalog,search,load}` host functions, with the routing preset configured through `[skills] preset` in `providers.toml` (default `catalog`; unknown preset values are rejected).

### Changed

- Tool and thinking blocks now render on a subtly tinted background band across the transcript width (truecolor and 256-color terminals).
- Collapsed tool and thinking blocks no longer scroll internally: tools show the first three wrapped rows, thinking shows the last three while tailing live reasoning, and the mouse wheel always scrolls the transcript.
- The built-in `bash` tool is now implemented as an embedded Janet tool (`src/tool_engine/tools/bash.janet`) with the same schema, description, timeout, truncation, annotation, and display behavior.
- Provider tool definitions now carry a generic serialized JSON-Schema `parameters_json` instead of bash-specific parameter types.
- SSE streaming now matches nigiri's behaviour: lone `CR`, `LF`, and `CRLF` line endings, tolerant skipping of malformed JSON chunks, in-stream `{"error": ...}` frames surfaced as provider errors with inferred statuses, `choices[0].message` as a `delta` fallback, content arrays with `text`/`thinking` parts, leading whitespace trimmed from the first text delta, and the latest usage chunk winning over earlier cumulative ones.
- The `macos-arm64` release build now runs on the `macos-26` runner, since GitHub retired the `macos-14` image on 2026-11-02 and cancellation of that job left releases without a macOS archive.

### Fixed

- TUI state, session, prompt, request/UI queues, and worker now own and release their allocations explicitly, including deep-cloned queue payloads and a per-request worker arena, so the leak-checking allocator reports no leaks at exit.
- Host HTTP body reads now return bytes as soon as they are available instead of waiting for a full 16 KiB buffer, so streamed replies appear incrementally in the TUI.
- Skill discovery now follows symlinked skill directories and `SKILL.md` files in user/config/home roots, so symlink layouts such as `~/.agents/skills/` are discovered; project roots remain symlink-free.

## [0.0.1] - 2027-01-01

### Added

- Initial public release.
- Terminal chat CLI in Blood against any OpenAI-compatible `/chat/completions` endpoint, with streaming responses over SSE.
- Markdown rendering for assistant and thinking output, including syntax-highlighted fenced code blocks.
- Multi-turn conversation history, with `/clear` to reset it, `/usage` for token tracking, and `/exit` to leave.
- Provider, model, base URL, API key, and custom header resolution from XDG config files and environment variables, plus a `config` subcommand to inspect the resolved configuration.
- Always-on agent tool loop with a single `bash` tool, with a 120-second timeout and a 16 KiB output cap.
- Full-screen TUI for interactive sessions: scrollable transcript, fixed bottom input box, cursor editing keys, in-session prompt history, collapsible tool and thinking blocks, mouse support, and focus keys.
- Line-oriented mode for piped stdin, printing replies to stdout.
- Release workflow publishing `linux` `amd64` and `macos` `arm64` archives.
- Context-window management: per-request prompt-size tracking from provider-reported usage plus an estimate for appended messages, automatic summarization before the context threshold, and a one-time overflow recovery that compacts and retries when a provider reports a context-overflow error.
- Manual compaction via the `/compact` slash command, replacing older conversation history with a model-written summary in both line mode and the TUI.
- `context_window` configuration in `providers.toml`, accepted on provider entries and `[[provider.models]]` model entries (a matching model entry overrides the provider entry; unset or non-positive values default to 131072 tokens).

### Changed

- Ported the complete `haha` application from Blood to a standalone Zig 0.17.1 project with no external package dependencies or C sources; behavior, CLI/archive compatibility, and the full test suite are preserved. The toolchain is now pinned in `build.zig.zon` and CI, and the build, test, lint, and release workflows use Zig.
- The agent tool loop no longer stops after a hardcoded eight model steps: it runs without a step limit by default, accepts `--max-steps N` to cap a turn, and stops cleanly while keeping history when the cap is reached.
