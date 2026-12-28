-- JDTLS LSP provider configuration
-- Returns opts for nvim-lspconfig to launch the Java Language Server

local config = require("lsp.jdtls.config")
local lombok = require("lsp.jdtls.lombok")

-- Registered before the first Java buffer is read; on_attach is too late to
-- catch the initial BufReadPost. Keeping it here lets the JDTLS provider own
-- Java-specific autocmds rather than core/autocmds.lua.
local lsp_utils = require("lsp.utils")
require("lsp.jdtls.cursor").setup()
require("lsp.jdtls.copy").setup()
-- BufReadCmd for jdt:// URIs is a single global handler that picks its jdtls
-- client per URI; register it once before the first jump rather than rebinding
-- it from every client's on_attach.
require("lsp.jdtls.decompile").setup()

---Session-scoped settings. These do not depend on the project, so resolving them once
---is correct. Everything project-dependent (`-data`, `maven.userSettings`) is computed
---per client instead -- see `cmd` and `before_init` below.
---
---The split matters because this module is `require`d exactly once, from
---`lsp/manager.lua::resolve_config()` at startup. A project root captured here would
---freeze to whatever buffer happened to be open at startup, and every later Java
---project in the same session would inherit its workspace directory.
local session = (function()
    local runtimes   = config.get_sdkman_runtimes()
    local jdtls_root = config.get_root()

    local argv = {
        config.get_java_executable(runtimes),
        "-Declipse.application=org.eclipse.jdt.ls.core.id1",
        "-Dosgi.bundles.defaultStartLevel=4",
        "-Declipse.product=org.eclipse.jdt.ls.core.product",
        "-Dosgi.checkConfiguration=true",
        "-Dosgi.sharedConfiguration.area=" .. vim.fs.joinpath(jdtls_root, config.get_config_area_name()),
        "-Dosgi.sharedConfiguration.area.readOnly=true",
        "-Dosgi.configuration.cascaded=true",
        "-Djava.import.generatesMetadataFilesAtProjectRoot=false",
        "-Dlog.protocol=true",
        "-Dlog.level=ALL",
        "-Xms1g",
        "--add-modules=ALL-SYSTEM",
        "--add-opens", "java.base/java.util=ALL-UNNAMED",
        "--add-opens", "java.base/java.lang=ALL-UNNAMED",
    }

    local lombok_jar = lombok.ensure({ jdtls_root = jdtls_root })
    if lombok_jar then
        table.insert(argv, "-javaagent:" .. lombok_jar)
    end

    return {
        argv       = argv,
        runtimes   = runtimes,
        launcher   = vim.fn.glob(jdtls_root .. "/plugins/org.eclipse.equinox.launcher_*.jar"),
        config_dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "jdtls", "config"),
    }
end)()

---The project-dependent tail of the command line.
---@param project_root string|nil Root resolved per buffer by `vim.lsp.start`
---@return string[] args
local function project_args(project_root)
    return {
        "-jar", session.launcher,
        "-configuration", session.config_dir,
        "-data", config.get_workspace_dir(project_root),
    }
end

---Resolve `.mvn/maven.config` for this client's project and report the settings file.
---
---`settings` cannot be a function, so this runs as a hook. It has to be `before_init`
---rather than `on_init`: Neovim sends `workspace/didChangeConfiguration` before `on_init`
---runs, so a value set there would be too late for the server's first read.
---
---A missing file (or one without `--settings` / `-s`) is normal: JDT LS falls back to
---Maven defaults, so stay silent. When one resolves, show the concrete file at INFO.
---@param _ lsp.InitializeParams
---@param client_config vim.lsp.ClientConfig
local function apply_maven_settings(_, client_config)
    local project_root = client_config.root_dir
    local maven_settings = config.get_maven_settings(project_root)

    if maven_settings then
        vim.notify("[jdtls] Maven settings: " .. maven_settings, vim.log.levels.INFO)
    end

    -- Mutate in place: `client.settings` aliases this table, so assigning the field
    -- wholesale would leave the client pointed at the old one.
    client_config.settings.java.configuration.maven.userSettings = maven_settings

    -- `settings` alone reaches the server only in `workspace/didChangeConfiguration`,
    -- after `initialized` -- but m2e starts importing during `initialize`. Hand the
    -- same table to `initializationOptions` too, so the *first* import already sees
    -- the Maven settings. Without this it resolves against the default local
    -- repository, reports "Missing artifact" for every private dependency, and only
    -- the later re-import succeeds.
    client_config.init_options.settings = client_config.settings
