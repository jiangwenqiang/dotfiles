-- Jump and picker actions for resolved Java reference candidates.

local coordinates = require("core.java.coordinates")

local M = {}

local function default_read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

function M.jump(candidate)
  if not candidate or not candidate.filename then
    return false, "invalid candidate"
  end
  local src = default_read_file(candidate.filename)
  if src == nil then
    return false, "cannot read file: " .. candidate.filename
  end
  local lines = coordinates.split_lines(src)
  if candidate.lnum < 1 or candidate.lnum > #lines then
    return false, "line out of range"
  end
  local line = lines[candidate.lnum] or ""
  local cp_count = coordinates.utf8_cp_len(line)
  if candidate.col_cp < 1 or candidate.col_cp > cp_count + 1 then
    return false, "column out of range"
  end
  local col_byte = coordinates.cp_to_byte_col(line, candidate.col_cp)
  if not col_byte then
    return false, "invalid column"
  end
  vim.cmd("edit " .. vim.fn.fnameescape(candidate.filename))
  local win = vim.api.nvim_get_current_win()
  local bufnr = vim.api.nvim_get_current_buf()
  local target = { candidate.lnum, col_byte }
  vim.api.nvim_win_set_cursor(win, target)
  -- Closing a Telescope picker and editing the target runs while the prompt's
  -- Insert mode is still unwinding; leaving Insert mode moves the cursor one
  -- column left. Closing over a lir directory also leaves lir's queued
  -- `normal! 0` behind, which resets the column on the newly edited target line.
  -- Re-apply the target if the same window/buffer is still on that line at any
  -- other column.
  vim.schedule(function()
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
      return
    end
    local current = vim.api.nvim_win_get_cursor(win)
    if current[1] == target[1] and current[2] ~= target[2] then
      vim.api.nvim_win_set_cursor(win, target)
    end
  end)
  return true
end

function M.pick(candidates)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  pickers
    .new({}, {
      prompt_title = "Java References",
      finder = finders.new_table({
        results = candidates,
        entry_maker = function(c)
          return {
            value = c,
            display = c.display,
            ordinal = c.display,
            path = c.filename,
            lnum = c.lnum,
            col = (c.col_byte or 0) + 1,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr, map)
        local function select()
          local entry = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if entry and entry.value then
            local ok, err = M.jump(entry.value)
            if not ok and err then
              vim.notify("Java reference: " .. err, vim.log.levels.ERROR)
            end
          end
        end
        map("i", "<CR>", select)
        map("n", "<CR>", select)
        return true
      end,
    })
    :find()
end

return M
