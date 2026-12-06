/*
 * Windows input daemon counterpart to main.c.
 *
 * Same line protocol over stdin/stdout (local helper) or a loopback socket
 * (`--listen <port>`, phone via `adb reverse tcp:<port> tcp:<port>`).
 *
 *   m  <dx> <dy>      relative pointer motion (floats)
 *   b  <btn> <0|1>    button press/release (1=L 2=M 3=R 4=side 5=extra)
 *   c  <btn>          click (press+release in one command)
 *   s  <dx> <dy>      smooth scroll delta (floats, in pixels)
 *   d  <dx> <dy>      discrete scroll delta (ints, in notches)
 *   q                 end current scroll gesture
 *   k  <key> <0|1>    keyboard key (evdev code passed through unchanged)
 *   ch <k1,k2,...>    key chord burst (press all, release all in reverse,
 *                     ~15ms apart) -- atomic, safe on lossy transports:
 *                     if the line itself is lost nothing is injected and no
 *                     key can ever stay stuck
 *   kb <0|1>          virtual keyboard on/off (no-op: we inject into the
 *                     session directly, there is no separate device)
 *   ping -> pong
 *   quit
 *
 * Output:
 *   state ready backend=win32-touchpad   (Windows 11 native precision pad)
 *   state ready backend=win32            (SendInput synthetic fallback)
 *   locks <caps> <num>                   (desktop lock LEDs, 0/1)
 *   key <evdev> <0|1>                    (physical key press/release mirror)
 *   key -1 0                             (release all mirrored keys)
 *   ptr <dx> <dy>                        (physical pointer movement mirror)
 *   ptrbtn <btn> <0|1>                   (physical mouse button mirror)
 *   err <message>
 *   pong
 *
 * Two injection backends:
 *
 *   1. win32-touchpad (Windows 11): a user-mode synthetic Precision Touchpad
 *      via CreateSyntheticPointerDevice2(PT_TOUCHPAD) + InjectSyntheticPointerInput.
 *      The raw 't <n> <id>:<x>,<y>' frames are forwarded into the real Windows
 *      touchpad stack, so scrolling, pinch-zoom, taps, drags and 3/4-finger
 *      gestures are interpreted by the OS exactly like a hardware touchpad.
 *      This needs NO driver and NO code-signing certificate.
 *
 *   2. win32 (fallback, any Windows): SendInput synthetic commands. The 't'
 *      frame mode is unavailable here, so gesture interpretation happens in
 *      the Flutter app (m/b/c/s/d/k/ch commands), exactly the non-uinput path.
 *
 * Implementation notes:
 *   - evdev key codes are mapped to Windows virtual keys (they coincide with
 *     PS/2 set-1 scan codes in the main letter/number block, but explicit VK
 *     mapping is used for the rest).
 *   - scroll is emitted as wheel notches (WHEEL_DELTA = 120) per 20 px.
 *   - a client that disconnects while holding buttons/keys/touches gets
 *     everything released by release_all() so nothing stays stuck.
 */

#define WIN32_LEAN_AND_MEAN
/* Raise the SDK target so POINTER_INFO / POINTER_TYPE_INFO and the pointer
 * injection declarations are visible. The new touchpad entry points are still
 * loaded dynamically, so the helper keeps running (SendInput fallback) on
 * older Windows builds where they are absent. */
#define _WIN32_WINNT 0x0A00
#define WINVER 0x0A00
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shellapi.h>
#include <mstcpip.h>
#include <hidsdi.h>
#include <hidusage.h>
#include <hidpi.h>

#include <conio.h>
#include <fcntl.h>
#include <io.h>
#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHEEL_NOTCH_PX 20.0

/* bit (btn-1) for protocol buttons 1..5 currently held */
static uint32_t held_btns = 0;
static int held_keys[64];
static int nheld_keys = 0;

static DWORD last_cmd_ms = 0; /* GetTickCount() of last handled command */
#define IDLE_RELEASE_MS 800   /* auto-release stuck non-modifier keys past this */

/* Last Caps/Num Lock state reported to the app (-1 = not sent yet). */
static int last_caps_lock = -1;
static int last_num_lock = -1;

/* Modifier keys are meant to be held long (user reaches for the next key),
 * so the idle watchdog must never release them early, otherwise combos like
 * Alt+Tab or Shift+a distant key (numbers, punctuation) silently drop the
 * modifier -- seen live as Shift+/ typing "/" instead of "?". */
static bool
is_modifier(int key)
{
    switch (key) {
    case 29:  /* Ctrl */
    case 42:  /* Shift */
    case 54:  /* R-Shift */
    case 56:  /* Alt */
    case 97:  /* R-Ctrl */
    case 100: /* R-Alt */
    case 125: /* Super */
    case 126: /* R-Super */
    case 58:  /* Caps */
        return true;
    default:
        return false;
    }
}

static double mouse_ax = 0, mouse_ay = 0; /* motion accumulator (subpixel) */
static double scroll_sx = 0, scroll_sy = 0; /* scroll accumulator (px) */

static void idle_release_keys(void); /* defined below with release guard */

static bool use_sock = false;   /* replies/state go to the socket when true */
static SOCKET out_sock = INVALID_SOCKET;
static SOCKET g_listen_sock = INVALID_SOCKET; /* for pending-client checks */

/* Partial line buffer shared by stdin and socket input. Reset when a new
 * client connects so a half-received line cannot corrupt the next session. */
static char inbuf[4096];
static size_t inlen = 0;

/* --------------------------------------------------------- tray control */
/* The tray thread only flips these flags; the server loop owns all sockets,
 * so nothing is closed from underneath a blocking recv/accept. */
static volatile LONG g_restart = 0;
static volatile LONG g_exit = 0;
static HWND g_tray_hwnd = NULL;
static NOTIFYICONDATAW g_nid;
static UINT g_taskbar_created = 0;
static wchar_t g_tray_tip[128];

#define WM_TRAY_ICON (WM_APP + 1)
#define IDM_TRAY_CONSOLE 41001
#define IDM_TRAY_RESTART 41002
#define IDM_TRAY_EXIT 41003

/* ------------------------------------------------------------- output */

/* Replies come from the server loop and (for physical-key mirroring) the
 * keyboard hook thread, so serialise whole lines to avoid interleaving. */
static CRITICAL_SECTION g_out_cs;

static void
out_write(const char *buf, size_t n)
{
    if (use_sock) {
        if (out_sock != INVALID_SOCKET)
            (void)send(out_sock, buf, (int)n, 0);
        return;
    }
    (void)fwrite(buf, 1, n, stdout);
    (void)fflush(stdout);
}

static void
reply(const char *fmt, ...)
{
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n > 0) {
        if ((size_t)n >= sizeof buf)
            n = (int)(sizeof buf) - 1;
        EnterCriticalSection(&g_out_cs);
        out_write(buf, (size_t)n);
        out_write("\n", 1);
        LeaveCriticalSection(&g_out_cs);
    }
}

/* ------------------------------------- physical keyboard mirroring (win) */

/* Only forward real (non-injected) key activity, and only while a client is
 * connected. g_key_down tracks what the app currently shows as pressed so
 * auto-repeat does not spam the link, and it is cleared per session. */
static int g_key_active = 0;
static unsigned char g_key_down[256];

/* Physical pointer accumulator. Movement is coalesced to ~60 Hz and then
 * mirrored as small relative deltas so the app can draw a cursor trail. */
static int g_ptr_dx = 0;
static int g_ptr_dy = 0;
static DWORD g_ptr_last_ms = 0;
static POINT g_ptr_last_pt;
static int g_ptr_have_last = 0;

static void
ptr_flush_locked(void)
{
    if (g_ptr_dx == 0 && g_ptr_dy == 0)
        return;
    char line[48];
    int n = snprintf(line, sizeof line, "ptr %d %d\n", g_ptr_dx, g_ptr_dy);
    if (n > 0)
        out_write(line, (size_t)n);
    g_ptr_dx = 0;
    g_ptr_dy = 0;
}

/* Physical precision-touchpad contacts. Windows delivers raw HID reports to
 * a RIDEV_INPUTSINK window even while another app is focused; each report is
 * one PTP contact with id, tip switch and absolute X/Y. */
static PHIDP_PREPARSED_DATA g_pad_pp = NULL;
static HIDP_CAPS g_pad_caps;
static HANDLE g_pad_dev = NULL;
static HANDLE g_pad_ignored = NULL;
static ULONG g_pad_xmin = 0, g_pad_xmax = 1;
static ULONG g_pad_ymin = 0, g_pad_ymax = 1;
static int g_pad_ready = 0;
static int g_pad_last_valid[16];
static int g_pad_last_tip[16];
static int g_pad_last_x[16];
static int g_pad_last_y[16];
static HWND g_pad_hwnd = NULL;

