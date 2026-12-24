//
// MJDOOM entry points (mjdoom.h): engine lifetime, host callbacks, key queue.
//
#include <setjmp.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#include <time.h>
#include <unistd.h>
#endif

#include "doomtype.h"
#include "m_argv.h"
#include "m_misc.h"
#include "mj_internal.h"

void D_DoomMain(void);
void D_RunFrame(void);

mj_host_t MJ_Host;
mj_options_t MJ_Options;

typedef enum { MJ_STATE_IDLE, MJ_STATE_RUNNING, MJ_STATE_STOPPED } mj_state_t;
static mj_state_t state = MJ_STATE_IDLE;

// Target of `MJ_Exit`; armed on every entry from the host.
static jmp_buf exit_jump;

#define KEY_QUEUE_SIZE 64
static struct { int pressed, key, ch; } key_queue[KEY_QUEUE_SIZE];
static unsigned int key_read, key_write;

int MJ_GetApiVersion(void)
{
    return MJ_API_VERSION;
}

// UTF-8 path of the module MJDOOM is built into, as Doom's file functions expect. (a DLL, or the host executable when linked in)
#ifdef _WIN32
static char *ModulePath(void)
{
    HMODULE module = NULL;
    wchar_t path[MAX_PATH] = L"mjdoom";
    char *result;

    if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           (LPCWSTR)&ModulePath, &module))
    {
        GetModuleFileNameW(module, path, MAX_PATH);
    }
    result = M_ConvertWideToUtf8(path);
    return result != NULL ? result : M_StringDuplicate("mjdoom");
}
#else
static char *ModulePath(void)
{
    Dl_info info;

    if (dladdr((const void *)&ModulePath, &info) && info.dli_fname)
    {
        return M_StringDuplicate(info.dli_fname);
    }
    return M_StringDuplicate("mjdoom");
}
#endif

// Exactly one IWAD source, a known `MJ_GAME_*`, and in-memory data that WAD offsets (i32) can reach.
static boolean IsValidIwad(const mj_options_t *opts)
{
    if ((opts->iwad_path == NULL) == (opts->iwad_data == NULL))
    {
        return false;
    }
    return opts->iwad_game >= MJ_GAME_AUTO && opts->iwad_game <= MJ_GAME_HACX
        && (opts->iwad_data == NULL || opts->iwad_size >= 0);
}

int MJ_Create(const mj_host_t *host, const mj_options_t *opts)
{
    if (state != MJ_STATE_IDLE || host == NULL || host->present == NULL || opts == NULL || !IsValidIwad(opts))
    {
        return 0;
    }

    MJ_Host = *host;
    state = MJ_STATE_RUNNING;
    if (setjmp(exit_jump) != 0)
    {
        return 0;
    }

    MJ_Options = *opts;
    MJ_Options.iwad_path = NULL;
    MJ_Options.config_dir = opts->config_dir ? M_StringDuplicate(opts->config_dir) : NULL;
    MJ_Options.argc = 0;
    MJ_Options.argv = NULL;

    // Doom reads `myargv` for the whole session (`M_CheckParm`), so it owns copies of every string.
    const int extra = (opts->argv != NULL && opts->argc > 0) ? opts->argc : 0;
    myargc = 0;
    myargv = malloc((3 + extra) * sizeof(char *));
    myargv[myargc++] = ModulePath();    // IWAD search and `exedir` start from `argv[0]`
    // An IWAD file goes in as `-iwad`, while the in-memory one is picked up by `D_FindIWAD` without it.
    if (opts->iwad_path != NULL)
    {
        myargv[myargc++] = M_StringDuplicate("-iwad");
        myargv[myargc++] = M_StringDuplicate(opts->iwad_path);
    }
    for (int i = 0; i < extra; ++i)
    {
        myargv[myargc++] = M_StringDuplicate(opts->argv[i]);
    }

    M_FindResponseFile();
    M_SetExeDir();
    D_DoomMain();   // returns before the frame loop, see `D_DoomLoop`
    return 1;
}

int MJ_Tick(void)
{
    if (state != MJ_STATE_RUNNING)
    {
        return 0;
    }
    if (setjmp(exit_jump) != 0)
    {
        return 0;
    }

    D_RunFrame();
    return 1;
}

void MJ_PostKey(int pressed, int key, int ch)
{
    const unsigned int next = (key_write + 1) % KEY_QUEUE_SIZE;
    if (next == key_read)
    {
        return;     // drops the new event when full, keeping unread ones
    }
    key_queue[key_write].pressed = pressed;
    key_queue[key_write].key = key;
    key_queue[key_write].ch = ch;
    key_write = next;
}

boolean MJ_PopKey(int *pressed, int *key, int *ch)
{
    if (key_read == key_write)
    {
        return false;
    }
    *pressed = key_queue[key_read].pressed;
    *key = key_queue[key_read].key;
    *ch = key_queue[key_read].ch;
    key_read = (key_read + 1) % KEY_QUEUE_SIZE;
    return true;
}

