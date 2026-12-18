local M = {}
-- Source owns the UI; Review is a persistent detached experiment on N.
-- range.R stays fixed while N moves. Off/exit retain the disk, never autosave.
---@type table?
local commit_mode = nil
local workspace = require("incognito.workspace")
local signs = require("incognito.signs")
local ranges = {}
local sources = {}
local scopes = {}

M.config = {
    remote = "origin",
    -- Tried as <remote>/<name>, then as local branches.
    targets = { "main", "master" },
    -- Ignored directories of the checkout (at any depth) linked into the
    -- commit mode worktree, and the lockfiles that tell whether they fit.
    commit_mode = {
        link = {},
        lockfiles = {
            "package-lock.json",
            "npm-shrinkwrap.json",
            "pnpm-lock.yaml",
            "yarn.lock",
            "bun.lock",
            "bun.lockb",
        },
    },
}

local function repo_dir()
    local missing = vim.b.incognito_missing
    if missing then
        return missing.root
    end
    local name = vim.api.nvim_buf_get_name(0)
    if name == "" then
        return vim.uv.cwd()
    end
    return vim.fn.fnamemodify(name, ":h")
end

local function repo_root()
    local dir = repo_dir()
    return vim.fs.root(dir, ".git") or dir
end

local function source_root()
    if commit_mode then
        return commit_mode.root
    end
    local root = repo_root()
    return sources[root] or root
end

local function have_snacks()
    if Snacks == nil then
        vim.notify("Incognito: snacks.nvim is required for pickers", vim.log.levels.ERROR)
        return false
    end
    return true
end

local function git(args, cwd, stdin)
    local opts = { cwd = cwd, text = not vim.tbl_contains(args, "-z"), stdin = stdin }
    local res = vim.system(vim.list_extend({ "git", "--no-pager" }, args), opts):wait()
    if res.code ~= 0 then
        return nil, vim.trim(res.stderr or "")
    end
    if vim.tbl_contains(args, "-z") then
        return res.stdout
    end
    return vim.trim(res.stdout)
end

local function resolve_commit(root, rev)
    -- Git can resolve an ambiguous ref successfully; never discard that warning.
    local res = vim.system({
        "git",
        "-c",
        "core.warnAmbiguousRefs=true",
        "rev-parse",
        "--verify",
        "--end-of-options",
        rev .. "^{commit}",
    }, { cwd = root, text = true, env = { LC_ALL = "C" } }):wait()
    if res.code ~= 0 or (res.stderr or ""):find("ambiguous", 1, true) then
        return nil
    end
    return vim.trim(res.stdout)
end

local function merge_base(target, root, head)
    local base, err = git({ "merge-base", target, head or "HEAD" }, root)
    if not base then
        vim.notify("Incognito: " .. (err or "merge-base failed"), vim.log.levels.ERROR)
    end
    return base
end

-- root -> state file path, false outside a git repo.
local state_paths = {}

-- In the git common dir, so worktrees share it and it moves with the clone.
local function state_path(root)
    if state_paths[root] == nil then
        local dir = vim.uv.fs_stat(vim.fs.joinpath(root, ".git"))
            and git({ "rev-parse", "--path-format=absolute", "--git-common-dir" }, root)
        state_paths[root] = dir and vim.fs.joinpath(dir, "incognito.json") or false
    end
    return state_paths[root] or nil
end

local function load_state(root)
    local path = state_path(root)
    if not path or not vim.uv.fs_stat(path) then
        return {}
    end
    local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
    if ok and type(decoded) == "table" then
        return decoded
    end
    -- Keep the broken file for the user instead of overwriting it later.
    vim.uv.fs_rename(path, path .. ".bad")
    vim.notify("Incognito: " .. path .. " is not valid JSON, moved to " .. path .. ".bad", vim.log.levels.ERROR)
    return {}
end

local function save_state(root, state)
    local path = state_path(root)
    if not path then
        return vim.notify("Incognito: " .. root .. " is not a git repository", vim.log.levels.ERROR)
    end
    -- Write and rename, so a crash never leaves half a file behind.
    local tmp = path .. ".tmp"
    if vim.fn.writefile({ vim.json.encode(state) }, tmp) ~= 0 then
        return vim.notify("Incognito: cannot write " .. tmp, vim.log.levels.ERROR)
    end
    local ok, err = vim.uv.fs_rename(tmp, path)
    if not ok then
        vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
    end
end

local BASE_KEY = ".base"

-- The saved default is shared by all worktrees. An explicit :Incognito on
-- or structural target belongs to the active review, not to that default.
local active_review = nil
local target_cache = {}

local function detect_target(root)
    local remote, targets = M.config.remote, M.config.targets
    local head = git({ "symbolic-ref", "--short", "refs/remotes/" .. remote .. "/HEAD" }, root)
    if head then
        return head
    end
    local candidates = vim.tbl_map(function(name)
        return remote .. "/" .. name
    end, targets)
    for _, name in ipairs(vim.list_extend(candidates, targets)) do
        if git({ "rev-parse", "--verify", "--quiet", name }, root) then
            return name
        end
    end
    return targets[1] or "main"
end

local function resolve_target(root)
    if commit_mode and (root == commit_mode.worktree or root == commit_mode.root) then
        return commit_mode.range.target
    end
    if active_review and root == active_review.root then
        return active_review.target
    end
    local saved = load_state(root)[BASE_KEY]
    if type(saved) == "string" then
        return saved
    end
    target_cache[root] = target_cache[root] or detect_target(root)
    return target_cache[root]
end

-- Set one top-level key of the state file.
local function update_state(root, key, value)
    local state = load_state(root)
    state[key] = value
    save_state(root, state)
end

local function range_for(root)
    local saved = ranges[root] or (load_state(root)[".ranges"] or {})[root]
    -- An unrelated saved range must not override this session's target.
    local active = not commit_mode and active_review and root == active_review.root
    if saved and (not active or saved.target == active_review.target) then
        ranges[root] = saved
        return saved
    end
    local R = git({ "rev-parse", "--verify", "HEAD^{commit}" }, root)
    local target = resolve_target(root)
    local L = R and merge_base(target, root, R)
    if not L then
        return nil
    end
    local owner = git({ "symbolic-ref", "-q", "HEAD" }, root)
    return { target = target, L = L, R = R, owner = owner, follow = owner ~= nil }
end

local function save_range(root, range)
    ranges[root] = range
    local state = load_state(root)
    state[".ranges"] = state[".ranges"] or {}
    state[".ranges"][root] = range
    save_state(root, state)
end

-- A reviewed mark: { blob = id of the file content, head = HEAD sha }, both
-- taken when it was marked. Old marks were just the HEAD sha.
local function mark_of(marks, file)
    local mark = marks[file]
    return type(mark) == "string" and { head = mark } or mark
end

