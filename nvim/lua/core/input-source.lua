local M = {
  nlang = "com.apple.keylayout.ABC",
  langs = {},
  last_lang = nil,
}

local ffi_ok, ffi = pcall(require, "ffi")
local carbon, cf

local function setup_tis()
  if not ffi_ok then
    return false
  end
  if not pcall(ffi.typeof, "CFTypeRef") then
    ffi.cdef[[
      typedef unsigned char Boolean;
      typedef long CFIndex;
      typedef double CFTimeInterval;
      typedef unsigned long CFTypeID;
      typedef const void *CFTypeRef;
      typedef const void *CFStringRef;
      typedef const void *CFArrayRef;
      typedef const void *CFAllocatorRef;
      typedef const void *CFDictionaryRef;
      typedef const void *CFRunLoopRef;
      typedef const void *CFRunLoopMode;

      CFTypeRef TISCopyCurrentKeyboardInputSource(void);
      CFArrayRef TISCreateInputSourceList(CFDictionaryRef properties, Boolean includeAllInstalled);
      CFTypeRef TISGetInputSourceProperty(CFTypeRef source, CFStringRef propertyKey);
      int TISSelectInputSource(CFTypeRef source);
      extern CFStringRef kTISPropertyInputSourceID;

      CFIndex CFArrayGetCount(CFArrayRef theArray);
      CFTypeRef CFArrayGetValueAtIndex(CFArrayRef theArray, CFIndex idx);
      Boolean CFStringGetCString(CFStringRef theString, char *buffer, CFIndex bufferSize, unsigned int encoding);
      void CFRelease(CFTypeRef cf);
      extern CFStringRef kCFRunLoopDefaultMode;
      long CFRunLoopRunInMode(CFRunLoopMode mode, CFTimeInterval seconds, Boolean returnAfterSourceHandled);
    ]]
  end
  local ok_carbon, c = pcall(ffi.load, "/System/Library/Frameworks/Carbon.framework/Carbon")
  local ok_cf, f = pcall(ffi.load, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
  if not (ok_carbon and ok_cf) then
    return false
  end
  carbon, cf = c, f
  return true
end

local function cfstring_to_string(str)
  local buf = ffi.new("char[512]")
  if cf.CFStringGetCString(str, buf, 512, 0x08000100) then
    return ffi.string(buf)
  end
  return nil
end

local function read_layout_ffi()
  -- `TISCopyCurrentKeyboardInputSource` is cached per process; the cache is
  -- refreshed by notifications delivered through the main run loop, which
  -- Neovim does not otherwise pump. Drain ready sources without blocking.
  cf.CFRunLoopRunInMode(cf.kCFRunLoopDefaultMode, 0, false)
  local src = carbon.TISCopyCurrentKeyboardInputSource()
  if src == ffi.NULL then
    return nil
  end
  local prop = carbon.TISGetInputSourceProperty(src, carbon.kTISPropertyInputSourceID)
  local id = nil
  if prop ~= ffi.NULL then
    id = cfstring_to_string(prop)
  end
  cf.CFRelease(src)
  return id
end

local function select_layout_ffi(lang)
  local list = carbon.TISCreateInputSourceList(nil, false)
  if list == ffi.NULL then
    return false
  end
  local selected = false
  local count = tonumber(cf.CFArrayGetCount(list))
  for i = 0, count - 1 do
    local src = cf.CFArrayGetValueAtIndex(list, i)
    local prop = carbon.TISGetInputSourceProperty(src, carbon.kTISPropertyInputSourceID)
    if prop ~= ffi.NULL and cfstring_to_string(prop) == lang then
      selected = carbon.TISSelectInputSource(src) == 0
      break
    end
  end
  cf.CFRelease(list)
  return selected
end

M.config = function(opts)
  if opts.nlang then
    M.nlang = opts.nlang
  end
  M.last_lang = M.last_lang or M.nlang

  if not setup_tis() then
    vim.notify("input-source: LuaJIT FFI or macOS Carbon framework unavailable", vim.log.levels.WARN)
    return
  end

  local group = vim.api.nvim_create_augroup("input-source", { clear = true })

  local function read_layout()
    local ok, lang = pcall(read_layout_ffi)
    if ok then
      return lang
    end
    return nil
  end

  local function switch_layout(lang)
    if not lang or lang == "" then
      return false
    end
    if read_layout() == lang then
      return true
    end
    local ok, selected = pcall(select_layout_ffi, lang)
    return ok and selected
  end

  local function switch_to_normal()
    return switch_layout(M.nlang)
  end

  vim.api.nvim_create_autocmd({ "VimEnter" }, {
    group = group,
    callback = function()
      if vim.api.nvim_get_mode().mode == "n" then
        switch_to_normal()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "FocusGained" }, {
    group = group,
    callback = function()
      if vim.api.nvim_get_mode().mode == "n" then
        switch_to_normal()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "InsertEnter" }, {
    group = group,
    callback = function(args)
      local lang = M.langs[args.buf] or M.last_lang
      if not lang then
        return
      end
      if not switch_layout(lang) then
        M.langs[args.buf] = nil
        if M.last_lang == lang then
          M.last_lang = M.nlang
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "InsertLeave" }, {
    group = group,
    callback = function(args)
      local lang = read_layout()
      if lang then
        M.langs[args.buf] = lang
        M.last_lang = lang
      end
      switch_to_normal()
    end,
  })
end

return M
