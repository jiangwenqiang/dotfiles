-- Compatibility shims for deprecated Neovim APIs still used by upstream plugins.
--
-- Plugin paths below are relative to `~/.local/share/nvim/site/pack/lazy/opt/`
-- at the commits pinned in `nvim/snapshots/default.json`. Check those call
-- sites before removing a shim, and drop it once no pinned plugin needs it.
local M = {}

local VALIDATOR_TYPE_ALIASES = {
  b = "boolean",
  c = "callable",
  f = "function",
  n = "number",
  s = "string",
  t = "table",
}

---Translate legacy validator type aliases (t, s, ...) to the new type names.
---@param validator any
---@return any
local function normalize_validator_type(validator)
  if type(validator) == "string" then
    return VALIDATOR_TYPE_ALIASES[validator] or validator
  elseif type(validator) == "table" then
    return vim.tbl_map(normalize_validator_type, validator)
  end
  return validator
end

---Wrap vim.validate so the deprecated table form is translated to the new signature.
---@param validate function original vim.validate
---@return function
local function wrap_validate_table_form(validate)
  return function(first, value, validator, optional, message)
    if type(first) ~= "table" then
      return validate(first, value, validator, optional, message)
    end

    local specs = first
    local names = vim.tbl_keys(specs)
    table.sort(names)
    for _, name in ipairs(names) do
      local spec = specs[name]
      if type(spec) ~= "table" then
        error(("opt[%s]: expected table, got %s"):format(name, type(spec)))
      end
      validate(name, spec[1], normalize_validator_type(spec[2]), spec[3], spec[4])
    end
  end
end

