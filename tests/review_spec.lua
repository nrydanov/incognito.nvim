local h = require("tests.helpers")
local review = require("incognito.review")

local M = {}

local function status(dir)
    return review._reviewed_status(dir, "HEAD", { "a.lua" })["a.lua"]
end

-- Resolved so the root matches buffer names (/var -> /private/var on macOS).
local function open_repo()
    local dir = vim.fn.resolve(h.repo({ ["a.lua"] = "local a = 1\n" }))
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    return dir
end

function M.test_mark_follows_file_content()
    local dir = open_repo()
    h.assert_eq(status(dir), " ")

    review.toggle_reviewed("HEAD")
    h.assert_eq(status(dir), "✓")
    h.assert_eq(
        vim.uv.fs_stat(vim.fs.joinpath(dir, ".git", "incognito.json")) ~= nil,
        true,
        "state lives in the git dir"
    )

    h.write(dir, "a.lua", "local a = 2\n")
    h.assert_eq(status(dir), "~", "uncommitted edit makes the mark stale")
    h.write(dir, "a.lua", "local a = 1\n")
    h.assert_eq(status(dir), "✓", "reverting the edit makes it current again")

    h.write(dir, "a.lua", "local a = 2\n")
    review.toggle_reviewed("HEAD")
    h.assert_eq(status(dir), "✓", "a stale mark is refreshed")
    review.toggle_reviewed("HEAD")
    h.assert_eq(status(dir), " ", "a current mark is taken back")
end

function M.test_old_sha_mark_is_unknown_until_remarked()
    local dir = open_repo()
    local head = review.git({ "rev-parse", "HEAD" }, dir)
    review.save_state(dir, { HEAD = { ["a.lua"] = head } })
    h.assert_eq(status(dir), "?")

    review.toggle_reviewed("HEAD")
    h.assert_eq(status(dir), "✓")
    h.assert_eq(review.load_state(dir).HEAD["a.lua"].head, head)
end

function M.test_commit_reviewed_requires_every_changed_file_at_its_committed_content()
    local dir = vim.fn.resolve(h.repo({ ["a.lua"] = "a\n", ["b.lua"] = "b\n" }))
    local sha = review.git({ "rev-parse", "HEAD" }, dir)
    local a = review.git({ "rev-parse", "HEAD:a.lua" }, dir)
    local b = review.git({ "rev-parse", "HEAD:b.lua" }, dir)
    local marks = { ["a.lua"] = { blob = a, head = sha } }
    h.assert_eq(review._commit_reviewed(dir, sha, marks), false)
    marks["b.lua"] = { blob = b, head = sha }
    h.assert_eq(review._commit_reviewed(dir, sha, marks), true)
    h.write(dir, "a.lua", "uncommitted edit\n")
    h.assert_eq(review._commit_reviewed(dir, sha, marks), true)
    marks["a.lua"].blob = b
    h.assert_eq(review._commit_reviewed(dir, sha, marks), false)
    marks["a.lua"] = sha
    h.assert_eq(review._commit_reviewed(dir, sha, marks), false, "legacy marks are unknown")
end

function M.test_commit_reviewed_handles_renames_and_deletions()
    local dir = vim.fn.resolve(h.repo({ ["old.lua"] = "a\n" }))
    local parent = review.git({ "rev-parse", "HEAD" }, dir)
    assert(review.git({ "mv", "old.lua", "new.lua" }, dir))
    h.commit(dir, {})
    local sha = review.git({ "rev-parse", "HEAD" }, dir)
    local blob = review.git({ "rev-parse", "HEAD:new.lua" }, dir)
    local marks = { ["new.lua"] = { blob = blob, head = sha } }
    h.assert_eq(review._commit_reviewed(dir, sha, marks), true, "renames use the destination mark")
    assert(review.git({ "rm", "new.lua" }, dir))
    h.commit(dir, {})
    sha = review.git({ "rev-parse", "HEAD" }, dir)
    marks = {}
    h.assert_eq(review._commit_reviewed(dir, sha, marks), false)
    marks["new.lua"] = { head = parent }
    h.assert_eq(review._commit_reviewed(dir, sha, marks), false)
    marks["new.lua"] = { head = sha }
    h.assert_eq(review._commit_reviewed(dir, sha, marks), true)
end

