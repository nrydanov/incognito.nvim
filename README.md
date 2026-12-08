# incognito.nvim

> К нам едет ревизор. Инкогнито.
>
> An inspector is coming to see us. Incognito.
> — Gogol, *The Government Inspector*

Review Git changes in ordinary Neovim buffers, with your LSP and motions.
[gitsigns](https://github.com/lewis6991/gitsigns.nvim) marks changed lines;
[difftastic](https://github.com/Wilfred/difftastic) dims formatting-only changes.
Browse files, track what you have reviewed, or step through commits in your
branch's own worktree. No forge connection needed.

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
| `<leader>it` | Return to the branch (isolated mode: toggle checkout) |
| `<leader>iv` / `<leader>iV` | Mark reviewed / changes since review |
| `<leader>id` / `<leader>iw` | Deleted lines / diff window (structural mode) |

Change the prefix with `opts = { keymaps = { prefix = "<leader>m" } }`, or
use `opts = { keymaps = false }` for your own mappings.

## Editable reviews

Selecting a commit detaches HEAD **in the current branch worktree**. Neovim,
Git and agents see the same files at the same path. The branch ref does not
move. Use `:Incognito off` to reattach to the branch. Quitting Neovim leaves
the checkout where it is; reopen the commits picker to resume the review.

Before changing a dirty checkout, choose **Cancel**, **Stash and apply**, or
**Stash and leave saved**. Unsaved file buffers are written only after choosing
a stash action. Git saves the index, working files and non-ignored new files;
apply uses `git stash apply --index`. The named backup remains in `git stash
list`, even on conflicts. Resolve conflicts before the next switch.

For a fixup, note the selected SHA, stage your changes, return to the branch
with **Stash and apply**, then run `git commit --fixup=<sha>` and autosquash
when ready. Selecting a commit never rewrites branch history automatically.

Prefer to keep the branch checkout untouched? Set
`commit_mode = { isolated = true }` to use the previous separate-worktree
workflow, including existing review directories. They are not migrated or deleted.

## Reference

[Full help](doc/incognito.txt) is also available as `:help incognito`:

- `:help incognito-commands` — commands and review behavior
- `:help incognito-config` — settings and custom worktree locations
- `:help incognito-navigation` — gitsigns hunk navigation in structural mode
- `:help incognito-highlights` — colors
- `:help incognito-limitations` — persistence, locks and external tools
- `:help incognito-development` — tests and linting

[GNU GPL v3.0 or later](LICENSE) (`GPL-3.0-or-later`). See [notices](NOTICE) for attribution and retained MIT terms.
