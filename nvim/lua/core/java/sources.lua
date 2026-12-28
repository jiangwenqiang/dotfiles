-- Project roots, .java scanning, parsed metadata cache and content search.
-- All filesystem/process access goes through M.runtime so tests can inject fakes.

local parser = require("core.java.parser")
local coordinates = require("core.java.coordinates")

local M = {}

local STALE_TTL = 15
local SCAN_TIMEOUT_MS = 5000
local PARSE_CACHE_MAX = 500
local PROJECT_MARKERS = {
  ".git",
  "pom.xml",
  "build.gradle",
  "build.gradle.kts",
  "settings.gradle",
  "settings.gradle.kts",
}

local function default_stat(path)
  local st = vim.uv.fs_stat(path)
  return st
end

local function default_read_file(path, max_bytes)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data
  if type(max_bytes) == "number" and max_bytes >= 0 then
    data = f:read(max_bytes + 1) or ""
  else
    data = f:read("*a")
  end
  f:close()
  return data
end

local function default_make_timer(fn, ms)
  local timer = vim.uv.new_timer()
  if not timer then
    return nil
  end
  timer:start(ms, 0, function()
    vim.schedule(fn)
  end)
  return timer
end

local function default_clear_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

local function default_run(cmd, options, callback)
  local ok, res = pcall(vim.system, cmd, options, callback)
  if not ok then
    callback({ code = 127, signal = 0, stdout = "", stderr = tostring(res) })
  end
end

