# incognito.nvim

> К нам едет ревизор. Инкогнито.
>
> An inspector is coming to see us. Incognito.
> — Gogol, *The Government Inspector*

Review Git changes in ordinary Neovim buffers, with your LSP and motions.
[gitsigns](https://github.com/lewis6991/gitsigns.nvim) marks changed lines;
[difftastic](https://github.com/Wilfred/difftastic) dims formatting-only changes.
Browse files, track what you have reviewed, or step through commits in an
editable worktree while keeping your checkout intact. No forge connection needed.

## Install

Requires **Neovim 0.11+**. With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
    "nrydanov/incognito.nvim",
    dependencies = { "lewis6991/gitsigns.nvim", "folke/snacks.nvim" },
    lazy = false,
    opts = {},
}
```

For structural review, install `difft` (difftastic) on `PATH`.
Run `:checkhealth incognito` to check dependencies.

## Start reviewing

Open a file on your feature branch and run:

```vim
:Incognito on origin/main
```

Changes are shown against the merge-base with the target. Use `<leader>if` to
browse changed files and `<leader>iv` to mark a file reviewed. For commit-by-commit
review, open `<leader>ic`; choose another branch or revision with `<leader>ih`.

To limit the files and range pickers to a list of paths, see `:help incognito-scope`.

### Keys

Set `vim.g.mapleader` before loading the plugin. Existing mappings are preserved.

| Keys | Action |
|------|--------|
| `<leader>io` / `<leader>iq` | Review on / off |
| `<leader>is` | Structural review |
| `<leader>ib` / `<leader>ih` | Choose base / head |
| `<leader>if` / `<leader>ic` | Changed files / commits |
| `<leader>ir` | Clean range diff |
| `<leader>in` / `<leader>ip` | Next / previous commit |
| `<leader>it` | Switch between review and original checkout |
| `<leader>iv` / `<leader>iV` | Mark reviewed / changes since review |
| `<leader>id` / `<leader>iw` | Deleted lines / diff window (structural mode) |

Change the prefix with `opts = { keymaps = { prefix = "<leader>m" } }`, or
use `opts = { keymaps = false }` for your own mappings.

## Editable reviews

Commit reviews live in `.git/incognito/<branch>-<hash>/` (the common Git directory
for linked worktrees). They stay out of commits in the original checkout.
Saved edits survive leaving review and restarting Neovim; there is no autosave.

If review buffers have unsaved changes when you switch commits, Incognito asks
whether to stay, save and switch, or discard the unsaved changes and switch.
Incognito checks whether staged edits, unstaged edits and new files can be
applied to the selected commit. If they apply cleanly, the edits follow without a prompt.
Otherwise, choose **Stay**, **Stash and switch**, or **Discard and switch**.
Stash leaves the edits in a private Review ref and prints the command to apply
them manually. Discard asks for confirmation. Both switch to the selected commit
without applying the edits. Ignored files stay in place.
Switching to the original checkout with `<leader>it` opens the real
file: edits there affect your original checkout.

The editor's working directory stays unchanged. Launch agents and builds in the
review directory explicitly; find it with `git worktree list`.

## Reference

[Full help](doc/incognito.txt) is also available as `:help incognito`:

- `:help incognito-commands` — commands and review behavior
- `:help incognito-config` — settings and custom worktree locations
- `:help incognito-navigation` — gitsigns hunk navigation in structural mode
- `:help incognito-highlights` — colors
- `:help incognito-limitations` — persistence, locks and external tools
- `:help incognito-development` — tests and linting

[GNU GPL v3.0 or later](LICENSE) (`GPL-3.0-or-later`). See [notices](NOTICE) for attribution and retained MIT terms.
