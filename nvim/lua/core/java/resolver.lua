-- Asynchronous Java reference resolution orchestration.
-- Parses input, obtains project files, parses candidates in batches, matches
-- declarations, and resolves fallback content searches. Generation tokens
-- discard stale callbacks after cancellation or newer prompts.

local reference = require("core.java.reference")
local sources = require("core.java.sources")
local matcher = require("core.java.matcher")
local coordinates = require("core.java.coordinates")

local M = {}

local BATCH_SIZE = 20
local FILTER_BATCH_SIZE = 500
local CANDIDATE_CAP = 200

M.generation = 0

function M.reset()
  sources.reset()
  M.generation = 0
end

function M.new_generation()
  M.generation = M.generation + 1
  return M.generation
end

function M.is_current(token)
  return token == nil or token == M.generation
end

function M.cancel()
  M.generation = M.generation + 1
  return M.generation
end

-- ---------------------------------------------------------------------------
-- Input matching helpers

local function basename_of(path)
  return path:match("([^/]+)$") or path
end

function M.basename_no_ext(path)
  local b = basename_of(path)
  return (b:gsub("%.java$", ""))
end

local function pick_basename_candidates(files, segment_set)
  local out = {}
  for _, f in ipairs(files) do
    local base = M.basename_no_ext(f)
    if segment_set[base] then
      out[#out + 1] = f
    end
  end
  return out
end

function M.normalize_rel_input(path)
  local p = path:gsub("\\", "/")
  return sources.normalize_path(p)
end

local function pick_suffix_candidates(files, path)
  local rel = M.normalize_rel_input(path)
  local out = {}
  for _, f in ipairs(files) do
    local nf = sources.normalize_path(f)
    if nf == rel or nf:sub(-#rel - 1) == "/" .. rel then
      out[#out + 1] = nf
    end
  end
  return out
end

function M.pick_suffix_candidates(files, path)
  return pick_suffix_candidates(files, path)
end

-- Traverse `files` in bounded scheduled batches and collect predicate matches.
-- A predicate returning true keeps the original path; returning a string keeps
-- that transformed path.
local function collect_files_async(files, predicate, token, opts, cb)
  local runtime = sources.get_runtime(opts)
  local out = {}
  local idx = 1
  local function step()
    if not M.is_current(token) then
      return
    end
    local processed = 0
    while idx <= #files and processed < FILTER_BATCH_SIZE do
      local f = files[idx]
      idx = idx + 1
      processed = processed + 1
      local keep = predicate(f)
      if keep then
        out[#out + 1] = keep == true and f or keep
      end
    end
    if idx <= #files then
      runtime.schedule(step)
    else
      cb(out)
    end
  end
  runtime.schedule(step)
end

-- ---------------------------------------------------------------------------
-- Async resolution

local function finish_zero(parse_failures, parsed_ok, search_error)
  if parsed_ok == 0 and parse_failures > 0 then
    return {
      ok = false,
      kind = "parse_error",
      parse_failures = parse_failures,
      parsed = parsed_ok,
      err = string.format("Candidate files could not be parsed (%d failed)", parse_failures),
    }
  end
  if parsed_ok == 0 and search_error then
    return {
      ok = false,
      kind = "search_error",
      err = "Content search failed: " .. tostring(search_error),
    }
  end
  return {
    ok = false,
    kind = "not_found",
    parse_failures = parse_failures,
    parsed = parsed_ok,
    err = "No Java reference found",
  }
end

local function parse_batches(paths, opts, token, callback)
  local runtime = sources.get_runtime(opts)
  local idx = 1
  local entries = {}
  local parse_failures = 0
  local parsed_ok = 0
  local function step()
    if not M.is_current(token) then
      return
    end
    local processed = 0
    while idx <= #paths and processed < BATCH_SIZE do
      local path = paths[idx]
      idx = idx + 1
      processed = processed + 1
      local entry, err = sources.get_source_info(path, opts)
      if entry then
        if entry.parse and entry.parse.ok then
          entries[#entries + 1] = entry
          parsed_ok = parsed_ok + 1
        else
          parse_failures = parse_failures + 1
        end
      else
        local _ = err
        parse_failures = parse_failures + 1
      end
    end
    if idx <= #paths then
      runtime.schedule(step)
    else
      callback(entries, parse_failures, parsed_ok)
    end
  end
  step()
end

local function resolve_file_line_abs(ref, opts)
  local runtime = sources.get_runtime(opts)
  local path = sources.normalize_path(ref.path)
  local st = runtime.stat(path)
  if not st or (st.type and st.type ~= "file") then
    return {
      ok = false,
      kind = "not_found",
      err = "File not found: " .. path,
    }
  end
  local src = runtime.read_file(path)
  if src == nil then
    return { ok = false, kind = "parse_error", err = "Cannot read file: " .. path }
  end
  local lines = coordinates.split_lines(src)
  local cand, err = matcher.make_file_line_candidate(path, lines, ref.line, ref.col or 1)
  if not cand then
    return { ok = false, kind = "out_of_range", err = err }
  end
  return { ok = true, candidates = { cand }, ref = ref, parse_failures = 0, parsed = 1 }
end

---Resolve input asynchronously. callback(result) receives:
---  { ok = true, candidates = {...}, ref = ref, parse_failures, parsed }
---or{ ok = false, kind = "invalid"|"not_found"|"parse_error"|"too_many"|
---          "out_of_range"|"search_error", err = string }
function M.resolve_async(input, callback, opts)
  opts = opts or {}
  local token = opts.token or M.new_generation()
  local runtime = sources.get_runtime(opts)
  local ref, perr = reference.parse_input(input)
  if not ref then
    runtime.schedule(function()
      if M.is_current(token) then
        callback({ ok = false, kind = "invalid", err = perr or "Not a Java reference" })
      end
    end)
    return token
  end

  if ref.kind == "file_line" and ref.path:sub(1, 1) == "/" then
    local res = resolve_file_line_abs(ref, opts)
    runtime.schedule(function()
      if M.is_current(token) then
        callback(res)
      end
    end)
    return token
  end

  local roots = sources.get_roots(opts)
  local retried = false
  local last_parse_failures = 0
  local last_parsed_ok = 0

  local function done(res)
    runtime.schedule(function()
      if M.is_current(token) then
        callback(res)
      end
    end)
  end

  local run_with_files -- forward

  local function retry_or_finish(search_error)
    if not retried then
      retried = true
      sources.refresh_all_roots(roots, opts, function(new_files_by_root)
        if not M.is_current(token) then
          return
        end
        sources.combine_file_lists_async(new_files_by_root, opts, function(combined)
          if not M.is_current(token) then
            return
          end
          run_with_files(combined)
        end)
      end)
    else
      done(finish_zero(last_parse_failures, last_parsed_ok, search_error))
    end
  end

  local function parse_and_resolve(paths, already_parse_failures, already_parsed_ok, search_error, on_zero)
    if #paths > CANDIDATE_CAP then
      done({
        ok = false,
        kind = "too_many",
        err = string.format("Too many candidate files (%d > %d); narrow the query", #paths, CANDIDATE_CAP),
      })
      return
    end
    parse_batches(paths, opts, token, function(entries, parse_failures, parsed_ok)
      if not M.is_current(token) then
        return
      end
      local candidates = matcher.resolve_parsed(ref, entries, parse_failures)
      last_parse_failures = (already_parse_failures or 0) + parse_failures
      last_parsed_ok = (already_parsed_ok or 0) + parsed_ok
      if #candidates > 0 then
        done({
          ok = true,
          candidates = candidates,
          ref = ref,
          parse_failures = last_parse_failures,
          parsed = last_parsed_ok,
        })
      else
        on_zero(search_error)
      end
    end)
  end

  run_with_files = function(files)
    if not M.is_current(token) then
      return
    end
    last_parse_failures = 0
    last_parsed_ok = 0
    if ref.kind == "file_line" then
      local rel = M.normalize_rel_input(ref.path)
      collect_files_async(files, function(f)
        local nf = sources.normalize_path(f)
        if nf == rel or nf:sub(-#rel - 1) == "/" .. rel then
          return nf
        end
        return false
      end, token, opts, function(matches)
        if #matches == 0 then
          if not retried then
            retry_or_finish(nil)
          else
            done(finish_zero(last_parse_failures, last_parsed_ok, nil))
          end
          return
        end
        if #matches > CANDIDATE_CAP then
          done({
            ok = false,
            kind = "too_many",
            err = string.format("Too many candidate files (%d > %d); narrow the query", #matches, CANDIDATE_CAP),
          })
          return
        end
        local candidates = {}
        local seen = {}
        local range_err = nil
        for _, f in ipairs(matches) do
          local src = runtime.read_file(f)
          if src == nil then
            last_parse_failures = last_parse_failures + 1
          else
            local lines = coordinates.split_lines(src)
            local cand, err = matcher.make_file_line_candidate(f, lines, ref.line, ref.col or 1)
            if not cand then
              range_err = range_err or err
            else
              local key = cand.filename .. ":" .. cand.lnum .. ":" .. cand.col_byte
              if not seen[key] then
                seen[key] = true
                candidates[#candidates + 1] = cand
                last_parsed_ok = last_parsed_ok + 1
              end
            end
          end
        end
        if #candidates > 0 then
          done({
            ok = true,
            candidates = candidates,
            ref = ref,
            parse_failures = last_parse_failures,
            parsed = last_parsed_ok,
          })
        elseif range_err then
          done({ ok = false, kind = "out_of_range", err = range_err })
        else
          retry_or_finish(nil)
        end
      end)
      return
    end

    local segments, segment_set = reference.collect_symbol_segments(ref)
    collect_files_async(files, function(f)
      if segment_set[M.basename_no_ext(f)] then
        return true
      end
      return false
    end, token, opts, function(basename_files)
      if #basename_files > CANDIDATE_CAP then
        done({
          ok = false,
          kind = "too_many",
          err = string.format("Too many candidate files (%d > %d); narrow the query", #basename_files, CANDIDATE_CAP),
        })
        return
      end

      local basename_set = {}
      for _, f in ipairs(basename_files) do
        basename_set[f] = true
      end

      local function do_fallback(prior_parse_failures, prior_parsed_ok)
        local search_opts = {}
        for k, v in pairs(opts) do
          search_opts[k] = v
        end
        search_opts.is_active = function()
          return M.is_current(token)
        end
        search_opts.max_results = CANDIDATE_CAP
        search_opts.exclude = basename_set
        sources.content_search_async(roots, segments, search_opts, function(fallback_files, search_error)
          if not M.is_current(token) then
            return
          end
          local deduped = {}
          local seen = {}
          for _, f in ipairs(fallback_files or {}) do
            if not seen[f] and not basename_set[f] then
              seen[f] = true
              deduped[#deduped + 1] = f
            end
          end
          if #deduped > CANDIDATE_CAP then
            done({
              ok = false,
              kind = "too_many",
              err = string.format("Too many candidate files (%d > %d); narrow the query", #deduped, CANDIDATE_CAP),
            })
            return
          end
          parse_and_resolve(deduped, prior_parse_failures, prior_parsed_ok, search_error, function(err2)
            retry_or_finish(err2)
          end)
        end)
      end

      if #basename_files == 0 then
        do_fallback(0, 0)
      else
        parse_and_resolve(basename_files, 0, 0, nil, function()
          -- parsing/prefix validation rejected every basename candidate
          do_fallback(last_parse_failures, last_parsed_ok)
        end)
      end
    end)
  end

  sources.get_all_files_async(roots, opts, function(files)
    if not M.is_current(token) then
      return
    end
    run_with_files(files)
  end)
  return token
end

-- Synchronous convenience wrapper (useful for tests and non-UI callers).
function M.resolve_sync(input, opts)
  opts = opts or {}
  local finished = false
  local result
  M.resolve_async(input, function(res)
    result = res
    finished = true
  end, opts)
  vim.wait(opts.wait_timeout or 5000, function()
    return finished
  end, 10)
  return result
end

M.BATCH_SIZE = BATCH_SIZE
M.CANDIDATE_CAP = CANDIDATE_CAP

return M
