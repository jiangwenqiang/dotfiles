-- Minimal Java lexer for structural reference resolution.
-- Comments and literals are skipped (emitted as opaque tokens only where useful);
-- operators/punctuators are emitted as single-character tokens so expressions like
-- `<` comparisons are never confused with generic brackets.

local M = {}

local function is_ident_start(b)
  return (b >= 65 and b <= 90) -- A-Z
    or (b >= 97 and b <= 122) -- a-z
    or b == 95 -- _
    or b == 36 -- $
    or b >= 128
end

local function is_ident_part(b)
  return is_ident_start(b) or (b >= 48 and b <= 57)
end

---@class JavaTok
---@field kind string
---@field text string
---@field row integer 0-based line
---@field col integer 0-based byte column
---@field end_row integer
---@field end_col integer

---@param src string
---@return JavaTok[]
function M.tokenize(src)
  local tokens = {}
  local len = #src
  local i = 1
  local row = 0
  local col = 0

  local function emit(kind, text, srow, scol)
    tokens[#tokens + 1] = {
      kind = kind,
      text = text,
      row = srow,
      col = scol,
      end_row = row,
      end_col = col,
    }
  end

  local function advance_to(target)
    while i < target do
      local b = src:byte(i)
      if b == 10 then
        row = row + 1
        col = 0
        i = i + 1
      elseif b == 13 then
        i = i + 1
      else
        col = col + 1
        i = i + 1
      end
    end
  end

  while i <= len do
    local b = src:byte(i)

    -- whitespace
    if b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12 then
      advance_to(i + 1)
    elseif b == 47 and src:byte(i + 1) == 47 then
      -- // line comment
      local nl = src:find("\n", i + 2, true)
      advance_to(nl or len + 1)
    elseif b == 47 and src:byte(i + 1) == 42 then
      -- /* block comment */
      local close = src:find("*/", i + 2, true)
      advance_to(close and (close + 2) or (len + 1))
    elseif b == 34 and src:sub(i, i + 2) == '"""' then
      -- text block
      local srow, scol = row, col
      advance_to(i + 3)
      while i <= len do
        if src:byte(i) == 92 and i + 1 <= len then
          advance_to(i + 2)
        elseif src:sub(i, i + 2) == '"""' then
          advance_to(i + 3)
          break
        else
          advance_to(i + 1)
        end
      end
      emit("literal", '""', srow, scol)
    elseif b == 34 then
      -- string literal
      local srow, scol = row, col
      advance_to(i + 1)
      while i <= len do
        local c = src:byte(i)
        if c == 92 then
          advance_to(math.min(i + 2, len + 1))
        elseif c == 34 then
          advance_to(i + 1)
          break
        elseif c == 10 then
          break
        else
          advance_to(i + 1)
        end
      end
      emit("literal", '""', srow, scol)
    elseif b == 39 then
      -- char literal
      local srow, scol = row, col
      advance_to(i + 1)
      while i <= len do
        local c = src:byte(i)
        if c == 92 then
          advance_to(math.min(i + 2, len + 1))
        elseif c == 39 then
          advance_to(i + 1)
          break
        elseif c == 10 then
          break
        else
          advance_to(i + 1)
        end
      end
      emit("literal", "''", srow, scol)
    elseif is_ident_start(b) then
      local start = i
      local srow, scol = row, col
      while i <= len and is_ident_part(src:byte(i)) do
        advance_to(i + 1)
      end
      emit("ident", src:sub(start, i - 1), srow, scol)
    elseif b >= 48 and b <= 57 then
      local start = i
      local srow, scol = row, col
      while i <= len do
        local c = src:byte(i)
        if is_ident_part(c) or c == 46 then
          advance_to(i + 1)
        else
          break
        end
      end
      emit("number", src:sub(start, i - 1), srow, scol)
    else
      emit("punct", string.char(b), row, col)
      advance_to(i + 1)
    end
  end

  return tokens
end

return M
