local M = {}
local Log = require("core.log")

function M.config()
  cfg.builtin.nvimtree = {
    active = true,
    on_config_done = nil,
    setup = {
      experimental = {},
      auto_reload_on_write = false,
      disable_netrw = false,
      hijack_cursor = false,
      hijack_netrw = true,
      hijack_unnamed_buffer_when_opening = false,
      sort = {
        sorter = "name",
        folders_first = true,
        files_first = false,
      },
      root_dirs = {},
      prefer_startup_root = false,
      sync_root_with_cwd = true,
      reload_on_bufenter = false,
      respect_buf_cwd = false,
      on_attach = "default",
      select_prompts = false,
      view = {
        adaptive_size = false,
        centralize_selection = true,
        -- Grow with grouped/long names up to a sensible cap; full_name shows the
        -- rest in a floating line when the cursor lands on an overflowing node.
        width = { min = 30, max = 50, padding = 1 },
        cursorline = true,
        debounce_delay = 15,
        side = "left",
        preserve_window_proportions = false,
        number = false,
        relativenumber = false,
        signcolumn = "yes",
        float = {
          enable = false,
          quit_on_focus_loss = true,
          open_win_config = {
            relative = "editor",
            border = "rounded",
            width = 30,
            height = 30,
            row = 1,
            col = 1,
          },
        },
      },
      renderer = {
        add_trailing = false,
        -- Compress single-child chains such as src/main/java/com/.../package
        -- into one row; otherwise deep Java packages consume the sidebar width.
        group_empty = true,
        highlight_git = "name",
        highlight_opened_files = "none",
        root_folder_label = ":t",
        full_name = true,
        indent_width = 2,
        special_files = { "Cargo.toml", "Makefile", "README.md", "readme.md" },
        symlink_destination = true,
        highlight_diagnostics = "none",
        highlight_modified = "none",
        highlight_bookmarks = "none",
        highlight_clipboard = "name",
        indent_markers = {
          enable = false,
          inline_arrows = true,
          icons = {
            corner = "└",
            edge = "│",
            item = "│",
            bottom = "─",
            none = " ",
          },
        },
        icons = {
          webdev_colors = cfg.use_icons,

          web_devicons = {
            file = {
              enable = cfg.use_icons,
              color = cfg.use_icons,
            },
            folder = {
              enable = false,
              color = cfg.use_icons,
            },
          },
          git_placement = "before",
          padding = " ",
          symlink_arrow = " ➛ ",
          modified_placement = "after",
          diagnostics_placement = "signcolumn",
          bookmarks_placement = "signcolumn",
          show = {
            file = cfg.use_icons,
            folder = cfg.use_icons,
            folder_arrow = cfg.use_icons,
            git = cfg.use_icons,
            modified = cfg.use_icons,
            diagnostics = cfg.use_icons,
            bookmarks = cfg.use_icons,
          },
          glyphs = {
            default = cfg.icons.ui.Text,
            symlink = cfg.icons.ui.FileSymlink,
            bookmark = cfg.icons.ui.BookMark,
            modified = cfg.icons.ui.Circle,
            folder = {
              arrow_closed = cfg.icons.ui.TriangleShortArrowRight,
              arrow_open = cfg.icons.ui.TriangleShortArrowDown,
              default = cfg.icons.ui.Folder,
              open = cfg.icons.ui.FolderOpen,
              empty = cfg.icons.ui.EmptyFolder,
              empty_open = cfg.icons.ui.EmptyFolderOpen,
              symlink = cfg.icons.ui.FolderSymlink,
              symlink_open = cfg.icons.ui.FolderOpen,
            },
            git = {
              unstaged = cfg.icons.git.FileUnstaged,
              staged = cfg.icons.git.FileStaged,
              unmerged = cfg.icons.git.FileUnmerged,
              renamed = cfg.icons.git.FileRenamed,
              untracked = cfg.icons.git.FileUntracked,
              deleted = cfg.icons.git.FileDeleted,
              ignored = cfg.icons.git.FileIgnored,
            },
          },
        },
      },
      hijack_directories = {
        enable = false,
        auto_open = true,
      },
      update_focused_file = {
        enable = true,
        update_root = {
          enable = true,
          ignore_list = {},
        },
        exclude = false,
      },
      diagnostics = {
        enable = cfg.use_icons,
        show_on_dirs = false,
        show_on_open_dirs = true,
        debounce_delay = 50,
        severity = {
          min = vim.diagnostic.severity.HINT,
          max = vim.diagnostic.severity.ERROR,
        },
        icons = {
          hint = cfg.icons.diagnostics.BoldHint,
          info = cfg.icons.diagnostics.BoldInformation,
          warning = cfg.icons.diagnostics.BoldWarning,
          error = cfg.icons.diagnostics.BoldError,
        },
      },
      filters = {
        enable = true,
        dotfiles = false,
        git_clean = false,
        git_ignored = false,
        no_bookmark = false,
        no_buffer = false,
        custom = { "node_modules", "\\.cache" },
        exclude = {},
      },
      filesystem_watchers = {
        enable = true,
        debounce_delay = 50,
        ignore_dirs = {},
      },
      git = {
        enable = true,
        show_on_dirs = true,
        show_on_open_dirs = true,
        disable_for_dirs = {},
        timeout = 400,
        cygwin_support = false,
      },
      actions = {
        use_system_clipboard = true,
        change_dir = {
          enable = true,
          global = false,
          restrict_above_cwd = false,
        },
        expand_all = {
          max_folder_discovery = 300,
          exclude = {},
        },
        file_popup = {
          open_win_config = {
            col = 1,
            row = 1,
            relative = "cursor",
            border = "shadow",
            style = "minimal",
          },
        },
        open_file = {
          quit_on_open = false,
          eject = true,
          resize_window = false,
          window_picker = {
            enable = true,
            picker = "default",
            chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890",
            exclude = {
              filetype = { "notify", "lazy", "qf", "diff", "fugitive", "fugitiveblame" },
              buftype = { "nofile", "terminal", "help" },
            },
          },
        },
        remove_file = {
          close_window = true,
        },
      },
      trash = {
        cmd = "gio trash",
      },
      live_filter = {
        prefix = "[FILTER]: ",
        always_show_folders = true,
      },
      tab = {
        sync = {
          open = false,
          close = false,
          ignore = {},
        },
      },
      notify = {
        threshold = vim.log.levels.INFO,
        absolute_path = true,
      },
      ui = {
        confirm = {
          remove = true,
          trash = true,
          default_yes = false,
        },
      },
      modified = {
        enable = false,
        show_on_dirs = true,
        show_on_open_dirs = true,
      },
      help = {
        sort_by = "key",
      },
      log = {
        enable = false,
        truncate = false,
        types = {
          all = false,
          config = false,
          copy_paste = false,
          dev = false,
          diagnostics = false,
          git = false,
          profile = false,
          watcher = false,
        },
      },
    },
  }
