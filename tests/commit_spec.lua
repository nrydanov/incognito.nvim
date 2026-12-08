-- Commit mode reviews in a worktree of its own; the user's checkout stays put.
local h = require("tests.helpers")
local mr = require("incognito.review")

local M = {}

local function git(args, cwd)
    local out, err = mr.git(args, cwd)
    assert(out, table.concat(args, " ") .. " failed: " .. (err or ""))
    return out
end

local function commit(dir, name, text, message)
    h.write(dir, name, text)
    git({ "add", "-A" }, dir)
    git({ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", message }, dir)
end

-- main: a.lua = v0; feature: two commits on top. Resolved so the root
-- matches buffer names (/var -> /private/var on macOS).
local function feature_repo(second_message)
    vim.cmd("silent! %bwipeout!")
    mr.off()
    mr.config.commit_mode.isolated = true
    mr.config.commit_mode.link = {}
    local dir = vim.fn.resolve(h.repo({ ["a.lua"] = "v0\n" }))
    git({ "branch", "-M", "main" }, dir)
    git({ "checkout", "-qb", "feature" }, dir)
    commit(dir, "a.lua", "v1\n", "one")
    commit(dir, "a.lua", "v2\n", second_message or "two")
    return dir
end

local function lines(bufnr)
    return vim.api.nvim_buf_get_lines(bufnr or 0, 0, -1, false)
end

local function worktrees(dir)
    return #vim.split(git({ "worktree", "list", "--porcelain" }, dir), "\n\n", { trimempty = true })
end

local function enter(dir)
    local commits = mr._mr_commits(dir)
    h.assert_eq(#commits, 2)
    mr._enter_commit_mode(dir, commits, 1)
    return assert(mr._commit_mode(), "commit mode is on").worktree
end

function M.test_review_marks_survive_switching_between_commits()
    local dir = feature_repo()
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    local worktree = enter(dir)
    mr.toggle_reviewed("main")
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], "✓")
    mr.step_commit(1)
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], " ")
    mr.toggle_reviewed("main")
    mr.step_commit(-1)
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], "✓")
    mr.step_commit(1)
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], "✓")
    local previous, captured = Snacks
    Snacks = { picker = {
        pick = function(opts)
            captured = opts
        end,
    } }
    local ok, err = pcall(function()
        mr.commits()
        h.assert_eq(captured.items[1].reviewed, true)
        h.assert_eq(captured.items[2].reviewed, true)
        mr.toggle_reviewed("main")
        mr.commits()
        h.assert_eq(captured.items[1].reviewed, true)
        h.assert_eq(captured.items[2].reviewed, false)
    end)
    Snacks = previous
    mr.off()
    h.assert_eq(mr._reviewed_status(dir, "main", { "a.lua" })["a.lua"], " ", "MR marks stay separate")
    assert(ok, err)
end

function M.test_existing_commit_mark_is_preserved_and_can_be_removed()
    local dir = feature_repo()
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    local commits = mr._mr_commits(dir)
    local sha = commits[1].sha
    local blob = git({ "rev-parse", sha .. ":a.lua" }, dir)
    mr.save_state(dir, { main = { ["a.lua"] = { head = sha, blob = blob } } })
    local worktree = enter(dir)
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], "✓")
    mr.step_commit(1)
    mr.toggle_reviewed("main")
    mr.step_commit(-1)
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], "✓")
    mr.toggle_reviewed("main")
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], " ")
    mr.step_commit(1)
    mr.step_commit(-1)
    h.assert_eq(mr._reviewed_status(worktree, "main", { "a.lua" })["a.lua"], " ")
    mr.off()
end

