---
type: fixed
bump: patch
---

With `--unload-mode process`, closing the palette now reliably returns keyboard focus to the app in front: the daemon ends its key catcher before the palette panel takes the keyboard.