static void
pad_reset(void)
{
    memset(g_pad_last_valid, 0, sizeof g_pad_last_valid);
}

static void
keysync_session_begin(void)
{
    EnterCriticalSection(&g_out_cs);
    memset(g_key_down, 0, sizeof g_key_down);
    g_ptr_dx = 0;
    g_ptr_dy = 0;
    g_ptr_last_ms = 0;
    g_ptr_have_last = 0;
    pad_reset();
    g_key_active = 1;
    out_write("key -1 0\n", 9);
    LeaveCriticalSection(&g_out_cs);
}

static void
keysync_session_end(void)
{
    EnterCriticalSection(&g_out_cs);
    g_key_active = 0;
    LeaveCriticalSection(&g_out_cs);
}

static void
pad_value_range(USAGE page, USAGE usage, ULONG *lo, ULONG *hi)
{
    USHORT n = g_pad_caps.NumberInputValueCaps;
    if (n == 0)
        return;
    HIDP_VALUE_CAPS *caps = (HIDP_VALUE_CAPS*)calloc(n, sizeof *caps);
    if (caps == NULL)
        return;
    if (HidP_GetValueCaps(HidP_Input, caps, &n, g_pad_pp) ==
        HIDP_STATUS_SUCCESS) {
        for (USHORT i = 0; i < n; i++) {
            USAGE u = caps[i].IsRange ? caps[i].Range.UsageMin
                                      : caps[i].NotRange.Usage;
            if (caps[i].UsagePage == page && u == usage) {
                *lo = (ULONG)caps[i].LogicalMin;
                *hi = (ULONG)caps[i].LogicalMax;
                break;
            }
        }
    }
    free(caps);
}

static int
pad_prepare(HANDLE dev)
{
    if (g_pad_pp != NULL) {
        free(g_pad_pp);
        g_pad_pp = NULL;
    }
    g_pad_ready = 0;
    g_pad_dev = dev;

    UINT psz = 0;
    GetRawInputDeviceInfoW(dev, RIDI_PREPARSEDDATA, NULL, &psz);
    if (psz == 0)
        return 0;
    g_pad_pp = (PHIDP_PREPARSED_DATA)malloc(psz);
    if (g_pad_pp == NULL)
        return 0;
    if (GetRawInputDeviceInfoW(dev, RIDI_PREPARSEDDATA, g_pad_pp, &psz) ==
        (UINT)-1) {
        free(g_pad_pp);
        g_pad_pp = NULL;
        return 0;
    }
    if (HidP_GetCaps(g_pad_pp, &g_pad_caps) != HIDP_STATUS_SUCCESS) {
        free(g_pad_pp);
        g_pad_pp = NULL;
        return 0;
    }

    g_pad_xmin = 0;
    g_pad_xmax = 1;
    g_pad_ymin = 0;
    g_pad_ymax = 1;
    pad_value_range(0x01, 0x30, &g_pad_xmin, &g_pad_xmax);
    pad_value_range(0x01, 0x31, &g_pad_ymin, &g_pad_ymax);
    if (g_pad_xmax <= g_pad_xmin)
        g_pad_xmax = g_pad_xmin + 1;
    if (g_pad_ymax <= g_pad_ymin)
        g_pad_ymax = g_pad_ymin + 1;
    /* Raw Input also reports the synthetic precision touchpad this helper
     * injects into. Its logical range is exactly 9999x5999 himetric, so
     * mirroring it back would duplicate every app touch as a "physical"
     * contact. Ignore that device and keep only real hardware. */
    if (g_pad_xmax == 9999 && g_pad_ymax == 5999) {
        free(g_pad_pp);
        g_pad_pp = NULL;
        g_pad_ignored = dev;
        fprintf(stderr, "[helper] raw touchpad: ignoring synthetic device\n");
        return 0;
    }
    g_pad_ready = 1;
    fprintf(stderr, "[helper] raw touchpad %lux%lu\n", g_pad_xmax, g_pad_ymax);
    return 1;
}

static int
pad_clamp1000(long v, ULONG lo, ULONG hi)
{
    long span = (long)(hi - lo);
    long n = span > 0 ? (v - (long)lo) * 1000 / span : 0;
    if (n < 0)
        n = 0;
    if (n > 1000)
        n = 1000;
    return (int)n;
}

static void
pad_report(RAWINPUT *raw)
{
    if (!g_key_active)
        return;
    if (raw->header.hDevice == g_pad_ignored)
        return;
    if (raw->header.hDevice != g_pad_dev && !pad_prepare(raw->header.hDevice))
        return;
    if (!g_pad_ready)
        return;

    PCHAR rep = (PCHAR)raw->data.hid.bRawData;
    ULONG len = raw->data.hid.dwSizeHid;
    if (len < 2)
        return;

    ULONG id = 0, x = 0, y = 0;
    if (HidP_GetUsageValue(HidP_Input, 0x0D, 0, 0x51, &id, g_pad_pp, rep,
                           len) != HIDP_STATUS_SUCCESS)
        return;
    if (HidP_GetUsageValue(HidP_Input, 0x01, 0, 0x30, &x, g_pad_pp, rep,
                           len) != HIDP_STATUS_SUCCESS)
        return;
    if (HidP_GetUsageValue(HidP_Input, 0x01, 0, 0x31, &y, g_pad_pp, rep,
                           len) != HIDP_STATUS_SUCCESS)
        return;
    if (id > 15)
        return;

    int tip = 0;
    USAGE usages[32];
    ULONG n = 32;
    if (HidP_GetUsages(HidP_Input, 0x0D, 0, usages, &n, g_pad_pp, rep,
                       len) == HIDP_STATUS_SUCCESS) {
        for (ULONG i = 0; i < n; i++) {
            if (usages[i] == 0x42) {
                tip = 1;
                break;
            }
        }
    }

    int nx = pad_clamp1000((long)x, g_pad_xmin, g_pad_xmax);
    int ny = pad_clamp1000((long)y, g_pad_ymin, g_pad_ymax);
    if (g_pad_last_valid[id] && g_pad_last_tip[id] == tip &&
        g_pad_last_x[id] == nx && g_pad_last_y[id] == ny)
        return;
    g_pad_last_valid[id] = 1;
    g_pad_last_tip[id] = tip;
    g_pad_last_x[id] = nx;
    g_pad_last_y[id] = ny;

    char line[64];
    int l = snprintf(line, sizeof line, "pad %lu %d %d %d\n", id, tip, nx, ny);
    if (l <= 0)
        return;
    EnterCriticalSection(&g_out_cs);
    out_write(line, (size_t)l);
    LeaveCriticalSection(&g_out_cs);
}

static LRESULT CALLBACK
pad_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_INPUT) {
        UINT size = 0;
        GetRawInputData((HRAWINPUT)lp, RID_INPUT, NULL, &size,
                        sizeof(RAWINPUTHEADER));
        if (size > 0 && size < 2048) {
            BYTE buf[2048];
            if (GetRawInputData((HRAWINPUT)lp, RID_INPUT, buf, &size,
                                sizeof(RAWINPUTHEADER)) == size) {
                RAWINPUT *raw = (RAWINPUT*)buf;
                if (raw->header.dwType == RIM_TYPEHID) {
                    RID_DEVICE_INFO di;
                    memset(&di, 0, sizeof di);
                    di.cbSize = sizeof di;
                    UINT dl = sizeof di;
                    GetRawInputDeviceInfoW(raw->header.hDevice,
                                           RIDI_DEVICEINFO, &di, &dl);
                    if (di.hid.usUsagePage == 0x0D &&
                        di.hid.usUsage == 0x05)
                        pad_report(raw);
                }
            }
        }
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void
pad_start(void)
{
    WNDCLASSW wc;
    memset(&wc, 0, sizeof wc);
    wc.lpfnWndProc = pad_wndproc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"ToBoardPadRaw";
    RegisterClassW(&wc);
    g_pad_hwnd = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
                                 wc.lpszClassName, L"ToBoardPadRaw", 0, 0, 0,
                                 0, 0, HWND_MESSAGE, NULL, wc.hInstance, NULL);
    if (g_pad_hwnd == NULL) {
        fprintf(stderr, "[helper] raw touchpad window failed %lu\n",
                GetLastError());
        return;
    }
    RAWINPUTDEVICE rid;
    rid.usUsagePage = 0x0D;
    rid.usUsage = 0x05;
    rid.dwFlags = RIDEV_INPUTSINK;
    rid.hwndTarget = g_pad_hwnd;
    if (!RegisterRawInputDevices(&rid, 1, sizeof rid))
        fprintf(stderr, "[helper] raw touchpad register failed %lu\n",
                GetLastError());
}

