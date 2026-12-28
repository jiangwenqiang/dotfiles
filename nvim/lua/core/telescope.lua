local M = {}

---@alias telescope_themes
---| "cursor"   # see `telescope.themes.get_cursor()`
---| "dropdown" # see `telescope.themes.get_dropdown()`
---| "ivy"      # see `telescope.themes.get_ivy()`
---| "center"   # retain the default telescope theme

function M.config()
  local actions = require("utils.modules").require_on_exported_call "telescope.actions"
  cfg.builtin.telescope = {
    ---@usage disable telescope completely [not recommended]
    active = true,
    on_config_done = nil,
    theme = "dropdown", ---@type telescope_themes
    defaults = {
      prompt_prefix = cfg.icons.ui.Telescope .. " ",
      selection_caret = cfg.icons.ui.Forward .. " ",
      entry_prefix = "  ",
      initial_mode = "insert",
      selection_strategy = "reset",
      sorting_strategy = nil,
      -- The dropdown theme uses the "center" layout, which centers only the
      -- prompt/results block and pins the preview to the screen edge. Horizontal
      -- centers the whole popup on screen. Size it as a share of the screen
      -- instead of the theme's fixed 80x15.
      layout_strategy = "horizontal",
      layout_config = {
        prompt_position = "bottom",
        width = function(_, max_columns)
          return math.min(math.floor(max_columns * 0.8), 160)
        end,
        height = function(_, _, max_lines)
          return math.min(math.floor(max_lines * 0.75), 36)
        end,
      },
      vimgrep_arguments = {
        "rg",
        "--color=never",
        "--no-heading",
        "--with-filename",
        "--line-number",
        "--column",
        "--smart-case",
        "--hidden",
        "--glob=!.git/",
      },
      ---@usage Mappings are fully customizable. Many familiar mapping patterns are setup as defaults.
      mappings = {
        i = {
          ["<C-n>"] = actions.move_selection_next,
          ["<C-p>"] = actions.move_selection_previous,
          ["<C-c>"] = actions.close,
          ["<C-j>"] = actions.cycle_history_next,
          ["<C-k>"] = actions.cycle_history_prev,
          ["<C-q>"] = function(...)
            actions.smart_send_to_qflist(...)
            actions.open_qflist(...)
          end,
          ["<CR>"] = actions.select_default,
        },
        n = {
          ["<C-n>"] = actions.move_selection_next,
          ["<C-p>"] = actions.move_selection_previous,
          ["<C-q>"] = function(...)
            actions.smart_send_to_qflist(...)
            actions.open_qflist(...)
          end,
        },
      },
      file_ignore_patterns = {},
      path_display = { truncate = 3 },
      winblend = 0,
      border = {},
      borderchars = nil,
      color_devicons = true,
      set_env = { ["COLORTERM"] = "truecolor" }, -- default = nil,
    },
    pickers = {
      find_files = {
        hidden = true,
      },
      live_grep = {
        --@usage don't include the filename in the search results
        only_sort_text = true,
      },
      grep_string = {
        only_sort_text = true,
      },
      buffers = {
        initial_mode = "normal",
        mappings = {
          i = {
            ["<C-d>"] = actions.delete_buffer,
          },
          n = {
            ["dd"] = actions.delete_buffer,
          },
        },
      },
      planets = {
        show_pluto = true,
        show_moon = true,
      },
      git_files = {
        hidden = true,
        show_untracked = true,
      },
      colorscheme = {
        enable_preview = true,
      },
    },
    extensions = {
      fzf = {
        fuzzy = true, -- false will only do exact matching
        override_generic_sorter = true, -- override the generic sorter
        override_file_sorter = true, -- override the file sorter
        case_mode = "smart_case", -- or "ignore_case" or "respect_case"
      },
    },
  }
end

