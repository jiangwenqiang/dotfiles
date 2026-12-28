-- Override vim.ui.select with a compact floating list under the cursor.
-- The float is not focused: focus and the cursor stay in the original window
-- while a blocking getcharstr() loop reads the selection keys.
local M = {}

local function open(items, opts, on_choice)
  local format_item = opts.format_item or tostring
  local labels = {}
  for idx, item in ipairs(items) do
    labels[idx] = format_item(item)
  end

  local max_width = math.max(20, vim.o.columns - 4)
  local width = 0
  for _, label in ipairs(labels) do
    width = math.max(width, vim.fn.strdisplaywidth(label))
  end
  width = math.min(width + 2, max_width)
  local height = math.min(#labels, math.max(1, math.min(12, vim.o.lines - 6)))
  local title = (opts.prompt or "Select"):gsub("\n", " "):gsub(":$", "")

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, labels)
  vim.bo[buf].modifiable = false

  local win = vim.api.nvim_open_win(buf, false, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = height,
    style = "minimal",
    border = "single",
    title = " " .. title .. " ",
    title_pos = "center",
    focusable = false,
  })
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = "Normal:NormalFloat,FloatBorder:FloatBorder,FloatTitle:Title"

  local ns = vim.api.nvim_create_namespace("ui-select")
  local selected = 1
  local top = 1
  local max_top = math.max(1, #labels - height + 1)
  local function highlight()
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, ns, selected - 1, 0, {
      line_hl_group = "PmenuSel",
      priority = 100,
    })
    if selected < top then
      top = selected
    elseif selected >= top + height then
      top = selected - height + 1
    end
    vim.api.nvim_win_call(win, function()
      vim.fn.winrestview { topline = top }
    end)
    vim.cmd "redraw"
  end
  highlight()

  local choice
  while vim.api.nvim_win_is_valid(win) do
    local ok, char = pcall(vim.fn.getcharstr)
    if not ok or char == "" then
      break
    end
    local key = vim.fn.keytrans(char):lower()
    if key == "<cr>" or key == "<nl>" then
      choice = selected
      break
    elseif key == "<esc>" or key == "<c-c>" or key == "q" then
      break
    elseif key == "j" or key == "<down>" or key == "<c-n>" then
      selected = math.min(#labels, selected + 1)
      highlight()
    elseif key == "k" or key == "<up>" or key == "<c-p>" then
      selected = math.max(1, selected - 1)
      highlight()
    elseif key == "<pagedown>" or key == "<c-f>" then
      selected = math.min(#labels, selected + height)
      top = math.min(max_top, top + height)
      highlight()
    elseif key == "<pageup>" or key == "<c-b>" then
      selected = math.max(1, selected - height)
      top = math.max(1, top - height)
      highlight()
    elseif key == "<c-d>" then
      local step = math.max(1, math.floor(height / 2))
      selected = math.min(#labels, selected + step)
      top = math.min(max_top, top + step)
      highlight()
    elseif key == "<c-u>" then
      local step = math.max(1, math.floor(height / 2))
      selected = math.max(1, selected - step)
      top = math.max(1, top - step)
      highlight()
    elseif key:match("^[1-9]$") then
      local idx = tonumber(key)
      if idx <= #items then
        choice = idx
        break
      end
    end
  end

  if vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
  vim.schedule(function()
    on_choice(choice and items[choice] or nil, choice)
  end)
end

function M.config()
  vim.ui.select = function(items, opts, on_choice)
    opts = opts or {}
    on_choice = on_choice or function() end

    if type(items) ~= "table" or #items == 0 then
      on_choice(nil, nil)
      return
    end

    open(items, opts, on_choice)
  end
end

return M