/* Map a Windows scan code (set 1) to a Linux evdev key code. For the main
 * block the two are numerically identical, which is exactly what the app's
 * keyboard uses; only the E0-extended cursor/modifier cluster differs. */
static int
evdev_from_hook(DWORD vk, DWORD scan, DWORD flags)
{
    /* Keypad keys share scan codes with navigation keys; the app has no
     * keypad, so ignore them rather than mis-highlighting arrows/Home. */
    if (vk >= VK_NUMPAD0 && vk <= VK_NUMPAD9)
        return -1;
    if (vk == VK_MULTIPLY || vk == VK_ADD || vk == VK_SUBTRACT ||
        vk == VK_DECIMAL || vk == VK_DIVIDE)
        return -1;

    if (flags & LLKHF_EXTENDED) {
        switch (scan) {
        case 0x1D: return 97;  /* Right Ctrl */
        case 0x38: return 100; /* Right Alt */
        case 0x37: return 99;  /* Print Screen */
        case 0x47: return 102; /* Home */
        case 0x48: return 103; /* Up */
        case 0x49: return 104; /* Page Up */
        case 0x4B: return 105; /* Left */
        case 0x4D: return 106; /* Right */
        case 0x4F: return 107; /* End */
        case 0x50: return 108; /* Down */
        case 0x51: return 109; /* Page Down */
        case 0x52: return 110; /* Insert */
        case 0x53: return 111; /* Delete */
        case 0x5B: return 125; /* Left Win */
        case 0x5C: return 126; /* Right Win */
        default:   return -1;
        }
    }

    switch (scan) {
    case 0x01: return 1;   /* Esc */
    case 0x02 ... 0x0D: return (int)scan; /* 1..0, minus, equals */
    case 0x0E: return 14;  /* Backspace */
    case 0x0F: return 15;  /* Tab */
    case 0x10 ... 0x19: return (int)scan; /* Q..P */
    case 0x1A: return 26;  /* [ */
    case 0x1B: return 27;  /* ] */
    case 0x1C: return 28;  /* Enter */
    case 0x1D: return 29;  /* Left Ctrl */
    case 0x1E ... 0x26: return (int)scan; /* A..L */
    case 0x27: return 39;  /* ; */
    case 0x28: return 40;  /* ' */
    case 0x29: return 41;  /* ` */
    case 0x2A: return 42;  /* Left Shift */
    case 0x2B: return 43;  /* \ */
    case 0x2C ... 0x32: return (int)scan; /* Z..M */
    case 0x33: return 51;  /* , */
    case 0x34: return 52;  /* . */
    case 0x35: return 53;  /* / */
    case 0x36: return 54;  /* Right Shift */
    case 0x38: return 56;  /* Left Alt */
    case 0x39: return 57;  /* Space */
    case 0x3A: return 58;  /* Caps Lock */
    case 0x3B ... 0x44: return (int)scan; /* F1..F10 */
    case 0x45: return 69;  /* Num Lock */
    case 0x46: return 70;  /* Scroll Lock */
    case 0x57: return 87;  /* F11 */
    case 0x58: return 88;  /* F12 */
    default:   return -1;
    }
}

static LRESULT CALLBACK
key_hook_proc(int nCode, WPARAM wParam, LPARAM lParam)
{
    if (nCode == HC_ACTION) {
        KBDLLHOOKSTRUCT *k = (KBDLLHOOKSTRUCT *)lParam;
        if (!(k->flags & LLKHF_INJECTED)) {
            int code = evdev_from_hook(k->vkCode, k->scanCode, k->flags);
            if (code > 0 && code < 256) {
                int down = (k->flags & LLKHF_UP) ? 0 : 1;
                EnterCriticalSection(&g_out_cs);
                if (g_key_active && g_key_down[code] != down) {
                    char line[32];
                    int n = snprintf(line, sizeof line, "key %d %d\n",
                                     code, down);
                    if (n > 0)
                        out_write(line, (size_t)n);
                    g_key_down[code] = (unsigned char)down;
                }
                LeaveCriticalSection(&g_out_cs);
            }
        }
    }
    return CallNextHookEx(NULL, nCode, wParam, lParam);
}

static LRESULT CALLBACK
mouse_hook_proc(int nCode, WPARAM wParam, LPARAM lParam)
{
    if (nCode == HC_ACTION) {
        MSLLHOOKSTRUCT *m = (MSLLHOOKSTRUCT *)lParam;
        if (!(m->flags & LLMHF_INJECTED)) {
            if (wParam == WM_MOUSEMOVE) {
                EnterCriticalSection(&g_out_cs);
                if (g_key_active) {
                    if (!g_ptr_have_last) {
                        g_ptr_last_pt = m->pt;
                        g_ptr_have_last = 1;
                    } else {
                        int dx = (int)(m->pt.x - g_ptr_last_pt.x);
                        int dy = (int)(m->pt.y - g_ptr_last_pt.y);
                        g_ptr_last_pt = m->pt;
                        if (dx != 0 || dy != 0) {
                            g_ptr_dx += dx;
                            g_ptr_dy += dy;
                            DWORD now = GetTickCount();
                            if (now - g_ptr_last_ms >= 15 ||
                                abs(g_ptr_dx) >= 12 || abs(g_ptr_dy) >= 12) {
                                ptr_flush_locked();
                                g_ptr_last_ms = now;
                            }
                        }
                    }
                }
                LeaveCriticalSection(&g_out_cs);
            } else {
                int down = -1, btn = 0;
                switch (wParam) {
                case WM_LBUTTONDOWN: down = 1; btn = 1; break;
                case WM_LBUTTONUP:   down = 0; btn = 1; break;
                case WM_MBUTTONDOWN: down = 1; btn = 2; break;
                case WM_MBUTTONUP:   down = 0; btn = 2; break;
                case WM_RBUTTONDOWN: down = 1; btn = 3; break;
                case WM_RBUTTONUP:   down = 0; btn = 3; break;
                case WM_XBUTTONDOWN:
                    down = 1;
                    btn = (HIWORD(m->mouseData) == XBUTTON1) ? 4 : 5;
                    break;
                case WM_XBUTTONUP:
                    down = 0;
                    btn = (HIWORD(m->mouseData) == XBUTTON1) ? 4 : 5;
                    break;
                default:
                    break;
                }
                if (btn != 0) {
                    EnterCriticalSection(&g_out_cs);
                    if (g_key_active) {
                        ptr_flush_locked();
                        char line[40];
                        int n = snprintf(line, sizeof line, "ptrbtn %d %d\n",
                                         btn, down);
                        if (n > 0)
                            out_write(line, (size_t)n);
                    }
                    LeaveCriticalSection(&g_out_cs);
                }
            }
        }
    }
    return CallNextHookEx(NULL, nCode, wParam, lParam);
}

static DWORD WINAPI
keysync_thread(LPVOID arg)
{
    (void)arg;
    HHOOK key_hook = SetWindowsHookExW(WH_KEYBOARD_LL, key_hook_proc,
                                       GetModuleHandleW(NULL), 0);
    HHOOK mouse_hook = SetWindowsHookExW(WH_MOUSE_LL, mouse_hook_proc,
                                         GetModuleHandleW(NULL), 0);
    if (key_hook == NULL && mouse_hook == NULL)
        return 0;
    pad_start();
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    if (key_hook != NULL)
        UnhookWindowsHookEx(key_hook);
    if (mouse_hook != NULL)
        UnhookWindowsHookEx(mouse_hook);
    return 0;
}

static void
keysync_start(void)
{
    HANDLE h = CreateThread(NULL, 0, keysync_thread, NULL, 0, NULL);
    if (h != NULL)
        CloseHandle(h);
}

static void
dlog(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    (void)fprintf(stderr, "[helper] ");
    (void)vfprintf(stderr, fmt, ap);
    (void)fprintf(stderr, "\n");
    va_end(ap);
}

/* Keep `adb reverse tcp:<port> tcp:<port>` applied while the service runs so
 * USB clients can connect without the user running adb manually. Best-effort:
 * if adb is missing or no device is attached we retry quietly and log only
 * when the state changes. A reverse mapping is lost on unplug/reconnect, so
 * re-applying it periodically makes the service self-healing. */
