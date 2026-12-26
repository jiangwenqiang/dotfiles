-- JDTLS copy adapter: asks jdtls for the element under the cursor and puts
-- its formatted Java reference on the clipboard. Pure formatting lives in
-- core.java.format. Exact-FQN source proof (A) runs first; unproven results
-- may use a bounded textDocument/definition oracle (B) against parsed target
-- declarations.

local format = require("core.java.format")
local parser = require("core.java.parser")
local coordinates = require("core.java.coordinates")
local sources = require("core.java.sources")

local M = {}

M.DEFINITION_TIMEOUT_MS = 1000
M.MAX_TARGETS = 8
M.MAX_TARGET_BYTES = 256 * 1024

local copy_seq = 0

local function default_make_timer(fn, ms)
    local timer = vim.uv.new_timer()
    if not timer then
        return nil
    end
    timer:start(ms, 0, function()
        vim.schedule(fn)
    end)
    return timer
end

local function default_clear_timer(timer)
    if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
    end
end

local function canonicalize(path, override)
    if override then
        return override(path)
    end
    local ok, real = pcall(vim.uv.fs_realpath, path)
    if ok and type(real) == "string" then
        path = real
    end
    local ok_norm, normalized = pcall(vim.fs.normalize, path)
    if ok_norm and type(normalized) == "string" then
        return normalized
    end
    return path
end

