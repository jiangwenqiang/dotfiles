# Input source

Remembering the macOS input source per buffer, so that a buffer you type Chinese in is
still on Chinese when you come back to it — and so that leaving insert mode always gives
you back English for normal-mode keys.

Without this, whichever layout you last used while typing follows you into normal mode: a
Chinese IME swallows `:` or `dd` and inserts full-width punctuation instead.

## Behaviour

| Event | What happens |
| --- | --- |
| `VimEnter` | In Normal mode, switches to English. Whatever layout was active at launch is not remembered as an insert default. |
| `FocusGained` | If the current mode is Normal (`n`), switches to English. Insert, command-line and terminal modes are left untouched. |
| `InsertEnter` | Restores the layout stored for that buffer; a buffer with nothing stored uses the last insert layout seen in this session, initially English. |
| `InsertLeave` | Reads the current layout, stores it against the buffer and as the session's last insert layout, then switches to English. |

The memory is per buffer, so two splits can sit on different layouts at the same time. A
buffer that has never been left in insert mode uses the last layout captured on an
`InsertLeave` anywhere in this session; before the first such event it is English.

Normal mode is forced to English at startup, when focus returns in Normal mode and when
leaving insert mode, because the input method can otherwise swallow normal-mode keys
before Neovim sees them. Switching the input source to Chinese while staying in Normal is
not actively reverted; it is only corrected again by the next `InsertLeave` or
`FocusGained` in Normal.

## Configuration

`nvim/lua/core/input-source.lua` is a builtin: `nvim/lua/core/builtins/init.lua` calls its
`M.config(opts)`. The one option is the layout to fall back to:

```lua
M.config({ nlang = "com.apple.keylayout.ABC" })  -- the default
```

`com.apple.keylayout.ABC` is what macOS calls the plain English layout.

## Implementation

`nvim/lua/core/input-source.lua` reads and selects the layout in-process through LuaJIT FFI
against Carbon's Text Input Sources API (`TISCopyCurrentKeyboardInputSource`,
`TISCreateInputSourceList`, `TISSelectInputSource`). It requires Neovim's LuaJIT `ffi`
module and macOS Carbon/CoreFoundation; if either is unavailable it warns once and leaves
the input source alone.

Two details matter for correctness:

- `TISCopyCurrentKeyboardInputSource` keeps a per-process cache updated by notifications
  delivered through the main CFRunLoop, which Neovim does not otherwise pump. The code
  drains ready run loop sources non-blockingly before reading, otherwise a layout changed
  externally (CapsLock, Karabiner, herdr) looks stale.
- `InsertLeave` reads before switching, so the remembered layout is the one being used in
  insert mode, not English.
