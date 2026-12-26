if vim.g.vscode then
  require("code")
else
  require("compatible").install()
  require("bootstrap"):init()
  require("config"):load()
  require("core.messages").setup()
  require("plugin-loader").load({ require("plugins"), cfg.plugins })
  require("core.theme").setup()
  local Log = require("core.log")
  Log:debug "Starting NeoVim"
  local commands = require("core.commands")
  commands.load(commands.defaults)
end

