---
type: changed
bump: patch
---

An open palette takes about 3 MB less memory (45 MB instead of 48 MB on the test Mac, 40 MB instead of 43 MB hidden): the texture its glyphs are drawn into starts at a quarter of the size nanoui gives it. The palette's text fills an eighth of it; it still grows when a view needs more.
