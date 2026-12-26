local M = {}

---@param s any
---@return boolean
function M.has_control_bytes(s)
  return type(s) ~= "string" or s:find("[\r\n%z]") ~= nil
end

---@param nbytes integer
---@return string
function M.random_hex(nbytes)
  if vim.uv.random then
    local ok, raw = pcall(vim.uv.random, nbytes)
    if ok and type(raw) == "string" and #raw == nbytes then
      return (raw:gsub(".", function(c)
        return string.format("%02x", string.byte(c))
      end))
    end
  end
  return string.format("%d%06d", vim.fn.getpid(), vim.uv.hrtime() % 1000000)
end

return M
