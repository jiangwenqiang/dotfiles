-- Pure matching between a parsed Java reference and parsed source files.
-- Produces declaration candidates without touching the filesystem.

local parser = require("core.java.parser")
local coordinates = require("core.java.coordinates")

local M = {}

-- ---------------------------------------------------------------------------
-- Candidate construction

local function make_decl_candidate(filename, lines, row0, col_byte0, kind)
  local lnum = row0 + 1
  local line = lines[lnum] or ""
  local col_cp = coordinates.byte_to_cp_col(line, col_byte0)
  local display = string.format("%s:%d:%d [%s]", filename, lnum, col_cp, kind)
  return {
    filename = filename,
    lnum = lnum,
    col_byte = col_byte0,
    col_cp = col_cp,
    kind = kind,
    display = display,
  }
end

local function make_file_line_candidate(filename, lines, lnum, col_cp)
  if lnum < 1 or lnum > #lines then
    return nil, string.format("line %d out of range (file has %d lines): %s", lnum, #lines, filename)
  end
  local line = lines[lnum] or ""
  local cp_count = coordinates.utf8_cp_len(line)
  if col_cp < 1 or col_cp > cp_count + 1 then
    return nil, string.format("column %d out of range (line has %d columns): %s", col_cp, cp_count, filename)
  end
  local col_byte = coordinates.cp_to_byte_col(line, col_cp)
  if not col_byte then
    return nil, "invalid column"
  end
  local display = string.format("%s:%d:%d [file]", filename, lnum, col_cp)
  return {
    filename = filename,
    lnum = lnum,
    col_byte = col_byte,
    col_cp = col_cp,
    kind = "file",
    display = display,
  }
end

function M.make_file_line_candidate(filename, lines, lnum, col_cp)
  return make_file_line_candidate(filename, lines, lnum, col_cp)
end

-- ---------------------------------------------------------------------------
-- Type/member matching

local function direct_kind_for_candidate(node, d)
  if d.kind == "method" then
    local ref = d.ref
    if node.kind == "annotation" then
      return "annotation_element"
    end
    if ref and ref.is_constructor then
      return "constructor"
    end
    return "method"
  end
  return d.kind
end

local function walk_chain(parse_result, filename, lines, node, segments, idx, out, seen)
  local seg = segments[idx]
  local entries = node.direct[seg]
  if not entries then
    return
  end
  for _, d in ipairs(entries) do
    if d.kind == "type" then
      local child = d.ref
      if not child then
        -- fallback locate child node by name
        for _, c in ipairs(node.children or {}) do
          if c.name == seg then
            child = c
            break
          end
        end
      end
      if child then
        if idx == #segments then
          local cand = make_decl_candidate(filename, lines, child.name_row, child.name_col, "type")
          local key = cand.filename .. ":" .. cand.lnum .. ":" .. cand.col_byte
          if not seen[key] then
            seen[key] = true
            out[#out + 1] = cand
          end
        else
          walk_chain(parse_result, filename, lines, child, segments, idx + 1, out, seen)
        end
      end
    elseif d.kind == "method" then
      local method = d.ref
      if idx == #segments then
        local kind = direct_kind_for_candidate(node, d)
        local row, col
        if method then
          row = parse_result.tokens[method.name_tok].row
          col = parse_result.tokens[method.name_tok].col
        else
          local tok = parse_result.tokens[d.tok]
          row, col = tok.row, tok.col
        end
        local cand = make_decl_candidate(filename, lines, row, col, kind)
        local key = cand.filename .. ":" .. cand.lnum .. ":" .. cand.col_byte
        if not seen[key] then
          seen[key] = true
          out[#out + 1] = cand
        end
      elseif idx == #segments - 1 and method then
        local local_name = segments[idx + 1]
        local decls = parser.find_local_declarations(parse_result, method, local_name)
        for _, decl in ipairs(decls) do
          local kind = decl.kind == "param" and "param" or decl.kind or "local"
          local cand = make_decl_candidate(filename, lines, decl.row, decl.col, kind)
          local key = cand.filename .. ":" .. cand.lnum .. ":" .. cand.col_byte
          if not seen[key] then
            seen[key] = true
            out[#out + 1] = cand
          end
        end
      end
      -- More than one segment after a method: not provable, reject.
    elseif d.kind == "field" or d.kind == "enum_constant" or d.kind == "record_component" then
      if idx == #segments then
        local tok = parse_result.tokens[d.tok]
        local kind = d.kind
        if kind == "record_component" then
          kind = "record_component"
        elseif kind == "enum_constant" then
          kind = "enum_constant"
        else
          kind = "field"
        end
        local cand = make_decl_candidate(filename, lines, tok.row, tok.col, kind)
        local key = cand.filename .. ":" .. cand.lnum .. ":" .. cand.col_byte
        if not seen[key] then
          seen[key] = true
          out[#out + 1] = cand
        end
      end
      -- Field/enum constant/record component are terminal.
    end
  end
end

local function segments_equal(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

local function is_prefix(prefix, full)
  if #prefix > #full then
    return false
  end
  for i = 1, #prefix do
    if prefix[i] ~= full[i] then
      return false
    end
  end
  return true
end

local function match_parsed_file(ref, entry, out, seen)
  local parse_result = entry.parse
  if not parse_result or not parse_result.ok then
    return
  end
  local filename = entry.filename
  local lines = entry.lines
  for _, node in ipairs(parse_result.all_types or {}) do
    local fqn = node.fqn_segments
    if ref.kind == "hash" then
      for _, variant in ipairs(ref.type_variants or { ref.type_segments }) do
        if segments_equal(variant, fqn) then
          walk_chain(parse_result, filename, lines, node, ref.member_segments, 1, out, seen)
        end
      end
    elseif ref.kind == "dot" then
      for _, variant in ipairs(ref.variants or { ref.segments }) do
        if is_prefix(fqn, variant) then
          if #fqn == #variant then
            local cand = make_decl_candidate(filename, lines, node.name_row, node.name_col, "type")
            local key = cand.filename .. ":" .. cand.lnum .. ":" .. cand.col_byte
            if not seen[key] then
              seen[key] = true
              out[#out + 1] = cand
            end
          else
            local remainder = {}
            for i = #fqn + 1, #variant do
              remainder[#remainder + 1] = variant[i]
            end
            walk_chain(parse_result, filename, lines, node, remainder, 1, out, seen)
          end
        end
      end
    end
  end
end

function M.resolve_parsed(ref, entries, parse_failures)
  local out = {}
  local seen = {}
  for _, entry in ipairs(entries) do
    match_parsed_file(ref, entry, out, seen)
  end
  return out, parse_failures or 0
end

return M
