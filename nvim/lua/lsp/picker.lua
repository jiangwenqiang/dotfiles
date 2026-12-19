-- Shared async plumbing for LSP Telescope pickers.
-- The picker opens immediately. One-shot requests cache results and later
-- prompt edits filter that cache; reload_on_prompt requests debounce and
-- cancel stale queries while keeping the picker open.

local M = {}

local pickers = require("telescope.pickers")
local conf = require("telescope.config").values
local make_entry = require("telescope.make_entry")
local actions = require("telescope.actions")

---@class LspAsyncPickerSpec
---@field prompt_title string
---@field load fun(done: fun(items: table[]), prompt: string): (fun()|nil)?
---@field entry_maker? fun(item: table): table?
---@field previewer? table
---@field sorter? table
---@field empty_message? string
---@field loading_message? string
---@field reload_on_prompt? boolean
---@field debounce_ms? integer
---@field should_request? fun(prompt: string): boolean
---@field close_on_empty? boolean
---@field attach_mappings? function
---@field push_cursor_on_edit? boolean
---@field push_tagstack_on_edit? boolean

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
  local loading_title = title .. " (" .. (spec.loading_message or "Loading...") .. ")"

  local function set_loading(loading)
    local border = picker
      and picker.layout
      and picker.layout.prompt
      and picker.layout.prompt.border
    if border and border.change_title then
      border:change_title(loading and loading_title or title)
    end
  end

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

  local function finish(built, process_result, process_complete)
    if #built == 0 then
      if spec.empty_message then
        vim.notify(spec.empty_message, vim.log.levels.INFO)
      end
      if spec.close_on_empty ~= false then
        local prompt_bufnr = picker and picker.prompt_bufnr
        if prompt_bufnr and vim.api.nvim_buf_is_valid(prompt_bufnr) then
          actions.close(prompt_bufnr)
        end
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
      set_loading(false)
      process_complete()
      return
    end

    set_loading(true)
    local function start()
      if closed or this_generation ~= generation then
        return
      end
      local cancel = spec.load(function(items)
        if closed or this_generation ~= generation then
          return
        end
        local built = convert(items)
        vim.schedule(function()
          if closed or this_generation ~= generation then
            return
          end
          set_loading(false)
          finish(built, process_result, process_complete)
        end)
      end, prompt)
      cancel_load = cancel or function() end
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
      set_loading(true)

      local cancel = spec.load(function(items)
        if closed then
          return
        end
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
          set_loading(false)
          finish(built, pending.process_result, pending.process_complete)
        end)
      end, prompt)
      cancel_load = cancel or function() end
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

return M
