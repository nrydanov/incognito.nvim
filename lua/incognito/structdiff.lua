-- Structural diff signs driven by difftastic's JSON output.
--
-- While active, visible files in the review are diffed against `<base>:<path>`
-- with `difft --display=json`. Only lines with a *semantic* change get a sign,
-- a line highlight and an inline highlight on the changed tokens; pure
-- reformatting (reflows, indentation) produces no marks at all.
--
-- Doc: https://difftastic.wilfred.me.uk/json_output.html (needs DFT_UNSTABLE=yes)

local M = {}

local ns = vim.api.nvim_create_namespace("structdiff")
local group = vim.api.nvim_create_augroup("structdiff", { clear = true })
-- Overridden by require("incognito").setup().
M.config = { difft_cmd = "difft", debounce_ms = 300 }

-- state.base: commit to diff against
-- state.show_deleted: render deleted base lines as virtual lines
-- state.split: render the base file as a pane to the right of every line
-- state.bufs[bufnr] = { hunks, base_file, base_text, base_lines, captures, timer, request, generation, result }
-- state.overrides[bufnr] is the local base for Tip / since, even before display.
local state = { base = nil, show_deleted = false, split = false, wrap = {}, bufs = {} }
local resize_timer = vim.uv.new_timer()
local RESIZE_MS = 100

-- Lines git would flag but difft considers pure formatting. A default link
-- survives `:colorscheme`, so no ColorScheme hook is needed.
vim.api.nvim_set_hl(0, "StructDiffFormat", { link = "NonText", default = true })
-- Changed tokens: green for what the new side gained, red for what the old
-- side lost, as difft paints them. gitsigns' own *Inline groups share the
-- background of the line highlight in onedarkpro, so tokens would vanish.
vim.api.nvim_set_hl(0, "StructDiffAddInline", { link = "DiffAdd", default = true })
vim.api.nvim_set_hl(0, "StructDiffChangeInline", { link = "DiffAdd", default = true })
vim.api.nvim_set_hl(0, "StructDiffDeleteInline", { link = "DiffDelete", default = true })

-- difft picks the parser by file name, so temp copies keep the real basename.
local function temp_copy(name, lines)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local path = vim.fs.joinpath(dir, vim.fs.basename(name))
    vim.fn.writefile(lines, path)
    return path
end

-- Side by side the line tint goes: the tokens alone carry the difference.
local function mark_line(bufnr, lnum, kind)
    vim.api.nvim_buf_set_extmark(bufnr, ns, lnum - 1, 0, {
        sign_text = "┃",
        sign_hl_group = "GitSigns" .. kind,
        line_hl_group = not state.split and ("GitSigns" .. kind .. "Ln") or nil,
        priority = 6,
    })
end

-- difft columns are byte offsets, same as extmarks; just keep them in range.
-- The background must sit above syntax and treesitter (priorities 50 and
-- 100, see `vim.hl.priorities`), or their attributes swallow it.
local function mark_tokens(bufnr, lnum, kind, changes)
    local len = #(vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or "")
    for _, ch in ipairs(changes) do
        local s, e = math.min(ch.start, len), math.min(ch["end"], len)
        if s < e then
            vim.api.nvim_buf_set_extmark(bufnr, ns, lnum - 1, s, {
                end_col = e,
                hl_group = "StructDiff" .. kind .. "Inline",
                priority = vim.hl.priorities.user,
            })
        end
    end
end