static DWORD WINAPI
adb_reverse_thread(LPVOID param)
{
    int port = (int)(INT_PTR)param;
    int last_ok = -1;
    while (!g_exit) {
        char cmd[96];
        snprintf(cmd, sizeof cmd, "adb reverse tcp:%d tcp:%d", port, port);

        SECURITY_ATTRIBUTES sa;
        ZeroMemory(&sa, sizeof sa);
        sa.nLength = sizeof sa;
        sa.bInheritHandle = TRUE;
        HANDLE nul = CreateFileA("NUL", GENERIC_READ | GENERIC_WRITE,
                                 FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                                 OPEN_EXISTING, 0, NULL);

        STARTUPINFOA si;
        PROCESS_INFORMATION pi;
        ZeroMemory(&si, sizeof si);
        ZeroMemory(&pi, sizeof pi);
        si.cb = sizeof si;
        si.dwFlags = STARTF_USESHOWWINDOW;
        si.wShowWindow = SW_HIDE;
        if (nul != INVALID_HANDLE_VALUE) {
            si.dwFlags |= STARTF_USESTDHANDLES;
            si.hStdInput = si.hStdOutput = si.hStdError = nul;
        }

        BOOL started = CreateProcessA(NULL, cmd, NULL, NULL,
                                      nul != INVALID_HANDLE_VALUE,
                                      CREATE_NO_WINDOW, NULL, NULL, &si, &pi);
        int ok = 0;
        if (started) {
            DWORD waited = WaitForSingleObject(pi.hProcess, 15000);
            DWORD code = 1;
            if (waited == WAIT_OBJECT_0)
                GetExitCodeProcess(pi.hProcess, &code);
            else
                TerminateProcess(pi.hProcess, 1);
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            ok = (waited == WAIT_OBJECT_0 && code == 0);
        }
        if (nul != INVALID_HANDLE_VALUE)
            CloseHandle(nul);

        if (ok != last_ok) {
            if (ok)
                dlog("adb reverse active on tcp:%d (USB ready)", port);
            else
                dlog("adb reverse waiting (connect USB / install adb)");
            last_ok = ok;
        }

        for (int i = 0; i < 50 && !g_exit; i++)
            Sleep(100);
    }
    return 0;
}

static void
adb_reverse_start(int port)
{
    HANDLE h = CreateThread(NULL, 0, adb_reverse_thread,
                            (LPVOID)(INT_PTR)port, 0, NULL);
    if (h != NULL)
        CloseHandle(h);
}

/* Tell the app about the desktop's lock LEDs so it can highlight Caps/NumLk
 * even when the physical keyboard toggled them. Only changes are sent; the
 * caller resets the cache before a new session to force the initial state. */
static void
poll_locks(void)
{
    int caps = (GetKeyState(VK_CAPITAL) & 1) ? 1 : 0;
    int num = (GetKeyState(VK_NUMLOCK) & 1) ? 1 : 0;
    if (caps == last_caps_lock && num == last_num_lock)
        return;
    last_caps_lock = caps;
    last_num_lock = num;
    reply("locks %d %d", caps, num);
}

/* ------------------------------------------- precision touchpad injection */

/*
 * Windows 11 exposes a user-mode synthetic Precision Touchpad:
 *
 *   CreateSyntheticPointerDevice2(&params)          // pointerType = PT_TOUCHPAD
 *   InjectSyntheticPointerInput(device, contacts, n)
 *
 * Feeding raw contact frames into that device makes the OS run the same
 * touchpad stack a laptop uses (cursor, two-finger scroll, pinch-zoom,
 * tap-to-click, three/four-finger gestures) -- with no kernel driver and no
 * code-signing certificate. Both entry points are resolved dynamically so the
 * helper still builds and runs on Windows 10 and older, where it simply falls
 * back to the SendInput backend (backend=win32).
 */

#define TP_MAX_CONTACTS 5
#define TP_PT_TOUCHPAD 5          /* POINTER_INPUT_TYPE PT_TOUCHPAD */
#define TP_SDCO_PHYSICAL_SIZE 0x1 /* SYNTHETIC_DEVICE_CREATION_OPTIONS */
#define TP_WIDTH_HIMETRIC 10000   /* 100 mm, in 1/100 mm (himetric) units */
#define TP_HEIGHT_HIMETRIC 6000   /* 60 mm */

/* SYNTHETIC_DEVICE_CREATION_PARAMS, reproduced here because MinGW headers do
 * not ship the CreateSyntheticPointerDevice2 declaration yet. Field order and
 * types match the Windows ABI exactly. */
typedef struct {
    POINTER_INPUT_TYPE pointerType;
    ULONG maxCount;
    POINTER_FEEDBACK_MODE feedbackMode;
    HMONITOR hMonitor;
    ULONG deviceWidth;
    ULONG deviceHeight;
    ULONG options;
} TpDeviceParams;

typedef void *(WINAPI *TpCreateFn)(const TpDeviceParams *);
typedef BOOL(WINAPI *TpInjectFn)(void *, const POINTER_TYPE_INFO *, UINT32);
typedef void(WINAPI *TpDestroyFn)(void *);

static void *tp_device = NULL;
static TpInjectFn tp_inject = NULL;
static TpDestroyFn tp_destroy = NULL;

/* Contacts currently down. Windows requires the injected pointerId to be a
 * slot index in [0, maxCount); the phone's pointer ids can be arbitrary and
 * keep growing (0,1,...,7,...), so map each client id to a stable slot and
 * report the slot as pointerId. -1 means the slot is free. */
static int tp_slot_client[TP_MAX_CONTACTS];
static LONG tp_slot_x[TP_MAX_CONTACTS];
static LONG tp_slot_y[TP_MAX_CONTACTS];
static int tp_nactive = 0;

/* Log injection failures once per outage instead of silently dropping input.
 * A common cause is an out-of-range pointerId (hence slot mapping above). */
static bool tp_fail_logged = false;
static bool tp_ok_logged = false;

/* Injected frames must carry a strictly increasing dwTime, and it must track
 * real elapsed time: a tiny increment (e.g. +1 per frame) is accepted but the
 * touchpad stack then discards the motion, so the cursor never moves. Use the
 * system tick (still forcing an increase when two calls land in one ms). */
static DWORD tp_time = 0;

static DWORD
tp_next_time(void)
{
    DWORD now = GetTickCount();
    if (now <= tp_time)
        now = tp_time + 1;
    tp_time = now;
    return now;
}

static void
tp_clear_slots(void)
{
    for (int s = 0; s < TP_MAX_CONTACTS; s++) {
        tp_slot_client[s] = -1;
        tp_slot_x[s] = 0;
        tp_slot_y[s] = 0;
    }
    tp_nactive = 0;
}

static void
tp_inject_log(const POINTER_TYPE_INFO *info, UINT32 count)
{
    if (tp_inject(tp_device, info, count)) {
        if (!tp_ok_logged) {
            dlog("touchpad: first injection ok (count=%lu)",
                 (unsigned long)count);
            tp_ok_logged = true;
        }
        if (tp_fail_logged) {
            dlog("touchpad: injection recovered");
            tp_fail_logged = false;
        }
        return;
    }
    if (!tp_fail_logged) {
        dlog("touchpad: InjectSyntheticPointerInput failed (%lu), count=%lu",
             (unsigned long)GetLastError(), (unsigned long)count);
        tp_fail_logged = true;
    }
}

static bool
tp_init(void)
{
    HMODULE user32 = GetModuleHandleA("user32.dll");
    if (user32 == NULL)
        user32 = LoadLibraryA("user32.dll");
    if (user32 == NULL)
        return false;

    /* Windows 11 exports this by name (unlike some ordinal-only User32 APIs).
     * If it is missing we are on Windows 10 or older: fall back to SendInput. */
    TpCreateFn create = (TpCreateFn)(void *)GetProcAddress(
        user32, "CreateSyntheticPointerDevice2");
    tp_inject = (TpInjectFn)(void *)GetProcAddress(
        user32, "InjectSyntheticPointerInput");
    tp_destroy = (TpDestroyFn)(void *)GetProcAddress(
        user32, "DestroySyntheticPointerDevice");
    if (create == NULL || tp_inject == NULL)
        return false;

    TpDeviceParams p;
    memset(&p, 0, sizeof p);
    p.pointerType = TP_PT_TOUCHPAD;
    p.maxCount = TP_MAX_CONTACTS;
    p.feedbackMode = POINTER_FEEDBACK_NONE;
    p.hMonitor = NULL;
    p.deviceWidth = TP_WIDTH_HIMETRIC;
    p.deviceHeight = TP_HEIGHT_HIMETRIC;
    p.options = TP_SDCO_PHYSICAL_SIZE;
    tp_device = create(&p);
    if (tp_device == NULL) {
        dlog("touchpad: CreateSyntheticPointerDevice2 failed (%lu)",
             (unsigned long)GetLastError());
        return false;
    }
    tp_clear_slots();
    dlog("touchpad: synthetic precision touchpad ready");
    return true;
}