function M.test_commits_picker_previews_the_message_of_the_current_commit()
    local subject = "feat(review): show the commit message"
    local dir = feature_repo(subject .. "\n\nReview message body.")
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    enter(dir)
    mr.step_commit(1)
    mr.commits()
    local picker = Snacks.picker.get({ source = "mr_commits" })[1]
    local ok, err = pcall(function()
        assert(picker, "commits picker is open")
        local footer = git({ "show", "-s", "--format=%h · %an · %as", "HEAD" }, dir)
        local ns = vim.api.nvim_get_namespaces().incognito_commit_preview
        local footer_mark
        assert(
            vim.wait(2000, function()
                local buf = picker.preview.win.buf
                if buf and vim.api.nvim_buf_is_valid(buf) then
                    footer_mark = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })[1]
                end
                return footer_mark ~= nil
            end, 20),
            "picker should render the commit footer"
        )
        h.assert_eq(picker:current().index, 2)
        local buf = picker.preview.win.buf
        local text = lines(buf)
        local summary = git({ "show", "--format=", "--stat", "HEAD" }, dir):match("\n ([^\n]+)$")
        h.assert_eq(
            vim.list_slice(text, 1, 8),
            { subject, "", "Review message body.", "", footer, "", "Changed files", summary }
        )
        h.assert_eq(#text, 9)
        assert(text[9]:match("^%s+a%.lua%s+|%s+2 %+%-$"), text[9])
        local graph = {}
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, { 8, 0 }, { 8, -1 }, { details = true })) do
            graph[#graph + 1] = { mark[4].hl_group, text[9]:sub(mark[3] + 1, mark[4].end_col) }
        end
        h.assert_eq(graph, { { "Added", "+" }, { "Removed", "-" } })
        h.assert_eq({ footer_mark[2], footer_mark[4].hl_group }, { 4, "Comment" })
        if #vim.api.nvim_get_runtime_file("parser/gitcommit.*", false) > 0 then
            assert(
                vim.iter(vim.inspect_pos(buf, 0, 0).treesitter):any(function(hl)
                    return hl.lang == "gitcommit" and hl.capture == "keyword"
                end),
                "Tree-sitter should highlight the Conventional Commits type"
            )
        else
            h.assert_eq(vim.bo[buf].syntax, "gitcommit", "use syntax highlighting without a parser")
        end
        assert(vim.wo[picker.preview.win.win].wrap, "commit messages should wrap")
    end)
    if picker then
        picker:close()
    end
    mr.off()
    assert(ok, err)
end