-- Buffer lines as the file holds them: an empty buffer still has one ""
-- line, but git stores it as zero bytes.
local function file_lines(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    return (#lines == 1 and lines[1] == "") and {} or lines
end

-- Right-hand line numbers a plain line diff would flag, as a set.
local function text_changed_lines(bufnr)
    local lines = file_lines(bufnr)
    local new = #lines == 0 and "" or table.concat(lines, "\n") .. "\n"
    local diff = (vim.text and vim.text.diff) or vim.diff
    local hunks = diff(state.bufs[bufnr].base_text or "", new, { result_type = "indices" })
    local set = {}
    for _, h in ipairs(hunks or {}) do
        for lnum = h[3], h[3] + h[4] - 1 do
            set[lnum] = true
        end
    end
    return set, hunks
end

-- A sign alone, no line highlight: formatting-only lines and deletion stops.
local function mark_sign(bufnr, lnum, text, hl, priority)
    vim.api.nvim_buf_set_extmark(bufnr, ns, lnum - 1, 0, {
        sign_text = text,
        sign_hl_group = hl,
        priority = priority,
    })
end

-- A side of an aligned pair is null in the JSON where that side has no line.
local function present(v)
    return v ~= nil and v ~= vim.NIL
end

-- For every deleted base line (0-based), the 1-based buffer line it sits
-- above; `last + 1` when the deletion happened at the end of the file.
local function deletion_anchors(aligned, last)
    local anchors, pending = {}, {}
    for _, pair in ipairs(aligned or {}) do
        local lhs, rhs = pair[1], pair[2]
        if not present(rhs) then
            if present(lhs) then
                pending[#pending + 1] = lhs
            end
        else
            for _, l in ipairs(pending) do
                anchors[l] = math.min(rhs + 1, last + 1)
            end
            pending = {}
        end
    end
    for _, l in ipairs(pending) do
        anchors[l] = last + 1
    end
    return anchors
end

-- Syntax captures of the base text, per line: { {start, end, group}, ... }
-- with byte offsets, in query order (later ones win, as in the highlighter).
-- Parsed from the string, no buffer involved; cached with the base text.
local function base_captures(bufnr)
    local buf = state.bufs[bufnr]
    if buf.captures then
        return buf.captures
    end
    buf.captures = {}
    local lang = vim.treesitter.language.get_lang(vim.bo[bufnr].filetype)
    local ok, parser = pcall(vim.treesitter.get_string_parser, buf.base_text, lang)
    local query = ok and vim.treesitter.query.get(lang, "highlights")
    if not query then
        return buf.captures
    end
    for _, tree in ipairs(parser:parse(true)) do
        for id, node in query:iter_captures(tree:root(), buf.base_text) do
            local name = query.captures[id]
            if name:sub(1, 1) ~= "_" then
                local srow, scol, erow, ecol = node:range()
                for row = srow, math.min(erow, #buf.base_lines - 1) do
                    local s = row == srow and scol or 0
                    local e = row == erow and ecol or #buf.base_lines[row + 1]
                    buf.captures[row + 1] = buf.captures[row + 1] or {}
                    table.insert(buf.captures[row + 1], { s, e, "@" .. name .. "." .. lang })
                end
            end
        end
    end
    return buf.captures
end

-- One virtual line of base text: syntax colours from the captures, and the
-- deleted tokens emphasised on top. Every chunk carries `hl` (the row's
-- background) and, where it applies, the syntax group and the token group.
local function deleted_segments(text, changes, hl, captures)
    hl = hl or "GitSignsDeleteVirtLn"
    -- Per byte: the syntax group and whether difft marked it as removed.
    local syntax, changed = {}, {}
    for _, cap in ipairs(captures or {}) do
        for i = cap[1] + 1, math.min(cap[2], #text) do
            syntax[i] = cap[3]
        end
    end
    for _, ch in ipairs(changes) do
        for i = ch.start + 1, math.min(ch["end"], #text) do
            changed[i] = true
        end
    end
    -- One chunk per run of bytes that share both.
    local segs, from = {}, 1
    for i = 1, #text do
        if i == #text or syntax[i + 1] ~= syntax[from] or changed[i + 1] ~= changed[from] then
            local groups = { hl }
            groups[#groups + 1] = syntax[from]
            groups[#groups + 1] = changed[from] and "StructDiffDeleteInline" or nil
            segs[#segs + 1] = { text:sub(from, i), groups }
            from = i + 1
        end
    end
    if #segs == 0 then
        segs[1] = { "", hl }
    end
    return segs
end

-- The right pane covers half the text area, including its line numbers.
local NUM_W = 5

local function fit(segs, width, pad_hl, tabstop)
    local expanded, total = {}, 0
    for _, seg in ipairs(segs) do
        local text = seg[1]:gsub("\t", string.rep(" ", tabstop))
        expanded[#expanded + 1] = { text, seg[2] }
        total = total + vim.fn.strdisplaywidth(text)
    end
    if total <= width then
        if total < width then
            expanded[#expanded + 1] = { string.rep(" ", width - total), pad_hl }
        end
        return expanded
    end
    -- Too long: keep `width - 1` cells and end with an ellipsis.
    local out, budget = {}, width - 1
    for _, seg in ipairs(expanded) do
        local text = seg[1]
        if vim.fn.strdisplaywidth(text) > budget then
            -- Avoid trimming a long line one character at a time on resize.
            local lo, hi = 0, vim.fn.strchars(text)
            while lo < hi do
                local mid = math.ceil((lo + hi) / 2)
                if vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, mid)) <= budget then
                    lo = mid
                else
                    hi = mid - 1
                end
            end
            text = vim.fn.strcharpart(text, 0, lo)
        end
        if text ~= "" then
            out[#out + 1] = { text, seg[2] }
        end
        budget = budget - vim.fn.strdisplaywidth(text)
        if budget <= 0 then
            break
        end
    end
    -- A wide character cut short can leave a cell; pad it before the mark.
    if budget > 0 then
        out[#out + 1] = { string.rep(" ", budget), pad_hl }
    end
    out[#out + 1] = { "…", pad_hl }
    return out
end

local function pane_row(old_lnum, segs, width, pad_hl, tabstop)
    local row = {
        { "│ ", "WinSeparator" },
        { old_lnum and string.format("%4d ", old_lnum) or string.rep(" ", NUM_W), "LineNr" },
    }
    return vim.list_extend(row, fit(segs, width - NUM_W - 2, pad_hl, tabstop))
end

-- Deleted lines render as virtual lines above their anchor (or below the
-- last line) when `state.show_deleted` is on; either way the anchor becomes
-- a navigation stop with a "▁" sign unless it already carries a bright mark.
-- The old text of a changed line is shown the same way, right above it, so
-- a yellow line comes with what it replaced, as in gitsigns.
local function mark_deletions(bufnr, result, last, marked)
    local buf = state.bufs[bufnr]
    local anchors = deletion_anchors(result.aligned_lines, last)
    -- anchor -> { {old line (0-based), virtual line}, ... }
    local groups = {}
    local function add(anchor, old, changes)
        if state.split or not state.show_deleted then
            -- A navigation stop needs no virtual text or Tree-sitter parse.
            local stop = math.min(last, anchor)
            if not marked[stop] then
                marked[stop] = true
                mark_sign(bufnr, stop, "▁", "GitSignsDelete", 6)
            end
            return
        end
        local text, caps = buf.base_lines[old + 1], base_captures(bufnr)[old + 1]
        local virt = deleted_segments(text, changes, nil, caps)
        groups[anchor] = groups[anchor] or {}
        table.insert(groups[anchor], { old, virt })
    end
    if result.status == "deleted" then
        -- Buffer emptied: difft sends no chunks, every base line is gone.
        for i = 1, #buf.base_lines do
            add(last + 1, i - 1, {})
        end
    end
    for _, chunk in ipairs(result.chunks or {}) do
        for _, pair in ipairs(chunk) do
            local lhs, rhs = pair.lhs, pair.rhs
            -- In split mode the old text of a changed line lives in the pane.
            if lhs and buf.base_lines[lhs.line_number + 1] and not (rhs and state.split) then
                local anchor = rhs and math.min(rhs.line_number + 1, last + 1) or anchors[lhs.line_number] or last + 1
                add(anchor, lhs.line_number, lhs.changes or {})
            end
        end
    end
    for anchor, items in pairs(groups) do
        table.sort(items, function(a, b)
            return a[1] < b[1]
        end)
        local above = anchor <= last
        local stop = above and anchor or last
        vim.api.nvim_buf_set_extmark(bufnr, ns, stop - 1, 0, {
            virt_lines = vim.tbl_map(function(item)
                return item[2]
            end, items),
            virt_lines_above = above,
        })
        if not marked[stop] then
            marked[stop] = true
            mark_sign(bufnr, stop, "▁", "GitSignsDelete", 6)
        end
    end
end

-- Difftastic can omit aligned_lines for semantic "unchanged" (including
-- reflows). Match lines within each textual hunk, realigning after it. Rows
-- left only on the base side are virtual, never semantic navigation stops.
local function text_alignment(hunks, last)
    local old_of, old, new = {}, 1, 1
    for _, h in ipairs(hunks or {}) do
        local first = h[3] + (h[4] == 0 and 1 or 0)
        for i = new, first + math.min(h[2], h[4]) - 1 do
            old_of[i] = old + i - new
        end
        old = h[1] + math.max(h[2], 1)
        new = first + h[4]
    end
    for i = new, last do
        old_of[i] = old + i - new
    end
    return old_of
end

-- Keep syntax and alignment independent of window width. Only the fitted
-- virtual text and padding of old-only rows depend on the particular split.
local function layout(bufnr, result, last, hunks)
    local buf = state.bufs[bufnr]
    local old_of, changes = {}, {}
    if present(result.aligned_lines) and #result.aligned_lines > 0 then
        for _, pair in ipairs(result.aligned_lines) do
            if present(pair[1]) and present(pair[2]) then
                old_of[pair[2] + 1] = pair[1] + 1
            end
        end
    else
        old_of = text_alignment(hunks, last)
    end
    for _, chunk in ipairs(result.chunks or {}) do
        for _, pair in ipairs(chunk) do
            if pair.lhs then
                changes[pair.lhs.line_number + 1] = pair.lhs.changes or {}
            end
        end
    end
    local rows, captures = {}, base_captures(bufnr)
    for i, text in ipairs(buf.base_lines) do
        rows[i] = deleted_segments(text, changes[i] or {}, "Normal", captures[i])
    end
    return { rows = rows, old_of = old_of, last = last }
end

-- Window-scoped namespaces work for both virt_text and virt_lines (which
-- must participate in Neovim's layout, not just an ephemeral redraw).
local free_namespaces = {}
local function clear_pane(saved)
    if saved.ns then
        if vim.api.nvim_buf_is_valid(saved.buf) then
            vim.api.nvim_buf_clear_namespace(saved.buf, saved.ns, 0, -1)
        end
        free_namespaces[#free_namespaces + 1] = saved.ns
        saved.ns, saved.layout = nil, nil
    end
end

local function draw_pane(win, saved)
    local buf = state.bufs[saved.buf]
    local pane = buf and buf.layout
    if not pane or buf.tick ~= vim.api.nvim_buf_get_changedtick(saved.buf) then
        clear_pane(saved)
        return
    end
    local info = vim.fn.getwininfo(win)[1]
    local width = info.width - info.textoff
    if saved.layout == pane and saved.width == width then
        return
    end
    clear_pane(saved)
    local left = math.floor(width / 2)
    local right = width - left
    if right <= NUM_W + 2 then
        return
    end
    local id = table.remove(free_namespaces) or vim.api.nvim_create_namespace("")
    vim.api.nvim__ns_set(id, { wins = { win } })
    saved.ns, saved.layout, saved.width = id, pane, width
    local tabstop = vim.bo[saved.buf].tabstop
    local function row(old)
        local segs = old and pane.rows[old]
        return pane_row(segs and old or nil, segs or {}, right, "Normal", tabstop)
    end
    local previous = 0
    local function fill_gap(next_old, anchor, above)
        if next_old <= previous + 1 then
            return
        end
        local lines = {}
        for i = previous + 1, next_old - 1 do
            local padding = { { string.rep(" ", left), "Normal" } }
            lines[#lines + 1] = vim.list_extend(padding, row(i))
        end
        vim.api.nvim_buf_set_extmark(saved.buf, id, anchor - 1, 0, {
            virt_lines = lines,
            virt_lines_above = above,
        })
    end
    for lnum = 1, pane.last do
        local old = pane.old_of[lnum]
        if old and pane.rows[old] then
            fill_gap(old, lnum, true)
            previous = math.max(previous, old)
        end
        vim.api.nvim_buf_set_extmark(saved.buf, id, lnum - 1, 0, {
            virt_text = row(old),
            virt_text_win_col = left,
            right_gravity = false,
        })
    end
    fill_gap(#pane.rows + 1, pane.last, false)
end

--- Consecutive marked lines form one hunk, like gitsigns.
--- @param lines integer[] sorted, unique
--- @return { start: integer, stop: integer }[]
local function group_hunks(lines)
    local hunks = {}
    for _, l in ipairs(lines) do
        local h = hunks[#hunks]
        if h and l == h.stop + 1 then
            h.stop = l
        else
            hunks[#hunks + 1] = { start = l, stop = l }
        end
    end
    return hunks
end

local function apply(bufnr, result)
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    local marked = {} -- set of buffer lines that got a sign
    local last = vim.api.nvim_buf_line_count(bufnr)
    local hunks
    if result.status == "created" or state.bufs[bufnr].base_missing then
        for lnum = 1, last do
            mark_line(bufnr, lnum, "Add")
            marked[lnum] = true
        end
    else
        local textual = {}
        if not result.identical then
            textual, hunks = text_changed_lines(bufnr)
        end
        for _, chunk in ipairs(result.chunks or {}) do
            for _, pair in ipairs(chunk) do
                local rhs = pair.rhs
                if rhs and rhs.line_number + 1 <= last then
                    local lnum = rhs.line_number + 1
                    local kind = pair.lhs and "Change" or "Add"
                    mark_line(bufnr, lnum, kind)
                    mark_tokens(bufnr, lnum, kind, rhs.changes or {})
                    marked[lnum] = true
                    textual[lnum] = nil
                end
            end
        end
        mark_deletions(bufnr, result, last, marked)
        -- Whatever git flagged that difft did not: formatting only. Keeping
        -- these visible (dimly) is what makes a missed real change noticeable.
        for lnum in pairs(textual) do
            if lnum <= last then
                mark_sign(bufnr, lnum, "┃", "StructDiffFormat", 5)
            end
        end
    end
    local buf = state.bufs[bufnr]
    buf.layout = state.split and layout(bufnr, result, last, hunks) or nil
    if state.split then
        for win, saved in pairs(state.wrap) do
            if saved.buf == bufnr and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
                draw_pane(win, saved)
            end
        end
    end
    -- difft emits chunks in its own order; navigation wants buffer order.
    local lines = vim.tbl_keys(marked)
    table.sort(lines)
    state.bufs[bufnr].hunks = group_hunks(lines)
    state.bufs[bufnr].generation = (state.bufs[bufnr].generation or 0) + 1
end

-- One request owns the timer and each child in the Git -> difft chain. A
-- queued completion can outlive both the process and the buffer's old base.
local function cancel(buf)
    buf.timer:stop()
    local proc = buf.request and buf.request.proc
    buf.request = nil
    if proc and not proc:is_closing() then
        if proc.close then
            proc:close() -- Neovim 0.13+
        else
            proc:kill("sigterm")
        end
    end
end

local function current(req)
    local buf = state.bufs[req.bufnr]
    return buf
        and buf.request == req
        and vim.api.nvim_buf_is_loaded(req.bufnr)
        and vim.api.nvim_buf_get_changedtick(req.bufnr) == req.tick
end

local function launch(req, cmd, opts, done)
    local ok, proc = pcall(
        vim.system,
        cmd,
        opts,
        vim.schedule_wrap(function(res)
            req.proc = nil
            if req.temp then
                vim.fn.delete(vim.fs.dirname(req.temp), "rf")
            end
            if current(req) then
                done(res)
            end
        end)
    )
    if ok then
        req.proc = proc
    else
        if req.temp then
            vim.fn.delete(vim.fs.dirname(req.temp), "rf")
        end
        state.bufs[req.bufnr].request = nil
        vim.notify("structdiff: " .. tostring(proc), vim.log.levels.WARN)
    end
end

-- In Text mode difft returns all tokens in a changed line, including
-- unchanged ones. Diff the token streams to recover the changed byte ranges.
local function refine_text_changes(lhs, rhs)
    local function stream(side)
        local words, spans = {}, {}
        for _, span in ipairs(side.changes or {}) do
            if type(span.content) ~= "string" then
                return
            end
            if span.start < span["end"] then
                words[#words + 1], spans[#spans + 1] = span.content, span
            end
        end
        return #words > 0 and table.concat(words, "\n") .. "\n" or "", spans
    end
    local a, left = stream(lhs)
    local b, right = stream(rhs)
    if not a or not b then
        return
    end
    local diff = (vim.text and vim.text.diff) or vim.diff
    lhs.changes, rhs.changes = {}, {}
    for _, hunk in ipairs(diff(a, b, { result_type = "indices" })) do
        for i = hunk[1], hunk[1] + hunk[2] - 1 do
            lhs.changes[#lhs.changes + 1] = left[i]
        end
        for i = hunk[3], hunk[3] + hunk[4] - 1 do
            rhs.changes[#rhs.changes + 1] = right[i]
        end
    end
end

local function compare(req, buf)
    local function paint(result)
        buf.request, buf.result, buf.tick = nil, result, req.tick
        apply(req.bufnr, result)
    end
    if buf.base_missing then
        return paint({ status = "created" })
    end
    local lines = file_lines(req.bufnr)
    if vim.deep_equal(lines, buf.base_lines) then
        return paint({ status = "unchanged", identical = true })
    end
    buf.base_file = buf.base_file or temp_copy(buf.name, buf.base_lines)
    req.temp = temp_copy(buf.name, lines)
    launch(
        req,
        { M.config.difft_cmd, "--display=json", "--color=never", buf.base_file, req.temp },
        { text = true, env = { DFT_UNSTABLE = "yes" } },
        function(res)
            local ok, decoded = pcall(vim.json.decode, res.stdout or "")
            if res.code ~= 0 or not ok or type(decoded) ~= "table" then
                buf.request = nil
                return vim.notify("structdiff: difft failed: " .. vim.trim(res.stderr or ""), vim.log.levels.WARN)
            end
            if decoded.language == "Text" then
                for _, chunk in ipairs(decoded.chunks or {}) do
                    for _, pair in ipairs(chunk) do
                        if pair.lhs and pair.rhs then
                            refine_text_changes(pair.lhs, pair.rhs)
                        end
                    end
                end
            end
            paint(decoded)
        end
    )
end

local function run(req, buf)
    if not current(req) then
        return
    end
    if buf.base_lines then
        return compare(req, buf)
    end
    local base = state.overrides[req.bufnr] or state.base
    local rel = vim.fs.relpath(buf.root, buf.name)
    local function fail(res)
        buf.request = nil
        vim.notify("structdiff: " .. vim.trim(res.stderr or "cannot read base"), vim.log.levels.WARN)
    end
    local function ready(content)
        buf.base_missing = content == nil
        buf.base_text = content or ""
        buf.base_lines = vim.split(buf.base_text, "\n")
        if buf.base_lines[#buf.base_lines] == "" then
            table.remove(buf.base_lines)
        end
        compare(req, buf)
    end
    local function read(path, fallback)
        launch(
            req,
            { "git", "--no-pager", "cat-file", "blob", base .. ":" .. path },
            { cwd = buf.root, text = true },
            function(res)
                if res.code == 0 then
                    ready(res.stdout)
                else
                    fallback(res)
                end
            end
        )
    end
    -- Normal files need one non-blocking Git read. Only look for renames if
    -- that path was absent; an invalid base must never mark a whole file new.
    read(rel, function()
        launch(
            req,
            { "git", "--no-pager", "diff", "--name-status", "-M", "-z", "--diff-filter=R", base, "--" },
            { cwd = buf.root },
            function(res)
                if res.code ~= 0 then
                    return fail(res)
                end
                local fields = vim.split(res.stdout, "\0", { trimempty = true })
                for i = 1, #fields - 2, 3 do
                    if fields[i + 2] == rel then
                        return read(fields[i + 1], fail)
                    end
                end
                ready(nil)
            end
        )
    end)
end

function M.refresh(bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    if not state.base or not vim.api.nvim_buf_is_loaded(bufnr) or vim.bo[bufnr].buftype ~= "" then
        return
    end
    local buf = state.bufs[bufnr]
    if not buf then
        local name = vim.api.nvim_buf_get_name(bufnr)
        local root = name ~= "" and vim.fs.root(name, ".git")
        if not root or not state.targets[root] then
            return
        end
        buf = { timer = vim.uv.new_timer(), name = name, root = root }
        state.bufs[bufnr] = buf
    end
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    if buf.tick == tick or (buf.request and buf.request.tick == tick) then
        return
    end
    local initial = not buf.started
    buf.started = true
    cancel(buf)
    local req = { bufnr = bufnr, tick = tick }
    buf.request = req
    -- Never debounce the first view. Schedule so Tip can override the base
    -- before starting Git and multiple events for the same tick coalesce.
    local start = vim.schedule_wrap(function()
        run(req, buf)
    end)
    if initial then
        start()
    else
        buf.timer:start(M.config.debounce_ms, 0, start)
    end
end

local function detach(bufnr)
    local buf = state.bufs[bufnr]
    if not buf then
        return
    end
    cancel(buf)
    for _, saved in pairs(state.wrap) do
        if saved.buf == bufnr then
            clear_pane(saved)
        end
    end
    buf.timer:close()
    if buf.base_file then
        vim.fn.delete(vim.fs.dirname(buf.base_file), "rf")
    end
    if vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    end
    state.bufs[bufnr] = nil
end

--- Number of completed renders for a buffer (tests wait on it).
function M._generation(bufnr)
    local buf = state.bufs[bufnr or vim.api.nvim_get_current_buf()]
    return buf and buf.generation or 0
end

--- Diff one buffer against `base` instead of the common base; nil goes
--- back to it. `enable()` drops these.
function M.set_buf_base(bufnr, base)
    if not state.base then
        return
    end
    detach(bufnr)
    state.overrides[bufnr] = base
    if vim.fn.bufwinid(bufnr) ~= -1 then
        M.refresh(bufnr)
    end
end

-- Mode lifetime and per-buffer navigation are different: the current window
-- may be a picker, a placeholder, or a file from an unrelated checkout.
function M.enabled()
    return state.base ~= nil
end

function M.active(bufnr)
    return state.bufs[bufnr and bufnr ~= 0 and bufnr or vim.api.nvim_get_current_buf()] ~= nil
end

function M.includes(root)
    return state.base ~= nil and state.targets[root] == true
end

local function repaint_all()
    for bufnr, buf in pairs(state.bufs) do
        if buf.result and vim.api.nvim_buf_is_loaded(bufnr) and buf.tick == vim.api.nvim_buf_get_changedtick(bufnr) then
            apply(bufnr, buf.result) -- repaint from the last difft run: instant
        else
            M.refresh(bufnr)
        end
    end
end

--- Show/hide deleted base lines as virtual lines; signs and ]g stops stay.
--- @param value boolean? explicit state, flips when nil
function M.toggle_deleted(value)
    if value == nil then
        value = not state.show_deleted
    end
    state.show_deleted = value
    repaint_all()
    return value
end

-- 'wrap' belongs to a window/buffer pair. Do not change the window default
-- inherited by an unrelated file subsequently opened in the same split.
local function sync_wrap(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local saved = state.wrap[win]
    if saved and saved.buf ~= buf then
        clear_pane(saved)
        state.wrap[win], saved = nil, nil
    end
    if state.split and state.bufs[buf] then
        if not saved then
            state.wrap[win] = { buf = buf, wrap = vim.wo[win][0].wrap }
            vim.wo[win][0].wrap = false
        end
        draw_pane(win, state.wrap[win])
    elseif saved then
        clear_pane(saved)
        vim.wo[win][0].wrap = saved.wrap
        state.wrap[win] = nil
    end
end

--- Show/hide the base file on the right side of each window.
function M.toggle_split(value)
    if value == nil then
        value = not state.split
    end
    state.split = value
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        sync_wrap(win)
    end
    repaint_all()
    return value
end

-- Drop autocmds and buffers; display toggles (split, deleted) survive.
local function reset()
    vim.api.nvim_clear_autocmds({ group = group })
    resize_timer:stop()
    for bufnr in pairs(state.bufs) do
        detach(bufnr)
    end
end

function M.enable(base, source, worktree)
    if vim.fn.executable(M.config.difft_cmd) ~= 1 then
        vim.notify("structdiff: difft not found in PATH", vim.log.levels.ERROR)
        return false
    end
    reset()
    state.overrides = {}
    state.targets = {}
    source = source or vim.fs.root(0, ".git")
    if source then
        state.targets[source] = true
    end
    if worktree then
        state.targets[worktree] = true
    end
    state.base = base

    local function refresh_tab()
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            M.refresh(vim.api.nvim_win_get_buf(win))
            if state.split then
                sync_wrap(win)
            end
        end
    end
    vim.api.nvim_create_autocmd("TabEnter", { group = group, callback = refresh_tab })
    vim.api.nvim_create_autocmd("BufWinEnter", {
        group = group,
        callback = function(ev)
            M.refresh(ev.buf)
            if state.split then
                for _, win in ipairs(vim.fn.win_findbuf(ev.buf)) do
                    sync_wrap(win)
                end
            end
        end,
    })
    vim.api.nvim_create_autocmd("BufWinLeave", {
        group = group,
        callback = function(ev)
            for win, saved in pairs(state.wrap) do
                if saved.buf == ev.buf then
                    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == ev.buf then
                        vim.wo[win][0].wrap = saved.wrap
                    end
                    clear_pane(saved)
                    state.wrap[win] = nil
                end
            end
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        group = group,
        callback = function(ev)
            local win = tonumber(ev.match)
            if state.wrap[win] then
                clear_pane(state.wrap[win])
                state.wrap[win] = nil
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "WinNew", "WinResized", "VimResized" }, {
        group = group,
        callback = function()
            if state.split then
                resize_timer:start(
                    RESIZE_MS,
                    0,
                    vim.schedule_wrap(function()
                        if state.split then
                            refresh_tab()
                        end
                    end)
                )
            end
        end,
    })
    -- Stop work on the first keystroke; compute again only after InsertLeave.
    vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP" }, {
        group = group,
        callback = function(ev)
            local buf = state.bufs[ev.buf]
            if buf and buf.request and not current(buf.request) then
                cancel(buf)
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "BufFilePost", "BufWritePost", "TextChanged", "InsertLeave" }, {
        group = group,
        callback = function(ev)
            if state.bufs[ev.buf] or vim.fn.bufwinid(ev.buf) ~= -1 then
                M.refresh(ev.buf)
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete", "BufFilePre" }, {
        group = group,
        callback = function(ev)
            detach(ev.buf)
            state.overrides[ev.buf] = nil
        end,
    })
    refresh_tab()
    return true
end

function M.disable()
    reset()
    M.toggle_split(false) -- restores wrap; no buffers left to repaint
    state.wrap = {}
    state.base = nil
end

--- Jump to the start of the next/previous hunk, wrapping around like gitsigns,
--- and report the position the same way ("Hunk N of M").
--- @param dir "next" | "prev"
--- @return integer? index of the hunk landed on
function M.nav(dir)
    local buf = state.bufs[vim.api.nvim_get_current_buf()]
    local hunks = buf and buf.hunks or {}
    if #hunks == 0 then
        return vim.notify("structdiff: no changes", vim.log.levels.INFO)
    end
    local cur = vim.api.nvim_win_get_cursor(0)[1]
    -- Hunks are sorted: the first one after the cursor, or the last one before.
    local index = dir == "next" and 1 or #hunks
    for i, h in ipairs(hunks) do
        if dir == "next" and h.start > cur then
            index = i
            break
        elseif dir ~= "next" and h.start < cur then
            index = i
        end
    end
    vim.api.nvim_win_set_cursor(0, { hunks[index].start, 0 })
    vim.api.nvim_echo({ { ("Hunk %d of %d"):format(index, #hunks), "None" } }, false, {})
    return index
end

return M