static void
tp_release_all(void)
{
    if (tp_nactive == 0)
        return;
    if (tp_device != NULL && tp_inject != NULL) {
        POINTER_TYPE_INFO up[TP_MAX_CONTACTS];
        memset(up, 0, sizeof up);
        DWORD t = tp_next_time();
        int k = 0;
        for (int slot = 0; slot < TP_MAX_CONTACTS; slot++) {
            if (tp_slot_client[slot] < 0)
                continue;
            up[k].type = TP_PT_TOUCHPAD;
            up[k].touchInfo.pointerInfo.pointerId = (UINT32)slot;
            /* Touchpads signal "no longer in contact" by clearing INRANGE/
             * INCONTACT while keeping CONFIDENCE (see the SDK injection
             * sample); POINTER_FLAG_UP is the touch/pen convention. */
            up[k].touchInfo.pointerInfo.pointerFlags = POINTER_FLAG_CONFIDENCE;
            up[k].touchInfo.pointerInfo.ptHimetricLocation.x = tp_slot_x[slot];
            up[k].touchInfo.pointerInfo.ptHimetricLocation.y = tp_slot_y[slot];
            up[k].touchInfo.pointerInfo.dwTime = t;
            k++;
        }
        if (k > 0)
            tp_inject_log(up, (UINT32)k);
    }
    tp_clear_slots();
}

/* Apply one complete touch-state frame (`t <n> <id>:<x>,<y> ...`, x/y in
 * 0..1). State-based, so a frame lost on a lossy transport self-heals on the
 * next one. Contacts no longer present are lifted before the new frame is
 * pushed, matching how the uinput backend tracks slots. */
static void
tp_frame(const int *ids, const double *xs, const double *ys, int n)
{
    if (tp_device == NULL || tp_inject == NULL)
        return;

    if (n > TP_MAX_CONTACTS)
        n = TP_MAX_CONTACTS;

    /* Lift contacts that are no longer in the frame (reporting their slot). */
    int nups = 0;
    POINTER_TYPE_INFO up[TP_MAX_CONTACTS];
    memset(up, 0, sizeof up);
    DWORD tup = tp_next_time();
    for (int slot = 0; slot < TP_MAX_CONTACTS; slot++) {
        if (tp_slot_client[slot] < 0)
            continue;
        bool present = false;
        for (int i = 0; i < n; i++)
            if (ids[i] == tp_slot_client[slot]) {
                present = true;
                break;
            }
        if (present)
            continue;
        up[nups].type = TP_PT_TOUCHPAD;
        up[nups].touchInfo.pointerInfo.pointerId = (UINT32)slot;
        /* Clear INRANGE/INCONTACT but keep CONFIDENCE to lift (touchpad
         * convention from the SDK sample), not POINTER_FLAG_UP. */
        up[nups].touchInfo.pointerInfo.pointerFlags = POINTER_FLAG_CONFIDENCE;
        up[nups].touchInfo.pointerInfo.ptHimetricLocation.x = tp_slot_x[slot];
        up[nups].touchInfo.pointerInfo.ptHimetricLocation.y = tp_slot_y[slot];
        up[nups].touchInfo.pointerInfo.dwTime = tup;
        nups++;
        tp_slot_client[slot] = -1;
    }
    if (nups > 0)
        tp_inject_log(up, (UINT32)nups);

    /* Push all current contacts (existing + new) with stable slot ids. */
    if (n > 0) {
        POINTER_TYPE_INFO down[TP_MAX_CONTACTS];
        memset(down, 0, sizeof down);
        DWORD tdown = tp_next_time();
        int ndown = 0;
        for (int i = 0; i < n; i++) {
            int slot = -1;
            for (int s = 0; s < TP_MAX_CONTACTS; s++)
                if (tp_slot_client[s] == ids[i]) {
                    slot = s;
                    break;
                }
            if (slot < 0) {
                for (int s = 0; s < TP_MAX_CONTACTS; s++)
                    if (tp_slot_client[s] < 0) {
                        slot = s;
                        tp_slot_client[s] = ids[i];
                        break;
                    }
            }
            if (slot < 0)
                continue; /* no free slot: drop the extra contact */

            LONG hx = (LONG)(xs[i] * TP_WIDTH_HIMETRIC);
            LONG hy = (LONG)(ys[i] * TP_HEIGHT_HIMETRIC);
            if (hx < 0)
                hx = 0;
            if (hx > TP_WIDTH_HIMETRIC)
                hx = TP_WIDTH_HIMETRIC;
            if (hy < 0)
                hy = 0;
            if (hy > TP_HEIGHT_HIMETRIC)
                hy = TP_HEIGHT_HIMETRIC;
            tp_slot_x[slot] = hx;
            tp_slot_y[slot] = hy;

            down[ndown].type = TP_PT_TOUCHPAD;
            down[ndown].touchInfo.pointerInfo.pointerId = (UINT32)slot;
            down[ndown].touchInfo.pointerInfo.pointerFlags =
                POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT |
                POINTER_FLAG_CONFIDENCE;
            down[ndown].touchInfo.pointerInfo.ptHimetricLocation.x = hx;
            down[ndown].touchInfo.pointerInfo.ptHimetricLocation.y = hy;
            down[ndown].touchInfo.pointerInfo.dwTime = tdown;
            ndown++;
        }
        if (ndown > 0)
            tp_inject_log(down, (UINT32)ndown);
    }

    tp_nactive = 0;
    for (int slot = 0; slot < TP_MAX_CONTACTS; slot++)
        if (tp_slot_client[slot] >= 0)
            tp_nactive++;
}

static void
tp_shutdown(void)
{
    tp_release_all();
    if (tp_device != NULL && tp_destroy != NULL)
        tp_destroy(tp_device);
    tp_device = NULL;
}

/* ------------------------------------------------------------- input */

static void handle_line(char *line);

/* Read the current source (stdin or socket) into inbuf, dispatching complete
 * lines to handle_line(). Returns false when the source is closed. */
static bool
fill_source(void)
{
    char tmp[1024];

    /* Stop immediately even while the phone is streaming frames: a tray or
     * console command must not wait for the traffic to pause. */
    if (use_sock && (g_exit || g_restart))
        return false;

    poll_locks();
    int r;
    if (use_sock) {
        r = recv(out_sock, tmp, (int)sizeof tmp, 0);
        if (r == SOCKET_ERROR) {
            int err = WSAGetLastError();
            if (err == WSAETIMEDOUT) {
                /* Receive timeout (SO_RCVTIMEO): socket is idle. If a new
                 * client is already waiting, drop this (possibly half-dead)
                 * session so the server loop can accept the fresh one. */
                if (g_listen_sock != INVALID_SOCKET) {
                    fd_set pending;
                    FD_ZERO(&pending);
                    FD_SET(g_listen_sock, &pending);
                    struct timeval zero;
                    zero.tv_sec = 0;
                    zero.tv_usec = 0;
                    if (select(0, &pending, NULL, NULL, &zero) > 0)
                        return false;
                }
                idle_release_keys();
                return true;
            }
            return false;
        }
    } else {
        r = (int)_read(_fileno(stdin), tmp, (int)sizeof tmp);
    }
    if (r <= 0)
        return false;
    for (int i = 0; i < r; i++) {
        char c = tmp[i];
        if (c == '\n') {
            if (inlen > 0) {
                if (inbuf[inlen - 1] == '\r')
                    inlen--;
                inbuf[inlen] = '\0';
                handle_line(inbuf);
            }
            inlen = 0;
        } else if (inlen + 1 < sizeof inbuf) {
            inbuf[inlen++] = c;
        } else {
            inlen = 0; /* drop overlong line */
        }
    }
    return true;
}

/* ------------------------------------------------------------- input */

static void
send_mouse_move(int dx, int dy)
{
    INPUT in = {0};
    in.type = INPUT_MOUSE;
    in.mi.dx = dx;
    in.mi.dy = dy;
    in.mi.dwFlags = MOUSEEVENTF_MOVE;
    (void)SendInput(1, &in, sizeof in);
}

static void
do_motion(double dx, double dy)
{
    mouse_ax += dx;
    mouse_ay += dy;
    int ix = (int)trunc(mouse_ax);
    int iy = (int)trunc(mouse_ay);
    mouse_ax -= ix;
    mouse_ay -= iy;
    if (ix || iy)
        send_mouse_move(ix, iy);
}

/* protocol button number (1..5) -> {down flag, up flag, xbutton data} */
static void
do_button(int btn, bool press)
{
    if (btn < 1 || btn > 5) {
        reply("err bad-button");
        return;
    }
    INPUT in = {0};
    in.type = INPUT_MOUSE;
    switch (btn) {
    case 1:
        in.mi.dwFlags = press ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
        break;
    case 2:
        in.mi.dwFlags = press ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
        break;
    case 3:
        in.mi.dwFlags = press ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
        break;
    case 4:
        in.mi.dwFlags = press ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
        in.mi.mouseData = XBUTTON1;
        break;
    case 5:
        in.mi.dwFlags = press ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
        in.mi.mouseData = XBUTTON2;
        break;
    }
    (void)SendInput(1, &in, sizeof in);
    if (press)
        held_btns |= (1u << (btn - 1));
    else
        held_btns &= ~(1u << (btn - 1));
}

