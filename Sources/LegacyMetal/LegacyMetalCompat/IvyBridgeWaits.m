// Ivy Bridge needs a wait with a write (PIPE_CONTROL with a post-sync operation) right before any state of the vertex shader; Mesa's comments
// quote Intel's manual on it. Between two draws of a pass the driver sends one, but leaves the write out when it also has to wait for the
// pixels in flight, because the next pixel shader runs in another number of threads: one that keeps values in scratch memory after one that
// doesn't, or back. (s125) The wait with the write is the stronger one, it comes after everything drawn so far, so it takes the other's place.
// The first draw of a pass has waits of its own, those stay.
#import "IntelDrivers.h"

enum { kPendingWaits = 0x930, kPipeline = 0x12070 };  // in the C++ encoder, read in the disassembly of the 11.7.10 driver
enum { kForPixelsInFlight = 1u << 24, kWithWrite = 1u << 22 };  // the second one alone gets the write

static void (*originalSetPipeline)(id, SEL, id);
static void setPipeline(id self, SEL _cmd, id pipeline) {
    char *driverEncoder = driverEncoderOf(self);
    uint32_t *pending = (uint32_t *)(driverEncoder + kPendingWaits);
    const BOOL isFirstOfPass = !driverEncoder || !*(void **)(driverEncoder + kPipeline) || *pending & kForPixelsInFlight;
    originalSetPipeline(self, _cmd, pipeline);
    if (isFirstOfPass || !(*pending & kForPixelsInFlight)) return;
    *pending = (*pending & ~kForPixelsInFlight) | kWithWrite;
    report("wait with a write between pixel shaders of different thread counts");
}

void installIvyBridgeWaits(void) {
    if (originalSetPipeline || !isIvyBridgeDriver() || switchedOff("LEGACY_METAL_IVY_BRIDGE_WAITS")) return;
    originalSetPipeline = (void *)replaceMethod("MTLIGAccelRenderCommandEncoder", "setRenderPipelineState:", (IMP)setPipeline);
}
