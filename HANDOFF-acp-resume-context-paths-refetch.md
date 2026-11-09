# Handoff: ACP `/resume` + `context_paths` re-fetches URLs from old transcript

## Objective

Fix or design around: after **ACP session resume** (`/resume`), the **first user submit** re-runs URL/file link attachment for markdown links in **restored chat history**, causing fetch errors, Dunst noise, and stale `<url>…</url>` lines in the split-input **Context** block — even when the user did not add those URLs on the current turn.

Related user setup (dotfiles, not upstream): custom **webclaw** HTTP fetch adapter instead of default **markitdown** — see `~/.dotfiles/config/nvim/lua/plugins/codecompanion/` commits `dddb227e` / `bce547b1` (amended subject + `docs/Commits.md` rationale rule). That change removed `markitdown` ENOENT and surfaces **real** fetch failures (e.g. HTTP 404).

## Reported symptom (2026-11-09)

- **Session:** resumed ACP chat titled **"Chrome Undo Shortcut"** (`/resume`).
- **First message after resume** (user did not paste URLs):
  - Input split shows context line user did not add:
    - `> - <url>https://chromewebstore.google.com/detail/shortkeys-custom-keyboard/logpjaacgmcbpdkdiiadiajohnfonifon</url>`
  - Log / notifications (webclaw adapter):
    - `Failed to run webclaw (exit 1): the target returned HTTP 404 instead of a successful page`
    - `Error fetching URL: https://wiki.hypr.land/Configuring/Binds/`
- **CLI verification:** `webclaw 'https://wiki.hypr.land/Configuring/Binds/' -f markdown` exits **1** with same 404 message (dead link in old thread, not adapter regression).

## Root cause (mechanism)

### 1. Documented product behaviour: “Adding via paths”

On every user submit, before the LLM request:

```lua
-- lua/codecompanion/interactions/chat/init.lua (submit)
context_paths.attach({ chat = self, message = message_to_submit })
```

`context_paths` ( `lua/codecompanion/interactions/chat/helpers/context_paths.lua` ):

1. Parses **markdown inline links** in the chat buffer from `chat.header_line` to EOF (`parser.context_paths`).
2. For each `[text](destination)`:
   - Local file → `/file` slash path (`attach_file`).
   - `http(s)://…` → synchronous `/fetch` (`attach_url` → configured fetch adapter; default `markitdown`).

Docs: `doc/usage/chat-buffer/index.md` — “Adding via Paths”.

**Important:** This is **not** “user pasted a URL in the input today”. Any `https://` markdown link in the **Tree-sitter scan range** is re-fetched on submit. Skill autocomplete (`[skill](~/.agents/.../SKILL.md)`) triggers **file** attach for local paths; **https** links in range trigger **fetch**.

### 2. ACP resume leaves `header_line` too low

Flow in `lua/codecompanion/interactions/chat/acp/render.lua`:

```lua
function M.restore_session(chat, updates)
  chat:clear()              -- header_line = 1, context_items = {}, messages = {}
  -- replay user/agent chunks via add_buf_message …
  chat:ready_for_input()
end
```

`Chat:clear()` (`init.lua`) sets `header_line = 1`.

`ready_for_input()` (`init.lua`):

```lua
if not opts.auto_submit and self._last_role ~= config.constants.USER_ROLE then
  self.cycle = self.cycle + 1
  self:add_buf_message({ role = config.constants.USER_ROLE, content = "" })
  self.header_line = (self.builder.state.current_header_line or 0) + 1
  self.context:render()
  …
end
```

When the **last restored chunk is a user message**, `_last_role == USER_ROLE` → this block **does not run** → **`header_line` stays `1`**.

First submit after resume:

- `parser.context_paths(chat, { start_range = chat.header_line })` scans from line **1** through **entire restored transcript**.
- Every historical `[…](https://…)` (Hypr wiki, Chrome Web Store, etc.) is **fetched again**.
- Failures log errors; successful fetches re-add `<url>…</url>` context items (`slash_commands/builtin/fetch.lua` → `context:add` → `context:render()` into split input).

### 3. Why split-input shows ghost URL context

Context blockquote in **input** buffer (`> - <id>`) comes from `context:render()` → `prompt:render_context`. URL fetches use ids like `<url>https://…</url>`. Re-fetch on submit can **re-populate** `context_items` and re-render into input, even though the user did not type that URL on this turn.

### 4. Split vs buffer layout (dotfiles)

Dotfiles `codecompanion.setup` uses `display.chat.input.layout = "split"`. Installed upstream pack has `prompt/split.lua`; **this fork** (`impankratov/codecompanion.nvim`) may differ on branch — verify `header_line` / `prepare_submit` when testing. The **`header_line = 1` after resume** bug is layout-agnostic: scan range is always tied to `header_line`.

## Reproduction sketch

1. ACP chat (e.g. `cursor_cli` / `opencode`).
2. Conversation with at least one markdown link `https://…` in a user or visible assistant message (or message restored into buffer).
3. `/resume` same session **before** any new submit on that buffer (`resume.lua` enforces cycle / no prior submit when ACP).
4. Send a new short message (no URLs).
5. Observe: fetch logs for **old** URLs; optional Context lines for `<url>…</url>`.

Variant: session ends on **user** message after restore → more likely `header_line == 1`.

## Suggested upstream fixes (pick one or combine)

### A. Fix resume bookkeeping (minimal)

At end of `restore_session`, always set header for the **next** user turn, e.g.:

- Call the same logic as `ready_for_input` when `_last_role == USER` (bump `header_line` / empty user header), **or**
- `chat.prompt:set_header_line()` if split layout exposes it, **or**
- Set `header_line` from `parser.headers(chat)` for last user section (mirror `BufferPrompt:set_header_line` when `args.messages` set).