end

-- Keep jdtls push diagnostics off unopened workspace files.
--
-- After a Maven project import, jdtls publishes diagnostics for every workspace
-- file that has problems -- thousands of notifications in a large repo.
-- Neovim's default publishDiagnostics handler calls vim.fn.bufadd() for each
-- URI, so every file becomes an unloaded buffer, and calls vim.diagnostic.set()
-- on the main loop for each one. The resulting burst blocks scheduled callbacks
-- long enough to stall unrelated UI work (Telescope pickers waiting on a
-- scheduled completion, for example) for seconds.
--
-- Only loaded buffers have visible diagnostics; jdtls republishes diagnostics
-- when a file is opened (textDocument/didOpen), so drop the notifications for
-- every other buffer before the default handler can create buffers for them.
---@param err lsp.ResponseError?
---@param params lsp.PublishDiagnosticsParams
---@param ctx lsp.HandlerContext
local function on_publish_diagnostics(err, params, ctx)
    local uri = params and params.uri
    if not uri then
        return
    end
    local bufnr = vim.fn.bufnr(vim.uri.to_fname(uri))
    if bufnr == -1 or not vim.api.nvim_buf_is_loaded(bufnr) then
        return
    end
    return vim.lsp.diagnostic.on_publish_diagnostics(err, params, ctx)
end

