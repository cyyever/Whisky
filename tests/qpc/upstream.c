/* Build the unmodified upstream ntdll time suite as a standalone executable. */
#define STANDALONE
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include "wine/test.h"

extern void func_time(void);
const struct test winetest_testlist[] = {{"time", func_time}, {0, 0}};

const char *__cdecl __wine_dbg_strdup(const char *str)
{
    static _Thread_local char buffers[8][512];
    static _Thread_local unsigned int next;
    char *buffer = buffers[next++ % 8];
    size_t size;

    if (!str) str = "(null)";
    size = strlen(str);
    if (size >= sizeof(buffers[0])) size = sizeof(buffers[0]) - 1;
    memcpy(buffer, str, size);
    buffer[size] = 0;
    return buffer;
}
