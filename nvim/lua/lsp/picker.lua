-- Shared async plumbing for LSP Telescope pickers.
-- Interactive pickers open immediately; one-shot pickers pre-request results
-- and present them through M.present_preloaded (jump on one, notify on none,
-- open Telescope preloaded on multiple). Search progress is reported through
-- lsp.search, never by changing the Telescope prompt title. One-shot requests
-- cache results and later prompt edits filter that cache; reload_on_prompt
-- requests debounce and cancel stale queries while keeping the picker open.

local M = {}

local pickers = require("telescope.pickers")
local conf = require("telescope.config").values
local make_entry = require("telescope.make_entry")
local actions = require("telescope.actions")
local lsp_utils = require("lsp.utils")
local search = require("lsp.search")

---@class LspAsyncPickerSpec
---@field prompt_title string
---@field search_label? string|fun(prompt: string): string
---@field load fun(done: fun(items: table[]), prompt: string): (fun()|nil)?
---@field entry_maker? fun(item: table): table?
---@field previewer? table
---@field sorter? table
---@field empty_message? string
---@field reload_on_prompt? boolean
---@field debounce_ms? integer
---@field should_request? fun(prompt: string): boolean
---@field close_on_empty? boolean
---@field attach_mappings? function
---@field push_cursor_on_edit? boolean
---@field push_tagstack_on_edit? boolean

---@param spec LspAsyncPickerSpec
---@param prompt string?
---@return string
local function resolve_search_label(spec, prompt)
  local label = spec.search_label
  if type(label) == "function" then
    return label(prompt or "")
  end
  if type(label) == "string" and label ~= "" then
    return label
  end
  return "results"
end

---@param opts table?
---@param spec LspAsyncPickerSpec
function M.open(opts, spec)
  opts = opts or {}
  local entry_maker = spec.entry_maker or make_entry.gen_from_quickfix(opts)

  local entries
  local latest
  local closed = false
  local load_started = false
  local cancel_load = function() end
  local generation = 0
  local picker
  local title = spec.prompt_title

  local function convert(items)
    local built = {}
    for _, item in ipairs(items) do
      local entry = entry_maker(item)
      if entry then
        built[#built + 1] = entry
      end
    end
    return built
  end

  local function emit(entry_list, process_result, process_complete)
    for index, entry in ipairs(entry_list) do
      entry.index = index
      if process_result(entry) then
        break
      end
    end
    process_complete()
  end

  local function close_picker()
    local prompt_bufnr = picker and picker.prompt_bufnr
    if prompt_bufnr and vim.api.nvim_buf_is_valid(prompt_bufnr) then
      actions.close(prompt_bufnr)
    end
  end

  local function finish(items, built, process_result, process_complete)
    if #built == 0 then
      if spec.empty_message then
        vim.notify(spec.empty_message, vim.log.levels.INFO)
      end
      if spec.close_on_empty ~= false then
        close_picker()
        return
      end
    end
    emit(built, process_result, process_complete)
  end

  local function load_dynamic(prompt, process_result, process_complete)
    generation = generation + 1
    local this_generation = generation
    cancel_load()
    cancel_load = function() end

    if spec.should_request and not spec.should_request(prompt) then
      process_complete()
      return
    end

    local function start()
      if closed or this_generation ~= generation then
        return
      end
      local token = search.begin(resolve_search_label(spec, prompt))
      local token_finished = false
      local function finish_token()
        if not token_finished then
          token_finished = true
          search.finish(token)
        end
      end
      cancel_load = finish_token

      local cancel = spec.load(function(items)
        if closed or this_generation ~= generation then
          finish_token()
          return
        end
        finish_token()
        local built = convert(items)
        vim.schedule(function()
          if closed or this_generation ~= generation then
            return
          end
          finish(items, built, process_result, process_complete)
        end)
      end, prompt)
      cancel_load = function()
        finish_token()
        if cancel then
          cancel()
        end
      end
    end

    if (spec.debounce_ms or 0) > 0 then
      vim.defer_fn(start, spec.debounce_ms)
    else
      vim.schedule(start)
    end
  end

  local finder = setmetatable({
    close = function()
      if closed then
        return
      end
      closed = true
      generation = generation + 1
      latest = nil
      cancel_load()
      cancel_load = function() end
    end,
  }, {
    __call = function(_, prompt, process_result, process_complete)
      if spec.reload_on_prompt then
        load_dynamic(prompt, process_result, process_complete)
        return
      end

      if entries then
        latest = nil
        emit(entries, process_result, process_complete)
        return
      end

      latest = {
        process_result = process_result,
        process_complete = process_complete,
      }
      if load_started then
        return
      end
      load_started = true
      local token = search.begin(resolve_search_label(spec, prompt))
      local token_finished = false
      local function finish_token()
        if not token_finished then
          token_finished = true
          search.finish(token)
        end
      end
      cancel_load = finish_token

      local cancel = spec.load(function(items)
        if closed then
          finish_token()
          return
        end
        finish_token()
        local built = convert(items)
        entries = built
        vim.schedule(function()
          if closed then
            return
          end
          local pending = latest
          latest = nil
          if not pending then
            return
          end
          finish(items, built, pending.process_result, pending.process_complete)
        end)
      end, prompt)
      cancel_load = function()
        finish_token()
        if cancel then
          cancel()
        end
      end
    end,
  })

  picker = pickers.new(opts, {
    prompt_title = spec.prompt_title,
    finder = finder,
    previewer = spec.previewer or conf.qflist_previewer(opts),
    sorter = spec.sorter or conf.generic_sorter(opts),
    attach_mappings = spec.attach_mappings,
    push_cursor_on_edit = spec.push_cursor_on_edit,
    push_tagstack_on_edit = spec.push_tagstack_on_edit,
  })
  picker:find()
  return picker
end

---@class LspPreloadedPickerSpec
---@field prompt_title string
---@field search_label string
---@field empty_message string
---@field win? integer
---@field filter? fun(items: table[]): table[]
---@field entry_maker? fun(item: table): table?
---@field sorter? table
---@field push_cursor_on_edit? boolean
---@field push_tagstack_on_edit? boolean

--- Present pre-fetched items: notify errors, optionally filter, jump on a
--- single result, notify on none, or open a preloaded Telescope picker.
---@param items table[]?
---@param errors string[]?
---@param opts table?
---@param spec LspPreloadedPickerSpec
function M.present_preloaded(items, errors, opts, spec)
  for _, message in ipairs(errors or {}) do
    vim.notify(message, vim.log.levels.ERROR)
  end
  items = items or {}
  if spec.filter then
    items = spec.filter(items)
  end
  if #items == 1 then
    lsp_utils.jump_to_item(items[1], spec.win)
  elseif #items == 0 then
    vim.notify(spec.empty_message, vim.log.levels.INFO)
  else
    M.open(opts, {
      prompt_title = spec.prompt_title,
      search_label = spec.search_label,
      entry_maker = spec.entry_maker,
      sorter = spec.sorter,
      empty_message = spec.empty_message,
      push_cursor_on_edit = spec.push_cursor_on_edit,
      push_tagstack_on_edit = spec.push_tagstack_on_edit,
      load = function(done)
        done(items)
        return function() end
      end,
    })
  end
end

return M