/* Full click in one command, surviving lossy transports that drop one half
 * of a press/release pair. */
static void
do_click(int btn)
{
    do_button(btn, true);
    Sleep(20);
    do_button(btn, false);
}

static void
send_wheel(int notches, bool horizontal)
{
    if (notches == 0)
        return;
    INPUT in = {0};
    in.type = INPUT_MOUSE;
    in.mi.dwFlags = horizontal ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL;
    in.mi.mouseData = (DWORD)(notches * WHEEL_DELTA);
    (void)SendInput(1, &in, sizeof in);
}

static void
do_scroll_smooth(double dx, double dy)
{
    /* dy > 0 (finger down) scrolls content down: negative wheel delta. */
    scroll_sy += dy;
    scroll_sx += dx;
    int ny = (int)trunc(scroll_sy / WHEEL_NOTCH_PX);
    int nx = (int)trunc(scroll_sx / WHEEL_NOTCH_PX);
    scroll_sy -= ny * WHEEL_NOTCH_PX;
    scroll_sx -= nx * WHEEL_NOTCH_PX;
    send_wheel(-ny, false);
    send_wheel(nx, true);
}

static void
do_scroll_discrete(int dx, int dy)
{
    send_wheel(-dy, false);
    send_wheel(dx, true);
}

static void
do_scroll_stop(void)
{
    scroll_sx = 0;
    scroll_sy = 0;
}

/* ----------------------------------------------------------- keyboard */

typedef struct {
    WORD vk;
    bool ext;
} KeyMap;

static const KeyMap KEY_NONE = {0, false};

static KeyMap
key_vk(int code)
{
    if (code >= 16 && code <= 25) {
        static const WORD top[] = {
            'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P',
        };
        return (KeyMap){top[code - 16], false};
    }
    if (code >= 30 && code <= 38) {
        static const WORD home[] = {
            'A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L',
        };
        return (KeyMap){home[code - 30], false};
    }
    if (code >= 44 && code <= 50) {
        static const WORD bot[] = {
            'Z', 'X', 'C', 'V', 'B', 'N', 'M',
        };
        return (KeyMap){bot[code - 44], false};
    }

    switch (code) {
    case 1:  return (KeyMap){VK_ESCAPE, false};
    case 2:  return (KeyMap){'1', false};
    case 3:  return (KeyMap){'2', false};
    case 4:  return (KeyMap){'3', false};
    case 5:  return (KeyMap){'4', false};
    case 6:  return (KeyMap){'5', false};
    case 7:  return (KeyMap){'6', false};
    case 8:  return (KeyMap){'7', false};
    case 9:  return (KeyMap){'8', false};
    case 10: return (KeyMap){'9', false};
    case 11: return (KeyMap){'0', false};
    case 12: return (KeyMap){VK_OEM_MINUS, false};
    case 13: return (KeyMap){VK_OEM_PLUS, false};
    case 14: return (KeyMap){VK_BACK, false};
    case 15: return (KeyMap){VK_TAB, false};
    case 26: return (KeyMap){VK_OEM_4, false};   /* [ */
    case 27: return (KeyMap){VK_OEM_6, false};   /* ] */
    case 28: return (KeyMap){VK_RETURN, false};
    case 29: return (KeyMap){VK_CONTROL, false};
    case 39: return (KeyMap){VK_OEM_1, false};   /* ; */
    case 40: return (KeyMap){VK_OEM_7, false};   /* ' */
    case 41: return (KeyMap){VK_OEM_3, false};   /* ` */
    case 42: return (KeyMap){VK_SHIFT, false};
    case 43: return (KeyMap){VK_OEM_5, false};   /* \ */
    case 51: return (KeyMap){VK_OEM_COMMA, false};
    case 52: return (KeyMap){VK_OEM_PERIOD, false};
    case 53: return (KeyMap){VK_OEM_2, false};   /* / */
    case 54: return (KeyMap){VK_RSHIFT, false};
    case 56: return (KeyMap){VK_MENU, false};
    case 57: return (KeyMap){VK_SPACE, false};
    case 58: return (KeyMap){VK_CAPITAL, false};
    case 59: return (KeyMap){VK_F1, false};
    case 60: return (KeyMap){VK_F2, false};
    case 61: return (KeyMap){VK_F3, false};
    case 62: return (KeyMap){VK_F4, false};
    case 63: return (KeyMap){VK_F5, false};
    case 64: return (KeyMap){VK_F6, false};
    case 65: return (KeyMap){VK_F7, false};
    case 66: return (KeyMap){VK_F8, false};
    case 67: return (KeyMap){VK_F9, false};
    case 68: return (KeyMap){VK_F10, false};
    case 87: return (KeyMap){VK_F11, false};
    case 88: return (KeyMap){VK_F12, false};
    case 69: return (KeyMap){VK_NUMLOCK, false};
    case 70: return (KeyMap){VK_SCROLL, false};
    case 97: return (KeyMap){VK_RCONTROL, true};
    case 99: return (KeyMap){VK_SNAPSHOT, false};
    case 100: return (KeyMap){VK_RMENU, true};
    case 102: return (KeyMap){VK_HOME, false};
    case 103: return (KeyMap){VK_UP, true};
    case 104: return (KeyMap){VK_PRIOR, true};
    case 105: return (KeyMap){VK_LEFT, true};
    case 106: return (KeyMap){VK_RIGHT, true};
    case 107: return (KeyMap){VK_END, false};
    case 108: return (KeyMap){VK_DOWN, true};
    case 109: return (KeyMap){VK_NEXT, true};
    case 110: return (KeyMap){VK_INSERT, true};
    case 111: return (KeyMap){VK_DELETE, true};
    case 119: return (KeyMap){VK_PAUSE, false};
    case 125: return (KeyMap){VK_LWIN, true};
    case 126: return (KeyMap){VK_RWIN, true};
    default:  return KEY_NONE;
    }
}

static void
do_key(int key, bool press)
{
    KeyMap m = key_vk(key);
    if (m.vk == 0) {
        reply("err bad-key");
        return;
    }
    INPUT in = {0};
    in.type = INPUT_KEYBOARD;
    in.ki.wVk = m.vk;
    in.ki.dwFlags = (m.ext ? KEYEVENTF_EXTENDEDKEY : 0) |
                    (press ? 0 : KEYEVENTF_KEYUP);
    (void)SendInput(1, &in, sizeof in);

    if (press) {
        bool found = false;
        for (int i = 0; i < nheld_keys; i++)
            if (held_keys[i] == key) {
                found = true;
                break;
            }
        if (!found && nheld_keys < 64)
            held_keys[nheld_keys++] = key;
    } else {
        for (int i = 0; i < nheld_keys; i++)
            if (held_keys[i] == key) {
                held_keys[i] = held_keys[nheld_keys - 1];
                nheld_keys--;
                break;
            }
    }
}

/* Comma-separated evdev key chord, injected atomically on the daemon side:
 * press every key (15ms apart) then release in reverse order. A single lost
 * line can never leave a modifier stuck because key-up is bundled with it. */
static void
do_chord(const char *arg)
{
    int codes[16];
    int n = 0;
    const char *p = arg;
    while (*p != '\0' && n < 16) {
        const char *s = p;
        while (*p >= '0' && *p <= '9')
            p++;
        if (p == s) {
            reply("err bad-args");
            return;
        }
        long v = 0;
        for (; s < p; s++)
            v = v * 10 + (*s - '0');
        if (v <= 0 || v > 255) {
            reply("err bad-args");
            return;
        }
        codes[n++] = (int)v;
        if (*p == ',')
            p++;
        else if (*p != '\0') {
            reply("err bad-args");
            return;
        }
    }
    if (n == 0) {
        reply("err bad-args");
        return;
    }
    for (int i = 0; i < n; i++) {
        do_key(codes[i], true);
        Sleep(12);
    }
    for (int i = n - 1; i >= 0; i--) {
        Sleep(12);
        do_key(codes[i], false);
    }
}

/* --------------------------------------------------------------- misc */

static void
release_all(void)
{
    for (int btn = 1; btn <= 5; btn++)
        if (held_btns & (1u << (btn - 1)))
            do_button(btn, false);
    held_btns = 0;

    for (int i = 0; i < nheld_keys; i++)
        do_key(held_keys[i], false);
    nheld_keys = 0;

    do_scroll_stop();
    tp_release_all();
}

