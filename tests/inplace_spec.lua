local h = require("tests.helpers")
local mr = require("incognito.review")
local git = function(args, root)
    local out, err = mr.git(args, root)
    assert(out, err)
    return out
end
local M = {}
local function fixture()
    vim.cmd("silent! %bwipeout!")
    mr.config.commit_mode.isolated = nil -- exercise the default
    local main = vim.uv.fs_realpath(h.repo({ ["a.lua"] = "base\n", note = "base\n" }))
    git({ "branch", "-M", "main" }, main)
    local root = vim.fn.tempname()
    git({ "worktree", "add", "-qb", "feature", root, "main" }, main)
    root = vim.uv.fs_realpath(root)
    h.commit(root, { ["a.lua"] = "one\n" })
    h.commit(root, { ["a.lua"] = "two\n" })
    vim.cmd("edit " .. vim.fn.fnameescape(root .. "/a.lua"))
    return root, mr._mr_commits(root), main
end

function M.test_in_place_picker_detaches_this_checkout_and_off_reattaches()
    local root, commits, main = fixture()
    local registrations = git({ "worktree", "list", "--porcelain" }, main)
    assert(mr._enter_commit_mode(root, commits, 1))
    h.assert_eq(git({ "rev-parse", "HEAD" }, root), commits[1].sha)
    h.assert_eq(mr.git({ "symbolic-ref", "-q", "HEAD" }, root), nil)
    h.assert_eq(git({ "rev-parse", "feature" }, root), commits[2].sha)
    h.assert_eq(vim.api.nvim_buf_get_name(0), root .. "/a.lua")
    h.assert_eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "one" })
    mr.step_commit(1)
    h.assert_eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "two" })
    mr.off()
    h.assert_eq(git({ "symbolic-ref", "--short", "HEAD" }, root), "feature")
    h.assert_eq(git({ "worktree", "list", "--porcelain" }, main), registrations)
    assert(not vim.uv.fs_stat(main .. "/.git/incognito"))
end

function M.test_stash_cancel_apply_and_leave_saved()
    local root, commits = fixture()
    h.write(root, "note", "staged")
    git({ "add", "note" }, root)
    h.write(root, "note", "unstaged")
    h.write(root, "new", "new")
    local function enter()
        return mr._enter_commit_mode(root, commits, 1)
    end
    h.with_confirm(1, function()
        assert(not enter())
    end)
    h.assert_eq(git({ "symbolic-ref", "--short", "HEAD" }, root), "feature")
    h.assert_eq(git({ "stash", "list" }, root), "")
    h.with_confirm(2, function()
        assert(enter())
    end)
    h.assert_eq(git({ "show", ":note" }, root), "staged")
    h.assert_eq(vim.fn.readfile(root .. "/note"), { "unstaged" })
    h.assert_eq(vim.fn.readfile(root .. "/new"), { "new" })
    h.with_confirm(1, mr.off)
    assert(mr._commit_mode())
    h.with_confirm(3, mr.off)
    h.assert_eq(git({ "status", "--porcelain" }, root), "")
    h.assert_eq(git({ "show", "stash^3:new" }, root), "new")
    h.assert_eq(git({ "show", "stash^2:note" }, root), "staged")
    h.assert_eq(git({ "show", "stash:note" }, root), "unstaged")
end

function M.test_in_place_conflict_preserves_unsaved_buffer_in_stash()
    local root, commits = fixture()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "my edit" })
    h.with_confirm(1, function()
        assert(not mr._enter_commit_mode(root, commits, 1))
    end)
    assert(vim.bo.modified)
    h.with_confirm(2, function()
        assert(mr._enter_commit_mode(root, commits, 1))
    end)
    h.assert_eq(git({ "rev-parse", "HEAD" }, root), commits[1].sha)
    h.assert_eq(git({ "show", "stash:a.lua" }, root), "my edit")
    assert(git({ "ls-files", "-u" }, root) ~= "")
    mr.off()
    assert(mr._commit_mode(), "must not switch with unmerged entries")
    git({ "restore", "--source=HEAD", "--staged", "--worktree", "a.lua" }, root)
    mr.off()
end
function M.test_resume_detached_checkout_after_editor_exit()
    local root, commits = fixture()
    local plugin = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
    local script = vim.fn.tempname() .. ".lua"
    vim.fn.writefile({
        ("local root = %q"):format(root),
        'vim.cmd("edit " .. vim.fn.fnameescape(root .. "/a.lua"))',
        'local mr = require("incognito.review")',
        "assert(mr._enter_commit_mode(root, mr._mr_commits(root), 1))",
        'vim.cmd("qa!")',
    }, script)
    local child = vim.system(
        { vim.v.progpath, "--headless", "--clean", "-u", plugin .. "/tests/minimal_init.lua", "-l", script },
        { text = true }
    ):wait(15000)
    h.assert_eq(child.code, 0, child.stderr)
    assert(mr._enter_commit_mode(root, mr._mr_commits(root), nil))
    h.assert_eq(mr._commit_mode().selected, commits[1].sha)
    h.assert_eq(mr._commit_mode().range.owner, "refs/heads/feature")
    mr.off()
    h.assert_eq(git({ "symbolic-ref", "--short", "HEAD" }, root), "feature")
end
return M
