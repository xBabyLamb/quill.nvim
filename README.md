<p align="center">
  <img src="assets/banner.png" alt="quill.nvim" width="100%">
</p>

Select code, describe the change, and watch the rewrite stream in as a preview drawn over
your code. Accept or reject each hunk. The buffer is not touched until you finish
reviewing, and everything you accepted lands as one undo step.

This fork adds concurrent edits in separate ranges of one file and `@file` attachments.
It is maintained at [xBabyLamb/quill.nvim](https://github.com/xBabyLamb/quill.nvim),
based on the original [juswag/quill.nvim](https://github.com/juswag/quill.nvim).

![quill.nvim demo](assets/demo.gif)

Requires Neovim 0.10 or newer and `curl`. The `codex` and `claude_code` providers need their CLI instead.
Install `rg` (ripgrep) for project-wide fuzzy file completion. Typed file mentions work without it.

## Install

For [LazyVim](https://www.lazyvim.org/) or a [lazy.nvim](https://github.com/folke/lazy.nvim)
configuration that imports `lua/plugins`, create `~/.config/nvim/lua/plugins/quill.lua`:

```lua
return {
  {
    "xBabyLamb/quill.nvim",
    lazy = false,
    opts = {
      provider = "openai",
    },
  },
}
```

For other lazy.nvim layouts, put the inner plugin specification in your plugin list.
Replace any existing `juswag/quill.nvim` specification with this fork and remove a local
`dir` override if you want lazy.nvim to install it from GitHub. Restart Neovim, run
`:Lazy sync`, and restart again after installation.

The default OpenAI provider needs `OPENAI_API_KEY` in Neovim's environment. Export it in
your shell before starting Neovim:

```sh
export OPENAI_API_KEY="your-api-key"
nvim
```

To use your existing subscription instead, change `provider` to `"codex"`,
`"claude_code"`, or `"copilot"` and complete the sign-in described below. For a quick
offline check, use `provider = "mock"`.

lazy.nvim passes `opts` to `require("quill").setup()`, which creates the `<leader>k`
visual-mode mapping. With another plugin manager, install
`https://github.com/xBabyLamb/quill.nvim` and call `require("quill").setup({})` yourself.

## Configuration

Defaults:

```lua
require("quill").setup({
  provider = "openai",        -- a key of `providers`
  providers = {
    openai = { base_url = "https://api.openai.com/v1", model = "gpt-4o-mini", api_key_env = "OPENAI_API_KEY" },
    anthropic = { base_url = "https://api.anthropic.com/v1", model = "claude-sonnet-4-5", api_key_env = "ANTHROPIC_API_KEY" },
    codex = {},               -- ChatGPT plan through the Codex CLI (see below)
    claude_code = {},         -- Claude plan through Claude Code
    copilot = { model = "gpt-5-mini" }, -- GitHub Copilot sign-in
    mock = {},                -- offline provider used by the tests and the demo
  },
  context_lines = 20,         -- lines above and below the selection sent as context
  attachments = { max_file_bytes = 256 * 1024, max_total_bytes = 1024 * 1024 },
  mapping = "<leader>k",      -- visual-mode mapping, false to disable
  keys = {
    accept = "a", reject = "r", accept_all = "A", reject_all = "R",
    next = "]h", prev = "[h", followup = "f", cancel = { "q", "<Esc>" },
    next_session = "]q", prev_session = "[q",
  },
})
```

Examples:

```lua
-- Anthropic
opts = { provider = "anthropic" }

-- A different OpenAI model
opts = { providers = { openai = { model = "gpt-4.1" } } }

-- Ollama, or any OpenAI-compatible server (LM Studio, vLLM, OpenRouter)
opts = {
  provider = "ollama",
  providers = {
    ollama = { format = "openai", base_url = "http://localhost:11434/v1", model = "qwen2.5-coder", api_key = "ollama" },
  },
}
```

API keys are read from the environment variable named by `api_key_env`. A provider entry
with `format = "openai"` or `format = "anthropic"` reuses that wire format under its own name.

### Use a subscription instead of an API key

Three providers reuse a sign-in you already have, so no API key is needed.

| Provider | Uses | Setup |
| --- | --- | --- |
| `codex` | ChatGPT plan via the [Codex CLI](https://github.com/openai/codex) | `npm i -g @openai/codex && codex login` |
| `claude_code` | Claude Pro/Max plan via [Claude Code](https://docs.claude.com/en/docs/claude-code) | `npm i -g @anthropic-ai/claude-code`, then run `claude` and `/login` |
| `copilot` | GitHub Copilot plan | Sign in once with [copilot.vim](https://github.com/github/copilot.vim) (`:Copilot setup`) or [copilot.lua](https://github.com/zbirenbaum/copilot.lua) (`:Copilot auth`) |

```lua
opts = { provider = "codex" }
opts = { provider = "claude_code", providers = { claude_code = { model = "sonnet" } } }
opts = { provider = "copilot", providers = { copilot = { model = "gpt-4.1" } } }
```

`codex` and `claude_code` run the CLI once per request with the prompt on stdin and read
its JSON event stream. quill runs them read-only: Codex gets `--sandbox read-only`, and
Claude Code gets `--tools ""`. Each accepts:

- `cmd`: the executable, if it is not `codex` or `claude` on `$PATH`.
- `args`: replaces the default flags (listed in `:h quill-providers`).
- `model`: passed as `-m` or `--model`. Unset uses the CLI's own default.
- `timeout_ms`: kills the CLI after this long (default 120000).

Claude Code streams text as it is generated. Codex reports its answer in one piece when
the turn ends, so the preview fills in all at once. Expect a few seconds of CLI startup
on each request with either.

`copilot` reads the OAuth token that copilot.vim or copilot.lua saved in
`~/.config/github-copilot/apps.json` or `hosts.json`, exchanges it for a short-lived API
token (cached until a minute before it expires), and streams Chat Completions from
Copilot's API. That token exchange is GitHub's internal, undocumented API, not a public
one, so it can change without notice. `model` is any chat model your Copilot plan offers.

## Usage

1. Select lines in visual mode and press `<leader>k`, or run `:'<,'>Quill`.
   `:'<,'>Quill make this async` skips the prompt.
2. Type the instruction and press `<CR>`. `<Esc>` closes the prompt.
3. The proposal streams in. Removed lines get a soft red background, added lines appear as
   green virtual lines, and the changed words are marked in a stronger shade. The buffer
   text does not change.
4. Review with these keys, active in the buffer while the session is open:

| Key | Action |
| --- | --- |
| `a` / `r` | Accept or reject the current hunk, then move to the next pending one |
| `A` / `R` | Accept or reject every remaining hunk |
| `]h` / `[h` | Next or previous pending hunk |
| `]q` / `[q` | Next or previous session in file order, wrapping at the ends |
| `f` | Follow-up prompt that refines the current proposal |
| `q` / `<Esc>` | Cancel. Stops the request and clears the preview |

When no pending hunks remain, the accepted hunks are written in one change, so a single `u`
restores that session's original text. Rejecting everything writes nothing.

### Concurrent edits in one file

Start another `:Quill` or visual selection while a request is running or awaiting review.
Each non-overlapping range has its own request, preview, history, and cancellation.
Finishing a background request leaves your cursor where it is. Review keys act on the
session containing the cursor, or the nearest range when the cursor is between sessions.
`A` and `R` resolve all hunks in that session. Use `]q` / `[q` to move between sessions.

Accepting a change moves other ranges with their original text, including adjacent ranges.
Overlapping requests are refused. Editing a session's selected text yourself cancels that
session to preserve your changes. `:QuillCancel` cancels the nearest session;
`:QuillCancel!` cancels every session in the current buffer.

### Attach files with `@`

Mention files in the floating prompt, a direct command, or a follow-up:

```vim
:'<,'>Quill match the interface in @src/types.lua
:10,20Quill use @src/types.lua#5-25 and @"docs/api notes.md"
```

Type `@` in the prompt to open the bordered file picker, then keep typing to filter.
`<Tab>` / `<S-Tab>` select a candidate; `<CR>` accepts a selected file. Press `<CR>` again to send the prompt.
If no candidate is selected, `<CR>` sends the instruction directly. Spaces in selected
filenames are quoted automatically. Project-wide fuzzy search uses `rg` asynchronously
and respects ignore files. Without `rg`, completion matches paths in a directory.
The picker shows up to eight rows and scrolls to the selected file. It opens above the
prompt when space below is limited. Its border is drawn by Quill, independently of the
native completion menu and its global settings.
The input prompt, file picker, and generation indicator share a thicker, higher-contrast
outline, styled by the `QuillBorder` highlight group.

Bare paths resolve from the source file's Git root (or Neovim's working directory), then
its directory, then the working directory. `@./file.lua` and `@../file.lua` resolve from
the source file's directory. Absolute paths and `@~/path` work too. These base directories
are captured when the session starts. Use `#12` for one line or `#12-30` for an inclusive
range. Write `\@` for a literal at sign; email addresses are left alone.

Every provider receives file contents, names, and line ranges. Loaded buffers contribute
their unsaved text. Files are reference context; accepting a proposal only changes the
selected source range. Each turn keeps its attachment snapshot; mention a file again in a
follow-up to capture fresh contents. Missing files, binary files, invalid ranges, and files
exceeding `attachments.max_file_bytes` stop dispatch with an error. `max_total_bytes` limits
the combined attached text per instruction. Defaults are 256 KiB per source file or buffer
and 1 MiB of attached text per instruction, respectively.

## How it works

[Architecture diagram source](docs/arch.mmd)

| Module | Role |
| --- | --- |
| `quill/init.lua` | Concurrent session controller. A transition table (`prompting → streaming → reviewing → closed`, with follow-up looping back to `prompting`) owns every state change. Extmarks track separate ranges as earlier edits move them. |
| `quill/context.lua` | Builds the request: filetype, surrounding lines, diagnostics in the range, the enclosing Treesitter node, the selection, and the instruction. Follow-ups add the previous proposal as an assistant turn. |
| `quill/mentions.lua` | Parses file mentions, snapshots file/buffer contents and line ranges, and indexes completion candidates asynchronously. |
| `quill/providers/` | `stream(request, opts, callbacks) -> { cancel }`. `http.lua` runs curl through `vim.system` and decodes server-sent events; each wire format is one table entry. `cli.lua` runs the Codex and Claude Code CLIs and parses their JSONL events; each CLI is one table entry. `copilot.lua` exchanges the Copilot token, then streams through `http.lua`. `mock.lua` streams a canned reply on a timer. |
| `quill/hunks.lua` | Pure diff model. `compute` turns `vim.diff` output into hunks, `merge` builds the final text from the accepted ones, `inline` finds the changed words in a line pair. |
| `quill/render.lua` | Draws the preview with extmarks only: line and word highlights, virtual lines, signs, key chips, and the status float. |
| `quill/prompt.lua` | The floating instruction input. |
| `quill/picker.lua` | The bordered file picker, with bounded height, scrolling, and selection previews. |

Highlights are mixed from your colorscheme's `DiagnosticError` and `DiagnosticOk` colors over
its `Normal` background and recomputed on `ColorScheme`. Every group is named `Quill*` and
defined with `default = true`, so you can override it. See `:help quill-highlights`.

## Development

```sh
./test.sh                 # headless suites in tests/test_*.lua
NVIM=/path/to/nvim ./test.sh
```

The suites drive the plugin through real keystrokes with the mock provider, and run curl
against a local server (`tests/sse_server.py`) for both wire formats and for Copilot's
token exchange. Fake `codex` and `claude` executables in `tests/bin/` replay event streams
from `tests/fixtures/`. They need `nvim`, `curl`, and `python3`. `demo/record.sh` re-records the demo (tmux, asciinema 3, agg, ffmpeg).
File-index tests also need `rg`. Prompt tests use a child Neovim's input loop to check the
completion popup. Concurrency tests finish requests out of order and check anchors,
cancellation, follow-ups, and undo.

### Manual check in LazyVim

Temporarily use these options in your plugin specification, then restart Neovim:

```lua
opts = {
  provider = "mock",
  providers = { mock = { interval_ms = 80, chunk_size = 4 } },
}
```

1. Open a test file with at least seven lines. Run `:1,3Quill first edit`, then immediately
   `:5,7Quill second edit`. Both requests should stream and keep their previews.
2. Use `]q` / `[q`, accept one with `A`, and reject the other with `R`. Only the accepted
   region changes. Press `u` to undo it. Try `:QuillCancel!` with two active requests too.
3. Create `file2.lua` beside the test file. Cancel existing sessions and run
   `:1,3Quill use @./file2.lua#1`. The mock echoes the instruction; inspect the attachment:

   ```vim
   :lua vim.print(require("quill").get_session().history[1].attachments)
   ```

4. Cancel that session, run `:1,3Quill`, and type `use @` to try file completion.
   Select a file with `<Tab>`, accept it with `<CR>`, then submit with `<CR>`.
5. After cancelling, try `:1,3Quill use @./does-not-exist.lua`. Expect an attachment error
   without dispatching a request. Switch back to your usual provider to check that a model
   uses the attached contents in its proposal.

## Limitations

- Hunks are line diffs, and selections are widened to whole lines.
- A follow-up re-diffs against the original selection and resets hunk decisions.
- Editing text inside a pending range cancels that session.
- Session keys shadow normal-mode keys while a session is open.

## Roadmap

- Generate at the cursor without a selection
- Next-edit suggestions
- Saved prompts
- A documented Lua API

## License

[MIT](LICENSE)
