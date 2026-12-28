-- <leader>la code action flow: one textDocument/codeAction request asking for
-- both quickfix and source, prefer quickfix actions when present, otherwise
-- source (tsc/TS7 only implements source.* and returns nothing for quickfix).
local M = {}

local function kind_matches(kind, prefix)
  return kind == prefix or vim.startswith(kind, prefix .. ".")
end

local function cursor_diagnostics(bufnr, lnum, col)
  local cursor = vim.pos(bufnr, lnum, col)
  local diagnostics = {}
  for _, d in ipairs(vim.diagnostic.get(bufnr, { lnum = lnum })) do
    local start = vim.pos(bufnr, d.lnum, d.col)
    local finish = vim.pos(bufnr, d.end_lnum or d.lnum, d.end_col or d.col)
    local on_cursor = (start == finish and cursor == start) or (start <= cursor and cursor < finish)
    local lsp_diag = on_cursor and d.user_data and d.user_data.lsp
    if lsp_diag then
      diagnostics[#diagnostics + 1] = lsp_diag
    end
  end
  return diagnostics
end

-- Some servers (jdtls in particular) return client-extension commands such as
-- `java.action.overrideMethodsPrompt` that only the VS Code extension handles.
-- Neovim has no handler and `client:exec_cmd` warns "does not support command
-- ... may require a client extension"; drop command-only actions that neither
-- the client nor the server can execute. Actions carrying an edit are kept.
local function command_supported(action, client)
  if action.edit then
    return true
  end
  local command = action.command
  if command == nil then
    return true
  end
  local name = type(command) == "table" and command.command or command
  if type(name) ~= "string" then
    return true
  end
  if client.commands[name] or vim.lsp.commands[name] then
    return true
  end
  local provider = client.server_capabilities and client.server_capabilities.executeCommandProvider
  return provider ~= nil and vim.tbl_contains(provider.commands or {}, name)
end

local function apply_action(action, client, ctx)
  if action.edit then
    vim.lsp.util.apply_workspace_edit(action.edit, client.offset_encoding)
  end
  local a_cmd = action.command
  if a_cmd then
    local command = type(a_cmd) == "table" and a_cmd or action
    client:exec_cmd(command, ctx)
  end
end

local function choose(action, client, ctx)
  if action.disabled then
    vim.notify(action.disabled.reason or "Code action disabled", vim.log.levels.ERROR)
    return
  end

  -- Command objects have a string `command`; CodeAction objects may carry an
  -- `edit` and/or a Command table, and can be resolved by the server first.
  if type(action.title) == "string" and type(action.command) == "string" then
    apply_action(action, client, ctx)
    return
  end

  if not (action.edit and action.command) and client:supports_method("codeAction/resolve") then
    client:request("codeAction/resolve", action, function(err, resolved)
      if err then
        if action.edit or action.command then
          apply_action(action, client, ctx)
        else
          vim.notify(err.code .. ": " .. err.message, vim.log.levels.ERROR)
        end
      elseif resolved then
        apply_action(resolved, client, ctx)
      end
    end, ctx.bufnr)
  else
    apply_action(action, client, ctx)
  end
end

function M.quickfix()
  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local row, col = unpack(vim.api.nvim_win_get_cursor(win))
  local lnum = row - 1
  local diagnostics = cursor_diagnostics(bufnr, lnum, col)

  local results = vim.lsp.buf_request_sync(bufnr, "textDocument/codeAction", function(client)
    return {
      textDocument = { uri = vim.uri_from_bufnr(bufnr) },
      range = vim.lsp.util.make_range_params(win, client.offset_encoding).range,
      context = {
        diagnostics = diagnostics,
        triggerKind = vim.lsp.protocol.CodeActionTriggerKind.Invoked,
        only = { "quickfix", "source" },
      },
    }
  end, 2000)

  local clients = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    clients[c.id] = c
  end

  local quickfixes, sources = {}, {}
  for id, r in pairs(results or {}) do
    local client = clients[id]
    if client and type(r.result) == "table" then
      for _, action in ipairs(r.result) do
        if command_supported(action, client) then
          local kind = action.kind
          local entry = { action = action, client = client, ctx = { client_id = id, bufnr = bufnr } }
          if kind and kind_matches(kind, "quickfix") then
            quickfixes[#quickfixes + 1] = entry
          elseif kind and kind_matches(kind, "source") then
            sources[#sources + 1] = entry
          end
        end
      end
    end
  end

  local actions = #quickfixes > 0 and quickfixes or sources
  if #actions == 0 then
    vim.notify("No code actions available", vim.log.levels.INFO)
    return
  end

  local multiple = #vim.lsp.get_clients({ bufnr = bufnr }) > 1
  vim.ui.select(actions, {
    prompt = "Code actions:",
    kind = "codeaction",
    format_item = function(entry)
      local title = entry.action.title:gsub("\r\n", "\\r\\n"):gsub("\n", "\\n")
      if entry.action.disabled then
        title = title .. " (disabled)"
      end
      if multiple then
        title = ("%s [%s]"):format(title, entry.client.name)
      end
      return title
    end,
  }, function(entry)
    if entry then
      choose(entry.action, entry.client, entry.ctx)
    end
  end)
end

-- `vim.lsp.buf.code_action` calls `filter` once per action, so deduplicating
-- across actions needs state; return a fresh filter for each invocation.
local function deduplication_filter()
  local seen = {}
  return function(action, client_id)
    local key = tostring(client_id) .. "\0" .. tostring(action.title or "")
    if seen[key] then
      return false
    end
    seen[key] = true
    return true
  end
end

-- `gra`: keep the official all-kinds flow (`vim.lsp.buf.code_action`), but
-- drop duplicate titles from the same client. jdtls returns "Organize imports"
-- twice on an import line, once as `quickassist` and once as
-- `source.organizeImports`, and Neovim does not deduplicate server results.
function M.default()
  local deduplicate = deduplication_filter()
  vim.lsp.buf.code_action {
    filter = function(action, client_id)
      local client = vim.lsp.get_client_by_id(client_id)
      if not client or not command_supported(action, client) then
        return false
      end
      return deduplicate(action, client_id)
    end,
  }
end

return M