end

function M.start_telescope(telescope_mode)
  local node = require("nvim-tree.lib").get_node_at_cursor()
  local abspath = node.link_to or node.absolute_path
  local is_folder = node.open ~= nil
  local basedir = is_folder and abspath or vim.fn.fnamemodify(abspath, ":h")
  require("telescope.builtin")[telescope_mode] {
    cwd = basedir,
  }
end

local function on_attach(bufnr)
  local api = require("nvim-tree.api")

  local function telescope_find_files(_)
    require("core.nvimtree").start_telescope "find_files"
  end

  local function telescope_live_grep(_)
    require("core.nvimtree").start_telescope "live_grep"
  end

  local function opts(desc)
    return { desc = "nvim-tree: " .. desc, buffer = bufnr, noremap = true, silent = true, nowait = true }
  end

  -- NvimTree treats opening the root row like entering `..`, which moves the tree
  -- root above the project. Keep the project root fixed: ignore open on the root
  -- row, while the default `-` mapping remains available for an explicit cd-up.
  local function open_node()
    local node = api.tree.get_node_under_cursor()
    if node and node.name == ".." then
      return
    end
    api.node.open.edit()
  end

  api.config.mappings.default_on_attach(bufnr)

  local useful_keys = {
    ["l"] = { open_node, opts "Open" },
    ["o"] = { open_node, opts "Open" },
    ["<CR>"] = { open_node, opts "Open" },
    ["v"] = { api.node.open.vertical, opts "Open: Vertical Split" },
    ["h"] = { api.node.navigate.parent_close, opts "Close Directory" },
    ["C"] = { api.tree.change_root_to_node, opts "CD" },
    ["gtg"] = { telescope_live_grep, opts "Telescope Live Grep" },
    ["gtf"] = { telescope_find_files, opts "Telescope Find File" },
  }

  require("keymappings").load_mode("n", useful_keys)
end

function M.setup()
  local status_ok, nvim_tree = pcall(require, "nvim-tree")

  if not status_ok then
    Log:error "Failed to load nvim-tree"
    return
  end

  -- Implicitly update nvim-tree when project module is active
  if cfg.builtin.project.active then
    cfg.builtin.nvimtree.setup.respect_buf_cwd = true
    cfg.builtin.nvimtree.setup.update_cwd = true
    cfg.builtin.nvimtree.setup.update_focused_file.enable = true
    cfg.builtin.nvimtree.setup.update_focused_file.update_cwd = true
  end

  -- Add useful keymaps
  if cfg.builtin.nvimtree.setup.on_attach == "default" then
    cfg.builtin.nvimtree.setup.on_attach = on_attach
  end

  nvim_tree.setup(cfg.builtin.nvimtree.setup)

  if cfg.builtin.nvimtree.on_config_done then
    cfg.builtin.nvimtree.on_config_done(nvim_tree)
  end
end

return M