function M.test_commit_mode_leaves_the_checkout_alone()
    local dir = feature_repo()
    -- Neither uncommitted nor unsaved changes stop commit mode now.
    h.write(dir, "a.lua", "dirty\n")
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    local user_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(user_buf, 0, -1, false, { "unsaved" })
    local source_status = git({ "status", "--porcelain", "--untracked-files=all" }, dir)

    local worktree = enter(dir)
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(worktree, "a.lua"), "window shows the commit")
    h.assert_eq(lines(), { "v1" })
    local common = git({ "rev-parse", "--path-format=absolute", "--git-common-dir" }, dir)
    h.assert_eq(vim.fs.dirname(worktree), common .. "/incognito", "Review is in dedicated Git metadata")

    mr.step_commit(1)
    h.assert_eq(lines(), { "v2" }, "stepping checks out the next commit in the worktree")

    h.assert_eq(git({ "symbolic-ref", "HEAD" }, dir), "refs/heads/feature", "HEAD stays on the branch")
    h.assert_eq(vim.fn.readfile(vim.fs.joinpath(dir, "a.lua")), { "dirty" }, "working tree untouched")
    h.assert_eq(lines(user_buf), { "unsaved" }, "user buffer untouched")
    h.assert_eq(
        git({ "status", "--porcelain", "--untracked-files=all" }, dir),
        source_status,
        "Source status unchanged"
    )

    -- From a buffer of the checkout, the review still means the commit.
    vim.api.nvim_set_current_buf(user_buf)
    local notify, messages = vim.notify, {}
    vim.notify = function(msg)
        messages[#messages + 1] = msg
    end
    mr.on()
    vim.notify = notify
    h.assert_eq(messages, { "Incognito: diffing against the commit parent" })

    mr.off()
    h.assert_eq(mr._commit_mode(), nil)
    h.assert_eq(vim.api.nvim_get_current_buf(), user_buf, "window is back on the user's file")
    h.assert_eq(lines(user_buf), { "unsaved" })
    assert(vim.uv.fs_stat(worktree), "Review retained")
    h.assert_eq(worktrees(dir), 2, "Review remains registered")
end

function M.test_unowned_worktree_of_a_dead_session_is_kept()
    local dir = feature_repo()
    local prefix = enter(dir):gsub("%d+$", "")
    mr.off()

    -- A pid that just exited stands for a session that died in commit mode.
    local proc = vim.system({ "true" })
    proc:wait()
    local stale = prefix .. proc.pid
    git({ "worktree", "add", "--quiet", "--detach", stale, "HEAD" }, dir)

    enter(dir)
    assert(vim.uv.fs_stat(stale), "unowned worktree retained")
    h.assert_eq(worktrees(dir), 3, "unowned stale worktree is not garbage-collected")
    mr.off()
end

function M.test_worktree_with_inaccessible_live_pid_is_kept()
    local dir = feature_repo()
    local prefix = enter(dir):gsub("%d+$", "")
    mr.off()

    local proc = vim.system({ "true" })
    proc:wait()
    local other = prefix .. proc.pid
    git({ "worktree", "add", "--quiet", "--detach", other, "HEAD" }, dir)

    local kill = vim.uv.kill
    vim.uv.kill = function(pid, signal)
        if pid == proc.pid and signal == 0 then
            return nil, "EPERM: operation not permitted", "EPERM"
        end
        return kill(pid, signal)
    end
    local ok, err = pcall(enter, dir)
    vim.uv.kill = kill
    assert(ok, err)
    assert(vim.uv.fs_stat(other), "an inaccessible process may still be alive")
    mr.off()
    git({ "worktree", "remove", "--force", other }, dir)
end

function M.test_off_moves_window_when_commit_file_is_missing_from_checkout()
    local dir = feature_repo()
    commit(dir, "temporary.lua", "here\n", "add temporary file")
    git({ "rm", "-q", "temporary.lua" }, dir)
    git({ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "remove temporary file" }, dir)
    local commits = mr._mr_commits(dir)
    mr._enter_commit_mode(dir, commits, 3)
    local worktree = mr._commit_mode().worktree
    vim.cmd("edit " .. vim.fn.fnameescape(vim.fs.joinpath(worktree, "temporary.lua")))

    mr.off()
    h.assert_eq(vim.api.nvim_buf_get_name(0), "", "window falls back to an empty buffer")
    h.assert_eq(lines(), { "" })
    assert(vim.uv.fs_stat(worktree), "Review retained")
end

function M.test_commit_switch_defaults_to_staying_with_unsaved_edits()
    local dir = feature_repo()
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "a.lua")))
    enter(dir)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "edited" })

    for _, choice in ipairs({ 1, 0 }) do
        local prompts = h.with_confirm(choice, mr.step_commit, 1)
        h.assert_eq(#prompts, 1)
        h.assert_eq(prompts[1][1], "Incognito: Unsaved changes in a.lua.\nSwitch commits?")
        h.assert_eq(prompts[1][3], 1, "Stay is the default")
        h.assert_eq(mr._commit_mode().index, 1)
        h.assert_eq(lines(), { "edited" })
        assert(vim.bo.modified)
    end
    mr.off()
end

local function modify_draft(worktree, name)
    local path = h.write(worktree, name, "saved\n")
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "edited" })
    return path, buf
end

