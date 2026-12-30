# What the lights scene's large fragment function gets (Godot 4.8, Mobile, 960x600)

`shader-fs-809c5c78bb22b094` in the first full frame, on a GTX 770 with macOS 15.8.3 and MoltenVK as in Godot 4.8. Made with `../floordump.m` and
`../floorpack.py`. All 493 draws of the pass use this function: 461 tiles of two triangles (floor and walls) and 32 spheres.

- `draws.txt`: every draw: its constants (`setFragmentBytes`: index = 32-bit words in hex), its buffers (index@offset), its textures
  (index=MTLPixelFormat:size). Only the constants (0) and the offset of buffer 13 differ from draw to draw.
- `bufferN.bin.gz`: 1 MB of each buffer from draw 0's offset on, as the GPU saw it right after the pass. For another draw's buffer 13 start at
  (its offset - 810240) in this file.
- `draw000.txt`: draw 0's buffers and textures with levels, layers and storage.
- `quads.bin.gz`: pixels in whole 2 x 2 quads (upper left, upper right, lower left, lower right), 56 bytes each, little endian:
  int16 x, y, draw (-1: nothing drawn there), front facing (1 or 0); float32 position x, y, z, 1/w; user(locn0) xyz; user(locn1) xyz; user(locn3) xy.
  The quads: every 16 pixels, and of each draw two whole ones and two at its edges. Where draws overlap, the last one that wrote is kept; a quad's
  pixels can therefore belong to different draws.
