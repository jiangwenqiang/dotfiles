local M = {}

function M.config()
  cfg.builtin.ufo = {
    -- Adding number suffix of folded lines instead of the default ellipsis
    fold_virt_text_handler = function(virtText, lnum, endLnum, width, truncate)
      local newVirtText = {}
      local suffix = ('  %d '):format(endLnum - lnum)
      local sufWidth = vim.fn.strdisplaywidth(suffix)
      local targetWidth = width - sufWidth
      local curWidth = 0
      for _, chunk in ipairs(virtText) do
        local chunkText = chunk[1]
        local chunkWidth = vim.fn.strdisplaywidth(chunkText)
        if targetWidth > curWidth + chunkWidth then
          table.insert(newVirtText, chunk)
        else
          chunkText = truncate(chunkText, targetWidth - curWidth)
          local hlGroup = chunk[2]
          table.insert(newVirtText, { chunkText, hlGroup })
          chunkWidth = vim.fn.strdisplaywidth(chunkText)
          -- str width returned from truncate() may less than 2nd argument, need padding
          if curWidth + chunkWidth < targetWidth then
            suffix = suffix .. (' '):rep(targetWidth - curWidth - chunkWidth)
          end
          break
        end
        curWidth = curWidth + chunkWidth
      end
      table.insert(newVirtText, { suffix, 'MoreMsg' })
      return newVirtText
    end
  }
end

---nvim-ufo only falls back to the next provider for its own sentinel error.
---Any other LSP error (jdtls has returned -32603 when foldingRange throws)
---rejects an unhandled promise and Neovim prints it as a Lua callback error.
---Map those failures to the fallback sentinel so the indent provider takes over.
local function make_lsp_errors_fall_back()
  local ok, provider = pcall(require, "ufo.provider.lsp.nvim")
  if not ok or provider.lsp_errors_fall_back then
    return
  end
  provider.lsp_errors_fall_back = true
  local promise = require("promise")
  local request_folding_range = provider.requestFoldingRange
  provider.requestFoldingRange = function(bufnr, kind)
    return request_folding_range(bufnr, kind):catch(function(reason)
      if type(reason) == "string" and reason:find("UfoFallbackException", 1, true) then
        return promise.reject(reason)
      end
      return promise.reject("UfoFallbackException")
    end)
  end
end

function M.setup()
  make_lsp_errors_fall_back()

  -- Set fold properties
  vim.o.foldcolumn = '1' -- '0' is not bad
  vim.o.foldlevel = 99   -- Using ufo provider need a large value, feel free to decrease the value
  vim.o.foldlevelstart = 99
  vim.o.foldenable = true

  -- Using ufo provider need remap `zR` and `zM`. If Neovim is 0.6.1, remap yourself
  vim.keymap.set("n", "zR", require('ufo').openAllFolds)
  vim.keymap.set("n", "zM", require('ufo').closeAllFolds)
  -- Native `zr`/`zm` change foldlevel, which ufo keeps at 99; keep them disabled
  -- instead of letting them act on ufo's manual folds. Use zR/zM or za/zo/zc.
  vim.keymap.set('n', 'zr', '<Nop>')
  vim.keymap.set('n', 'zm', '<Nop>')
  -- Tell the server the capability of foldingRange,
  -- Neovim hasn't added foldingRange to default capabilities, users must add it manually
  local capabilities = vim.lsp.protocol.make_client_capabilities()
  capabilities.textDocument.foldingRange = {
    dynamicRegistration = false,
    lineFoldingOnly = true
  }
  local language_servers = require("lspconfig").util.available_servers() -- or list servers manually like {'gopls', 'clangd'}
  for _, ls in ipairs(language_servers) do
    require('lspconfig')[ls].setup({
      capabilities = capabilities
      -- you can add other fields for setting up lsp server in this table
    })
  end
  -- Setup nvim-ufo
  require('ufo').setup(
    {
      fold_virt_text_handler = cfg.builtin.ufo.fold_virt_text_handler
    }
  )
end

return M
