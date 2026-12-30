Chrome's own page painting on the GPU, compared with its painting on the processor, page by page.

    git clone --depth 1 --filter=blob:none --sparse https://github.com/web-platform-tests/wpt.git
    cd wpt; git sparse-checkout set css/css-backgrounds css/css-images css/filter-effects css/compositing css/css-transforms css/css-masking css/css-text-decor css/css-color css/css-borders html/canvas/element svg images fonts common resources media css/support css/reference
    python3 -I -m http.server 8765 --bind 127.0.0.1 &
    awk 'NR%20==1' wpt-pages.txt > part.txt
    SETTLE=0 node sweep.mjs gpu part.txt 8765 "/Applications/Google Chrome.app" --ignore-gpu-blocklist
    SETTLE=0 node sweep.mjs cpu part.txt 8765 "/Applications/Google Chrome.app" --disable-gpu-rasterization --disable-accelerated-2d-canvas
    python3 sweepcmp.py cpu gpu 25      # needs Pillow and numpy
    python3 sheet.py sheet.png cpu gpu <picture names>

On the GTX 770 Chrome's own list turns GPU painting off, so there the processor run needs no flags. Half-covered edge pixels differ on every GPU.
