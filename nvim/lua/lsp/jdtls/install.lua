---Installs a pinned jdtls milestone release when it is missing.
---
---Used when `cfg.lsp.jdtls.version` is set; without a pin jdtls stays with
---Mason. Pin to 1.63.0 to avoid Mason's 1.64.0 package, whose snapshot URL
---returns 404 and whose execution environments map Java 8 to compact3
---(m2e-core#2273).

local config = require("lsp.jdtls.config")

local M = {}

local MILESTONES_URL = "https://download.eclipse.org/jdtls/milestones/"

local installing = false

---Install jdtls milestone `version` into `config.pinned_root(version)` if absent.
---@param version string Milestone version, e.g. "1.63.0"
---@param done fun(ok: boolean, err?: string)
function M.install(version, done)
    if installing then
        done(false, "installation already in progress")
        return
    end
    if not config.is_valid_version(version) then
        done(false, "invalid jdtls version: " .. tostring(version))
        return
    end

    local root = config.pinned_root(version)
    if config.is_installed(root) then
        done(true)
        return
    end
    for _, exe in ipairs({ "curl", "tar" }) do
        if vim.fn.executable(exe) == 0 then
            done(false, "requires `" .. exe .. "` on PATH")
            return
        end
    end
    if vim.fn.isdirectory(root) == 1 then
        done(false, root .. " exists but is incomplete; remove it and restart")
        return
    end

    local parent = vim.fs.dirname(root)
    vim.fn.mkdir(parent, "p")

    local tar_path = vim.fn.tempname() .. ".tar.gz"
    local staging = vim.fs.joinpath(parent, ".jdtls-" .. version .. "-staging-" .. vim.fn.getpid())
    if vim.fn.isdirectory(staging) == 1 then
        vim.fn.delete(staging, "rf")
    end
    vim.fn.mkdir(staging, "p")

    installing = true
    local finished = false

    local function finish(ok, err)
        if finished then
            return
        end
        finished = true
        installing = false
        os.remove(tar_path)
        -- After a successful rename staging no longer exists; delete is a no-op.
        vim.fn.delete(staging, "rf")
        done(ok, err)
    end

    local base_url = MILESTONES_URL .. version
    vim.system(
        { "curl", "-fsSL", "--connect-timeout", "15", "--max-time", "30", base_url .. "/latest.txt" },
        { text = true },
        function(res)
            vim.schedule(function()
                if res.code ~= 0 then
                    finish(
                        false,
                        string.format("milestone lookup failed (curl exit %d): %s", res.code, vim.trim(res.stderr or ""))
                    )
                    return
                end
                local filename = vim.trim((res.stdout or ""):match("^%s*([^\r\n]+)") or "")
                if not filename:match("^[%w%._%-]+%.tar%.gz$") then
                    finish(false, "unexpected milestone filename: " .. filename)
                    return
                end
                local url = base_url .. "/" .. filename

                vim.system({
                    "curl",
                    "-fsSL",
                    "--retry",
                    "3",
                    "--connect-timeout",
                    "15",
                    "--speed-limit",
                    "1024",
                    "--speed-time",
                    "30",
                    "-o",
                    tar_path,
                    url,
                }, { text = true }, function(download)
                    vim.schedule(function()
                        if download.code ~= 0 then
                            finish(
                                false,
                                string.format(
                                    "download failed (curl exit %d): %s",
                                    download.code,
                                    vim.trim(download.stderr or "")
                                )
                            )
                            return
                        end

                        vim.system({ "tar", "-xzf", tar_path, "-C", staging }, { text = true }, function(extract)
                            vim.schedule(function()
                                if extract.code ~= 0 then
                                    finish(
                                        false,
                                        string.format(
                                            "extract failed (tar exit %d): %s",
                                            extract.code,
                                            vim.trim(extract.stderr or "")
                                        )
                                    )
                                    return
                                end
                                if not config.is_installed(staging) then
                                    finish(false, "extracted archive is incomplete")
                                    return
                                end

                                local jdtls_bin = vim.fs.joinpath(staging, "bin", "jdtls")
                                if vim.uv.fs_chmod(jdtls_bin, 493) == nil then
                                    finish(false, "could not make bin/jdtls executable")
                                    return
                                end

                                local renamed, rename_err = vim.uv.fs_rename(staging, root)
                                if not renamed then
                                    finish(false, "could not move install into place: " .. tostring(rename_err))
                                    return
                                end
                                finish(true)
                            end)
                        end)
                    end)
                end)
            end)
        end
    )
end

return M