Also consider calling after `restore_session` before `ready_for_input`, or inside `ready_for_input` when `opts.restored == true`.

### B. Narrow `context_paths.attach` scope (behaviour change)

Only scan links in the **current** `message_to_submit.content` (or treesitter range of the pending user block in input/chat), **not** `header_line..EOF` of full buffer. Would match user expectation: “attach links **I** just sent”, not “re-attach entire transcript”.

Trade-off: documented “Adding via paths” might intend scanning the user section in buffer; confirm with maintainer.

### C. Do not re-fetch URLs already in `context_items` / message history

Cache by url id or skip `attach_url` when message stack already has `<attachment url="…">` for that URL.

### D. Soften attach on fetch failure

`attach_url` already sets status “Could not resolve URL”; consider **not** ERROR-level log for expected 404 on optional attach (still warn once).

## Tests to add

Location ideas: `tests/interactions/chat/helpers/test_context_paths.lua` (new) or extend `tests/interactions/chat/test_context.lua`.

Cases:

1. **After simulated ACP restore** with buffer containing historical `[x](https://example.com)` and `header_line == 1`, first `context_paths.attach` must **not** include links above the new user header (regression).
2. **After restore** with `_last_role == assistant`, `header_line` past history → attach only sees new user links.
3. Optional: resume integration with stub fetch adapter (no network).

MiniTest pattern: see `tests/interactions/chat/helpers/test_context.lua`, `tests/helpers.lua`.

## Events (for user autocmds)

`resume.lua`:

```lua
utils.fire("ACPChatRestored", { bufnr, id, session_id, title })
```

`utils.fire` → `User` autocmd pattern **`CodeCompanionACPChatRestored`** (`lua/codecompanion/utils/init.lua` prepends `"CodeCompanion"`).

Documented: `doc/usage/events.md` — table says `CodeCompanionACPChatRestored`.

## Dotfiles workaround (verify / fix)

File: `~/.dotfiles/config/nvim/lua/plugins/codecompanion/init.lua`

Intent: on `ACPChatRestored`, call `chat.prompt:set_header_line()` so the next attach scan starts at end of restored buffer.

**Bug:** autocmd `pattern = "ACPChatRestored"` does **not** match; must be:

```lua
pattern = "CodeCompanionACPChatRestored",
```

Until upstream fix lands, correct pattern + reload config. Deeper fix still belongs in `restore_session` / `ready_for_input`.

## Adjacent context (same user thread, not this bug)

| Topic | Notes |
|--------|--------|
| markitdown ENOENT | Default fetch adapter; dotfiles uses **webclaw** CLI adapter (`adapters/webclaw.lua`). |
| Blink `/` skill completion | Inserts `[skill](path/SKILL.md)` → **file** attach on send; unrelated to https refetch unless transcript has https links. |
| ACP `\` vs `~/.agents` skills | Different catalogs; Blink lists disk skills; not part of resume bug. |
| MCP webclaw | Agent-time scrape; separate from pre-submit `context_paths` fetch. |

## Repo / branch state

- Fork handoff template: `HANDOFF-chat-window-reuse.md` (window reuse PR — separate work).
- Clone: `/home/impankratov/projects/codecompanion.nvim`
- Remote: `impankratov/codecompanion.nvim` → upstream `olimorris/codecompanion.nvim`
- Dotfiles may pin pack `src` to fork branch; confirm `~/.dotfiles/config/nvim/lua/plugins/codecompanion/init.lua` + `nvim-pack-lock.json` when developing.

## Suggested skills (next agent)

| Skill | Use for |
|--------|---------|
| `handoff` | If handing off again after implementation |
| `git-commit` | Dotfiles / fork commits per `docs/Commits.md` rationale rule |
| `git-pr` | Upstream PR to olimorris |
| `ponytail-review` | Pre-PR review of `restore_session` / `context_paths` change |
| `tdd` | MiniTest cases above |
| `systematic-debugging` | If repro differs on split vs buffer layout |

## Next moves

1. Reproduce on current `main` / active fork branch with MiniTest or manual `/resume` script.
2. Implement **A** (resume `header_line`) and/or **B** (narrow scan) — discuss with upstream if **B** changes documented behaviour.
3. Add tests; `make test`.
4. Fix dotfiles autocmd pattern to `CodeCompanionACPChatRestored` (or remove workaround once upstream merged).
5. Optional: GitHub issue / discussion on `olimorris/codecompanion.nvim` linking this handoff.

## Key file index

| Path | Role |
|------|------|
| `lua/codecompanion/interactions/chat/acp/render.lua` | `restore_session` |
| `lua/codecompanion/interactions/chat/slash_commands/builtin/resume.lua` | ACP resume + event |
| `lua/codecompanion/interactions/chat/init.lua` | `submit`, `clear`, `ready_for_input`, `header_line` update |
| `lua/codecompanion/interactions/chat/helpers/context_paths.lua` | Link attach on send |
| `lua/codecompanion/interactions/chat/parser.lua` | `context_paths()` Tree-sitter scan |
| `lua/codecompanion/interactions/chat/slash_commands/builtin/fetch.lua` | `fetch_sync`, `<url>` context ids |
| `lua/codecompanion/interactions/chat/context.lua` | Context blockquote render |
| `lua/codecompanion/adapters/http/markitdown.lua` | Reference CLI fetch adapter |
| `doc/usage/chat-buffer/index.md` | “Adding via Paths” |
| `doc/usage/events.md` | `CodeCompanionACPChatRestored` |
