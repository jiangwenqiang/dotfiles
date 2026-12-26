-- Pure helpers that format jdtls-copied Java references into IDEA `#` style.
-- Boundary proof is deterministic and exact: the enclosing type (direct
-- members), an explicit single-type import, a static-import owner, or a type
-- declared in the current compilation unit. Simple names, qualified source
-- chains and wildcards are not proofs; those cases are left for the semantic
-- fallback in lsp.jdtls.copy. Everything unproven keeps jdtls's original
-- dot-separated FQN unchanged.

local parser = require("core.java.parser")
local reference = require("core.java.reference")

local M = {}

local function pos_le(r1, c1, r2, c2)
  return r1 < r2 or (r1 == r2 and c1 <= c2)
end

local function contains_cursor(tokens, start_tok, end_tok, row, col)
  local st = tokens[start_tok]
  local en = tokens[end_tok]
  if not st or not en then
    return false
  end
  return pos_le(st.row, st.col, row, col) and pos_le(row, col, en.row, en.col)
end

local function pos_lt(row1, col1, row2, col2)
  return row1 < row2 or (row1 == row2 and col1 < col2)
end

local function valid_range(range)
  if type(range) ~= "table" or type(range.start) ~= "table" or type(range["end"]) ~= "table" then
    return false
  end
  local s, e = range.start, range["end"]
  for _, p in ipairs({ s, e }) do
    if type(p.row) ~= "number" or type(p.col) ~= "number"
      or p.row < 0 or p.col < 0 or p.row ~= math.floor(p.row) or p.col ~= math.floor(p.col) then
      return false
    end
  end
  return pos_lt(s.row, s.col, e.row, e.col)
end

local function pos_in_half_open(row, col, start_pos, end_pos)
  return pos_le(start_pos.row, start_pos.col, row, col) and pos_lt(row, col, end_pos.row, end_pos.col)
end

local function range_contains_pos(range, row, col)
  return pos_in_half_open(row, col, range.start, range["end"])
end

local function range_within(range, start_pos, end_pos)
  return pos_le(start_pos.row, start_pos.col, range.start.row, range.start.col)
    and pos_le(range["end"].row, range["end"].col, end_pos.row, end_pos.col)
end

