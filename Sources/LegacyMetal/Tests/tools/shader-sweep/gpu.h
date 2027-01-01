// gpu.h: the GPU whose name contains $GPU, or the default one; and a limit per function: a compiler service that crashed often isn't started again, and the call never returns
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
static id<MTLDevice> chosenGPU(void) {
    const char *want = getenv("GPU");
    if (!want) return MTLCreateSystemDefaultDevice();
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name rangeOfString:@(want) options:NSCaseInsensitiveSearch].location != NSNotFound) return d;
    fprintf(stderr, "no GPU named %s\n", want); exit(2);
}
static void startLimit(void) { alarm(getenv("LIMIT") ? atoi(getenv("LIMIT")) : 30); }  // SIGALRM ends the process (142); sweep.sh goes on with the next function
