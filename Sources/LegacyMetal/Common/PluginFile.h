// Finding a compiler plugin among the loaded images by its file name.
#pragma once
#include <string.h>
#include <initializer_list>

static inline bool hasFileName(const char *path, std::initializer_list<const char *> names) {
    if (!path) return false;
    const char *lastSlash = strrchr(path, '/'), *fileName = lastSlash ? lastSlash + 1 : path;
    for (const char *name : names)
        if (!strcmp(fileName, name)) return true;
    return false;
}
