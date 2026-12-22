/* test_edit_host.c — Edit/RichEdit 快通道验证用真窗口宿主（2026-12-22）
 * 一个顶层窗口内上下两个控件：系统 Edit（多行）与 RichEdit 50W
 * （msftedit.dll）。启动即填入固定文本、按参数把控件设为前台焦点并摆好
 * 光标，然后在自身保持前台期间派生子进程（无窗口）跨进程读取——子进程
 * 输出重定向到 test_edit_probe.out，结束后由宿主回放到自己的 stdout。
 *
 * 用法: test_edit_host.exe [edit|rich] [caret] [password]
 *   edit|rich  前台焦点控件（默认 edit）
 *   caret      光标字符偏移（UTF-16 单元；-1=末尾；默认 24）
 *   password   非零 = 给焦点控件加 ES_PASSWORD（验证密码框不读）
 *   cmdline    第 4 参数起 = 自定义派生命令（默认 test_edit_probe.exe 4；驱动 DLL
 *              冒烟用 "lua_host.exe smoke_edit_ctx.lua"）
 * 编译: build_test_edit_host.bat / build_test_edit_probe.bat（均纯 ASCII）
 */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

#define IDC_EDIT 1001
#define IDC_RICH 1002

static HWND g_edit, g_rich;
static PROCESS_INFORMATION g_pi;
static const char *g_cmdline = "test_edit_probe.exe 4";
static BOOL g_spawned = FALSE;

/* UTF-8 "第一行：今天天气真不错，我们一起去公园散步吧。\r\n第二行：光标前文本用于输入法上文测试。ABCD 12345"
 * 用 \x 转义写死，避免源码编码依赖（bat 不带 /utf-8 也能编） */
static const wchar_t *kText =
    L"\x7B2C\x4E00\x884C\xFF1A\x4ECA\x5929\x5929\x6C14\x771F\x4E0D\x9519\xFF0C"
    L"\x6211\x4EEC\x4E00\x8D77\x53BB\x516C\x56ED\x6563\x6B65\x5427\x3002\r\n"
    L"\x7B2C\x4E8C\x884C\xFF1A\x5149\x6807\x524D\x6587\x672C\x7528\x4E8E\x8F93"
    L"\x5165\x6CD5\x4E0A\x6587\x6D4B\x8BD5\x3002" L"ABCD 12345";