local function split_valid_segments(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local segs = {}
  for seg in text:gmatch("[^%.]+") do
    if not reference.valid_identifier_segment(seg) then
      return nil
    end
    segs[#segs + 1] = seg
  end
  if #segs == 0 or table.concat(segs, ".") ~= text then
    return nil
  end
  return segs
end

local function token_pos(tokens, tok_i)
  local tk = tokens and tokens[tok_i]
  if not tk then
    return nil
  end
  return { row = tk.row, col = tk.col }
end

local function token_end_pos(tokens, tok_i)
  local tk = tokens and tokens[tok_i]
  if not tk then
    return nil
  end
  if type(tk.end_row) == "number" and type(tk.end_col) == "number" then
    return { row = tk.end_row, col = tk.end_col }
  end
  return { row = tk.row, col = tk.col + #tostring(tk.text or "") }
end

local function validate_definition_target(target, type_fqn, segs)
  local parse_result = target and target.parse_result
  local range = target and target.range_start and {
    start = target.range_start,
    ["end"] = target.range_end,
  }
  if not parse_result or not parse_result.ok or not valid_range(range) then
    return false
  end
  local ctx = M.compute_context_from_parse(parse_result, {
    lnum = range.start.row + 1,
    col = range.start.col,
  })
  if ctx.in_local_or_anon or ctx.type_fqn == "" or not ctx.type_ast or ctx.type_fqn ~= type_fqn then
    return false
  end
  local type_ast = ctx.type_ast
  local tokens = parse_result.tokens or {}
  if #segs == 1 then
    local entries = type_ast.direct and type_ast.direct[segs[1]]
    if not entries or #entries == 0 then
      return false
    end
    for _, entry in ipairs(entries) do
      local pos = token_pos(tokens, entry.tok)
      if pos and range_contains_pos(range, pos.row, pos.col) then
        return true
      end
    end
    return false
  end
  if #segs ~= 2 then
    return false
  end
  local entries = type_ast.direct and type_ast.direct[segs[1]]
  if not entries or #entries == 0 then
    return false
  end
  for _, entry in ipairs(entries) do
    if entry.kind == "method" and entry.ref then
      local method = entry.ref
      local start_tok = method.param_open or method.name_tok
      local end_tok = method.body_end or method.param_close
      if method.body_start and not method.body_end then
        start_tok = nil
      end
      local span_start = token_pos(tokens, start_tok)
      local span_end = token_end_pos(tokens, end_tok)
      if span_start and span_end and pos_lt(span_start.row, span_start.col, span_end.row, span_end.col)
        and range_within(range, span_start, span_end)
        and range_contains_pos(range, range.start.row, range.start.col) then
        local decls = parser.find_local_declarations(parse_result, method, segs[2])
        for _, decl in ipairs(decls) do
          if range_contains_pos(range, decl.row, decl.col) then
            return true
          end
        end
      end
    end
  end
  return false
end

---Validate jdtls definition targets against parsed target source and format the
---result as `declaringTypeFqn#remainder`. Returns nil on any mismatch.
---@param result string
---@param targets table[] -- { parse_result, source_lines, range_start, range_end }
---@return string|nil
function M.format_from_definition(result, targets)
  if type(result) ~= "string" or result == "" then
    return nil
  end
  if type(targets) ~= "table" or #targets == 0 then
    return nil
  end
  local common_type = nil
  for _, target in ipairs(targets) do
    local parse_result = target and target.parse_result
    if not parse_result or not parse_result.ok then
      return nil
    end
    local range = target.range_start and { start = target.range_start, ["end"] = target.range_end }
    if not range or not valid_range(range) then
      return nil
    end
    local ctx = M.compute_context_from_parse(parse_result, {
      lnum = range.start.row + 1,
      col = range.start.col,
    })
    if ctx.in_local_or_anon or ctx.type_fqn == "" or not ctx.type_ast then
      return nil
    end
    if common_type == nil then
      common_type = ctx.type_fqn
    elseif common_type ~= ctx.type_fqn then
      return nil
    end
  end
  if result == common_type then
    return nil
  end
  local prefix = common_type .. "."
  if result:sub(1, #prefix) ~= prefix then
    return nil
  end
  local remainder = result:sub(#prefix + 1)
  local segs = split_valid_segments(remainder)
  if not segs or (#segs ~= 1 and #segs ~= 2) then
    return nil
  end
  for _, target in ipairs(targets) do
    if not validate_definition_target(target, common_type, segs) then
      return nil
    end
  end
  return common_type .. "#" .. remainder
end

local function node_depth(node)
  local d = 0
  local cur = node.parent
  while cur do
    d = d + 1
    cur = cur.parent
  end
  return d
end

---Compute the enclosing named type and local/anonymous-body context from an
---already-parsed source. `cursor` is `{ lnum = 1-based row, col = 0-based byte }`.
function M.compute_context_from_parse(parse_result, cursor)
  cursor = cursor or {}
  local lnum = cursor.lnum or 1
  local col = cursor.col or 0
  local row = lnum - 1
  local result = {
    parse_result = parse_result,
    type_fqn = "",
    type_ast = nil,
    in_local_or_anon = false,
  }
  if not parse_result or not parse_result.ok then
    return result
  end
  local tokens = parse_result.tokens or {}
  local in_extra = false
  for _, span in ipairs(parse_result.extra_spans or {}) do
    if span.kind ~= "initializer" and contains_cursor(tokens, span.start_tok, span.end_tok, row, col) then
      in_extra = true
      break
    end
  end
  result.in_local_or_anon = in_extra

  local best = nil
  local best_depth = -1
  for _, node in ipairs(parse_result.all_types or {}) do
    local start_tok = node.start_tok
    local end_tok = node.end_tok
    if start_tok and end_tok and contains_cursor(tokens, start_tok, end_tok, row, col) then
      local depth = node_depth(node)
      if depth > best_depth then
        best = node
        best_depth = depth
      end
    end
  end
  if best then
    result.type_ast = best
    result.type_fqn = table.concat(best.fqn_segments or {}, ".")
  end
  return result
end

---Compute the enclosing named type and local/anonymous-body context for a
---cursor in Java source. `cursor` is `{ lnum = 1-based row, col = 0-based byte }`.
function M.compute_context(source, cursor)
  return M.compute_context_from_parse(parser.parse(source), cursor)
end

local function known_type_list(parse_result)
  local out = {}
  local seen = {}
  local function add(fqn)
    if type(fqn) == "string" and fqn ~= "" and not seen[fqn] then
      seen[fqn] = true
      out[#out + 1] = fqn
    end
  end
  for _, list_name in ipairs({ "imports", "static_import_owners", "declared_type_fqns" }) do
    for _, fqn in ipairs(parse_result[list_name] or {}) do
      add(fqn)
    end
  end
  return out, seen
end

local function direct_for_node(result, node_fqn, node_ast, parse_result)
  if not node_fqn or node_fqn == "" then
    return nil, nil
  end
  if result == node_fqn then
    return node_fqn, "enclosing_type"
  end
  local prefix = node_fqn .. "."
  if result:sub(1, #prefix) ~= prefix then
    return nil, nil
  end
  local suffix = result:sub(#prefix + 1)
  if suffix == "" then
    return nil, nil
  end
  local segs = {}
  for seg in suffix:gmatch("[^%.]+") do
    segs[#segs + 1] = seg
  end
  if #segs == 0 or table.concat(segs, ".") ~= suffix then
    return nil, nil
  end
  if not node_ast or not node_ast.direct then
    return nil, nil
  end
  local entries = node_ast.direct[segs[1]]
  if not entries or #entries == 0 then
    return nil, nil
  end
  if #segs == 1 then
    -- Direct member (nested type, method/constructor, field, enum
    -- constant, record component, annotation element).
    return node_fqn .. "#" .. suffix, "enclosing_member"
  end
  if #segs == 2 then
    -- Only method/constructor followed by one terminal local/parameter
    -- (jdtls's local-variable form) is provable. A nested type followed
    -- by further segments falls back to the original dot FQN.
    if not parse_result or not reference.valid_identifier_segment(segs[2]) then
      return nil, nil
    end
    for _, d in ipairs(entries) do
      if d.kind == "method" and d.ref then
        local decls = parser.find_local_declarations(parse_result, d.ref, segs[2])
        if #decls > 0 then
          return node_fqn .. "#" .. suffix, "enclosing_member"
        end
      end
    end
  end
  return nil, nil
end

local function resolve_result(result, type_fqn, type_ast, cursor_ctx, context)
  local function terminal()
    return {
      formatted = result,
      resolved = false,
      semantic_declined = true,
      type_fqn = nil,
      suffix = nil,
      evidence = nil,
    }
  end
  local function formatted(value, boundary, suffix, evidence)
    return {
      formatted = value,
      resolved = true,
      semantic_declined = false,
      type_fqn = boundary,
      suffix = suffix,
      evidence = evidence,
    }
  end

  if result == nil then
    return terminal()
  end
  if type(result) ~= "string" or result == "" then
    return terminal()
  end
  local in_local = false
  local cursor_valid = type(cursor_ctx) == "table"
  if cursor_valid then
    in_local = cursor_ctx.in_local_or_anon == true
  elseif cursor_ctx == true then
    in_local = true
  end
  local parse_result = (context and context.parse_result)
    or (type_ast and type_ast._parse_result)
    or (cursor_valid and cursor_ctx.parse_result)
  if not cursor_valid or not parse_result or not parse_result.ok or in_local
    or type_ast == nil or type_fqn == nil or type_fqn == "" then
    return terminal()
  end

  local enclosing = {}
  local node = type_ast
  local node_fqn = type_fqn
  while node do
    if node_fqn and node_fqn ~= "" then
      enclosing[node_fqn] = true
      local formatted_value, evidence = direct_for_node(result, node_fqn, node, parse_result)
      if formatted_value then
        local suffix = formatted_value == node_fqn and "" or formatted_value:sub(#node_fqn + 2)
        return formatted(formatted_value, node_fqn, suffix, evidence)
      end
    end
    node = node.parent
    node_fqn = node and node.fqn_segments and table.concat(node.fqn_segments, ".") or nil
  end

  local known_list, known = known_type_list(parse_result)
  if known[result] then
    return formatted(result, result, "", "known_type")
  end

  local matches = {}
  local seen_matches = {}
  for _, fqn in ipairs(known_list) do
    local prefix = fqn .. "."
    if result:sub(1, #prefix) == prefix then
      local suffix = result:sub(#prefix + 1)
      if reference.valid_identifier_segment(suffix)
        and not enclosing[fqn]
        and not seen_matches[fqn] then
        seen_matches[fqn] = true
        matches[#matches + 1] = { fqn = fqn, suffix = suffix }
      end
    end
  end
  if #matches == 1 then
    local m = matches[1]
    return formatted(m.fqn .. "#" .. m.suffix, m.fqn, m.suffix, "known_type_prefix")
  end
  return {
    formatted = result,
    resolved = false,
    semantic_declined = false,
    type_fqn = nil,
    suffix = nil,
    evidence = nil,
  }
end

---Resolve a jdtls result into an exact-FQN boundary or fall back unchanged.
---Returns `{ formatted, resolved, semantic_declined, type_fqn, suffix, evidence }`.
---`semantic_declined` is true when the fallback semantic oracle must not run
---(unparsable source, unknown/local/anonymous cursor, or non-string result).
function M.resolve_reference(result, type_fqn, type_ast, cursor_ctx, context)
  return resolve_result(result, type_fqn, type_ast, cursor_ctx, context)
end

---Format a jdtls result using IDEA `#` style when provably safe.
---cursor_ctx may carry `in_local_or_anon = true`; context may carry
---`parse_result` for method-local lookups and exact-FQN evidence.
function M.format_reference(result, type_fqn, type_ast, cursor_ctx, context)
  return M.resolve_reference(result, type_fqn, type_ast, cursor_ctx, context).formatted
end

return M
