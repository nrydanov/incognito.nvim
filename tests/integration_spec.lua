-- Runs with the full config: real gitsigns, Snacks and the keymaps.
local h = require("tests.helpers")
local mr = require("incognito.review")
local sd = require("incognito.structdiff")
local gs_config = require("gitsigns.config").config

local M = {}

local BASE = "local function f(a, b)\n    return a + b\nend\nprint(f(1, 2))\n"
local REFLOWED = "local function f(\n    a,\n    b\n)\n    return a + b\nend\nprint(f(1, 3))\n"

local function gitsigns_signs(bufnr)
    local ns = vim.api.nvim_create_namespace("gitsigns_signs_")
    return #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})
end

local function has_linehl(buf)
    local ns = vim.api.nvim_create_namespace("gitsigns_signs_")
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        if mark[4].line_hl_group then
            return true
        end
    end
    return false
end

--- Open `a.lua` from `dir` (modified in the working tree) and wait until
--- gitsigns has attached and drawn.
local function open_file(dir)
    vim.cmd("silent! %bwipeout!")
    mr.off()
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    local bufnr = vim.api.nvim_get_current_buf()
    assert(
        vim.wait(5000, function()
            return vim.b[bufnr].gitsigns_head ~= nil and gitsigns_signs(bufnr) > 0
        end, 50),
        "gitsigns did not attach"
    )
    return bufnr
end

local function open_sample()
    local dir = h.repo({ ["a.lua"] = BASE })
    h.write(dir, "a.lua", REFLOWED)
    return open_file(dir)
end

--- Two commits: line 2 changed in HEAD, line 3 added in the working tree.
--- Against HEAD~1 both are marked, against HEAD only the third line.
local function open_two_commits()
    local dir = h.repo({ ["a.lua"] = "local a = 1\nlocal b = 2\n", ["late.lua"] = "local late = 0\n" })
    h.commit(dir, { ["a.lua"] = "local a = 1\nlocal b = 9\n" })
    h.write(dir, "a.lua", "local a = 1\nlocal b = 9\nlocal c = 3\n")
    return dir, open_file(dir)
end

