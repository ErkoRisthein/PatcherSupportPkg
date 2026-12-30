// gk110-code.c: has the GeForce plugin make code for GK110 and GK208 (shader model 3.5) on a Mac with a GK104, to see that shaders build for
// them and what they become. The driver names the code in the target data it creates the compiler with: {0x21, 0x300 or 0x350, 0, ...}.
// ONLY for programs that make pipelines and don't run them (stdlib-sweep without VALUES=1): a GK104 can't run this code.
//   clang -arch x86_64 -dynamiclib -O1 -o gk110-code.dylib gk110-code.c
//   MTL_SHADER_CACHE_SIZE=0 DYLD_INSERT_LIBRARIES=$PWD/gk110-code.dylib:$PWD/localcc.dylib <program>     (REPLY=<file> keeps the last code)
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef void *(*Create)(const void *, size_t);
typedef int (*Build)(void *, void *, void *, unsigned, void *, void **, size_t *, void *, void *, void *, void *);
static Create realCreate;
static Build realBuild;
static void *create(const void *target, size_t size) {
    uint32_t words[11];
    if (size != sizeof words) return fprintf(stderr, "gk110-code: unknown target data, %zu bytes\n", size), realCreate(target, size);
    memcpy(words, target, sizeof words);
    if (words[0] != 0x21 || words[1] != 0x300) fprintf(stderr, "gk110-code: unknown target data, %x %x\n", words[0], words[1]);
    else words[1] = 0x350;
    return realCreate(words, sizeof words);
}
static int build(void *compiler, void *request, void *module, unsigned options, void *p, void **reply, size_t *size, void *a, void *b, void *c, void *d) {
    const int error = realBuild(compiler, request, module, options, p, reply, size, a, b, c, d);
    FILE *f = !error && getenv("REPLY") ? fopen(getenv("REPLY"), "wb") : NULL;
    if (f) fwrite(*reply, 1, *size, f), fclose(f);
    return error;
}
// OCLP's wrapper looks the plugin's entry points up by name
static void *lookup(void *handle, const char *name) {
    void *symbol = dlsym(handle, name);
    if (symbol && !strcmp(name, "MTLCompilerCreate")) return realCreate = (Create)symbol, (void *)create;
    if (symbol && !strcmp(name, "MTLCompilerBuildRequestWithOptions")) return realBuild = (Build)symbol, (void *)build;
    return symbol;
}
__attribute__((used, section("__DATA,__interpose"))) static const struct { void *with, *what; } kInterpose[] = {{(void *)lookup, (void *)dlsym}};
