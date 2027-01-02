"""Give Haswell's framebuffer Linux's RC6 (render standby) thresholds.

usage: python3 relax_haswell_rc6.py <AppleIntelFramebufferAzul.kext/Contents/Info.plist> <out>
Apple's values send the idle render engine to RC6 within a millisecond, and with bursty work, such as Safari's WebGL video uploads, the
Iris Pro 5200 hung on its way out. Linux waits far longer on this GPU: GEN6_RC6_THRESHOLD 50000 in an evaluation interval of 125000.
Only the two numbers change in the file's text.
"""

import re
import sys

APPLE_AND_LINUX = {"RC6_Threshold": (520, 50000), "RC_Eval_Interval": (26000, 125000)}

text = open(sys.argv[1], encoding="utf-8").read()
start = text.index("<key>RCxControl</key>")
end = text.index("</dict>", start)
control = text[start:end]
for key, (apple, linux) in APPLE_AND_LINUX.items():
    control, replaced = re.subn(rf"(<key>{key}</key>\s*<integer>){apple}(</integer>)", rf"\g<1>{linux}\g<2>", control)
    assert replaced == 1, f"{key} isn't {apple}"
open(sys.argv[2], "w", encoding="utf-8").write(text[:start] + control + text[end:])
print("AppleIntelFramebufferAzul: RC6 threshold 50000 in 125000")
