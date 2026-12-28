-- Telescope find-files integration for Java reference resolution.
-- Reference prompts are resolved live while typing and shown as selectable
-- candidate entries; <CR> jumps directly to the selected candidate (or
-- resolves once for forms that have not resolved yet). Non-reference prompts
-- delegate to Telescope's normal file finder and selection.

local reference = require("core.java.reference")
local resolver = require("core.java.resolver")
local java_actions = require("core.java.actions")

local M = {}

local DEBOUNCE_MS = 100

local function stop_timer(timer)
  if not timer then
    return
  end
  local kind = type(timer)
  if kind == "userdata" or kind == "table" then
    pcall(function()
      timer:stop()
    end)
    pcall(function()
      timer:close()
    end)
  else
    pcall(vim.fn.timer_stop, timer)
  end
end

---Pure prompt-submit decision helper.
---Returns one of:
---  { action = "resolve", input = normalized_input }
---  { action = "select_default" }
function M.on_prompt_submit(input)
  local raw = type(input) == "string" and input or ""
  local trimmed = reference.trim(raw)
  if trimmed ~= "" and reference.is_reference(trimmed) then
    return { action = "resolve", input = trimmed }
  end
  return { action = "select_default" }
end

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO)
end

local function get_prompt_text(prompt_bufnr)
  local ok, state = pcall(require, "telescope.actions.state")
  if ok and state and state.get_current_picker then
    local okp, picker = pcall(state.get_current_picker, prompt_bufnr)
    if okp and type(picker) == "table" and type(picker._get_prompt) == "function" then
      local okg, prompt = pcall(picker._get_prompt, picker)
      if okg and type(prompt) == "string" then
        return prompt
      end
    end
  end
  if ok and state and state.get_current_line then
    local ok2, line = pcall(state.get_current_line)
    if ok2 and type(line) == "string" then
      return line
    end
  end
  local ok3, lines = pcall(vim.api.nvim_buf_get_lines, prompt_bufnr, 0, 1, false)
  if ok3 and lines then
    return lines[1] or ""
  end
  return ""
end

