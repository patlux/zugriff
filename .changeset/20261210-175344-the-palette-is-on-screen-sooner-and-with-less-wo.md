---
type: changed
bump: patch
---

The palette is on screen sooner and with less work: it draws one frame, after the panel has the keyboard, and hands it to the window server together with the panel (8–10 ms after the show command instead of 26–28 ms on the test Mac, three frames in the first second instead of five). An open palette keeps two drawables instead of up to four (about 48 MB instead of up to 57 MB). With `--unload-after`, a closed window gives all its memory back; every unload left about 28 KB behind before. The binary is 1 MB smaller (2.6 MB): nanoui is compiled into it once instead of twice.
