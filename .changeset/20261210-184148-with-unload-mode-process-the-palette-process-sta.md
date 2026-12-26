---
type: changed
bump: patch
---

With `--unload-mode process`, the palette process starts at once: the daemon no longer brings its key catcher to the front first, which took about 20 ms at the first show. Keys typed meanwhile still reach the palette.
