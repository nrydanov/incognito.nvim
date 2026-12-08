-- Review a commit in the caller's checkout. HEAD moves; the owner ref never does.
local workspace = require("incognito.workspace")
local git = workspace.git
local M = {}

local function manifest(root)
    local dir = git({ "rev-parse", "--absolute-git-dir" }, root)
    return dir and vim.fs.joinpath(dir, "incognito-inplace.json")
end

function M.peek(root, owner)
    local file = manifest(root)
    local data = file and workspace.read(file)
    return data and data.owner == owner and data or nil
end

function M.open(root, owner, range)
    local file = manifest(root)
    if not file or not owner:match("^refs/heads/") then
        return nil, "Open the worktree of the local branch you want to review"
    end
    local ws = { manifest = file, lock = file .. ".lock" }
    local err
    ws.lock_owner, err = workspace.acquire(ws.lock)
    if not ws.lock_owner then
        return nil, err
    end
    local branch = git({ "symbolic-ref", "-q", "HEAD" }, root)
    local head = git({ "rev-parse", "HEAD" }, root)
    local saved = M.peek(root, owner)
    if branch == owner and head then
        ws.data = vim.tbl_extend("force", range, { N = head, path = root, attached = true })
    elseif not branch and saved and saved.N == head and saved.path == root then
        ws.data = saved
    else
        workspace.release(ws)
        return nil, "This checkout does not belong to " .. owner .. "; open that branch's worktree"
    end
    workspace.hold(ws)
    return ws
end

-- All decisions happen before the first Git mutation. Keep ordinary, named Git
-- stashes, including after apply. Never pop another worktree's stash@{0}.
function M.switch(ws, sha, attach, prepare, refresh)
    local d = ws.data
    local root = d.path
    local head = git({ "rev-parse", "HEAD" }, root)
    local branch = git({ "symbolic-ref", "-q", "HEAD" }, root)
    if head ~= d.N or branch ~= (d.attached and d.owner or nil) then
        return nil, "HEAD changed outside Incognito; keep any detached commits on a branch before continuing"
    end
    if not sha or git({ "rev-parse", "--verify", "--end-of-options", sha .. "^{commit}" }, root) ~= sha then
        return nil, "Invalid checkout target"
    end
    if not attach and not branch and sha == head then
        return true
    end
    for _, name in ipairs({
        "rebase-merge",
        "rebase-apply",
        "MERGE_HEAD",
        "CHERRY_PICK_HEAD",
        "REVERT_HEAD",
        "BISECT_LOG",
        "sequencer",
    }) do
        local path = git({ "rev-parse", "--path-format=absolute", "--git-path", name }, root)
        if not path or vim.uv.fs_stat(path) then
            return nil, "Finish the current Git operation before switching commits"
        end
    end
    if git({ "ls-files", "-u", "-z" }, root) ~= "" then
        return nil, "Resolve the unmerged index before switching commits"
    end
    local status, err = git({ "status", "--porcelain", "--untracked-files=all", "-z" }, root)
    if not status then
        return nil, err
    end
    local choice = prepare(status ~= "")
    if not choice then
        return nil, "Stayed on current commit"
    end
    local stash
    if choice ~= "clean" then
        local before, status_err = git({ "status", "--porcelain", "--untracked-files=all", "-z" }, root)
        if not before then
            return nil, status_err
        end
        local marker = ("Incognito %s %s %s"):format(d.owner, head:sub(1, 12), vim.fn.tempname())
        local _, save_err = git({ "stash", "push", "--include-untracked", "--message", marker }, root)
        if save_err then
            return nil, save_err
        end
        local list = git({ "stash", "list", "--format=%H %gs" }, root) or ""
        for line in list:gmatch("[^\n]+") do
            if vim.endswith(line, ": " .. marker) then
                stash = line:match("^(%x+)")
                break
            end
        end
        if before ~= "" and not stash then
            return nil, "Could not identify saved edits; inspect git stash list before switching"
        end
    end
    -- Also refuse nested repositories or changes that Git couldn't stash.
    if git({ "status", "--porcelain", "--untracked-files=all", "-z" }, root) ~= "" then
        return nil, "Checkout is still dirty; inspect git status and git stash list"
    end
    local args = { "switch", "--no-overwrite-ignore" }
    if attach then
        vim.list_extend(args, { "--", d.owner:sub(#"refs/heads/" + 1) })
    else
        vim.list_extend(args, { "--detach", sha })
    end
    local _, switch_err = git(args, root)
    local warning = stash and ("Edits saved in git stash list: " .. stash)
    if stash and (choice == "apply" or switch_err) then
        local _, apply_err = git({ "stash", "apply", "--index", stash }, root)
        if apply_err then
            warning = "Inspect git status; original stash retained at " .. stash .. ": " .. apply_err
        end
    end
    if switch_err then
        refresh()
        return nil, switch_err .. (warning and ("\n" .. warning) or "")
    end
    d.N, d.attached = git({ "rev-parse", "HEAD" }, root), attach or nil
    local saved, why = workspace.save(ws)
    if not saved then
        return nil, why
    end
    refresh()
    return true, warning
end

return M
