// s124-compiler-service-memory: a kernel with thousands of buffer reads couldn't be built, and smaller ones crashed the compiler service now and
// then: when that process crosses its soft memory limit (100 MB on macOS 15), the kernel clears the vector registers of the thread that does it, in
// the middle of whatever it copies. Fix: Common/MemoryLimit.h crosses it at a harmless moment (LEGACY_METAL_MEMORY_LIMIT, in the service).
// Metal then tries once more in a new service, so the app often sees a slow build only. Compiled in the test's own process there is no such limit.
// Checks: SERVICES (12) fresh processes, each with its own service, build a kernel with READS (2400) buffer reads and one of a read_write texture, whose
// functions make the module larger; it sums right, and launchd's log has no crash of these services. Argument: GPU name (default: NVIDIA).
#import "repro.h"
#import <spawn.h>
#import <sys/wait.h>
extern char **environ;

static const char *const bug = "s124-compiler-service-memory";
static int build(int argc, char **argv) {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    const int reads = getenv("READS") ? atoi(getenv("READS")) : 2400;
    const BOOL readWrite = dev.readWriteTextureSupport != MTLReadWriteTextureTierNone;
    NSMutableString *source = [reproUniqueComment() mutableCopy];
    [source appendString:@"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint id [[vertex_id]]) { return float4(id & 1 ? 1 : -1, id & 2 ? 1 : -1, 0.5, 1); }\n"
        "kernel void f(device const float *a [[buffer(0)]], device const float *u [[buffer(1)]], device float *o [[buffer(2)]], "];
    [source appendString:readWrite ? @"texture2d<float, access::read_write> t [[texture(0)]], uint i [[thread_position_in_grid]]) {\n float s = t.read(uint2(i, 0)).x;\n"
                                   : @"uint i [[thread_position_in_grid]]) {\n float s = 0;\n"];
    for (int i = 0; i < reads / 2; i++) [source appendFormat:@" s += a[%d]; s += u[%d] * %d.0f;\n", 2 * i, 2 * i, i % 7 + 1];
    [source appendString:@" o[i] = s;\n}\n"];
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.fastMathEnabled = NO;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:options error:&error];
    if (!library) return FAIL(bug, "%s: library: %s", name, error.localizedDescription.UTF8String);
    NSDate *start = [NSDate date];
    id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"f"] error:&error];
    const double seconds = -start.timeIntervalSinceNow;
    if (!pipeline) return FAIL(bug, "%s: %d reads, after %.0f s: %s", name, reads, seconds, error.localizedDescription.UTF8String);
    float *values = calloc(reads, sizeof(float)), want = readWrite ? 3 : 0;
    for (int i = 0; i < reads / 2; i++) values[2 * i] = i % 13, want += values[2 * i], want += values[2 * i] * (i % 7 + 1);
    id<MTLBuffer> in = [dev newBufferWithBytes:values length:reads * sizeof(float) options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
    free(values);
    MTLTextureDescriptor *one = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
    one.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:one];
    [texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&(float){3} bytesPerRow:4];
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    if (readWrite) [encoder setTexture:texture atIndex:0];
    [encoder setBuffer:in offset:0 atIndex:0];
    [encoder setBuffer:in offset:0 atIndex:1];
    [encoder setBuffer:out offset:0 atIndex:2];
    [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    if (!reproRun(commands)) return FAIL(bug, "%s: command buffer failed", name);
    const float got = *(float *)out.contents;
    if (got != want) return FAIL(bug, "%s: %d reads sum to %g instead of %g", name, reads, got, want);
    return PASS(bug, "%s: a kernel with %d buffer reads built in %.1f s and sums right", name, reads, seconds);
}

// Crashes of the compiler services of these processes since then, from launchd's log: "[pid/<client>/com.apple.MTLCompilerService...:] exited due to SIGABRT"
static int crashes(NSSet<NSString *> *clients, NSDate *since) {
    NSDateFormatter *format = [NSDateFormatter new];
    format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    format.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *command = [NSString stringWithFormat:@"/usr/bin/log show --start '%@' --info --style compact --predicate 'process == \"launchd\" AND eventMessage CONTAINS \"exited due to SIG\"' 2>/dev/null", [format stringFromDate:since]];
    FILE *log = popen(command.UTF8String, "r");
    if (!log) return -1;
    int count = 0;
    char line[2048], client[16];
    while (fgets(line, sizeof line, log)) {
        const char *service = strstr(line, "[pid/");
        if (!service || !strstr(service, "MTLCompilerService") || strstr(service, "SIGKILL") || sscanf(service, "[pid/%15[0-9]", client) != 1) continue;
        count += [clients containsObject:@(client)];
    }
    return pclose(log) ? -1 : count;
}

int main(int argc, char **argv) { @autoreleasepool {
    if (getenv("S124_BUILD")) return build(argc, argv);
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const int services = getenv("SERVICES") ? atoi(getenv("SERVICES")) : 12;
    enum { kAtOnce = 4 };
    NSDate *start = [NSDate date];
    NSMutableSet<NSString *> *clients = [NSMutableSet new];
    setenv("S124_BUILD", "1", 1);
    int failed = 0, running = 0;
    for (int started = 0; started < services || running;) {
        pid_t child;
        if (started < services && running < kAtOnce) {
            if (posix_spawn(&child, argv[0], NULL, NULL, argv, environ)) return FAIL(bug, "can't start itself");
            [clients addObject:@(child).stringValue];
            started++, running++;
            continue;
        }
        int status = 0;
        if (wait(&status) < 0) break;
        running--;
        failed += status != 0;
    }
    const double seconds = -start.timeIntervalSinceNow;
    sleep(1);  // the log is written a little later
    const int crashed = crashes(clients, start);
    const char *name = dev.name.UTF8String;
    if (failed || crashed > 0) return FAIL(bug, "%s: %d of %d builds failed, the compiler service crashed %d times", name, failed, services, MAX(crashed, 0));
    return PASS(bug, "%s: %d compiler services built a large kernel in %.0f s%s", name, services, seconds, crashed < 0 ? " (launchd's log can't be read: crashes not counted)" : ", none crashed");
} }
