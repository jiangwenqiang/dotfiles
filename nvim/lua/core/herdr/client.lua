local util = require("core.herdr.util")

local M = {}

M.PREFLIGHT_TIMEOUT_MS = 5000
M.REPORT_TIMEOUT_MS = 5000

---The herdr binary and pane this nvim runs in, or nil when not inside herdr.
---@return string|nil bin
---@return string|nil pane
function M.context()
  if vim.env.HERDR_ENV ~= "1" then
    return nil
  end
  -- Nested nvim (e.g. inside :terminal) must not clobber the outer pane's resume.
  if vim.env.NVIM and vim.env.NVIM ~= "" then
    return nil
  end
  -- `nvim --headless` inside herdr has no UI; never report it as restorable.
  if #vim.api.nvim_list_uis() == 0 then
    return nil
  end

  local bin = vim.env.HERDR_BIN_PATH
  local pane = vim.env.HERDR_PANE_ID
  if not bin or bin == "" or not pane or pane == "" then
    return nil
  end
  if util.has_control_bytes(bin) or util.has_control_bytes(pane) then
    return nil
  end
  -- herdr was uninstalled but the environment survived: stay quiet.
  if vim.fn.executable(bin) ~= 1 then
    return nil
  end

  return bin, pane
end

---Check the pane before writing anything. A pane that already belongs to an
---agent (Claude, Codex, ...) must not be claimed by nvim.
---@param bin string
---@param pane string
---@param callback fun(ok: boolean, reason: string|nil)
function M.preflight(bin, pane, callback)
  local argv = { bin, "pane", "get", pane }
  local ok = pcall(vim.system, argv, { text = true, timeout = M.PREFLIGHT_TIMEOUT_MS }, function(obj)
    vim.schedule(function()
      if obj.code ~= 0 then
        local msg = (obj.stderr or ""):gsub("%s+$", "")
        callback(false, "pane get failed" .. (msg ~= "" and (": " .. msg) or ""))
        return
      end

      local decoded, data = pcall(vim.json.decode, obj.stdout or "")
      if not decoded or type(data) ~= "table" then
        callback(false, "pane get: invalid json")
        return
      end

      local info = data.result and data.result.pane
      if type(info) ~= "table" then
        callback(false, "pane get: no pane")
        return
      end

      local agent = info.agent
      local status = info.agent_status
      local session = info.agent_session

      if agent ~= nil and agent ~= "nvim" then
        callback(false, "agent pane: " .. tostring(agent))
        return
      end
      if agent == nil and type(session) == "table" and session.agent ~= nil and session.agent ~= "nvim" then
        callback(false, "agent session: " .. tostring(session.agent))
        return
      end
      -- `unknown` is our own reported state; only working/blocked without an
      -- agent label are treated as someone else's active pane.
      if agent == nil and (status == "working" or status == "blocked") then
        callback(false, "agent status: " .. tostring(status))
        return
      end

      callback(true, nil)
    end)
  end)

  if not ok then
    callback(false, "pane get spawn failed")
  end
end

---@param bin string
---@param pane string
---@param path string
---@param on_result fun(result: { ok: boolean, code: integer|nil, stderr: string, at: integer })
---@return boolean spawned
function M.report(bin, pane, path, on_result)
  local sec, usec = vim.uv.gettimeofday()
  local seq = string.format("%d", sec * 1000 + math.floor(usec / 1000))

  -- `unknown` holds the resume slot without claiming an idle/finished agent
  -- state, so starting nvim does not fire agent notifications.
  local argv = {
    bin,
    "pane",
    "report-agent",
    pane,
    "--source",
    "nvim",
    "--agent",
    "nvim",
    "--state",
    "unknown",
    "--seq",
    seq,
    "--",
    "nvim",
    "-S",
    path,
  }

  local ok = pcall(vim.system, argv, { text = true, timeout = M.REPORT_TIMEOUT_MS }, function(obj)
    vim.schedule(function()
      on_result({
        ok = obj.code == 0,
        code = obj.code,
        stderr = obj.stderr or "",
        at = os.time(),
      })
    end)
  end)

  if not ok then
    on_result({ ok = false, code = nil, stderr = "spawn failed", at = os.time() })
    return false
  end
  return true
end

return M