/* Safety net for lossy transports (adb reverse, flaky WiFi): if the socket
 * has been idle while keyboard keys are recorded as held, a key-up packet was
 * most likely dropped -- release them so Windows never sees a stuck key that
 * would garble physical typing. Modifiers are exempt (see is_modifier): a user
 * may legitimately hold Shift/Alt for a long pause while reaching for a key.
 * Mouse buttons are exempt too (a deliberate long drag may stay idle). */
static void
idle_release_keys(void)
{
    if (nheld_keys == 0)
        return;
    if (GetTickCount() - last_cmd_ms < IDLE_RELEASE_MS)
        return;
    int released = 0;
    for (int i = nheld_keys - 1; i >= 0; i--) {
        if (is_modifier(held_keys[i]))
            continue;
        dlog("idle: releasing key %d", held_keys[i]);
        do_key(held_keys[i], false); /* removes it from held_keys too */
        released++;
    }
    if (released)
        dlog("idle: released %d non-modifier key(s)", released);
}

/* ------------------------------------------------------------- commands */

static void
handle_line(char *line)
{
    last_cmd_ms = GetTickCount();
    dlog("recv: %s", line);
    if (strcmp(line, "ping") == 0) {
        reply("pong");
        return;
    }
    if (strcmp(line, "quit") == 0)
        exit(0);
    if (strcmp(line, "q") == 0) {
        do_scroll_stop();
        return;
    }
    if (strncmp(line, "m ", 2) == 0) {
        double dx, dy;
        if (sscanf(line + 2, "%lf %lf", &dx, &dy) == 2)
            do_motion(dx, dy);
        else
            reply("err bad-args");
        return;
    }
    if (strncmp(line, "b ", 2) == 0) {
        int btn, st;
        if (sscanf(line + 2, "%d %d", &btn, &st) == 2)
            do_button(btn, st != 0);
        else
            reply("err bad-args");
        return;
    }
    if (strncmp(line, "c ", 2) == 0) {
        int btn;
        if (sscanf(line + 2, "%d", &btn) == 1)
            do_click(btn);
        else
            reply("err bad-args");
        return;
    }
    if (strncmp(line, "s ", 2) == 0) {
        double dx, dy;
        if (sscanf(line + 2, "%lf %lf", &dx, &dy) == 2)
            do_scroll_smooth(dx, dy);
        else
            reply("err bad-args");
        return;
    }
    if (strncmp(line, "d ", 2) == 0) {
        int dx, dy;
        if (sscanf(line + 2, "%d %d", &dx, &dy) == 2)
            do_scroll_discrete(dx, dy);
        else
            reply("err bad-args");
        return;
    }
    if (strncmp(line, "kb ", 3) == 0) {
        int st;
        if (sscanf(line + 3, "%d", &st) != 1) {
            reply("err bad-args");
            return;
        }
        /* Single injected session: nothing to create/destroy. */
        reply(st ? "kb on" : "kb off");
        return;
    }
    if (strncmp(line, "k ", 2) == 0) {
        int key, st;
        if (sscanf(line + 2, "%d %d", &key, &st) == 2)
            do_key(key, st != 0);
        else
            reply("err bad-args");
        return;
    }
    if (strncmp(line, "ch ", 3) == 0) {
        do_chord(line + 3);
        return;
    }
    /* `t <n> <id>:<x>,<y> ...` raw touch frame (x/y in 0..1). Only valid when
     * the synthetic precision touchpad device was created; the Flutter app
     * only streams frames after hearing backend=win32-touchpad. */
    if (strncmp(line, "t ", 2) == 0) {
        if (tp_device == NULL) {
            reply("err not-ready");
            return;
        }
        char *p = line + 2;
        long n = strtol(p, &p, 10);
        if (n < 0 || n > TP_MAX_CONTACTS) {
            reply("err bad-args");
            return;
        }
        int ids[TP_MAX_CONTACTS];
        double xs[TP_MAX_CONTACTS], ys[TP_MAX_CONTACTS];
        int got = 0;
        while (got < n) {
            while (*p == ' ' || *p == ';' || *p == '\t')
                p++;
            if (*p == '\0')
                break;
            long id = strtol(p, &p, 10);
            if (*p != ':') {
                reply("err bad-args");
                return;
            }
            p++;
            double x = strtod(p, &p);
            if (*p != ',') {
                reply("err bad-args");
                return;
            }
            p++;
            double y = strtod(p, &p);
            if (x < 0 || x > 1 || y < 0 || y > 1) {
                reply("err bad-args");
                return;
            }
            ids[got] = (int)id;
            xs[got] = x;
            ys[got] = y;
            got++;
        }
        tp_frame(ids, xs, ys, got);
        return;
    }
    reply("err unknown-command");
}

/* ------------------------------------------------------------- serving */

static void
serve(void)
{
    while (fill_source())
        ;
    dlog("conn: closed");
    release_all();
}

static void
wsd(const char *msg)
{
    dlog("wait: %s (%lu)", msg, (unsigned long)WSAGetLastError());
}

/* Started from Explorer, a shortcut, or spawned by the desktop app, this
 * console belongs to the daemon alone and is pure visual noise. Hide it so the
 * helper lives in the background. When the user launched us from an existing
 * terminal the console is shared with the shell, so leave it alone. */
static void
hide_console_if_owned(void)
{
    HWND console = GetConsoleWindow();
    if (console == NULL) return;
    DWORD pids[2];
    if (GetConsoleProcessList(pids, 2) <= 1)
        ShowWindow(console, SW_HIDE);
}

static SOCKET
open_listener(const char *host, int pnum)
{
    SOCKET s = socket(AF_INET, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) {
        wsd("socket");
        return INVALID_SOCKET;
    }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char *)&one, sizeof one);
    struct sockaddr_in sa = {0};
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = inet_addr(host);
    sa.sin_port = htons((unsigned short)pnum);
    if (bind(s, (struct sockaddr *)&sa, sizeof sa) == SOCKET_ERROR ||
        listen(s, 4) == SOCKET_ERROR) {
        wsd("bind/listen");
        closesocket(s);
        return INVALID_SOCKET;
    }
    fprintf(stderr, "listening on %s:%d (LAN mode: phone connects to this IP; "
                    "loopback-only adb reverse keeps working)\n",
            host, pnum);
    return s;
}

/* A real restart: close the listener, release everything, wait a moment, then
 * bind and init again. Retries briefly in case the old port is still draining. */
static SOCKET
reopen_listener(const char *host, int pnum)
{
    for (int i = 0; i < 20; i++) {
        SOCKET s = open_listener(host, pnum);
        if (s != INVALID_SOCKET)
            return s;
        Sleep(250);
    }
    return INVALID_SOCKET;
}

/* Keepalive lets a half-open USB/Wi-Fi session die on its own instead of
 * blocking the single-client accept loop forever. */
static void
tune_client_socket(SOCKET cs)
{
    int ka = 1;
    setsockopt(cs, SOL_SOCKET, SO_KEEPALIVE, (const char *)&ka, sizeof ka);
    struct tcp_keepalive kv;
    kv.onoff = 1;
    kv.keepalivetime = 5000;
    kv.keepaliveinterval = 1000;
    DWORD bytes = 0;
    (void)WSAIoctl(cs, SIO_KEEPALIVE_VALS, &kv, sizeof kv, NULL, 0, &bytes,
                   NULL, NULL);
}

/* Console hotkeys: q = exit, r = restart, b = background (hide console). */
static DWORD WINAPI
console_input_thread(LPVOID arg)
{
    (void)arg;
    for (;;) {
        int ch = _getch();
        if (ch == 'q' || ch == 'Q') {
            InterlockedExchange(&g_exit, 1);
            return 0;
        }
        if (ch == 'r' || ch == 'R') {
            InterlockedExchange(&g_restart, 1);
            continue;
        }
        if (ch == 'b' || ch == 'B') {
            HWND console = GetConsoleWindow();
            if (console != NULL)
                ShowWindow(console, SW_HIDE);
        }
    }
}

static void
start_console_input(void)
{
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    if (in == NULL || in == INVALID_HANDLE_VALUE)
        return;
    if (GetFileType(in) != FILE_TYPE_CHAR)
        return; /* redirected stdin: no console keys to read */
    HANDLE h = CreateThread(NULL, 0, console_input_thread, NULL, 0, NULL);
    if (h != NULL)
        CloseHandle(h);
    fprintf(stderr, "console: q=exit  r=restart  b=background\n");
}

static void
tray_add_icon(void)
{
    memset(&g_nid, 0, sizeof g_nid);
    g_nid.cbSize = sizeof g_nid;
    g_nid.hWnd = g_tray_hwnd;
    g_nid.uID = 1;
    g_nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    g_nid.uCallbackMessage = WM_TRAY_ICON;
    g_nid.hIcon = LoadIconW(NULL, MAKEINTRESOURCEW(32512)); /* IDI_APPLICATION */
    lstrcpynW(g_nid.szTip, g_tray_tip,
              (int)(sizeof g_nid.szTip / sizeof g_nid.szTip[0]));
    Shell_NotifyIconW(NIM_ADD, &g_nid);
}

