---
type: fixed
bump: patch
---

A calculation with a tiny or a long decimal result no longer takes hundreds of megabytes: `(1/3)^100000` took 550 ms and 224 MB for one keystroke and takes 2.5 ms and less than 1 MB, `1/2^100000` 757 MB and now 1.7 MB. The results are the same. The memory of a large calculation goes back with the next query; the agent kept all of it before, for as long as it ran.