return {
    ---A function `cmd` is what makes `-data` per-project. `vim.lsp.start` resolves
    ---`root_dir` per buffer on a copy of the config and hands that same copy to this
    ---function, so `client_config.root_dir` is *this* client's project even though the
    ---stored config is static.
    cmd = function(dispatchers, client_config)
        local argv = vim.list_extend(vim.deepcopy(session.argv), project_args(client_config.root_dir))
        return vim.lsp.rpc.start(argv, dispatchers, {
            cwd      = client_config.cmd_cwd,
            env      = client_config.cmd_env,
            detached = client_config.detached,
        })
    end,

    ---`root_dir` takes precedence over `root_markers`; `find_project_root` keeps marker
    ---priority but handles nested Maven projects the outer reactor does not declare.
    ---
    ---Virtual `jdt://` buffers are decompiled by `lsp/jdtls/decompile.lua`, which
    ---attaches the answering jdtls client itself. `vim.fs.root` treats non-file
    ---URLs as `uv.cwd()`, so resolving a root for one here would start a second
    ---jdtls in the repository root (or wherever cwd is). Not calling `on_dir`
    ---declines activation for that buffer.
    root_dir = function(bufnr, on_dir)
        local name = vim.api.nvim_buf_get_name(bufnr)
        if vim.startswith(name, "jdt://") then
            return
        end
        on_dir(config.find_project_root(name))
    end,

    filetypes = { "java" },

    before_init = apply_maven_settings,

    ---jdtls sends `workspace/executeClientCommand` requests: `java.reloadBundles`
    ---when it starts, plus `editor.action.triggerParameterHints` and
    ---`java.action.organizeImports.chooseImports` from features we declare support
    ---for. With no handler Neovim answers MethodNotFound, which jdtls logs as an
    ---error on every start. There is no bundle manager or import-picker UI here, so
    ---an empty list is the honest answer: nothing to load, nothing chosen.
    handlers = {
        ["workspace/executeClientCommand"] = function()
            return {}
        end,
        -- jdtls publishes diagnostics for every workspace file after import;
        -- only forward ones for loaded buffers.
        ["textDocument/publishDiagnostics"] = on_publish_diagnostics,
    },

    on_attach = function(client, bufnr)
        require("lsp").common_on_attach(client, bufnr)
        -- JDT LS registers `textDocument/inlayHint` dynamically after initialize,
        -- so common_on_attach's supports_method check misses it.
        lsp_utils.enable_inlay_hints(bufnr)
        lsp_utils.setup_inlay_hints(bufnr)
        -- References searches over a large workspace can take over a second, so
        -- warm the shared cache when the cursor rests on an identifier.
        if client:supports_method("textDocument/references", bufnr) then
            require("lsp.cache").setup_position_prefetch(bufnr, "textDocument/references", {
                params = { context = cfg.lsp.references_context },
            })
        end
    end,

    settings = {
        java = {
            signatureHelp = { enabled = true },
            -- Neovim renders CodeLens as virt_lines above the declaration, splitting
            -- Javadoc/annotations from the method; use `gr` for references instead.
            referencesCodeLens = { enabled = false },
            -- Include dependency/JDK class files in searches, so workspace
            -- symbols can find classes inside jars. Trade-off: references on
            -- a JDK type such as `Map` can take ~12s and return thousands of
            -- jdt:// locations; lsp/utils.lua keeps them out of the picker
            -- until selected, and definitions decompile on demand.
            search = { scope = "all" },
            -- Keep JDT LS from trying to download sources for decompiled
            -- classes left in any search scope.
            references = { includeDecompiledSources = false },
            completion = {
                favoriteStaticMembers = {
                    "org.junit.Assert.*",
                    "org.junit.Assume.*",
                    "org.junit.jupiter.api.Assertions.*",
                    "org.junit.jupiter.api.Assumptions.*",
                    "org.junit.jupiter.api.DynamicContainer.*",
                    "org.junit.jupiter.api.DynamicTest.*",
                    "org.mockito.Mockito.*",
                    "org.mockito.ArgumentMatchers.*",
                },
                filteredTypes = {
                    "com.sun.*",
                    "io.micrometer.shaded.*",
                    "java.lang.*",
                    "java.util.*",
                    "sun.*",
                },
                importOrder = { "java", "javax", "com", "org" },
            },
            sources = {
                organizeImports = {
                    starThreshold = 9999,
                    staticStarThreshold = 9999,
                },
            },
            codeGeneration = {
                toString = {
                    template = "${object.className}{${member.name()}=${member.value}, ${otherMembers}}",
                },
                useBlocks = true,
            },
            configuration = {
                runtimes = session.runtimes,
                -- Filled in per project by `apply_maven_settings`.
                maven = {},
            },
            import = {
                gradle = {
                    -- Buildship's annotation-processor sync resolves configurations
                    -- in a Gradle tooling model builder, which Gradle 9 rejects
                    -- ("Resolution of the configuration ... was attempted without
                    -- an exclusive lock"), failing the whole Gradle import. This
                    -- only skips syncing AP configuration into the workspace.
                    annotationProcessing = { enabled = false },
                },
            },
            format = {
                enabled = true,
            },
            -- JDT LS defaults only literal parameter names on; enable the rest too.
            -- `<leader>lh` toggles hints per buffer.
            inlayHints = {
                parameterNames = { enabled = "all" },
                variableTypes = { enabled = true },
                parameterTypes = { enabled = true },
                formatParameters = { enabled = true },
            },
        },
    },

    init_options = {
        bundles = {},
        -- Leave the client-extension prompt/advanced capabilities disabled
        -- (advancedExtractRefactoringSupport, advancedGenerateAccessorsSupport,
        -- advancedIntroduceParameterRefactoringSupport, extractInterfaceSupport,
        -- inferSelectionSupport, moveRefactoringSupport, and all *PromptSupport
        -- keys including overrideMethodsPromptSupport). They make jdtls return
        -- commands such as java.action.applyRefactoringCommand,
        -- java.action.overrideMethodsPrompt and
        -- java.action.generateAccessorsPrompt, which only vscode-java
        -- implements. Neovim has no handlers for them, so selecting such an
        -- action fails with "does not support command ... may require a client
        -- extension". With them off jdtls falls back to ordinary CodeActions
        -- carrying edits where available (extract refactorings, getters and
        -- setters) and omits prompt-only actions.
        extendedClientCapabilities = {
            actionableRuntimeNotificationSupport = true,
            advancedOrganizeImportsSupport = true,
            classFileContentsSupport = true,
            clientDocumentSymbolProvider = false,
            clientHoverProvider = false,
            executeClientCommandSupport = true,
            gradleChecksumWrapperPromptSupport = true,
            onCompletionItemSelectedCommand = 'editor.action.triggerParameterHints',
        },
    },
}