local function files_picker(base)
    local previous, picker = Snacks
    Snacks = { picker = {
        pick = function(opts)
            picker = opts
        end,
    } }
    local ok, err = pcall(review.files, base)
    Snacks = previous
    assert(ok, err)
    local function toggle()
        picker.actions.toggle_reviewed({
            selected = function()
                return picker.items
            end,
            list = { update = function() end },
        })
    end
    return picker.items, toggle
end

function M.test_review_file_and_directory_replacements()
    review.off()
    for _, pair in ipairs({ { "a", "a/b.lua" }, { "a/b.lua", "a" } }) do
        local old, new = pair[1], pair[2]
        local dir = vim.fn.resolve(h.repo({ [old] = "old\n" }))
        local base = assert(review.git({ "rev-parse", "HEAD" }, dir))
        assert(review.git({ "rm", old }, dir))
        h.commit(dir, { [new] = "new\n" })
        vim.cmd("edit! " .. vim.fn.fnameescape(dir .. "/" .. new))
        local head = assert(review.git({ "rev-parse", "HEAD" }, dir))
        local items, toggle = files_picker(base)
        h.assert_eq(#items, 2)
        toggle()
        local marks = review.load_state(dir)[base] or {}
        assert(review._commit_reviewed(dir, head, marks), "both the deletion and the addition are reviewed")
        toggle()
        h.assert_eq(review.load_state(dir)[base], nil, "both marks can be removed")
    end
end

function M.test_deleted_file_picker_mark_can_be_removed_and_detects_recreation()
    review.off()
    local dir = open_repo()
    local base = assert(review.git({ "rev-parse", "HEAD" }, dir))
    assert(review.git({ "rm", "a.lua" }, dir))
    h.commit(dir, {})
    local head = assert(review.git({ "rev-parse", "HEAD" }, dir))
    local items, toggle = files_picker(base)
    local item = items[1]
    h.assert_eq(item.status, " D")
    local function symbol()
        return review._reviewed_status(dir, base, { item.file })[item.file]
    end
    toggle()
    h.assert_eq(symbol(), "✓")
    assert(review._commit_reviewed(dir, head, review.load_state(dir)[base]))
    toggle()
    h.assert_eq(symbol(), " ")
    toggle()
    h.write(dir, item.file, "restored\n")
    h.assert_eq(symbol(), "~")
    assert(vim.uv.fs_unlink(dir .. "/a.lua"))
    assert(vim.uv.fs_symlink("missing-target", dir .. "/a.lua"))
    h.assert_eq(symbol(), "?", "a dangling link is not a deletion")
    vim.cmd("bwipeout!")
end

function M.test_merge_review_only_requires_files_changed_against_first_parent()
    local dir = vim.fn.resolve(h.repo({ ["base.lua"] = "base\n" }))
    assert(review.git({ "checkout", "-qb", "topic" }, dir))
    h.commit(dir, { ["topic.lua"] = "topic\n" })
    assert(review.git({ "checkout", "-qb", "target", "HEAD~1" }, dir))
    h.commit(dir, { ["target.lua"] = "target\n" })
    assert(
        review.git({ "-c", "user.name=t", "-c", "user.email=t@t", "merge", "--no-ff", "-qm", "merge", "topic" }, dir)
    )
    local sha = assert(review.git({ "rev-parse", "HEAD" }, dir))
    local _, files = review._changed_items(review._commit_base(dir, sha), dir)
    h.assert_eq(files, { "topic.lua" })
    local blob = assert(review.git({ "rev-parse", "HEAD:topic.lua" }, dir))
    local marks = { ["topic.lua"] = { head = sha, blob = blob } }
    h.assert_eq(review._commit_reviewed(dir, sha, marks), true, "target.lua is not part of this review")
    h.assert_eq(review._commit_reviewed(dir, sha, {}), false)
end

function M.test_commit_reviewed_empty_commit_is_unmarked()
    local dir = vim.fn.resolve(h.repo({ ["a.lua"] = "a\n" }))
    h.commit(dir, {})
    local sha = review.git({ "rev-parse", "HEAD" }, dir)
    h.assert_eq(review._commit_reviewed(dir, sha, {}), false)
end

function M.test_files_picker_restores_the_highlighted_path()
    local dir = open_repo()
    h.write(dir, "b.lua", "b\n")
    h.write(dir, "d.lua", "d\n")

    local function open_picker()
        review.files("HEAD")
        local picker = assert(Snacks.picker.get({ source = "mr_files" })[1])
        assert(vim.wait(2000, function()
            return picker.shown and not picker:is_active()
        end))
        return picker
    end

    local picker = open_picker()
    picker.list:view(2)
    picker:close()

    h.write(dir, "c.lua", "c\n")
    picker = open_picker()
    h.assert_eq(picker:current().file, "d.lua", "the file moved to the third row")
    picker:close()

    vim.fn.delete(vim.fs.joinpath(dir, "d.lua"))
    picker = open_picker()
    h.assert_eq(picker:current().file, "b.lua", "missing file falls back to the first row")
    picker:close()
end

function M.test_commits_picker_shows_derived_review_marks()
    local dir = open_repo()
    local base = review.git({ "rev-parse", "HEAD" }, dir)
    h.commit(dir, { ["a.lua"] = "changed\n" })
    local sha = review.git({ "rev-parse", "HEAD" }, dir)
    local blob = review.git({ "rev-parse", "HEAD:a.lua" }, dir)
    review.save_state(dir, { [".base"] = base, [base] = { ["a.lua"] = { blob = blob, head = sha } } })
    local previous, captured = Snacks
    Snacks = { picker = {
        pick = function(opts)
            captured = opts
        end,
    } }
    local ok, err = pcall(function()
        review.commits()
        h.assert_eq(captured.items[1].reviewed, true)
        h.assert_eq(captured.format(captured.items[1])[1][1], "✓ ")
        review.save_state(dir, { [".base"] = base })
        review.commits()
        h.assert_eq(captured.items[1].reviewed, false)
        h.assert_eq(captured.format(captured.items[1])[1][1], "  ")
    end)
    Snacks = previous
    assert(ok, err)
end

function M.test_rename_previews_use_both_literal_paths_even_when_git_renames_are_disabled()
    review.off()
    local old, new = "old [a].lua", "new [a].lua"
    local before = "local first = 1\nlocal second = 2\nlocal third = 3\nlocal fourth = 4\n"
    local dir = vim.fn.resolve(h.repo({ [old] = before, ["new a.lua"] = "other\n" }))
    assert(review.git({ "config", "diff.renames", "false" }, dir))
    assert(review.git({ "mv", old, new }, dir))
    h.write(dir, "new a.lua", "unrelated\n")
    vim.cmd("edit! " .. vim.fn.fnameescape(dir .. "/" .. new))
    local previous, picker, result = Snacks
    Snacks = {
        picker = {
            pick = function(opts)
                picker = opts
                return { closed = true }
            end,
            preview = {
                cmd = function(cmd, ctx, opts)
                    -- Inspect the real external diff without terminal colors/layout.
                    local env = opts.env
                        and vim.tbl_extend("force", opts.env, { DFT_DISPLAY = "json", DFT_COLOR = "never" })
                    result = vim.system(cmd, { cwd = ctx.item.cwd, text = true, env = env }):wait()
                end,
            },
        },
    }
    local function preview()
        review.files("HEAD")
        local item = assert(vim.tbl_filter(function(i)
            return i.file == new
        end, picker.items)[1])
        h.assert_eq(item.status, " R")
        h.assert_eq(item.rename, old)
        picker.preview({ item = item })
        h.assert_eq(result.code, 0, result.stderr)
        assert(not result.stdout:find("unrelated", 1, true), result.stdout)
        return result.stdout
    end
    local ok, err = pcall(function()
        local pure = preview()
        assert(pure:find("rename from " .. old, 1, true), pure)
        assert(pure:find("rename to " .. new, 1, true), pure)
        assert(not pure:find("new file mode", 1, true), pure)
        h.write(dir, new, (before:gsub("second = 2", "second = 9")))
        local edited = preview()
        assert(edited:find("-local second = 2", 1, true) and edited:find("+local second = 9", 1, true), edited)
        review.on_structural("HEAD")
        local structural = vim.json.decode(preview())
        h.assert_eq(structural.path, new)
        h.assert_eq(structural.status, "changed", "not created")
    end)
    Snacks = previous
    review.off()
    assert(ok, err)
end

return M
