local M = {}

local Log = require("core.log")

function M.is_client_active(name)
    for _, client in ipairs(vim.lsp.get_clients()) do
        if client.name == name then
            return client
        end
    end
end

function M.get_active_clients_by_ft(filetype)
    local matches = {}
    local clients = vim.lsp.get_clients()
    for _, client in pairs(clients) do
        local supported_filetypes = client.config.filetypes or {}
        if client.name ~= "null-ls" and vim.tbl_contains(supported_filetypes, filetype) then
            table.insert(matches, client)
        end
    end
    return matches
end

function M.get_client_capabilities(client_id)
    local client = vim.lsp.get_client_by_id(tonumber(client_id))
    if not client then
        Log:warn("Unable to determine client from client_id: " .. client_id)
        return
    end

    local enabled_caps = {}
    for capability, status in pairs(client.server_capabilities) do
        if status == true then
            table.insert(enabled_caps, capability)
        end
    end

    return enabled_caps
end

function M.setup_document_highlight(client, bufnr)
    if cfg.builtin.illuminate.active then
        Log:debug "skipping setup for document_highlight, illuminate already active"
        return
    end
    local status_ok, highlight_supported = pcall(function()
        return client:supports_method "textDocument/documentHighlight"
    end)
    if not status_ok or not highlight_supported then
        return
    end
    local group = "lsp_document_highlight"
    local hl_events = { "CursorHold", "CursorHoldI" }

    local ok, hl_autocmds = pcall(vim.api.nvim_get_autocmds, {
        group = group,
        buf = bufnr,
        event = hl_events,
    })

    if ok and #hl_autocmds > 0 then
        return
    end

    vim.api.nvim_create_augroup(group, { clear = false })
    vim.api.nvim_create_autocmd(hl_events, {
        group = group,
        buf = bufnr,
        callback = vim.lsp.buf.document_highlight,
    })
    vim.api.nvim_create_autocmd("CursorMoved", {
        group = group,
        buf = bufnr,
        callback = vim.lsp.buf.clear_references,
    })
end

function M.setup_document_symbols(client, bufnr)
    vim.g.navic_silence = false
    local symbols_supported = client:supports_method "textDocument/documentSymbol"
    if not symbols_supported then
        Log:debug("skipping setup for document_symbols, method not supported by " .. client.name)
        return
    end
    local status_ok, navic = pcall(require, "nvim-navic")
    if status_ok then
        navic.attach(client, bufnr)
    end
end

--- Enable inlay hints for a buffer.
---@param bufnr integer
function M.enable_inlay_hints(bufnr)
    vim.lsp.inlay_hint.enable(true, { bufnr = bufnr })
end

--- Register the inlay hint toggle mapping for an LSP buffer.
--- Callers own the support check: `common_on_attach` calls this when
--- `client:supports_method` is true, while the jdtls provider calls it explicitly
--- because JDT LS registers `textDocument/inlayHint` only after initialize.
---@param bufnr integer
function M.setup_inlay_hints(bufnr)
    vim.keymap.set("n", "<leader>lh", function()
        M.toggle_inlay_hints(bufnr)
    end, {
        buffer = bufnr,
        desc = "Toggle Inlay Hints",
    })
end

