// test_edit_probe.cpp — Edit/RichEdit 快通道跨进程探针（2026-12-22）
// 直接包含生产头 llm_ctx_editread.h，对当前前台焦点控件读 N 次并打印
// 耗时/进程/控件句柄/光标前文，另打印原始 EM_GETSEL 以核对系统封送。
// 由 test_edit_host.exe 在保持前台期间派生（CREATE_NO_WINDOW），也可单独
// 对任意前台 Edit/RichEdit 应用运行：test_edit_probe.exe [次数] [selstart selend]
//   给 selstart/selend（十进制，-1 -1 = 末尾）时每次读取前先发 EM_SETSEL 摆
//   光标（仅指针无关消息，跨进程安全；只用于自己起的测试应用）
// 编译: build_test_edit_probe.bat
#include "llm_ctx_editread.h"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>

static double now_ms() {
    return std::chrono::duration<double, std::milli>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

int main(int argc, char **argv) {
    int n = (argc > 1) ? atoi(argv[1]) : 4;
    bool do_sel = (argc > 3);
    WPARAM sel_a = do_sel ? (WPARAM)(INT_PTR)atoll(argv[2]) : 0;
    LPARAM sel_b = do_sel ? (LPARAM)(INT_PTR)atoll(argv[3]) : 0;
    DWORD_PTR res = 0;
    HWND ctrl = ctxedit::focused_control();
    wchar_t cls[64] = {0};
    if (ctrl) GetClassNameW(ctrl, cls, 64);
    printf("PROBE ctrl=%p class=%ws edit_class=%d\n", (void *)ctrl, cls,
           ctrl ? (int)ctxedit::is_edit_class(cls) : 0);
    if (ctrl) {
        // 诊断：样式/可见/启用/文本长度/所属进程与前台进程（定位 read 早退原因）
        DWORD fgpid = 0, cpid = 0;
        HWND fg = GetForegroundWindow();
        if (fg) GetWindowThreadProcessId(fg, &fgpid);
        GetWindowThreadProcessId(ctrl, &cpid);
        DWORD_PTR lres = 0;
        BOOL lok = SendMessageTimeoutW(ctrl, WM_GETTEXTLENGTH, 0, 0,
                                       SMTO_BLOCK | SMTO_ABORTIFHUNG, 60, &lres);
        printf("PROBE diag style=0x%08llX exstyle=0x%08llX visible=%d enabled=%d "
               "pwd=%d fgpid=%lu cpid=%lu textlen_ok=%d textlen=%lu\n",
               (unsigned long long)GetWindowLongPtrW(ctrl, GWL_STYLE),
               (unsigned long long)GetWindowLongPtrW(ctrl, GWL_EXSTYLE),
               (int)IsWindowVisible(ctrl), (int)IsWindowEnabled(ctrl),
               (int)((GetWindowLongPtrW(ctrl, GWL_STYLE) & ES_PASSWORD) != 0),
               (unsigned long)fgpid, (unsigned long)cpid, (int)lok,
               (unsigned long)lres);
    }
    // 原始 EM_GETSEL：两个出参预填哨兵，回填非哨兵 = 系统封送生效
    if (ctrl && ctxedit::is_edit_class(cls)) {
        DWORD a = 0xAAAAAAAA, b = 0xBBBBBBBB;
        DWORD_PTR res = 0;
        BOOL ok = SendMessageTimeoutW(ctrl, EM_GETSEL, (WPARAM)&a, (LPARAM)&b,
                                      SMTO_BLOCK | SMTO_ABORTIFHUNG, 60, &res);
        printf("PROBE raw EM_GETSEL ok=%d err=%lu start=0x%08lX end=0x%08lX\n",
               (int)ok, (unsigned long)GetLastError(), (unsigned long)a,
               (unsigned long)b);
    }
    for (int i = 0; i < n; i++) {
        if (do_sel) {
            HWND c = ctxedit::focused_control();
            if (c) SendMessageTimeoutW(c, EM_SETSEL, sel_a, sel_b,
                                      SMTO_BLOCK | SMTO_ABORTIFHUNG, 60, &res);
        }
        ctxedit::Result r;
        double t0 = now_ms();
        bool ok = ctxedit::read(r);
        double ms = now_ms() - t0;
        std::string esc;
        for (unsigned char c : r.text) {
            if (c == '\r') esc += "\\r";
            else if (c == '\n') esc += "\\n";
            else esc.push_back((char)c);
        }
        printf("PROBE ok=%d ms=%.3f pid=%lu ctrl=%p bytes=%zu text=[%s]\n",
               (int)ok, ms, (unsigned long)r.pid, (void *)r.ctrl,
               r.text.size(), esc.c_str());
        fflush(stdout);
        Sleep(do_sel ? 1200 : 150);   // 摆光标模式：留出真实应用启动时间
    }
    return 0;
}
