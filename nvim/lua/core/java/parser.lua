-- Lightweight structural Java parser for reference resolution.
-- It is not a full Java grammar: it recognizes package/type/member declarations
-- and common local declaration forms, skipping comments/literals via lexer.lua.
-- `parse(source)` never raises; on structural imbalance it returns ok = false.

local lexer = require("core.java.lexer")

local M = {}

local TYPE_KEYWORDS = {
  class = true,
  interface = true,
  enum = true,
  record = true,
}

local MODIFIERS = {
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

local EXCLUDED_PREV = {
  ["return"] = true,
  ["throw"] = true,
  ["new"] = true,
  ["else"] = true,
  ["case"] = true,
  ["yield"] = true,
  ["assert"] = true,
  ["do"] = true,
  ["if"] = true,
  ["while"] = true,
  ["for"] = true,
  ["switch"] = true,
  ["try"] = true,
  ["catch"] = true,
  ["finally"] = true,
  ["break"] = true,
  ["continue"] = true,
  ["extends"] = true,
  ["implements"] = true,
  ["permits"] = true,
  ["package"] = true,
  ["import"] = true,
  ["this"] = true,
  ["super"] = true,
  ["null"] = true,
  ["true"] = true,
  ["false"] = true,
  ["instanceof"] = true,
  ["synchronized"] = true,
  ["default"] = true,
  ["class"] = true,
  ["interface"] = true,
  ["enum"] = true,
  ["record"] = true,
}

local function is_ident(tok)
  return tok ~= nil and tok.kind == "ident"
end

local function match_pair(tokens, open_i, open_ch, close_ch)
  local depth = 0
  for i = open_i, #tokens do
    local tx = tokens[i].text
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

local function match_angle(tokens, open_i)
  local depth = 0
  for i = open_i, #tokens do
    local tx = tokens[i].text
    if tx == "<" then
      depth = depth + 1
    elseif tx == ">" then
      depth = depth - 1
      if depth == 0 then
        return i
      end
    elseif tx == ";" or tx == "{" or tx == "}" then
      return nil
    end
  end
  return nil
end

local function parse_annotation(tokens, at_i, limit)
  -- tokens[at_i] == "@"
  local i = at_i + 1
  local segments = {}
  while i <= limit and is_ident(tokens[i]) do
    segments[#segments + 1] = tokens[i].text
    i = i + 1
    if i <= limit and tokens[i].text == "." then
      i = i + 1
    else
      break
    end
  end
  if #segments == 0 then
    return nil, at_i + 1
  end
  local end_tok = i - 1
  local args_from, args_to
  if i <= limit and tokens[i].text == "(" then
    local close = match_pair(tokens, i, "(", ")")
    if close then
      args_from, args_to = i, close
      end_tok = close
      i = close + 1
    end
  end
  local qualified_name = table.concat(segments, ".")
  return {
    name = segments[#segments],
    qualified_name = qualified_name,
    start_tok = at_i,
    end_tok = end_tok,
    args_from = args_from,
    args_to = args_to,
  }, i
end

local function scan_mods(tokens, i, limit)
  local annotations = {}
  while i <= limit do
    local tk = tokens[i]
    if tk.text == "@" then
      if tokens[i + 1] and tokens[i + 1].text == "interface" then
        break
      end
      local ann, next_i = parse_annotation(tokens, i, limit)
      if ann then
        annotations[#annotations + 1] = ann
      end
      i = next_i
    elseif tk.kind == "ident" and MODIFIERS[tk.text] then
      i = i + 1
    else
      break
    end
  end
  return i, annotations
end

local function skip_mods(tokens, i, limit)
  local next_i = scan_mods(tokens, i, limit)
  return next_i
end

local function skip_annotation(tokens, i, limit)
  -- Used by local declaration scanning, which does not need annotation nodes.
  i = i + 1
  while i <= limit and is_ident(tokens[i]) do
    i = i + 1
    if i <= limit and tokens[i].text == "." then
      i = i + 1
    else
      break
    end
  end
  if i <= limit and tokens[i].text == "(" then
    local close = match_pair(tokens, i, "(", ")")
    if close then
      i = close + 1
    end
  end
  return i
end

---Split token range [s, e] on top-level separators (single-char strings in seps).
---Tracks (), [], {}, and optionally <> brackets.
local function split_top_level(tokens, s, e, seps, track_angle)
  local parts = {}
  local start_i = s
  local par, brk, brc, ang = 0, 0, 0, 0
  local i = s
  while i <= e do
    local tx = tokens[i].text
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
    elseif track_angle and tx == "<" then
      ang = ang + 1
    elseif track_angle and tx == ">" then
      ang = math.max(0, ang - 1)
    end
    if par == 0 and brk == 0 and brc == 0 and ang == 0 and seps[tx] then
      parts[#parts + 1] = { s = start_i, e = i - 1 }
      start_i = i + 1
    end
    i = i + 1
  end
  if start_i <= e then
    parts[#parts + 1] = { s = start_i, e = e }
  elseif #parts > 0 and start_i == e + 1 and tokens[e] and seps[tokens[e].text] then
    -- trailing separator: ignore
  end
  return parts
end

local function last_ident_in_range(tokens, s, e)
  local found
  for i = s, e do
    if is_ident(tokens[i]) then
      found = i
    end
  end
  return found
end

---Parse a parameter list between paren indices open_i/close_i.
---Returns list of { name, tok, kind }.
local function parse_params(tokens, open_i, close_i)
  local out = {}
  if not open_i or not close_i or close_i <= open_i then
    return out
  end
  local parts = split_top_level(tokens, open_i + 1, close_i - 1, { [","] = true }, true)
  for _, part in ipairs(parts) do
    local s, e = part.s, part.e
    -- truncate at first top-level '=' (for for-init / try resources)
    local par, brk, brc, ang = 0, 0, 0, 0
    local cutoff = e
    for i = s, e do
      local tx = tokens[i].text
      if tx == "(" then par = par + 1
      elseif tx == ")" then par = math.max(0, par - 1)
      elseif tx == "[" then brk = brk + 1
      elseif tx == "]" then brk = math.max(0, brk - 1)
      elseif tx == "{" then brc = brc + 1
      elseif tx == "}" then brc = math.max(0, brc - 1)
      elseif tx == "<" then ang = ang + 1
      elseif tx == ">" then ang = math.max(0, ang - 1)
      elseif tx == "=" and par == 0 and brk == 0 and brc == 0 and ang == 0 then
        cutoff = i - 1
        break
      end
    end
    local ni = last_ident_in_range(tokens, s, cutoff)
    if ni then
      -- skip bare keywords used as modifiers only
      local txt = tokens[ni].text
      if not MODIFIERS[txt] and txt ~= "var" then
        out[#out + 1] = { name = txt, tok = ni, kind = "param" }
      end
    end
  end
  return out
end

---Parse a field declaration token range [s, e] (no semicolon).
local function parse_field_decls(tokens, s, e, add_direct)
  if s > e then
    return
  end
  -- Split declarators. Angle tracking is enabled before the first '=' only:
  -- later comparison expressions must not hide commas.
  local parts = {}
  local start_i = s
  local par, brk, brc, ang = 0, 0, 0, 0
  local expr_mode = false
  local new_ctx = false
  local i = s
  while i <= e do
    local tx = tokens[i].text
    if tx == "(" then
      if new_ctx and par == 0 and ang == 0 then
        new_ctx = false
      end
      par = par + 1
    elseif tx == ")" then par = math.max(0, par - 1)
    elseif tx == "[" then brk = brk + 1
    elseif tx == "]" then brk = math.max(0, brk - 1)
    elseif tx == "{" then brc = brc + 1
    elseif tx == "}" then brc = math.max(0, brc - 1)
    elseif tx == "new" and tokens[i].kind == "ident" and par == 0 and brc == 0 then
      new_ctx = true
    elseif (not expr_mode or new_ctx or (tokens[i - 1] and tokens[i - 1].text == ".")) and tx == "<" then
      ang = ang + 1
    elseif (not expr_mode or new_ctx or ang > 0) and tx == ">" then
      ang = math.max(0, ang - 1)
    elseif tx == "=" and par == 0 and brk == 0 and brc == 0 and ang == 0 then
      expr_mode = true
    end
    if tx == "{" and new_ctx and par == 0 and ang == 0 then
      new_ctx = false
    end
    if tx == "," and par == 0 and brk == 0 and brc == 0 and ang == 0 then
      parts[#parts + 1] = { s = start_i, e = i - 1 }
      start_i = i + 1
    end
    i = i + 1
  end
  if start_i <= e then
    parts[#parts + 1] = { s = start_i, e = e }
  end

  for _, part in ipairs(parts) do
    local s2, e2 = part.s, part.e
    -- cut at first top-level '=' or '[' (array declarator) after an identifier
    local cutoff = e2
    local par2, brk2, brc2, ang2 = 0, 0, 0, 0
    local expr2 = false
    for i = s2, e2 do
      local tx = tokens[i].text
      if tx == "(" then par2 = par2 + 1
      elseif tx == ")" then par2 = math.max(0, par2 - 1)
      elseif tx == "[" then
        if par2 == 0 and brc2 == 0 and ang2 == 0 then
          -- array brackets after declarator name: stop before them
          cutoff = i - 1
          break
        end
        brk2 = brk2 + 1
      elseif tx == "]" then brk2 = math.max(0, brk2 - 1)
      elseif tx == "{" then brc2 = brc2 + 1
      elseif tx == "}" then brc2 = math.max(0, brc2 - 1)
      elseif not expr2 and tx == "<" then ang2 = ang2 + 1
      elseif not expr2 and tx == ">" then ang2 = math.max(0, ang2 - 1)
      elseif tx == "=" and par2 == 0 and brk2 == 0 and brc2 == 0 and ang2 == 0 then
        expr2 = true
        cutoff = i - 1
        break
      end
    end
    local ni = last_ident_in_range(tokens, s2, cutoff)
    if ni then
      local name = tokens[ni].text
      if not MODIFIERS[name] and not EXCLUDED_PREV[name] then
        add_direct(name, ni, "field")
      end
    end
  end
end

---@param source string
---@return table
function M.parse(source)
  local tokens = lexer.tokenize(source or "")
  local parse_error = false
  local package_segments = {}
  local imports = {}
  local static_import_owners = {}
  local seen_static_owners = {}
  local all_types = {}
  local top_types = {}
  local extra_spans = {}

  local function add_direct(node, name, tok_i, kind, ref)
    local slot = node.direct[name]
    if not slot then
      slot = {}
      node.direct[name] = slot
    end
    slot[#slot + 1] = { kind = kind, tok = tok_i, ref = ref }
  end

  -- Parse package declaration before first '{'.
  for i = 1, #tokens do
    local tx = tokens[i].text
    if tx == "{" then
      break
    end
    if tokens[i].kind == "ident" and tx == "package" and (i == 1 or tokens[i - 1].text ~= ".") then
      local segs = {}
      local j = i + 1
      while j <= #tokens and tokens[j].text ~= ";" do
        if tokens[j].kind == "ident" then
          segs[#segs + 1] = tokens[j].text
        end
        j = j + 1
      end
      package_segments = segs
      break
    end
  end

  -- Forward declarations
  local parse_type_at, parse_type_members

  local function parse_enum_constants(node, i, limit)
    while i < limit do
      local tk = tokens[i]
      if tk.text == "@" then
        i = skip_annotation(tokens, i, limit - 1)
      elseif tk.text == ";" then
        return i + 1
      elseif tk.text == "}" then
        return i
      elseif tk.kind == "ident" then
        add_direct(node, tk.text, i, "enum_constant")
        node.enum_constants[#node.enum_constants + 1] = { name = tk.text, tok = i }
        i = i + 1
        if i < limit and tokens[i].text == "(" then
          local close = match_pair(tokens, i, "(", ")")
          if not close then
            parse_error = true
            return limit
          end
          i = close + 1
        end
        if i < limit and tokens[i].text == "{" then
          local open = i
          local close = match_pair(tokens, i, "{", "}")
          if not close then
            parse_error = true
            return limit
          end
          extra_spans[#extra_spans + 1] = {
            kind = "anonymous",
            start_tok = open,
            end_tok = close,
          }
          i = close + 1
        end
        if i < limit and tokens[i].text == "," then
          i = i + 1
        elseif i < limit and tokens[i].text == ";" then
          return i + 1
        elseif i < limit and tokens[i].text == "}" then
          return i
        else
          -- tolerate trailing tokens
        end
      else
        return i
      end
    end
    return i
  end

  parse_type_members = function(node, i, limit)
    while i < limit do
      local tk = tokens[i]
      if tk.text == ";" then
        i = i + 1
      else
        local j, annotations = scan_mods(tokens, i, limit - 1)
        -- method/constructor type parameters after modifiers
        if j < limit and tokens[j].text == "<" then
          local close = match_angle(tokens, j)
          if close then
            local extra
            j, extra = scan_mods(tokens, close + 1, limit - 1)
            for _, ann in ipairs(extra) do
              annotations[#annotations + 1] = ann
            end
          end
        end
        if j >= limit then
          break
        end

        local jt = tokens[j]
        local nested_kind = nil
        if jt.kind == "ident" and TYPE_KEYWORDS[jt.text] and tokens[j + 1] and is_ident(tokens[j + 1]) then
          nested_kind = true
        elseif jt.text == "@" and tokens[j + 1] and tokens[j + 1].text == "interface" then
          nested_kind = true
        end

        if nested_kind then
          local child, child_end = parse_type_at(j, node, annotations)
          if child then
            node.children[#node.children + 1] = child
            add_direct(node, child.name, child.name_tok, "type", child)
            i = child_end + 1
          else
            parse_error = true
            break
          end
        else
          -- Scan member header/body.
          local scan = j
          local seen_eq = false
          local done = false
          while scan < limit do
            local tx = tokens[scan].text
            if tx == "(" then
              if not seen_eq and scan > j and is_ident(tokens[scan - 1]) then
                -- method/constructor
                local name_i = scan - 1
                local pclose = match_pair(tokens, scan, "(", ")")
                if not pclose then
                  parse_error = true
                  return
                end
                local params = parse_params(tokens, scan, pclose)
                local k = pclose + 1
                local body_open, body_close, is_default_expr = nil, nil, false
                if k < limit and tokens[k].text == "default" then
                  -- annotation element default value: skip to ';'
                  is_default_expr = true
                  while k < limit and tokens[k].text ~= ";" do
                    if tokens[k].text == "{" then
                      local close = match_pair(tokens, k, "{", "}")
                      k = close and (close + 1) or (k + 1)
                    elseif tokens[k].text == "(" then
                      local close = match_pair(tokens, k, "(", ")")
                      k = close and (close + 1) or (k + 1)
                    else
                      k = k + 1
                    end
                  end
                else
                  while k < limit do
                    local kt = tokens[k].text
                    if kt == "{" then
                      body_open = k
                      break
                    elseif kt == ";" then
                      break
                    elseif kt == "(" then
                      local close = match_pair(tokens, k, "(", ")")
                      k = close and close or k
                    elseif kt == "<" then
                      local close = match_angle(tokens, k)
                      if close then k = close end
                    end
                    k = k + 1
                  end
                end
                local method = {
                  name = tokens[name_i].text,
                  name_tok = name_i,
                  params = params,
                  param_open = scan,
                  param_close = pclose,
                  body_start = body_open,
                  body_end = nil,
                  is_constructor = (tokens[name_i].text == node.name and not seen_eq),
                  annotations = annotations,
                }
                if body_open then
                  body_close = match_pair(tokens, body_open, "{", "}")
                  if not body_close then
                    parse_error = true
                    return
                  end
                  method.body_end = body_close
                  i = body_close + 1
                elseif is_default_expr then
                  i = (k < limit and tokens[k].text == ";" and k + 1) or k
                else
                  i = (k < limit and tokens[k].text == ";" and k + 1) or (k + 1)
                end
                node.methods[#node.methods + 1] = method
                add_direct(node, method.name, name_i, "method", method)
                done = true
                break
              elseif seen_eq then
                local pclose = match_pair(tokens, scan, "(", ")")
                if pclose then
                  scan = pclose
                end
              else
                local pclose = match_pair(tokens, scan, "(", ")")
                if pclose then
                  scan = pclose
                end
              end
              scan = scan + 1
            elseif tx == "=" and not seen_eq then
              seen_eq = true
              scan = scan + 1
            elseif tx == "{" then
              local bclose = match_pair(tokens, scan, "{", "}")
              if not bclose then
                parse_error = true
                return
              end
              if not seen_eq then
                -- compact record constructor: `Foo { ... }`
                if j == scan - 1 and is_ident(tokens[j]) and tokens[j].text == node.name then
                  local method = {
                    name = tokens[j].text,
                    name_tok = j,
                    params = {},
                    body_start = scan,
                    body_end = bclose,
                    is_constructor = true,
                    annotations = annotations,
                  }
                  node.methods[#node.methods + 1] = method
                  add_direct(node, method.name, j, "method", method)
                else
                  -- instance/static initializer block
                  extra_spans[#extra_spans + 1] = {
                    kind = "initializer",
                    start_tok = scan,
                    end_tok = bclose,
                  }
                end
                i = bclose + 1
                done = true
                break
              else
                -- initializer expression containing braces (lambda/anon/array init)
                scan = bclose + 1
              end
            elseif tx == ";" then
              parse_field_decls(tokens, j, scan - 1, function(name, tok_i, kind)
                add_direct(node, name, tok_i, kind)
                node.fields[#node.fields + 1] = { name = name, tok = tok_i }
              end)
              i = scan + 1
              done = true
              break
            elseif tx == "}" then
              -- malformed; stop
              i = scan + 1
              done = true
              break
            else
              scan = scan + 1
            end
          end
          if not done then
            -- reached limit without terminator
            break
          end
        end
      end
    end
  end

  parse_type_at = function(kw_i, parent, annotations)
    local start_i = kw_i
    local kw = tokens[kw_i] and tokens[kw_i].text
    local kind, name_i
    if kw == "@" and tokens[kw_i + 1] and tokens[kw_i + 1].text == "interface" then
      kind = "annotation"
      name_i = kw_i + 2
    elseif kw and TYPE_KEYWORDS[kw] then
      kind = kw
      name_i = kw_i + 1
    else
      return nil, kw_i
    end
    if not tokens[name_i] or not is_ident(tokens[name_i]) then
      return nil, kw_i
    end
    local name_tok = tokens[name_i]
    local node = {
      name = name_tok.text,
      kind = kind,
      name_row = name_tok.row,
      name_col = name_tok.col,
      name_tok = name_i,
      start_tok = start_i,
      parent = parent,
      children = {},
      methods = {},
      fields = {},
      enum_constants = {},
      record_components = {},
      direct = {},
      annotations = annotations or {},
    }
    node.fqn_segments = {}
    if parent then
      vim.list_extend(node.fqn_segments, parent.fqn_segments)
    else
      vim.list_extend(node.fqn_segments, package_segments)
    end
    node.fqn_segments[#node.fqn_segments + 1] = node.name

    local i = name_i + 1
    if tokens[i] and tokens[i].text == "<" then
      local close = match_angle(tokens, i)
      if close then
        i = close + 1
      end
    end
    if kind == "record" and tokens[i] and tokens[i].text == "(" then
      local close = match_pair(tokens, i, "(", ")")
      if close then
        node.record_components = parse_params(tokens, i, close)
        for _, comp in ipairs(node.record_components) do
          add_direct(node, comp.name, comp.tok, "record_component")
        end
        i = close + 1
      end
    end
    -- find body '{'
    while i <= #tokens do
      local tx = tokens[i].text
      if tx == "{" then
        break
      elseif tx == ";" then
        node.end_tok = i
        all_types[#all_types + 1] = node
        return node, i
      elseif tx == "(" then
        local close = match_pair(tokens, i, "(", ")")
        if close then
          i = close
        end
      elseif tx == "<" then
        local close = match_angle(tokens, i)
        if close then
          i = close
        end
      end
      i = i + 1
    end
    if not tokens[i] or tokens[i].text ~= "{" then
      return nil, i - 1
    end
    local body_open = i
    local body_close = match_pair(tokens, body_open, "{", "}")
    if not body_close then
      parse_error = true
      return nil, #tokens
    end
    node.body_start = body_open
    node.body_end = body_close
    node.end_tok = body_close
    all_types[#all_types + 1] = node

    if kind == "enum" then
      local after = parse_enum_constants(node, body_open + 1, body_close)
      parse_type_members(node, after, body_close)
    else
      parse_type_members(node, body_open + 1, body_close)
    end
    return node, body_close
  end

  -- Top-level declarations.
  local i = 1
  while i <= #tokens do
    local tk = tokens[i]
    if tk.text == ";" then
      i = i + 1
    elseif tk.kind == "ident" and (tk.text == "package" or tk.text == "import") then
      if tk.text == "import" then
        local semi = i + 1
        while semi <= #tokens and tokens[semi].text ~= ";" do
          semi = semi + 1
        end
        if semi <= #tokens then
          local j = i + 1
          local is_static = tokens[j] and tokens[j].text == "static"
          if is_static then
            j = j + 1
          end
          local segs = {}
          local wildcard = false
          local valid = true
          while j < semi do
            local t = tokens[j]
            if t.kind ~= "ident" then
              valid = false
              break
            end
            segs[#segs + 1] = t.text
            j = j + 1
            if j < semi then
              if tokens[j].text ~= "." then
                valid = false
                break
              end
              j = j + 1
              if j == semi then
                valid = false
                break
              end
              if tokens[j].text == "*" then
                wildcard = true
                j = j + 1
                if j ~= semi then
                  valid = false
                end
                break
              end
            end
          end
          if valid and #segs > 0 then
            if not is_static then
              if not wildcard then
                imports[#imports + 1] = table.concat(segs, ".")
              end
            else
              local owner_count = wildcard and #segs or (#segs - 1)
              if owner_count >= 2 then
                local owner = table.concat(segs, ".", 1, owner_count)
                if not seen_static_owners[owner] then
                  seen_static_owners[owner] = true
                  static_import_owners[#static_import_owners + 1] = owner
                end
              end
            end
          end
        end
      end
      while i <= #tokens and tokens[i].text ~= ";" do
        i = i + 1
      end
      i = i + 1
    else
      local j, annotations = scan_mods(tokens, i, #tokens)
      if j > i then
        i = j
      end
      local jt = tokens[i]
      if not jt then
        break
      end
      local is_type = (jt.kind == "ident" and TYPE_KEYWORDS[jt.text] and tokens[i + 1] and is_ident(tokens[i + 1]))
        or (jt.text == "@" and tokens[i + 1] and tokens[i + 1].text == "interface")
      if is_type then
        local node, end_i = parse_type_at(i, nil, annotations)
        if not node then
          parse_error = true
          break
        end
        top_types[#top_types + 1] = node
        i = end_i + 1
      else
        i = i + 1
      end
    end
  end

  -- Structural balance check for (), {}, [] to flag malformed files.
  local par, brk, brc = 0, 0, 0
  for _, tk in ipairs(tokens) do
    local tx = tk.text
    if tx == "(" then par = par + 1
    elseif tx == ")" then par = par - 1
    elseif tx == "[" then brk = brk + 1
    elseif tx == "]" then brk = brk - 1
    elseif tx == "{" then brc = brc + 1
    elseif tx == "}" then brc = brc - 1
    end
    if par < 0 or brk < 0 or brc < 0 then
      parse_error = true
      break
    end
  end
  if par ~= 0 or brk ~= 0 or brc ~= 0 then
    parse_error = true
  end

  -- Collect local/anonymous type spans anywhere in the source for copy safety
  -- and local-declaration search exclusion.
  local known_type_starts = {}
  for _, node in ipairs(all_types) do
    known_type_starts[node.start_tok] = true
  end
  local ei = 1
  local anonymous_skip = {}
  while ei <= #tokens do
    if anonymous_skip[ei] then
      ei = anonymous_skip[ei] + 1
    else
      local tk = tokens[ei]
      local prev_tok = tokens[ei - 1]
      if tk.kind == "ident" and TYPE_KEYWORDS[tk.text] and is_ident(tokens[ei + 1])
        and not known_type_starts[ei] and not (prev_tok and prev_tok.text == "@") then
        -- local type declaration: find its body
        local h = ei + 2
        if tokens[h] and tokens[h].text == "<" then
          local close = match_angle(tokens, h)
          if close then h = close + 1 end
        end
        local body_open
        while h <= #tokens do
          local tx = tokens[h].text
          if tx == "{" then body_open = h; break
          elseif tx == "(" then
            local close = match_pair(tokens, h, "(", ")")
            if close then h = close end
          elseif tx == ";" then break end
          h = h + 1
        end
        if body_open then
          local body_close = match_pair(tokens, body_open, "{", "}")
          if body_close then
            extra_spans[#extra_spans + 1] = {
              kind = "local_type",
              start_tok = ei,
              end_tok = body_close,
              name = tokens[ei + 1].text,
              name_tok = ei + 1,
            }
            ei = body_close + 1
          else
            ei = ei + 1
          end
        else
          ei = ei + 1
        end
      elseif tk.kind == "ident" and tk.text == "new" then
        local h = ei + 1
        local is_array = false
        -- skip type tokens / generic args
        while h <= #tokens do
          local tx = tokens[h].text
          if tx == "(" or tx == "{" or tx == ";" then break
          elseif tx == "<" then
            local close = match_angle(tokens, h)
            if close then h = close end
          elseif tx == "[" or tx == "]" then
            is_array = true
          end
          h = h + 1
        end
        local arg_open, pclose
        if h <= #tokens and tokens[h].text == "(" then
          arg_open = h
          pclose = match_pair(tokens, h, "(", ")")
          if pclose then h = pclose + 1 end
        end
        -- array creation `new T[] { ... }`
        while h <= #tokens and (tokens[h].text == "[" or tokens[h].text == "]") do
          is_array = true
          h = h + 1
        end
        if h <= #tokens and tokens[h].text == "{" then
          if is_array then
            -- `new T[] { ... }` is an array initializer, not an anonymous
            -- class body; keep scanning inside it for nested `new ... { }`.
            ei = ei + 1
          else
            local bclose = match_pair(tokens, h, "{", "}")
            if bclose then
              extra_spans[#extra_spans + 1] = {
                kind = "anonymous",
                -- Constructor arguments belong to the enclosing scope; only the
                -- class body itself is inside the anonymous class.
                start_tok = h,
                end_tok = bclose,
              }
              anonymous_skip[h] = bclose
              if arg_open and pclose and pclose > arg_open + 1 then
                -- Scan constructor arguments for nested anonymous/local types.
                ei = arg_open + 1
              else
                ei = bclose + 1
              end
            else
              ei = ei + 1
            end
          end
        else
          ei = ei + 1
        end
      else
        ei = ei + 1
      end
    end
  end

  local declared_type_fqns = {}
  local seen_declared = {}
  for _, node in ipairs(all_types) do
    if node.fqn_segments and #node.fqn_segments > 0 then
      local fqn = table.concat(node.fqn_segments, ".")
      if not seen_declared[fqn] then
        seen_declared[fqn] = true
        declared_type_fqns[#declared_type_fqns + 1] = fqn
      end
    end
  end

  return {
    ok = not parse_error,
    err = parse_error and "unbalanced or malformed Java source" or nil,
    tokens = tokens,
    package = package_segments,
    imports = imports,
    static_import_owners = static_import_owners,
    declared_type_fqns = declared_type_fqns,
    types = top_types,
    all_types = all_types,
    extra_spans = extra_spans,
  }
end

---Return spans among parse_result.extra_spans contained in [s, e].
function M.spans_within(parse_result, s, e)
  local out = {}
  for _, sp in ipairs(parse_result.extra_spans or {}) do
    if sp.start_tok >= s and sp.end_tok <= e then
      out[#out + 1] = sp
    end
  end
  return out
end

local function covered_by_spans(tok_i, spans)
  for _, sp in ipairs(spans) do
    if tok_i >= sp.start_tok and tok_i <= sp.end_tok then
      return true
    end
  end
  return false
end

local function varargs_before(tokens, i)
  return tokens[i - 1] and tokens[i - 1].text == "."
    and tokens[i - 2] and tokens[i - 2].text == "."
    and tokens[i - 3] and tokens[i - 3].text == "."
end

local function is_type_prefixed(tokens, name_i)
  local prev = tokens[name_i - 1]
  if not prev then
    return false
  end
  if prev.kind == "ident" then
    return not EXCLUDED_PREV[prev.text] or prev.text == "var"
  end
  return prev.text == ">" or prev.text == "]" or varargs_before(tokens, name_i)
end

local function previous_declarator_ok(tokens, token_i, limit, depth)
  depth = depth or 0
  if depth > 8 then
    return false
  end
  -- token_i points at a comma before the candidate name
  local par, brk, brc = 0, 0, 0
  local s = token_i - 1
  local stop = nil
  local j = token_i - 1
  while j >= 1 and j >= limit do
    local tx = tokens[j].text
    if tx == ")" then par = par + 1
    elseif tx == "(" then
      if par == 0 then stop = j; break end
      par = par - 1
    elseif tx == "]" then brk = brk + 1
    elseif tx == "[" then
      if brk == 0 then stop = j; break end
      brk = brk - 1
    elseif tx == "}" then brc = brc + 1
    elseif tx == "{" then
      if brc == 0 then stop = j; break end
      brc = brc - 1
    elseif par == 0 and brk == 0 and brc == 0 and (tx == ";" or tx == ",") then
      stop = j
      break
    end
    if par == 0 and brk == 0 and brc == 0 then
      s = j
    end
    j = j - 1
  end
  if not stop then s = math.max(1, limit) end
  local seg_s = stop and (stop + 1) or s
  local seg_e = token_i - 1
  -- find previous declarator's name: last ident before a top-level '='
  local cutoff = seg_e
  local p2, b2, c2, a2 = 0, 0, 0, 0
  for k = seg_s, seg_e do
    local tx = tokens[k].text
    if tx == "(" then p2 = p2 + 1
    elseif tx == ")" then p2 = math.max(0, p2 - 1)
    elseif tx == "[" then b2 = b2 + 1
    elseif tx == "]" then b2 = math.max(0, b2 - 1)
    elseif tx == "{" then c2 = c2 + 1
    elseif tx == "}" then c2 = math.max(0, c2 - 1)
    elseif tx == "<" then a2 = a2 + 1
    elseif tx == ">" then a2 = math.max(0, a2 - 1)
    elseif tx == "=" and p2 == 0 and b2 == 0 and c2 == 0 and a2 == 0 then
      cutoff = k - 1
      break
    end
  end
  local ni = last_ident_in_range(tokens, seg_s, cutoff)
  if not ni then
    return false
  end
  if is_type_prefixed(tokens, ni) then
    return true
  end
  local p = tokens[ni - 1]
  if p and p.text == "," then
    return previous_declarator_ok(tokens, ni - 1, limit, depth + 1)
  end
  return false
end

---Find declarations of `name` inside a method/constructor.
---@param parse_result table
---@param method table
---@param name string
---@return table[] list of {tok=index, row, col, kind}
function M.find_local_declarations(parse_result, method, name)
  local tokens = parse_result.tokens
  local results = {}
  local seen = {}

  local function add(tok_i, kind, row, col)
    if not tok_i or seen[tok_i] then
      return
    end
    seen[tok_i] = true
    local tk = tokens[tok_i]
    results[#results + 1] = {
      tok = tok_i,
      row = row or tk.row,
      col = col or tk.col,
      kind = kind,
      name = name,
    }
  end

  -- formal parameters
  for _, p in ipairs(method.params or {}) do
    if p.name == name then
      add(p.tok, "param")
    end
  end

  if not method.body_start or not method.body_end then
    return results
  end

  local bs, be = method.body_start + 1, method.body_end - 1
  local ignore = M.spans_within(parse_result, bs, be)

  -- helper to parse parameter-like paren content
  local function add_params_in(open_i, close_i, kind)
    for _, p in ipairs(parse_params(tokens, open_i, close_i)) do
      if p.name == name then
        add(p.tok, kind or "local")
      end
    end
  end

  local function add_lambda_single(ident_i)
    if tokens[ident_i] and tokens[ident_i].text == name then
      add(ident_i, "lambda_param")
    end
  end

  -- Scan body for parameter-like regions and instanceof patterns.
  local i = bs
  while i <= be do
    if not covered_by_spans(i, ignore) then
      local tk = tokens[i]
      local tx = tk.text
      if tk.kind == "ident" and (tx == "for" or tx == "catch" or tx == "try") then
        if tokens[i + 1] and tokens[i + 1].text == "(" then
          local close = match_pair(tokens, i + 1, "(", ")")
          if close then
            if tx == "for" then
              -- enhanced for: ... : ...
              local colon = nil
              local par, brk, brc, ang = 0, 0, 0, 0
              for k = i + 2, close - 1 do
                local t2 = tokens[k].text
                if t2 == "(" then par = par + 1
                elseif t2 == ")" then par = math.max(0, par - 1)
                elseif t2 == "[" then brk = brk + 1
                elseif t2 == "]" then brk = math.max(0, brk - 1)
                elseif t2 == "{" then brc = brc + 1
                elseif t2 == "}" then brc = math.max(0, brc - 1)
                elseif t2 == "<" then ang = ang + 1
                elseif t2 == ">" then ang = math.max(0, ang - 1)
                elseif t2 == ":" and par == 0 and brk == 0 and brc == 0 and ang == 0 then
                  colon = k
                  break
                end
              end
              if colon then
                -- parse left side as one param
                local ni = last_ident_in_range(tokens, i + 2, colon - 1)
                if ni and tokens[ni].text == name then
                  add(ni, "enhanced_for")
                end
              else
                local parts = split_top_level(tokens, i + 2, close - 1, { [";"] = true }, true)
                local first = parts[1]
                if first then
                  local p2 = split_top_level(tokens, first.s, first.e, { [","] = true }, true)
                  for _, d in ipairs(p2) do
                    local cutoff = d.e
                    local a2, b2, c2, g2 = 0, 0, 0, 0
                    for k = d.s, d.e do
                      local t3 = tokens[k].text
                      if t3 == "(" then a2 = a2 + 1
                      elseif t3 == ")" then a2 = math.max(0, a2 - 1)
                      elseif t3 == "[" then b2 = b2 + 1
                      elseif t3 == "]" then b2 = math.max(0, b2 - 1)
                      elseif t3 == "{" then c2 = c2 + 1
                      elseif t3 == "}" then c2 = math.max(0, c2 - 1)
                      elseif t3 == "<" then g2 = g2 + 1
                      elseif t3 == ">" then g2 = math.max(0, g2 - 1)
                      elseif t3 == "=" and a2 == 0 and b2 == 0 and c2 == 0 and g2 == 0 then
                        cutoff = k - 1
                        break
                      end
                    end
                    local ni = last_ident_in_range(tokens, d.s, cutoff)
                    if ni and tokens[ni].text == name then
                      add(ni, "local")
                    end
                  end
                end
              end
            elseif tx == "catch" then
              add_params_in(i + 1, close, "catch_param")
            else -- try resources
              local parts = split_top_level(tokens, i + 2, close - 1, { [";"] = true }, true)
              for _, part in ipairs(parts) do
                local cutoff = part.e
                local a2, b2, c2, g2 = 0, 0, 0, 0
                for k = part.s, part.e do
                  local t3 = tokens[k].text
                  if t3 == "(" then a2 = a2 + 1
                  elseif t3 == ")" then a2 = math.max(0, a2 - 1)
                  elseif t3 == "[" then b2 = b2 + 1
                  elseif t3 == "]" then b2 = math.max(0, b2 - 1)
                  elseif t3 == "{" then c2 = c2 + 1
                  elseif t3 == "}" then c2 = math.max(0, c2 - 1)
                  elseif t3 == "<" then g2 = g2 + 1
                  elseif t3 == ">" then g2 = math.max(0, g2 - 1)
                  elseif t3 == "=" and a2 == 0 and b2 == 0 and c2 == 0 and g2 == 0 then
                    cutoff = k - 1
                    break
                  end
                end
                local ni = last_ident_in_range(tokens, part.s, cutoff)
                if ni and tokens[ni].text == name then
                  add(ni, "resource")
                end
              end
            end
            i = close + 1
            goto continue
          end
        end
      elseif tx == "->" then
        -- not tokenized as combined; handled below
      elseif tk.kind == "ident" and tx == "instanceof" then
        -- Parse a type, then an optional pattern variable.
        local h = i + 1
        while h <= be and tokens[h].text == "@" do
          h = skip_annotation(tokens, h, be)
        end
        if h <= be and is_ident(tokens[h]) then
          h = h + 1
          while h <= be do
            local t2 = tokens[h]
            if t2.text == "." and tokens[h + 1] and is_ident(tokens[h + 1]) then
              h = h + 2
            elseif t2.text == "<" then
              local close = match_angle(tokens, h)
              if close then h = close + 1 else break end
            elseif t2.text == "[" and tokens[h + 1] and tokens[h + 1].text == "]" then
              h = h + 2
            else
              break
            end
          end
          if h <= be and is_ident(tokens[h]) and not EXCLUDED_PREV[tokens[h].text] then
            if tokens[h].text == name then
              add(h, "pattern")
            end
            i = h + 1
            goto continue
          end
        end
      elseif tk.kind == "ident" and tx == "case" then
        -- simple switch pattern: case Type name -> / when / :
        local h = i + 1
        local last_ident = nil
        while h <= be do
          local t2 = tokens[h]
          local s2 = t2.text
          if (s2 == "-" and tokens[h + 1] and tokens[h + 1].text == ">")
            or s2 == "->" or s2 == ":" or s2 == "when" then
            break
          elseif s2 == "(" then
            local close = match_pair(tokens, h, "(", ")")
            h = close and close or h
          elseif s2 == "<" then
            local close = match_angle(tokens, h)
            if close then h = close end
          elseif is_ident(t2) and not EXCLUDED_PREV[s2] then
            last_ident = h
          end
          h = h + 1
        end
        if last_ident and tokens[last_ident].text == name and is_type_prefixed(tokens, last_ident) then
          add(last_ident, "pattern")
        end
      end
    end
    i = i + 1
    ::continue::
  end

  -- Lambda single parameter `x ->` and parenthesized `(x, y) ->`
  for k = bs, be do
    if not covered_by_spans(k, ignore) then
      local tk = tokens[k]
      if is_ident(tk) and tokens[k + 1] and tokens[k + 1].text == "-" and tokens[k + 2] and tokens[k + 2].text == ">" then
        -- ensure not preceded by ')' (that is parenthesized params handled below)
        local prev = tokens[k - 1]
        local prev_ok = (not prev)
          or (prev.kind ~= "ident" and prev.text ~= ")" and prev.text ~= "]")
          or (prev.kind == "ident" and (prev.text == "return" or prev.text == "yield" or prev.text == "throw" or prev.text == "else"))
        if prev_ok then
          add_lambda_single(k)
        end
      elseif tk.text == ")" and tokens[k + 1] and tokens[k + 1].text == "-" and tokens[k + 2] and tokens[k + 2].text == ">" then
        -- find matching '(' backwards
        local depth = 1
        local j = k - 1
        while j >= bs do
          if tokens[j].text == ")" then depth = depth + 1
          elseif tokens[j].text == "(" then
            depth = depth - 1
            if depth == 0 then break end
          end
          j = j - 1
        end
        if j >= bs then
          add_params_in(j, k, "lambda_param")
        end
      end
    end
  end

  -- General local variable declarations matching `name`.
  for k = bs, be do
    local tk = tokens[k]
    if tk.kind == "ident" and tk.text == name and not covered_by_spans(k, ignore) then
      local prev = tokens[k - 1]
      local nxt = tokens[k + 1]
      local next_ok = nxt and (nxt.text == "=" or nxt.text == ";" or nxt.text == ","
        or nxt.text == "[" or nxt.text == ":")
      if next_ok then
        local decl_ok = false
        if prev then
          if prev.kind == "ident" then
            decl_ok = not EXCLUDED_PREV[prev.text]
          elseif prev.text == ">" or prev.text == "]" or varargs_before(tokens, k) then
            decl_ok = true
          elseif prev.text == "," then
            decl_ok = previous_declarator_ok(tokens, k - 1, bs)
          end
        end
        if decl_ok then
          add(k, "local")
        end
      end
    end
  end

  table.sort(results, function(a, b)
    return a.tok < b.tok
  end)
  return results
end

return M
