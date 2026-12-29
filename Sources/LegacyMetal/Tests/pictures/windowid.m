// windowid <pid>: the number of the process's biggest normal window, for screencapture -l
#import <AppKit/AppKit.h>
int main(int c, char **v) { int pid = c > 1 ? atoi(v[1]) : 0, best = 0; double most = 0;
  for (NSDictionary *w in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, 0))) { NSDictionary *b = w[@"kCGWindowBounds"]; double size = [b[@"Width"] doubleValue] * [b[@"Height"] doubleValue];
    if ([w[@"kCGWindowOwnerPID"] intValue] == pid && [w[@"kCGWindowLayer"] intValue] == 0 && size > most) { most = size; best = [w[@"kCGWindowNumber"] intValue]; } }
  if (best) printf("%d\n", best); return !best; }
