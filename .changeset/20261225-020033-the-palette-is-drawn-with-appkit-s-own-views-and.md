---
type: changed
bump: patch
---

The palette is drawn with AppKit's own views and text field instead of a toolkit on Metal, and Zugriff has no dependencies left. The binary is half the size (1.8 MB instead of 3.6 MB), a new binary no longer compiles shaders at its first start, and opening takes 5–8 ms (9 ms for the first emoji picker; about 80 ms with `--unload-mode process`). Memory drops to 23 MB while open and 18–19 MB hidden (down from 48–52 MB open and 43 MB hidden; 21 MB instead of 52 MB for the palette process). Assistive apps find the rows and the emoji with their names, and a new selection is announced to VoiceOver. The list of the last calculations scrolls along with the selection, emoji in texts appear in colour, and the scroll bar shows only while a list moves.