--- Blob ids of the working-tree files (not HEAD: an uncommitted edit after
--- the review still counts as a change). JSON false records a reviewed deletion;
--- nil means unknown (legacy mark or read failure). Don't follow dangling links.
local function blob_ids(root, files, deleted)
    local present, ids = {}, {}
    for _, file in ipairs(files) do
        local path = vim.fs.joinpath(root, file)
        local stat, _, code = vim.uv.fs_lstat(path)
        -- A directory can replace a deleted file, or a file can replace its parent.
        local replaced = code == "ENOTDIR" or (stat and stat.type == "directory")
        if code == "ENOENT" or (replaced and deleted and deleted[file]) then
            ids[file] = false
        else
            if stat and stat.type == "link" then
                stat = vim.uv.fs_stat(path)
            end
            if stat and stat.type == "file" then
                present[#present + 1] = file
            end
        end
    end
    local out = #present > 0 and git({ "hash-object", "--stdin-paths" }, root, table.concat(present, "\n") .. "\n")
    for i, id in ipairs(out and vim.split(out, "\n") or {}) do
        ids[present[i]] = id
    end
    return ids
end

function M.status_symbol(mark, blob)
    if not mark then
        return " "
    end
    if mark.blob == nil or blob == nil then
        return "?"
    end
    return mark.blob == blob and "✓" or "~"
end

-- Commit review marks share the state file, but not the MR-wide file records.
local function marks_for(state, target, sha)
    if not sha then
        return state[target] or {}
    end
    local commits = (state[".commits"] or {})[target] or {}
    if commits[sha] then
        return commits[sha]
    end
    -- Keep existing marks only for the commit at which they were recorded.
    local marks = {}
    for file in pairs(state[target] or {}) do
        local mark = mark_of(state[target], file)
        if mark.head == sha then
            marks[file] = mark
        end
    end
    return marks
end

local function review_sha(root)
    if commit_mode and root == commit_mode.worktree then
        return commit_mode.selected
    end
end

local function reviewed_status(root, target, files, deleted)
    local marks = marks_for(load_state(root), target, review_sha(root))
    local marked = vim.tbl_filter(function(file)
        return marks[file] ~= nil
    end, files)
    local ids = blob_ids(root, marked, deleted)

    local status = {}
    for _, file in ipairs(files) do
        status[file] = M.status_symbol(mark_of(marks, file), ids[file])
    end
    return status
end

-- Compare reviewed content with the commit, independently of the working tree.
local function commit_reviewed(root, sha, marks)
    local out = git({
        "diff-tree",
        "--root",
        "--no-commit-id",
        "--raw",
        "--no-abbrev",
        "-M",
        "--diff-merges=first-parent",
        "-r",
        "-z",
        sha,
    }, root)
    if not out or out == "" then
        return false
    end
    local fields = vim.split(out, "\0", { trimempty = true })
    local i = 1
    while i < #fields do
        local blob, status = fields[i]:match("^:%d+ %d+ %x+ (%x+) (%a)%d*$")
        local paths = (status == "R" or status == "C") and 2 or 1
        local mark = mark_of(marks, fields[i + paths])
        i = i + 1 + paths
        if not blob or not mark then
            return false
        end
        if status == "D" then
            if mark.blob or mark.head ~= sha then
                return false
            end
        elseif M.status_symbol(mark, blob) ~= "✓" then
            return false
        end
    end
    return true
end

local function rel_path(root)
    local name = vim.api.nvim_buf_get_name(0)
    if name == "" then
        return nil
    end
    return vim.fs.relpath(root, name)
end

-- In commit mode the review runs in the worktree, also when the current
-- buffer is a file of the user's checkout.
local function review_root()
    local root = repo_root()
    if commit_mode and root == commit_mode.root then
        return commit_mode.worktree
    end
    return root
end

-- Base to diff against and its name: the commit's parent in commit mode,
-- the merge base with `target` otherwise.
local function current_base(root, target)
    if commit_mode and commit_mode.worktree == root then
        return commit_mode.base, "the commit parent"
    end
    return merge_base(target, root), target
end

-- Only Source and the active detached Review participate. Tip buffers use N
-- instead of its parent, including when Gitsigns attaches after the switch.
local function display(root, base, structural)
    local sd = require("incognito.structdiff")
    local source = commit_mode and commit_mode.root or root
    local worktree = commit_mode and commit_mode.worktree
    local tip = commit_mode and commit_mode.tip
    if structural then
        if not sd.enable(base, source, worktree) then
            return false
        end
    else
        sd.disable()
    end
    for buf in pairs(tip or {}) do
        if vim.api.nvim_buf_is_loaded(buf) then
            tip[buf] = commit_mode.selected
            sd.set_buf_base(buf, tip[buf])
        else
            tip[buf] = nil
        end
    end
    signs.enable(source, worktree, base, structural, tip)
    return true
end

local function start_review(target, structural)
    local root = review_root()
    if commit_mode and root ~= commit_mode.worktree then
        return vim.notify("Incognito: current buffer is outside the active review", vim.log.levels.WARN)
    end
    target = target or resolve_target(root)
    local base, name = current_base(root, target)
    if base and display(root, base, structural) then
        if not commit_mode then
            active_review = { root = root, target = target, base = base }
        end
        vim.notify("Incognito" .. (structural and " (structural)" or "") .. ": diffing against " .. name)
    end
end

function M.on(target)
    start_review(target, false)
end

function M.on_structural(target)
    start_review(target, true)
end

local function mr_commits(root, range)
    range = range or range_for(root)
    if not range then
        return nil
    end
    local out, err = git({ "log", "--reverse", "--format=%H%x09%h%x09%s", range.L .. ".." .. range.R }, root)
    if not out then
        vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
        return nil
    end
    local commits = {}
    for _, line in ipairs(vim.split(out, "\n", { trimempty = true })) do
        local sha, short, subject = line:match("^(%x+)\t(%x+)\t(.*)$")
        commits[#commits + 1] = { sha = sha, short = short, subject = subject }
    end
    return commits
end

-- Stable Review ownership and Git lifecycle live in incognito.workspace.
local function commit_base(root, sha)
    return git({ "rev-parse", "--verify", sha .. "^1" }, root)
        or git({ "hash-object", "-t", "tree", "--stdin", "-w" }, root, "")
end

-- Dependencies are not in git, so the worktree borrows them from the
-- checkout: every ignored directory named in `link` gets a symlink at the
-- same place. Returns the linked paths.
local function link_ignored(root, worktree)
    local names = {}
    for _, name in ipairs(M.config.commit_mode.link or {}) do
        names[name] = true
    end
    if vim.tbl_isempty(names) then
        return {}
    end
    local out = git({ "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory" }, root) or ""
    local linked = {}
    for _, line in ipairs(vim.split(out, "\0", { trimempty = true })) do
        local rel = line:gsub("/$", "")
        local dest = vim.fs.joinpath(worktree, rel)
        local source = vim.fs.joinpath(root, rel)
        if
            names[vim.fs.basename(rel)]
            and vim.uv.fs_realpath(vim.fs.dirname(dest)) == vim.fs.dirname(dest)
            and vim.uv.fs_stat(vim.fs.dirname(dest))
            and (vim.uv.fs_readlink(dest) == source or (not vim.uv.fs_lstat(dest) and vim.uv.fs_symlink(source, dest)))
        then
            linked[#linked + 1] = rel
        end
    end
    return linked
end

-- Lockfiles that differ between the commit and the checkout: the linked
-- dependencies were installed for the latter, so LSP errors may be false.
local function lockfile_drift(root, sha)
    local specs = vim.tbl_map(function(name)
        return ":(glob)**/" .. name
    end, M.config.commit_mode.lockfiles or {})
    if #specs == 0 then
        return {}
    end
    local out = git(vim.list_extend({ "diff", "--name-only", sha, "--" }, specs), root) or ""
    return vim.split(out, "\n", { trimempty = true })
end

local function file_in(dir, buf)
    local name = vim.api.nvim_buf_get_name(buf)
    if name == "" then
        return nil
    end
    -- Default Review worktrees are nested inside Source's .git directory.
    local rel = vim.fs.relpath(dir, name)
    if rel and not vim.startswith(rel, ".git/") and vim.fs.root(name, ".git") == dir then
        return rel
    end
end

-- Buffers of files under `dir`.
local function buffers_in(dir)
    return vim.tbl_filter(function(bufnr)
        return file_in(dir, bufnr) ~= nil
    end, vim.api.nvim_list_bufs())
end

-- Keep the path even when N has no file. Never edit the Source copy as a fallback.
local function missing_buffer(root, rel, cursor)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.b[buf].incognito_missing = { root = root, rel = rel, cursor = cursor }
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "Incognito: " .. rel:gsub("\n", "\\n") .. " is not in this commit.",
        "",
        ":Incognito tip    Open the real Source file (if available)",
        ":Incognito files  Browse changed files",
    })
    vim.bo[buf].modified = false
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true
    return buf
end

local function show_buffer(win, target, cursor)
    -- :hide preserves unsaved Source edits even with 'nohidden'.
    local ok, err = pcall(vim.api.nvim_win_call, win, function()
        vim.cmd("hide buffer " .. target)
    end)
    if not ok or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= target then
        vim.notify("Incognito: window did not switch: " .. tostring(err or win), vim.log.levels.ERROR)
        return false
    end
    if cursor then
        vim.bo[target].buflisted = true
        pcall(vim.api.nvim_win_set_cursor, win, cursor)
    end
    return true
end

local function file_available(path, source)
    local stat = vim.uv.fs_stat(path)
    if stat or not source then
        return stat and stat.type == "file"
    end
    -- A new Source file can have unsaved edits before its first write.
    local buf = vim.fn.bufnr(path)
    return buf > 0 and vim.bo[buf].buftype == "" and vim.bo[buf].modified and vim.api.nvim_buf_get_name(buf) == path
end

local function move_windows(from, to, keep)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        local missing = vim.b[buf].incognito_missing
        local rel = missing and missing.root == from and missing.rel
            or (from ~= to and vim.bo[buf].buftype == "" and file_in(from, buf))
        if rel and not (keep and keep[buf] ~= nil) then
            local path = vim.fs.joinpath(to, rel)
            local cursor = missing and missing.cursor or vim.api.nvim_win_get_cursor(win)
            local safe = not sources[to] or workspace.safe_file(to, path)
            if safe and file_available(path, not sources[to]) then
                show_buffer(win, vim.fn.bufadd(path), cursor)
            elseif sources[to] and from ~= to then
                if not safe then
                    vim.notify("Incognito: refusing to open Review symlink: " .. path, vim.log.levels.WARN)
                end
                show_buffer(win, missing_buffer(to, rel, cursor))
            elseif not sources[to] then
                show_buffer(win, vim.api.nvim_create_buf(true, false))
            end
        end
    end
end

local function set_buf_base(bufnr, base)
    require("incognito.structdiff").set_buf_base(bufnr, base)
    signs.set_buf_base(bufnr, base)
end

local function discard_buffers(path)
    -- Wiping a visible buffer can close splits or expose an unrelated Source file.
    -- Park the windows first; only replace the placeholder if the new N has the file.
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local rel = file_in(path, vim.api.nvim_win_get_buf(win))
        if rel then
            show_buffer(win, missing_buffer(path, rel, vim.api.nvim_win_get_cursor(win)))
        end
    end
    -- Wipe the old buffer and undo history; never let old-N undo resurrect edits.
    for _, b in ipairs(buffers_in(path)) do
        vim.api.nvim_buf_delete(b, { force = true })
    end
end

local function commit_info(root, sha)
    local out = git({ "show", "-s", "--format=%h%x09%s", sha }, root) or ""
    local short, subject = out:match("^(%x+)\t(.*)$")
    return { sha = sha, short = short or sha:sub(1, 7), subject = subject or "" }
end

local function confirm_commit_switch(worktree)
    local modified = vim.tbl_filter(function(buf)
        return vim.bo[buf].modified
    end, buffers_in(worktree))
    if #modified == 0 then
        return true
    end

    local scope = #modified == 1 and vim.fs.basename(vim.api.nvim_buf_get_name(modified[1]))
        or ("%d Review buffers"):format(#modified)
    local choice = vim.fn.confirm(
        "Incognito: Unsaved changes in " .. scope .. ".\nSwitch commits?",
        "&Stay\nSa&ve and switch\n&Discard and switch",
        1
    )
    if choice ~= 2 then
        return choice == 3
    end

    for _, buf in ipairs(modified) do
        if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified then
            local err = vim.api.nvim_buf_call(buf, function()
                local ok, why = pcall(vim.cmd.write)
                if not ok then
                    return tostring(why)
                end
            end)
            if err then
                vim.notify("Incognito: Write failed: " .. err, vim.log.levels.ERROR)
                return false
            end
        end
    end
    -- Write autocommands can leave a Review buffer modified.
    for _, buf in ipairs(buffers_in(worktree)) do
        if vim.bo[buf].modified then
            vim.notify("Incognito: Review still has unsaved changes; staying on this commit.", vim.log.levels.WARN)
            return false
        end
    end
    return true
end

local function show_commit(index, range, selected, entering)
    local mode = entering or assert(commit_mode)
    local commit = selected or mode.commits[index]
    if not commit or (commit.sha ~= mode.ws.data.N and not confirm_commit_switch(mode.worktree)) then
        return false
    end
    -- A fixed window cannot be parked or moved out of Source. Refuse before checkout.
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.wo[win].winfixbuf then
            local buf = vim.api.nvim_win_get_buf(win)
            local missing = vim.b[buf].incognito_missing
            if
                (missing and missing.root == mode.worktree)
                or file_in(mode.worktree, buf)
                or (mode.tip[buf] == nil and vim.bo[buf].buftype == "" and file_in(mode.root, buf))
            then
                vim.notify("Incognito: cannot switch a Review window with 'winfixbuf' set", vim.log.levels.WARN)
                return false
            end
        end
    end
    -- Resolve the base before changing the checkout: Ctrl-C must not leave
    -- the new N on disk with the previous N's signs and parked windows.
    local resolved, base = pcall(commit_base, mode.root, commit.sha)
    if not resolved or not base then
        vim.notify("Incognito: " .. tostring(base or "cannot resolve commit parent"), vim.log.levels.ERROR)
        return false
    end
    local parked = false
    local ok, err, saved_ref = workspace.transition(mode.ws, commit.sha, range or mode.range, function()
        discard_buffers(mode.worktree)
        parked = true
    end, function()
        local choice = vim.fn.confirm(
            "Incognito: Review edits did not apply cleanly to the selected commit.",
            "&Stay\nSt&ash and switch\n&Discard and switch",
            1
        )
        if choice == 2 then
            return "stash"
        end
        if
            choice == 3
            and vim.fn.confirm("Discard all saved Review edits, including non-ignored new files?", "&No\n&Yes", 1)
                == 2
        then
            return "discard"
        end
    end)
    if not ok then
        if parked then
            move_windows(mode.worktree, mode.worktree)
        end
        if err then
            vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
        end
        return false
    end
    commit_mode = mode
    mode.index, mode.selected, mode.current = index, commit.sha, commit
    mode.outside = index == nil
    mode.base = base
    mode.generation = (mode.generation or 0) + 1
    move_windows(mode.worktree, mode.worktree)
    display(mode.root, mode.base, require("incognito.structdiff").enabled())
    move_windows(mode.root, mode.worktree, mode.tip)
    vim.notify(
        ("Incognito: %s/%d %s %s; Review %s; ignored artifacts retained"):format(
            index or "outside range",
            #mode.commits,
            commit.short,
            commit.subject,
            mode.worktree
        )
    )
    if err then
        vim.notify("Incognito: " .. err, vim.log.levels.WARN)
    elseif saved_ref then
        vim.notify("Incognito: To restore the edits in Review, run git stash apply --index " .. saved_ref)
    end
    local drift = #mode.linked > 0 and lockfile_drift(mode.root, commit.sha) or {}
    if #drift > 0 then
        vim.notify(
            "Incognito: " .. table.concat(drift, ", ") .. " differs from Source; linked dependencies may not fit N",
            vim.log.levels.WARN
        )
    end
    return true
end

local function enter_commit_mode(root, commits, index, range)
    range = range or range_for(root)
    if not range then
        return false
    end
    if not range.owner then
        vim.notify("Incognito: detached Source needs an explicit owner branch in head picker", vim.log.levels.ERROR)
        return false
    end
    local ws, err = workspace.open(root, range.owner, range, M.config.commit_mode)
    if not ws then
        vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
        return false
    end
    -- A moving branch changes the range, not the inspected commit. An
    -- explicit picker selection or a different pinned revision still wins.
    local selected
    if not index then
        local resume = range.follow or ws.data.R == range.R
        local sha = resume and ws.data.N or range.R
        for i, c in ipairs(commits) do
            if c.sha == sha then
                index = i
                break
            end
        end
        if not index then
            selected = commit_info(root, sha) -- N may be outside the new range.
        end
    end
    sources[ws.data.path] = root
    local entering = {
        root = root,
        worktree = ws.data.path,
        ws = ws,
        range = range,
        commits = commits,
        linked = {},
        tip = {},
    }
    if not show_commit(index, range, selected, entering) then
        return false
    end
    commit_mode.linked = link_ignored(root, ws.data.path)
    if #(M.config.commit_mode.link or {}) > 0 then
        vim.notify(
            "Incognito: opt-in dependency links are NOT isolated; external writes can modify Source",
            vim.log.levels.WARN
        )
    end
    local drift = #commit_mode.linked > 0 and lockfile_drift(root, commit_mode.selected) or {}
    if #drift > 0 then
        vim.notify(
            "Incognito: " .. table.concat(drift, ", ") .. " differs from Source; linked dependencies may not fit N",
            vim.log.levels.WARN
        )
    end
    save_range(root, range)
    return true
end

local function leave_commit_mode()
    local mode = assert(commit_mode)
    commit_mode = nil
    -- Keep modified buffers accessible and avoid nohidden errors; no autosave.
    local keep = {}
    for _, b in ipairs(buffers_in(mode.worktree)) do
        if vim.bo[b].modified then
            keep[b] = true
        end
    end
    move_windows(mode.worktree, mode.root, keep)
end

-- Where line `lnum` of `from` is in `to`, and whether it changed on the way:
-- a changed or deleted line lands on what took its place.
local function map_line(from, to, lnum)
    local a = table.concat(from, "\n") .. "\n"
    local b = table.concat(to, "\n") .. "\n"
    local offset = 0
    for _, hunk in ipairs(vim.diff(a, b, { result_type = "indices" })) do
        local sa, ca, sb, cb = unpack(hunk)
        -- A pure insertion (ca == 0) goes after line sa.
        if lnum < sa or (ca == 0 and lnum == sa) then
            break
        end
        if lnum < sa + ca then
            local target = cb > 0 and sb + math.min(lnum - sa, cb - 1) or sb + 1
            return math.max(1, math.min(target, #to)), true
        end
        offset = offset + cb - ca
    end
    return math.max(1, math.min(lnum + offset, #to)), false
end

-- Path of `rel` on the other side: from the commit to the working tree
-- (`to_tip`) or back. Same path, else a rename git sees; nil if absent.
local function counterpart(mode, rel, to_tip)
    local path = vim.fs.joinpath(to_tip and mode.root or mode.worktree, rel)
    if file_available(path, to_tip) then
        return rel
    end
    local sha = mode.selected
    local out = git({ "diff", "-M", "--name-status", "-z", "--diff-filter=R", sha }, mode.root) or ""
    local fields = vim.split(out, "\0", { trimempty = true })
    for i = 1, #fields - 2, 3 do
        local old, new = fields[i + 1], fields[i + 2]
        if to_tip and old == rel then
            return new
        elseif not to_tip and new == rel then
            return old
        end
    end
    return nil
end

local function missing_message(mode, rel)
    local sha = mode.selected
    local gone = git({ "log", "-1", "--diff-filter=D", "--format=%h %s", sha .. "..HEAD", "--", rel }, mode.root)
    return rel .. (gone and gone ~= "" and " was deleted in " .. gone or " is not in your working tree")
end

--- In commit mode, switch the current window between the file at the
--- commit and the same file in the working tree, keeping the cursor on
--- the same line of code.
function M.toggle_tip()
    local mode = commit_mode
    if not mode then
        return vim.notify("Incognito: commit mode is off, enter it from the MR commits picker", vim.log.levels.WARN)
    end
    local bufnr = vim.api.nvim_get_current_buf()
    local missing = vim.b[bufnr].incognito_missing
    local in_worktree = missing and missing.root == mode.worktree and missing.rel or file_in(mode.worktree, bufnr)
    local rel = in_worktree or file_in(mode.root, bufnr)
    if not rel or (not missing and vim.bo[bufnr].buftype ~= "") then
        return vim.notify("Incognito: current buffer is not a file of the review", vim.log.levels.WARN)
    end
    local to_tip = in_worktree ~= nil
    local other = counterpart(mode, rel, to_tip)
    if not other then
        if not to_tip then
            local win = vim.api.nvim_get_current_win()
            local placeholder = missing_buffer(mode.worktree, rel, vim.api.nvim_win_get_cursor(win))
            if show_buffer(win, placeholder) then
                mode.tip[bufnr] = nil
                set_buf_base(bufnr, mode.base)
            end
            return
        end
        return vim.notify("Incognito: " .. missing_message(mode, rel), vim.log.levels.WARN)
    end

    local file = vim.fs.joinpath(to_tip and mode.root or mode.worktree, other)
    if not to_tip then
        local safe, why = workspace.safe_file(mode.worktree, file)
        if not safe then
            return vim.notify("Incognito: refusing Review symlink: " .. why, vim.log.levels.ERROR)
        end
    end
    local target = vim.fn.bufadd(file)
    vim.fn.bufload(target)
    local view = vim.fn.winsaveview()
    local lnum, changed
    if missing then
        lnum, view.col = missing.cursor[1], missing.cursor[2]
    else
        lnum, changed = map_line(
            vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
            vim.api.nvim_buf_get_lines(target, 0, -1, false),
            view.lnum
        )
    end
    local ok, err = pcall(vim.api.nvim_win_set_buf, 0, target)
    if not ok then
        return vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
    end
    vim.bo[target].buflisted = true
    -- The line stays at the same height in the window.
    vim.fn.winrestview({ lnum = lnum, col = view.col, topline = math.max(1, lnum - (view.lnum - view.topline)) })

    local commit = mode.current
    local where
    if to_tip then
        mode.tip[target] = mode.selected
        set_buf_base(target, mode.selected)
        where = "working tree"
        if not git({ "merge-base", "--is-ancestor", commit.sha, "HEAD" }, mode.root) then
            vim.notify(
                "Incognito: HEAD of your checkout no longer contains "
                    .. commit.short
                    .. ", so this is not its later state",
                vim.log.levels.WARN
            )
        end
    else
        -- Back with the other checkout buffers, against the commit parent.
        mode.tip[bufnr] = nil
        set_buf_base(bufnr, mode.base)
        where = ("%s/%d %s"):format(mode.index or "outside range", #mode.commits, commit.short)
    end
    vim.notify("Incognito: " .. where .. (changed and ", this line was changed after the commit" or ""))
end

local function moved_branch_range(root, range)
    if range.follow == false or not range.owner then
        return nil
    end
    local R = resolve_commit(root, range.owner)
    local L = R and merge_base(range.target, root, R)
    if L and (L ~= range.L or R ~= range.R) then
        return vim.tbl_extend("force", range, { L = L, R = R, follow = true })
    end
end

local function update_picker_range(root, range)
    local commits = mr_commits(root, range)
    if not commits then
        return nil
    end
    -- Persist the new range against the same N before publishing the list.
    if commit_mode then
        local ws = commit_mode.ws
        local ok, err = workspace.transition(ws, ws.data.N, range)
        if not ok then
            vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
            return nil
        end
        local index
        for i, commit in ipairs(commits) do
            if commit.sha == commit_mode.selected then
                index = i
                break
            end
        end
        commit_mode.range, commit_mode.commits = range, commits
        commit_mode.index, commit_mode.outside = index, index == nil
    end
    save_range(root, range)
    return commits
end

local commit_preview_ns = vim.api.nvim_create_namespace("incognito_commit_preview")

local function render_commit_preview(ctx, buf, message, footer, stats)
    local lines = vim.split(message, "\n", { plain = true, trimempty = true })
    vim.list_extend(lines, { "", footer })
    local footer_row = #lines - 1
    local files = vim.split(stats, "\n", { plain = true, trimempty = true })
    local summary = table.remove(files)
    local heading = "Changed files"
    if summary then
        vim.list_extend(lines, { "", heading, vim.trim(summary) })
        vim.list_extend(lines, files)
    end
    ctx.preview:set_lines(lines)
    ctx.preview:highlight({ ft = "gitcommit" })

    local function highlight(row, col, length, group)
        if length > 0 then
            vim.api.nvim_buf_set_extmark(buf, commit_preview_ns, row, col, {
                end_col = col + length,
                hl_group = group,
            })
        end
    end
    highlight(footer_row, 0, #footer, "Comment")
    if summary then
        highlight(footer_row + 2, 0, #heading, "Title")
    end
    for i, line in ipairs(files) do
        local col, added, removed = line:match(" ()(%+*)(%-*)$")
        if col then
            local row = footer_row + 3 + i
            highlight(row, col - 1, #added, "Added")
            highlight(row, col - 1 + #added, #removed, "Removed")
        end
    end
end

local function preview_commit(ctx)
    if not ctx.item.sha then
        return
    end
    local buf = ctx.preview:scratch()
    local width = vim.api.nvim_win_get_width(ctx.win)
    local proc = vim.system(
        {
            "git",
            "--no-pager",
            "show",
            "--no-color",
            "--no-show-signature",
            "--no-notes",
            "--no-ext-diff",
            "--diff-merges=first-parent",
            "-M",
            "--format=%s%n%+b%x00%h · %an · %as%x00",
            ("--stat=%d"):format(width),
            ctx.item.sha,
            "--",
        },
        { cwd = ctx.item.cwd, text = true },
        vim.schedule_wrap(function(res)
            if ctx.preview.win.buf ~= buf or not vim.api.nvim_buf_is_loaded(buf) then
                return
            end
            local message, footer, stats = (res.stdout or ""):match("^(.-)%z(.-)%z(.*)$")
            if res.code ~= 0 or not stats then
                local err = vim.trim(res.stderr or "")
                ctx.preview:set_lines(vim.split(err ~= "" and err or "Could not load commit preview", "\n"))
                return
            end
            render_commit_preview(ctx, buf, message, footer, stats)
        end)
    )
    vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        once = true,
        callback = function()
            if not proc:is_closing() then
                proc:kill("sigterm")
            end
        end,
    })
end

--- Picker over the MR commits; confirming one enters commit mode on it
--- (or jumps there if commit mode is already on).
function M.commits()
    if not have_snacks() then
        return
    end
    local root = source_root()
    local range = range_for(root)
    if not range then
        return
    end
    local commits = commit_mode and commit_mode.commits
    local moved = moved_branch_range(root, range)
    if moved and range.follow then
        local updated = update_picker_range(root, moved)
        if not updated then
            return
        end
        range, commits = moved, updated
        moved = nil
    end
    commits = commits or mr_commits(root, range)
    if not commits and not moved then
        return
    end
    commits = commits or {}
    if #commits == 0 and not moved then
        return vim.notify("Incognito: no commits on top of " .. range.target, vim.log.levels.WARN)
    end

    local state = load_state(root)
    local items = {}
    if moved then
        items[1] = { text = "Branch moved: follow " .. range.owner, follow = true }
    end
    for i, c in ipairs(commits) do
        items[#items + 1] = {
            text = c.short .. " " .. c.subject,
            index = i,
            sha = c.sha,
            cwd = root,
            reviewed = commit_reviewed(root, c.sha, marks_for(state, range.target, c.sha)),
        }
    end
    local current_index = commit_mode and commit_mode.index
    if not current_index and not moved then
        local saved = workspace.peek(root, range.owner)
        if saved then
            for i, c in ipairs(commits) do
                if c.sha == saved.N then
                    current_index = i
                end
            end
        end
    end
    local row = moved and 1 or current_index or #commits
    Snacks.picker.pick({
        source = "mr_commits",
        title = ("Review commits: target %s; L %s → R %s"):format(range.target, range.L, range.R),
        items = items,
        win = { preview = { wo = { number = false, wrap = true, linebreak = true } } },
        on_show = function(picker)
            picker.list:view(row)
        end,
        format = function(item)
            if item.follow then
                return { { item.text, "SnacksPickerComment" } }
            end
            local c = commits[item.index]
            local current = commit_mode and commit_mode.index == item.index
            return {
                { item.reviewed and "✓ " or "  ", "SnacksPickerGitStatusAdded" },
                {
                    ("%d/%d"):format(item.index, #commits),
                    current and "SnacksPickerGitBranchCurrent" or "SnacksPickerComment",
                },
                { " " },
                { c.short, "SnacksPickerGitCommit" },
                { " " },
                { c.subject, "SnacksPickerGitMsg" },
            }
        end,
        preview = preview_commit,
        confirm = function(picker, item)
            picker:close()
            if not item then
                return
            end
            if item.follow then
                if update_picker_range(root, moved) then
                    M.commits()
                end
            elseif commit_mode then
                show_commit(item.index)
            else
                enter_commit_mode(root, commits, item.index, range)
            end
        end,
    })
end

--- Step to the next (1) or previous (-1) commit in commit mode.
function M.step_commit(delta)
    if not commit_mode then
        return vim.notify("Incognito: commit mode is off, enter it from the MR commits picker", vim.log.levels.WARN)
    end
    if not commit_mode.index then
        return vim.notify("Incognito: N is outside range; choose a commit or off", vim.log.levels.WARN)
    end
    local index = commit_mode.index + delta
    if index < 1 or index > #commit_mode.commits then
        return vim.notify("Incognito: no more commits", vim.log.levels.INFO)
    end
    show_commit(index)
end

-- Target is always resolved in Source. Changing only L never discards N.
local function use_base(root, rev)
    root = sources[root] or root
    local sha = resolve_commit(root, rev)
    if not sha then
        return vim.notify("Incognito: unknown/ambiguous revision " .. rev, vim.log.levels.ERROR)
    end
    local range = range_for(root)
    if not range then
        return
    end
    local L = merge_base(sha, root, range.R)
    if not L then
        return
    end
    range = vim.tbl_extend("force", range, { target = rev, L = L })
    update_state(root, BASE_KEY, rev)
    save_range(root, range)
    if commit_mode then
        local mode = commit_mode
        mode.range = range
        local commits = mr_commits(root, range)
        local index
        for i, c in ipairs(commits) do
            if c.sha == mode.selected then
                index = i
            end
        end
        if not index then
            vim.notify(
                "Incognito: N is outside the new range; choose a commit or off (experiment retained)",
                vim.log.levels.WARN
            )
            mode.outside = true
        else
            mode.outside = false
        end
        mode.commits, mode.index = commits, index
        mode.ws.data.target, mode.ws.data.L = rev, L
        local ok, err = workspace.save(mode.ws)
        if not ok then
            vim.notify("Incognito: " .. err, vim.log.levels.ERROR)
        end
    end
    if require("incognito.structdiff").enabled() then
        M.on_structural(rev)
    else
        M.on(rev)
    end
end

local function change_head(rev, owner)
    local root = source_root()
    if not rev or rev == "" then
        return false
    end
    local R = resolve_commit(root, rev)
    if not R then
        vim.notify("Incognito: unknown/ambiguous revision " .. rev, vim.log.levels.ERROR)
        return false
    end
    local branch = git({ "rev-parse", "--symbolic-full-name", "--verify", "--end-of-options", rev }, root)
    local follow = branch ~= nil and (vim.startswith(branch, "refs/heads/") or vim.startswith(branch, "refs/remotes/"))
    if follow then
        owner = branch
    end
    owner = owner or git({ "symbolic-ref", "-q", "HEAD" }, root)
    if not owner then
        vim.notify("Incognito: select an owner branch for detached Source", vim.log.levels.ERROR)
        return false
    end
    if not owner:match("^refs/heads/") and not owner:match("^refs/remotes/") then
        owner = "refs/heads/" .. owner
    end
    if not git({ "show-ref", "--verify", owner }, root) then
        vim.notify("Incognito: invalid owner branch", vim.log.levels.ERROR)
        return false
    end
    local target = resolve_target(root)
    local L = merge_base(target, root, R)
    if not L then
        return false
    end
    local range = { target = target, L = L, R = R, owner = owner, follow = follow }
    local mode = commit_mode
    if mode and mode.range.owner == owner then
        if mode.range.R == R and mode.range.L == L and mode.range.target == target then
            if mode.range.follow ~= follow then
                mode.range = range
                save_range(root, range)
            end
            return true
        end
        if follow and mode.range.follow then
            return update_picker_range(root, range) ~= nil
        end
        local commits = mr_commits(root, range)
        if not commits then
            return false
        end
        local at
        for i, c in ipairs(commits) do
            if c.sha == R then
                at = i
            end
        end
        local selected = not at and commit_info(root, R) or nil
        local old, index = mode.commits, mode.index
        mode.commits = commits
        if not show_commit(at, range, selected) then
            mode.commits, mode.index = old, index
            return false
        end
        mode.range = range
        save_range(root, range)
        return true
    end
    -- Prepare the other owner first; on failure the old mode and lock survive.
    local commits = mr_commits(root, range)
    if not commits or not enter_commit_mode(root, commits, nil, range) then
        return false
    end
    if mode then
        move_windows(mode.worktree, commit_mode.worktree)
    end
    return true
end

function M.change_head(rev, owner)
    local ok, result = pcall(change_head, rev, owner)
    if ok then
        return result
    end
    if result ~= "interrupted" then
        error(result, 0)
    end
    vim.notify("Incognito: head selection interrupted", vim.log.levels.WARN)
    return false
end

function M.set_head()
    if not have_snacks() then
        return
    end
    local root = source_root()
    local items = {}
    local branches = git({ "for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes" }, root) or ""
    for _, ref in ipairs(vim.split(branches, "\n", { trimempty = true })) do
        items[#items + 1] = { text = ref, rev = ref, owner = ref }
    end
    -- Search all reachable commits, not merely the current review range.
    local log = git({ "log", "--all", "--format=%H%x09%s" }, root) or ""
    for _, line in ipairs(vim.split(log, "\n", { trimempty = true })) do
        local sha, subject = line:match("^(%x+)\t(.*)$")
        items[#items + 1] = { text = sha .. " " .. subject, rev = sha }
    end
    Snacks.picker.pick({
        source = "incognito_head",
        title = "Review head R: branch / revision / SHA",
        format = "text",
        items = items,
        confirm = function(picker, item)
            local rev = item and item.rev or vim.trim(picker.input:get())
            picker:close()
            if rev == "" then
                return
            end
            local owner = item and item.owner or git({ "symbolic-ref", "-q", "HEAD" }, root)
            if owner then
                M.change_head(rev, owner)
            else
                local owners = {}
                for _, ref in ipairs(vim.split(branches, "\n", { trimempty = true })) do
                    owners[#owners + 1] = ref
                end
                vim.ui.select(owners, { prompt = "Review owner (Source remains detached):" }, function(choice)
                    if choice then
                        M.change_head(rev, choice)
                    end
                end)
            end
        end,
    })
end

local function tracked_items(base, root, head)
    local out, err = git({ "diff", "-M", "--name-status", "-z", base, head }, root)
    if not out then
        return vim.notify("Incognito: " .. (err or "diff failed"), vim.log.levels.ERROR)
    end
    -- Status, then the path; renames and copies give the old path first.
    local fields = vim.split(out, "\0", { trimempty = true })
    local items, seen, by_path = {}, {}, {}
    local i = 1
    while i < #fields do
        local kind = fields[i]:sub(1, 1)
        local paths = (kind == "R" or kind == "C") and 2 or 1
        local file = fields[i + paths]
        local rename = kind == "R" and fields[i + 1] or nil
        i = i + 1 + paths
        items[#items + 1] = {
            cwd = root,
            file = file,
            rename = rename,
            text = rename and (rename .. " -> " .. file) or file,
            status = " " .. kind,
        }
        seen[file] = items[#items]
        by_path[file] = seen[file]
        if rename then
            by_path[rename] = seen[file]
        end
    end
    -- A file on one side can be a directory on the other. Even literal
    -- Git pathspecs match its descendants, including under a rename source.
    for path in pairs(by_path) do
        for slash in path:gmatch("()/") do
            local parent = by_path[path:sub(1, slash - 1)]
            if parent then
                parent.descendants = parent.descendants or {}
                table.insert(parent.descendants, path)
            end
        end
    end
    return items, seen
end

-- Shared by Source and its Review, never written to the review marks file.
function M.scope(scope)
    local root = source_root()
    if scope == nil then
        scopes[root] = nil
        return
    end
    assert(type(scope) == "table" and vim.islist(scope.files), "scope.files must be a list of paths")
    assert(scope.name == nil or type(scope.name) == "string", "scope.name must be a string")
    local paths = {}
    for _, file in ipairs(scope.files) do
        assert(type(file) == "string" and file ~= "", "expected a non-empty file path")
        paths[file] = true
    end
    scopes[root] = { name = scope.name or "Scope", paths = paths }
end

-- Filter after Git detects renames, by the same destination path as reviewed marks.
local function scoped_items(scope, items)
    if not scope then
        return items, ""
    end
    local selected = vim.tbl_filter(function(item)
        return scope.paths[item.file]
    end, items)
    if #selected == 0 then
        vim.notify("Incognito: no changes in " .. scope.name)
        return nil
    end
    return selected, (" · %s %d/%d"):format(scope.name, #selected, #items)
end

local function diff_command(args, selected)
    local cmd = vim.list_extend({ "git", "--no-pager", "diff" }, args)
    if selected then
        cmd[#cmd + 1] = "--"
        local included = {}
        local function include(path)
            included[path] = true
            cmd[#cmd + 1] = ":(literal)" .. path
        end
        for _, item in ipairs(selected) do
            if item.rename then
                include(item.rename)
            end
            include(item.file)
        end
        for _, item in ipairs(selected) do
            for _, path in ipairs(item.descendants or {}) do
                if not included[path] then
                    cmd[#cmd + 1] = ":(exclude,literal)" .. path
                end
            end
        end
    end
    return cmd
end

function M.range()
    if not have_snacks() then
        return
    end
    local root = source_root()
    local range = range_for(root)
    if not range then
        return
    end
    local scope = scopes[root]
    local selected, suffix = nil, ""
    if scope then
        local items = tracked_items(range.L, root, range.R)
        if not items then
            return
        end
        selected, suffix = scoped_items(scope, items)
        if not selected then
            return
        end
    end
    Snacks.picker.pick({
        source = "incognito_range",
        title = "Clean range L → R (no experiments)" .. suffix,
        format = "text",
        items = { { text = ("target %s; L %s → R %s"):format(range.target, range.L, range.R), cwd = root } },
        preview = function(ctx)
            Snacks.picker.preview.cmd(
                diff_command({ "-M", "--no-ext-diff", range.L, range.R }, selected),
                ctx,
                { ft = "diff" }
            )
        end,
    })
end

--- Branch picker for the review base. Typed text that matches no branch is
--- taken as a revision, so `HEAD~1` or a hash work as well.
function M.set_base()
    if not have_snacks() then
        return
    end
    local root = source_root()
    Snacks.picker.git_branches({
        all = true,
        cwd = root,
        title = "Incognito: review base",
        win = { input = { keys = { ["<c-a>"] = false, ["<c-x>"] = false } } },
        confirm = function(picker, item)
            local rev = item and (item.branch or item.commit) or vim.trim(picker.input:get())
            picker:close()
            if rev == "" then
                return
            end
            use_base(root, rev)
        end,
    })
end

function M.off()
    scopes[source_root()] = nil
    active_review = nil
    if commit_mode then
        leave_commit_mode()
    end
    require("incognito.structdiff").disable()
    signs.disable()
    vim.notify("Incognito: off")
end

--- Mark files as reviewed at their present content (true) or unmark them (false).
--- @param reviewed table<string, boolean>
local function set_reviewed(root, target, reviewed, deleted)
    if vim.tbl_isempty(reviewed) then
        return
    end
    local head = git({ "rev-parse", "HEAD" }, root)
    local ids = blob_ids(root, vim.tbl_keys(reviewed), deleted)
    local state = load_state(root)
    local sha = review_sha(root)
    local marks = marks_for(state, target, sha)
    for file, on in pairs(reviewed) do
        if on and ids[file] == nil then
            vim.notify("Incognito: cannot read " .. file .. "; marks unchanged", vim.log.levels.WARN)
            return false
        end
        marks[file] = on and { blob = ids[file], head = head } or nil
    end
    if sha then
        state[".commits"] = state[".commits"] or {}
        state[".commits"][target] = state[".commits"][target] or {}
        -- Keep an empty entry so removing a mark cannot revive a legacy mark.
        state[".commits"][target][sha] = marks
    else
        state[target] = not vim.tbl_isempty(marks) and marks or nil
    end
    save_state(root, state)
    return true
end

function M.toggle_reviewed(target)
    local root = repo_root()
    target = target or resolve_target(root)
    local file = rel_path(root)
    if not file then
        return vim.notify("Incognito: current buffer is not a file in " .. root, vim.log.levels.WARN)
    end

    -- Only a current mark (✓) is taken back; a stale (~) or unknown (?) one
    -- is refreshed to the present content, since re-reading the file is what
    -- one just did.
    local on = reviewed_status(root, target, { file })[file] ~= "✓"
    if set_reviewed(root, target, { [file] = on }) then
        vim.notify("Incognito: " .. (on and "reviewed " or "unmarked ") .. vim.fs.basename(file))
    end
end

function M.since_review(target)
    local root = repo_root()
    target = target or resolve_target(root)
    local file = rel_path(root)
    local mark = file and mark_of(marks_for(load_state(root), target, review_sha(root)), file)
    local sha = mark and mark.head
    if not sha then
        return vim.notify("Incognito: " .. (file or "buffer") .. " was never reviewed", vim.log.levels.WARN)
    end

    set_buf_base(vim.api.nvim_get_current_buf(), sha)
    vim.notify("Incognito: showing changes since your review")
end

local function changed_items(base, root, scope)
    local items, seen = tracked_items(base, root)
    if not items then
        return
    end
    local untracked, untracked_err = git({ "ls-files", "--others", "--exclude-standard", "-z" }, root)
    if not untracked then
        return vim.notify("Incognito: " .. untracked_err, vim.log.levels.ERROR)
    end
    local base_files = {}
    if untracked ~= "" then
        local tree, why = git({ "ls-tree", "-r", "-z", base }, root)
        if not tree then
            return vim.notify("Incognito: " .. why, vim.log.levels.ERROR)
        end
        for _, entry in ipairs(vim.split(tree, "\0", { trimempty = true })) do
            local file = entry:match("^%d+ blob %x+\t(.*)$")
            if file then
                base_files[file] = true
            end
        end
    end
    for _, file in ipairs(vim.split(untracked, "\0", { trimempty = true })) do
        local item = seen[file]
        if not item then
            item = { cwd = root, file = file, text = file }
            items[#items + 1] = item
        end
        item.untracked, item.status = true, " A"
        local blob = base .. ":" .. file
        if base_files[file] then
            -- An untracked file can restore a path deleted or renamed since base.
            item.base_blob = blob
            local status, why =
                git({ "--literal-pathspecs", "diff", "--no-ext-diff", "--name-status", "-z", blob, "--", file }, root)
            if not status then
                return vim.notify("Incognito: " .. why, vim.log.levels.ERROR)
            end
            item.unchanged = status == ""
            item.status = " " .. status:sub(1, 1)
        end
    end
    items = vim.tbl_filter(function(item)
        return not item.unchanged
    end, items)
    local selected, suffix = scoped_items(scope, items)
    if not selected then
        return
    end
    return selected, vim.tbl_map(function(item)
        return item.file
    end, selected), suffix
end

-- difft as git's external diff engine: one process for the whole MR, and git
-- handles renames and new files for us.
local function difft_env(extra)
    local cmd = require("incognito.structdiff").config.difft_cmd
    return vim.tbl_extend("force", { GIT_EXTERNAL_DIFF = cmd, DFT_UNSTABLE = "yes" }, extra)
end

--- Per-file difft status ("changed" | "unchanged" | "created" | "deleted")
--- for the selected changes between `base` and the working tree, delivered async.
--- @param cb fun(status: table<string, string>)
function M.structural_status(base, root, cb, selected)
    vim.system(
        diff_command({ "-M", "--ext-diff", base }, selected),
        { cwd = root, text = true, env = difft_env({ DFT_DISPLAY = "json" }) },
        vim.schedule_wrap(function(res)
            local status = {}
            for _, line in ipairs(vim.split(res.stdout or "", "\n", { trimempty = true })) do
                local ok, decoded = pcall(vim.json.decode, line)
                if ok and type(decoded) == "table" and decoded.path then
                    status[decoded.path] = decoded.status
                end
            end
            cb(status)
        end)
    )
end

local last_file = {}

function M.files(target)
    if not have_snacks() then
        return
    end
    local root = review_root()
    target = target or resolve_target(root)
    -- In commit mode the worktree sits at the commit, so diffing its
    -- parent against it lists that commit's files only.
    -- Use the same resolved SHA as the signs, even if the branch moved.
    local base
    if not commit_mode and active_review and active_review.root == root and active_review.target == target then
        base = active_review.base
    else
        base = current_base(root, target)
    end
    if not base then
        return
    end

    local scope = scopes[sources[root] or root]
    local items, files, suffix = changed_items(base, root, scope)
    if not items then
        return
    end
    local deleted = {}
    for _, item in ipairs(items) do
        if item.status == " D" then
            deleted[item.file] = true
        end
    end
    local status = reviewed_status(root, target, files, deleted)

    -- In structural mode the list and the preview follow difft: files that
    -- only changed formatting are kept, but dimmed, so nothing disappears.
    local structural = require("incognito.structdiff").includes(root)
    local semantic = {}
    local empty_blob

    local function guarded_jump(p, _, action)
        for _, item in ipairs(p:selected({ fallback = true })) do
            if sources[root] then
                local safe, why = workspace.safe_file(root, vim.fs.joinpath(root, item.file))
                if not safe then
                    vim.notify("Incognito: refusing Review symlink: " .. why, vim.log.levels.ERROR)
                    return
                end
            end
        end
        require("snacks.picker.actions").jump(p, nil, action or {})
    end

    local key = table.concat({ root, target, review_sha(root) or "" }, "\0")
    local picker = Snacks.picker.pick({
        source = "mr_files",
        on_show = function(picker)
            for row, file in ipairs(files) do
                if file == last_file[key] then
                    picker.list:view(row)
                    break
                end
            end
        end,
        on_close = function(picker)
            local item = picker:current()
            if item then
                last_file[key] = item.file
            end
        end,
        cwd = root,
        confirm = guarded_jump,
        title = (
            commit_mode and ("Commit + edits vs parent " .. base)
            or ("Source + edits vs L " .. base .. " (target " .. target .. ")")
        )
            .. (structural and " (structural)" or "")
            .. suffix,
        items = items,
        format = function(item, picker)
            local symbol = status[item.file] or " "
            local hl = symbol == "✓" and "SnacksPickerGitStatusAdded" or "SnacksPickerGitStatusModified"
            local ret = { { symbol, hl }, { " " } }
            local rest = Snacks.picker.format.git_status(item, picker)
            if not item.rename and semantic[item.file] == "unchanged" then
                -- Same row (icon included), just dimmed and with "=" for status.
                rest[1] = { " =", "StructDiffFormat" }
                for i = 2, #rest do
                    if rest[i][2] then
                        rest[i][2] = "StructDiffFormat"
                    end
                end
            end
            return vim.list_extend(ret, rest)
        end,
        preview = function(ctx)
            if sources[root] and not workspace.safe_file(root, vim.fs.joinpath(root, ctx.item.file)) then
                ctx.preview:set_lines({ "Review symlink: open Source explicitly; not an isolated writable file" })
                return
            end
            -- `git diff` runs GIT_EXTERNAL_DIFF unless told --no-ext-diff.
            local ext = structural and "--ext-diff" or "--no-ext-diff"
            local opts = structural and { env = difft_env({ DFT_DISPLAY = "inline", DFT_COLOR = "always" }) }
                or { ft = "diff" }
            local from = ctx.item.base_blob or base
            if ctx.item.untracked and not ctx.item.base_blob then
                -- A blob-to-file diff exits successfully when the file differs.
                if not empty_blob then
                    local err
                    empty_blob, err = git({ "hash-object", "-w", "--stdin" }, root, "")
                    if not empty_blob then
                        return ctx.preview:notify(err, "error")
                    end
                end
                from = empty_blob
            end
            -- Git filters paths before detecting renames. A destination alone
            -- would turn a rename into a whole-file addition in both previews.
            local args = ctx.item.rename and { "-M", ext, from } or { ext, from }
            Snacks.picker.preview.cmd(diff_command(args, { ctx.item }), ctx, opts)
        end,
        actions = {
            jump = guarded_jump,
            edit = guarded_jump,
            -- Quickfix/location export must not bypass the lexical-path guard.
            qflist = function(p)
                for _, item in ipairs(p:items()) do
                    if sources[root] and not workspace.safe_file(root, vim.fs.joinpath(root, item.file)) then
                        return vim.notify(
                            "Incognito: Review symlink cannot be exported as an isolated writable file",
                            vim.log.levels.ERROR
                        )
                    end
                end
                require("snacks.picker.actions").qflist(p)
            end,
            qflist_all = function(p)
                for _, item in ipairs(p:items()) do
                    if sources[root] and not workspace.safe_file(root, vim.fs.joinpath(root, item.file)) then
                        return vim.notify("Incognito: Review symlink export refused", vim.log.levels.ERROR)
                    end
                end
                require("snacks.picker.actions").qflist_all(p)
            end,
            loclist = function(p)
                for _, item in ipairs(p:items()) do
                    if sources[root] and not workspace.safe_file(root, vim.fs.joinpath(root, item.file)) then
                        return vim.notify("Incognito: Review symlink export refused", vim.log.levels.ERROR)
                    end
                end
                require("snacks.picker.actions").loclist(p)
            end,
            toggle_reviewed = function(picker)
                -- Toggle each file on its own: current marks (✓) come off,
                -- stale (~), unknown (?) and missing ones get the present content.
                local reviewed = {}
                for _, item in ipairs(picker:selected({ fallback = true })) do
                    reviewed[item.file] = status[item.file] ~= "✓"
                end
                set_reviewed(root, target, reviewed, deleted)
                status = reviewed_status(root, target, files, deleted)
                picker.list:update({ force = true })
            end,
        },
        win = {
            input = { keys = { ["<c-r>"] = { "toggle_reviewed", mode = { "i", "n" } } } },
            list = { keys = { ["<c-r>"] = "toggle_reviewed" } },
        },
    })

    if structural then
        local mode, generation = commit_mode, commit_mode and commit_mode.generation
        M.structural_status(base, root, function(result)
            if commit_mode ~= mode or (mode and mode.generation ~= generation) then
                return
            end
            semantic = result
            if not picker.closed then
                picker.list:update({ force = true })
            end
        end, scope and items)
    end
end

-- Exported for tests and for other modules that share the state file.
M.git = git
M.repo_root = repo_root
M.rel_path = rel_path
M.load_state = load_state
M.save_state = save_state
M.have_snacks = have_snacks
M._reviewed_status = reviewed_status
M._commit_reviewed = commit_reviewed
M._use_base = use_base
M._mr_commits = mr_commits
M._enter_commit_mode = enter_commit_mode
M._map_line = map_line
M._range_for = range_for
M._changed_items = changed_items
M._commit_base = commit_base
M._commit_mode = function()
    return commit_mode
end

return M