local function press(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
    vim.wait(200)
end

function M.test_gm_keeps_gitsigns_signs_and_linehl()
    local bufnr = open_sample()
    mr.on("HEAD")
    vim.wait(500)

    h.assert_eq(gs_config.linehl, false, "global linehl unchanged")
    assert(
        vim.wait(2000, function()
            return has_linehl(bufnr)
        end, 30),
        "review signs have line highlights"
    )
    h.assert_eq(gs_config.signcolumn, true)
    h.assert_eq(gitsigns_signs(bufnr) > 0, true, "gitsigns still draws")
    h.assert_eq(sd.active(), false)
    h.assert_eq(h.marks(bufnr), {})
end

function M.test_review_highlights_lines_when_gitsigns_display_is_disabled()
    local _, buf = open_two_commits()
    local gs = require("gitsigns")
    local previous = gs_config.signcolumn
    gs.toggle_signs(false)
    local ok, err = pcall(function()
        assert(vim.wait(2000, function()
            return gitsigns_signs(buf) == 0
        end, 30))
        mr.on("HEAD~1")
        assert(
            vim.wait(2000, function()
                return has_linehl(buf) and gitsigns_signs(buf) == 2
            end, 30),
            "highlight the committed change and the local addition"
        )
        assert(not gs_config.signcolumn and not gs_config.linehl and not gs_config.numhl)
        mr.off()
        assert(
            vim.wait(2000, function()
                return gitsigns_signs(buf) == 0
            end, 30),
            "off removes review highlights"
        )
    end)
    gs.toggle_signs(previous)
    assert(ok, err)
end

function M.test_gd_silences_gitsigns_and_draws_structdiff()
    local bufnr = open_sample()
    mr.on_structural("HEAD")
    h.wait_run(bufnr)
    assert(
        vim.wait(2000, function()
            return gitsigns_signs(bufnr) == 0
        end, 50),
        "gitsigns signs should be gone"
    )

    h.assert_eq(gs_config.linehl, false)
    h.assert_eq(gs_config.signcolumn, true, "global signs unchanged")
    h.assert_eq(sd.active(), true)
    local signs = h.marks(bufnr)
    h.assert_eq(signs[7], "Change", "the real change is bright")
    h.assert_eq(signs[1], "Format", "the reflow is dim")
end

function M.test_gM_restores_gitsigns_after_either_mode()
    local bufnr = open_sample()
    mr.on("HEAD")
    mr.on_structural("HEAD")
    h.wait_run(bufnr)
    mr.off()
    assert(
        vim.wait(2000, function()
            return gitsigns_signs(bufnr) > 0
        end, 50),
        "gitsigns signs should be back"
    )

    h.assert_eq(gs_config.linehl, false)
    h.assert_eq(gs_config.signcolumn, true)
    h.assert_eq(sd.active(), false)
    h.assert_eq(h.marks(bufnr), {})
end

function M.test_on_after_structural_drops_structdiff_marks()
    local bufnr = open_sample()
    mr.on_structural("HEAD")
    h.wait_run(bufnr)
    mr.on("HEAD")
    assert(
        vim.wait(2000, function()
            return gitsigns_signs(bufnr) > 0
        end, 50),
        "gitsigns signs should be back"
    )

    h.assert_eq(gs_config.linehl, false, "global linehl unchanged")
    assert(
        vim.wait(2000, function()
            return has_linehl(bufnr)
        end, 30),
        "review signs have line highlights"
    )
    h.assert_eq(gs_config.signcolumn, true)
    h.assert_eq(sd.active(), false)
    h.assert_eq(h.marks(bufnr), {})
end

function M.test_base_change_keeps_structural_mode_on_the_new_base()
    local dir, bufnr = open_two_commits()
    mr.on_structural("HEAD~1")
    h.wait_run(bufnr)
    h.assert_eq(h.marks(bufnr), { [2] = "Change", [3] = "Add" })

    mr._use_base(mr.repo_root(), "HEAD")
    h.wait_run(bufnr)
    h.assert_eq(sd.active(), true, "structural mode survives the base change")
    h.assert_eq(h.marks(bufnr), { [3] = "Add" }, "marks follow the new base")
    h.assert_eq(mr.load_state(vim.fn.resolve(dir))[".base"], "HEAD", "the base is remembered")
end

-- From an untouched line, [g lands on the reflow hunk under gitsigns but
-- wraps to the only semantic change under structdiff.
function M.test_bracket_g_follows_the_active_mode()
    local bufnr = open_sample()
    mr.on("HEAD")
    vim.wait(500)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    press("[g")
    -- Exact hunk start depends on gitsigns diff_opts; it must stay in the reflow.
    h.assert_eq(vim.api.nvim_win_get_cursor(0)[1] < 5, true, "gitsigns: previous hunk is the reflow")

    mr.on_structural("HEAD")
    h.wait_run(bufnr)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    press("[g")
    h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 7, "structdiff: wraps to the real change")
end

function M.test_review_leaves_other_repositories_and_linked_worktrees_alone()
    local dir, buf = open_two_commits()
    local cache = require("gitsigns.cache").cache
    local linked = vim.fn.tempname()
    assert(mr.git({ "worktree", "add", "--quiet", "--detach", linked, "HEAD" }, dir))
    local other = h.repo({ ["a.lua"] = BASE })
    local foreign = {}
    for _, root in ipairs({ other, linked }) do
        h.write(root, "a.lua", REFLOWED)
        vim.cmd("edit " .. vim.fn.fnameescape(root .. "/a.lua"))
        local b = vim.api.nvim_get_current_buf()
        assert(vim.wait(5000, function()
            return cache[b] and gitsigns_signs(b) > 0
        end, 30))
        foreign[b] = cache[b].git_obj.revision or false
    end
    vim.api.nvim_set_current_buf(buf)
    local function check_foreign()
        for b, revision in pairs(foreign) do
            h.assert_eq(cache[b].git_obj.revision or false, revision, "unrelated base unchanged")
            assert(gitsigns_signs(b) > 0 and not has_linehl(b))
            assert(not sd.active(b))
            h.assert_eq(sd._generation(b), 0)
            h.assert_eq(h.marks(b), {})
        end
    end
    local previous = gs_config.base
    mr.on("HEAD~1")
    assert(vim.wait(3000, function()
        return has_linehl(buf)
    end, 30))
    check_foreign()
    mr.on_structural("HEAD~1")
    h.wait_run(buf)
    check_foreign()
    vim.api.nvim_set_current_buf((next(foreign)))
    assert(not sd.active(), "navigation falls back to Gitsigns outside the review")
    mr.off()
    check_foreign()
    h.assert_eq(gs_config.base, previous)
end

function M.test_off_restores_original_base_after_standalone_since()
    local dir, buf = open_two_commits()
    local cache = require("gitsigns.cache").cache
    local function wait_base(base)
        assert(
            vim.wait(3000, function()
                return cache[buf].git_obj.revision == base and cache[buf].hunks ~= nil
            end, 30),
            "expected Gitsigns base " .. base
        )
    end
    require("gitsigns").change_base("HEAD~1", false)
    wait_base("HEAD~1")
    mr.toggle_reviewed("HEAD")
    mr.since_review("HEAD")
    wait_base(assert(mr.git({ "rev-parse", "HEAD" }, dir)))
    mr.since_review("HEAD")
    mr.off()
    wait_base("HEAD~1")
end

function M.test_review_applies_to_late_attachments_and_restores_original_base()
    local dir, buf = open_two_commits()
    local cache = require("gitsigns.cache").cache
    require("gitsigns").change_base("HEAD", false)
    assert(vim.wait(3000, function()
        return cache[buf].git_obj.revision == "HEAD" and cache[buf].hunks ~= nil
    end, 30))
    local sha = assert(mr.git({ "rev-parse", "HEAD~1" }, dir))
    mr.on("HEAD~1")
    vim.cmd("edit " .. vim.fn.fnameescape(h.write(dir, "late.lua", "local late = 1\n")))
    local late = vim.api.nvim_get_current_buf()
    assert(
        vim.wait(5000, function()
            return cache[late] and cache[late].git_obj.revision == sha and has_linehl(late)
        end, 30),
        "opened during the review"
    )
    mr.off()
    assert(
        vim.wait(3000, function()
            return cache[buf].git_obj.revision == "HEAD" and cache[late].git_obj.revision == nil
        end, 30),
        "restore each buffer's base, not a global default"
    )
end

function M.test_user_command_lists_subcommands()
    h.assert_eq(vim.fn.exists(":Incognito"), 2, ":Incognito is defined")
    local completions = vim.fn.getcompletion("Incognito ", "cmdline")
    h.assert_eq(vim.tbl_contains(completions, "structural"), true, "subcommands complete")
end

return M
