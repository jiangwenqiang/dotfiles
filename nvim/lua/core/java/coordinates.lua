-- UTF-8 coordinate and line helpers shared by parser consumers and jumps.

local M = {}

local function utf8_cp_len(s)
  local n = 0
  for i = 1, #s do
    local b = s:byte(i)
    if b < 0x80 or b >= 0xC0 then
      n = n + 1
    end
  end
  return n
end

---Decode one UTF-8 code point at 1-based byte index `i`.
---Returns `cp, width` or nil for malformed UTF-8.
local function utf8_decode_at(s, i)
  local b1 = s:byte(i)
  if not b1 then
    return nil
  end
  if b1 < 0x80 then
    return b1, 1
  end
  local function cont(k)
    local b = s:byte(k)
    return b and b >= 0x80 and b <= 0xBF
  end
  if b1 >= 0xC2 and b1 <= 0xDF then
    if not cont(i + 1) then
      return nil
    end
    return ((b1 - 0xC0) << 6) + (s:byte(i + 1) - 0x80), 2
  end
  if b1 >= 0xE0 and b1 <= 0xEF then
    local b2, b3 = s:byte(i + 1), s:byte(i + 2)
    if not b2 or not b3 or not cont(i + 2) then
      return nil
    end
    local ok2 = (b1 == 0xE0 and b2 >= 0xA0 and b2 <= 0xBF)
      or (b1 == 0xED and b2 >= 0x80 and b2 <= 0x9F)
      or (b1 ~= 0xE0 and b1 ~= 0xED and b2 >= 0x80 and b2 <= 0xBF)
    if not ok2 then
      return nil
    end
    return ((b1 - 0xE0) << 12) + ((b2 - 0x80) << 6) + (b3 - 0x80), 3
  end
  if b1 >= 0xF0 and b1 <= 0xF4 then
    local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
    if not b2 or not b3 or not b4 or not cont(i + 2) or not cont(i + 3) then
      return nil
    end
    local ok2 = (b1 == 0xF0 and b2 >= 0x90 and b2 <= 0xBF)
      or (b1 == 0xF1 and b2 >= 0x80 and b2 <= 0xBF)
      or (b1 == 0xF2 and b2 >= 0x80 and b2 <= 0xBF)
      or (b1 == 0xF3 and b2 >= 0x80 and b2 <= 0xBF)
      or (b1 == 0xF4 and b2 >= 0x80 and b2 <= 0x8F)
    if not ok2 then
      return nil
    end
    return ((b1 - 0xF0) << 18) + ((b2 - 0x80) << 12) + ((b3 - 0x80) << 6) + (b4 - 0x80), 4
  end
  return nil
end

local function normalized_encoding(encoding)
  if encoding == nil then
    return "utf-16"
  end
  if encoding == "utf-8" or encoding == "utf-16" or encoding == "utf-32" then
    return encoding
  end
  return nil
end

local function unit_width(cp, byte_width, encoding)
  if encoding == "utf-8" then
    return byte_width
  elseif encoding == "utf-32" then
    return 1
  end
  return cp > 0xFFFF and 2 or 1
end

---0-based LSP `character` (in `encoding` units) -> 0-based UTF-8 byte column.
---Rejects negative/non-integer/out-of-range positions and positions inside a
---multi-byte character or surrogate pair.
function M.lsp_pos_to_byte_col(line, character, encoding)
  encoding = normalized_encoding(encoding)
  if type(line) ~= "string" or not encoding then
    return nil
  end
  if type(character) ~= "number" or character < 0 or character ~= math.floor(character) then
    return nil
  end
  local i = 1
  local units = 0
  while i <= #line do
    if units == character then
      return i - 1
    end
    local cp, width = utf8_decode_at(line, i)
    if not cp then
      return nil
    end
    local w = unit_width(cp, width, encoding)
    if units + w > character then
      return nil
    end
    units = units + w
    i = i + width
  end
  if units == character then
    return #line
  end
  return nil
end

---0-based UTF-8 byte column -> 0-based LSP `character` in `encoding` units.
---Rejects out-of-range columns and columns inside a multi-byte character.
function M.byte_col_to_lsp_col(line, byte_col, encoding)
  encoding = normalized_encoding(encoding)
  if type(line) ~= "string" or not encoding then
    return nil
  end
  if type(byte_col) ~= "number" or byte_col < 0 or byte_col ~= math.floor(byte_col) or byte_col > #line then
    return nil
  end
  local i = 1
  local units = 0
  while i <= #line do
    local char_start = i - 1
    if char_start == byte_col then
      return units
    end
    local cp, width = utf8_decode_at(line, i)
    if not cp then
      return nil
    end
    if byte_col < char_start + width then
      return nil
    end
    units = units + unit_width(cp, width, encoding)
    i = i + width
  end
  if byte_col == #line then
    return units
  end
  return nil
end

---1-based Unicode codepoint column -> 0-based byte offset.
---Valid columns are 1 .. cp_count + 1; returns nil when out of range.
function M.cp_to_byte_col(line, col_cp)
  if type(line) ~= "string" or type(col_cp) ~= "number" or col_cp < 1 then
    return nil
  end
  local cp = 0
  for i = 1, #line do
    local b = line:byte(i)
    if b < 0x80 or b >= 0xC0 then
      cp = cp + 1
      if cp == col_cp then
        return i - 1
      end
    end
  end
  if col_cp == cp + 1 then
    return #line
  end
  return nil
end

---0-based byte offset -> 1-based Unicode codepoint column.
function M.byte_to_cp_col(line, byte_col)
  if type(line) ~= "string" then
    return 1
  end
  if type(byte_col) ~= "number" or byte_col < 0 then
    byte_col = 0
  end
  if byte_col > #line then
    byte_col = #line
  end
  local cp = 0
  for i = 1, byte_col do
    local b = line:byte(i)
    if b < 0x80 or b >= 0xC0 then
      cp = cp + 1
    end
  end
  return cp + 1
end

function M.split_lines(src)
  local lines = {}
  if src == nil then
    return lines
  end
  local pos = 1
  while true do
    local nl = src:find("\n", pos, true)
    if not nl then
      local last = src:sub(pos)
      if last ~= "" or #lines == 0 then
        if last:sub(-1) == "\r" then
          last = last:sub(1, -2)
        end
        lines[#lines + 1] = last
      end
      break
    end
    local line = src:sub(pos, nl - 1)
    if line:sub(-1) == "\r" then
      line = line:sub(1, -2)
    end
    lines[#lines + 1] = line
    pos = nl + 1
  end
  return lines
end

M.utf8_cp_len = utf8_cp_len

return M
