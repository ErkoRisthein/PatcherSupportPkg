// plan.c <libLLVM> <library>: what each fragment function of a library takes from the vertex function and which color attachments it writes
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
typedef void *P;
static void ignore(P info, void *context) { (void)info; (void)context; }
int main(int c, char **v) {
    P h = dlopen(v[1], RTLD_NOW); if (!h) return puts(dlerror()), 1;
#define F(n, r, ...) r (*n)(__VA_ARGS__) = (r (*)(__VA_ARGS__))dlsym(h, #n); if (!n) return puts("no " #n), 1
    F(LLVMCreateMemoryBufferWithMemoryRangeCopy, P, const char *, size_t, const char *); F(LLVMContextCreate, P, void); F(LLVMContextDispose, void, P); F(LLVMContextSetDiagnosticHandler, void, P, void (*)(P, void *), void *); F(LLVMParseBitcodeInContext2, int, P, P, P *);
    F(LLVMGetNamedMetadataNumOperands, unsigned, P, const char *); F(LLVMGetNamedMetadataOperands, void, P, const char *, P *); F(LLVMGetMDNodeNumOperands, unsigned, P); F(LLVMGetMDNodeOperands, void, P, P *); F(LLVMGetMDString, const char *, P, unsigned *); F(LLVMGetValueName, const char *, P);
    F(LLVMIsAConstantInt, P, P); F(LLVMConstIntGetZExtValue, unsigned long long, P);
    int fd = open(v[2], O_RDONLY); struct stat s; if (fd < 0 || fstat(fd, &s)) return 1;
    size_t n = s.st_size; unsigned char *d = mmap(0, n, PROT_READ, MAP_PRIVATE, fd, 0);
    for (size_t i = 0; i + 20 < n; i++) {
        unsigned char *q = memchr(d + i, 0xDE, n - 20 - i); if (!q) break; i = q - d;
        if (d[i + 1] != 0xC0 || d[i + 2] != 0x17 || d[i + 3] != 0x0B) continue;
        unsigned off, size; memcpy(&off, d + i + 8, 4); memcpy(&size, d + i + 12, 4); if (off > 64 || i + off + (size_t)size > n || size < 32) continue;
        P context = LLVMContextCreate(), m = 0; LLVMContextSetDiagnosticHandler(context, ignore, NULL);
        if (!LLVMParseBitcodeInContext2(context, LLVMCreateMemoryBufferWithMemoryRangeCopy((char *)d + i + off, size, "m"), &m)) {
            unsigned count = LLVMGetNamedMetadataNumOperands(m, "air.fragment"); P entries[64]; if (count > 64) count = 0; if (count) LLVMGetNamedMetadataOperands(m, "air.fragment", entries);
            for (unsigned e = 0; e < count; e++) {
                if (LLVMGetMDNodeNumOperands(entries[e]) < 3) continue; P parts[16]; if (LLVMGetMDNodeNumOperands(entries[e]) > 16) continue; LLVMGetMDNodeOperands(entries[e], parts); if (!parts[0]) continue;
                printf("%s", LLVMGetValueName(parts[0]));
                for (int side = 2; side > 0; side--) {
                    printf("\t"); unsigned k = LLVMGetMDNodeNumOperands(parts[side]); P *items = calloc(k + 1, sizeof(P)); LLVMGetMDNodeOperands(parts[side], items);
                    for (unsigned a = 0; a < k; a++) {
                        unsigned fields = LLVMGetMDNodeNumOperands(items[a]); P *w = calloc(fields + 1, sizeof(P)); LLVMGetMDNodeOperands(items[a], w); const char *t[40] = {0}; unsigned length;
                        for (unsigned x = 0; x < fields && x < 40; x++) t[x] = w[x] ? LLVMGetMDString(w[x], &length) : 0;
                        const char *type = 0, *name = 0, *kind = 0, *link = 0; int index = -1, conditional = 0;
                        for (unsigned x = 0; x < fields && x < 40; x++) { if (!t[x]) { if (x && t[x - 1] && !strcmp(t[x - 1], "air.render_target") && w[x] && LLVMIsAConstantInt(w[x])) index = (int)LLVMConstIntGetZExtValue(w[x]); continue; }
                            if (!strcmp(t[x], "air.fragment_input") || !strcmp(t[x], "air.render_target")) { kind = t[x]; if (x + 1 < fields && t[x + 1]) link = t[x + 1]; }
                            if (!strcmp(t[x], "air.function_constant")) conditional = 1;
                            if (!strcmp(t[x], "air.arg_type_name") && x + 1 < fields) type = t[x + 1]; if (!strcmp(t[x], "air.arg_name") && x + 1 < fields) name = t[x + 1]; }
                        if (kind && type) printf("%c|%s|%s|%s|%d|%d;", kind[4] == 'r' ? 'T' : 'I', type, name ? name : "", link ? link : "", index, conditional);
                        free(w);
                    }
                    free(items);
                }
                printf("\n");
            }
        }
        LLVMContextDispose(context); i += off + size - 1;
    }
    return 0;
}
