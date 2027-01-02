<p align="center">
  <img src="haha.png" alt="haha logo" width="256">
</p>

# haha

haha is a small terminal chat and agent CLI written in Zig. It streams chat completions from any OpenAI-compatible `/chat/completions` endpoint, with a full-screen TUI on a TTY and a line-oriented reader for piped stdin.

## Getting started

Both installation methods require a provider exposing an OpenAI-compatible chat completions API; see [Configuration](#configuration). Haha also builds a session system prompt with environment facts (working directory, platform, date, selected model) and loads project, local, and global instruction files at startup; see [System prompt and instruction files](#system-prompt-and-instruction-files).

### Prebuilt binaries

Download the archive for your platform from GitHub Releases:

- `haha-v<version>-linux-amd64.tar.gz`
- `haha-v<version>-macos-arm64.tar.gz`

Extract the archive and put `haha` on your `PATH`.

### Build from source

Requires Zig 0.17.1 (`minimum_zig_version` is pinned in `build.zig.zon` and in CI); `make` is optional. There are no external package dependencies or external C compiler: HTTP/TLS and OS access come from the Zig standard library, and the embedded Janet 1.43.1 C sources are vendored under `src/tool_engine/janet/` and compiled by Zig's bundled clang. Janet is distributed under the MIT license (`src/tool_engine/janet/LICENSE`). The pinned toolchain can be installed from the official Zig tarball (or `brew install zig@0.17` where available). The equivalent build, test, and format commands use the pinned `zig` binary.

```sh
make build      # release build (ReleaseSafe) at ./haha
make install    # install to ~/.local/bin/haha
```

## Usage

```text
haha [--model SPEC] [-m SPEC] [--max-steps N] [--yolo] [--plan] [chat]
haha config [--model SPEC] [-m SPEC]
haha --help | -h
```

`chat` is the default command. With a TTY on stdin, it starts the full-screen [TUI](#tui); when stdin is piped or redirected, it uses the line-oriented reader (one message per line) and prints replies to stdout. Each message is sent with the accumulated conversation history, and the streamed reply is rendered live.

- `config` prints the resolved configuration (model spec, provider, protocol, base URL, masked API key, key source, skills preset, custom header names) and exits.
- `--model` / `-m` selects a model for this run as `<provider>/<model>`.
- `--max-steps N` caps the model calls in a single turn; without it the tool loop has no step limit.
- `--yolo` starts with prompt-based permission checks skipped (deny rules still apply); toggle at runtime with `/yolo`.
- `--plan` starts in plan mode (same as `/plan` or `Ctrl+P` in the TUI); toggle at runtime with `/plan`.
- `--help` / `-h` prints usage.

### Slash commands

- `/clear` — discard the conversation history (in the TUI it clears the transcript and history, keeping usage totals); the session system prompt and loaded instructions are kept
- `/usage` — show the session token usage totals (`input`, `output`, `cache read`, `total`); printed to stdout in line mode and added to the transcript in the TUI
- `/compact` — compact the conversation history now, replacing older history with a model-written summary; works in line mode and the TUI
- `/yolo` — toggle yolo mode: prompt-based permission checks are skipped, but deny rules still apply and `allow always` rules can still be saved
- `/permissions` — show the active permission policy: default effect, yolo state, built-in/config/session rules, and any `permissions.toml` faults
- `/tasks` — in the TUI open the task picker (saved checkpoints included); in line mode print a snapshot of running, queued, finished, and saved sub-agent tasks
- `/plan` — toggle build/plan mode; entering plan mode allocates a unique plan file under `<state-dir>/plans/` and prints `plan mode on (<path>)` in line mode (TUI toggles also show the `plan ·` hint prefix)
- `/exit`, `/quit` — leave the chat loop

### Agent tool loop

The tool loop is always active; there is no `--agent` flag. Every request carries a concise system prompt and the registered OpenAI-compatible function tools: the embedded `bash`, `skill`, `todo_write`, `plan_write`, `task`, `task_message`, `task_stop`, `read`, `write`, and `edit` tools plus any user tools loaded from the global configuration directory. The model can call tools, see their results, and continue until it answers without tool calls. There is no default step limit; pass `--max-steps N` to cap model calls per turn. An endpoint that rejects `tools` surfaces its normal provider error.

`bash` is implemented as an embedded Janet tool (`src/tool_engine/tools/bash.janet`). Commands run via `/bin/sh -c` in the current working directory with a fixed 120-second timeout. stdout and stderr are combined and capped at 16 KiB, keeping the beginning and end around an omission marker. Non-zero exits, signals, timeouts, spawn failures, malformed calls, and unknown tool names become error tool results, and the loop continues so the model can recover. If `--max-steps` is reached, haha finishes the last allowed tool calls, stops the turn without an error, keeps the conversation history so the next message can continue, and reports `agent stopped after N steps (max-steps limit)`.

`read`, `write`, and `edit` are embedded Janet tools (`src/tool_engine/tools/read.janet`, `write.janet`, and `edit.janet`) that delegate to host functions backed by Zig (`src/file_tools.zig`, `src/edit_helpers.zig`, and `src/fuzzy_replace.zig`). Paths support absolute paths, relative paths resolved against the session working directory, and `~/` expanded with `HOME`. `read` requires `offset` and `limit` (use `offset=1` for the top and `limit=0` to read to the end), prints right-aligned 1-indexed line numbers, strips CRLF, caps output at 2000 lines, supports negative offsets from the end, cuts long lines at 500 bytes (8192 bytes when `limit=1`) with a cut note and truncation hints, and reports missing files, directories, and invalid UTF-8 as errors. `write` creates parent directories, supports `append`, preserves a trailing newline when overwriting a newline-ended file with content that omits one, and reports written/appended byte counts and file size. `edit` performs exact plus fuzzy string replacement (whitespace, indentation, escaped text, and context-aware approximate matches), supports `replace_all`, preserves CRLF/LF line endings, reports `lines after N shifted by +/-K` notes and a `+added -removed` diff-stat annotation, warns when a match was approximate, and never writes when the edit fails. Output is text-only: there are no rich tool bodies, diff views, syntax highlighting, click/toggle UI, restore callbacks, read tracking, or instruction-file loading on read; `multiedit`, `edit_lines`, and `insert_lines` are not implemented.

### Context management

Prompt size is tracked across the conversation from the provider-reported prompt tokens plus an estimate for messages appended since the last response. Summarization triggers before the tracked size reaches the context window minus a reserve of 20% of the window, clamped to at least 4096 tokens and at most 50% of the window, leaving room for the reply.

Before a request would cross that threshold, the conversation is summarized automatically: older history is replaced with a model-written summary while the most recent messages are kept, so the run continues without losing the thread. If a provider still reports a context-overflow error, haha recovers once by compacting the history and retrying the request. `/compact` triggers the same compaction manually in line mode and the TUI. The compaction summary prompt asks the model to repeat any todo list with each item's current status, and the continuation prompt tells it to restore that list with `todo_write` afterwards.

### Line mode

With piped or redirected stdin, chat uses the line-oriented reader (one message per line). Assistant text is written to stdout and tool progress to stderr, so piped stdout stays the answer. Reasoning is display-only and is never printed to stdout/stderr or added to message history.

There is no one to answer permission prompts in line mode, so calls that would prompt are denied with an explanatory tool result unless a matching allow rule exists or yolo mode is active (`--yolo`, `always_yolo = true` in `permissions.toml`, or `/yolo` in the input). In plan mode user Janet tools are opaque: only an exact tool-name allow rule admits them; wildcard allows, default-allow, and yolo do not bypass the plan-mode prompt, and unattended calls are denied.

### Errors and exit codes

Provider errors are shown in the transcript in the TUI or printed to stderr in line mode; the failed turn is removed from history and the loop continues. Exit codes: `0` on success, `1` for configuration, I/O, or chat startup errors, `2` for invalid command-line usage.

## Janet tools

Tools are defined in Janet and evaluated by an embedded Janet runtime. Embedded tools are loaded first in a fixed order (`bash`, `skill`, `todo_write`, `plan_write`, `task`, `task_message`, `task_stop`, `read`, `write`, `edit`), followed by user tools from the global configuration directory:

- `<config-dir>/tools/*.janet`, where `<config-dir>` follows the XDG config rules below (`$XDG_CONFIG_HOME/haha` or `~/.config/haha`).
- Only top-level regular `*.janet` files are read, sorted lexicographically. A missing `tools` directory is fine; files larger than 1 MiB are rejected.
- There is no project-local auto-loading: user tools are never discovered from the current working directory or repository.
- Each file is evaluated with its path as the source name. On a syntax, runtime, or registration error haha prints a warning to stderr naming the file, rolls back tools and prompt hints registered by that file, and continues with the remaining tools.
- Duplicate tool names are rejected. A conflicting user tool warns and is skipped; its file is rolled back. Embedded load failures are fatal at startup.

User tools execute in-process with the full privileges of the user running `haha`. Only install tool files you trust.

### Defining a tool

```janet
(haha/register-tool
  {:name "echo"
   :description "Echo a message"
   :schema {:type "object"
            :properties {:message {:type "string" :description "Text to echo"}}
            :required ["message"]}
   :header (fn [input] (get input :message))
   :handler (fn [input] (string "echo: " (get input :message)))})
```

`haha/register-tool` takes one spec table:

| Field | Meaning |
| --- | --- |
| `:name` | Required; non-empty tool name using letters, digits, `_` or `-`. |
| `:description` | Required non-empty description sent to the model. |
| `:schema` | Required JSON-Schema table describing the tool arguments. The root must be an object with `:type "object"`. A nigiri-style `:properties` array of `{:name ... :type ... :description ... :required true}` entries is also accepted and normalized into a JSON-Schema object. |
| `:handler` | Required function `(fn [input] ...)`, called synchronously with the parsed arguments. |
| `:header` | Optional function `(fn [input] summary-string)` that produces the call header summary used in line mode and the TUI. Returning `nil` falls back to the raw argument summary. |
| `:scope` | Optional function `(fn [input] ...)` that reports the permission scope of a call, used to match `permissions.toml` rules and to label the approval prompt. It returns a single scope string (or keyword/symbol), an array or tuple of scope strings, or `nil` to treat the call as a whole-tool call. The embedded `bash` tool returns `(get input :command)` so shell commands are scoped and split into segments; tools without `:scope` are always whole-tool calls. A scope function that raises or returns anything else forces an approval prompt. |
| `:audiences` | Optional tool audience restriction: `"main"`, `"research_sub"`, `"general_sub"`, `"sub"` (both sub-agent audiences), `"model"` (default, all model audiences), `"all"`, or an array of names. Tools hidden from the active audience are neither advertised nor callable by name. |
| `:kind` | Optional tool kind string; defaults to `"function"`. |
| `:timeout` | Optional positive timeout in seconds, exposed to handlers through `haha/context`. |
| `:examples` | Optional metadata stored with the tool. |

Argument JSON is converted to Janet values: objects become structs with keyword keys (`(get input :command)`), arrays become tuples, strings, booleans and numbers map naturally, `null` maps to the keyword `:null` (so object members with null values survive round-trips and remain distinguishable from omitted fields), and integers outside the exact double range become `int/s64` or `int/u64` values. `nil` values in Janet structs/tables are omitted on JSON conversion. A handler returns either:

- a string, used as both the LLM text and the displayed output, with no annotation;
- a struct/table with any of `:llm-output` / `:llm_output` / `:text` (LLM-visible text), `:output` (raw output shown in the tool block body), `:annotation` (tool block footer, such as `Exit code: 0`), and `:is-error` / `:is_error`. When no explicit LLM text is given, `:output` is used as the text and `:annotation` is appended on a new line when present.
- A Janet runtime error or panic becomes an error tool result containing the error message, so the agent loop continues.

The current synchronous tool context is available through `haha/context`, which returns `{:name :cwd :timeout}`.

### Prompt hints

Tools can register additional system prompt text:

```janet
(haha/register-prompt-hint "Prefer ripgrep for searching.")
(haha/register-prompt-hint {:slot "system" :content "Always explain failing commands."})
```

Hints are appended to the session system prompt in registration order. Supported slots are `tool_usage` (the default for a bare string) and `system`; other slots are ignored. Prompt hints also accept an optional `:audiences` field (same values as tools, default `"model"`) and are filtered by the active audience, so main-only hints do not leak into sub-agent prompts. Each hint is capped at 4 KiB and all registered hints at 16 KiB.

### Host API

Host functions are exposed as `haha/...` globals:

- `haha/run` / `haha/exec`: `(haha/run command)` or `(haha/run command {:cwd path :timeout seconds})` runs `command` with `/bin/sh -c` (default timeout 120 seconds) and returns a struct with `:status` (exit code or `nil`), `:stdout`, `:stderr`, `:output` (stdout followed by stderr), `:timed-out`, and signal info (`:signal`, `:stopped`). A spawn failure raises an error.
- `haha/truncate-output`: `(haha/truncate-output text limit)` trims long output around an omission marker using UTF-8-safe boundaries (the default limit is 16 KiB).
- `haha/fs`: `read-file`, `write-file`, `append-file`, `exists?`, `stat`, `list-dir`, `mkdir`, `remove`, and `rename` under `haha/fs/...`, throwing descriptive errors on failure.
- `haha/file`: `haha/file/read`, `haha/file/write`, and `haha/file/edit` take the tool input object and return `{:text :output :annotation :is-error}` results with the read paging, write/append, and fuzzy-edit behavior described above; the embedded `read`, `write`, and `edit` tools wrap them. The active registry cwd and env `HOME` resolve paths, and `write`/`edit` honor the active plan-file guard.
- `haha/env`: `haha/env/cwd` and `haha/env/get`.
- `haha/json`: `haha/json/encode` and `haha/json/decode`, using the same value conversion as tool arguments and results; encoding emits deterministic canonical key ordering.
- `haha/skills/info` returns `{:preset "catalog"|"on_demand"|"lexical" :supports-query bool :catalog string}` for the active skill preset, `haha/skills/catalog` returns the current catalog string, `haha/skills/search` takes a query and returns hit structs with `:name`, `:description`, `:score`, and `:matched-fields`, and `haha/skills/load` takes a skill name and returns `{:location :body}` or `nil` when missing.
- `haha/todo/update` takes the tool input object (`{:todos [...]}`), validates and stores the todo list, and returns `{:text summary :output body}` (or raises an error describing invalid input); the embedded `todo_write` tool wraps it.
- `haha/plan/write` takes the complete plan content string and writes it to the active plan file while plan mode is active (creating parent directories), raising an error in build mode; the embedded `plan_write` tool wraps it.
- In plan mode, `haha/fs/write-file`, `haha/fs/append-file`, `haha/file/write`, and `haha/file/edit` only allow the active plan path (canonical comparison resolving `..` and symlinks), `haha/fs/mkdir`/`remove`/`rename` are blocked with `write restricted to plan file in plan mode`, and read/stat/list/exists plus `read` remain unrestricted.
- `haha/subagent/options` returns the effective `[subagents]` options used by the embedded `task` tool to build its schema conditionally (`:allow-background`, `:allow-model`, `:allow-model-tier`, `:default-tier`, `:live`, `:live-lines`, `:max-concurrent`).
- `haha/subagent/run`, `haha/subagent/message`, and `haha/subagent/stop` bridge to the per-chat task manager for spawning/resuming, steering, and cancelling sub-agents.
- `haha/register-tool`, `haha/register-prompt-hint`, and `haha/context`.

For safety, `os/exit` is disabled inside tools so a tool cannot terminate `haha`, and `os/execute`, `os/shell`, and `os/spawn` are disabled in favor of `haha/run` (which provides timeout and working-directory control).

### Limitations

- Tool handlers run synchronously in the agent loop except for the `task` sub-agent tool (`background` mode); generic background bash/batch/workflows and streaming tool progress are not supported. Live sub-agent rows are compact summaries rendered under each spawning `task` tool block (at most `live_lines` activity rows collapsed, expandable with `Ctrl+O`) rather than full streaming task transcripts, which remain in the task tabs. Leaving the chat UI interrupts a running Janet handler; `haha/run` enforces command timeouts and cooperative cancellation kills the command's process group on POSIX (Linux/macOS); on Windows only the direct child process is killed. Each sub-agent has its own Janet runtime on its own thread; leaving the chat stops all tasks.
- Sub-agents run in the same workspace with the same permissions. The research sub-agent audience excludes mutating control tools (`plan_write`, `task*`) and `write`/`edit`, keeps `read` for inspection, and keeps `bash` as a shell-compatible caveat: a research sub-agent can still run shell commands and is not a hard read-only sandbox. General sub-agents see `read`, `write`, and `edit`. In plan mode sub-agent tools are unavailable. Task checkpoints are scoped to a persistent per-workspace chat id derived from the working directory, so restarts in the same workspace keep listing and resuming its checkpoints; concurrent chats launched in the same workspace share checkpoint files, but each chat has its own task manager, so live tasks are not shared or controllable across chats. Checkpoints from dead workspaces are cleaned up according to `keep_days`.
- Only the global config tools directory is loaded; project-local tools are not discovered.
- Project-level permission rules, project trust, deny-with-guidance, a permissions picker, and per-host-API capability permissions are future work. User tools and host APIs currently share the process privileges of the user running `haha`; the permission prompt only gates whether a registered tool call runs.
- Rich interactive tool buffers, click hooks, diff renderer, and persisted-session restore callbacks are not implemented; tool blocks remain text-based with a header hook and result annotation. The file tools output text only (no rich bodies, syntax highlighting, read tracking, or instruction-file loading on read), and `multiedit`/`edit_lines`/`insert_lines` are not ported.
- There are no runtime plugin slot hooks for skills (catalog/render/select); skill policies are replaceable in Zig, not at runtime from user tools, and no builtin skill content is bundled yet.


## Sub-agents and background tasks

The embedded `task` tool spawns sub-agents with their own conversation history and tool registry. It accepts `description`, `prompt`, `subagent_type` (`research`, the default, or `general`), optional `output_schema`, and — when enabled — `model_tier` (`strong`/`medium`/`weak`), exact `model`, and `background`. New tasks require a non-empty description and prompt; `resume` takes a saved task id with only `prompt`, `description`, and `background` allowed alongside it.

- **Audiences:** parent tools and prompt hints use the `main` audience; research and general sub-agents use their own audiences. `plan_write`, `task`, `task_message`, and `task_stop` are main-only; `write` and `edit` are available to `main` and `general_sub`; `read`, `bash`, `skill`, `todo_write`, and user tools default to all model audiences. Sub-agents get a dedicated system prompt for their role plus the loaded instruction files and audience-filtered prompt hints.
- **Structured output:** with `output_schema` (a JSON-Schema object root), a session-local `structured_output` tool is injected; its arguments are validated by a built-in JSON-Schema subset validator. Invalid calls return bounded inline errors (at most three lines), and the sub-agent gets up to two nudges before failing with `subagent finished without calling structured_output`. Valid output is returned as the validated JSON string.
- **Lifecycle:** foreground `task` calls block the parent tool until the sub-agent finishes and return its result and stats. Background calls (or a foreground task moved with `Ctrl+B`) return a receipt immediately and deliver the finished/failed result to the chat as a message (injected into an active turn after the current tool round, or starting a new turn when idle). `task_message` queues steering messages (`interrupt` stops the current stream/tool call and delivers the message immediately); `task_stop` requests cancellation. Results end with a `Stats: N turns, M tool calls, K failed tool calls` line.
- **Checkpoints and resume:** conversation checkpoints are saved atomically after each round under `<state-dir>/tasks/<workspace-chat-id>/<task-id>.json` (the chat id is derived persistently from the workspace working directory, so restarts keep listing and resuming them; concurrent chats in the same workspace share checkpoint files, though live task state and controls are per chat) and include history, stats, model/type, schema, and structured value. Success and intentional stop remove the checkpoint; failures, interruptions, cancellations, and manager shutdown (process exit or failure-driven teardown, which is not a user stop and delivers a failed completion) preserve it for `resume`. `[subagents] keep_days` expires old checkpoints (default 7 days; `-1` keeps them forever). Resume is scoped to the same workspace chat id and owner, claims the id in-process, and rejects running or unknown tasks with clear errors.
- **Line mode:** foreground tasks run as normal tool calls; background results are drained between input lines and after input ends (running a new turn for each result); `/tasks` prints a snapshot; permission prompts stay unattended and are denied unless allowed by a rule or yolo.
- **Live rows:** with `live = true` (the default), each running or queued task renders live activity rows nested under its spawning `task` tool block (identified by the tool-call id, after the tool block's own output, including a background receipt while the task still runs). Collapsed blocks show up to `live_lines` (default 3, clamped to 1..12) most recent activity rows summarized like the task tab (`tool> name summary`, `tool!> ...` on error, `assistant> ...`, `thinking> ...`, `· notice`) plus a `… N more steps · Ctrl+O expands` footer when truncated; expanding the block with `Ctrl+O` shows all steps. The rows update as task events arrive and disappear when the task finishes; `live = false` disables them.
- **Configuration:** add a `[subagents]` table to `providers.toml`:

```toml
[subagents]
max_concurrent = 8      # concurrent running tasks, minimum 1
keep_days = 7           # checkpoint expiry in days, -1 keeps forever
live = true             # live sub-agent rows in the parent transcript
live_lines = 3          # live activity rows per task, 1..12
allow_background = true # allow background: true and Ctrl+B detach
allow_model = false     # allow exact model: "provider/model"
allow_model_tier = true # allow model_tier selection
default_tier = "medium" # optional strong/medium/weak when model_tier is unset
```

Model tiers resolve `strong > medium > weak`, cap the requested tier at the parent model's tier when known from `providers.toml`, and fall back to the parent model when no tier is requested. Exact `model` selection overrides tiers and requires `allow_model = true`; unknown providers/models/tiers are clear errors.

## TUI

On a TTY, haha takes over the alternate screen like nigiri: the transcript fills the screen above a prompt that stays fixed at the bottom. Provider deltas stream into the transcript as they arrive, and the footer line under the input box shows the model spec, session usage, and key reminders. Restoring the terminal on exit returns to the original screen. Assistant and thinking output is rendered as markdown (emphasis, headings, lists, tables, rules, inline code) with syntax-highlighted fenced code blocks (built-in lexer).

Prompt history is kept in memory only for the current run and is not written to disk. The input box grows up to six visible input rows and scrolls internally for longer prompts.

### Keybindings

| Key | Action |
| --- | --- |
| `Enter` | Send the trimmed prompt. Empty or whitespace-only input is ignored; while a reply is streaming, Enter leaves the draft untouched until it finishes. |
| `Shift+Enter`, `Alt+Enter` | Insert a newline; `Enter` then submits the full multiline text. |
| Arrow keys, `Home`/`End` | Move the caret. `Alt+Left`/`Alt+Right` (or `Ctrl+Left`/`Ctrl+Right`) move by word. |
| `Ctrl+A`/`Ctrl+E` | Start/end of line. |
| `Ctrl+K`/`Ctrl+U`/`Ctrl+W` | Kill to end, kill to start, kill previous word. |
| `Backspace`/`Delete` | Delete backward/forward. |
| `Ctrl+Z`/`Ctrl+Y` | Undo/redo. |
| `Up`/`Down` | At the first/last input line, recall the previous/next prompt from the in-session history, preserving the current draft. Inside a multiline prompt they move the caret instead. |
| `PageUp`/`PageDown` | Scroll the transcript; new replies follow the tail again. |
| `Tab`/`Shift+Tab` | Cycle focus through tool and thinking blocks (the focused block header is highlighted). |
| `Ctrl+O` | Expand/collapse the focused block, or the latest block when none is focused. |
| `Ctrl+X` / `/tasks` | Toggle the task picker (running tasks first, saved checkpoints included). |
| `Ctrl+B` | Move the active foreground sub-agent task to the background; shows a notice when nothing can move. |
| `Ctrl+R` | In the task picker, toggle the running/queued-only filter. |
| `Enter` | In the task picker, open the selected task transcript tab; in a running task tab, the prompt line queues a steering message. |
| `Ctrl+S` | In the task picker or task tab, request cancellation of the selected task. |
| `Ctrl+D` | In the task picker or task tab, delete a finished or saved task/checkpoint. |
| `Esc` | In the task picker/tab, close it; otherwise clear input or cancel and leave. |
| `y` | Permission panel: allow this call once. |
| `s` | Permission panel: allow this call and matching calls for this session (generalized to `command *` for bash). |
| `a` | Permission panel: always allow (saved to `permissions.toml`, or session-only if the config cannot be saved). |
| `n` / `Esc` | Permission panel: deny this call. |
| `Ctrl+C` | Permission panel: deny the pending call and quit. |
| `Ctrl+T` | Toggle the todo panel when a todo list is active; the key falls through when the list is empty. |
| `Ctrl+P` | Toggle build ↔ plan mode (no-op while a permission prompt or plan review form is capturing keys). |
| `Ctrl+G` | Reopen/toggle the plan review form when a ready plan exists; while the form is visible it dismisses it. |
| Paste | Inserted as text with terminal control sequences sanitized. |
| `Esc` | Clear the current input; when it is already empty, cancel the turn and leave. |
| `Ctrl+C` | Cancel and leave. |
| Mouse | Left click any row of a collapsible block to expand/collapse it. Wheel scrolls the transcript by three rows, including when the pointer is over a block. |

While a permission request is pending, the input prompt does not receive keys; only the permission panel keys (and `Ctrl+C`) are handled. The panel wraps long scopes and shows the complete always-allow preview; `Up`/`Down` and `PageUp`/`PageDown` scroll the scopes and preview while the answer controls stay visible. In the answer controls row, the keys and their descriptions (with separators) use distinct theme colors.

### Todo panel

The embedded `todo_write` tool lets the model keep a structured todo list. The tool registers a prompt hint telling it to update the list after each step, and its header shows `N todos`. Statuses render as `[✓] completed`, `[•] in progress`, `[ ] pending`, and `[x] cancelled`; a tool call returns a summary (`Todos updated: N completed, N in progress, N pending, N cancelled`, or `Todos cleared` for an empty list) plus the marker lines as its output.

When a non-empty todo list is present, the TUI docks a rounded panel titled ` Todos ` directly above the prompt box, one row per item with the item's status style, and `Ctrl+T to hide` on its bottom border. `Ctrl+T` hides or shows the panel. While hidden, the prompt status hint gains a compact leading `todos done/total · Ctrl+T ·` segment before the model and usage text (done counts completed items only). An empty list hides the panel automatically, and a finished list (non-empty with no pending or in-progress items) retires after a turn completes normally, not after a failed or cancelled turn. `/clear` clears the list and resets its visibility.

The todo panel and `Ctrl+T` toggle are TUI-only; line mode sees the normal `todo_write` tool call and result. haha has a single session and list, with no per-task tabs.

### Tool and thinking blocks

Tool calls and streamed reasoning render as blocks with a two-column gutter indicator (a braille spinner while running, and `●` in the theme's success or error indicator color after completion or on error), a header (`bash> <command>` or `thinking> (N lines)`), and a subtly tinted background band across the transcript width. Tool headers render the tool name (`bash>`) and the argument/summary text in separate theme colors; thinking headers keep a single label color. A tool block appears as soon as the call's name streams (`bash>`) and fills in its summary when the arguments finish. Collapsed blocks show a fixed three-row body capped at three wrapped rows: a tool body shows its first three rows, and a thinking body shows its last three rows and keeps following the tail while reasoning streams.

Bodies longer than three wrapped rows show a dim footer with the visible window and affordances (`... 1-3 of 20 · click expands`); with no overflow there is no footer and no expansion. Clicking any row of a collapsible block expands it inline (the footer becomes `click collapses`). Expanding or collapsing keeps the top line in place; while following the tail, a block grows upward so the lines below stay visible.

## Plan mode

Plan mode turns the agent into a read-only planner: it inspects the workspace, drafts a plan into a dedicated markdown file, and then hands that plan back for review before implementation.

- **Toggle:** `Ctrl+P` in the TUI or `/plan` in the TUI and line mode toggles build ↔ plan; `--plan` starts a run in plan mode. The prompt hint shows a `plan ·` prefix while plan mode is active. Switching back to build keeps the plan path and revision state: the TUI emits the one-time `Plan mode ended. You may edit files again.` notice, while line mode prints `plan mode off`. `/clear` resets the plan state and allocates a fresh draft path when still in plan mode.
- **Plan file:** entering plan mode allocates a unique file at `<state-dir>/plans/<adj>-<adj>-<noun>.md` (using `<state-dir>` from the XDG state rules; 10 collision-retry attempts, with a fallback path if generation fails).
- **Prompt:** every non-compaction request in plan mode appends the plan-mode prompt (with the active plan path substituted) to the base system prompt. Because it is re-injected on each request it survives automatic compaction and `/compact`; build and compaction requests use the base prompt, and switching to build simply stops injecting it.
- **Writing:** the embedded `plan_write` tool writes the complete plan to the active plan file only. Plan mode also activates the host filesystem guard (`haha/plan/write`) described under [Host API](#host-api): writes/appends and `write`/`edit` calls are allowed only to the active plan path, directory creation/removal/renaming are blocked with `write restricted to plan file in plan mode`, and reads stay unrestricted. `bash` keeps its normal permission flow and is only instructed by the prompt to read/inspect; it is a caveat that shell commands can still modify files according to normal permissions rather than the host filesystem guard.
- **Permissions:** deny rules always win in plan mode. `plan_write` and built-in plan-file writes are auto-allowed (after deny rules; built-in `bash`, `skill`, and `todo_write` keep their existing flow, with yolo/allow rules applying to them). User Janet tools are opaque in plan mode: they require a prompt unless an **exact tool-name allow rule** matches; wildcard `*` rules, server-style blanket rules, `default = "allow"`, and yolo do **not** bypass plan mode. In line mode the existing unattended denial applies unless an exact allow rule exists.
- **Revision display:** after a successful turn in plan mode, haha reads the plan file and, when its content changed since the last shown revision, appends a markdown-rendered plan entry (`plan>`) to the transcript and opens the plan review form. Unchanged content and missing files do nothing, and failed turns never offer a plan.
- **Review form (TUI):** a docked panel titled ` Plan complete ` with three rows: `Refine plan` (dismiss and keep editing the plan), `Clear context and implement` (clear conversation history and transcript, then implement), and `Implement plan` (keep current context and implement). Keys: `↑`/`↓` select, `Enter` confirm, `Esc` or `Ctrl+G` dismiss, `Ctrl+C` quits; other keys are captured while the form is visible. Dismissing shows a compact `Plan · Ctrl+G` hint, `Ctrl+G` reopens the form while a ready plan exists (and a new plan revision re-opens it automatically). Implementing verifies the plan file is still readable (showing `plan file is not readable` otherwise), resets the form and plan state, switches to build mode, and sends ``Implement the plan at `<path>`.`` as the next user turn.
- **Limitations:** haha has no Lua/plugin hooks (`ui.plan_form*` or `nigiri.plan.*`), no cross-process session persistence, no subagent or parallel-implementation toggle, and no external-editor action. The review form is TUI-only; line mode still gets plan mode, the plan prompt, `plan_write`, and the write/permission restrictions.

## Configuration

Paths follow the XDG base directory variables:

- Config directory: `$XDG_CONFIG_HOME/haha`, or `$HOME/.config/haha` when `XDG_CONFIG_HOME` is unset
- State directory: `$XDG_STATE_HOME/haha`, or `$HOME/.local/state/haha` when `XDG_STATE_HOME` is unset

Both must be resolvable (`HOME` or the respective XDG variable set).

### `providers.toml`

Located at `<config-dir>/providers.toml`. Every top-level table is examined; tables with provider fields are providers, and unrelated tables are ignored (so a `[skills]` table never becomes a provider or affects model selection).

| Field | Description |
| --- | --- |
| `protocol` | Must be `"openai"`. Any other value (or an empty value) is rejected. |
| `base_url` | API root; `/chat/completions` is appended. Trailing slashes are stripped. |
| `api_key_env` | Name of the environment variable holding the API key. Defaults to `<UPPER_SLUG>_API_KEY` (e.g. `OPENCODE_GO_API_KEY` for slug `opencode-go`). |
| `api_key` | Inline fallback API key. |
| `default_model` | Fallback model selection, as `<provider>/<model>` or similar model spec. |
| `models` | Array of tables with `id` and optional `tier` (`strong`, `medium`, ...; defaults to `medium`). |
| `context_window` | Context window in tokens. Accepted on the provider entry and on each `models` entry; a matching model entry overrides the provider entry. Unset (or non-positive, which is ignored and treated as unset) defaults to `131072` (128k) tokens. |
| `max_retries` | Retries for a retryable failure (`429` or `5xx`) when nothing has streamed yet. Default `5`; `0` disables retries. |
| `retry_base_ms` | Base delay between retries in milliseconds; doubles per attempt. Default `2000`. |
| `retry_max_ms` | Cap on the retry delay in milliseconds. Default `60000`. |
| `headers` | Sub-table of extra HTTP headers. Values may reference environment variables as `${VAR}`. Duplicate header names (case-insensitive) are rejected. |

A custom `Authorization` header replaces the built-in `Bearer <api_key>` header.

The base URL can be overridden per run with `<UPPER_SLUG>_BASE_URL` (for example `OPENCODE_GO_BASE_URL`); a blank value falls back to `base_url` in the config file.

### Skills preset

A top-level `[skills]` table in `providers.toml` selects how skills are rendered and searched:

| Field | Description |
| --- | --- |
| `preset` | Skill routing preset: `catalog` (default), `on_demand`, or `lexical`. Any other value is rejected with an error listing the expected values. |

```toml
[skills]
preset = "catalog"
```

### Model selection

The model spec is chosen in this order:

1. `--model` / `-m` on the command line
2. Contents of `<state-dir>/model` (trimmed; empty is ignored)
3. The first provider's non-empty `default_model`
4. The first model with tier `strong`
5. The first model with tier `medium`
6. The first model of the first provider

The spec must have the form `<provider>/<model>`. The provider part is matched against table names in `providers.toml`.

### API key resolution

In order of precedence:

1. Environment variable named by `api_key_env` (or the default `<UPPER_SLUG>_API_KEY`). If the value contains commas, the first non-empty trimmed entry is used.
2. `<state-dir>/auth/<provider>.json` — a JSON object with an `api_key` string field
3. Inline `api_key` in `providers.toml`

The `config` command reports which source was used (`env:<NAME>`, `auth:<path>`, or `providers.toml`) and masks the key.

### Protocol behaviour

Each model request sends a `POST <base_url>/chat/completions` with `Authorization: Bearer <api_key>`, any configured headers, and the JSON body `{ "model": "<model>", "messages": [...], "stream": true, "stream_options": { "include_usage": true }, "tools": [...] }`. The messages include a transient system prompt and, inside an agentic turn, assistant messages with `tool_calls` plus `role: "tool"` result messages carrying `tool_call_id`. Non-2xx responses are reported with the status code and up to 4 KiB of the response body.

The SSE stream is parsed incrementally (events end on `LF`, `CRLF`, or a lone `CR`):

- `choices[0].delta.content` (or `choices[0].message` when a provider sends no delta) chunks are rendered into the TUI transcript as they arrive (or written to stdout in line mode). Leading whitespace on the first non-empty text delta is trimmed.
- Content may be a string or an array of `text` and `thinking` parts.
- `choices[0].delta.reasoning_content` (or `delta.reasoning`) chunks are rendered as display-only thinking blocks.
- `choices[0].delta.tool_calls` fragments are accumulated by index (merging non-empty `id` and `function.name`, appending `function.arguments`) and sorted into tool calls. Providers that omit a call id get a synthetic one, and a call is announced to the TUI as soon as its name streams so the block appears before the arguments finish.
- Malformed JSON chunks are skipped instead of failing the turn. An in-stream `data: {"error": ...}` frame becomes a provider error, with the status inferred from the error's `code`, `type`, or `metadata.error_type`.

A response that contains neither text nor any tool call is reported as an error. The latest SSE `usage` chunk wins (including cached prompt tokens from `prompt_tokens_details.cached_tokens` or DeepSeek's `prompt_cache_hit_tokens`) and request usage is summed across every model request in a tool turn before being shown by `/usage`; providers that ignore `stream_options` simply report no usage.

Retryable failures (`429` and `5xx`) are retried with bounded exponential backoff only when nothing has streamed for that attempt (`max_retries`, `retry_base_ms`, `retry_max_ms` on the provider entry); once any delta, reasoning, or tool-start event has gone out, the attempt is not replayed.

### System prompt and instruction files

The session system prompt is built once at startup and combines the base coding-assistant sentence, an environment block, the selected model spec, and any loaded instruction files:

```
You are a coding assistant running in a terminal. ...

Environment:
- Working directory: <cwd>
- Platform: <platform>
- Date: <YYYY-MM-DD>
- Model: <provider>/<model>
```

The environment lines are followed by instruction blocks, each starting with a blank line and a label such as `Project instructions (<absolute path>):`, `Local instructions (<absolute path>):`, or `Global instructions (<absolute path>):`.

Instruction discovery:

1. Normalize the working directory lexically and walk its ancestors toward `/`.
2. The closest ancestor containing a `.git` entry (directory or file) is the git root; directories from that root down to the working directory are searched root-first. If no ancestor has `.git`, only the working directory is searched; ancestors above the git root, or above the working directory without git, are not searched.
3. In each searched directory, the first readable matching project instruction file wins, checked in this order: `AGENTS.md`, `CLAUDE.md`, `.github/copilot-instructions.md`, `COPILOT.md`, `.cursorrules`, `.windsurfrules`, `.clinerules`, `CONVENTIONS.md`, `GEMINI.md`, `CODING_AGENT.md`. Then `<dir>/AGENTS.local.md` is loaded separately as local instructions.
4. After all project/local blocks, `<config-dir>/AGENTS.md` is loaded last as global instructions when the config directory is resolvable.

A normalized absolute path is loaded at most once, so overlapping global/worktree locations are not duplicated. Missing, unreadable, or invalid UTF-8 instruction files are skipped without failing the chat. Instruction contents are appended verbatim and are not template-rendered (literal placeholders like `{cwd}` or `{model}` in an instruction file stay literal). `/clear` resets conversation history but keeps the session system prompt.

## Skills

Skills are reusable instruction and workflow packs stored as `SKILL.md` files. A skill is the directory holding a `SKILL.md`; nested directories are scanned up to depth 16. The file has optional YAML frontmatter in the small subset haha parses:

```markdown
---
name: release
description: Cut a tagged release
tags: [git, release]
requires:
  - changelog
---
Run the release checklist...
```

Recognized keys are `name`, `description`, `tags`, and `requires`; unknown keys and non-string values are ignored. `tags` and `requires` accept a single string or a list (block or inline). A missing `name` falls back to the skill directory name, a missing `description` is empty, and files whose body is empty after trimming are skipped. Discovery skips missing/unreadable roots, invalid UTF-8 files, and broken symlinks. Symlinked skill directories and `SKILL.md` files are followed in user/config/home roots (such as a `~/.agents/skills/` symlink farm) and ignored in project roots.

### Discovery roots and precedence

Skills are discovered in this order; later records win on a name collision:

1. The reserved builtin/static layer (no builtin skill content is bundled in this version).
2. `<config-dir>/skills/` (`user`).
3. Home compatibility roots: `~/.claude/skills/`, `~/.config/opencode/skills/`, `~/.agents/skills/` (`user`).
4. Project roots: walk from the working directory up to the closest ancestor with a `.git` entry (file or directory). Each ancestor is searched nearest-first (the git root last, so the root wins over deeper directories) and at each ancestor these directories are checked in order: `.haha/skills/`, `.claude/skills/`, `.opencode/skills/`, `.agents/skills/` (`project`).

`.haha` is haha's project directory alongside the compatible `.claude`, `.opencode`, and `.agents` directories. Duplicate normalized directories are skipped.

Project skills record `scope: project` and `trust: untrusted` metadata, while user skills record `user` and `trusted`. In this version trust is recorded for callers and retrieval filters but is not enforced as a permission check.

### The `skill` tool

The embedded `skill` tool description includes the rendered catalog for the active preset. Its behavior depends on the `[skills] preset` setting in `providers.toml`:

| Preset | Catalog rendering | Search |
| --- | --- | --- |
| `catalog` (default) | Full `<available_skills>` block with `- name: description` lines, sorted by name | No; the tool schema requires `name` |
| `on_demand` | Compact name listing with tags and a search guidance line | Lexical search; schema accepts `name` or `query` |
| `lexical` | Clipped descriptions (whitespace collapsed, 80 characters with `...`) fitted to an 800-character budget | Lexical search; schema accepts `name` or `query` |

Calling the tool with `name` loads the skill and returns its location followed by its body. When the skill is missing, the tool returns an error containing `skill not found: <name>` and the current catalog. In the query presets, calling with `query` searches and returns `- name: description` lines followed by `Loading by name uses the current catalog. Search again if skill files changed.`; no matches returns `no skills matched: <query>` plus the current catalog without marking the call as an error. Each call re-discovers skill files, so new or changed `SKILL.md` files are visible on the next tool call.

### Limitations

- There are no runtime plugin slot hooks for skills; preset policies are replaceable in Zig but not from user Janet tools.
- No builtin skill content is bundled yet.
- Trust/permission enforcement for project skills and trust-gated retrieval filters are not surfaced in configuration yet.

## Security

haha asks for permission before running model-proposed `bash` commands, the `read`, `write`, and `edit` file tools, and any user-defined tools. The `read`, `write`, and `edit` tools are not built-in allows: each prompts by default and exposes its target `path` as its permission scope so path rules (`allow`/`deny`) can match, with deny rules always winning. The built-in `skill`, `todo_write`, and `plan_write` tools are allowed by default (a deny rule still overrides). Rules live in a single global file, `<config-dir>/permissions.toml` (`$XDG_CONFIG_HOME/haha/permissions.toml` or `~/.config/haha/permissions.toml`; there are no project-level rules or trust subsystem in this version).

- **TUI prompt:** `y` allows once, `s` allows for the session, `a` always allows (saved to `permissions.toml`), and `n`/`Esc` denies. A pending request blocks prompt input; `Ctrl+C` denies and quits.
- **Yolo mode:** `/yolo` toggles it in-session, `--yolo` enables it for a run, and `always_yolo = true` seeds it from the config. In the TUI, active yolo mode shows a red `yolo` prefix on the prompt hint while the rest of the hint stays dim. Deny rules always win even in yolo mode, and the `force_prompt` guard on complex shell constructs is skipped in yolo mode just like other prompts.
- **Inspection:** `/permissions` prints the default effect, yolo state, per-tool defaults, built-in/config/session rules, and any config faults.
- **Unattended calls:** in line mode (or any run without a prompt handler) a call that would prompt is denied with an explanatory tool result unless an allow rule matches or yolo mode is active.
- **Plan mode:** deny rules always win; `plan_write` and scoped built-in plan-file writes (including `write`/`edit` when their path scope matches the active plan file) are auto-allowed; built-in `bash`/`skill`/`todo_write` keep their normal flow, and `read`/`write`/`edit` on other paths still prompt; user tools are opaque and require an exact tool-name allow rule (wildcard allows, `default = "allow"`, and yolo do not bypass).
- **Always-allow saving:** saving `a` reloads and validates `permissions.toml` under a lock, merges the new rule, and replaces the file atomically in canonical form. If the file changed since it was loaded, the new rule falls back to session-only. Comments and custom formatting in that file are not preserved.

Bash calls are split into shell-aware segments on top-level `;`, `&&`, `||`, `|`, `&`, and newlines while respecting single/double quotes and backslash escapes. Complex constructs (command substitution and backticks inside or outside double quotes, subshells anywhere in a command, heredocs, unbalanced quotes, `((...))`, and shell keywords such as `for`/`if`) force a prompt for the whole command, though deny rules still inspect the segments inside them. "Always allow" generalizes a segment to `<command> *` only when its first token is a real command word; shell keywords and redirects stay literal.

`permissions.toml` schema:

```toml
default = "prompt"          # allow | deny | prompt (global default)
always_yolo = false         # seed yolo mode; deny rules still apply

[tools.bash]
default = "prompt"          # optional per-tool default
allow = ["git *", "ls"]     # bool (blanket), string, or array of scope patterns
deny = ["rm -rf *"]

[tools.skill]
allow = true                # blanket allow

[tools."*"]                 # wildcard tool section
deny = ["curl *"]
```

Tool policy tables live under `[tools.<name>]` so any registered tool name (including `default`, `always_yolo`, or names longer than 64 bytes) can round-trip without colliding with the root settings.

Scope patterns support `*`/`**` (universal), `cmd *` (matches `cmd` or anything starting with `cmd `), `prefix*` (prefix match), and exact matches. Semantic faults are non-fatal warnings (`warning: permissions.toml: ...` on stderr) and put a section "in doubt": its allows and allow default are dropped while its denies are kept. Invalid TOML syntax or an unreadable file is a startup configuration error, like `providers.toml`.

## Development

### Requirements

- Zig 0.17.1 (pinned in `build.zig.zon` as `minimum_zig_version`)
- `make` (optional, for the convenience targets)

### Make targets

| Target | Description |
| --- | --- |
| `make build` | Release build (`-Doptimize=ReleaseSafe`) at `./haha` |
| `make run` | Build and run (`ARGS="..."` to pass arguments) |
| `make check` | Compile check (`zig build`) |
| `make test` | Run the full test suite (`zig build test`) |
| `make lint` | Format check (`zig fmt --check src build.zig`) |
| `make install` | Install to `~/.local/bin/haha` |
| `make clean` | Remove `./haha`, `zig-out`, `.zig-cache`, and `zig-cache` |

`make install` honours `PREFIX` (default `~/.local`), `BINDIR` (default `$(PREFIX)/bin`) and `DESTDIR`.

### Direct commands

```sh
zig build -Doptimize=ReleaseSafe
zig build run -- --model provider/model
zig build test
zig fmt --check src build.zig
```

### Tests and lint

Run `make check`, `make test`, and `make lint` for compilation, tests, and formatting. Tests are offline by default: provider and line-mode tests use an in-process HTTP stub transport, and TUI/layout tests render into an in-memory screen. No network or real TLS calls are made by the default suite.

### Release process

1. Update `CHANGELOG.md`.
2. Bump the version in `build.zig.zon`.
3. Create the release tag `vX.Y.Z`.
4. Create the GitHub Release for `vX.Y.Z` manually.
5. Push the tag so the Release workflow uploads the `linux-amd64` and `macos-arm64` archives (`haha-vX.Y.Z-<platform>.tar.gz`) to the existing GitHub Release.

The workflow assumes the GitHub Release already exists for the pushed tag; if it does not, it fails clearly with `No GitHub Release exists for tag $GITHUB_REF_NAME` and uploads nothing.