function M.install()
  -- Renamed to vim.nonnil (deprecated 0.15).
  -- Direct references/calls:
  --   bufferline.nvim/lua/bufferline/highlights.lua:66
  --   lir.nvim/lua/lir/actions.lua:54
  --   plenary.nvim/lua/plenary/log.lua:82
  --   plenary.nvim/lua/plenary/benchmark/init.lua:100,101
  --   plenary.nvim/lua/plenary/popup/init.lua:12
  --   plenary.nvim/lua/plenary/window/border.lua:233
  --   toggleterm.nvim/lua/toggleterm/config.lua:89,90
  --   toggleterm.nvim/lua/toggleterm/terminal.lua:211-220
  --   toggleterm.nvim/lua/toggleterm/ui.lua:280,281,286,287
  -- Other references (alpha-nvim, LuaSnip, nvim-web-devicons, telescope,
  -- telescope-fzf-native) sit behind `vim.nonnil` short-circuit guards.
  vim.F.if_nil = vim.nonnil

  -- Renamed to vim.npcall (deprecated 0.15).
  -- Call site: lir.nvim/lua/lir/utils.lua:31 (`utils.win_get_var`).
  vim.F.npcall = vim.npcall

  -- Legacy table form of vim.validate (deprecated 0.11).
  -- Call sites:
  --   bigfile.nvim/lua/bigfile/features.lua:14
  --   nlsp-settings.nvim/lua/nlspsettings.lua:32,65,95,176,297
  --   nlsp-settings.nvim/lua/nlspsettings/command/init.lua:24,54
  vim.validate = wrap_validate_table_form(vim.validate)

  -- Removed in 0.13 (currently guarded fallbacks only).
  -- Call sites:
  --   bufferline.nvim/lua/bufferline/utils/init.lua:279
  --   lualine.nvim/lua/lualine/utils/notices.lua:84
  --   none-ls.nvim/lua/null-ls/utils/tbl_flatten.lua:4
  --   nvim-autopairs/lua/nvim-autopairs/ts-utils.lua:12
  --   nvim-dap/lua/dap/log.lua:160
  --   nvim-dap-ui/lua/dapui/util.lua:332
  --   nvim-lspconfig/lua/lspconfig/util.lua:203
  --   nvim-nio/lua/nio/util.lua:5
  --   plenary.nvim/lua/plenary/compat.lua:10
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.tbl_flatten = function(t)
    ---@diagnostic disable-next-line: undefined-field
    return vim.iter(t):flatten(math.huge):totable()
  end

  -- Removed in 0.13.
  -- Unguarded call sites:
  --   nlsp-settings.nvim/lua/nlspsettings/utils.lua:6,22,34
  -- Fallback references behind `vim.islist or ...`:
  --   bufferline.nvim/lua/bufferline/utils/init.lua:276
  --   lazy.nvim/lua/lazy/minit.lua:3
  --   mason.nvim/lua/mason-core/functional/type.lua:14
  --   nvim-cmp/lua/cmp/utils/misc.lua:3
  --   nvim-dap/lua/dap.lua:5
  --   plenary.nvim/lua/plenary/compat.lua:15
  vim.tbl_islist = vim.islist

  -- Legacy form of vim.str_utfindex (second arg nil or number; deprecated 1.0).
  -- Call sites:
  --   gitsigns.nvim/lua/gitsigns/sign_renderer.lua:62
  --   nvim-cmp/lua/cmp/types/lsp.lua:89,112
  --   nvim-dap-ui/lua/dapui/util.lua:293
  --   nvim-dap-ui/lua/dapui/render/line_hover.lua:57,62
  --   nvim-dap-ui/lua/dapui/windows/init.lua:147
  -- Guarded old-version branches:
  --   LuaSnip/lua/luasnip/util/util.lua:127
  --   nvim-cmp/lua/cmp/utils/misc.lua:228
  local str_utfindex = vim.str_utfindex
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.str_utfindex = function(s, encoding, index, strict_indexing)
    if encoding == nil or type(encoding) == "number" then
      local col32, col16 = vim._str_utfindex(s, encoding)
      if not col32 or not col16 then
        error "index out of range"
      end
      return col32, col16
    end
    return str_utfindex(s, encoding, index, strict_indexing)
  end

  -- Legacy form of vim.str_byteindex (second arg number; deprecated 1.0).
  -- Call sites:
  --   nvim-cmp/lua/cmp/types/lsp.lua:68
  --   nvim-dap-ui/lua/dapui/util.lua:297
  -- Guarded old-version branches:
  --   vim-illuminate/lua/illuminate/providers/lsp.lua:21,23
  --   none-ls.nvim/lua/null-ls/helpers/diagnostics.lua:79
  local str_byteindex = vim.str_byteindex
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.str_byteindex = function(s, encoding, index, strict_indexing)
    if type(encoding) == "number" then
      local use_utf16 = index or false
      return vim._str_byteindex(s, encoding, use_utf16) or error "index out of range"
    end
    return str_byteindex(s, encoding, index, strict_indexing)
  end

  -- Removed in 0.13.
  -- Call site: nvim-lspconfig/lua/lspconfig/health.lua:213
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.get_buffers_by_client_id = function(client_id)
    local client = vim.lsp.get_client_by_id(client_id)
    return client and vim.tbl_keys(client.attached_buffers) or {}
  end

  -- Renamed to vim.lsp.get_clients (deprecated 0.10, removed 0.13).
  -- Call site: fidget.nvim/lua/fidget/progress/lsp.lua:216
  -- Fallback references only:
  --   cmp-nvim-lsp/lua/cmp_nvim_lsp/init.lua:104
  --   cmp-nvim-lsp/lua/cmp_nvim_lsp/source.lua:53
  --   lualine.nvim/lua/lualine/components/lsp_status.lua:61
  --   nlsp-settings.nvim/lua/nlspsettings/utils.lua:47 (0.9 branch)
  --   nvim-lspconfig/lua/lspconfig/util.lua:329
  --   nvim-nio/lua/nio/lsp.lua:36
  --   nvim-ufo/lua/ufo/provider/lsp/nvim.lua:31
  vim.lsp.get_active_clients = vim.lsp.get_clients

  -- Deprecated for removal in 0.14; suppresses its own warning while called.
  -- Call site: nvim-cmp/lua/cmp/view/docs_view.lua:65
  local stylize_markdown = vim.lsp.util.stylize_markdown
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.util.stylize_markdown = function(...)
    local deprecate = vim.deprecate
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.deprecate = function(name, ...)
      if name ~= "vim.lsp.util.stylize_markdown" then
        return deprecate(name, ...)
      end
    end
    local ok, res = pcall(stylize_markdown, ...)
    vim.deprecate = deprecate
    if not ok then
      error(res, 0)
    end
    return res
  end
end

return M
