-- JDTLS decompile handler for jdt:// URIs
-- Handles BufReadCmd to show decompiled class files from libraries

local M = {}

local TIMEOUT_MS = 10000

---Client that last decompiled each URI successfully. Tried first on reload so a
---buffer reopened after `:bd` goes back to the same workspace.
---@type table<string, integer>
local cached_clients = {}

---Source buffer for the next `jdt://` edit, set by `lsp.utils.jump_to_item`.
---Gives the BufReadCmd handler the originating Java buffer's jdtls client even
---when several Java projects have clients in the same session.
---@type { bufnr: integer, uri: string }?
local pending_source = nil

local function is_usable(client)
  return client
    and client.name == "jdtls"
    and client.initialized
    and not client:is_stopped()
end

---@param uri string
---@return vim.lsp.Client[]
local function candidate_clients(uri)
  local candidates, seen = {}, {}
  local function add(client)
    if is_usable(client) and not seen[client.id] then
      seen[client.id] = true
      candidates[#candidates + 1] = client
    end
  end

  add(vim.lsp.get_client_by_id(cached_clients[uri]))

  local pending = pending_source
  pending_source = nil
  if pending and pending.uri == uri and vim.api.nvim_buf_is_valid(pending.bufnr) then
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = pending.bufnr, name = "jdtls" })) do
      add(client)
    end
  end

  local alternate = vim.fn.bufnr("#")
  if alternate ~= -1 and vim.api.nvim_buf_is_valid(alternate) then
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = alternate, name = "jdtls" })) do
      add(client)
    end
  end

  for _, client in ipairs(vim.lsp.get_clients({ name = "jdtls" })) do
    add(client)
  end
  return candidates
end

---@param client vim.lsp.Client
---@param method string
---@param params table
---@return string?
local function request_content(client, method, params)
  local ok, response = pcall(client.request_sync, client, method, params, TIMEOUT_MS)
  if not ok or type(response) ~= "table" or response.err then
    return nil
  end
  local result = response.result
  if type(result) == "string" and result ~= "" then
    return result
  end
  return nil
end

---@param client vim.lsp.Client
---@param uri string
---@return string?
local function decompile(client, uri)
  local content = request_content(client, "workspace/executeCommand", {
    command = "java.decompile",
    arguments = { uri },
  })
  if content then
    return content
  end
  return request_content(client, "java/classFileContents", { uri = uri })
end

--- Load decompiled content into buffer and configure buffer options
--- @param buf integer Buffer number
--- @param content string Decompiled Java source code
--- @param client vim.lsp.Client LSP client that answered for this URI
local function load_buffer(buf, content, client)
  -- nofile keeps vim.lsp.enable's FileType callback from starting another
  -- jdtls (or detaching this one); the client above is attached explicitly.
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, vim.split(content, "\n", { plain = true }))
  vim.bo[buf].modified = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "java"

  for _, other in ipairs(vim.lsp.get_clients({ bufnr = buf, name = "jdtls" })) do
    if other.id ~= client.id then
      vim.lsp.buf_detach_client(buf, other.id)
    end
  end

  -- Attach LSP client for language features in decompiled buffer
  if not vim.lsp.buf_is_attached(buf, client.id) then
    vim.lsp.buf_attach_client(buf, client.id)
  end
end

--- Record the source buffer of the next `jdt://` jump.
---@param bufnr integer
---@param uri string
function M.remember_source(bufnr, uri)
  pending_source = { bufnr = bufnr, uri = uri }
end

--- Drop an unused pending source (for example when `:edit` reused a loaded buffer
--- without firing BufReadCmd).
---@param uri string
function M.clear_source(uri)
  if pending_source and pending_source.uri == uri then
    pending_source = nil
  end
end

--- Setup BufReadCmd handler for jdt:// URIs
---
--- BufReadCmd requires synchronous file reading - the callback must
--- complete loading buffer content before returning. Using request_sync
--- ensures the LSP response is received before the callback returns.
---
--- Registered once, not from jdtls `on_attach`: on_attach runs for every client
--- and buffer attach, and a single closure rebound to the last client sent
--- `jdt://` reloads to whichever project's jdtls attached last (or to a second
--- jdtls started on the repository root). The client is selected per URI instead.
function M.setup()
  if M._configured then
    return
  end
  M._configured = true

  local group = vim.api.nvim_create_augroup("jdtls_decompile_watcher", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = "jdt://*",
    callback = function(opts)
      local uri = opts.match or opts.file
      local buf = opts.buf

      for _, client in ipairs(candidate_clients(uri)) do
        local content = decompile(client, uri)
        if content then
          cached_clients[uri] = client.id
          load_buffer(buf, content, client)
          return
        end
      end

      cached_clients[uri] = nil
      vim.notify("[JDTLS] Failed to decompile: " .. uri, vim.log.levels.ERROR)
    end,
  })
end

return M
