local M = {}

local TIMEOUT_MS = 3000

local timer
local pending_expected
local generation = 0
local notify_wrapped = false

---@param text string
---@return string
local function last_line(text)
  text = tostring(text):gsub("\n+$", "")
  return text:match("([^\n]*)$") or ""
end

---@param text string
---@return string
local function trim_trailing(text)
  return (text:gsub("%s+$", ""))
end

---@return string|nil
local function visible_command_line()
  if #vim.api.nvim_list_uis() == 0 or vim.o.cmdheight < 1 then
    return nil
  end
  local chars = {}
  for col = 1, vim.o.columns do
    chars[#chars + 1] = vim.fn.screenstring(vim.o.lines, col)
  end
  return trim_trailing(table.concat(chars))
end

---@param shown string
---@param expected string
---@return boolean
local function matches_visible(shown, expected)
  shown = trim_trailing(shown)
  expected = trim_trailing(expected)
  if shown == expected then
    return true
  end
  return vim.fn.strdisplaywidth(shown) >= vim.o.columns and vim.startswith(expected, shown)
end

local arm

---@param expected string
---@param timeout integer
---@param gen integer
arm = function(expected, timeout, gen)
  timer = vim.defer_fn(function()
    timer = nil
    if gen ~= generation then
      return
    end
    if vim.fn.getcmdtype() ~= "" then
      arm(expected, timeout, gen)
      return
    end
    pending_expected = nil
    local shown = visible_command_line()
    -- Compare the visible row, not :messages: :echo replaces the row without
    -- entering history.
    if shown and matches_visible(shown, expected) then
      vim.api.nvim_echo({ { "" } }, false, {})
    end
  end, timeout)
end

local function cancel_timer()
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
  timer = nil
end

---@param expected_line string
---@param opts { timeout: integer }?
local function schedule_clear(expected_line, opts)
  local expected = trim_trailing(expected_line)
  -- SafeState fires after every callback and timer, not just on user input;
  -- re-observing the same visible message must not keep pushing the timer out.
  if expected == pending_expected and timer and not timer:is_closing() then
    return
  end
  pending_expected = expected
  generation = generation + 1
  local gen = generation
  cancel_timer()
  local timeout = (opts and opts.timeout) or TIMEOUT_MS
  arm(expected, timeout, gen)
end

local function install_notify_wrapper()
  if notify_wrapped then
    return
  end
  notify_wrapped = true
  local original = vim.notify
  vim.notify = function(msg, level, opts)
    local result = original(msg, level, opts)
    local timeout = TIMEOUT_MS
    if type(opts) == "table" and type(opts.timeout) == "number" then
      timeout = opts.timeout
    end
    schedule_clear(last_line(msg), { timeout = timeout })
    return result
  end
end

---@return string|nil
local function visible_message_line()
  if vim.fn.getcmdtype() ~= "" then
    return nil
  end
  local shown = visible_command_line()
  if not shown or shown == "" then
    return nil
  end
  -- showmode indicators ("-- INSERT --", "-- VISUAL --", ...) live on the
  -- same row but are redrawn on demand, so they must not be cleared.
  if shown:match("^%-%- .* %%-$") then
    return nil
  end
  return shown
end

local function install_safe_state()
  local group = vim.api.nvim_create_augroup("messages_auto_clear", { clear = true })
  vim.api.nvim_create_autocmd("SafeState", {
    group = group,
    callback = function()
      if #vim.api.nvim_list_uis() == 0 then
        return
      end
      local err = vim.v.errmsg
      if err ~= nil and err ~= "" then
        -- Reset at capture so future identical errors are detected and stale
        -- values do not reschedule on every SafeState.
        vim.v.errmsg = ""
      end
      -- Many native messages (e.g. "Already at oldest change") go through
      -- :echo rather than emsg, so they never reach v:errmsg. The visible
      -- message row is the only place they can be caught.
      local shown = visible_message_line()
      if shown then
        schedule_clear(shown)
      elseif err ~= nil and err ~= "" then
        schedule_clear(last_line(err))
      end
    end,
  })
end

function M.setup()
  install_notify_wrapper()
  install_safe_state()
end

return M
