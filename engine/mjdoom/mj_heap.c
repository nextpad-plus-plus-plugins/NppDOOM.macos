//
// MJDOOM heap: the engine's `malloc` family on a heap of its own, destroyed whole at exit.
// Doom never frees its zone, and the static CRT allocates from the process heap,
// so without this every engine run would leave its memory in the host.
//
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
// macOS port: the same "private heap destroyed whole at unload" idea, on a
// malloc zone. `atexit` in a dylib runs at dlclose (__cxa_finalize), so each
// DOOM session's memory goes away with its engine module, like on Windows.
#include <malloc/malloc.h>

static malloc_zone_t *engine_zone;

static void DestroyZone(void)
{
    malloc_destroy_zone(engine_zone);
    engine_zone = NULL;
}

static malloc_zone_t *GetZone(void)
{
    if (!engine_zone)
    {
        engine_zone = malloc_create_zone(0, 0);
        if (engine_zone)
        {
            malloc_set_zone_name(engine_zone, "MJDOOM");
            atexit(DestroyZone);
        }
    }
    return engine_zone;
}

void *MJ_Malloc(size_t size)
{
    malloc_zone_t *zone = GetZone();
    return zone ? malloc_zone_malloc(zone, size) : NULL;
}

void *MJ_Calloc(size_t count, size_t size)
{
    malloc_zone_t *zone = GetZone();
    if (!zone || (size != 0 && count > SIZE_MAX / size))
    {
        return NULL;
    }
    return malloc_zone_calloc(zone, count, size);
}

void *MJ_Realloc(void *block, size_t size)
{
    if (!block)
    {
        return MJ_Malloc(size);
    }
    if (size == 0)
    {
        MJ_Free(block);
        return NULL;
    }
    return malloc_zone_realloc(engine_zone, block, size);
}

void MJ_Free(void *block)
{
    if (block)
    {
        malloc_zone_free(engine_zone, block);
    }
}

char *MJ_Strdup(const char *text)
{
    size_t size;
    char *copy;

    if (!text)
    {
        return NULL;
    }
    size = strlen(text) + 1;
    copy = MJ_Malloc(size);
    if (copy)
    {
        memcpy(copy, text, size);
    }
    return copy;
}

#else // _WIN32

#include <windows.h>

static HANDLE engine_heap;

static void DestroyHeap(void)
{
    HeapDestroy(engine_heap);
    engine_heap = NULL;
}

static HANDLE GetHeap(void)
{
    if (!engine_heap)
    {
        engine_heap = HeapCreate(0, 0, 0);
        // NOTE: In a module with the static CRT, `atexit` runs when the module unloads, not only at process exit.
        if (engine_heap)
        {
            atexit(DestroyHeap);
        }
    }
    return engine_heap;
}

void *MJ_Malloc(size_t size)
{
    HANDLE heap = GetHeap();
    return heap ? HeapAlloc(heap, 0, size) : NULL;
}

void *MJ_Calloc(size_t count, size_t size)
{
    HANDLE heap = GetHeap();
    if (!heap || (size != 0 && count > SIZE_MAX / size))
    {
        return NULL;
    }
    return HeapAlloc(heap, HEAP_ZERO_MEMORY, count * size);
}

void *MJ_Realloc(void *block, size_t size)
{
    if (!block)
    {
        return MJ_Malloc(size);
    }
    if (size == 0)
    {
        // Frees and returns NULL, like the CRT's `realloc`.
        MJ_Free(block);
        return NULL;
    }
    return HeapReAlloc(engine_heap, 0, block, size);
}

void MJ_Free(void *block)
{
    if (block)
    {
        HeapFree(engine_heap, 0, block);
    }
}

char *MJ_Strdup(const char *text)
{
    size_t size;
    char *copy;

    if (!text)
    {
        return NULL;
    }
    size = strlen(text) + 1;
    copy = MJ_Malloc(size);
    if (copy)
    {
        memcpy(copy, text, size);
    }
    return copy;
}

#endif // _WIN32