--- Toggle inlay hints for a buffer (defaults to the current buffer).
---@param bufnr integer?
function M.toggle_inlay_hints(bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local enabled = vim.lsp.inlay_hint.is_enabled({ bufnr = bufnr })
    vim.lsp.inlay_hint.enable(not enabled, { bufnr = bufnr })
end

function M.setup_codelens_refresh(client, bufnr)
    local status_ok, codelens_supported = pcall(function()
        return client:supports_method "textDocument/codeLens"
    end)
    if not status_ok or not codelens_supported then
        return
    end
    local group = "lsp_code_lens_refresh"
    local cl_events = { "BufEnter", "InsertLeave" }
    local ok, cl_autocmds = pcall(vim.api.nvim_get_autocmds, {
        group = group,
        buf = bufnr,
        event = cl_events,
    })

    if ok and #cl_autocmds > 0 then
        return
    end
    vim.api.nvim_create_augroup(group, { clear = false })
    vim.api.nvim_create_autocmd(cl_events, {
        group = group,
        buf = bufnr,
        callback = function()
            vim.lsp.codelens.enable(true, { bufnr = bufnr })
        end,
    })
end

---filter passed to vim.lsp.buf.format
---always selects null-ls if it's available and caches the value per buffer
---@param client table client attached to a buffer
---@return boolean if client matches
function M.format_filter(client)
    local filetype = vim.bo.filetype
    local n = require("null-ls")
    local s = require("null-ls.sources")
    local method = n.methods.FORMATTING
    local available_formatters = s.get_available(filetype, method)

    if #available_formatters > 0 then
        return client.name == "null-ls"
    elseif client:supports_method "textDocument/formatting" then
        return true
    else
        return false
    end
end

---Simple wrapper for vim.lsp.buf.format() to provide defaults
---@param opts table|nil
function M.format(opts)
    opts = opts or {}
    opts.filter = opts.filter or M.format_filter

    return vim.lsp.buf.format(opts)
end

---Convert locations to quickfix items without loading non-file buffers.
---vim.lsp.util.locations_to_items() calls bufload() for non-file URIs; for
---jdt:// that runs the decompile BufReadCmd synchronously for every result,
---freezing the editor when a references response contains many classes.
---Non-file URIs get placeholder entries; the buffer is loaded only if chosen.
---@param locations lsp.Location[]|lsp.LocationLink[]
---@param position_encoding string
---@return vim.quickfix.entry[]
local function locations_to_items(locations, position_encoding)
    local items, file_locations = {}, {}
    for _, location in ipairs(locations) do
        local uri = location.uri or location.targetUri
        local scheme = uri and uri:match("^([%a][%w+.-]*):")
        if scheme and scheme:lower() == "file" then
            file_locations[#file_locations + 1] = location
        elseif uri then
            local range = location.range or location.targetSelectionRange
            if range then
                items[#items + 1] = {
                    filename = vim.uri.to_fname(uri),
                    lnum = range.start.line + 1,
                    end_lnum = range["end"].line + 1,
                    col = 1,
                    end_col = 1,
                    text = "",
                    user_data = location,
                }
            end
        end
    end
    if #file_locations > 0 then
        vim.list_extend(
            items,
            vim.lsp.util.locations_to_items(file_locations, position_encoding)
        )
    end
    return items
end

---Turn `locations` responses from `vim.lsp.buf_request_all` into quickfix items.
---Returns errors separately so callers can decide whether to notify or stay silent.
---@param results table<integer, { err?: lsp.ResponseError, error?: lsp.ResponseError, result?: lsp.Location[] }>
---@param method string
---@param notify? boolean notify each error (default true)
---@return vim.quickfix.entry[], string[]
function M.collect_location_items(results, method, notify)
    local items, errors = {}, {}
    for client_id, response in pairs(results) do
        local err = response.err or response.error
        if err then
            local message = method .. " : " .. (err.message or vim.inspect(err))
            errors[#errors + 1] = message
            if notify ~= false then
                vim.notify(message, vim.log.levels.ERROR)
            end
        elseif response.result ~= nil then
            local client = vim.lsp.get_client_by_id(client_id)
            if client then
                local locations = response.result
                if not vim.islist(locations) then
                    locations = { locations }
                end
                vim.list_extend(
                    items,
                    locations_to_items(locations, client.offset_encoding)
                )
            end
        end
    end
    return items, errors
end

---@param path string
---@return string
local function canonical_path(path)
    return vim.fs.normalize(vim.uv.fs_realpath(path) or path)
end

---URI filenames (jdt://...) must not go through fs normalization: it collapses
---`jdt://` to `jdt:/`, which no longer matches decompile.lua's BufReadCmd.
---@param path string
---@return boolean
local function is_uri(path)
    return path:match("^[%a][%w+.-]*://") ~= nil
end

---Jump to a quickfix entry, restoring the source window when it is still valid.
---@param item vim.quickfix.entry
---@param win? integer
function M.jump_to_item(item, win)
    local filename = item.filename
    if not filename then
        return
    end
    win = win or vim.api.nvim_get_current_win()
    if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_set_current_win(win)
    else
        win = vim.api.nvim_get_current_win()
    end
    pcall(vim.cmd, "normal! m'")
    local current = vim.api.nvim_buf_get_name(0)
    local target
    if is_uri(filename) then
        target = filename
    else
        target = canonical_path(filename)
        current = canonical_path(current)
    end
    if current ~= target then
        local decompile
        if vim.startswith(target, "jdt://") then
            decompile = require("lsp.jdtls.decompile")
            decompile.remember_source(vim.api.nvim_get_current_buf(), target)
        end
        pcall(vim.cmd, "edit " .. vim.fn.fnameescape(target))
        if decompile then
            decompile.clear_source(target)
        end
    end
    local target_buf = vim.api.nvim_get_current_buf()
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == target_buf then
        pcall(vim.api.nvim_win_set_cursor, win, { item.lnum, math.max((item.col or 1) - 1, 0) })
    end
end

return M
