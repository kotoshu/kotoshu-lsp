# kotoshu-lsp

Language Server Protocol server wrapping the [Kotoshu](https://github.com/kotoshu/kotoshu) spell checker.

## Status

MVP. Implements `initialize`, `textDocument/didOpen|didChange|didClose`,
`textDocument/publishDiagnostics`, `textDocument/codeAction`,
`textDocument/hover`. Wraps `Kotoshu.check` directly.

Lives in the `kotoshu/` workspace as a sibling of the `kotoshu` library
gem. See `TODO.impl/60-lsp-server.md` for the full plan.

## Install

```bash
gem install kotoshu-lsp
# or from source:
cd kotoshu-lsp && bundle install && bundle exec rake install
```

Requires the `kotoshu` gem (auto-installed as a runtime dep).

## Editor wiring

### Neovim (built-in LSP)

```lua
require('lspconfig').kotoshu.setup({
  cmd = { 'kotoshu-lsp' },
  filetypes = { 'text', 'markdown', 'asciidoc' },
})
```

If `lspconfig` does not yet have a `kotoshu` entry, wire it manually:

```lua
vim.lsp.start({
  name = 'kotoshu',
  cmd = { 'kotoshu-lsp' },
  root_dir = vim.fs.dirname(vim.fs.find({ '.git' }, { upward = true })[1]),
})
```

### VS Code

Install the `kotoshu-lsp` extension (when published — `61-editor-ecosystem.md`).
Or wire it manually via `languageServerExample` extension boilerplate
with ` LanguageId: ['plaintext', 'markdown']` and
`command: 'kotoshu-lsp'`.

### Emacs (`lsp-mode`)

```elisp
(with-eval-after-load 'lsp-mode
  (add-to-list 'lsp-language-id-configuration
               '(text-mode . "plaintext"))
  (lsp-register-client
   (make-lsp-client :new-connection (lsp-stdio-connection '("kotoshu-lsp"))
                    :activation-fn (lsp-activate-on "plaintext" "markdown")
                    :server-id 'kotoshu)))
```

### Emacs (`eglot`)

```elisp
(add-to-list 'eglot-server-programs
             '((text-mode markdown-mode) . ("kotoshu-lsp")))
```

### Helix

In `~/.config/helix/languages.toml`, register the server and attach it to the languages you check:

```toml
[language-server.kotoshu]
command = "kotoshu-lsp"

[[language]]
name = "markdown"
language-servers = ["kotoshu"]
```

Environment variables (`KOTOSHU_OFFLINE`, `KOTOSHU_LSP_GRAMMAR`, ...) go under
`[language-server.kotoshu.env]`.

### Zed

In `~/.config/zed/settings.json`, register the binary under `lsp` and add the server to the
language's `language_servers` list:

```json
{
  "lsp": {
    "kotoshu-lsp": {
      "binary": { "path": "kotoshu-lsp" }
    }
  },
  "languages": {
    "Markdown": {
      "language_servers": ["kotoshu-lsp", "..."]
    }
  }
}
```

## Configuration

| Env var | Default | Purpose |
|---|---|---|
| `KOTOSHU_LSP_LOG` | unset | Path to write a per-session log |
| `KOTOSHU_LSP_LOG_LEVEL` | `info` | `debug` / `info` / `warn` / `error` |
| `KOTOSHU_OFFLINE` | unset | Never trigger downloads; misspelled words still flagged against cached dictionaries |
| `KOTOSHU_LSP_GRAMMAR` | `1` | `0` disables the neural grammar diagnostics |
| `KOTOSHU_LSP_PROFILE` | unset | Rule pack for rule diagnostics (`plain`, `iso`, `oiml`, `legal`) |
| `KOTOSHU_LSP_RULES` | unset | Rule pack name or comma-separated rule ids (alternative to the profile) |

## Neural grammar diagnostics

When the kotoshu gem carries `Kotoshu.grammar_correct` and a neural
grammar model is present in the gem cache for the document language
(`<cache>/grammar/<language>`, fetched with `kotoshu grammar fetch
LANGUAGE`), `textDocument/publishDiagnostics` also carries the neural
grammar edits: one diagnostic per edit, `code: "grammar"`, `source:
"kotoshu-grammar"`, a message such as `Grammar: replace 'go' with
'goes'`, the replacement in `data.suggestions`. Without a model (or on
an older gem) diagnostics are exactly as before. Set
`KOTOSHU_LSP_GRAMMAR=0` to turn the grammar pass off.

## Rule-pack diagnostics

With `KOTOSHU_LSP_PROFILE` (or `KOTOSHU_LSP_RULES`), or the same keys in
`initializationOptions` / `workspace/didChangeConfiguration` under
`settings.kotoshu` (`{ "profile": "iso" }` or `{ "rules": ["ISO_SHALL_NOT_MUST"] }`),
and a kotoshu gem carrying `Kotoshu.grammar_result` (issues #524/#530),
`textDocument/publishDiagnostics` also carries the rule-pack findings:
one diagnostic per finding, `code` is the stable rule id, `source` is
`kotoshu-rules`, `severity` follows the finding (error -> 1, warning ->
2), the advisory WCAG relation is named in the message and in
`data.wcag`, and `data` carries `suggestions`, `rationale` and
`rule_id`. The document format follows the language id or file
extension: AsciiDoc and Markdown documents are checked on prose only
(code blocks, attribute entries, comments and inline code skipped), and
the `plain` profile relates findings to the advisory WCAG 3.1
guidelines. On a kotoshu gem without the rule-pack surface the setting
is ignored and diagnostics are exactly as before.

## Protocol surface

| Method | Status |
|---|---|
| `initialize` | ✅ |
| `initialized` / `shutdown` / `exit` | ✅ |
| `textDocument/didOpen` | ✅ publishes diagnostics |
| `textDocument/didChange` (full sync) | ✅ republishes |
| `textDocument/didClose` | ✅ clears diagnostics |
| `workspace/didChangeConfiguration` | ✅ updates the rule pack and republishes |
| `textDocument/publishDiagnostics` | ✅ one diag per misspelled word, top-N suggestions in `data.suggestions` |
| `textDocument/codeAction` | ✅ one quickfix per suggestion + add-to-personal-dictionary |
| `textDocument/hover` | ✅ shows top-N suggestions on a flagged word |
| `textDocument/completion` | not implemented (returns `nil`) |

## License

BSD-2-Clause, same as Kotoshu.