static void spawn_probe(const char * cmdline) {
    /* CreateProcessW 会改写命令行缓冲：必须是可写数组，不能是字面量 */
    wchar_t cmd[1024];
    MultiByteToWideChar(CP_ACP, 0, cmdline, -1, cmd, 1024);
    STARTUPINFOW si;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    ZeroMemory(&g_pi, sizeof(g_pi));
    /* CREATE_NO_WINDOW：探针不建控制台窗口，不抢前台。无控制台子进程拿不到
     * 父进程的管道 stdout → 输出重定向到文件（可继承句柄），结束后由宿主回放 */
    SECURITY_ATTRIBUTES sa;
    ZeroMemory(&sa, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    HANDLE out = CreateFileW(L"test_edit_probe.out", GENERIC_WRITE, FILE_SHARE_READ,
                             &sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (out != INVALID_HANDLE_VALUE) {
        si.dwFlags |= STARTF_USESTDHANDLES;
        si.hStdOutput = out;
        si.hStdError = out;
        si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    }
    if (CreateProcessW(NULL, cmd, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL,
                       &si, &g_pi)) {
        g_spawned = TRUE;
        printf("HOST spawned: %s\n", cmdline);
    } else {
        printf("HOST spawn failed %lu: %s\n", GetLastError(), cmdline);
    }
    if (out != INVALID_HANDLE_VALUE) CloseHandle(out);
}

static void replay_probe_output(void) {
    FILE *f = fopen("test_edit_probe.out", "rb");
    if (!f) return;
    char buf[4096];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) fwrite(buf, 1, n, stdout);
    fclose(f);
}

static LRESULT CALLBACK wnd_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_TIMER:
        if (!g_spawned) {
            /* 焦点稳定 400ms 后再派生探针 */
            KillTimer(h, 1);
            spawn_probe(g_cmdline);
            SetTimer(h, 2, 100, NULL);
            SetTimer(h, 3, 15000, NULL);  /* 硬超时 */
            return 0;
        }
        if (wp == 2) {
            if (WaitForSingleObject(g_pi.hProcess, 0) == WAIT_OBJECT_0) {
                DWORD ec = 0;
                GetExitCodeProcess(g_pi.hProcess, &ec);
                replay_probe_output();
                printf("HOST probe exited code=%lu\n", (unsigned long)ec);
                fflush(stdout);
                DestroyWindow(h);
            }
            return 0;
        }
        if (wp == 3) {
            printf("HOST hard timeout, killing probe\n");
            TerminateProcess(g_pi.hProcess, 1);
            DestroyWindow(h);
            return 0;
        }
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

int main(int argc, char **argv) {
    int use_rich = (argc > 1 && strcmp(argv[1], "rich") == 0);
    int caret = (argc > 2) ? atoi(argv[2]) : 24;
    int password = (argc > 3) ? atoi(argv[3]) : 0;
    if (argc > 4) g_cmdline = argv[4];   /* 自定义派生命令（如 lua_host 跑 DLL 冒烟） */

    HMODULE msft = LoadLibraryW(L"msftedit.dll");
    WNDCLASSW wc;
    ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = LoadCursorW(NULL, (LPCWSTR)IDC_ARROW);
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.lpszClassName = L"test_edit_host";
    if (!RegisterClassW(&wc)) { printf("HOST register failed %lu\n", GetLastError()); return 1; }

    HWND top = CreateWindowW(L"test_edit_host", L"test_edit_host", WS_OVERLAPPEDWINDOW,
                             CW_USEDEFAULT, CW_USEDEFAULT, 720, 420, NULL, NULL,
                             wc.hInstance, NULL);
    if (!top) { printf("HOST create failed %lu\n", GetLastError()); return 1; }

    DWORD pwd = password ? ES_PASSWORD : 0;
    g_edit = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
                             WS_CHILD | WS_VISIBLE | ES_MULTILINE | ES_AUTOVSCROLL |
                             WS_VSCROLL | WS_TABSTOP | pwd,
                             10, 10, 680, 170, top, (HMENU)(INT_PTR)IDC_EDIT,
                             wc.hInstance, NULL);
    if (!g_edit) { printf("HOST edit create failed %lu\n", GetLastError()); return 1; }
    g_rich = NULL;
    if (msft) {
        g_rich = CreateWindowExW(WS_EX_CLIENTEDGE, L"RICHEDIT50W", L"",
                                 WS_CHILD | WS_VISIBLE | ES_MULTILINE | ES_AUTOVSCROLL |
                                 WS_VSCROLL | WS_TABSTOP | pwd,
                                 10, 200, 680, 170, top, (HMENU)(INT_PTR)IDC_RICH,
                                 wc.hInstance, NULL);
        if (!g_rich) printf("HOST rich create failed %lu\n", GetLastError());
    } else {
        printf("HOST msftedit.dll load failed %lu\n", GetLastError());
    }

    HWND focus = (use_rich && g_rich) ? g_rich : g_edit;
    HWND both[2] = { g_edit, g_rich };
    for (int i = 0; i < 2; i++) {
        if (!both[i]) continue;
        SetWindowTextW(both[i], kText);
        printf("HOST %s hwnd=%p len=%d\n", i ? "rich" : "edit", (void *)both[i],
               GetWindowTextLengthW(both[i]));
    }
    if (caret < 0) caret = GetWindowTextLengthW(focus);
    ShowWindow(top, SW_SHOW);
    UpdateWindow(top);
    SetForegroundWindow(top);
    SetFocus(focus);
    SendMessageW(focus, EM_SETSEL, (WPARAM)caret, (LPARAM)caret);
    SendMessageW(focus, EM_SCROLLCARET, 0, 0);

    DWORD s0 = 0, s1 = 0;
    SendMessageW(focus, EM_GETSEL, (WPARAM)&s0, (LPARAM)&s1);
    printf("HOST focus=%s hwnd=%p caret=%lu..%lu pid=%lu fg_is_me=%d\n",
           (focus == g_rich) ? "rich" : "edit", (void *)focus, s0, s1,
           (unsigned long)GetCurrentProcessId(),
           (int)(GetForegroundWindow() == top));
    fflush(stdout);

    SetTimer(top, 1, 400, NULL);
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 0;
}
