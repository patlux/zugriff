---
type: changed
bump: patch
---

The palette is drawn with AppKit's own views and text field instead of a toolkit on Metal, and Zugriff has no dependencies left: the binary is 1 MB smaller (1.7 MB), and a new binary no longer compiles shaders at its first start. Assistive apps find the rows and the emoji with their names, and a new selection is announced to VoiceOver. The list of the last calculations scrolls along with the selection, emoji in texts appear in colour, and the scroll bar shows only while a list moves.
