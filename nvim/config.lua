-- user neovim config file
vim.o.relativenumber = true
vim.opt.mouse = ""
vim.opt.winborder = "single"
-- vim.opt.cursorcolumn = true


-- Fix ESC+j\k swap lines
-- cfg.keys.insert_mode["<A-j>"] = false
-- cfg.keys.insert_mode["<A-k>"] = false
-- cfg.keys.normal_mode["<A-j>"] = false
-- cfg.keys.normal_mode["<A-k>"] = false
-- cfg.keys.visual_block_mode["<A-j>"] = false
-- cfg.keys.visual_block_mode["<A-k>"] = false
-- cfg.keys.visual_block_mode["J"] = false
-- cfg.keys.visual_block_mode["K"] = false

-- add your own keymappin
cfg.keys.normal_mode["gh"] = "^"
cfg.keys.normal_mode["gl"] = "g_"
cfg.keys.normal_mode["H"] = "<cmd>BufferLineCyclePrev<cr>"
cfg.keys.normal_mode["L"] = "<cmd>BufferLineCycleNext<cr>"

-- LSP server whitelist is built into lua/lsp/config.lua. Override a whitelisted server's
-- config here with cfg.lsp.servers.<name> = { ... }, or disable one directly with
-- cfg.lsp.servers.<name> = { enabled = false } (or false).

-- Pin jdtls to Eclipse milestone 1.63.0 (downloaded into ~/.local/opt/jdtls/1.63.0).
-- Remove this line to let Mason manage jdtls instead.
cfg.lsp.jdtls.version = "1.63.0"

-- Lombok version: "latest" resolves the latest release from Maven Central; a pinned
-- version such as "1.18.48" or "nightly" is also accepted.
cfg.lsp.jdtls.lombok_version = "latest"

-- nvimtree ignore directories
cfg.builtin.nvimtree.setup.filters.custom = {
    "node_modules", "\\.cache", "\\.git", "\\.venv", "\\.idea", "\\.DS_Store"
}

-- monorepo: keep tree root pinned to startup dir, don't follow cwd
cfg.builtin.nvimtree.setup.prefer_startup_root = true
cfg.builtin.nvimtree.setup.sync_root_with_cwd = false
cfg.builtin.nvimtree.setup.update_focused_file.update_root.enable = false
--cfg.log.level = "DEBUG"
