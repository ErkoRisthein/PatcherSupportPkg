// A vertex function can have 33 inputs: 31 attributes, the vertex ID and the instance ID. Haswell's driver keeps a mask of 32 bits for them. An ID in
// place 32 clears the bit of input 0, which is then missing, and a list of inputs whose first one is invalid hangs the GPU. An attribute in place 32 has no
// bit at all. So the driver prepares the missing one by itself first, as input 0 of a function that has no other, and it's put in its place afterwards. (s88)
#import "IntelDrivers.h"

enum { kMostInputs = 33, kIDs = 2, kNone = -1 };
typedef struct __attribute__((packed)) { uint32_t attribute, columns; uint8_t isInteger; } Input;  // attribute and columns are -1 for IDs
typedef struct { uint32_t place, component; } ID;
typedef struct __attribute__((packed)) {
    uint8_t others[0x47d9];
    uint32_t inputBits;
    Input inputs[kMostInputs + 1];
    uint32_t idBits;
    ID ids[kIDs];
} CompiledFunction;  // up to where generate3DStateVF: reads it
typedef struct { uint64_t others, function; } VertexStage;
typedef struct {  // what generate3DStateVF: prepares for the GPU
    uint64_t others[0x140 / 8], inputs[kMostInputs + 1];
    struct { uint64_t parts[2]; } buffers[kMostInputs];
    uint64_t more[(0x3148 - 0x460) / 8];
    uint32_t inputCount, unused, bufferCount, bufferBits;
} Commands;
_Static_assert(offsetof(CompiledFunction, idBits) == 0x490f && offsetof(Commands, buffers) == 0x250 && offsetof(Commands, inputCount) == 0x3148, "places in the driver");

static ptrdiff_t vertexStageOffset, commandsOffset;

static int missingInput(const CompiledFunction *function) {
    if (!function || function->inputBits != UINT32_MAX) return kNone;
    BOOL startsWithID = NO, endsWithID = NO;
    for EACH_BIT(i, function->idBits & ((1 << kIDs) - 1)) {
        startsWithID |= function->ids[i].place == 0;
        endsWithID |= function->ids[i].place == kMostInputs - 1;
    }
    if (endsWithID) return startsWithID ? kNone : 0;
    return function->inputs[kMostInputs - 1].columns ? kMostInputs - 1 : kNone;
}
static BOOL (*originalVertexFetch)(id, SEL, id);
static BOOL generateVertexFetch(id self, SEL _cmd, id descriptor) {
    char *const pipeline = (char *)(__bridge void *)self;
    VertexStage *const stage = *(VertexStage **)(pipeline + vertexStageOffset);
    const CompiledFunction *const function = stage ? (const CompiledFunction *)stage->function : NULL;
    const int missing = missingInput(function);
    if (missing == kNone) return originalVertexFetch(self, _cmd, descriptor);

    CompiledFunction *const onlyMissing = malloc(sizeof *onlyMissing);  // other pipelines share the compiled one
    memcpy(onlyMissing, function, sizeof *onlyMissing);
    onlyMissing->inputBits = 1, onlyMissing->inputs[0] = function->inputs[missing], onlyMissing->idBits = 0;
    stage->function = (uint64_t)onlyMissing;
    BOOL isGenerated = originalVertexFetch(self, _cmd, descriptor);
    stage->function = (uint64_t)function;
    free(onlyMissing);

    Commands *const commands = (Commands *)(pipeline + commandsOffset);
    const uint64_t input = commands->inputs[0];
    const uint32_t bufferBit = commands->bufferBits;
    const typeof(commands->buffers[0]) buffer = commands->buffers[0];
    isGenerated = isGenerated && originalVertexFetch(self, _cmd, descriptor);
    commands->inputs[missing] = input, commands->inputCount = kMostInputs;
    if (!(commands->bufferBits & bufferBit)) commands->bufferBits |= bufferBit, commands->buffers[commands->bufferCount++] = buffer;
    report("vertex function with 33 inputs");
    return isGenerated;
}

static BOOL hasKnownPlaces(const void *function) {
    static const uint8_t kClearsBuffers[] = {0x48, 0x81, 0xc2, 0x50, 0x02, 0, 0, 0x48, 0xc7, 0x82, 0x00, 0x2f, 0, 0, 0, 0, 0, 0, 0xc7, 0x82, 0xf8, 0x2e, 0, 0};
    static const uint8_t kReadsMasks[] = {0x8b, 0xb8, 0xd9, 0x47, 0, 0, 0x44, 0x8b, 0xb0, 0x0f, 0x49, 0, 0};  // inputs, then IDs
    enum { kUpToMasks = 400 };
    return function && memmem(function, kUpToMasks, kClearsBuffers, sizeof kClearsBuffers) && memmem(function, kUpToMasks, kReadsMasks, sizeof kReadsMasks);
}
void installHaswellVertexInputs(void) {
    static const char kPipeline[] = "MTLIGRenderPipelineState", kVertexFetch[] = "generate3DStateVF:";
    if (originalVertexFetch || !isHaswellDriver() || switchedOff("LEGACY_METAL_HASWELL_VERTEX_INPUTS")) return;
    Class driverClass = objc_getClass(kPipeline);
    Ivar vertexStage = class_getInstanceVariable(driverClass, "mVS"), commands = class_getInstanceVariable(driverClass, "mHWCommands");
    if (!vertexStage || !commands || !hasKnownPlaces((const void *)class_getMethodImplementation(driverClass, sel_registerName(kVertexFetch)))) {
        report("the driver's vertex inputs aren't where they should be");
        return;
    }
    vertexStageOffset = ivar_getOffset(vertexStage), commandsOffset = ivar_getOffset(commands);
    originalVertexFetch = (typeof(originalVertexFetch))replaceMethod(kPipeline, kVertexFetch, (IMP)generateVertexFetch);
}
