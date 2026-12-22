//
// llm_ctx_editread.h - Edit/RichEdit 光标上文快通道（插件版 ctxlink 第三通道）
//
// 2026-12-22。UIA TextPattern 读链每次 6 个跨进程往返、且要先解析焦点元素；
// 经典 Edit / RichEdit 控件本身就是窗口，系统会自动封送三条消息，一次读完：
//   WM_GETTEXTLENGTH（指针无关）→ EM_GETSEL（两个 DWORD 出参，系统封送）
//   → WM_GETTEXT（缓冲长度由 wParam 给出，系统封送）
// 只读前台线程的焦点控件（GetGUIThreadInfo.hwndFocus），类名不是 Edit /
// RichEdit* 直接放弃（Chromium/WPF/UWP 等交回 UIA）。纯 Win32，无 COM、
// 无lua、无 llama 依赖——可被探针程序直接包含做真窗口验证。
//
// 安全约定：
//   - 全部 SendMessageTimeoutW + SMTO_BLOCK|SMTO_ABORTIFHUNG：宿主卡死/提权
//     （UIPI 拒绝）只超时返回 false，绝不无限等；
//   - 密码框（ES_PASSWORD）永不读；隐藏/禁用控件不读；
//   - 文本长度超 max_len 的大文档不整读（复制量过大、占用宿主 UI 线程），
//     交 UIA 部分读取；
//   - 绝不发任何改写消息（不 EM_SETSEL、不滚动）。
//
#ifndef LLM_CTX_EDITREAD_H_
#define LLM_CTX_EDITREAD_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <string>

namespace ctxedit {

// 取光标前多少个 UTF-16 单元（与 COM/UIA 读链的 64 字窗口同口径）
constexpr size_t kBackUnits = 64;
// 整读上限（UTF-16 单元）：约 400KB 复制量以内才走本通道
constexpr size_t kDefaultMaxLen = 200000;

// 焦点控件类名：系统 Edit（子类化后类名不变）与各代 RichEdit
// （RichEdit / RichEdit20A|W / RICHEDIT50W / RICHEDIT60W / RichEditD2DPT|WP）
inline bool is_edit_class(const wchar_t * cls) {
    return _wcsicmp(cls, L"Edit") == 0 || _wcsnicmp(cls, L"RichEdit", 8) == 0;
}

// 前台线程当前焦点控件句柄（取不到返回 nullptr）
inline HWND focused_control() {
    HWND fg = GetForegroundWindow();
    if (!fg) return nullptr;
    DWORD tid = GetWindowThreadProcessId(fg, nullptr);
    if (!tid) return nullptr;
    GUITHREADINFO gi;
    ZeroMemory(&gi, sizeof(gi));
    gi.cbSize = sizeof(gi);
    if (!GetGUIThreadInfo(tid, &gi)) return nullptr;
    return gi.hwndFocus;
}

struct Result {
    std::string text;     // UTF-8，光标（选区起点）前 ≤64 字
    DWORD pid = 0;        // 控件所属进程（= 前台进程）
    HWND ctrl = nullptr;  // 焦点控件句柄（消费端做字段级指纹）
};

// 读前台焦点 Edit/RichEdit 的光标前文。成功返回 true 并填 out；任何不满足
// 条件（非 Edit 类、密码框、超长、超时、被拒）返回 false、out 清空。
inline bool read(Result & out, unsigned timeout_ms = 60,
                 size_t max_len = kDefaultMaxLen) {
    out.text.clear();
    out.pid = 0;
    out.ctrl = nullptr;
    HWND fg = GetForegroundWindow();
    if (!fg) return false;
    DWORD pid = 0;
    DWORD tid = GetWindowThreadProcessId(fg, &pid);
    if (!tid || !pid) return false;
    GUITHREADINFO gi;
    ZeroMemory(&gi, sizeof(gi));
    gi.cbSize = sizeof(gi);
    if (!GetGUIThreadInfo(tid, &gi) || !gi.hwndFocus) return false;
    HWND h = gi.hwndFocus;
    DWORD cpid = 0;
    // 只校验进程一致：焦点控件可属于前台进程的另一线程（输入队列挂接——
    // Win11 记事本 WinUI3+RichEdit 岛实测焦点控件线程 ≠ 顶层窗口线程）
    if (!GetWindowThreadProcessId(h, &cpid) || cpid != pid) return false;
    wchar_t cls[64];
    if (GetClassNameW(h, cls, 64) <= 0 || !is_edit_class(cls)) return false;
    // 密码框永不读（隐私）；隐藏/禁用控件无意义
    LONG_PTR st = GetWindowLongPtrW(h, GWL_STYLE);
    if ((st & ES_PASSWORD) || (st & WS_DISABLED) || !IsWindowVisible(h))
        return false;

    const UINT flags = SMTO_BLOCK | SMTO_ABORTIFHUNG;
    DWORD_PTR res = 0;
    if (!SendMessageTimeoutW(h, WM_GETTEXTLENGTH, 0, 0, flags, timeout_ms, &res))
        return false;
    size_t len = (size_t)res;
    if (len == 0 || len > max_len) return false;  // 空=前文真空；大文档交 UIA
    DWORD start = 0, end = 0;
    if (!SendMessageTimeoutW(h, EM_GETSEL, (WPARAM)&start, (LPARAM)&end, flags,
                             timeout_ms, &res))
        return false;
    std::wstring buf(len + 1, L'\0');
    if (!SendMessageTimeoutW(h, WM_GETTEXT, (WPARAM)(len + 1),
                             (LPARAM)&buf[0], flags, timeout_ms, &res))
        return false;
    // 读长度与读文本之间文本可能变化：以实际读回为准钳光标
    size_t got = (size_t)res;
    if (got > len) got = len;
    size_t pos = start;
    if (pos > got) pos = got;
    size_t lo = pos > kBackUnits ? pos - kBackUnits : 0;
    // 窗口起点落在代理对后半 → 前移一个单元，不输出半个码点
    if (lo > 0 && lo < got) {
        unsigned short c = (unsigned short)buf[lo];
        if (c >= 0xDC00 && c <= 0xDFFF) lo++;
    }
    if (pos <= lo) return false;  // 光标在文档头：前文真空
    int n = WideCharToMultiByte(CP_UTF8, 0, buf.data() + lo, (int)(pos - lo),
                                nullptr, 0, nullptr, nullptr);
    if (n <= 0) return false;
    out.text.resize((size_t)n);
    WideCharToMultiByte(CP_UTF8, 0, buf.data() + lo, (int)(pos - lo),
                        &out.text[0], n, nullptr, nullptr);
    if (!out.text.empty() && out.text.back() == '\0') out.text.pop_back();
    out.pid = pid;
    out.ctrl = h;
    return !out.text.empty();
}

}  // namespace ctxedit

#endif  // LLM_CTX_EDITREAD_H_
