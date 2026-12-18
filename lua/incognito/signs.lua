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
    local config = require("gitsigns.config").config
    local add = signs.add
    local function render(self, buf, ...)
        local item = owned[buf]
        if not item then
            return add(self, buf, ...)
        end
        if item.structural then
            return
        end
        -- When all displays are off, Gitsigns returns before calling hl().
        -- Use its namespace so it clears these lines on updates and detach.
        if not (config.signcolumn or config.numhl or config.linehl or config._statuscolumn) then
            local marks, filter = ...
            for _, mark in ipairs(marks) do
                local line = mark.lnum
                if (not filter or filter(line)) and not self:contains(buf, line) then
                    api.nvim_buf_set_extmark(buf, self.ns, line - 1, 0, {
                        id = line,
                        priority = config.sign_priority,
                        line_hl_group = self:hl(mark.type, "hl") .. "Ln",
                    })
                end
            end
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

-- A standalone :Incognito since supplies a base without enabling review rendering.
local function sync(buf, base)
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
    if review then
        local root = cache.git_obj.repo.toplevel
        base = review.roots[root] and (review.overrides[buf] or review.base)
    end
    if not base or vim.bo[buf].buftype ~= "" then
        if item then
            owned[buf] = nil
            change(buf, item.original)
        end
        return
    end
    -- Avoid opening Git jobs in every loaded buffer on structural startup.
    local structural = review and review.structural
    if structural and not item and vim.fn.bufwinid(buf) == -1 then
        return
    end
    if item and item.base == base and item.structural == structural then
        return
    end
    item = item or { cache = cache, original = cache.file_mode and "FILE" or cache.git_obj.revision }
    item.base, item.structural = base, structural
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

api.nvim_create_autocmd("BufUnload", {
    group = api.nvim_create_augroup("incognito_signs_cleanup", { clear = true }),
    callback = function(ev)
        owned[ev.buf] = nil
        if review then
            review.overrides[ev.buf] = nil
        end
    end,
})

function M.set_buf_base(buf, base)
    if review then
        review.overrides[buf] = base
    end
    sync(buf, base)
end

function M.disable()
    if review then
        review = nil
        api.nvim_clear_autocmds({ group = group })
        restore_renderer()
        restore_renderer = nil
    end
    for buf in pairs(owned) do
        sync(buf)
    end
end

return M