function M.setup()
  local previewers = require("telescope.previewers")
  local sorters = require("telescope.sorters")

  cfg.builtin.telescope = vim.tbl_extend("keep", {
    file_previewer = previewers.vim_buffer_cat.new,
    grep_previewer = previewers.vim_buffer_vimgrep.new,
    qflist_previewer = previewers.vim_buffer_qflist.new,
    file_sorter = sorters.get_fuzzy_file,
    generic_sorter = sorters.get_generic_fuzzy_sorter,
  }, cfg.builtin.telescope)

  local telescope = require("telescope")

  local theme = require("telescope.themes")["get_" .. (cfg.builtin.telescope.theme or "")]
  if theme then
    cfg.builtin.telescope.defaults = theme(cfg.builtin.telescope.defaults)
  end

  telescope.setup(cfg.builtin.telescope)

  if cfg.builtin.project.active then
    pcall(function()
      require("telescope").load_extension "projects"
    end)
  end

  if cfg.builtin.telescope.on_config_done then
    cfg.builtin.telescope.on_config_done(telescope)
  end

  if cfg.builtin.telescope.extensions and cfg.builtin.telescope.extensions.fzf then
    pcall(function()
      require("telescope").load_extension "fzf"
    end)
  end
end

-- Custom finders. Everything Telescope-related is required inside the functions
-- so loading this module at startup does not pull the plugin in early.

local function config_picker(title, picker, opts)
  opts = opts or {}
  local themes = require("telescope.themes")
  local theme_opts = themes.get_ivy {
    sorting_strategy = "ascending",
    layout_strategy = "bottom_pane",
    prompt_prefix = ">> ",
    prompt_title = title,
    cwd = get_runtime_dir(),
    search_dirs = { get_base_dir() },
  }
  opts = vim.tbl_deep_extend("force", theme_opts, opts)
  picker(opts)
end

function M.find_config_files(opts)
  config_picker("~ Neovimfiles ~", require("telescope.builtin").find_files, opts)
end

function M.grep_config_files(opts)
  config_picker("~ search Neovim~", require("telescope.builtin").live_grep, opts)
end

local copy_to_clipboard_action = function(prompt_bufnr)
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local entry = action_state.get_selected_entry()
  local version = entry.value
  vim.fn.setreg("+", version)
  vim.fn.setreg('"', version)
  vim.notify("Copied " .. version .. " to clipboard", vim.log.levels.INFO)
  actions.close(prompt_bufnr)
end

function M.view_config_changelog()
  local actions = require("telescope.actions")
  local finders = require("telescope.finders")
  local make_entry = require("telescope.make_entry")
  local pickers = require("telescope.pickers")
  local previewers = require("telescope.previewers")
  local sorters = require("telescope.sorters")
  local themes = require("telescope.themes")

  local opts = themes.get_ivy {
    cwd = get_base_dir(),
  }
  opts.entry_maker = make_entry.gen_from_git_commits(opts)

  pickers
    .new(opts, {
      prompt_title = "~ NeovimChangelog ~",

      finder = finders.new_oneshot_job(
        vim.iter({
          "git",
          "log",
          "--pretty=oneline",
          "--abbrev-commit",
        }):flatten():totable(),
        opts
      ),
      previewer = {
        previewers.git_commit_diff_as_was.new(opts),
      },

      --TODO: consider opening a diff view when pressing enter
      attach_mappings = function(_, map)
        map("i", "<enter>", copy_to_clipboard_action)
        map("n", "<enter>", copy_to_clipboard_action)
        map("i", "<esc>", actions.close)
        map("n", "<esc>", actions.close)
        map("n", "q", actions.close)
        return true
      end,
      sorter = sorters.generic_sorter,
    })
    :find()
end

-- Smartly opens either git_files or find_files, depending on whether the working directory is
-- contained in a Git repo.
function M.find_project_files(opts)
  opts = opts or {}
  local builtin = require("telescope.builtin")
  local ok = pcall(builtin.git_files, opts)

  if not ok then
    builtin.find_files(opts)
  end
end

return M