#ifdef _WIN32
const char *MJ_ValidUtf8(const char *text, char **copy)
{
    wchar_t *wide;
    int length;

    *copy = NULL;
    if (text == NULL || MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, NULL, 0) != 0)
    {
        return text;
    }
    // Without `MB_ERR_INVALID_CHARS` the bad bytes become U+FFFD, so the round trip yields valid UTF-8.
    length = MultiByteToWideChar(CP_UTF8, 0, text, -1, NULL, 0);
    wide = malloc((size_t)length * sizeof(wchar_t));
    if (wide != NULL && MultiByteToWideChar(CP_UTF8, 0, text, -1, wide, length) != 0)
    {
        length = WideCharToMultiByte(CP_UTF8, 0, wide, -1, NULL, 0, NULL, NULL);
        *copy = malloc((size_t)length);
        if (*copy != NULL)
        {
            WideCharToMultiByte(CP_UTF8, 0, wide, -1, *copy, length, NULL, NULL);
        }
    }
    free(wide);
    return *copy != NULL ? *copy : "?";
}
#else
// macOS port: same contract without Win32 — valid input passes through, and a
// copy with every invalid byte replaced by '?' stands in otherwise.
static int Utf8SequenceLength(const unsigned char *s, size_t left)
{
    unsigned char b0 = s[0];
    int length, i;
    unsigned int cp;

    if (b0 < 0x80) { return 1; }
    else if ((b0 & 0xE0) == 0xC0) { length = 2; cp = b0 & 0x1Fu; }
    else if ((b0 & 0xF0) == 0xE0) { length = 3; cp = b0 & 0x0Fu; }
    else if ((b0 & 0xF8) == 0xF0) { length = 4; cp = b0 & 0x07u; }
    else { return 0; }
    if ((size_t)length > left) { return 0; }
    for (i = 1; i < length; ++i)
    {
        if ((s[i] & 0xC0) != 0x80) { return 0; }
        cp = (cp << 6) | (s[i] & 0x3Fu);
    }
    if ((length == 2 && cp < 0x80u) || (length == 3 && cp < 0x800u) ||
        (length == 4 && cp < 0x10000u) || (cp >= 0xD800u && cp <= 0xDFFFu) || cp > 0x10FFFFu)
    {
        return 0;
    }
    return length;
}

const char *MJ_ValidUtf8(const char *text, char **copy)
{
    const unsigned char *s;
    size_t n, i;
    boolean valid = true;

    *copy = NULL;
    if (text == NULL)
    {
        return text;
    }
    s = (const unsigned char *)text;
    n = strlen(text);
    for (i = 0; i < n;)
    {
        const int length = Utf8SequenceLength(s + i, n - i);
        if (length == 0) { valid = false; break; }
        i += (size_t)length;
    }
    if (valid)
    {
        return text;
    }
    *copy = malloc(n + 1);
    if (*copy == NULL)
    {
        return "?";
    }
    for (i = 0; i < n;)
    {
        const int length = Utf8SequenceLength(s + i, n - i);
        if (length == 0)
        {
            (*copy)[i] = '?';
            i += 1;
        }
        else
        {
            memcpy(*copy + i, s + i, (size_t)length);
            i += (size_t)length;
        }
    }
    (*copy)[n] = '\0';
    return *copy;
}
#endif

void MJ_Exit(int code, const char *message)
{
    char *copy;

    state = MJ_STATE_STOPPED;
    MJ_LogFlush();
    if (MJ_Host.on_exit)
    {
        MJ_Host.on_exit(MJ_Host.user, code, MJ_ValidUtf8(message, &copy));
        free(copy);
    }
    longjmp(exit_jump, 1);
}

void MJ_CrtExit(int code)
{
    char message[64];

    if (code == 0)
    {
        MJ_Exit(0, NULL);
    }
    M_snprintf(message, sizeof(message), "Doom called exit(%d).", code);
    MJ_Exit(-1, message);
}

#ifndef _WIN32
static uint32_t SystemTicksMs(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)((uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u);
}
#endif

uint32_t MJ_HostTicksMs(void)
{
#ifdef _WIN32
    return MJ_Host.ticks_ms ? MJ_Host.ticks_ms(MJ_Host.user) : (uint32_t)GetTickCount64();
#else
    return MJ_Host.ticks_ms ? MJ_Host.ticks_ms(MJ_Host.user) : SystemTicksMs();
#endif
}

void MJ_HostSleepMs(uint32_t ms)
{
    if (MJ_Host.sleep_ms)
    {
        MJ_Host.sleep_ms(MJ_Host.user, ms);
    }
    else
    {
#ifdef _WIN32
        Sleep(ms);
#else
        usleep(ms * 1000u);
#endif
    }
}

char *MJ_GetPrefPath(void)
{
    char *dir;

    if (MJ_Options.config_dir != NULL && MJ_Options.config_dir[0] != '\0')
    {
        dir = M_StringDuplicate(MJ_Options.config_dir);
    }
    else
    {
        const char *appdata = M_getenv("APPDATA");  // UTF-8, unlike `getenv`
        dir = M_StringJoin(appdata ? appdata : ".", DIR_SEPARATOR_S, "mjdoom", NULL);
    }

    if (!M_StringEndsWith(dir, DIR_SEPARATOR_S))
    {
        char *with_separator = M_StringJoin(dir, DIR_SEPARATOR_S, NULL);
        free(dir);
        dir = with_separator;
    }
    M_MakeDirectory(dir);
    return dir;
}
