local M = {}

local function jump_diagnostic(count)
  return ("<cmd>lua vim.diagnostic.jump({ count = %d, on_jump = function(_, bufnr) vim.diagnostic.open_float({ bufnr = bufnr, scope = 'cursor', focus = false }) end })<cr>"):format(count)
end

---Hide mappings that have no label.
---@param mapping table
---@return boolean
local function has_description(mapping)
  return mapping.desc ~= nil and mapping.desc ~= ""
end

M.config = function()
  -- which-key v3 mapping spec. Options set at the top level are inherited by
  -- every entry below.
  local mappings = {
    nowait = true,
    remap = false,
    silent = true,

    { "<leader>;", "<cmd>Alpha<CR>", desc = "Dashboard" },
    { "<leader>w", "<cmd>w!<CR>", desc = "Save" },
    { "<leader>q", "<cmd>confirm q<CR>", desc = "Quit" },
    { "<leader>/", "<Plug>(comment_toggle_linewise_current)", desc = "Comment toggle current line" },
    { "<leader>c", "<cmd>BufferKill<CR>", desc = "Close Buffer" },
    {
      "<leader>f",
      function()
        require("core.telescope.custom-finders").find_project_files { previewer = false }
      end,
      desc = "Find File",
    },
    { "<leader>h", "<cmd>nohlsearch<CR>", desc = "No Highlight" },
    { "<leader>e", "<cmd>NvimTreeToggle<CR>", desc = "Explorer" },

    { "<leader>b", group = "Buffers" },
    { "<leader>bj", "<cmd>BufferLinePick<cr>", desc = "Jump" },
    { "<leader>bf", "<cmd>Telescope buffers previewer=false<cr>", desc = "Find" },
    { "<leader>bb", "<cmd>BufferLineCyclePrev<cr>", desc = "Previous" },
    { "<leader>bn", "<cmd>BufferLineCycleNext<cr>", desc = "Next" },
    { "<leader>bW", "<cmd>noautocmd w<cr>", desc = "Save without formatting (noautocmd)" },
    -- { "<leader>bw", "<cmd>BufferWipeout<cr>", desc = "Wipeout" }, -- TODO: implement this for bufferline
    { "<leader>be", "<cmd>BufferLinePickClose<cr>", desc = "Pick which buffer to close" },
    { "<leader>bh", "<cmd>BufferLineCloseLeft<cr>", desc = "Close all to the left" },
    { "<leader>bl", "<cmd>BufferLineCloseRight<cr>", desc = "Close all to the right" },
    { "<leader>bD", "<cmd>BufferLineSortByDirectory<cr>", desc = "Sort by directory" },
    { "<leader>bL", "<cmd>BufferLineSortByExtension<cr>", desc = "Sort by language" },

    -- " Available Debug Adapters:
    -- "   https://microsoft.github.io/debug-adapter-protocol/implementors/adapters/
    -- " Adapter configuration and installation instructions:
    -- "   https://github.com/mfussenegger/nvim-dap/wiki/Debug-Adapter-installation
    -- " Debug Adapter protocol:
    -- "   https://microsoft.github.io/debug-adapter-protocol/
    { "<leader>d", group = "Debug" },
    { "<leader>dt", "<cmd>lua require'dap'.toggle_breakpoint()<cr>", desc = "Toggle Breakpoint" },
    { "<leader>db", "<cmd>lua require'dap'.step_back()<cr>", desc = "Step Back" },
    { "<leader>dc", "<cmd>lua require'dap'.continue()<cr>", desc = "Continue" },
    { "<leader>dC", "<cmd>lua require'dap'.run_to_cursor()<cr>", desc = "Run To Cursor" },
    { "<leader>dd", "<cmd>lua require'dap'.disconnect()<cr>", desc = "Disconnect" },
    { "<leader>dg", "<cmd>lua require'dap'.session()<cr>", desc = "Get Session" },
    { "<leader>di", "<cmd>lua require'dap'.step_into()<cr>", desc = "Step Into" },
    { "<leader>do", "<cmd>lua require'dap'.step_over()<cr>", desc = "Step Over" },
    { "<leader>du", "<cmd>lua require'dap'.step_out()<cr>", desc = "Step Out" },
    { "<leader>dp", "<cmd>lua require'dap'.pause()<cr>", desc = "Pause" },
    { "<leader>dr", "<cmd>lua require'dap'.repl.toggle()<cr>", desc = "Toggle Repl" },
    { "<leader>ds", "<cmd>lua require'dap'.continue()<cr>", desc = "Start" },
    { "<leader>dq", "<cmd>lua require'dap'.close()<cr>", desc = "Quit" },
    { "<leader>dU", "<cmd>lua require'dapui'.toggle({reset = true})<cr>", desc = "Toggle UI" },

    { "<leader>p", group = "Plugins" },
    { "<leader>pi", "<cmd>Lazy install<cr>", desc = "Install" },
    { "<leader>ps", "<cmd>Lazy sync<cr>", desc = "Sync" },
    { "<leader>pS", "<cmd>Lazy clear<cr>", desc = "Status" },
    { "<leader>pc", "<cmd>Lazy clean<cr>", desc = "Clean" },
    { "<leader>pu", "<cmd>Lazy update<cr>", desc = "Update" },
    { "<leader>pp", "<cmd>Lazy profile<cr>", desc = "Profile" },
    { "<leader>pl", "<cmd>Lazy log<cr>", desc = "Log" },
    { "<leader>pd", "<cmd>Lazy debug<cr>", desc = "Debug" },

    { "<leader>g", group = "Git" },
    { "<leader>gg", "<cmd>lua require 'core.terminal'.lazygit_toggle()<cr>", desc = "Lazygit" },
    {
      "<leader>gj",
      "<cmd>lua require 'gitsigns'.nav_hunk('next', {navigation_message = false})<cr>",
      desc = "Next Hunk",
    },
    {
      "<leader>gk",
      "<cmd>lua require 'gitsigns'.nav_hunk('prev', {navigation_message = false})<cr>",
      desc = "Prev Hunk",
    },
    { "<leader>gl", "<cmd>lua require 'gitsigns'.blame_line()<cr>", desc = "Blame" },
    { "<leader>gL", "<cmd>lua require 'gitsigns'.blame_line({full=true})<cr>", desc = "Blame Line (full)" },
    { "<leader>gp", "<cmd>lua require 'gitsigns'.preview_hunk()<cr>", desc = "Preview Hunk" },
    { "<leader>gr", "<cmd>lua require 'gitsigns'.reset_hunk()<cr>", desc = "Reset Hunk" },
    { "<leader>gR", "<cmd>lua require 'gitsigns'.reset_buffer()<cr>", desc = "Reset Buffer" },
    { "<leader>gs", "<cmd>lua require 'gitsigns'.stage_hunk()<cr>", desc = "Stage Hunk" },
    { "<leader>gu", "<cmd>lua require 'gitsigns'.undo_stage_hunk()<cr>", desc = "Undo Stage Hunk" },
    { "<leader>go", "<cmd>Telescope git_status<cr>", desc = "Open changed file" },
    { "<leader>gb", "<cmd>Telescope git_branches<cr>", desc = "Checkout branch" },
    { "<leader>gc", "<cmd>Telescope git_commits<cr>", desc = "Checkout commit" },
    { "<leader>gC", "<cmd>Telescope git_bcommits<cr>", desc = "Checkout commit(for current file)" },
    { "<leader>gd", "<cmd>Gitsigns diffthis HEAD<cr>", desc = "Git Diff" },

    { "<leader>l", group = "LSP" },
    { "<leader>la", "<cmd>lua vim.lsp.buf.code_action()<cr>", desc = "Code Action" },
    { "<leader>ld", "<cmd>Telescope diagnostics bufnr=0 theme=get_ivy<cr>", desc = "Buffer Diagnostics" },
    { "<leader>lw", "<cmd>Telescope diagnostics<cr>", desc = "Diagnostics" },
    { "<leader>lf", "<cmd>lua require('lsp.utils').format()<cr>", desc = "Format" },
    { "<leader>lh", "<cmd>lua require('lsp.jdtls.inlay_hints').toggle()<cr>", desc = "Toggle Inlay Hints" },
    { "<leader>li", "<cmd>checkhealth vim.lsp<cr>", desc = "Info" },
    { "<leader>lI", "<cmd>Mason<cr>", desc = "Mason Info" },
    { "<leader>lj", jump_diagnostic(1), desc = "Next Diagnostic" },
    { "<leader>lk", jump_diagnostic(-1), desc = "Prev Diagnostic" },
    { "<leader>lq", "<cmd>lua vim.diagnostic.setloclist()<cr>", desc = "Quickfix" },
    { "<leader>lr", "<cmd>lua vim.lsp.buf.rename()<cr>", desc = "Rename" },
    { "<leader>ls", "<cmd>lua require('lsp.document-symbols').pick()<cr>", desc = "Document Symbols" },
    { "<leader>lS", "<cmd>lua require('lsp.workspace-symbols').pick()<cr>", desc = "Workspace Symbols" },
    { "<leader>le", "<cmd>Telescope quickfix<cr>", desc = "Telescope Quickfix" },

    { "<leader>L", group = "Neovim" },
    { "<leader>Lc", "<cmd>edit " .. get_config_dir() .. "/config.lua<cr>", desc = "Edit config.lua" },
    { "<leader>Ld", "<cmd>NeovimDocs<cr>", desc = "View Neovim's docs" },
    {
      "<leader>Lf",
      "<cmd>lua require('core.telescope.custom-finders').find_config_files()<cr>",
      desc = "Find Neovimfiles",
    },
    {
      "<leader>Lg",
      "<cmd>lua require('core.telescope.custom-finders').grep_config_files()<cr>",
      desc = "Grep Neovimfiles",
    },
    { "<leader>Lk", "<cmd>Telescope keymaps<cr>", desc = "View Neovim's keymappings" },
    { "<leader>Li", "<cmd>lua require('core.info').toggle_popup(vim.bo.filetype)<cr>", desc = "Toggle NeovimInfo" },
    {
      "<leader>LI",
      "<cmd>lua require('core.telescope.custom-finders').view_config_changelog()<cr>",
      desc = "View Neovim's changelog",
    },
    { "<leader>Ll", group = "logs" },
    {
      "<leader>Lld",
      "<cmd>lua require('core.terminal').toggle_log_view(require('core.log').get_path())<cr>",
      desc = "view default log",
    },
    {
      "<leader>LlD",
      "<cmd>lua vim.fn.execute('edit ' .. require('core.log').get_path())<cr>",
      desc = "Open the default logfile",
    },
    {
      "<leader>Lll",
      "<cmd>lua require('core.terminal').toggle_log_view(vim.lsp.log.get_filename())<cr>",
      desc = "view lsp log",
    },
    {
      "<leader>LlL",
      "<cmd>lua vim.fn.execute('edit ' .. vim.lsp.log.get_filename())<cr>",
      desc = "Open the LSP logfile",
    },
    {
      "<leader>Lln",
      "<cmd>lua require('core.terminal').toggle_log_view(os.getenv('NVIM_LOG_FILE'))<cr>",
      desc = "view neovim log",
    },
    { "<leader>LlN", "<cmd>edit $NVIM_LOG_FILE<cr>", desc = "Open the Neovim logfile" },
    { "<leader>Lr", "<cmd>NeovimReload<cr>", desc = "Reload Neovim's configuration" },
    { "<leader>Lu", "<cmd>NeovimUpdate<cr>", desc = "Update Neovim" },

    { "<leader>s", group = "Search" },
    { "<leader>sb", "<cmd>Telescope git_branches<cr>", desc = "Checkout branch" },
    { "<leader>sc", "<cmd>Telescope colorscheme<cr>", desc = "Colorscheme" },
    { "<leader>sf", "<cmd>Telescope find_files<cr>", desc = "Find File" },
    { "<leader>sh", "<cmd>Telescope help_tags<cr>", desc = "Find Help" },
    { "<leader>sH", "<cmd>Telescope highlights<cr>", desc = "Find highlight groups" },
    { "<leader>sM", "<cmd>Telescope man_pages<cr>", desc = "Man Pages" },
    { "<leader>sr", "<cmd>Telescope oldfiles<cr>", desc = "Open Recent File" },
    { "<leader>sR", "<cmd>Telescope registers<cr>", desc = "Registers" },
    { "<leader>st", "<cmd>Telescope live_grep<cr>", desc = "Text" },
    { "<leader>sk", "<cmd>Telescope keymaps<cr>", desc = "Keymaps" },
    { "<leader>sC", "<cmd>Telescope commands<cr>", desc = "Commands" },
    { "<leader>sl", "<cmd>Telescope resume<cr>", desc = "Resume last search" },
    {
      "<leader>sp",
      "<cmd>lua require('telescope.builtin').colorscheme({enable_preview = true})<cr>",
      desc = "Colorscheme with Preview",
    },

    { "<leader>T", group = "Treesitter" },
    { "<leader>Ti", "<cmd>TSLog<cr>", desc = "Info" },

    -- Visual mode
    {
      mode = "v",
      { "<leader>/", "<Plug>(comment_toggle_linewise_visual)", desc = "Comment toggle linewise (visual)" },
      { "<leader>l", group = "LSP" },
      { "<leader>la", "<cmd>lua vim.lsp.buf.code_action()<cr>", desc = "Code Action" },
      { "<leader>g", group = "Git" },
      { "<leader>gr", "<cmd>Gitsigns reset_hunk<cr>", desc = "Reset Hunk" },
      { "<leader>gs", "<cmd>Gitsigns stage_hunk<cr>", desc = "Stage Hunk" },
    },
  }

  cfg.builtin.which_key = {
    ---@usage disable which-key completely [not recommended]
    active = true,
    on_config_done = nil,
    setup = {
      plugins = {
        marks = false, -- shows a list of your marks on ' and `
        registers = false, -- shows your registers on " in NORMAL or <C-r> in INSERT mode
        spelling = {
          enabled = true,
          suggestions = 20,
        }, -- use which-key for spelling hints
        -- the presets plugin, adds help for a bunch of default keybindings in Neovim
        -- No actual key bindings are created
        presets = {
          operators = false, -- adds help for operators like d, y, ...
          motions = false, -- adds help for motions
          text_objects = false, -- help for text objects triggered after entering an operator
          windows = false, -- default bindings on <c-w>
          nav = false, -- misc bindings to work with windows
          z = false, -- bindings for folds, spelling and others prefixed with z
          g = false, -- bindings for prefixed with g
        },
      },
      icons = {
        breadcrumb = cfg.icons.ui.DoubleChevronRight, -- symbol used in the command line area that shows your active key combo
        separator = cfg.icons.ui.BoldArrowRight, -- symbol used between a key and it's label
        group = cfg.icons.ui.Plus, -- symbol prepended to a group
        mappings = false, -- disable per-mapping icons so every entry looks consistent
      },
      win = {
        border = "single", -- none, single, double, shadow
        -- which-key v3's classic preset sets width = math.huge and col = 0,
        -- stretching the popup across the whole screen with the content left
        -- aligned. Cap the width to the content and center it; row stays at
        -- the bottom by default.
        width = { min = 20, max = 78 },
        col = 0.5,
      },
      layout = {
        width = { min = 20, max = 50 }, -- min and max width of the columns
        spacing = 3, -- spacing between columns
      },
      filter = has_description, -- hide mappings for which you didn't specify a label
      show_help = true, -- show help message on the command line when the popup is visible
      show_keys = true, -- show the currently pressed key and its label as a message in the command line
      -- disable the WhichKey popup for certain buf types and file types.
      -- Disabled by default for Telescope
      disable = {
        bt = {},
        ft = { "TelescopePrompt" },
      },
      spec = mappings,
    },
  }
end

M.setup = function()
  ---@type wk
  local which_key = require("which-key")
  local config = cfg.builtin.which_key

  which_key.setup(config.setup)

  if config.on_config_done then
    config.on_config_done(which_key)
  end
end

return M
