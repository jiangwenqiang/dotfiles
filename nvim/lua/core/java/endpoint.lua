-- Spring controller endpoint extraction, async index/cache and Telescope picker.
-- Pure extraction lives in parse_source; async indexing and the picker follow.

local parser = require("core.java.parser")
local coordinates = require("core.java.coordinates")
local sources = require("core.java.sources")

local M = {}

M.CONTROLLER_PATTERN = '@([A-Za-z_][A-Za-z0-9_]*\\.)*(RestController|Controller)\\b'

local CONTROLLER_ANNOTATIONS = {
  RestController = true,
  Controller = true,
}

local FIXED_METHODS = {
  GetMapping = "GET",
  PostMapping = "POST",
  PutMapping = "PUT",
  DeleteMapping = "DELETE",
  PatchMapping = "PATCH",
}

local MAPPING_ANNOTATIONS = {
  GetMapping = true,
  PostMapping = true,
  PutMapping = true,
  DeleteMapping = true,
  PatchMapping = true,
  RequestMapping = true,
}

local HTTP_METHODS = {
  GET = true,
  HEAD = true,
  POST = true,
  PUT = true,
  PATCH = true,
  DELETE = true,
  OPTIONS = true,
  TRACE = true,
}

local MODIFIER_SET = {
  public = true,
  private = true,
  protected = true,
  static = true,
  final = true,
  abstract = true,
  synchronized = true,
  native = true,
  strictfp = true,
  transient = true,
  volatile = true,
  default = true,
  sealed = true,
}

local function match_pair(tokens, open_i, open_ch, close_ch, limit)
  local depth = 0
  limit = limit or #tokens
  for i = open_i, limit do
    local tx = tokens[i] and tokens[i].text
    if tx == open_ch then
      depth = depth + 1
    elseif tx == close_ch then
      depth = depth - 1
      if depth == 0 then
        return i
      end
    end
  end
  return nil
end

local function strip_outer_parens(tokens, s, e)
  while
    s < e
    and tokens[s]
    and tokens[e]
    and tokens[s].text == "("
    and tokens[e].text == ")"
    and match_pair(tokens, s, "(", ")", e) == e
  do
    s = s + 1
    e = e - 1
  end
  return s, e
end

