// functions.h: compares functions of Metal's standard library with the CPU, for one to four lanes in a kernel, a vertex and a fragment function.
#pragma once
#import "stages.h"

enum { kMaxLanes = 4 };
typedef struct { uint64_t x[kMaxLanes], y[kMaxLanes], z[kMaxLanes]; uint32_t offset, bits, pad[2]; } Item;
typedef struct { uint64_t x, y, z; uint32_t offset, bits; } Arguments;  // of one lane; a field of `bits` bits from `offset`
typedef struct { const char *name, *type, *call; uint64_t (*expected)(Arguments a); int lanes; } Function;  // lanes: the most, if not 4

static NSString *functionSource(const Function *f, int lanes) {
    NSString *type = lanes > 1 ? [NSString stringWithFormat:@"%s%d", f->type, lanes] : @(f->type), *stores = @"", *values[3] = {@"", @"", @""};
    for (int i = 0; i < lanes; i++) {
        for (int k = 0; k < 3; k++) values[k] = [values[k] stringByAppendingFormat:@"%s%s(t.%c[%d])", i ? ", " : "", f->type, "xyz"[k], i];
        stores = [stores stringByAppendingFormat:@" out[i * 4 + %d] = ulong(r%@);", i, lanes > 1 ? [NSString stringWithFormat:@"[%d]", i] : @""];
    }
    return inEveryStage([NSString stringWithFormat:@"struct Item { ulong x[4], y[4], z[4]; uint offset, bits, pad[2]; };\ntypedef constant Item *IN;\n"
        "static void work(uint i, IN items, device ulong *out) {\n    constant Item &t = items[i];\n"
        "    %@ x(%@), y(%@), z(%@), r = %s;\n   %@\n}\n", type, values[0], values[1], values[2], f->call, stores]);
}

static uint64_t randomValue(void) {  // every fourth is small in size, and some are 0
    uint64_t v = (uint64_t)random() << 42 ^ (uint64_t)random() << 21 ^ (uint64_t)random();
    return random() % 4 ? v : v >> random() % 64;
}
static id<MTLBuffer> randomItems(id<MTLDevice> dev) {
    id<MTLBuffer> items = [dev newBufferWithLength:kItems * sizeof(Item) options:MTLResourceStorageModeShared];
    Item *item = items.contents;
    srandom(108);
    for (int i = 0; i < kItems; i++) {
        for (int k = 0; k < kMaxLanes; k++) item[i].x[k] = randomValue(), item[i].y[k] = randomValue(), item[i].z[k] = randomValue();
        item[i].offset = (uint32_t)(random() % 65);
        item[i].bits = i % 8 ? (uint32_t)(random() % (65 - item[i].offset)) : 64 - item[i].offset;  // some reach the last bit
    }
    item[0].offset = 0, item[0].bits = 64, item[1].offset = 0, item[1].bits = 0, item[2].offset = 64, item[2].bits = 0;
    item[3].y[0] = 0, item[4].y[0] = 64, item[5].x[0] = 0;
    return items;
}
static NSString *firstDifference(const Function *f, int lanes, const Item *items, const uint64_t *got) {
    for (int i = 0; i < kItems * kMaxLanes; i++) {
        const Item *t = &items[i / kMaxLanes];
        const int lane = i % kMaxLanes;
        const Arguments a = {t->x[lane], t->y[lane], t->z[lane], t->offset, t->bits};
        const uint64_t want = lane < lanes ? f->expected(a) : 0;
        if (got[i] != want) return [NSString stringWithFormat:@"%#llx, %#llx, %#llx, offset %u, %u bits gave %#llx, want %#llx", a.x, a.y, a.z, a.offset, a.bits, got[i], want];
    }
    return nil;
}

static int checkFunctions(const char *bug, id<MTLDevice> dev, const Function *functions, size_t count) {
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> items = randomItems(dev);
    NSString *first = nil;
    int checks = 0, failures = 0;
    for (const Function *f = functions; f < functions + count; f++)
        for (int lanes = 1; lanes <= (f->lanes ? f->lanes : kMaxLanes); lanes++) @autoreleasepool {
            NSError *error = nil;
            id<MTLLibrary> library = [dev newLibraryWithSource:functionSource(f, lanes) options:nil error:&error];
            if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
            for (Stage stage = 0; stage < kStages; stage++) {
                id<MTLBuffer> out = [dev newBufferWithLength:kItems * kMaxLanes * sizeof(uint64_t) options:MTLResourceStorageModeShared];
                const BOOL ran = runInStage(queue, library, stage, items, out, &error);
                NSString *problem = ran ? firstDifference(f, lanes, items.contents, out.contents) : error ? @"doesn't compile" : @"the GPU failed";
                checks++;
                if (!problem) continue;
                failures++;
                NSString *what = [NSString stringWithFormat:@"%s of %s with %d lane(s) in a %s: %@", f->name, f->type, lanes, kStageNames[stage], problem];
                if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                if (!first) first = what;
            }
        }
    if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: all %d shaders right", dev.name.UTF8String, checks);
}