local function notify_result(res, input)
  if res == nil then
    notify("Java reference resolution failed", vim.log.levels.ERROR)
    return
  end
  if res.ok and res.candidates and #res.candidates > 0 then
    return
  end
  local kind = res.kind
  if kind == "not_found" or (res.ok and res.candidates and #res.candidates == 0) then
    notify("No Java reference found: " .. input, vim.log.levels.WARN)
  elseif kind == "parse_error" then
    notify(res.err or "Candidate files could not be parsed", vim.log.levels.ERROR)
  elseif kind == "invalid" then
    notify(res.err or ("Not a Java reference: " .. input), vim.log.levels.WARN)
  else
    notify(res.err or "Java reference resolution failed", vim.log.levels.ERROR)
  end
end

---Build a Telescope entry for a resolved Java candidate.
---`ordinal` is the exact prompt text so Telescope's normal fuzzy sorter keeps
---the entry; `display` is the human-readable path:line:col [kind].
function M.candidate_entry(candidate, ordinal, ref_input, index)
  if type(candidate) ~= "table" or type(candidate.filename) ~= "string" then
    return nil
  end
  -- Telescope previewers treat entry.col as a 1-based byte column.
  local col = (candidate.col_byte or 0) + 1
  return {
    value = candidate,
    display = candidate.display or candidate.filename,
    ordinal = ordinal or ref_input or candidate.display or candidate.filename,
    filename = candidate.filename,
    path = candidate.filename,
    lnum = candidate.lnum,
    col = col,
    colend = col + 1,
    index = index or 1,
    valid = true,
    _java_ref = ref_input,
  }
end

local JavaReferenceFinder = {}
JavaReferenceFinder.__index = JavaReferenceFinder

---Cancel any timer/resolution owned by this finder.
---Increments request_seq so late callbacks are ignored.
function JavaReferenceFinder:_cancel_request(cancel_resolver)
  self.request_seq = self.request_seq + 1
  if self.timer then
    stop_timer(self.timer)
    self.timer = nil
  end
  if cancel_resolver and self.pending then
    self.pending = false
    self.token = nil
    resolver.cancel()
  end
  return self.request_seq
end

function JavaReferenceFinder:_start_reference(raw_prompt, ref_input, process_result, process_complete, seq)
  if self.closed or seq ~= self.request_seq then
    return
  end
  local token = resolver.new_generation()
  self.token = token
  self.pending = true
  resolver.resolve_async(ref_input, function(res)
    if self.closed or seq ~= self.request_seq or self.token ~= token then
      return
    end
    self.pending = false
    self.token = nil
    if self.get_prompt then
      local ok, current = pcall(self.get_prompt)
      if ok and type(current) == "string" and reference.trim(current) ~= ref_input then
        return
      end
    end
    if res and res.ok and type(res.candidates) == "table" then
      for i, candidate in ipairs(res.candidates) do
        local entry = M.candidate_entry(candidate, raw_prompt, ref_input, i)
        if entry and process_result(entry) then
          break
        end
      end
    end
    process_complete()
  end, { token = token })
end

function JavaReferenceFinder:_find(prompt, process_result, process_complete)
  if self.closed then
    return
  end
  local raw = type(prompt) == "string" and prompt or ""
  local trimmed = reference.trim(raw)
  local seq = self:_cancel_request(true)

  if trimmed ~= "" and reference.is_reference(trimmed) then
    local function start()
      self.timer = nil
      if self.closed or seq ~= self.request_seq then
        return
      end
      self:_start_reference(raw, trimmed, process_result, process_complete, seq)
    end
    if self.debounce > 0 then
      self.timer = self.defer(start, self.debounce)
    else
      start()
    end
    return
  end

  if self.inner then
    return self.inner(prompt, process_result, process_complete)
  end
  process_complete()
end

function JavaReferenceFinder:close()
  self:_cancel_request(true)
  self.closed = true
  if self.inner and self.inner.close then
    self.inner:close()
  end
end

local function java_finder_callable(self, prompt, process_result, process_complete)
  return self:_find(prompt, process_result, process_complete)
end

---Wrap a Telescope finder so Java references resolve live to candidate rows,
---while non-reference prompts are delegated unchanged to `inner`.
function M.wrap_finder(inner, opts)
  opts = opts or {}
  local debounce = opts.debounce
  if debounce == nil then
    debounce = DEBOUNCE_MS
  end
  return setmetatable({
    _java_reference_finder = true,
    inner = inner,
    debounce = debounce,
    defer = opts.defer or vim.defer_fn,
    get_prompt = opts.get_prompt,
    closed = false,
    request_seq = 0,
    timer = nil,
    pending = false,
    token = nil,
  }, {
    __index = JavaReferenceFinder,
    __call = java_finder_callable,
  })
end

local function get_selected_candidate(input)
  local ok, state = pcall(require, "telescope.actions.state")
  if not ok or not state or not state.get_selected_entry then
    return nil
  end
  local ok2, entry = pcall(state.get_selected_entry)
  if not ok2 or type(entry) ~= "table" or type(entry.value) ~= "table" then
    return nil
  end
  if entry._java_ref ~= input then
    return nil
  end
  local candidate = entry.value
  if type(candidate.filename) ~= "string" then
    return nil
  end
  return candidate
end

local function wrap_current_picker(prompt_bufnr)
  local ok, state = pcall(require, "telescope.actions.state")
  if not ok or not state or not state.get_current_picker then
    return
  end
  local ok2, picker = pcall(state.get_current_picker, prompt_bufnr)
  if not ok2 or type(picker) ~= "table" then
    return
  end
  local finder = picker.finder
  if finder == nil or (type(finder) == "table" and finder._java_reference_finder) then
    return
  end
  local get_prompt
  if type(picker._get_prompt) == "function" then
    get_prompt = function()
      local ok3, value = pcall(picker._get_prompt, picker)
      if ok3 then
        return value
      end
    end
  end
  picker.finder = M.wrap_finder(finder, { get_prompt = get_prompt })
end

local function cancel_live_finder(prompt_bufnr)
  local ok, state = pcall(require, "telescope.actions.state")
  if not ok or not state or not state.get_current_picker then
    return
  end
  local ok2, picker = pcall(state.get_current_picker, prompt_bufnr)
  if not ok2 or type(picker) ~= "table" then
    return
  end
  local finder = picker.finder
  if type(finder) == "table" and finder._java_reference_finder then
    finder:_cancel_request(true)
  end
end

---Telescope attach_mappings callback for builtin find_files / git_files.
function M.attach_mappings()
  local active_resolve = nil
  local seq = 0

  return function(prompt_bufnr, map)
    local actions = require("telescope.actions")

    wrap_current_picker(prompt_bufnr)

    local function finish_with_result(res, input, request_seq)
      if request_seq ~= seq then
        return
      end
      active_resolve = nil
      -- If the prompt was edited while resolving, discard the stale result.
      local current = reference.trim(get_prompt_text(prompt_bufnr))
      if current ~= reference.trim(input) then
        return
      end
      if res and res.ok and res.candidates and #res.candidates == 1 then
        actions.close(prompt_bufnr)
        local ok, err = java_actions.jump(res.candidates[1])
        if not ok and err then
          notify("Java reference: " .. err, vim.log.levels.ERROR)
        end
      elseif res and res.ok and res.candidates and #res.candidates > 1 then
        actions.close(prompt_bufnr)
        if not java_actions.pick then
          notify("Java reference picker unavailable", vim.log.levels.ERROR)
        else
          java_actions.pick(res.candidates)
        end
      else
        actions.close(prompt_bufnr)
        notify_result(res, input)
      end
    end

    local function start_resolve(prompt)
      local decision = M.on_prompt_submit(prompt)
      if decision.action ~= "resolve" then
        return
      end
      -- Live filtering or cancellation can advance the resolver generation and
      -- drop this callback; a stale token must not keep the guard latched.
      if
        active_resolve
        and active_resolve.input == decision.input
        and resolver.is_current(active_resolve.token)
      then
        return
      end
      cancel_live_finder(prompt_bufnr)
      seq = seq + 1
      local request_seq = seq
      local token = resolver.new_generation()
      active_resolve = { input = decision.input, token = token, seq = request_seq }
      resolver.resolve_async(decision.input, function(res)
        finish_with_result(res, decision.input, request_seq)
      end, { token = token })
    end

    local function on_enter()
      local prompt = get_prompt_text(prompt_bufnr)
      local decision = M.on_prompt_submit(prompt)
      if decision.action == "resolve" then
        local selected = get_selected_candidate(decision.input)
        if selected then
          actions.close(prompt_bufnr)
          local ok, err = java_actions.jump(selected)
          if not ok and err then
            notify("Java reference: " .. err, vim.log.levels.ERROR)
          end
          return
        end
        start_resolve(prompt)
      else
        actions.select_default(prompt_bufnr)
      end
    end

    map({ "i", "n" }, "<CR>", on_enter)
    return true
  end
end

---Cancel stale resolutions and allow tests to reset module state if needed.
function M.cancel()
  return resolver.cancel()
end

return M
