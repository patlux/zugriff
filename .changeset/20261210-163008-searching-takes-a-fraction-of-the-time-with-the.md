---
type: changed
bump: patch
---

Searching takes a fraction of the time, with the same results in the same order: the app search about 3 µs per keystroke instead of 23 µs for 165 apps, the emoji search about 30 µs instead of 1 ms. Both allocate nothing but their result.
