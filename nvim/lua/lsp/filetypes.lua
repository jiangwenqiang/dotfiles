---The filetype ↔ language server mapping.
---
---Neovim decides whether to attach a server by *exact-matching* the buffer's filetype
---against the server's `filetypes` (see `can_start()` in `vim/lsp.lua`). A server's own
---declaration is the source of truth, and the built-in whitelist only selects which
---servers participate:
---
---  effective(s) =
---    ∅, if s is not in the built-in whitelist (lsp/config.lua `servers`)
---    ∅, if cfg.lsp.servers[s] is disabled (false or { enabled = false })
---    ∅, if s is out of scope (see M.in_scope)
---    declared(s) − skipped_filetypes
---
---Both `vim.lsp.enable()` and the automatic installer are driven by `effective(s)`, so a
---server the user disabled is neither started nor installed for it.
local M = {}

local builtin_servers = require("lsp.config").servers

---Servers nvim-lspconfig ships a config for.
---@type string[]?
local server_names = nil

---Which servers this config may enable and install at all, as a mason-scope hook.
---
---Set by `lsp/manager.lua`. The built-in whitelist and cfg.lsp.servers overrides are
---checked separately by M.is_allowed; nil means no additional scope restriction.
---@type fun(server_name: string): boolean?
M.in_scope = nil

---The computed mapping. See M.reset().
---@type table?
local cache = nil

---Every server with a config on the runtimepath.
---@return string[]
function M.servers()
  if not server_names then
    server_names = {}
    for _, path in ipairs(vim.api.nvim_get_runtime_file("lsp/*.lua", true)) do
      table.insert(server_names, vim.fn.fnamemodify(path, ":t:r"))
    end
    table.sort(server_names)
  end
  return server_names
end

---The filetypes a server declares, exactly as Neovim will match them against a buffer.
---@param server_name string
---@return string[]
local function declared_filetypes(server_name)
  local ok, config = pcall(function()
    return vim.lsp.config[server_name]
  end)
  return (ok and config and config.filetypes) or {}
end

---Is this server allowed by the built-in whitelist and its override?
---@param server_name string
---@return boolean
function M.is_allowed(server_name)
  if builtin_servers[server_name] == nil then
    return false
  end

  local entry = (cfg.lsp.servers or {})[server_name]
  if entry == false then
    return false
  end
  if type(entry) == "table" and entry.enabled == false then
    return false
  end

  return true
end

---@param ft string
---@return boolean
local function is_skipped_filetype(ft)
  local skipped = cfg.lsp.automatic_configuration.skipped_filetypes or {}
  return vim.tbl_contains(skipped, ft)
end

local function build()
  local declared, effective, by_filetype, declares_filetype = {}, {}, {}, {}

  for _, server_name in ipairs(M.servers()) do
    local filetypes = declared_filetypes(server_name)
    declared[server_name] = filetypes
    effective[server_name] = {}

    -- Out of scope servers are still recorded in `declared` -- that reading of what the
    -- servers say stays faithful -- but they get no effective filetype, so nothing will
    -- ever enable or fetch them.
    local in_scope = (not M.in_scope or M.in_scope(server_name)) and M.is_allowed(server_name)

    for _, ft in ipairs(filetypes) do
      declares_filetype[ft] = declares_filetype[ft] or {}
      table.insert(declares_filetype[ft], server_name)

      if in_scope and not is_skipped_filetype(ft) then
        table.insert(effective[server_name], ft)
        by_filetype[ft] = by_filetype[ft] or {}
        table.insert(by_filetype[ft], server_name)
      end
    end
  end

  return {
    declared = declared,
    effective = effective,
    by_filetype = by_filetype,
    ---Untrimmed, so that M.validate() can tell a typo apart from a rule that bit.
    declares_filetype = declares_filetype,
  }
end

---@return table
local function state()
  if not cache then
    cache = build()
  end
  return cache
end

---What a server declares, before any trimming.
---@param server_name string
---@return string[]
function M.declared(server_name)
  return state().declared[server_name] or {}
end

---What a server declares, minus everything the user trimmed away.
---An empty list means the server takes no part at all: it is neither enabled nor installed.
---@param server_name string
---@return string[]
function M.effective(server_name)
  return state().effective[server_name] or {}
end

---The servers that will attach to a buffer of this filetype.
---@param ft string
---@return string[]
function M.servers_for(ft)
  return state().by_filetype[ft] or {}
end

---Whitelist/override rules that do not match reality, which is nearly always a typo or a
---renamed server.
---@return string[] complaints, empty when the configuration is sound
function M.validate()
  local complaints = {}
  local known = {}
  for _, name in ipairs(M.servers()) do
    known[name] = true
  end

  for name in pairs(builtin_servers) do
    if not known[name] then
      table.insert(complaints, string.format(".servers.%s: no such server", name))
    elseif M.in_scope and not M.in_scope(name) then
      table.insert(complaints, string.format(".servers.%s: mason has no package for this server", name))
    end
  end

  local reported_filetypes = {}
  for name, entry in pairs(cfg.lsp.servers or {}) do
    if builtin_servers[name] == nil then
      table.insert(complaints, string.format(".servers.%s: not in built-in whitelist", name))
    end
    if type(entry) == "table" and entry.filetypes ~= nil and not reported_filetypes[name] then
      reported_filetypes[name] = true
      table.insert(
        complaints,
        string.format(".servers.%s.filetypes: ignored; filetypes come from the server declaration", name)
      )
    end
  end

  for name, entry in pairs(builtin_servers) do
    if type(entry) == "table" and entry.filetypes ~= nil and not reported_filetypes[name] then
      reported_filetypes[name] = true
      table.insert(
        complaints,
        string.format(".servers.%s.filetypes: ignored; filetypes come from the server declaration", name)
      )
    end
  end

  local jdtls = cfg.lsp.jdtls
  if jdtls ~= nil and type(jdtls) ~= "table" then
    table.insert(complaints, ".jdtls: expected a table")
  elseif type(jdtls) == "table" then
    if jdtls.version ~= nil and (type(jdtls.version) ~= "string" or not jdtls.version:match("^%d+%.%d+%.%d+$")) then
      table.insert(complaints, '.jdtls.version: expected a milestone version such as "1.63.0"')
    end
    local lv = jdtls.lombok_version
    if lv ~= nil and (type(lv) ~= "string" or not (lv == "latest" or lv == "nightly" or lv:match("^%d+%.%d+%.%d+$"))) then
      table.insert(complaints, '.jdtls.lombok_version: expected "latest", "nightly", or a version such as "1.18.48"')
    end
  end

  table.sort(complaints)
  return complaints
end

---Forget the computed mapping, e.g. after the user's configuration changed.
function M.reset()
  cache = nil
end

return M