function M.test_commit_switch_saves_only_review_buffers()
    local dir = feature_repo()
    local worktree = enter(dir)
    local first = modify_draft(worktree, "first.lua")
    local second = modify_draft(worktree, "second.lua")
    local source, source_buf = modify_draft(dir, "source.lua")

    local prompts = h.with_confirm(2, mr.step_commit, 1)
    h.assert_eq(#prompts, 1)
    h.assert_eq(prompts[1][1], "Incognito: Unsaved changes in 2 Review buffers.\nSwitch commits?")
    h.assert_eq(mr._commit_mode().index, 2)
    h.assert_eq(vim.fn.readfile(first), { "edited" })
    h.assert_eq(vim.fn.readfile(second), { "edited" })
    h.assert_eq(vim.fn.readfile(source), { "saved" })
    h.assert_eq(lines(source_buf), { "edited" })
    assert(vim.bo[source_buf].modified)
    mr.off()
end

function M.test_commit_switch_discards_only_unsaved_review_changes()
    local dir = feature_repo()
    local worktree = enter(dir)
    local path, buf = modify_draft(worktree, "draft.lua")

    h.with_confirm(3, mr.step_commit, 1)
    h.assert_eq(mr._commit_mode().index, 2)
    h.assert_eq(vim.fn.readfile(path), { "saved" })
    assert(not vim.api.nvim_buf_is_valid(buf))
    mr.off()
end

function M.test_commit_switch_stays_if_saving_fails()
    local dir = feature_repo()
    local worktree = enter(dir)
    local path, buf = modify_draft(worktree, "draft.lua")
    vim.bo[buf].readonly = true

    h.with_confirm(2, mr.step_commit, 1)
    h.assert_eq(mr._commit_mode().index, 1)
    h.assert_eq(vim.fn.readfile(path), { "saved" })
    h.assert_eq(lines(buf), { "edited" })
    assert(vim.bo[buf].modified)
    mr.off()
end

local function capture_notify(fn)
    local notify, messages = vim.notify, {}
    vim.notify = function(msg, level)
        messages[#messages + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(fn)
    vim.notify = notify
    assert(ok, err)
    return messages
end

local function warnings(messages)
    return vim.tbl_filter(function(m)
        return m.level == vim.log.levels.WARN
    end, messages)
end

function M.test_ignored_dependencies_are_linked_and_survive()
    local dir = feature_repo()
    mr.config.commit_mode.link = { "node_modules" }
    h.write(dir, ".gitignore", "node_modules/\n")
    commit(dir, "packages/a/index.js", "x\n", "package")
    h.write(dir, "node_modules/dep/index.js", "dep\n")
    h.write(dir, "packages/a/node_modules/local/index.js", "local\n")

    local commits = mr._mr_commits(dir)
    mr._enter_commit_mode(dir, commits, 1)
    local worktree = mr._commit_mode().worktree
    -- Commit 1 has no packages/a to hold the nested link.
    h.assert_eq(mr._commit_mode().linked, { "node_modules" })
    h.assert_eq(vim.uv.fs_lstat(vim.fs.joinpath(worktree, "node_modules")).type, "link")
    h.assert_eq(vim.fn.readfile(vim.fs.joinpath(worktree, "node_modules/dep/index.js")), { "dep" })
    mr.off()

    mr._enter_commit_mode(dir, commits, #commits)
    h.assert_eq(mr._commit_mode().linked, { "node_modules", "packages/a/node_modules" }, "nested ones too")
    mr.off()
    h.assert_eq(vim.fn.readfile(vim.fs.joinpath(dir, "node_modules/dep/index.js")), { "dep" }, "real dir survives")
    h.assert_eq(vim.fn.readfile(vim.fs.joinpath(dir, "packages/a/node_modules/local/index.js")), { "local" })
end

function M.test_lockfile_drift_warns_while_dependencies_are_linked()
    local dir = feature_repo()
    mr.config.commit_mode.link = { "node_modules" }
    commit(dir, ".gitignore", "node_modules/\n", "ignore")
    commit(dir, "package-lock.json", "{}\n", "lock")
    h.write(dir, "node_modules/dep/index.js", "dep\n")
    local commits = mr._mr_commits(dir)

    local messages = capture_notify(function()
        mr._enter_commit_mode(dir, commits, 1)
    end)
    local warns = warnings(messages)
    h.assert_eq(#warns, 2, "opt-in isolation warning and lockfile drift")
    assert(warns[2].msg:find("package-lock.json", 1, true), warns[2].msg)

    messages = capture_notify(function()
        mr.step_commit(#commits - 1)
    end)
    h.assert_eq(warnings(messages), {}, "the last commit has the checkout's lockfile")
    mr.off()
end

function M.test_map_line_follows_code_across_edits()
    local from = { "a", "b", "c", "d" }
    h.assert_eq({ mr._map_line(from, { "x", "y", "a", "b", "c", "d" }, 2) }, { 4, false }, "shifted by an insertion")
    h.assert_eq({ mr._map_line(from, { "a", "B", "c", "d" }, 2) }, { 2, true }, "changed line")
    h.assert_eq({ mr._map_line(from, { "a", "c", "d" }, 2) }, { 2, true }, "deleted line lands on the next one")
    h.assert_eq({ mr._map_line(from, { "a", "c", "d" }, 4) }, { 3, false }, "after a deletion")
    h.assert_eq({ mr._map_line(from, { "a", "b" }, 4) }, { 2, true }, "deleted at the end")
    h.assert_eq({ mr._map_line(from, { "a", "b", "new", "c", "d" }, 2) }, { 2, false }, "insertion after the line")
end

-- main: a.lua; commit 1 writes a.lua, b.lua, d.lua; commit 2 inserts two
-- lines on top of a.lua and changes its last line, renames b.lua to c.lua
-- and deletes d.lua.
local function tip_repo()
    mr.config.commit_mode.isolated = true
    local dir = vim.fn.resolve(h.repo({ ["a.lua"] = "v0\n" }))
    vim.cmd("silent! %bwipeout!")
    mr.off()
    git({ "branch", "-M", "main" }, dir)
    git({ "checkout", "-qb", "feature" }, dir)
    h.write(dir, "b.lua", "b1\nb2\n")
    h.write(dir, "d.lua", "d\n")
    commit(dir, "a.lua", "one\ntwo\nthree\n", "one")
    git({ "mv", "b.lua", "c.lua" }, dir)
    git({ "rm", "-q", "d.lua" }, dir)
    commit(dir, "a.lua", "new1\nnew2\none\ntwo\nTHREE\n", "two")
    return dir
end

local function enter_at_first(dir, file)
    vim.cmd("edit! " .. vim.fn.fnameescape(vim.fs.joinpath(dir, file)))
    mr._enter_commit_mode(dir, mr._mr_commits(dir), 1)
    return mr._commit_mode()
end

function M.test_toggle_tip_switches_between_commit_and_working_tree()
    local dir = tip_repo()
    local mode = enter_at_first(dir, "a.lua")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })

    local messages = capture_notify(mr.toggle_tip)
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(dir, "a.lua"), "working tree file")
    h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 4, "same line of code")
    h.assert_eq(messages[#messages].msg, "Incognito: working tree")
    local tip_buf = vim.api.nvim_get_current_buf()
    assert(
        vim.wait(5000, function()
            local cache = require("gitsigns.cache").cache[tip_buf]
            return cache ~= nil and cache.git_obj.revision == mode.commits[1].sha
        end, 50),
        "gitsigns diffs the working tree file against the commit"
    )

    mr.toggle_tip()
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(mode.worktree, "a.lua"))
    h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 2)
    h.assert_eq(mode.tip[tip_buf], nil, "back with the other checkout buffers")

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    messages = capture_notify(mr.toggle_tip)
    h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 5)
    h.assert_eq(messages[#messages].msg, "Incognito: working tree, this line was changed after the commit")
    mr.off()
end

function M.test_stepping_keeps_windows_on_the_working_tree()
    local dir = tip_repo()
    enter_at_first(dir, "a.lua")
    mr.toggle_tip()
    mr.step_commit(1)
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(dir, "a.lua"), "the window stays where it was put")
    local tip_buf, sha = vim.api.nvim_get_current_buf(), mr._commit_mode().commits[2].sha
    assert(
        vim.wait(5000, function()
            local cache = require("gitsigns.cache").cache[tip_buf]
            return cache ~= nil and cache.git_obj.revision == sha
        end, 50),
        "the working tree file is diffed against the new commit"
    )
    mr.off()
end

function M.test_toggle_tip_follows_renames_and_reports_deletions()
    local dir = tip_repo()
    local mode = enter_at_first(dir, "b.lua")
    mr.toggle_tip()
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(dir, "c.lua"), "renamed later")
    mr.toggle_tip()
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(mode.worktree, "b.lua"), "and back")

    vim.cmd("edit " .. vim.fn.fnameescape(vim.fs.joinpath(mode.worktree, "d.lua")))
    local messages = capture_notify(mr.toggle_tip)
    h.assert_eq(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(mode.worktree, "d.lua"), "nowhere to go")
    assert(messages[1].msg:find("d.lua was deleted in %x+ two"), messages[1].msg)
    mr.off()
end

return M