local function lines_byte_size(lines)
    local total = math.max(0, #lines - 1)
    for _, line in ipairs(lines) do
        total = total + #line
    end
    return total
end

local function default_loaded_buffer_source(canonical, preferred_bufnr, max_bytes)
    local ok_list, bufs = pcall(vim.api.nvim_list_bufs)
    if not ok_list or type(bufs) ~= "table" then
        return nil, "not_found"
    end
    local ordered = {}
    local seen = {}
    if type(preferred_bufnr) == "number" and preferred_bufnr > 0 then
        ordered[#ordered + 1] = preferred_bufnr
        seen[preferred_bufnr] = true
    end
    local sorted = {}
    for _, b in ipairs(bufs) do
        if not seen[b] then
            sorted[#sorted + 1] = b
        end
    end
    table.sort(sorted)
    for _, b in ipairs(sorted) do
        ordered[#ordered + 1] = b
    end
    for _, b in ipairs(ordered) do
        local ok_valid, valid = pcall(vim.api.nvim_buf_is_valid, b)
        local ok_loaded, loaded = pcall(vim.api.nvim_buf_is_loaded, b)
        if ok_valid and valid and ok_loaded and loaded then
            local ok_name, name = pcall(vim.api.nvim_buf_get_name, b)
            if ok_name and type(name) == "string" and name ~= ""
                and canonicalize(name) == canonical then
                local ok_lines, lines = pcall(vim.api.nvim_buf_get_lines, b, 0, -1, false)
                if not ok_lines or type(lines) ~= "table" then
                    return nil, "read_error"
                end
                if lines_byte_size(lines) > max_bytes then
                    return nil, "too_large"
                end
                local src = table.concat(lines, "\n")
                return {
                    parse = parser.parse(src),
                    lines = lines,
                    filename = canonical,
                }, "ok"
            end
        end
    end
    return nil, "not_found"
end

local function read_target_source(canonical, snapshot, opts)
    local get_buffer_source = opts.get_buffer_source or default_loaded_buffer_source
    local ok_buf, entry, status = pcall(
        get_buffer_source,
        canonical,
        snapshot.bufnr,
        M.MAX_TARGET_BYTES
    )
    if not ok_buf then
        return nil, "read_error"
    end
    if entry then
        return entry
    end
    if status and status ~= "not_found" then
        return nil, status
    end
    local get_source = opts.get_source_info or sources.get_source_info
    local ok_src, disk_entry, err = pcall(get_source, canonical, { max_bytes = M.MAX_TARGET_BYTES })
    if not ok_src or not disk_entry then
        return nil, err or "read_error"
    end
    return disk_entry
end

local function valid_lsp_pos(pos)
    return type(pos) == "table"
        and type(pos.line) == "number" and pos.line >= 0 and pos.line == math.floor(pos.line)
        and type(pos.character) == "number" and pos.character >= 0 and pos.character == math.floor(pos.character)
end

local function valid_lsp_range(range)
    if type(range) ~= "table" or not valid_lsp_pos(range.start) or not valid_lsp_pos(range["end"]) then
        return false
    end
    local s, e = range.start, range["end"]
    return s.line < e.line or (s.line == e.line and s.character < e.character)
end

local function decode_file_uri(uri)
    if type(uri) ~= "string" or uri:sub(1, 7) ~= "file://" then
        return nil
    end
    local ok, path = pcall(vim.uri_to_fname, uri)
    if not ok or type(path) ~= "string" or path == "" then
        return nil
    end
    return path
end

local function normalize_definition_response(response)
    if type(response) ~= "table" then
        return nil
    end
    local items
    if response.targetUri ~= nil or response.uri ~= nil then
        items = { response }
    else
        items = response
    end
    if #items == 0 or #items > M.MAX_TARGETS then
        return nil
    end
    local out = {}
    for _, item in ipairs(items) do
        if type(item) ~= "table" then
            return nil
        end
        local uri, range
        if item.targetUri ~= nil then
            uri = item.targetUri
            range = item.targetSelectionRange or item.targetRange
        else
            uri = item.uri
            range = item.range
        end
        if not valid_lsp_range(range) then
            return nil
        end
        local path = decode_file_uri(uri)
        if not path then
            return nil
        end
        out[#out + 1] = {
            path = path,
            start_line = range.start.line,
            start_char = range.start.character,
            end_line = range["end"].line,
            end_char = range["end"].character,
        }
    end
    return out
end

local function format_from_response(result, response, snapshot, opts)
    local locations = normalize_definition_response(response)
    if not locations then
        return nil
    end
    local source_cache = {}
    local targets = {}
    for _, loc in ipairs(locations) do
        local canonical = canonicalize(loc.path, opts.canonical_path)
        if type(canonical) ~= "string" or canonical == "" then
            return nil
        end
        local cached = source_cache[canonical]
        if not cached then
            local entry, err = read_target_source(canonical, snapshot, opts)
            cached = { entry = entry, err = err }
            source_cache[canonical] = cached
        end
        local entry = cached.entry
        if not entry or type(entry.lines) ~= "table" or not entry.parse then
            return nil
        end
        local start_line = entry.lines[loc.start_line + 1]
        local end_line = entry.lines[loc.end_line + 1]
        if type(start_line) ~= "string" or type(end_line) ~= "string" then
            return nil
        end
        local start_col = coordinates.lsp_pos_to_byte_col(start_line, loc.start_char, snapshot.encoding)
        local end_col = coordinates.lsp_pos_to_byte_col(end_line, loc.end_char, snapshot.encoding)
        if not start_col or not end_col then
            return nil
        end
        targets[#targets + 1] = {
            parse_result = entry.parse,
            source_lines = entry.lines,
            range_start = { row = loc.start_line, col = start_col },
            range_end = { row = loc.end_line, col = end_col },
        }
    end
    return format.format_from_definition(result, targets)
end

--- Register the copy mapping on every Java buffer.
--- Done from a FileType autocmd rather than jdtls `on_attach` so that pressing
--- the key while the server is still starting reports "not attached" instead
--- of the mapping not existing yet.
function M.setup()
    local group = vim.api.nvim_create_augroup("jdtls_copy", { clear = true })
    vim.api.nvim_create_autocmd("FileType", {
        group = group,
        pattern = "java",
        callback = function(args)
            vim.keymap.set("n", "<leader>ly", M.fqn, {
                buffer = args.buf,
                desc = "Copy Java Reference",
            })
        end,
    })
end

---Copy the element under the cursor. All I/O is injectable for tests.
function M.copy(opts)
    opts = opts or {}
    copy_seq = copy_seq + 1
    local token = copy_seq
    local notify = opts.notify or vim.notify
    local setreg = opts.setreg or vim.fn.setreg
    local client
    if opts.client ~= nil then
        client = opts.client
    else
        client = vim.lsp.get_clients({ bufnr = 0, name = "jdtls" })[1]
    end
    if not client then
        notify("[jdtls] Not attached to this buffer", vim.log.levels.WARN)
        return
    end

    local source = opts.source
    if not source then
        local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
        source = table.concat(lines, "\n")
    end
    local cursor = opts.cursor
    if not cursor then
        local pos = vim.api.nvim_win_get_cursor(0)
        cursor = { lnum = pos[1], col = pos[2] }
    end
    local bufnr = opts.bufnr
    if bufnr == nil then
        bufnr = vim.api.nvim_get_current_buf()
    end
    local encoding = client.offset_encoding or "utf-16"
    local ctx = format.compute_context(source, cursor)

    local source_lines = coordinates.split_lines(source)
    local cursor_line = source_lines[cursor.lnum or 1] or ""
    local cursor_char = coordinates.byte_col_to_lsp_col(cursor_line, cursor.col or 0, encoding)
    local position_params = opts.position_params
    if not position_params then
        local uri = opts.uri
        if not uri then
            local ok_uri, derived = pcall(vim.uri_from_bufnr, bufnr)
            if ok_uri then
                uri = derived
            end
        end
        if uri and cursor_char then
            position_params = {
                textDocument = { uri = uri },
                position = { line = (cursor.lnum or 1) - 1, character = cursor_char },
            }
        end
    end
    local params = opts.params
    if not params then
        if position_params then
            local ok_json, encoded = pcall(vim.json.encode, position_params)
            params = ok_json and encoded or "{}"
        else
            params = "{}"
        end
    end
    local snapshot = {
        bufnr = bufnr,
        uri = opts.uri,
        cursor = cursor,
        encoding = encoding,
        source = source,
        position_params = position_params,
    }

    local settled = false
    local timer = nil
    local function stop_timer()
        local current = timer
        timer = nil
        if current then
            if opts.clear_timer then
                pcall(opts.clear_timer, current)
            else
                pcall(default_clear_timer, current)
            end
        end
    end
    local function finish_once(value)
        if settled then
            return
        end
        settled = true
        stop_timer()
        if token ~= copy_seq then
            return
        end
        setreg("+", value)
        notify("Copied: " .. value, vim.log.levels.INFO)
    end

    local function start_definition(result)
        local definition_request = opts.definition_request
        if not definition_request and type(client.request) == "function" then
            definition_request = function(c, request_params, cb)
                return client:request("textDocument/definition", request_params, cb, snapshot.bufnr)
            end
        end
        if not definition_request or not position_params then
            finish_once(result)
            return
        end
        local schedule = opts.schedule or vim.schedule
        local make_timer = opts.make_timer or default_make_timer
        local function handle_definition(err, response)
            stop_timer()
            if token ~= copy_seq or settled then
                return
            end
            if err or response == nil then
                finish_once(result)
                return
            end
            local function scheduled()
                if token ~= copy_seq or settled then
                    return
                end
                local ok, formatted = pcall(format_from_response, result, response, snapshot, opts)
                if not ok then
                    formatted = nil
                end
                finish_once(formatted or result)
            end
            local ok_schedule = pcall(schedule, scheduled)
            if not ok_schedule then
                finish_once(result)
            end
        end
        local ok_timer, created = pcall(make_timer, function()
            if token ~= copy_seq then
                stop_timer()
                return
            end
            finish_once(result)
        end, M.DEFINITION_TIMEOUT_MS)
        if not ok_timer or not created then
            finish_once(result)
            return
        end
        timer = created
        if settled then
            stop_timer()
            return
        end
        local ok_request = pcall(definition_request, client, position_params, handle_definition)
        if not ok_request then
            finish_once(result)
        end
    end

    local function handle(err, result)
        if token ~= copy_seq then
            return
        end
        if settled then
            return
        end
        if result then
            local resolution = format.resolve_reference(
                result,
                ctx.type_fqn,
                ctx.type_ast,
                { in_local_or_anon = ctx.in_local_or_anon },
                { parse_result = ctx.parse_result }
            )
            snapshot.result = result
            if resolution.resolved or resolution.semantic_declined then
                finish_once(resolution.formatted)
                return
            end
            if type(result) ~= "string" or result:find(".", 1, true) == nil then
                finish_once(resolution.formatted)
                return
            end
            start_definition(resolution.formatted)
        elseif err then
            settled = true
            notify("[jdtls] Copy fully qualified name failed: " .. vim.inspect(err), vim.log.levels.ERROR)
        else
            settled = true
            notify("[jdtls] No Java element under cursor", vim.log.levels.WARN)
        end
    end
    if opts.request then
        opts.request(client, params, handle)
    else
        client:request("workspace/executeCommand", {
            command = "java.getFullyQualifiedName",
            arguments = { params },
        }, handle, 0)
    end
end

--- Copy the reference of the element under the cursor.
function M.fqn()
    M.copy()
end

return M
