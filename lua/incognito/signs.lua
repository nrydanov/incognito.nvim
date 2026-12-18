-- Buffer-local Gitsigns integration. A second checkout of the same repository
-- is not part of the review, even when it has all the same commits.
local M = {}
local api = vim.api
local group = api.nvim_create_augroup("incognito_signs", { clear = true })
local owned = {}
local review
local restore_renderer

-- Gitsigns only exposes global toggles for signs and linehl. Filter its sign
-- renderer instead of detaching buffers (which would break stage/reset/blame).
-- This is the only Gitsigns-internal rendering hook; undo it on :Incognito off.
local function install_renderer()
    local signs = require("gitsigns.signs")
    local add = signs.add
    local function render(self, buf, ...)
        local item = owned[buf]
        if not item then
            return add(self, buf, ...)
        end
        if item.structural then
            return
        end
        -- Ask for line highlights only for this call, without changing config.
        local proxy = setmetatable({
            hl = function(_, kind, attr)
                if attr == "linehl" then
                    return self:hl(kind, "hl") .. "Ln"
                end
                return self:hl(kind, attr)
            end,
        }, { __index = self })
        return add(proxy, buf, ...)
    end
    signs.add = render
    return function()
        if signs.add == render then
            signs.add = add
        end
    end
end

local function change(buf, base)
    api.nvim_buf_call(buf, function()
        require("gitsigns").change_base(base, false, function(err)
            if err and api.nvim_buf_is_loaded(buf) then
                vim.notify("Incognito: gitsigns: " .. tostring(err), vim.log.levels.ERROR)
            end
        end)
    end)
end

local function sync(buf)
    if not api.nvim_buf_is_loaded(buf) then
        owned[buf] = nil
        return
    end
    local cache = require("gitsigns.cache").cache[buf]
    local item = owned[buf]
    if item and item.cache ~= cache then
        owned[buf], item = nil, nil
    end
    if not cache then
        return -- GitSignsUpdate retries after attachment.
    end
    local root = cache.git_obj.repo.toplevel
    if not review or not review.roots[root] or vim.bo[buf].buftype ~= "" then
        if item then
            owned[buf] = nil
            change(buf, item.original)
        end
        return
    end
    -- Avoid opening Git jobs in every loaded buffer on structural startup.
    if review.structural and not item and vim.fn.bufwinid(buf) == -1 then
        return
    end
    local base = review.overrides[buf] or review.base
    if item and item.base == base and item.structural == review.structural then
        return
    end
    item = item or { cache = cache, original = cache.file_mode and "FILE" or cache.git_obj.revision }
    item.base, item.structural = base, review.structural
    owned[buf] = item
    change(buf, base)
end

function M.enable(source, worktree, base, structural, overrides)
    local roots = { [source] = true }
    if worktree then
        roots[worktree] = true
    end
    review = {
        roots = roots,
        base = base,
        structural = structural,
        overrides = vim.tbl_extend("force", {}, overrides or {}),
    }
    if not restore_renderer then
        restore_renderer = install_renderer()
        local function later(buf)
            if buf then
                vim.schedule(function()
                    if review then
                        sync(buf)
                    end
                end)
            end
        end
        api.nvim_create_autocmd("User", {
            group = group,
            pattern = "GitSignsUpdate",
            callback = function(ev)
                later(ev.data and ev.data.buffer)
            end,
        })
        api.nvim_create_autocmd("BufWinEnter", {
            group = group,
            callback = function(ev)
                if review.structural then
                    later(ev.buf)
                end
            end,
        })
        api.nvim_create_autocmd("TabEnter", {
            group = group,
            callback = function()
                if review.structural then
                    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
                        later(api.nvim_win_get_buf(win))
                    end
                end
            end,
        })
        api.nvim_create_autocmd("BufUnload", {
            group = group,
            callback = function(ev)
                owned[ev.buf] = nil
                review.overrides[ev.buf] = nil
            end,
        })
    end
    if structural then
        -- Previously owned buffers may also need their old base restored.
        for buf in pairs(owned) do
            sync(buf)
        end
        for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
            sync(api.nvim_win_get_buf(win))
        end
    else
        for _, buf in ipairs(api.nvim_list_bufs()) do
            sync(buf)
        end
    end
end

function M.set_buf_base(buf, base)
    if review then
        review.overrides[buf] = base
        sync(buf)
    else
        change(buf, base)
    end
end

function M.disable()
    if not review then
        return
    end
    review = nil
    api.nvim_clear_autocmds({ group = group })
    restore_renderer()
    restore_renderer = nil
    for buf in pairs(owned) do
        sync(buf)
    end
end

return M
