# Chrome draws the second of two equal shapes at the wrong place

`page.html` has two boxes with the same `border-shape` that each cross the edge between two of Chrome's tiles (y = 256). With Graphite and
`--msaa_is_slow_2=1` the lower tile shows the mask of the upper one. Without that flag, or without Graphite, both are right.

`trace.m`, loaded into Chrome's GPU process, writes its Metal calls; `trace-162.txt` is the part of Chrome 162.0.8248.0 that draws the page's two
tiles (832x256 each). Before the upper tile (T62) Chrome makes a 2048x2048 R8Unorm texture (T63), and a blit encoder runs before the pass. The lower
tile (T64) draws with T63 too, and no blit encoder runs before its pass: it takes the mask that was made for the upper tile. The recorder doesn't
show the copy into T63 itself.
