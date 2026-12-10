---
type: changed
bump: patch
---

A show no longer reads every installed app again. The palette asks the file system whether an app folder, a bundle or its Info.plist changed (1–3 ms in the background instead of 20–30 ms for 165 apps) and scans only then; the main thread is not woken for an unchanged list. A scan reads the Info.plist files with a reader of its own, three times as fast as through Foundation, which still reads the files that reader is not sure of. The app list keeps where each icon file is instead of every icon's bytes, and a row reads its icon when it comes on screen: about 1.5 MB less memory.
