// The pointer that a driver's calls of one of its functions go through (tools/redirect_calls.py), NULL if this driver file has none.
#pragma once
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <string.h>

static void **redirectedCallPointer(const void *function) {
    enum { kStubSize = 32, kStubPlaces = 8 };  // the stub is in one of the last places in front of the driver's first section
    static const unsigned char kLoad[] = {0x48, 0x8b, 0x05}, kJump[] = {0x48, 0x85, 0xc0, 0x74, 0x02, 0xff, 0xe0, 0xe9};  // mov rax, [rip + offset]
    Dl_info driver;
    unsigned long size;
    if (!dladdr(function, &driver)) return NULL;
    const unsigned char *text = getsectiondata((const struct mach_header_64 *)driver.dli_fbase, "__TEXT", "__text", &size);
    for (int place = 1; text && place <= kStubPlaces; place++) {
        const unsigned char *stub = text - place * kStubSize;
        int32_t offset, distance;
        if (memcmp(stub, kLoad, sizeof kLoad) || memcmp(stub + sizeof kLoad + sizeof offset, kJump, sizeof kJump)) continue;
        const unsigned char *jumpDistance = stub + sizeof kLoad + sizeof offset + sizeof kJump;
        memcpy(&distance, jumpDistance, sizeof distance);
        if (jumpDistance + sizeof distance + distance != function) continue;  // a stub for another function
        memcpy(&offset, stub + sizeof kLoad, sizeof offset);
        return (void **)(stub + sizeof kLoad + sizeof offset + offset);
    }
    return NULL;
}
