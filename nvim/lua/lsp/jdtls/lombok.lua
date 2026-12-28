local M = {}

-- Fallback if Maven Central metadata cannot be reached.
M.FALLBACK_VERSION = "1.18.48"
M.METADATA_URL = "https://repo1.maven.org/maven2/org/projectlombok/lombok/maven-metadata.xml"
M.DOWNLOAD_URL = "https://repo1.maven.org/maven2/org/projectlombok/lombok/%s/lombok-%s.jar"
M.EDGE_URL = "https://projectlombok.org/lombok-edge.jar"

local CACHE_TTL = 24 * 60 * 60
local CACHE_FILE = ".latest-version"

---@param version any
---@return string
function M.normalize_version(version)
    if type(version) ~= "string" then
        return "latest"
    end
    version = vim.trim(version)
    if version == "" or version == "latest" then
        return "latest"
    end
    if version == "nightly" or version:match("^%d+%.%d+%.%d+$") then
        return version
    end
    return "latest"
end

---@param root string
local function ensure_dir(root)
    if vim.fn.isdirectory(root) == 0 then
        vim.fn.mkdir(root, "p")
    end
end

---@param jar_path string
---@return boolean
local function is_valid_jar(jar_path)
    if vim.fn.filereadable(jar_path) ~= 1 or vim.fn.getfsize(jar_path) <= 0 then
        return false
    end
    -- A killed download leaves a truncated zip that still has a non-zero size.
    if vim.fn.executable("unzip") == 1 then
        local result = vim.system({ "unzip", "-tqq", jar_path }, { text = true }):wait()
        return result.code == 0
    end
    return true
end

---@param paths string[]
---@return string|nil
local function pick_first_valid(paths)
    for _, path in ipairs(paths) do
        if is_valid_jar(path) then
            return path
        end
    end
    return nil
end

---@param jdtls_root string
---@param lombok_dir string
---@return string|nil
local function find_existing_jar(jdtls_root, lombok_dir)
    local root_lombok_jar = vim.fs.joinpath(jdtls_root, "lombok.jar")
    local direct_hit = pick_first_valid({ root_lombok_jar })
    if direct_hit then
        return direct_hit
    end

    local matches = vim.fn.glob(vim.fs.joinpath(lombok_dir, "lombok*.jar"), false, true)
    table.sort(matches)
    return pick_first_valid(matches)
end

---@param url string
---@return string[]
local function fetch_command(url)
    if vim.fn.executable("curl") == 1 then
        return { "curl", "-fsSL", "--connect-timeout", "5", "--max-time", "10", url }
    end
    return { "wget", "-qO-", url }
end

---@return string|nil
local function fetch_latest_version()
    if vim.fn.executable("curl") == 0 and vim.fn.executable("wget") == 0 then
        return nil
    end
    local result = vim.system(fetch_command(M.METADATA_URL), { text = true }):wait()
    if result.code ~= 0 then
        return nil
    end
    local stdout = result.stdout or ""
    local version = stdout:match("<release>%s*([^<%s]+)%s*</release>")
        or stdout:match("<latest>%s*([^<%s]+)%s*</latest>")
    if version and version:match("^%d+%.%d+%.%d+$") then
        return version
    end
    return nil
end

---@param lombok_dir string
---@return string|nil version
---@return number|nil timestamp
local function read_latest_cache(lombok_dir)
    local path = vim.fs.joinpath(lombok_dir, CACHE_FILE)
    local f = io.open(path, "r")
    if not f then
        return nil, nil
    end
    local line = f:read("*l") or ""
    f:close()
    local version, timestamp = line:match("^(%S+)%s+(%d+)$")
    if version and version:match("^%d+%.%d+%.%d+$") then
        return version, tonumber(timestamp)
    end
    return nil, nil
end

---@param lombok_dir string
---@param version string
local function write_latest_cache(lombok_dir, version)
    ensure_dir(lombok_dir)
    local f = io.open(vim.fs.joinpath(lombok_dir, CACHE_FILE), "w")
    if f then
        f:write(version .. " " .. os.time() .. "\n")
        f:close()
    end
