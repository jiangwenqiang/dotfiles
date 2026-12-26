-- Shared cache and in-flight request coalescing for LSP requests.
--
-- Keys include method, buffer, changedtick, a caller discriminator (cursor
-- identifier for position requests) and supporting client ids. Entries expire
-- after TTL_MS, keep at most MAX_ENTRIES, and are dropped on buffer edits,
-- saves and wipeout.
--
-- Cursor-position requests also support idle prefetch: jdtls warms references
-- after the cursor rests on an identifier. A picker that opens while that
-- prefetch is in flight joins the same request instead of sending another.

local M = {}

local lsp_utils = require("lsp.utils")

local TTL_MS = 30000
local MAX_ENTRIES = 32
-- CursorHold already waits updatetime (100ms in config/settings.lua).
local PREFETCH_DELAY_MS = 150

local cache = {}
local inflight = {}
local prefetch_states = {}
local cache_epoch = 0
local invalidation_ready = false

local function now_ms()
  return vim.uv.now()
end

---@param bufnr integer
---@param method string
---@return integer[]
local function supporting_client_ids(bufnr, method)
  local ids = {}
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    local ok, supported = pcall(client.supports_method, client, method, bufnr)
    if ok and supported then
      ids[#ids + 1] = client.id
    end
  end
  table.sort(ids)
  return ids
end

---@param char string
---@return boolean
local function is_word_byte(char)
  return char ~= "" and char:match("[%w_$]") ~= nil
end

---Return the 0-based byte column of the identifier under the cursor, if any.
---The identifier range is the cache key so moving within the same symbol hits.
---@param bufnr integer
---@param lnum integer
---@param col integer
---@return integer?
local function symbol_start(bufnr, lnum, col)
  local line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1]
  if not line then
    return
  end
  local index = col + 1
  if not is_word_byte(line:sub(index, index)) then
    return
  end
  local first = index
  while first > 1 and is_word_byte(line:sub(first - 1, first - 1)) do
    first = first - 1
  end
  local last = index
  while last < #line and is_word_byte(line:sub(last + 1, last + 1)) do
    last = last + 1
  end
  local word = line:sub(first, last)
  if not word:match("[%a_$]") then
    return
  end
  return first - 1
end

---@class LspCacheSpec
---@field method string
---@field bufnr integer
---@field key string discriminator appended to method, buffer version and clients
---@field start fun(done: fun(items: table[], errors: string[])): (fun()|nil)?

---@param spec LspCacheSpec
---@return string?, integer?
local function make_key(spec)
  local bufnr = spec.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local ids = supporting_client_ids(bufnr, spec.method)
  if #ids == 0 then
    return
  end
  local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
  local key = table.concat({
    spec.method,
    bufnr,
    changedtick,
    spec.key,
    table.concat(ids, ","),
  }, "\0")
  return key, changedtick
end

---@param key string
---@return table[]?
local function get_cached(key)
  local entry = cache[key]
  if not entry then
    return
  end
  if now_ms() - entry.ts > TTL_MS then
    cache[key] = nil
    return
  end
  return entry.items
end

local function trim_cache()
  local count = 0
  for _ in pairs(cache) do
    count = count + 1
  end
  while count > MAX_ENTRIES do
    local oldest_key, oldest_ts
    for key, entry in pairs(cache) do
      if not oldest_ts or entry.ts < oldest_ts then
        oldest_key, oldest_ts = key, entry.ts
      end
    end
    if not oldest_key then
      break
    end
    cache[oldest_key] = nil
    count = count - 1
  end
end

---@param bufnr integer
local function invalidate_buffer(bufnr)
  for key, entry in pairs(cache) do
    if entry.bufnr == bufnr then
      cache[key] = nil
    end
  end
end

