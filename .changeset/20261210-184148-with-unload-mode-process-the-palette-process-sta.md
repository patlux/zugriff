---
type: changed
bump: patch
---

With `--unload-mode process`, the palette process starts at once: the daemon no longer brings its key catcher to the front first, which took 20 ms at the first show. From the hot key to the palette with the text cursor: 95 ms instead of 109 ms on the test Mac. Keys typed meanwhile still reach the palette.