end

---@param lombok_dir string
---@return string|nil version
local function resolve_latest_version(lombok_dir)
    local cached, timestamp = read_latest_cache(lombok_dir)
    if cached and timestamp and os.time() - timestamp < CACHE_TTL then
        return cached
    end
    local fetched = fetch_latest_version()
    if fetched then
        write_latest_cache(lombok_dir, fetched)
        return fetched
    end
    -- Offline or metadata request failed: keep using the last known version.
    return cached
end

---@param url string
---@param out string
---@return boolean
local function download_with(url, out)
    local cmd
    if vim.fn.executable("curl") == 1 then
        cmd = { "curl", "-fsSL", "--connect-timeout", "15", "--max-time", "120", url, "-o", out }
    elseif vim.fn.executable("wget") == 1 then
        cmd = { "wget", "-q", "-O", out, url }
    else
        return false
    end

    -- Download beside the target and rename only once complete, so an interrupted
    -- download never leaves a partial jar at `out` for is_valid_jar to pick up.
    local part = out .. ".part"
    for i, arg in ipairs(cmd) do
        if arg == out then
            cmd[i] = part
        end
    end

    local result = vim.system(cmd, { text = true }):wait()
    if result.code == 0 and is_valid_jar(part) and vim.uv.fs_rename(part, out) then
        return true
    end
    os.remove(part)
    return false
end

---@param spec string
---@param lombok_dir string
---@return string|nil jar_path
---@return string url
local function download_version(spec, lombok_dir)
    local jar_name = spec == "nightly" and "lombok-nightly.jar" or ("lombok-%s.jar"):format(spec)
    local jar_path = vim.fs.joinpath(lombok_dir, jar_name)
    if is_valid_jar(jar_path) then
        return jar_path, ""
    end
    ensure_dir(lombok_dir)
    local url = spec == "nightly" and M.EDGE_URL or M.DOWNLOAD_URL:format(spec, spec)
    if download_with(url, jar_path) then
        return jar_path, url
    end
    return nil, url
end

---@param opts? {jdtls_root?: string, version?: string}
---@return string|nil jar_path
function M.ensure(opts)
    opts = opts or {}
    local jdtls_root = opts.jdtls_root or require("lsp.jdtls.config").get_root()
    local lombok_dir = vim.fs.joinpath(jdtls_root, "lombok")

    local raw_version = opts.version
    if raw_version == nil then
        local entry = cfg.lsp and cfg.lsp.jdtls
        raw_version = type(entry) == "table" and entry.lombok_version or nil
    end
    local spec = M.normalize_version(raw_version)

    if spec == "latest" then
        local version = resolve_latest_version(lombok_dir)
        if version then
            local jar, url = download_version(version, lombok_dir)
            if jar then
                return jar
            end
            local existing = find_existing_jar(jdtls_root, lombok_dir)
            if existing then
                vim.notify(
                    string.format(
                        "[jdtls] Failed to download lombok %s from %s; using %s",
                        version,
                        url,
                        existing
                    ),
                    vim.log.levels.WARN
                )
                return existing
            end
            vim.notify("[jdtls] Failed to download lombok from " .. url, vim.log.levels.WARN)
            return nil
        end

        -- Metadata unavailable: reuse whatever is already installed, else try
        -- the known fallback version.
        local existing = find_existing_jar(jdtls_root, lombok_dir)
        if existing then
            return existing
        end
        local jar, url = download_version(M.FALLBACK_VERSION, lombok_dir)
        if jar then
            return jar
        end
        vim.notify("[jdtls] Failed to download lombok from " .. url, vim.log.levels.WARN)
        return nil
    end

    local jar, url = download_version(spec, lombok_dir)
    if jar then
        return jar
    end
    vim.notify("[jdtls] Failed to download lombok from " .. url, vim.log.levels.WARN)
    return nil
end

return M