local function setup_invalidation()
  if invalidation_ready then
    return
  end
  invalidation_ready = true
  local group = vim.api.nvim_create_augroup("lsp_cache", { clear = true })
  vim.api.nvim_create_autocmd("TextChanged", {
    group = group,
    callback = function(args)
      invalidate_buffer(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function()
      cache = {}
      cache_epoch = cache_epoch + 1
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      invalidate_buffer(args.buf)
    end,
  })
end

---Cancel prefetch-only requests, optionally limited to one buffer.
---A picker opening briefly leaves the source buffer, so focus changes do not
---cancel an in-flight prefetch: the picker joins it instead.
---@param bufnr? integer
local function cancel_prefetch(bufnr)
  for key, entry in pairs(inflight) do
    if entry.prefetch and #entry.callbacks == 0 and (not bufnr or entry.bufnr == bufnr) then
      inflight[key] = nil
      entry.canceled = true
      if entry.cancel then
        entry.cancel()
        entry.cancel = nil
      end
    end
  end
end

---@param spec LspCacheSpec
---@param on_result? fun(items: table[], errors: string[])
---@return function cancel
local function request(spec, on_result)
  setup_invalidation()

  local key, changedtick = make_key(spec)
  if not key then
    if on_result then
      on_result({}, {})
    end
    return function() end
  end

  local cached = get_cached(key)
  if cached then
    if on_result then
      on_result(vim.list_slice(cached), {})
    end
    return function() end
  end

  local callback = { fn = on_result }
  local entry = inflight[key]
  if not entry then
    if on_result then
      cancel_prefetch()
    end
    entry = {
      callbacks = {},
      bufnr = spec.bufnr,
      prefetch = on_result == nil,
    }
    if callback.fn then
      entry.callbacks[1] = callback
    end
    inflight[key] = entry
    local epoch = cache_epoch

    entry.cancel = spec.start(function(items, errors)
      if inflight[key] == entry then
        inflight[key] = nil
      end
      if entry.canceled then
        return
      end
      items = items or {}
      errors = errors or {}
      if
        #errors == 0
        and epoch == cache_epoch
        and vim.api.nvim_buf_is_valid(spec.bufnr)
        and vim.api.nvim_buf_get_changedtick(spec.bufnr) == changedtick
      then
        cache[key] = {
          items = items,
          ts = now_ms(),
          bufnr = spec.bufnr,
        }
        trim_cache()
      end
      local callbacks = entry.callbacks
      entry.callbacks = {}
      for _, item in ipairs(callbacks) do
        item.fn(items, errors)
      end
    end)
  elseif callback.fn then
    entry.callbacks[#entry.callbacks + 1] = callback
  end

  return function()
    for index, item in ipairs(entry.callbacks) do
      if item == callback then
        table.remove(entry.callbacks, index)
        break
      end
    end
  end
end

---Request a buffer result by caller-defined discriminator and cache it.
---@param spec LspCacheSpec
---@param on_result? fun(items: table[], errors: string[])
---@return function cancel
function M.request(spec, on_result)
  return request(spec, on_result)
end

---@class LspPositionContext
---@field bufnr integer
---@field win integer
---@field lnum integer
---@field col integer

---@param method string
---@param context LspPositionContext
---@param opts? { params?: table }
---@param require_symbol boolean
---@return LspCacheSpec?
local function position_spec(method, context, opts, require_symbol)
  if not vim.api.nvim_buf_is_valid(context.bufnr) then
    return
  end
  local pos = symbol_start(context.bufnr, context.lnum, context.col)
  if not pos and require_symbol then
    return
  end
  local extra_params = opts and opts.params
  return {
    method = method,
    bufnr = context.bufnr,
    key = context.lnum .. ":" .. (pos or context.col),
    start = function(done)
      local params = function(client)
        local request_params = vim.lsp.util.make_position_params(context.win, client.offset_encoding)
        if extra_params then
          request_params = vim.tbl_extend("force", request_params, extra_params)
        end
        return request_params
      end
      return vim.lsp.buf_request_all(context.bufnr, method, params, function(results)
        local items, errors = lsp_utils.collect_location_items(results, method, false)
        done(items, errors)
      end)
    end,
  }
end

---Request locations at the cursor, reusing cached or in-flight results.
---@param method string
---@param context LspPositionContext
---@param opts? { params?: table }
---@param on_result? fun(items: table[], errors: string[])
---@return function cancel
function M.request_position(method, context, opts, on_result)
  local spec = position_spec(method, context, opts, false)
  if not spec then
    if on_result then
      on_result({}, {})
    end
    return function() end
  end
  return request(spec, on_result)
end

---@param spec LspCacheSpec
local function prefetch(spec)
  request(spec, nil)
end

---Start idle prefetch for a position method supported by a client on the buffer.
---@param bufnr integer
---@param method string
---@param opts? { params?: table }
function M.setup_position_prefetch(bufnr, method, opts)
  setup_invalidation()

  local state = prefetch_states[bufnr]
  if state then
    if state.methods[method] then
      return
    end
  else
    state = { generation = 0, methods = {} }
    prefetch_states[bufnr] = state
    local group = vim.api.nvim_create_augroup("lsp_cache_prefetch", { clear = false })

    local function cancel_pending()
      state.generation = state.generation + 1
    end

    local function cancel_moved()
      cancel_pending()
      cancel_prefetch(bufnr)
    end

    local function schedule()
      state.generation = state.generation + 1
      local generation = state.generation
      local win = vim.api.nvim_get_current_win()
      local cursor = vim.api.nvim_win_get_cursor(win)
      local lnum, col = cursor[1], cursor[2]
      vim.defer_fn(function()
        if state.generation ~= generation then
          return
        end
        if
          not vim.api.nvim_buf_is_valid(bufnr)
          or vim.api.nvim_get_current_buf() ~= bufnr
          or not vim.api.nvim_win_is_valid(win)
          or vim.api.nvim_get_current_win() ~= win
        then
          return
        end
        if vim.api.nvim_get_mode().mode ~= "n" then
          return
        end
        if vim.bo[bufnr].buftype ~= "" or vim.api.nvim_buf_get_name(bufnr) == "" then
          return
        end
        local current = vim.api.nvim_win_get_cursor(win)
        if current[1] ~= lnum or current[2] ~= col then
          return
        end
        local context = { bufnr = bufnr, win = win, lnum = lnum, col = col }
        for registered_method, registered_opts in pairs(state.methods) do
          local spec = position_spec(registered_method, context, registered_opts, true)
          if spec then
            prefetch(spec)
          end
        end
      end, PREFETCH_DELAY_MS)
    end

    vim.api.nvim_create_autocmd("CursorHold", {
      group = group,
      buffer = bufnr,
      callback = schedule,
    })
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter" }, {
      group = group,
      buffer = bufnr,
      callback = cancel_moved,
    })
    vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
      group = group,
      buffer = bufnr,
      callback = cancel_pending,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = group,
      buffer = bufnr,
      callback = function()
        cancel_moved()
        prefetch_states[bufnr] = nil
      end,
    })
  end

  state.methods[method] = opts or {}
end

return M