/* Show/hide the log console. The console's own close button is disabled while
 * visible: closing it would terminate the process, but this daemon must stay
 * alive in the tray. Use "Hide console" or "Exit" from the tray menu. */
static void
tray_toggle_console(void)
{
    HWND console = GetConsoleWindow();
    if (console == NULL) return;
    if (IsWindowVisible(console)) {
        ShowWindow(console, SW_HIDE);
        return;
    }
    ShowWindow(console, SW_SHOW);
    SetForegroundWindow(console);
    HMENU menu = GetSystemMenu(console, FALSE);
    if (menu != NULL)
        DeleteMenu(menu, SC_CLOSE, MF_BYCOMMAND);
}

static void
tray_show_menu(void)
{
    HWND console = GetConsoleWindow();
    bool visible = console != NULL && IsWindowVisible(console);
    HMENU menu = CreatePopupMenu();
    if (menu == NULL) return;
    AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, g_tray_tip);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    AppendMenuW(menu, MF_STRING, IDM_TRAY_CONSOLE,
                visible ? L"Hide console" : L"Show console");
    AppendMenuW(menu, MF_STRING, IDM_TRAY_RESTART, L"Restart service");
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    AppendMenuW(menu, MF_STRING, IDM_TRAY_EXIT, L"Exit");
    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(g_tray_hwnd);
    TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, pt.x, pt.y, 0,
                   g_tray_hwnd, NULL);
    PostMessageW(g_tray_hwnd, WM_NULL, 0, 0);
    DestroyMenu(menu);
}

static LRESULT CALLBACK
tray_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (g_taskbar_created != 0 && msg == g_taskbar_created) {
        tray_add_icon(); /* Explorer restarted: put the icon back */
        return 0;
    }
    switch (msg) {
    case WM_TRAY_ICON:
        if (LOWORD(lp) == WM_RBUTTONUP || LOWORD(lp) == WM_CONTEXTMENU)
            tray_show_menu();
        else if (LOWORD(lp) == WM_LBUTTONDBLCLK)
            tray_toggle_console();
        return 0;
    case WM_COMMAND:
        switch (LOWORD(wp)) {
        case IDM_TRAY_CONSOLE:
            tray_toggle_console();
            return 0;
        case IDM_TRAY_RESTART:
            InterlockedExchange(&g_restart, 1);
            return 0;
        case IDM_TRAY_EXIT:
            InterlockedExchange(&g_exit, 1);
            return 0;
        }
        return 0;
    case WM_CLOSE:
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

static DWORD WINAPI
tray_thread(LPVOID arg)
{
    (void)arg;
    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof wc);
    wc.cbSize = sizeof wc;
    wc.lpfnWndProc = tray_wndproc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"ToBoardDaemonTray";
    RegisterClassExW(&wc);
    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"To Board",
                                0, 0, 0, 0, 0, NULL, NULL, wc.hInstance, NULL);
    if (hwnd == NULL) return 0;
    g_tray_hwnd = hwnd;
    g_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    tray_add_icon();
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    Shell_NotifyIconW(NIM_DELETE, &g_nid);
    return 0;
}

static void
tray_start(const char *host, int port)
{
    char tip[128];
    snprintf(tip, sizeof tip,
             "To Board daemon - %s:%d (right-click for menu)", host, port);
    MultiByteToWideChar(CP_UTF8, 0, tip, -1, g_tray_tip,
                        (int)(sizeof g_tray_tip / sizeof g_tray_tip[0]));
    HANDLE h = CreateThread(NULL, 0, tray_thread, NULL, 0, NULL);
    if (h != NULL) CloseHandle(h);
}

static void
tray_stop(void)
{
    if (g_tray_hwnd != NULL)
        PostMessageW(g_tray_hwnd, WM_CLOSE, 0, 0);
}

int
main(int argc, char **argv)
{
    InitializeCriticalSection(&g_out_cs);
    hide_console_if_owned();
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);

    SOCKET listen_sock = INVALID_SOCKET;
    int pnum = 0;
    const char *port = NULL;
    const char *host = "127.0.0.1"; /* default: loopback only (safe) */
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--listen") == 0 && i + 1 < argc)
            port = argv[++i];
        else if (strcmp(argv[i], "--host") == 0 && i + 1 < argc)
            host = argv[++i]; /* "0.0.0.0" = reachable from LAN/hotspot */
    }

    if (port != NULL) {
        pnum = atoi(port);
        if (pnum <= 0 || pnum > 65535) {
            fprintf(stderr, "error: invalid port %s\n", port);
            return 2;
        }
        WSADATA wsa;
        if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
            fprintf(stderr, "error: WSAStartup failed\n");
            return 2;
        }
        listen_sock = open_listener(host, pnum);
        if (listen_sock == INVALID_SOCKET)
            return 2;
        g_listen_sock = listen_sock;

        /* Make USB work out of the box: keep adb reverse applied even when the
         * phone is plugged in after the service started. */
        adb_reverse_start(pnum);
    }

    /* Prefer the native Windows 11 precision touchpad; otherwise the app uses
     * the SendInput synthetic backend. Created once and reused across
     * reconnects so the device stays stable. */
    const char *backend = tp_init() ? "win32-touchpad" : "win32";
    if (strcmp(backend, "win32") == 0)
        fprintf(stderr, "note: synthetic precision touchpad unavailable; "
                        "using SendInput backend (backend=win32)\n");

    /* Mirror physical keyboard activity to whichever app is connected. */
    keysync_start();

    if (listen_sock == INVALID_SOCKET) {
        /* Local helper: raw stdin/stdout. SendInput is always available, so
         * announce ready straight away. */
        last_caps_lock = last_num_lock = -1;
        reply("state ready backend=%s", backend);
        poll_locks();
        keysync_session_begin();
        serve();
        keysync_session_end();
        reply("state lost stdin-closed");
    } else {
        tray_start(host, pnum);
        start_console_input();
        for (;;) {
            if (g_exit)
                break;

            /* Full restart: close the service, wait, then start it again. */
            if (g_restart) {
                InterlockedExchange(&g_restart, 0);
                fprintf(stderr, "service: stopping...\n");
                release_all();
                closesocket(listen_sock);
                listen_sock = INVALID_SOCKET;
                g_listen_sock = INVALID_SOCKET;
                tp_shutdown();
                Sleep(300);
                listen_sock = reopen_listener(host, pnum);
                g_listen_sock = listen_sock;
                if (listen_sock == INVALID_SOCKET) {
                    wsd("restart/bind");
                    break;
                }
                backend = tp_init() ? "win32-touchpad" : "win32";
                fprintf(stderr, "service: started (backend=%s)\n", backend);
                continue;
            }

            /* Wait for a client with a short timeout so the tray/console flags
             * are noticed promptly even while nobody is connected. */
            fd_set set;
            FD_ZERO(&set);
            FD_SET(listen_sock, &set);
            struct timeval tv;
            tv.tv_sec = 0;
            tv.tv_usec = 250000;
            int sel = select(0, &set, NULL, NULL, &tv);
            if (sel == SOCKET_ERROR) {
                wsd("select");
                break;
            }
            if (sel == 0)
                continue;

            struct sockaddr_in c = {0};
            int clen = (int)sizeof c;
            SOCKET cs = accept(listen_sock, (struct sockaddr *)&c, &clen);
            if (cs == INVALID_SOCKET) {
                if (g_exit || g_restart)
                    continue;
                wsd("accept");
                break;
            }
            use_sock = true;
            out_sock = cs;
            inlen = 0; /* never inherit a partial line from a previous client */
            tune_client_socket(cs);
            /* Poll the socket every 100ms so a dropped key-up heals quickly:
             * on timeout fill_source() runs idle_release_keys(). */
            int rcvtimeo = 100;
            setsockopt(cs, SOL_SOCKET, SO_RCVTIMEO, (const char *)&rcvtimeo,
                       sizeof rcvtimeo);
            last_caps_lock = last_num_lock = -1;
            reply("state ready backend=%s", backend);
            poll_locks();
            keysync_session_begin();
            serve();
            keysync_session_end();
            closesocket(cs);
            use_sock = false;
            out_sock = INVALID_SOCKET;
            if (g_exit)
                break;
            /* A restart flag set during the session is handled at loop top. */
        }
        g_listen_sock = INVALID_SOCKET;
        closesocket(listen_sock);
    }
    tray_stop();
    tp_shutdown();
    return 0;
}