local function split_top_level(tokens, s, e, seps)
  local parts = {}
  local start_i = s
  local par, brk, brc = 0, 0, 0
  for i = s, e do
    local tx = tokens[i] and tokens[i].text
    if tx == "(" then
      par = par + 1
    elseif tx == ")" then
      par = math.max(0, par - 1)
    elseif tx == "[" then
      brk = brk + 1
    elseif tx == "]" then
      brk = math.max(0, brk - 1)
    elseif tx == "{" then
      brc = brc + 1
    elseif tx == "}" then
      brc = math.max(0, brc - 1)
    end
    if par == 0 and brk == 0 and brc == 0 and seps and seps[tx] then
      parts[#parts + 1] = { s = start_i, e = i - 1 }
      start_i = i + 1
    end
  end
  if start_i <= e then
    parts[#parts + 1] = { s = start_i, e = e }
  end
  return parts
end

local function find_top_level(tokens, s, e, target)
  local par, brk, brc = 0, 0, 0
  for i = s, e do
    local tx = tokens[i] and tokens[i].text
    if tx == "(" then
      par = par + 1
    elseif tx == ")" then
      par = math.max(0, par - 1)
    elseif tx == "[" then
      brk = brk + 1
    elseif tx == "]" then
      brk = math.max(0, brk - 1)
    elseif tx == "{" then
      brc = brc + 1
    elseif tx == "}" then
      brc = math.max(0, brc - 1)
    elseif tx == target and par == 0 and brk == 0 and brc == 0 then
      return i
    end
  end
  return nil
end

local function parse_ident_chain(tokens, s, e)
  if s > e then
    return nil
  end
  local segments = {}
  local expect_ident = true
  for i = s, e do
    local tk = tokens[i]
    if expect_ident then
      if not tk or tk.kind ~= "ident" then
        return nil
      end
      segments[#segments + 1] = tk.text
      expect_ident = false
    else
      if not tk or tk.text ~= "." then
        return nil
      end
      expect_ident = true
    end
  end
  if expect_ident or #segments == 0 then
    return nil
  end
  return segments
end

local function decode_literal(tok, lines)
  if not tok or tok.kind ~= "literal" then
    return nil
  end
  if tok.row ~= tok.end_row then
    return nil
  end
  local line = lines[tok.row + 1]
  if not line then
    return nil
  end
  local raw = line:sub(tok.col + 1, tok.end_col)
  if #raw < 2 or raw:sub(1, 1) ~= '"' or raw:sub(-1) ~= '"' then
    return nil
  end
  if raw:sub(1, 3) == '"""' then
    return nil
  end
  local inner = raw:sub(2, #raw - 1)
  local out = {}
  local i = 1
  while i <= #inner do
    local c = inner:sub(i, i)
    if c == "\\" then
      local n = inner:sub(i + 1, i + 1)
      if n == "\\" or n == '"' or n == "'" then
        out[#out + 1] = n
      elseif n ~= "" then
        out[#out + 1] = "\\" .. n
      end
      i = i + 2
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out)
end

local function normalize_endpoint_path(prefix, method_path)
  prefix = prefix or ""
  method_path = method_path or ""
  local joined = prefix .. method_path
  if prefix ~= "" and method_path ~= "" and prefix:sub(-1) ~= "/" and method_path:sub(1, 1) ~= "/" then
    joined = prefix .. "/" .. method_path
  end
  local normalized = ("/" .. joined):gsub("/+", "/")
  if #normalized > 1 and normalized:sub(-1) == "/" then
    normalized = normalized:sub(1, -2)
  end
  return normalized
end

local function compare_endpoints(a, b)
  local a_path, b_path = a.path, b.path
  if a_path ~= b_path then
    return a_path < b_path
  end
  local a_method, b_method = a.method, b.method
  if a_method ~= b_method then
    return a_method < b_method
  end
  local a_class, b_class = a.class_name, b.class_name
  if a_class ~= b_class then
    return a_class < b_class
  end
  local a_name, b_name = a.method_name, b.method_name
  if a_name ~= b_name then
    return a_name < b_name
  end
  if a.lnum ~= b.lnum then
    return a.lnum < b.lnum
  end
  return (a.col_byte or 0) < (b.col_byte or 0)
end

local function sort_endpoints(list)
  table.sort(list, compare_endpoints)
end

local function relative_path(filename, root)
  if not filename or filename == "" then
    return ""
  end
  if root and root ~= "" then
    local prefix = root:gsub("/+$", "")
    if filename:sub(1, #prefix + 1) == prefix .. "/" then
      return filename:sub(#prefix + 2)
    end
  end
  return filename
end

local function skip_annotation_at(tokens, i, limit)
  i = i + 1
  while i <= limit and tokens[i] and tokens[i].kind == "ident" do
    i = i + 1
    if i <= limit and tokens[i] and tokens[i].text == "." then
      i = i + 1
    else
      break
    end
  end
  if i <= limit and tokens[i] and tokens[i].text == "(" then
    local close = match_pair(tokens, i, "(", ")", limit)
    if close then
      i = close + 1
    end
  end
  return i
end

local function last_ident(tokens, s, e)
  local found
  for i = s, e do
    if tokens[i] and tokens[i].kind == "ident" then
      found = i
    end
  end
  return found
end

---Parse `Type A = expr, B = expr` declarators for eligible String fields.
local function parse_field_declarators(tokens, s, e)
  local parts = split_top_level(tokens, s, e, { [","] = true })
  if #parts == 0 then
    return {}
  end
  local first = parts[1]
  local first_eq = find_top_level(tokens, first.s, first.e, "=")
  local head_end = first_eq and (first_eq - 1) or first.e
  if head_end < first.s then
    return {}
  end
  local name_i = last_ident(tokens, first.s, head_end)
  if not name_i or name_i ~= head_end then
    return {}
  end
  local type_text = {}
  for ti = first.s, name_i - 1 do
    local t = tokens[ti]
    if t.kind == "ident" or t.text == "." then
      type_text[#type_text + 1] = t.text
    else
      return {}
    end
  end
  local type_name = table.concat(type_text)
  if type_name ~= "String" and type_name ~= "java.lang.String" then
    return {}
  end
  local decls = {}
  if first_eq and first_eq < first.e then
    decls[#decls + 1] = { name = tokens[name_i].text, from = first_eq + 1, to = first.e }
  end
  for idx = 2, #parts do
    local part = parts[idx]
    local eq = find_top_level(tokens, part.s, part.e, "=")
    if eq and eq == part.s + 1 and eq < part.e and tokens[part.s] and tokens[part.s].kind == "ident" then
      decls[#decls + 1] = { name = tokens[part.s].text, from = eq + 1, to = part.e }
    end
  end
  return decls
end

---Scan direct fields of a type node for static final String declarations.
---Returns map name -> { from = token_index, to = token_index } or false if
---duplicated.
local function collect_type_constants(node, tokens)
  local fields = {}
  local body_start = node.body_start
  local body_end = node.body_end
  if not body_start or not body_end then
    return fields
  end
  local i = body_start + 1
  while i < body_end do
    local tk = tokens[i]
    if tk and tk.text == ";" then
      i = i + 1
    else
      local j = i
      local is_static, is_final = false, false
      local scanning_mods = true
      while scanning_mods and j < body_end do
        local t = tokens[j]
        if t.text == "@" and not (tokens[j + 1] and tokens[j + 1].text == "interface") then
          j = skip_annotation_at(tokens, j, body_end - 1)
        elseif t.kind == "ident" and MODIFIER_SET[t.text] then
          if t.text == "static" then
            is_static = true
          elseif t.text == "final" then
            is_final = true
          end
          j = j + 1
        else
          scanning_mods = false
        end
      end
      if j >= body_end then
        break
      end
      local s = j
      local k = j
      local par, brk, brc = 0, 0, 0
      local seen_eq = false
      local end_i = nil
      local block_member = false
      while k < body_end do
        local tx = tokens[k].text
        if tx == "(" then
          par = par + 1
        elseif tx == ")" then
          par = math.max(0, par - 1)
        elseif tx == "[" then
          brk = brk + 1
        elseif tx == "]" then
          brk = math.max(0, brk - 1)
        elseif tx == "{" then
          if par == 0 and brc == 0 and not seen_eq then
            local close = match_pair(tokens, k, "{", "}", body_end)
            if not close then
              k = body_end
              block_member = true
              break
            end
            k = close
            block_member = true
            end_i = k
            k = k + 1
            break
          else
            brc = brc + 1
          end
        elseif tx == "}" then
          if brc == 0 then
            break
          end
          brc = brc - 1
        elseif tx == "=" and par == 0 and brk == 0 and brc == 0 and not seen_eq then
          seen_eq = true
        elseif tx == ";" and par == 0 and brk == 0 and brc == 0 then
          end_i = k - 1
          break
        end
        k = k + 1
      end
      if not block_member and seen_eq and end_i and is_static and is_final then
        for _, decl in ipairs(parse_field_declarators(tokens, s, end_i)) do
          if fields[decl.name] ~= nil then
            fields[decl.name] = false
          else
            fields[decl.name] = { from = decl.from, to = decl.to }
          end
        end
      end
      local next_i
      if k < body_end and tokens[k].text == ";" then
        if block_member and end_i and k > end_i then
          -- We stopped after a block; the next token is the member's own
          -- terminator or the start of the next member.
          next_i = k + 1
        else
          next_i = k + 1
        end
      elseif block_member and end_i then
        next_i = end_i + 1
        if next_i <= body_end and tokens[next_i].text == ";" then
          next_i = next_i + 1
        end
      else
        next_i = k + 1
      end
      if next_i <= i then
        next_i = i + 1
      end
      i = next_i
    end
  end
  return fields
end

local function parse_annotation_args(tokens, ann)
  local result = { attrs = {}, positional = nil }
  if not ann.args_from or not ann.args_to then
    return result
  end
  local s, e = ann.args_from + 1, ann.args_to - 1
  if s > e then
    return result
  end
  local parts = split_top_level(tokens, s, e, { [","] = true })
  for idx, part in ipairs(parts) do
    if part.s <= part.e then
      local eq_i = find_top_level(tokens, part.s, part.e, "=")
      if eq_i then
        local name_tok = tokens[part.s]
        if name_tok and name_tok.kind == "ident" and eq_i == part.s + 1 then
          result.attrs[name_tok.text] = { s = eq_i + 1, e = part.e }
        end
      elseif idx == 1 then
        result.positional = { s = part.s, e = part.e }
      end
    end
  end
  return result
end

---Extract endpoint entries from Java source text.
---@param source string
---@param filename string|nil
---@param root string|nil
---@return table[]
function M.parse_source(source, filename, root)
  local src = source or ""
  M.last_debug = {}
  if not src:find("Mapping", 1, true) then
    return {}
  end
  local parse_result = parser.parse(src)
  if not parse_result or not parse_result.ok then
    return {}
  end
  local tokens = parse_result.tokens
  local lines = coordinates.split_lines(src)
  local types = parse_result.all_types or {}
  local debug_reasons = {}

  local debug_reason = function(msg)
    if #debug_reasons < 100 then
      debug_reasons[#debug_reasons + 1] = msg
    end
  end

  local fields_by_type = {}
  for _, node in ipairs(types) do
    fields_by_type[node] = collect_type_constants(node, tokens)
  end

  local memo = {}
  local visiting = {}
  local eval_string_value
  local resolve_field
  local resolve_constant

  resolve_constant = function(segments, current_type)
    if #segments == 1 then
      local name = segments[1]
      local node = current_type
      while node do
        local fields = fields_by_type[node]
        if fields and fields[name] ~= nil then
          if fields[name] == false then
            return nil, "duplicate constant: " .. name
          end
          return resolve_field(node, name)
        end
        node = node.parent
      end
      return nil, "constant not found: " .. name
    end
    local field_name = segments[#segments]
    local prefix_segs = {}
    for i = 1, #segments - 1 do
      prefix_segs[i] = segments[i]
    end
    local matches = {}
    for _, node in ipairs(types) do
      local fq = node.fqn_segments or { node.name }
      if #fq >= #prefix_segs then
        local match_ok = true
        local offset = #fq - #prefix_segs
        for i = 1, #prefix_segs do
          if fq[offset + i] ~= prefix_segs[i] then
            match_ok = false
            break
          end
        end
        if match_ok then
          matches[#matches + 1] = node
        end
      end
    end
    if #matches == 0 then
      return nil, "constant type not found: " .. table.concat(prefix_segs, ".")
    end
    if #matches > 1 then
      return nil, "ambiguous constant type: " .. table.concat(prefix_segs, ".")
    end
    local node = matches[1]
    local fields = fields_by_type[node]
    if not fields or fields[field_name] == nil then
      return nil, "constant not found: " .. table.concat(segments, ".")
    end
    if fields[field_name] == false then
      return nil, "duplicate constant: " .. table.concat(segments, ".")
    end
    return resolve_field(node, field_name)
  end

  resolve_field = function(node, name)
    local node_memo = memo[node]
    if not node_memo then
      node_memo = {}
      memo[node] = node_memo
    end
    if node_memo[name] ~= nil then
      if node_memo[name] == false then
        return nil, "unresolved constant: " .. name
      end
      return node_memo[name]
    end
    local fields = fields_by_type[node]
    local decl = fields and fields[name]
    if not decl or decl == false then
      return nil, "unresolved constant: " .. name
    end
    local node_visiting = visiting[node]
    if not node_visiting then
      node_visiting = {}
      visiting[node] = node_visiting
    end
    if node_visiting[name] then
      return nil, "constant cycle: " .. name
    end
    node_visiting[name] = true
    local value, reason = eval_string_value(decl.from, decl.to, node)
    node_visiting[name] = nil
    if value == nil then
      node_memo[name] = false
      return nil, reason or ("unresolved constant: " .. name)
    end
    node_memo[name] = value
    return value
  end

  eval_string_value = function(s, e, current_type)
    s, e = strip_outer_parens(tokens, s, e)
    if s > e then
      return nil, "empty expression"
    end
    local parts = split_top_level(tokens, s, e, { ["+"] = true })
    if #parts > 1 then
      local pieces = {}
      for _, part in ipairs(parts) do
        if part.s > part.e then
          return nil, "empty concat term"
        end
        local v, reason = eval_string_value(part.s, part.e, current_type)
        if v == nil then
          return nil, reason
        end
        pieces[#pieces + 1] = v
      end
      return table.concat(pieces)
    end
    if s == e and tokens[s] and tokens[s].kind == "literal" then
      local v = decode_literal(tokens[s], lines)
      if v == nil then
        return nil, "unsupported literal"
      end
      return v
    end
    local segments = parse_ident_chain(tokens, s, e)
    if segments then
      return resolve_constant(segments, current_type)
    end
    return nil, "unsupported expression"
  end

  local eval_path_values = function(expr, current_type)
    if not expr then
      return { "" }
    end
    local s, e = strip_outer_parens(tokens, expr.s, expr.e)
    if s > e then
      return {}
    end
    if tokens[s].text == "{" and tokens[e].text == "}" then
      local inner_s, inner_e = s + 1, e - 1
      if inner_s > inner_e then
        return {}
      end
      local values = {}
      for _, part in ipairs(split_top_level(tokens, inner_s, inner_e, { [","] = true })) do
        if part.s <= part.e then
          local v, reason = eval_string_value(part.s, part.e, current_type)
          if v ~= nil then
            values[#values + 1] = v
          else
            debug_reason(reason or "unresolved path element")
          end
        end
      end
      return values
    end
    local v, reason = eval_string_value(s, e, current_type)
    if v == nil then
      debug_reason(reason or "unresolved path")
      return {}
    end
    return { v }
  end

  local eval_method_values = function(expr)
    if not expr then
      return {}
    end
    local s, e = strip_outer_parens(tokens, expr.s, expr.e)
    if s > e then
      return {}
    end
    local function from_chain(cs, ce)
      cs, ce = strip_outer_parens(tokens, cs, ce)
      if cs > ce then
        return nil
      end
      local segments = parse_ident_chain(tokens, cs, ce)
      if not segments then
        return nil
      end
      local last = segments[#segments]
      if not HTTP_METHODS[last] then
        return nil
      end
      if #segments == 1 or segments[#segments - 1] == "RequestMethod" then
        return last
      end
      return nil
    end
    if tokens[s].text == "{" and tokens[e].text == "}" then
      local values = {}
      local inner_s, inner_e = s + 1, e - 1
      if inner_s > inner_e then
        return values
      end
      for _, part in ipairs(split_top_level(tokens, inner_s, inner_e, { [","] = true })) do
        if part.s <= part.e then
          local v = from_chain(part.s, part.e)
          if v then
            values[#values + 1] = v
          end
        end
      end
      return values
    end
    local v = from_chain(s, e)
    if v then
      return { v }
    end
    return {}
  end

  local out = {}
  local seen = {}

  for _, node in ipairs(types) do
    local is_controller = false
    for _, ann in ipairs(node.annotations or {}) do
      if CONTROLLER_ANNOTATIONS[ann.name] then
        is_controller = true
        break
      end
    end
    if is_controller then
      local prefixes = {}
      local seen_prefix = {}
      local class_methods = {}
      local seen_class_method = {}
      local has_class_mapping = false
      for _, ann in ipairs(node.annotations or {}) do
        if ann.name == "RequestMapping" then
          has_class_mapping = true
          local args = parse_annotation_args(tokens, ann)
          local path_expr = args.attrs.path or args.attrs.value or args.positional
          if path_expr then
            for _, p in ipairs(eval_path_values(path_expr, node)) do
              if not seen_prefix[p] then
                seen_prefix[p] = true
                prefixes[#prefixes + 1] = p
              end
            end
          elseif not seen_prefix[""] then
            seen_prefix[""] = true
            prefixes[#prefixes + 1] = ""
          end
          if args.attrs.method then
            for _, m in ipairs(eval_method_values(args.attrs.method)) do
              if not seen_class_method[m] then
                seen_class_method[m] = true
                class_methods[#class_methods + 1] = m
              end
            end
          end
        end
      end
      if not has_class_mapping then
        prefixes = { "" }
      end
      if #prefixes > 0 then
        for _, method in ipairs(node.methods or {}) do
          if not method.is_constructor then
            for _, ann in ipairs(method.annotations or {}) do
              if MAPPING_ANNOTATIONS[ann.name] then
                local args = parse_annotation_args(tokens, ann)
                local path_expr = args.attrs.path or args.attrs.value or args.positional
                local method_paths
                if path_expr then
                  method_paths = eval_path_values(path_expr, node)
                else
                  method_paths = { "" }
                end
                if #method_paths > 0 then
                  local methods = {}
                  local seen_method = {}
                  local function add_method(m)
                    if not seen_method[m] then
                      seen_method[m] = true
                      methods[#methods + 1] = m
                    end
                  end
                  for _, m in ipairs(class_methods) do
                    add_method(m)
                  end
                  local fixed = FIXED_METHODS[ann.name]
                  if fixed then
                    add_method(fixed)
                  elseif args.attrs.method then
                    for _, m in ipairs(eval_method_values(args.attrs.method)) do
                      add_method(m)
                    end
                  end
                  if #methods == 0 then
                    add_method("ANY")
                  end
                  local name_tok = tokens[method.name_tok]
                  local lnum = (name_tok and name_tok.row or 0) + 1
                  local col_byte = name_tok and name_tok.col or 0
                  local line = lines[lnum] or ""
                  local col_cp = coordinates.byte_to_cp_col(line, col_byte)
                  local rel = relative_path(filename, root)
                  for _, prefix in ipairs(prefixes) do
                    for _, mpath in ipairs(method_paths) do
                      local full_path = normalize_endpoint_path(prefix, mpath)
                      for _, http_method in ipairs(methods) do
                        local key = table.concat({
                          http_method,
                          full_path,
                          node.name,
                          method.name,
                          tostring(lnum),
                        }, "\0")
                        if not seen[key] then
                          seen[key] = true
                          local display = string.format(
                            "%s  %s  %s#%s  %s",
                            http_method,
                            full_path,
                            node.name,
                            method.name,
                            rel
                          )
                          local ordinal_parts = {
                            http_method,
                            full_path,
                            node.name,
                            method.name,
                            rel,
                          }
                          if http_method == "ANY" then
                            for _, m in ipairs({ "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE" }) do
                              ordinal_parts[#ordinal_parts + 1] = m
                            end
                          end
                          out[#out + 1] = {
                            method = http_method,
                            path = full_path,
                            class_name = node.name,
                            method_name = method.name,
                            filename = filename,
                            lnum = lnum,
                            col_byte = col_byte,
                            col_cp = col_cp,
                            display = display,
                            ordinal = table.concat(ordinal_parts, " "),
                          }
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  sort_endpoints(out)
  M.last_debug = debug_reasons
  return out
end

-- ---------------------------------------------------------------------------
-- Project scope, async index, cache and lifecycle

M.PROGRESS_DELAY_MS = 150
M.CACHE_VERSION = 2
M.SCAN_TIMEOUT_MS = 10000

local function default_run(cmd, options, callback)
  local ok, res = pcall(vim.system, cmd, options, callback)
  if not ok then
    callback({ code = 127, signal = 0, stdout = "", stderr = tostring(res) })
  end
end

local function default_read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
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
  stat = function(path)
    return vim.uv.fs_stat(path)
  end,
  read_file = default_read_file,
  schedule = function(fn)
    vim.schedule(fn)
  end,
  notify = function(msg, level)
    vim.notify(msg, level or vim.log.levels.INFO)
  end,
  make_timer = default_make_timer,
  clear_timer = default_clear_timer,
  buffer_name = function(bufnr)
    return vim.api.nvim_buf_get_name(bufnr or 0)
  end,
  cwd = function()
    return vim.fn.getcwd()
  end,
  jdtls_roots = default_jdtls_roots,
  cache_dir = function()
    return vim.fn.stdpath("cache") .. "/java/endpoints"
  end,
  hash = function(s)
    return vim.fn.sha256(s)
  end,
}

local indexes = {}
local disk_loaded = {}
local scans = {}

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

---Resolve the search roots: explicit override, current buffer's project root,
---or the existing sources.get_roots() union for unnamed buffers.
function M.get_roots(opts)
  opts = opts or {}
  local runtime = M.get_runtime(opts)
  if opts.root and opts.root ~= "" then
    local nr = sources.normalize_path(opts.root)
    return { nr or opts.root }
  end
  local bufnr = opts.bufnr or 0
  local buf_name = runtime.buffer_name(bufnr)
  local cwd = sources.normalize_path(runtime.cwd() or "") or ""
  if buf_name and buf_name ~= "" then
    local abs_buf = buf_name
    if abs_buf:sub(1, 1) ~= "/" then
      abs_buf = cwd .. "/" .. abs_buf
    end
    local root = sources.get_root_for_path(abs_buf, { runtime = runtime })
    if root and root ~= "" then
      return { root }
    end
  end
  local out = {}
  for _, r in ipairs(sources.get_roots({ bufnr = bufnr, runtime = runtime }) or {}) do
    local nr = sources.normalize_path(r)
    if nr and nr ~= "" then
      out[#out + 1] = nr
    end
  end
  return out
end

local function stat_sig(st)
  if not st then
    return nil
  end
  local m = st.mtime
  local ms
  if type(m) == "table" then
    ms = tostring(m.sec or 0) .. "." .. tostring(m.nsec or 0)
  else
    ms = tostring(m or 0)
  end
  return ms .. ":" .. tostring(st.size or 0)
end

local function cache_path(root, runtime)
  return runtime.cache_dir() .. "/" .. tostring(runtime.hash(root)) .. ".json"
end

local function valid_cached_endpoint(r)
  return type(r) == "table"
    and type(r.method) == "string"
    and type(r.path) == "string"
    and type(r.class_name) == "string"
    and type(r.method_name) == "string"
    and type(r.filename) == "string"
    and type(r.lnum) == "number"
    and type(r.col_byte) == "number"
    and type(r.col_cp) == "number"
    and type(r.display) == "string"
    and type(r.ordinal) == "string"
end

local function load_disk_index(root, runtime)
  local path = cache_path(root, runtime)
  local raw = default_read_file(path)
  if not raw then
    return {}
  end
  local ok, data = pcall(vim.json.decode, raw)
  if not ok or type(data) ~= "table" or data.version ~= M.CACHE_VERSION or type(data.files) ~= "table" then
    return {}
  end
  local files_out = {}
  for file_path, entry in pairs(data.files) do
    if
      type(file_path) ~= "string"
      or type(entry) ~= "table"
      or type(entry.stat_sig) ~= "string"
      or type(entry.endpoints) ~= "table"
    then
      return {}
    end
    local endpoint_list = {}
    for _, r in ipairs(entry.endpoints) do
      if not valid_cached_endpoint(r) then
        return {}
      end
      endpoint_list[#endpoint_list + 1] = r
    end
    files_out[file_path] = { stat_sig = entry.stat_sig, endpoints = endpoint_list }
  end
  return files_out
end

local function save_disk_index(root, index, runtime)
  local files_out = {}
  for path, entry in pairs(index.files) do
    files_out[path] = { stat_sig = entry.stat_sig, endpoints = entry.endpoints or {} }
  end
  local payload = { version = M.CACHE_VERSION, root = root, files = files_out }
  local ok, encoded = pcall(vim.json.encode, payload)
  if not ok or type(encoded) ~= "string" then
    return
  end
  local cpath = cache_path(root, runtime)
  local dir = vim.fn.fnamemodify(cpath, ":h")
  pcall(vim.fn.mkdir, dir, "p")
  local pid = (vim.uv and vim.uv.getpid and vim.uv.getpid()) or 0
  local tmp = cpath .. ".tmp." .. tostring(pid)
  local f = io.open(tmp, "wb")
  if not f then
    return
  end
  local wrote = f:write(encoded)
  f:close()
  if not wrote then
    os.remove(tmp)
    return
  end
  if not os.rename(tmp, cpath) then
    os.remove(tmp)
  end
end

local function get_index(root, runtime)
  local index = indexes[root]
  if index then
    return index
  end
  local files = {}
  if not disk_loaded[root] then
    disk_loaded[root] = true
    files = load_disk_index(root, runtime)
  end
  index = { files = files }
  indexes[root] = index
  return index
end

local function entries_from_index(index)
  local entries = {}
  for _, item in pairs(index.files) do
    for _, endpoint in ipairs(item.endpoints or {}) do
      entries[#entries + 1] = endpoint
    end
  end
  sort_endpoints(entries)
  return entries
end

local function clear_scan_timer(scan, runtime)
  if scan.timer ~= nil then
    local timer = scan.timer
    scan.timer = nil
    pcall(runtime.clear_timer, timer)
  end
end

local function finish_scan(root, scan, entries, err, runtime)
  clear_scan_timer(scan, runtime)
  scan.active = false
  if scans[root] == scan then
    scans[root] = nil
  end
  local waiters = scan.waiters or {}
  scan.waiters = {}
  for _, waiter in ipairs(waiters) do
    waiter(entries, err)
  end
end

local function process_listed_files(root, scan, runtime, files)
  local index = get_index(root, runtime)
  local listed = {}
  local dirty = false
  local i = 1
  local total = #files
  local function step()
    if not scan.active or scans[root] ~= scan then
      return
    end
    local start_ns = (vim.uv and vim.uv.hrtime and vim.uv.hrtime()) or 0
    local count = 0
    while i <= total do
      local path = files[i]
      i = i + 1
      if not listed[path] then
        listed[path] = true
        local st = runtime.stat(path)
        if st then
          local sig = stat_sig(st)
          local existing = index.files[path]
          if not (existing and existing.stat_sig == sig) then
            local src = runtime.read_file(path)
            if src == nil then
              finish_scan(root, scan, nil, "cannot read file: " .. path, runtime)
              return
            end
            local endpoint_list
            if src:find("Mapping", 1, true) then
              endpoint_list = M.parse_source(src, path, root)
            else
              endpoint_list = {}
            end
            if
              not existing
              or existing.stat_sig ~= sig
              or not vim.deep_equal(existing.endpoints, endpoint_list)
            then
              dirty = true
            end
            index.files[path] = { stat_sig = sig, endpoints = endpoint_list }
          end
        elseif index.files[path] ~= nil then
          index.files[path] = nil
          dirty = true
        end
      end
      count = count + 1
      if count >= 64 then
        break
      end
      if
        vim.uv
        and vim.uv.hrtime
        and start_ns ~= 0
        and (vim.uv.hrtime() - start_ns) >= 8 * 1e6
      then
        break
      end
    end
    if i <= total then
      runtime.schedule(step)
    else
      for path in pairs(index.files) do
        if not listed[path] then
          index.files[path] = nil
          dirty = true
        end
      end
      if dirty then
        save_disk_index(root, index, runtime)
      end
      finish_scan(root, scan, entries_from_index(index), nil, runtime)
    end
  end
  runtime.schedule(step)
end

local function collect_listing(root, scan, runtime, stdout)
  local files = {}
  local seen = {}
  local iter = (stdout or ""):gmatch("[^\r\n]+")
  local done = false
  local function step()
    if not scan.active or scans[root] ~= scan then
      return
    end
    local budget = 0
    while budget < 200 do
      local line = iter()
      if not line then
        done = true
        break
      end
      budget = budget + 1
      if line ~= "" then
        local rel = line:gsub("^%./", "")
        local abs
        if rel:sub(1, 1) == "/" then
          abs = sources.normalize_path(rel)
        else
          abs = sources.normalize_path(root .. "/" .. rel)
        end
        if abs and not seen[abs] then
          seen[abs] = true
          files[#files + 1] = abs
        end
      end
    end
    if not done then
      runtime.schedule(step)
    else
      process_listed_files(root, scan, runtime, files)
    end
  end
  runtime.schedule(step)
end

local function find_root_async(root, opts, runtime, cb)
  local scan = scans[root]
  if scan and scan.active then
    scan.waiters[#scan.waiters + 1] = cb
    return
  end
  scan = {
    root = root,
    waiters = { cb },
    active = true,
    notified = false,
    timer = nil,
    runtime = runtime,
  }
  scans[root] = scan
  if runtime.make_timer then
    local ok, timer = pcall(runtime.make_timer, function()
      if not scan.active or scans[root] ~= scan or scan.notified then
        return
      end
      scan.notified = true
      pcall(runtime.notify, "Endpoints: indexing ...", vim.log.levels.INFO)
    end, M.PROGRESS_DELAY_MS)
    if ok then
      scan.timer = timer
    end
  end
  local cmd = {
    "rg",
    "--files-with-matches",
    "--hidden",
    "-g",
    "*.java",
    "-g",
    "!.git",
    "-e",
    M.CONTROLLER_PATTERN,
    ".",
  }
  local system_opts = { cwd = root, text = true, timeout = M.SCAN_TIMEOUT_MS }
  local function on_result(obj)
    if not scan.active or scans[root] ~= scan then
      return
    end
    if not obj or obj.code == nil or not (obj.code == 0 or obj.code == 1) then
      local err = (obj and obj.stderr and obj.stderr ~= "" and obj.stderr) or "rg failed"
      finish_scan(root, scan, nil, err, runtime)
      return
    end
    collect_listing(root, scan, runtime, obj.stdout or "")
  end
  local ok, err = pcall(runtime.run, cmd, system_opts, function(obj)
    runtime.schedule(function()
      on_result(obj)
    end)
  end)
  if not ok then
    runtime.schedule(function()
      if scan.active and scans[root] == scan then
        finish_scan(root, scan, nil, "failed to run rg: " .. tostring(err), runtime)
      end
    end)
  end
end

---Find endpoints asynchronously. cb(entries, err).
function M.find_async(opts, cb)
  opts = opts or {}
  local runtime = M.get_runtime(opts)
  local roots = M.get_roots(opts)
  if #roots == 0 then
    runtime.schedule(function()
      cb({}, nil)
    end)
    return
  end
  if #roots == 1 then
    find_root_async(roots[1], opts, runtime, cb)
    return
  end
  local results = {}
  local errors = {}
  local pending = #roots
  for idx, root in ipairs(roots) do
    find_root_async(root, opts, runtime, function(entries, err)
      results[idx] = entries or {}
      if err then
        errors[#errors + 1] = err
      end
      pending = pending - 1
      if pending == 0 then
        local merged = {}
        for _, list in ipairs(results) do
          for _, endpoint in ipairs(list) do
            merged[#merged + 1] = endpoint
          end
        end
        sort_endpoints(merged)
        runtime.schedule(function()
          cb(merged, #errors > 0 and errors[1] or nil)
        end)
      end
    end)
  end
end

---Clear in-memory indexes, disk-load tracking and active scan timers.
function M.reset()
  for root, scan in pairs(scans) do
    scan.active = false
    clear_scan_timer(scan, scan.runtime or M.runtime)
    scan.waiters = {}
    scans[root] = nil
  end
  indexes = {}
  disk_loaded = {}
end

---Drop cached state for a root (and its disk cache) or one file path.
function M.invalidate(target, opts)
  if not target then
    return
  end
  local runtime = M.get_runtime(opts or {})
  if scans[target] then
    local scan = scans[target]
    scan.active = false
    clear_scan_timer(scan, scan.runtime or runtime)
    scan.waiters = {}
    scans[target] = nil
  end
  if indexes[target] ~= nil or disk_loaded[target] then
    indexes[target] = nil
    disk_loaded[target] = nil
    pcall(os.remove, cache_path(target, runtime))
  end
  for _, index in pairs(indexes) do
    if index.files[target] ~= nil then
      index.files[target] = nil
    end
  end
end

-- ---------------------------------------------------------------------------
-- Telescope picker

local function default_present(entries, opts, on_select)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local picker_opts = {}
  if opts and opts.query and opts.query ~= "" then
    picker_opts.default_text = opts.query
  end
  local picker
  local prompt_bufnr_ref
  picker = pickers.new(picker_opts, {
    prompt_title = "Endpoints",
    finder = finders.new_table({
      results = entries,
      entry_maker = M.entry_maker,
    }),
    sorter = conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr, map)
      prompt_bufnr_ref = prompt_bufnr
      local function select()
        local entry = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if entry and entry.value then
          on_select(entry.value)
        end
      end
      map("i", "<CR>", select)
      map("n", "<CR>", select)
      return true
    end,
  })
  picker:find()
  return {
    picker = picker,
    close = function()
      if prompt_bufnr_ref then
        pcall(actions.close, prompt_bufnr_ref)
      end
    end,
  }
end

-- Telescope is required lazily above so loading core.java stays cheap at startup.

---Build a Telescope entry for a endpoint row. Preview `col` is 1-based bytes.
function M.entry_maker(endpoint)
  local col = (endpoint.col_byte or 0) + 1
  return {
    value = endpoint,
    display = endpoint.display or endpoint.path,
    ordinal = endpoint.ordinal or endpoint.display or endpoint.path,
    filename = endpoint.filename,
    path = endpoint.filename,
    lnum = endpoint.lnum,
    col = col,
  }
end

local active_handle = nil
local request_seq = 0

---Open the endpoint picker. Repeated calls only let the latest request present.
function M.open(opts)
  opts = opts or {}
  local runtime = M.get_runtime(opts)
  request_seq = request_seq + 1
  local my_seq = request_seq
  if active_handle ~= nil then
    local previous = active_handle
    active_handle = nil
    if previous.close then
      pcall(previous.close, previous)
    end
  end
  runtime.find(opts, function(entries, err)
    if my_seq ~= request_seq then
      return
    end
    if err then
      runtime.notify("Endpoints: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    local handle = runtime.present(entries or {}, { query = opts.query }, function(endpoint)
      local ok, jump_err = runtime.jump(endpoint)
      if not ok and jump_err then
        runtime.notify("Endpoints: " .. tostring(jump_err), vim.log.levels.ERROR)
      end
    end)
    if my_seq == request_seq then
      active_handle = handle
    elseif handle and handle.close then
      pcall(handle.close, handle)
    end
  end)
end

M.runtime.find = function(opts, cb)
  return M.find_async(opts, cb)
end
M.runtime.present = default_present
M.runtime.jump = function(endpoint)
  return require("core.java.actions").jump(endpoint)
end

return M