local function default_jdtls_roots()
  local out = {}
  local ok, clients = pcall(vim.lsp.get_clients)
  if not ok then
    return out
  end
  for _, client in ipairs(clients) do
    local name = tostring(client.name or "")
    if client.root_dir and name:find("jdtls", 1, true) then
      out[#out + 1] = client.root_dir
    end
  end
  return out
end

M.runtime = {
  run = default_run,
  stat = default_stat,
  read_file = default_read_file,
  fs_dir = function(path, opts)
    return vim.fs.dir(path, opts)
  end,
  now = os.time,
  schedule = function(fn)
    vim.schedule(fn)
  end,
  make_timer = default_make_timer,
  clear_timer = default_clear_timer,
  cwd = function()
    return vim.fn.getcwd()
  end,
  buffer_name = function(bufnr)
    return vim.api.nvim_buf_get_name(bufnr or 0)
  end,
  jdtls_roots = default_jdtls_roots,
  notify = function(msg, level)
    vim.notify(msg, level or vim.log.levels.INFO)
  end,
}

M.file_cache = {}
M.parse_cache = {}
M.parse_cache_order = {}

function M.reset()
  M.file_cache = {}
  M.parse_cache = {}
  M.parse_cache_order = {}
end

function M.get_runtime(opts)
  if opts and opts.runtime then
    local d = {}
    for k, v in pairs(M.runtime) do
      d[k] = v
    end
    for k, v in pairs(opts.runtime) do
      d[k] = v
    end
    return d
  end
  return M.runtime
end

-- ---------------------------------------------------------------------------
-- Path and root helpers

local function normalize_path(p)
  if not p or p == "" then
    return p
  end
  p = p:gsub("\\", "/")
  local abs = p:sub(1, 1) == "/"
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == "." then
      -- skip
    elseif seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        table.remove(parts)
      elseif not abs then
        parts[#parts + 1] = ".."
      end
    else
      parts[#parts + 1] = seg
    end
  end
  local out = table.concat(parts, "/")
  if abs then
    return "/" .. out
  end
  return out
end

function M.normalize_path(p)
  return normalize_path(p)
end

local function is_under(child, parent)
  if child == parent then
    return true
  end
  if parent == "/" then
    return child:sub(1, 1) == "/" and child ~= "/"
  end
  return child:sub(1, #parent + 1) == parent .. "/"
end

local function dirname(path)
  local p = normalize_path(path)
  if not p or p == "" or p == "/" then
    return "/"
  end
  local d = p:match("^(.*)/[^/]*$")
  if not d or d == "" then
    return "/"
  end
  return d
end

local function walk_up_for_root(start_dir, runtime)
  local dir = normalize_path(start_dir)
  if not dir or dir == "" then
    return nil
  end
  local cur = dir
  local found = nil
  while true do
    for _, marker in ipairs(PROJECT_MARKERS) do
      local p = (cur == "/" and "" or cur) .. "/" .. marker
      if runtime.stat(p) ~= nil then
        -- Keep climbing: a Maven/Gradle module has its own build marker, but
        -- resolving across sibling modules requires the enclosing repo root.
        found = cur
        break
      end
    end
    if cur == "/" then
      break
    end
    local parent = dirname(cur)
    if parent == cur then
      break
    end
    cur = parent
  end
  return found or dir
end

local function root_for_path(path, runtime)
  local abs = normalize_path(path)
  if not abs or abs == "" then
    return abs
  end
  local start_dir = dirname(abs)
  return walk_up_for_root(start_dir, runtime) or start_dir
end

---Resolve a single file path to its highest-marker project root.
function M.get_root_for_path(path, opts)
  local runtime = M.get_runtime(opts)
  return root_for_path(path, runtime)
end

---Return ordered, normalized, deduplicated project roots.
function M.get_roots(opts)
  opts = opts or {}
  local runtime = M.get_runtime(opts)
  local bufnr = opts.bufnr or 0
  local buf_name = runtime.buffer_name(bufnr)
  local cwd = normalize_path(runtime.cwd())
  local buf_root = nil
  if buf_name and buf_name ~= "" then
    local abs_buf = buf_name
    if abs_buf:sub(1, 1) ~= "/" then
      abs_buf = cwd .. "/" .. abs_buf
    end
    local bdir = dirname(abs_buf)
    buf_root = root_for_path(abs_buf, runtime) or bdir
  else
    buf_root = cwd
  end

  local candidates = {}
  if buf_root and buf_root ~= "" then
    candidates[#candidates + 1] = buf_root
  end
  for _, r in ipairs(runtime.jdtls_roots() or {}) do
    if r and r ~= "" then
      candidates[#candidates + 1] = normalize_path(r)
    end
  end
  if cwd and cwd ~= "" then
    candidates[#candidates + 1] = cwd
  end

  local unique = {}
  local seen = {}
  for _, r in ipairs(candidates) do
    r = normalize_path(r)
    if r and r ~= "" and not seen[r] then
      seen[r] = true
      unique[#unique + 1] = r
    end
  end

  -- Drop roots strictly contained in another selected root.
  local out = {}
  for i, r in ipairs(unique) do
    local contained = false
    for j, other in ipairs(unique) do
      if i ~= j and r ~= other and is_under(r, other) then
        contained = true
        break
      end
    end
    if not contained then
      out[#out + 1] = r
    end
  end
  return out
end

-- ---------------------------------------------------------------------------
-- File cache and asynchronous scanning

local function stat_sig(st)
  if not st then
    return nil
  end
  local m = st.mtime
  local ms
  if type(m) == "table" then
    ms = tostring(m.sec or 0) .. "." .. tostring(m.nsec or 0)
  else
    ms = tostring(m)
  end
  return ms .. ":" .. tostring(st.size or 0)
end

local function split_output_lines(out)
  local lines = {}
  if not out then
    return lines
  end
  for line in out:gmatch("[^\r\n]+") do
    if line ~= "" then
      lines[#lines + 1] = line
    end
  end
  return lines
end

-- Fallback used when rg is missing or fails. Directory entries are traversed
-- in bounded batches, and the final list is merge-sorted in bounded batches, so
-- neither a wide directory nor a large file list blocks the event loop.
local SCAN_BATCH_ENTRIES = 200
local SCAN_SORT_BATCH = 256

local function sort_files_async(items, runtime, cb)
  local n = #items
  if n <= 1 then
    cb(items)
    return
  end
  local src = items
  local dst = {}
  local width = 1
  local pair_start = 1
  local left, mid, right, i, j, k
  local active = false
  local function start_pair()
    if pair_start > n then
      return false
    end
    left = pair_start
    mid = math.min(pair_start + width - 1, n)
    right = math.min(pair_start + 2 * width - 1, n)
    i, j, k = left, mid + 1, left
    pair_start = right + 1
    active = true
    return true
  end
  local function step()
    local budget = SCAN_SORT_BATCH
    while budget > 0 do
      if not active then
        if not start_pair() then
          src, dst = dst, src
          width = width * 2
          pair_start = 1
          if width >= n then
            cb(src)
            return
          end
          start_pair()
        end
      end
      while budget > 0 and i <= mid and j <= right do
        if src[i] <= src[j] then
          dst[k] = src[i]
          i = i + 1
        else
          dst[k] = src[j]
          j = j + 1
        end
        k = k + 1
        budget = budget - 1
      end
      while budget > 0 and i <= mid do
        dst[k] = src[i]
        i = i + 1
        k = k + 1
        budget = budget - 1
      end
      while budget > 0 and j <= right do
        dst[k] = src[j]
        j = j + 1
        k = k + 1
        budget = budget - 1
      end
      if i > mid and j > right then
        active = false
      end
    end
    runtime.schedule(step)
  end
  runtime.schedule(step)
end

local function scan_rg_output_async(root, out, runtime, cb)
  local files = {}
  local iter = (out or ""):gmatch("[^\r\n]+")
  local function step()
    local budget = SCAN_BATCH_ENTRIES
    local more = true
    while budget > 0 do
      local line = iter()
      if not line then
        more = false
        break
      end
      budget = budget - 1
      if line ~= "" then
        local rel = line:gsub("^%./", "")
        local abs
        if rel:sub(1, 1) == "/" then
          abs = normalize_path(rel)
        else
          abs = normalize_path(root .. "/" .. rel)
        end
        files[#files + 1] = abs
      end
    end
    if more then
      runtime.schedule(step)
    else
      sort_files_async(files, runtime, cb)
    end
  end
  runtime.schedule(step)
end

local function scan_with_fs_async(root, runtime, cb)
  local files = {}
  local stack = { root }
  local seen_dirs = {}
  local pending_dir = nil
  local function step()
    local budget = SCAN_BATCH_ENTRIES
    while budget > 0 do
      if not pending_dir then
        if #stack == 0 then
          break
        end
        local dir = table.remove(stack)
        if not seen_dirs[dir] then
          seen_dirs[dir] = true
          budget = budget - 1
          local ok, iter, state, init = pcall(runtime.fs_dir, dir)
          if ok and iter then
            pending_dir = { dir = dir, iter = iter, state = state, control = init }
          end
        end
      else
        local pd = pending_dir
        local ok, name, typ = pcall(pd.iter, pd.state, pd.control)
        budget = budget - 1
        if not ok or name == nil then
          pending_dir = nil
        else
          pd.control = name
          local dir = pd.dir
          if name == ".git" then
            -- skip
          elseif typ == "directory" then
            stack[#stack + 1] = (dir == "/" and "" or dir) .. "/" .. name
          elseif typ == "file" or typ == nil then
            if name:sub(-5) == ".java" then
              files[#files + 1] = normalize_path((dir == "/" and "" or dir) .. "/" .. name)
            end
          end
        end
      end
    end
    if pending_dir or #stack > 0 then
      runtime.schedule(step)
    else
      sort_files_async(files, runtime, cb)
    end
  end
  runtime.schedule(step)
end

local function run_with_timeout(runtime, cmd, options, timeout_ms, callback)
  local finished = false
  local timer
  local function finish(obj)
    if finished then
      return
    end
    finished = true
    if timer then
      pcall(runtime.clear_timer, timer)
      timer = nil
    end
    callback(obj)
  end
  timer = runtime.make_timer(function()
    finish({ timed_out = true, code = -1, signal = 9, stdout = "", stderr = "timeout" })
  end, timeout_ms)
  local ok = pcall(runtime.run, cmd, options, function(obj)
    runtime.schedule(function()
      finish(obj or { code = -1, stdout = "", stderr = "no result" })
    end)
  end)
  if not ok then
    runtime.schedule(function()
      finish({ code = 127, stdout = "", stderr = "failed to run command" })
    end)
  end
end

local function ensure_entry_meta(entry)
  if not entry.waiters then
    entry.waiters = {}
  end
  return entry
end

local function finish_scan(root, opts, runtime, files)
  local entry = M.file_cache[root]
  if not entry then
    return
  end
  entry.files = files
  entry.scanned_at = runtime.now()
  entry.scanning = false
  local ws = entry.waiters or {}
  entry.waiters = {}
  for _, cb in ipairs(ws) do
    cb(entry.files)
  end
end

local start_scan_root
start_scan_root = function(root, opts, runtime)
  local entry = ensure_entry_meta(M.file_cache[root])
  if entry.scanning then
    return
  end
  entry.scanning = true
  local cmd = { "rg", "--files", "--hidden", "-g", "*.java", "-g", "!.git" }
  run_with_timeout(runtime, cmd, { cwd = root, text = true, timeout = SCAN_TIMEOUT_MS }, SCAN_TIMEOUT_MS, function(obj)
    if obj and (obj.code == 0 or obj.code == 1) and obj.stdout then
      scan_rg_output_async(root, obj.stdout, runtime, function(files)
        finish_scan(root, opts, runtime, files or {})
      end)
    else
      scan_with_fs_async(root, runtime, function(fs_files)
        finish_scan(root, opts, runtime, fs_files or {})
      end)
    end
  end)
end

local function get_entry(root)
  local entry = M.file_cache[root]
  if not entry then
    entry = { files = nil, scanned_at = 0, scanning = false, waiters = {} }
    M.file_cache[root] = entry
  end
  return ensure_entry_meta(entry)
end

---Get .java files for a root (cached). cb receives files once available.
---On first use scans asynchronously. Stale entries return immediately and
---trigger a background refresh.
function M.get_files_async(root, opts, cb)
  local runtime = M.get_runtime(opts)
  local entry = get_entry(root)
  local stale_ttl = opts and opts.stale_ttl or STALE_TTL
  if entry.files then
    local now = runtime.now()
    if now - entry.scanned_at > stale_ttl then
      -- stale-while-revalidate: refresh in background
      start_scan_root(root, opts, runtime)
    end
    runtime.schedule(function()
      cb(entry.files)
    end)
  else
    entry.waiters[#entry.waiters + 1] = function(files)
      runtime.schedule(function()
        cb(files)
      end)
    end
    start_scan_root(root, opts, runtime)
  end
end

---Force a rescan for a root, or join an in-flight scan.
function M.refresh_files(root, opts, cb)
  local runtime = M.get_runtime(opts)
  local entry = get_entry(root)
  entry.waiters[#entry.waiters + 1] = function(files)
    runtime.schedule(function()
      cb(files)
    end)
  end
  start_scan_root(root, opts, runtime)
end

function M.refresh_all_roots(roots, opts, cb)
  if #roots == 0 then
    cb({})
    return
  end
  local runtime = M.get_runtime(opts)
  local results = {}
  local pending = #roots
  for idx, root in ipairs(roots) do
    M.refresh_files(root, opts, function(files)
      results[idx] = files or {}
      pending = pending - 1
      if pending == 0 then
        runtime.schedule(function()
          cb(results)
        end)
      end
    end)
  end
end

---Merge and deduplicate file lists in bounded scheduled batches.
function M.combine_file_lists_async(lists, opts, cb)
  local runtime = M.get_runtime(opts)
  local combined = {}
  local seen = {}
  local li = 1
  local fi = 1
  local function step()
    local budget = SCAN_BATCH_ENTRIES
    while budget > 0 do
      local list = lists[li]
      if not list then
        li = li + 1
        fi = 1
        if li > #lists then
          cb(combined)
          return
        end
      else
        local f = list[fi]
        if f == nil then
          li = li + 1
          fi = 1
        else
          fi = fi + 1
          budget = budget - 1
          if not seen[f] then
            seen[f] = true
            combined[#combined + 1] = f
          end
        end
      end
    end
    runtime.schedule(step)
  end
  runtime.schedule(step)
end

---Get files for all roots in priority order, deduplicated.
function M.get_all_files_async(roots, opts, cb)
  if #roots == 0 then
    cb({})
    return
  end
  local results = {}
  local pending = #roots
  for idx, root in ipairs(roots) do
    M.get_files_async(root, opts, function(files)
      results[idx] = files or {}
      pending = pending - 1
      if pending == 0 then
        M.combine_file_lists_async(results, opts, cb)
      end
    end)
  end
end

-- ---------------------------------------------------------------------------
-- Parsed metadata cache

local function touch_parse_key(key)
  local order = M.parse_cache_order
  for i = 1, #order do
    if order[i] == key then
      table.remove(order, i)
      order[#order + 1] = key
      return
    end
  end
  order[#order + 1] = key
end

local function put_parse_cache(key, entry)
  if not M.parse_cache[key] then
    if #M.parse_cache_order >= PARSE_CACHE_MAX then
      local oldest = table.remove(M.parse_cache_order, 1)
      if oldest then
        M.parse_cache[oldest] = nil
      end
    end
    M.parse_cache[key] = entry
  end
  touch_parse_key(key)
end

function M.get_source_info(path, opts)
  local runtime = M.get_runtime(opts)
  local max_bytes = opts and opts.max_bytes
  if max_bytes ~= nil and (type(max_bytes) ~= "number" or max_bytes < 0 or max_bytes ~= math.floor(max_bytes)) then
    return nil, "invalid max_bytes"
  end
  local st = runtime.stat(path)
  if not st then
    return nil, "file not found"
  end
  if max_bytes ~= nil and type(st.size) == "number" and st.size > max_bytes then
    return nil, "file too large"
  end
  local key = path .. "|" .. tostring(stat_sig(st))
  local cached = M.parse_cache[key]
  if cached then
    touch_parse_key(key)
    return cached
  end
  local src = runtime.read_file(path, max_bytes)
  if src == nil then
    return nil, "cannot read file"
  end
  if max_bytes ~= nil and #src > max_bytes then
    return nil, "file too large"
  end
  local lines = coordinates.split_lines(src)
  local res = parser.parse(src)
  local entry = { parse = res, lines = lines, filename = path }
  put_parse_cache(key, entry)
  return entry
end

-- ---------------------------------------------------------------------------
-- Content search fallback

local function escape_rg_pattern(s)
  return (s:gsub("[%.%+%*%?%(%)%[%]%{%}%^%$%|\\]", "\\%0"))
end

local function build_decl_pattern(segments)
  local escaped = {}
  local seen = {}
  for _, seg in ipairs(segments) do
    if not seen[seg] then
      seen[seg] = true
      escaped[#escaped + 1] = escape_rg_pattern(seg)
    end
  end
  return "\\b(class|interface|enum|record)\\s+(" .. table.concat(escaped, "|") .. ")\\b"
end

function M.build_decl_pattern(segments)
  return build_decl_pattern(segments)
end

function M.content_search_async(roots, segments, opts, cb)
  local runtime = M.get_runtime(opts)
  local is_active = opts and opts.is_active
  local max_results = opts and opts.max_results
  local exclude = opts and opts.exclude
  local pattern = build_decl_pattern(segments)
  local results = {}
  local seen = {}
  local effective = 0
  local had_error = nil
  local idx = 1

  local function process_output(root, stdout, on_done)
    local iter = (stdout or ""):gmatch("[^\r\n]+")
    local function step()
      if is_active and not is_active() then
        return
      end
      local budget = SCAN_BATCH_ENTRIES
      local more = true
      while budget > 0 do
        local line = iter()
        if not line then
          more = false
          break
        end
        budget = budget - 1
        if line ~= "" then
          local rel = line:gsub("^%./", "")
          local abs = rel:sub(1, 1) == "/" and normalize_path(rel) or normalize_path(root .. "/" .. rel)
          if not seen[abs] then
            seen[abs] = true
            results[#results + 1] = abs
            if not (exclude and exclude[abs]) then
              effective = effective + 1
              if max_results and effective > max_results then
                on_done(true)
                return
              end
            end
          end
        end
      end
      if more then
        runtime.schedule(step)
      else
        on_done(false)
      end
    end
    runtime.schedule(step)
  end

  local next_root
  next_root = function()
    if is_active and not is_active() then
      return
    end
    if idx > #roots then
      cb(results, had_error)
      return
    end
    local root = roots[idx]
    idx = idx + 1
    local cmd = { "rg", "-l", "--hidden", "-g", "*.java", "-g", "!.git", "-e", pattern, "." }
    run_with_timeout(runtime, cmd, { cwd = root, text = true, timeout = SCAN_TIMEOUT_MS }, SCAN_TIMEOUT_MS, function(obj)
      runtime.schedule(function()
        if is_active and not is_active() then
          return
        end
        if obj and (obj.code == 0 or obj.code == 1) and not obj.timed_out then
          process_output(root, obj.stdout, function(stopped)
            if is_active and not is_active() then
              return
            end
            if stopped then
              cb(results, had_error)
            else
              next_root()
            end
          end)
        else
          had_error = (obj and obj.stderr and obj.stderr ~= "") or "content search failed"
          next_root()
        end
      end)
    end)
  end
  next_root()
end

M.STALE_TTL = STALE_TTL
M.SCAN_TIMEOUT_MS = SCAN_TIMEOUT_MS
M.PARSE_CACHE_MAX = PARSE_CACHE_MAX

return M
