/*
 * rime_llm.cpp — RIME LLM 候选重排 C++ 插件 (CPU)
 * 编译: cmake -G "Visual Studio 17 2022" -A x64 -S . -B build
 *        cmake --build build --config Release
 * Lua:  require("rime_llm") → llm.score(ctx, cands)
 */

#define NOMINMAX
#include <windows.h>
#include <objbase.h>
#include <oleauto.h>
#include <oleacc.h>  // OBJID_NATIVEOM / ObjectFromLresult
// UIA 客户端接口（IUIAutomationTextPattern 等）在 Client.h，TextUnit 枚举在 Core.h
#include <UIAutomationClient.h>
#include <UIAutomationCore.h>
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "oleacc.lib")     // ObjectFromLresult：Office 文档窗口绑定附着（NATIVEOM）
#pragma comment(lib, "UIAutomationCore.lib")

extern "C" {
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
}

#include "llama.h"

#include <string>
#include <vector>
#include <thread>
#include <mutex>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <cmath>
#include <array>
#include <cstring>
#include <cstdarg>
#include <cstdlib>
#include <algorithm>
#include <regex>
#include <unordered_map>
#include <fstream>
#include <cwctype>

#include <gdiplus.h>
#pragma comment(lib, "gdiplus.lib")

// N-gram 组句器（2026-11-23 整句模式第②段；算法 = 研究库
// eval/tools/sentence_gen_gram.py 的生产移植）
#include "ngram.h"

// 统一整句模式：LLM beam（2026-12-03 用户定案，与源码版 llm_beam.{h,cc}
// 同构；插件版无 RimeLattice，自建全拼 + 简拼音节格）
#include "llm_beam.h"
#include "llm_ctx_common.h"
// 光标上文：Edit/RichEdit 快通道（纯 Win32 读焦点控件）+ 快照证据链一致性门
// （2026-12-22，两个纯逻辑头可被探针/单测直接包含）
#include "llm_ctx_editread.h"
#include "llm_ctx_evidence.h"

// 方案词典自动读音推导（2026-12-04 同步，与源码版同文件；推导入口由
// lua 传路径——插件 DLL 不链接 rime api）
#include "llm_dict_lex.h"

// ============================================================
// 配置默认值
// ============================================================
// 默认模型路径 = RIME 用户目录根\Qwen...gguf（2026-08-31 用户澄清定案：
// "用户文件夹"= 小狼毫右键的用户文件夹 %APPDATA%\Rime——方案配置所在
// 处，模型直接放根目录、不套子文件夹；8-27 曾误用 %USERPROFILE%\
// gguf_models\。自定义位置用 schema model_path 显式指向。便携模式小狼毫
// 的用户目录不在 %APPDATA%\Rime，此类部署需显式配置 model_path）
// 默认模型 = Chime BI-12L Q4_K_M（2026-12-02 用户定案切换；质量与 0.3B/12L-Q8 打平、
// 生产 CPU 延迟 55.8 vs 144.6ms（kv_unified / 6CE2+6CE3 / 14 线程）、
// 体积 144.5 vs 387MB）。权重由 Chime 官方 MLX 4-bit 反量化后本机重建
// Q4_K_M（Apache-2.0；release asset 只传一次，后续版本引用同一资产）。
// 历史：2026-11-30 默认 MNN-Pocket-0.3B-Base Q8_0；2026-11-19 前
// Qwen3-0.6B-Base-Q4_K_M，更早 Qwen2.5-0.5B / Qwen3.5-0.8B。
static std::string default_model_path() {
  const char *ad = getenv("APPDATA");
  if (ad && *ad)
    return std::string(ad) + "\\Rime\\chime12l-q4km.gguf";
  return "chime12l-q4km.gguf";
}
static std::string  g_model_path      = default_model_path();
// 2026-12-02: 12L 词表贪心分词（见「分词」节）
static bool g_tok_greedy = false;
static std::unordered_map<std::string, llama_token> g_pieces;
static std::vector<llama_token> tokenize(const char * text);  // fwd（warmup 用）
static int          g_max_ctx_tokens  = llm_ctx::kDefaultMaxTokens;
static int          g_n_threads       = 4;  // 默认=GGML 默认; 可用 bench_threads 实测后配置
static int          g_n_ctx           = 2048; // CE 分区行为参数（2026-12-04 单
                                              //   context 后不再是 context 参数，
                                              //   context 恒 4096/256，见 load）：
                                              //   2026-12-03：CE1-4 前缀树 ≤ 3×候选行，
                                              //   与源码版同值（历史 512）
static int          g_n_seq_max       = 64;  // CE 分区 seq 用量上限（单 context 后
                                             //   CE 分区 = [0..63]，beam 分区
                                             //   [64..255]；CE 侧行数预算不变）

// CE 位置权重（2026-09-16 采纳，首项归一规范形；与 (1.15,1.30,0.70) 排序等价、
// ce2 判别力最强（同时携带上下文契合 + 词内连贯），ce3 已深入词内部、上下文
// 影响衰减属噪声源降权；4+ token 词只算前三项——外推证伪删除（λ 0→1 端到端
// 命中率单调递减，λ=0 最优；旧 λ=0.6 标定用"与全量 CE 一致率"口径，与端
// 指标分道扬镳）。胜出变体 conf 91.82→92.13（+0.31pp，平台非尖峰）。
// v3 2026-11-06 六维联合标定 (w2×w3×β×τ×γ×λ 68,640 点, 用户域标定 →
// wiki 平台内就近): (1.0, 1.05, 0.45); 旧值 (1.0, 1.13, 0.61) 出自
// 2026-09-16 20% 前缀标定。
// 2026-11-14 默认模型改 Qwen2.5-0.5B 后重标定（用户域 34k + wiki 池化
// 180k 网格 w2×w3×β, 偶半选→奇半验四半区一致）: (1.0, 1.10, 0.60)
// + β 12→14（calibrate_model_05b, τ=400 词频侧与模型无关不动）。
// 2026-12-03：CE1-4 + 尾长项（与源码版同口径；12L Q4 pdsp wiki 60k 双半
// OOF：wrong 3.467%→3.433%，增益噪声级）。**2026-12-07 用户令字词回归
// CE1-3（去 CE4）**：与整句同式，CE decode 3 步 → 2 步省 1/3；与源码版
// kCeW/kCeTailW 逐值一致（kCeW[3]=0.45 仅存协议兼容说明）。
static constexpr double kCeW1 = 1.0, kCeW2 = 1.10, kCeW3 = 0.60,
                        kCeTailW = 0.20;

// ============================================================
// 模型状态
// ============================================================
static llama_model        * g_model   = nullptr;
static llama_context      * g_ctx     = nullptr;  // 3-token 与整句 CE 共用（2026-11-23 合并）
static const llama_vocab  * g_vocab   = nullptr;
static std::mutex           g_mutex;
static std::atomic<bool>    g_loaded{false};
static std::atomic<bool>    g_loading{false};
static std::vector<double>      g_last_scores;
static std::vector<std::string> g_last_cands;
static std::vector<std::array<double, 3>> g_last_ce3;  // 与 g_last_cands 对齐的 CE 三分量（调试 get_ce3）
static std::vector<std::string> g_last_seg;   // 与 g_last_cands 对齐的 token 边界段显（调试 get_seg，协议 v7）
static bool                     g_last_prep_hit = false;  // 上次 score 的预解码命中（调试）

// ============================================================
// 预解码状态：prepare() 在 commit 后异步执行 Step 1 + KV copy
// score() 检测 ctx 一致时直接跳到 Step 2
// ============================================================
static std::vector<llama_token> g_prep_ctx;     // 预解码的上下文 token
static std::vector<float>       g_prep_logits;  // ctx_last logits
static float                    g_prep_m = 0;   // ctx_last logits 的 softmax max（随 prep 缓存，命中路径免 O(vocab) 重扫）
static double                   g_prep_lse = 0; // ctx_last logits 的 logsumexp（同上）
static bool                      g_prep_ready = false; // prepare() 已完成
static long                      g_seq0_gen = 0; // seq0 KV 代次: 任何覆盖 seq0 的 decode 递增
static long                      g_prep_gen = 0; // prepare 完成时的代次

// 模型/词表代际切换时清空（定义见增量前缀节）
static void reset_prefix_state();

// 异步预解码：单例工作线程 + 最新请求槽（覆盖式）；状态堆分配永不析构。
struct PrepWorkState {
    std::mutex mu;
    std::condition_variable cv;
    std::vector<llama_token> ids;
    bool has = false;
    bool started = false;
};
static PrepWorkState & prep_state() {
    static PrepWorkState * st = new PrepWorkState();
    return *st;
}
static void log_msg(const char * fmt, ...);
static const float * ensure_ctx_kv(const std::vector<llama_token> & ctx_ids,
                                   int vs, float & m, double & lse);

static void prep_worker_loop() {
    PrepWorkState & st = prep_state();
    for (;;) {
        std::vector<llama_token> ids;
        {
            std::unique_lock<std::mutex> lk(st.mu);
            st.cv.wait(lk, [&] { return st.has; });
            ids = std::move(st.ids);
            st.ids.clear();
            st.has = false;
        }
        if (ids.empty()) continue;
        for (;;) {
            {
                std::lock_guard<std::mutex> lk(st.mu);
                if (st.has) { ids.clear(); break; }
            }
            std::unique_lock<std::mutex> lock(g_mutex, std::try_to_lock);
            if (!lock.owns_lock()) {
                std::unique_lock<std::mutex> wl(st.mu);
                st.cv.wait_for(wl, std::chrono::milliseconds(5),
                               [&] { return st.has; });
                continue;
            }
            if (!g_loaded.load()) break;
            if (g_prep_ready && ids == g_prep_ctx) break;
            int vs = llama_vocab_n_tokens(g_vocab);
            float m = 0;
            double lse = 0;
            if (!ensure_ctx_kv(ids, vs, m, lse))
                log_msg("prepare: ctx decode failed ctx_tok=%d", (int)ids.size());
            break;
        }
    }
}

static void request_prepare_ids(std::vector<llama_token> ids) {
    if (ids.empty()) return;
    PrepWorkState & st = prep_state();
    std::lock_guard<std::mutex> lk(st.mu);
    if (!st.started) {
        std::thread(prep_worker_loop).detach();
        st.started = true;
    }
    st.ids = std::move(ids);
    st.has = true;
    st.cv.notify_one();
}

static int g_score_log_cnt = 0;  // score 日志限频计数器

// ============================================================
// 轻量日志
// 目录: Lua 侧设置 log_dir (RIME 用户目录); 未设置则回退 %TEMP%
// ============================================================
static std::string g_log_dir;

static void log_msg(const char * fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    // 2026-11-17 记录重构：DLL 日志并入 rime_llm_debug.txt（只保留
    // corpus + debug 两个记录文件），按 debug 协议发 X 行（force：错误
    // 即使在 debug_fusion 关闭时也保留，避免静默失败）。
    for (char *p = buf; *p; ++p) {
        if (*p == '|') *p = '/';
        else if (*p == '\n' || *p == '\r') *p = ' ';
    }
    char path[MAX_PATH];
    if (!g_log_dir.empty() && g_log_dir.size() < MAX_PATH - 32) {
        strcpy_s(path, g_log_dir.c_str());
        strcat_s(path, "\\rime_llm_debug.txt");
    } else {
        GetTempPathA(sizeof(path), path);
        strcat_s(path, sizeof(path), "rime_llm_debug.txt");
    }
    static std::string header_path;
    if (header_path != path) {
        header_path = path;
        FILE *rf = fopen(path, "rb");
        bool ok = false;
        if (rf) {
            char first[256] = {0};
            ok = fgets(first, sizeof(first), rf) &&
                 strncmp(first, "#RIME_DEBUG|v2|", 15) == 0;
            fclose(rf);
        } else {
            FILE *hf = fopen(path, "ab");
            if (hf) {
                SYSTEMTIME st; GetLocalTime(&st);
                fprintf(hf,
                        "#RIME_DEBUG|v2|%04d-%02d-%02d %02d:%02d:%02d|plugin\n",
                        st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute,
                        st.wSecond);
                fclose(hf);
                ok = true;
            }
        }
        if (!ok) return;
    }
    WIN32_FILE_ATTRIBUTE_DATA fa;
    if (GetFileAttributesExA(path, GetFileExInfoStandard, &fa) &&
        ((((unsigned long long)fa.nFileSizeHigh << 32) |
          (unsigned long long)fa.nFileSizeLow) > 10ull * 1024 * 1024)) {
        std::string oldp = std::string(path) + ".old";
        DeleteFileA(oldp.c_str());
        MoveFileA(path, oldp.c_str());
    }
    FILE * f = fopen(path, "ab");
    if (f) {
        fprintf(f, "-|X|scope=dll|msg=%s\n", buf);
        fclose(f);
    }
}


// ============================================================
// 实时调试管道 rime_llm_live（2026-11-10）：lua live_write(line) 把调试
// 行广播给外部查看器（本仓库 debug\llm_debug_view.ps1）。行协议见查看器
// 头部注释（V/L/C/S/E/R 六类，| 分隔 UTF-8 文本行）。设计约束：
//   - 懒启动：首次 live_write 才起接纳线程（debug_fusion 关时 lua 不调用
//     → 零线程零开销；无连接时广播 = 一次 mutex + 空列表遍历）
//   - 广播在 lua 调用线程（= 按键同步路径）上做，但带 50ms 超时
//     （overlapped WriteFile）——查看器卡死/断开即踢，绝不阻塞打字
//   - DLL 随 WeaselServer 进程生命周期加载后不卸载，接纳线程不设停机
static const char *kLivePipeName = "\\\\.\\pipe\\rime_llm_live";
static const char *kLiveProtoDate = "2026-11-10";

static std::mutex g_live_mu;
static std::vector<HANDLE> g_live_clients;   // 已连接查看器的管道句柄
static std::atomic<bool> g_live_started{false};

// 单句柄单次写：overlapped + 50ms 超时（超时/失败由调用方踢客户端）
static bool live_write_raw(HANDLE h, const std::string &s) {
    OVERLAPPED ov = {};
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) return false;
    bool ok = false;
    BOOL pending = WriteFile(h, s.data(), (DWORD)s.size(), NULL, &ov);
    if (pending || GetLastError() == ERROR_IO_PENDING) {
        DWORD written = 0;
        // GetOverlappedResultEx = 带超时等待（Win8+；本机 Win10 起步）
        if (GetOverlappedResultEx(h, &ov, &written, 50, FALSE))
            ok = true;
        else
            CancelIo(h);   // 超时：放弃本次写，句柄由调用方关闭
    }
    CloseHandle(ov.hEvent);
    return ok;
}

static void live_drop_client(HANDLE h) {
    DisconnectNamedPipe(h);
    CloseHandle(h);
}

// 接纳线程：每次建一个管道实例阻塞等连接，连上即推 V 行（协议版本+
// 版本标识）并加入客户端列表，随后建下一实例。上限 8 个并发查看器。
static void live_thread_proc() {
    for (;;) {
        HANDLE h = CreateNamedPipeA(kLivePipeName,
                                    PIPE_ACCESS_OUTBOUND | FILE_FLAG_OVERLAPPED,
                                    PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                                    8, 64 * 1024, 64 * 1024, 0, NULL);
        if (h == INVALID_HANDLE_VALUE) {
            Sleep(2000);   // 管道名被占等罕见情形：慢重试，不占 CPU
            continue;
        }
        OVERLAPPED ov = {};
        ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!ov.hEvent) {
            CloseHandle(h);
            Sleep(2000);
            continue;
        }
        BOOL conn = ConnectNamedPipe(h, &ov);
        if (!conn && GetLastError() == ERROR_IO_PENDING)
            conn = WaitForSingleObject(ov.hEvent, INFINITE) == WAIT_OBJECT_0;
        BOOL connected = conn || GetLastError() == ERROR_PIPE_CONNECTED;
        CloseHandle(ov.hEvent);
        if (!connected) {
            CloseHandle(h);
            Sleep(500);
            continue;
        }
        std::string hello = std::string("V|rime-llm-live|1|plugin|") +
                            kLiveProtoDate + "\n";
        if (live_write_raw(h, hello)) {
            std::lock_guard<std::mutex> lk(g_live_mu);
            g_live_clients.push_back(h);
        } else {
            live_drop_client(h);
        }
    }
}

static void live_ensure_started() {
    bool f = false;
    if (g_live_started.compare_exchange_strong(f, true))
        std::thread(live_thread_proc).detach();
}

// 行广播（lua 调用线程上）：无客户端 = 空遍历；有客户端 = 逐个带超时写，
// 失败/超时即断开踢除
static void live_broadcast(const std::string &line) {
    live_ensure_started();
    std::string s = line + "\n";
    std::lock_guard<std::mutex> lk(g_live_mu);
    for (auto it = g_live_clients.begin(); it != g_live_clients.end(); ) {
        if (live_write_raw(*it, s))
            ++it;
        else {
            live_drop_client(*it);
            it = g_live_clients.erase(it);
        }
    }
}

// ============================================================
// 光标上文旁路（2026-09-10 插件版全功能；2026-12-22 起四层上文的前三层）
//   COM = Word/WPS 文字、PowerPoint/WPS 演示的文档模型（前台 OpusApp /
//         PPTFrameClass|PP12FrameClass 门控）。文字：焦点文档视图窗口
//         （_WwG）绑定附着优先（WM_GETOBJECT+OBJID_NATIVEOM，本机实测 Word
//         365 与 WPS 12.1 均支持；正常启动的 Word 失焦前不注册 ROT——
//         KB238610，ROT 附着在「开文档即打」的主场景恒失败），Kwps→
//         Word.Application、KWPP→PowerPoint.Application 双 ProGID ROT 附着
//         兜底；两家身份按前台进程映像名区分（WINWORD/POWERPNT vs wps），
//         微软家族另以 Application.Path == 前台进程目录做严格确认。
//   EDIT = 前台焦点 Edit/RichEdit 控件经系统封送消息直读（2026-12-22 快通道，
//         ~1ms；经典 Win32 编辑框/记事本等，命中即不再走 UIA）
//   UIA = UIA TextPattern 焦点元素前文（通用现代应用：Chromium 系/记事本
//         实测 8-13ms；读的是"当时焦点元素"，消费时校验前台进程一致）
//   历史 = lua 侧 commit_history 兜底（llm_processor.get_context）
// 实验依据与真机数据：memory wps-context-investigation.md 十一/十二节
//（探针 scripts/probe_wps_ctx.cpp / probe_uia_ctx.cpp，源码版 llm_filter.cc
//  comctx 同源实现已真机验证）。单后台线程 STA：2s 周期 + kick（commit
// 后 / 编辑键 / 点击，kick 唤醒统一延迟 ~50ms 再读）刷新；编辑键/点击
// 经 edit_reset 先失效再 kick（2026-09-12 信号层统一——快照制对非
// commit 编辑事件原本是盲区，旧快照 2.5s 新鲜窗内冒充真文）。
// lua 调用线程经 mutex 快照消费，COM/UIA 调用绝不在按键同步路径。
// 证据链一致性门（2026-12-22，llm_ctx_evidence.h）：commit 时登记提交文本，
// pick 采信任一快照前核对「快照含提交尾部」——不含且快照采于提交后
// 600ms 内 = 宿主慢半拍/串档 → 拒用落历史；不含但采于宽限外 = 外部改动
// → 以快照为准重定基。编辑键/点击/切窗与 lua reset_history 同步清链。
// ============================================================
// 前向声明：快照发布后触发预解码（定义见 prepare 之后）
static void prepare_from_published_text(const std::string & text);

namespace ctxlink {

// 2026-11-18：commit 后"快照刷新完成即预解码"（修 prepare 与 score 的 ctx 不同源）。
// kick 之后快照要 ~50ms 才更新；若 prepare 在按键路径立刻用旧快照/历史兜底，
// 拿到的是缺"刚上屏的词"的 ctx → 满码 score 必 miss。改为：commit 时置位，
// ctxlink 线程下次发布新鲜快照时用**同一份文本**发起预解码。
static std::atomic<int> g_prep_after_publish{0};
static bool take_prep_after_publish() {
    return g_prep_after_publish.exchange(0) > 0;
}

static std::mutex g_mu;
static std::string g_com_text;                 // UTF-8
static unsigned long long g_com_stamp = 0;
static std::wstring g_com_title;               // 发布时的前台标题（消费端指纹）
static HWND g_com_ctrl = nullptr;              // 窗口绑定快照的来源文档视图（字段级指纹；ROT 快照为空）
static std::string g_ed_text;                  // UTF-8（Edit/RichEdit 快通道）
static unsigned long long g_ed_stamp = 0;
static DWORD g_ed_pid = 0;                     // 快照来源控件进程
static HWND g_ed_ctrl = nullptr;               // 快照来源焦点控件（字段级指纹）
static std::string g_uia_text;                 // UTF-8
static unsigned long long g_uia_stamp = 0;
static DWORD g_uia_pid = 0;                    // 快照来源焦点元素进程
static std::wstring g_uia_title;               // 发布时的前台标题（消费端指纹）
static ctxev::Evidence g_ev;                   // 证据链（g_mu 保护）
static unsigned long long g_ev_log_ms = 0;     // 拒用日志限频

static std::mutex g_cv_mu;
static std::condition_variable g_cv;
static std::atomic<bool> g_kick{false};
static std::atomic<bool> g_started{false};
static std::atomic<unsigned long long> g_last_kick_ms{0};  // 打字活跃期判定

// 前台 Office 判定（2026-09-11 扩展演示）：OpusApp 同属 MS Word（开发代号
// Opus）与 WPS 文字（复刻 Word 窗口体系）；PP12FrameClass 同属 MS
// PowerPoint（2010+）与 WPS 演示（实测 12.1.0.28505）→ 两个类名圈定
// "文字处理器 + 演示文档"。表格 XLMAIN（复刻 Excel）刻意不含——单元格
// 编辑态 COM 盲区（Office 系通病：编辑态对象模型挂起、无 Selection.Start
// 等价物），输入法打字恰在盲区，落 UIA/历史兜底。候选窗不抢前台。
// 2026-12-22：PowerPoint 2016/365 主窗口类名实为 PPTFrameClass（本机
// Office 16.0.20625 实测），旧门只认 PP12FrameClass → 新版 PowerPoint 从未
// 进过 Office 门（COM/UIA 皆不触发）；两个类名并存兼容 2010-2013。
enum class OfficeKind { NONE, WRITER, PPT };
static OfficeKind foreground_office() {
    HWND fg = GetForegroundWindow();
    if (!fg) return OfficeKind::NONE;
    wchar_t cls[64];
    if (GetClassNameW(fg, cls, 64) <= 0) return OfficeKind::NONE;
    if (wcscmp(cls, L"OpusApp") == 0) return OfficeKind::WRITER;
    if (wcscmp(cls, L"PP12FrameClass") == 0 ||
        wcscmp(cls, L"PPTFrameClass") == 0)
        return OfficeKind::PPT;
    return OfficeKind::NONE;
}
static DWORD foreground_pid() {
    HWND fg = GetForegroundWindow();
    DWORD pid = 0;
    if (fg) GetWindowThreadProcessId(fg, &pid);
    return pid;
}

// ---- 两家身份（2026-12-22，微软 Office COM 旁路）----
// OpusApp / PP12|PPTFrameClass 类名同属微软与 WPS 两家，附着成败、
// Application.Name（WPS 也报 "Microsoft Word"）都不是身份判据；进程映像
// 名才是硬判据（WINWORD/POWERPNT vs wps/wpp）。前台进程映像取不到
//（提权宿主等）= UNKNOWN → 读序回落「先 WPS 后微软（严格确认）」。
enum class Vendor { MS, WPS, UNKNOWN };
static std::wstring process_image_lower(DWORD pid) {
    std::wstring out;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return out;
    wchar_t buf[1024];
    DWORD n = (DWORD)(sizeof(buf) / sizeof(buf[0]));
    if (QueryFullProcessImageNameW(h, 0, buf, &n) && n < 1024) {
        out.assign(buf, n);
        std::transform(out.begin(), out.end(), out.begin(), towlower);
    }
    CloseHandle(h);
    return out;
}
static Vendor vendor_of_image(const std::wstring & img) {
    size_t slash = img.find_last_of(L"\\/");
    std::wstring name = img.substr(slash == std::wstring::npos ? 0 : slash + 1);
    if (name == L"winword.exe" || name == L"powerpnt.exe") return Vendor::MS;
    if (name == L"wps.exe" || name == L"wpp.exe") return Vendor::WPS;
    return Vendor::UNKNOWN;
}
// 应用目录 == 前台进程映像目录（微软家族的严格身份确认：WPS 兼容模式可把
// Word CLSID 注册成自家服务器，ROT 附着可能拿到 WPS 对象；Application.Path
// 与前台进程目录不可能跨应用相等）
static bool path_is_fg_dir(const std::wstring & app_path,
                           const std::wstring & img) {
    if (app_path.empty() || img.empty()) return false;
    size_t slash = img.find_last_of(L"\\/");
    if (slash == std::wstring::npos) return false;
    return img.compare(0, slash, app_path) == 0;
}

// ---- 文字文档视图的窗口绑定附着（2026-12-22）----
// 焦点控件为 _WwG（Word/WPS 文字的文档视图窗口，输入法打字处）时，直接向
// 它发 WM_GETOBJECT+OBJID_NATIVEOM 取该视图自己的 Window 对象：
//   - 不依赖 ROT（正常启动的 Word 失焦前不注册——本机实测
//     GetActiveObject(Word.Application) = MK_E_UNAVAILABLE）；
//   - 对象绑定到具体窗口 = 天然就是活动标签/活动文档的视图，统一标签页
//     串档/跨进程标签切换的重附启发式都不再需要；
//   - 视图句柄即字段级指纹（与 Edit 快通道同款），pick 时焦点换视图即拒旧。
// WM_GETOBJECT 走 SendMessageTimeout（宿主卡死只超时）；LRESULT 是封送的
// 接口引用，由 oleacc ObjectFromLresult 解包。Word 365 / WPS 12.1 实测均
// 支持（附着 <1ms、读链 ~1.5ms）。
// 超时取 1.5s：正常启动（带加载项）的 Word 首次 WM_GETOBJECT 实测可慢至
// 300-930ms（之后的请求 <0.1ms）——首次附着通常在宿主进前台后的 500ms 快
// 轮询里就完成，早于用户首键；失败退避见 thread_proc。
static HWND focused_writer_view() {
    HWND fg = GetForegroundWindow();
    if (!fg) return nullptr;
    HWND h = ctxedit::focused_control();
    if (!h) return nullptr;
    wchar_t cls[32];
    if (!GetClassNameW(h, cls, 32) || wcscmp(cls, L"_WwG") != 0) return nullptr;
    // 视图必须长在前台根窗口下（WPS 视图可属另一进程，根仍是前台框架窗）
    if (GetAncestor(h, GA_ROOT) != fg) return nullptr;
    return h;
}
static bool nativeom_window(HWND view, IDispatch ** win,
                            unsigned timeout_ms = 1500) {
    *win = nullptr;
    DWORD_PTR res = 0;
    if (!SendMessageTimeoutW(view, WM_GETOBJECT, 0, (LPARAM)OBJID_NATIVEOM,
                             SMTO_BLOCK | SMTO_ABORTIFHUNG, timeout_ms, &res) ||
        !res)
        return false;
    return SUCCEEDED(ObjectFromLresult((LRESULT)res, IID_IDispatch, 0,
                                       (void **)win)) &&
           *win;
}

// ---- COM 读链（源码版 llm_filter.cc comctx 同源）----
static HRESULT disp_invoke(IDispatch * obj, const wchar_t * name, WORD flags,
                           DISPPARAMS * pdp, VARIANT * ret) {
    DISPID dispid = 0;
    HRESULT hr = obj->GetIDsOfNames(IID_NULL, (LPOLESTR *)&name, 1,
                                    LOCALE_USER_DEFAULT, &dispid);
    if (FAILED(hr)) return hr;
    VariantInit(ret);
    return obj->Invoke(dispid, IID_NULL, LOCALE_USER_DEFAULT, flags, pdp,
                       ret, nullptr, nullptr);
}
static HRESULT disp_get(IDispatch * obj, const wchar_t * name, VARIANT * ret) {
    DISPPARAMS dp;
    ZeroMemory(&dp, sizeof(dp));
    return disp_invoke(obj, name, DISPATCH_PROPERTYGET, &dp, ret);
}

// BSTR → UTF-8（COM 两读链与 UIA 读链共用；失败时 out 不变返回 false）
static bool bstr_to_utf8(BSTR s, std::string & out) {
    if (!s) return false;
    int n = WideCharToMultiByte(CP_UTF8, 0, s, -1, nullptr, 0,
                                nullptr, nullptr);
    if (n <= 0) return false;
    out.resize(n - 1);
    if (n > 1)
        WideCharToMultiByte(CP_UTF8, 0, s, -1, &out[0], n,
                            nullptr, nullptr);
    return true;
}

static void wlower(wchar_t * s) {
    for (; *s; ++s)
        if (*s >= L'A' && *s <= L'Z') *s = *s + 32;
}

// 文档名 ⊂ 前台标题校验（WPS 统一标签页防串档，2026-09-11 真机两轮定案）：
// WPS 多组件标签共用单一框架窗口，前台类名恒为 OpusApp（实测演示标签激活
// 仍 OpusApp、标题变"演示文稿1 - WPS Office"）——类名门控区分不了活动
// 组件。帧标题随活动标签文档名变，组件模型的 ActiveDocument.Name /
// ActivePresentation.Name 固定指本组件自己的活动文档：名字（全名与去
// 扩展名两种形态）都不在前台标题中 = 活动标签是另一组件（或前台是微软
// Office 而后台 WPS 同开），本组件读出的文本不属于当前光标处，判
// TAB_IDLE 落下一层。锚点不可用 Window.Caption——实测带修改标记尾缀
// " *" 且无扩展名剥不掉（"文字文稿1 *" ⊄ "文字文稿1 - WPS Office"）恒
// 误杀。名字取不到/去扩展名后过短（单字符易误配）→ 保守放行。
static bool name_matches_fg_title(const VARIANT & vname) {
    if (vname.vt != VT_BSTR || !vname.bstrVal || !*vname.bstrVal)
        return true;
    wchar_t full[128] = {0}, stem[128] = {0};
    const wchar_t * base = wcsrchr(vname.bstrVal, L'\\');
    base = base ? base + 1 : vname.bstrVal;
    wcsncpy_s(full, base, _TRUNCATE);
    wcsncpy_s(stem, base, _TRUNCATE);
    wchar_t * dot = wcsrchr(stem, L'.');
    if (dot && dot != stem) *dot = 0;
    if (wcslen(stem) < 2) return true;
    HWND fg = GetForegroundWindow();
    wchar_t title[256] = {0};
    if (!fg || GetWindowTextW(fg, title, 256) <= 0)
        return true;  // 标题取不到（罕见），保守放行
    wlower(full);
    wlower(stem);
    wlower(title);
    return wcsstr(title, full) != nullptr || wcsstr(title, stem) != nullptr;
}

enum class ComRead { OK, NO_DOC, DEAD, TAB_IDLE };

// 活动标签判定（不依赖文件名，2026-09-11 三轮真机定案）：文字组件视图
// 窗口（_WwB 类，ActiveWindow.Hwnd）的根窗口 == 前台窗口 && 视图可见
// = 文字标签/文字窗口活动。统一标签页：视图随活动标签显隐（实测即时
// 翻转）；多独立窗口：视图都可见，但只有活动窗口的根 == 前台（他窗/
// 他应用前台时根不等——微软 Word 前台场景由此天然排除，无需名字）。
// 句柄取不到 = UNKNOWN（回落名字校验兜底）。
enum class TabActive { YES, NO, UNKNOWN };
static TabActive writer_tab_active(IDispatch * app_w) {
    if (!app_w) return TabActive::UNKNOWN;
    VARIANT vwin, vh;
    VariantInit(&vwin); VariantInit(&vh);
    long long h = 0;
    if (SUCCEEDED(disp_get(app_w, L"ActiveWindow", &vwin)) &&
        vwin.vt == VT_DISPATCH && vwin.pdispVal &&
        SUCCEEDED(disp_get(vwin.pdispVal, L"Hwnd", &vh))) {
        if (vh.vt == VT_I4)      h = vh.lVal;
        else if (vh.vt == VT_I8) h = vh.llVal;
        else if (vh.vt == VT_R8) h = (long long)vh.dblVal;
    }
    VariantClear(&vwin); VariantClear(&vh);
    if (!h) return TabActive::UNKNOWN;
    HWND root = GetAncestor((HWND)(LONG_PTR)h, GA_ROOT);
    HWND fg = GetForegroundWindow();
    if (!root || !fg) return TabActive::UNKNOWN;
    if (root != fg) return TabActive::NO;
    return IsWindowVisible((HWND)(LONG_PTR)h) ? TabActive::YES : TabActive::NO;
}

static ComRead com_read_chain(IDispatch * app, std::string & out,
                              TabActive wta) {
    VARIANT vwin, vsel, vstart, vdoc, vrng, vtxt, vname;
    VariantInit(&vwin); VariantInit(&vsel); VariantInit(&vstart);
    VariantInit(&vdoc); VariantInit(&vrng); VariantInit(&vtxt);
    VariantInit(&vname);
    auto vt_ok = [](const VARIANT & v) {
        return v.vt == VT_DISPATCH && v.pdispVal;
    };
    HRESULT hr;
    auto cleanup = [&]() {
        VariantClear(&vwin); VariantClear(&vsel); VariantClear(&vstart);
        VariantClear(&vdoc); VariantClear(&vrng); VariantClear(&vtxt);
        VariantClear(&vname);
    };
    // 串档拦截①：视图窗口判定非活动（统一标签页切走/他窗前台）——
    // 不依赖文件名，同基名文档也能正确区分
    if (wta == TabActive::NO) {
        cleanup();
        return ComRead::TAB_IDLE;
    }
    if (FAILED(hr = disp_get(app, L"ActiveWindow", &vwin)) || !vt_ok(vwin)) {
        cleanup();
        if (hr == DISP_E_EXCEPTION || hr == DISP_E_MEMBERNOTFOUND)
            return ComRead::NO_DOC;
        return ComRead::DEAD;
    }
    // ActiveDocument 前移：名字校验（串档拦截②兜底）与下方 Range 共用
    if (FAILED(hr = disp_get(app, L"ActiveDocument", &vdoc)) ||
        !vt_ok(vdoc)) {
        cleanup();
        if (hr == DISP_E_EXCEPTION || hr == DISP_E_MEMBERNOTFOUND)
            return ComRead::NO_DOC;
        return ComRead::DEAD;
    }
    if (wta == TabActive::UNKNOWN) {
        // 视图句柄取不到时回落名字校验（YES 时有 root==fg 硬判据，跳过
        // 免受标题格式差异影响——Caption 轮误杀的教训）
        disp_get(vdoc.pdispVal, L"Name", &vname);
        if (!name_matches_fg_title(vname)) {
            cleanup();
            return ComRead::TAB_IDLE;
        }
    }
    if (FAILED(hr = disp_get(vwin.pdispVal, L"Selection", &vsel)) ||
        !vt_ok(vsel) ||
        FAILED(hr = disp_get(vsel.pdispVal, L"Start", &vstart)) ||
        vstart.vt != VT_I4) {
        cleanup();
        if (hr == DISP_E_EXCEPTION || hr == DISP_E_MEMBERNOTFOUND)
            return ComRead::NO_DOC;
        return ComRead::DEAD;
    }
    long pos = vstart.lVal, from = pos - 64;
    if (from < 0) from = 0;
    ComRead res = ComRead::OK;
    do {
        VARIANT args[2];  // rgvark 反序：末参数 (pos) 在前
        VariantInit(&args[0]); args[0].vt = VT_I4; args[0].lVal = pos;
        VariantInit(&args[1]); args[1].vt = VT_I4; args[1].lVal = from;
        DISPPARAMS dp;
        ZeroMemory(&dp, sizeof(dp));
        dp.rgvarg = args; dp.cArgs = 2;
        if (FAILED(hr = disp_invoke(vdoc.pdispVal, L"Range",
                                    DISPATCH_METHOD | DISPATCH_PROPERTYGET,
                                    &dp, &vrng)) || !vt_ok(vrng)) {
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        if (FAILED(hr = disp_get(vrng.pdispVal, L"Text", &vtxt)) ||
            vtxt.vt != VT_BSTR) {
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        bstr_to_utf8(vtxt.bstrVal, out);
    } while (false);
    cleanup();
    return res;
}

// ---- 演示读链（WPP/PowerPoint，2026-09-11 本机实测验证）----
// app.ActiveWindow.Selection.Type==3(文本编辑) 时：start = TextRange.Start
//（框内 1-based 偏移）；前文 = ShapeRange.TextFrame.TextRange.Characters(
// max(1,start-64), min(64, start-1)).Text。Type!=3 → NO_DOC 语义
//（无文本编辑：形状/幻灯片选择态）。表格 XLMAIN 不在此链（编辑态盲区）。
static ComRead ppt_read_chain(IDispatch * app, std::string & out,
                              TabActive wta) {
    VARIANT vwin, vsel, vtype, vstart, vshape, vframe, vrng, vtxt;
    VARIANT vpres, vname;
    VariantInit(&vwin); VariantInit(&vsel); VariantInit(&vtype);
    VariantInit(&vstart); VariantInit(&vshape); VariantInit(&vframe);
    VariantInit(&vrng); VariantInit(&vtxt);
    VariantInit(&vpres); VariantInit(&vname);
    auto vt_ok = [](const VARIANT & v) {
        return v.vt == VT_DISPATCH && v.pdispVal;
    };
    HRESULT hr;
    auto cleanup = [&]() {
        VariantClear(&vwin); VariantClear(&vsel); VariantClear(&vtype);
        VariantClear(&vstart); VariantClear(&vshape); VariantClear(&vframe);
        VariantClear(&vrng); VariantClear(&vtxt);
        VariantClear(&vpres); VariantClear(&vname);
    };
    // 串档拦截①：文字视图判定活动 = 活动标签必是文字（演示/表格都不是）
    if (wta == TabActive::YES) {
        cleanup();
        return ComRead::TAB_IDLE;
    }
    if (FAILED(hr = disp_get(app, L"ActiveWindow", &vwin)) || !vt_ok(vwin)) {
        cleanup();
        if (hr == DISP_E_EXCEPTION) return ComRead::NO_DOC;
        return ComRead::DEAD;
    }
    // 串档拦截②：演示无窗口句柄（WPP Window.Hwnd/HWND 均空，实测），
    // 名字校验是演示链主判据——挡表格标签/微软 Office 前台；同基名文档
    // 场景由拦截①的 wta 覆盖
    if (FAILED(hr = disp_get(app, L"ActivePresentation", &vpres)) ||
        !vt_ok(vpres)) {
        cleanup();
        if (hr == DISP_E_EXCEPTION) return ComRead::NO_DOC;
        return ComRead::DEAD;
    }
    disp_get(vpres.pdispVal, L"Name", &vname);
    if (!name_matches_fg_title(vname)) {
        cleanup();
        return ComRead::TAB_IDLE;
    }
    if (FAILED(hr = disp_get(vwin.pdispVal, L"Selection", &vsel)) ||
        !vt_ok(vsel) ||
        FAILED(hr = disp_get(vsel.pdispVal, L"Type", &vtype)) ||
        vtype.vt != VT_I4) {
        cleanup();
        if (hr == DISP_E_EXCEPTION) return ComRead::NO_DOC;
        return ComRead::DEAD;
    }
    if (vtype.lVal != 3) {  // ppSelectionText = 3：非文本编辑态
        cleanup();
        return ComRead::NO_DOC;
    }
    ComRead res = ComRead::OK;
    do {
        if (FAILED(hr = disp_get(vsel.pdispVal, L"TextRange", &vrng)) ||
            !vt_ok(vrng) ||
            FAILED(hr = disp_get(vrng.pdispVal, L"Start", &vstart)) ||
            vstart.vt != VT_I4) {
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        long start = vstart.lVal;               // 1-based
        long len = start - 1 > 64 ? 64 : start - 1;  // 前文字数（截 64）
        if (len <= 0) { out.clear(); break; }   // 光标在框首：前文真空
        if (FAILED(hr = disp_get(vsel.pdispVal, L"ShapeRange", &vshape)) ||
            !vt_ok(vshape) ||
            FAILED(hr = disp_get(vshape.pdispVal, L"TextFrame", &vframe)) ||
            !vt_ok(vframe)) {
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        VARIANT vfull;
        VariantInit(&vfull);
        if (FAILED(hr = disp_get(vframe.pdispVal, L"TextRange", &vfull)) ||
            !vt_ok(vfull)) {
            VariantClear(&vfull);
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        // Characters(start_index, length)：rgvark 反序 [length, start_index]
        VARIANT args[2];
        VariantInit(&args[0]); args[0].vt = VT_I4; args[0].lVal = len;
        VariantInit(&args[1]); args[1].vt = VT_I4;
        args[1].lVal = start - len;             // 起始字符 = start-len（含尾部）
        DISPPARAMS dp;
        ZeroMemory(&dp, sizeof(dp));
        dp.rgvarg = args; dp.cArgs = 2;
        VariantClear(&vrng);  // 复用作出参：先释放首个 TextRange 引用
        if (FAILED(hr = disp_invoke(vfull.pdispVal, L"Characters",
                                    DISPATCH_METHOD | DISPATCH_PROPERTYGET,
                                    &dp, &vrng)) || !vt_ok(vrng)) {
            VariantClear(&vfull);
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        VariantClear(&vfull);
        if (FAILED(hr = disp_get(vrng.pdispVal, L"Text", &vtxt)) ||
            vtxt.vt != VT_BSTR) {
            res = (hr == DISP_E_EXCEPTION) ? ComRead::NO_DOC : ComRead::DEAD;
            break;
        }
        bstr_to_utf8(vtxt.bstrVal, out);
    } while (false);
    cleanup();
    return res;
}

// 窗口绑定读链：win.Selection.Start → win.Document.Range(pos-64, pos).Text
//（与 com_read_chain 同口径，只是对象来自具体视图窗口而非 Application）
static ComRead nativeom_read(IDispatch * win, std::string & out) {
    VARIANT vsel, vstart, vdoc, vrng, vtxt;
    VariantInit(&vsel); VariantInit(&vstart); VariantInit(&vdoc);
    VariantInit(&vrng); VariantInit(&vtxt);
    auto vt_ok = [](const VARIANT & v) {
        return v.vt == VT_DISPATCH && v.pdispVal;
    };
    auto by_hr = [](HRESULT hr) {
        return (hr == DISP_E_EXCEPTION || hr == DISP_E_MEMBERNOTFOUND)
                   ? ComRead::NO_DOC
                   : ComRead::DEAD;
    };
    ComRead res = ComRead::OK;
    do {
        HRESULT hr;
        if (FAILED(hr = disp_get(win, L"Selection", &vsel)) || !vt_ok(vsel)) {
            res = by_hr(hr);
            break;
        }
        if (FAILED(hr = disp_get(vsel.pdispVal, L"Start", &vstart)) ||
            vstart.vt != VT_I4) {
            res = by_hr(hr);
            break;
        }
        if (FAILED(hr = disp_get(win, L"Document", &vdoc)) || !vt_ok(vdoc)) {
            res = by_hr(hr);
            break;
        }
        long pos = vstart.lVal;
        long from = pos > 64 ? pos - 64 : 0;
        VARIANT args[2];  // rgvark 反序：末参数 (pos) 在前
        VariantInit(&args[0]); args[0].vt = VT_I4; args[0].lVal = pos;
        VariantInit(&args[1]); args[1].vt = VT_I4; args[1].lVal = from;
        DISPPARAMS dp;
        ZeroMemory(&dp, sizeof(dp));
        dp.rgvarg = args; dp.cArgs = 2;
        if (FAILED(hr = disp_invoke(vdoc.pdispVal, L"Range",
                                    DISPATCH_METHOD | DISPATCH_PROPERTYGET,
                                    &dp, &vrng)) || !vt_ok(vrng)) {
            res = by_hr(hr);
            break;
        }
        if (FAILED(hr = disp_get(vrng.pdispVal, L"Text", &vtxt)) ||
            vtxt.vt != VT_BSTR) {
            res = by_hr(hr);
            break;
        }
        bstr_to_utf8(vtxt.bstrVal, out);
    } while (false);
    VariantClear(&vsel); VariantClear(&vstart); VariantClear(&vdoc);
    VariantClear(&vrng); VariantClear(&vtxt);
    // 光标在文档头（或空文档）= 前文真空：不发布空快照（消费端只认非空），
    // 按无文档处理落兜底路径
    if (res == ComRead::OK && out.empty()) return ComRead::NO_DOC;
    return res;
}

// ---- ROT 附着（家族兜底路径）----
// apps[family][component]：family 0 = WPS（Kwps/KWPP，2026-09-11 起沿用），
// 1 = 微软（Word.Application / PowerPoint.Application，2026-12-22 新增——
// 当初因「共存双注册误附」撤掉的微软 ProgID 回落，现在由进程身份 +
// Application.Path 严格确认兜住后恢复）。
enum { FAM_WPS = 0, FAM_MS = 1, COMP_WRITER = 0, COMP_PPT = 1 };
struct RotApp {
    const wchar_t * progid;
    CLSID clsid = {};
    bool has = false;                   // ProgID 可解析（装了对应 Office）
    IDispatch * app = nullptr;          // 持久附着（宿主退出 = DEAD 释放懒重附）
    bool logged = false;
    std::wstring path;                  // Application.Path（小写、去尾反斜杠）
    unsigned long long retry_ms = 0;    // 附着失败退避到期时刻（0 = 可立即重试）
};

// ROT 附着。失败分类：MK_E_UNAVAILABLE 等「微秒级失败」= 宿主在但暂未注册
//（文档打开瞬间才注册）→ 不退避，沿用 500ms 快试；RPC 层失败或耗时 >300ms
//（正常启动的 Word 失焦前可留僵尸 ROT 项，本机实测 5s RPC 超时）→ 退避 30s：
// 后台线程每轮被拖住数秒会饿死同轮的 Edit/UIA 快照。
static bool rot_attach(RotApp & a) {
    unsigned long long t0 = GetTickCount64();
    IUnknown * punk = nullptr;
    HRESULT hr = GetActiveObject(a.clsid, nullptr, &punk);
    unsigned long long cost = GetTickCount64() - t0;
    IDispatch * app = nullptr;
    if (SUCCEEDED(hr) && punk) {
        punk->QueryInterface(IID_IDispatch, (void **)&app);
        punk->Release();
    }
    if (!app) {
        if (cost > 300) a.retry_ms = GetTickCount64() + 30000;
        return false;
    }
    a.app = app;
    a.path.clear();
    VARIANT vp;
    VariantInit(&vp);
    if (SUCCEEDED(disp_get(app, L"Path", &vp)) && vp.vt == VT_BSTR && vp.bstrVal) {
        a.path = vp.bstrVal;
        std::transform(a.path.begin(), a.path.end(), a.path.begin(), towlower);
        while (!a.path.empty() && a.path.back() == L'\\') a.path.pop_back();
    }
    VariantClear(&vp);
    if (!a.logged) {
        log_msg("ctx probe: com attached (%ws)", a.progid);
        a.logged = true;
    }
    return true;
}
static void rot_release(RotApp & a) {
    if (a.logged) {
        log_msg("ctx probe: office app gone, will re-attach (%ws)", a.progid);
        a.logged = false;
    }
    if (a.app) {
        a.app->Release();
        a.app = nullptr;
    }
    a.path.clear();
}

// ---- UIA 读链（2026-09-11 瘦身：~10 个跨进程往返 → 6 个）----
// 省法：①GetPattern 失败即无 TextPattern（去掉 IsTextPatternAvailable
// 属性往返）；②selection range 直接 Clone 后把 Start 端点前移 64 字
//（数学上等价于 [doc.Start, sel.Start) 截尾 64——去掉 DocumentRange +
// 2×MoveEndpointByRange 共 3 个往返）。每次跨进程往返 1-3ms 且打断
// 目标应用 UI 线程，读链瘦身同时降两边开销（真机 A/B：ctxlink 活跃
// 期 score 均值 +36%，2026-09-11 排查）。
static bool uia_read(IUIAutomation * uia, std::string & out, DWORD & pid) {
    IUIAutomationElement * el = nullptr;
    if (FAILED(uia->GetFocusedElement(&el)) || !el)
        return false;
    bool ret = false;
    int elpid = 0;
    el->get_CurrentProcessId(&elpid);
    IUIAutomationTextPattern * tp = nullptr;
    if (SUCCEEDED(el->GetCurrentPattern(UIA_TextPatternId,
                                        (IUnknown **)&tp)) && tp) {
        IUIAutomationTextRangeArray * sel = nullptr;
        if (SUCCEEDED(tp->GetSelection(&sel)) && sel) {
            IUIAutomationTextRange * s0 = nullptr;
            int nsel = 0;
            sel->get_Length(&nsel);
            if (nsel > 0) sel->GetElement(0, &s0);
            sel->Release();
            if (s0) {
                IUIAutomationTextRange * r = nullptr;
                if (SUCCEEDED(s0->Clone(&r))) {
                    // r = [光标(或选区起点)-64 字, 光标]：Start 端点前移
                    int moved = 0;
                    r->MoveEndpointByUnit(TextPatternRangeEndpoint_Start,
                                          TextUnit_Character, -64, &moved);
                    BSTR txt = nullptr;
                    if (SUCCEEDED(r->GetText(-1, &txt)) && txt) {
                        ret = bstr_to_utf8(txt, out);
                        SysFreeString(txt);
                    }
                    r->Release();
                }
                s0->Release();
            }
        }
        tp->Release();
    }
    if (ret && elpid) pid = (DWORD)elpid;
    el->Release();
    return ret;
}

static void thread_proc() {
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

    IUIAutomation * uia = nullptr;
    bool uia_ok = SUCCEEDED(CoCreateInstance(CLSID_CUIAutomation, nullptr,
                                             CLSCTX_INPROC_SERVER,
                                             IID_IUIAutomation,
                                             (void **)&uia));
    // COM 家族 ProgID 解析（WPS 系 2026-09-11 起；微软系 2026-12-22 恢复——见
    // RotApp 注释）。文字主路不依赖 ProgID（窗口绑定附着），这里只决定兜底可用性
    RotApp apps[2][2] = {
        {{L"Kwps.Application"}, {L"KWPP.Application"}},
        {{L"Word.Application"}, {L"PowerPoint.Application"}},
    };
    bool any_com = false;
    for (auto & fam : apps)
        for (auto & a : fam) {
            a.has = SUCCEEDED(CLSIDFromProgID(a.progid, &a.clsid));
            any_com = any_com || a.has;
        }
    if (!uia_ok && !any_com) {
        // 2026-12-22：不再因无 COM/UIA 通道而退出线程——Edit/RichEdit 快通道
        // 不依赖两者（极罕见：无 WPS 且 UIA 创建失败的机器仍可有快通道）
        log_msg("ctx probe: no COM/UIA channel, edit fast channel only");
    }

    // 文字窗口绑定附着（主路）：焦点文档视图 _WwG → Window 对象，按视图句柄缓存
    HWND natom_hwnd = nullptr;
    IDispatch * natom_win = nullptr;
    bool natom_logged = false;
    HWND natom_fail_hwnd = nullptr;          // 上次附着失败的视图（退避用）
    unsigned long long natom_retry_ms = 0;
    unsigned long long natom_backoff_ms = 2000;   // 失败退避（逐次翻倍封顶 30s）
    unsigned long long natom_log_ms = 0;     // 读失败日志限频
    bool logged_edit = false;     // 快通道首次命中记一次日志
    bool com_pending = true;  // 前台 Office 且未附着 → 500ms 快速重试
                              //（文档打开瞬间 WPS 才注册 ROT，缩短发现间隙；
                              //  成功即回 2s，开销仅微秒级 ROT 查询）
    for (;;) {
        {
            std::unique_lock<std::mutex> lk(g_cv_mu);
            g_cv.wait_for(lk, std::chrono::milliseconds(
                                  g_kick.load() ? 1 : (com_pending ? 500 : 2000)));
        }
        bool woken_by_kick = g_kick.exchange(false);
        com_pending = false;
        // kick 统一延迟 ~50ms 再读（2026-09-12 信号层统一）：编辑键/点击
        // 的 kick 若立即读会赶在应用处理完退格/点击之前拿到旧文本；commit
        // kick 的文档更新同量级。下一键远晚于 100ms（人手速度），统一延迟
        // 无感。连续 kick 在 sleep 期间再次置位 g_kick，下一轮 1ms 即醒，
        // 自然合并不叠加。
        if (woken_by_kick) Sleep(50);

        // COM：前台 Office 才读（读端门控省后台空转；切标签/切窗由发布
        // 标题指纹在消费端即刻拦截，kick/周期兜住换新）
        {
            OfficeKind fg = foreground_office();
            if (fg == OfficeKind::NONE) {
                {
                    std::lock_guard<std::mutex> lk(g_mu);
                    g_com_text.clear();
                    g_com_stamp = 0;  // 前台非 Office：COM 缓存即刻失效
                    g_com_title.clear();
                    g_com_ctrl = nullptr;
                }
                // 离开 Office：窗口绑定对象解绑（锁外 Release——代理释放可走
                // RPC；视图句柄再回来也会重取）
                if (natom_win) {
                    natom_win->Release();
                    natom_win = nullptr;
                    natom_hwnd = nullptr;
                }
                com_pending = false;
            } else {
                std::wstring img = process_image_lower(foreground_pid());
                Vendor vendor = vendor_of_image(img);
                unsigned long long now_ms = GetTickCount64();
                bool published = false;
                auto publish = [&](const std::string & txt, HWND ctrl) {
                    wchar_t wt[256] = {0};
                    HWND fh = GetForegroundWindow();
                    if (fh) GetWindowTextW(fh, wt, 256);
                    unsigned long long stamp = GetTickCount64();
                    {
                        std::lock_guard<std::mutex> lk(g_mu);
                        g_com_text = txt;
                        g_com_stamp = stamp;
                        g_com_title = wt;    // 消费端指纹：标题变=切标签/切窗
                        g_com_ctrl = ctrl;   // 窗口绑定快照的字段级指纹
                        published = true;
                    }
                    // 新鲜快照已发布：若本次刷新由 commit 触发（kick 带 1），
                    // 立刻用**这份文本**预解码（与 score 同源，避免 miss）；
                    // 证据链判慢半拍的快照不预热（pick 不会采信它）
                    if (take_prep_after_publish()) {
                        bool ev_ok;
                        {
                            std::lock_guard<std::mutex> lk(g_mu);
                            ev_ok = g_ev.check(txt, stamp) != ctxev::STALE;
                        }
                        if (ev_ok) prepare_from_published_text(txt);
                    }
                };

                // ① 文字主路：焦点文档视图窗口绑定（见 focused_writer_view）
                HWND view =
                    (fg == OfficeKind::WRITER) ? focused_writer_view() : nullptr;
                if (!view && natom_win) {  // 焦点离开文档视图（对话框/任务窗格）
                    natom_win->Release();
                    natom_win = nullptr;
                    natom_hwnd = nullptr;
                }
                if (view && natom_win && view != natom_hwnd) {
                    natom_win->Release();
                    natom_win = nullptr;
                }
                if (view && !natom_win &&
                    !(view == natom_fail_hwnd && now_ms < natom_retry_ms)) {
                    if (nativeom_window(view, &natom_win) && natom_win) {
                        natom_hwnd = view;
                        natom_fail_hwnd = nullptr;
                        natom_backoff_ms = 2000;
                        if (!natom_logged) {
                            log_msg("ctx probe: com window-bound (_WwG nativeom)");
                            natom_logged = true;
                        }
                    } else {
                        // 不支持/超时：同一视图退避后再试（2s 起步逐次翻倍封顶
                        // 30s——宿主 UI 线程卡住时每次尝试都要等满 1.5s 超时，
                        // 不能每轮都拖线程），期间落 ROT 家族兜底
                        natom_fail_hwnd = view;
                        natom_retry_ms = now_ms + natom_backoff_ms;
                        natom_backoff_ms = std::min<unsigned long long>(
                            natom_backoff_ms * 2, 30000);
                    }
                }
                if (view && natom_win) {
                    std::string txt;
                    ComRead r = nativeom_read(natom_win, txt);
                    if (r == ComRead::OK) {
                        publish(txt, view);
                    } else if (r == ComRead::DEAD) {
                        natom_win->Release();
                        natom_win = nullptr;
                        natom_hwnd = nullptr;
                    }
                    // NO_DOC（光标在文档头 / 视图暂无可用文档对象）→ 落 ROT
                    // 家族兜底；非 OK 限频留痕（10s：光标停在文档头属常态）
                    if (r != ComRead::OK && now_ms >= natom_log_ms) {
                        natom_log_ms = now_ms + 10000;
                        log_msg("ctx probe: com window-bound read r=%d len=%zu",
                                (int)r, txt.size());
                    }
                }

                // ② ROT 家族兜底（焦点不在文档视图 / 宿主不支持 NATIVEOM /
                // 演示组件）。读序按前台进程身份：身份明确 → 只读本家——
                // 另一家的对象不可能属于前台窗口，直接跳过（PowerPoint 与
                // WPS 演示的「演示文稿1」同名串档由此根除）；身份未知 →
                // 先 WPS（沿用历史读序：WPS 统一标签页前台类名恒 OpusApp，
                // 每轮按「前台类型对位优先、另一组件兜底」读，由读链标题/
                // 视图校验裁决哪个组件的活动文档才是当前光标处）后微软
                //（严格身份确认）。
                if (!published) {
                    int fams[2];
                    int nfams;
                    if (vendor == Vendor::MS) {
                        fams[0] = FAM_MS;
                        nfams = 1;
                    } else if (vendor == Vendor::WPS) {
                        fams[0] = FAM_WPS;
                        nfams = 1;
                    } else {
                        fams[0] = FAM_WPS;
                        fams[1] = FAM_MS;
                        nfams = 2;
                    }
                    const int order[2] = {
                        fg == OfficeKind::PPT ? COMP_PPT : COMP_WRITER,
                        fg == OfficeKind::PPT ? COMP_WRITER : COMP_PPT};
                    for (int fi = 0; fi < nfams && !published; fi++) {
                        const int f = fams[fi];
                        const bool strict = (f == FAM_MS);
                        RotApp & W = apps[f][COMP_WRITER];
                        // 文字附着先行：ActiveWindow.Hwnd 的视图窗口判定是
                        // 活动标签主信号（无文字文档时 UNKNOWN 回落名字校验）
                        if (W.has && !W.app && now_ms >= W.retry_ms)
                            rot_attach(W);
                        TabActive wta = writer_tab_active(W.app);
                        if (wta == TabActive::NO && W.app && !strict) {
                            // 跨进程标签切换重附（2026-09-11 四轮真机定案）：
                            // 新建文档/演示标签各起新 wps.exe、各持帧窗口，仅
                            // 活动标签所属进程的帧可见——旧附着实例的视图
                            // root≠前台恒 NO。实测 GetActiveObject 返回最新
                            // 激活实例（跟随活动标签切换），重附一次即取到
                            // 活动实例，仍 NO 才真非活动（表格标签/他应用
                            // 前台）。GetActiveObject 微秒级，每轮至多重附一次。
                            W.app->Release();
                            W.app = nullptr;
                            rot_attach(W);
                            wta = writer_tab_active(W.app);
                        }
                        for (int ci = 0; ci < 2 && !published; ci++) {
                            const int c = order[ci];
                            RotApp & A = apps[f][c];
                            if (!A.has) continue;
                            if (!A.app) {
                                if (now_ms < A.retry_ms) continue;
                                if (!rot_attach(A)) continue;
                                if (c == COMP_WRITER)
                                    wta = writer_tab_active(A.app);
                            }
                            if (strict) {
                                // 微软家族严格身份：应用目录 == 前台进程目录
                                //（防 WPS 兼容模式把 Word CLSID 注册成自家
                                // 服务器）；文字另认「活动窗口根 == 前台」硬判据
                                bool ok = path_is_fg_dir(A.path, img) ||
                                          (c == COMP_WRITER &&
                                           wta == TabActive::YES);
                                if (!ok) continue;
                            }
                            std::string txt;
                            ComRead r = c == COMP_PPT
                                            ? ppt_read_chain(A.app, txt, wta)
                                            : com_read_chain(A.app, txt, wta);
                            if (r == ComRead::OK) {
                                publish(txt, nullptr);
                            } else if (r == ComRead::DEAD) {
                                rot_release(A);  // 宿主退出：下轮懒重附
                            }
                            // NO_DOC（文档全关/演示非文本编辑态）与 TAB_IDLE
                            //（活动标签非本组件）：保留附着，试另一组件
                        }
                    }
                    if (!published) {
                        std::lock_guard<std::mutex> lk(g_mu);
                        g_com_text.clear();
                        g_com_stamp = 0;
                        g_com_title.clear();
                        g_com_ctrl = nullptr;
                    }
                }
                bool any_attached = (natom_win != nullptr);
                for (auto & fam : apps)
                    for (auto & a : fam) any_attached = any_attached || a.app;
                com_pending = !any_attached;
            }
        }

        // Edit/RichEdit 快通道 + UIA：先直读前台焦点 Edit/RichEdit（系统封送
        // 三条消息 ~1ms，无 COM/无障碍依赖；经典 Win32 编辑框、记事本等），
        // 命中即不再走 UIA（同一焦点元素重复读，且快通道读到的是控件真文）；
        // 未命中再 UIA 读当前焦点元素（不限前台是谁——消费时校验进程一致）。
        // 打字活跃期（最近 3s 内有 kick）暂停周期读：动态内容应用（终端
        // 状态行时间戳等）的周期刷新令快照文本抖动 → prepare/score 双双
        // 失配 + 推理锁竞争（真机实测 150-215ms 长尾，2026-09-11）；
        // kick 读已覆盖上屏后的更新需求，打字期间快照保持稳定。
        if (woken_by_kick ||
            GetTickCount64() - g_last_kick_ms.load() > 3000) {
            std::string txt;
            DWORD pid = 0;
            const char * ch = nullptr;
            unsigned long long stamp = GetTickCount64();
            ctxedit::Result er;
            if (ctxedit::read(er)) {
                ch = "edit";
                txt = er.text;
                pid = er.pid;
                std::lock_guard<std::mutex> lk(g_mu);
                g_ed_text = txt;
                g_ed_stamp = stamp;
                g_ed_pid = pid;
                g_ed_ctrl = er.ctrl;   // 消费端字段级指纹：焦点换控件即拒旧
                g_uia_text.clear();
                g_uia_stamp = 0;
                g_uia_pid = 0;
                g_uia_title.clear();
                if (!logged_edit) {
                    log_msg("ctx probe: edit fast channel hit (pid=%lu)",
                            (unsigned long)pid);
                    logged_edit = true;
                }
            } else if (uia_ok && uia_read(uia, txt, pid)) {
                ch = "uia";
                wchar_t ut[256] = {0};
                HWND ufh = GetForegroundWindow();
                if (ufh) GetWindowTextW(ufh, ut, 256);
                std::lock_guard<std::mutex> lk(g_mu);
                g_uia_text = txt;
                g_uia_stamp = stamp;
                g_uia_pid = pid;
                g_uia_title = ut;  // 消费端指纹：同进程多窗/标签切换即变
                g_ed_text.clear();
                g_ed_stamp = 0;
                g_ed_pid = 0;
                g_ed_ctrl = nullptr;
            } else {
                std::lock_guard<std::mutex> lk(g_mu);
                g_uia_text.clear();
                g_uia_stamp = 0;
                g_uia_pid = 0;
                g_uia_title.clear();
                g_ed_text.clear();
                g_ed_stamp = 0;
                g_ed_pid = 0;
                g_ed_ctrl = nullptr;
            }
            if (ch) {
                // 快照刷新后预解码（commit kick 带 1）：与 pick 采信同门——
                // 证据链判慢半拍的快照不预热
                if (take_prep_after_publish()) {
                    bool ev_ok;
                    {
                        std::lock_guard<std::mutex> lk(g_mu);
                        ev_ok = g_ev.check(txt, stamp) != ctxev::STALE;
                    }
                    if (ev_ok) prepare_from_published_text(txt);
                }
            }
        }
    }
}

static void ensure_started() {
    bool expect = false;
    if (g_started.compare_exchange_strong(expect, true))
        std::thread(thread_proc).detach();
}
static void kick() {
    g_last_kick_ms.store(GetTickCount64());
    g_kick.store(true);
    g_cv.notify_all();
}

// 任何"光标前文本可能变了"的已知信号（编辑键/点击，2026-09-12 信号层
// 统一）：成对执行 (a) 快照失效 (b) kick 延迟重读。失效保证 50ms 读回
// 窗口内旧快照不冒充（pick 拒用 → lua 落历史）；kick 保证应用处理完编辑
// 后读到新真文。缺失效则读早竞态冒充，缺 kick 则退格后首词无上文。
// 点击候选窗选词场景：click 信号废掉 commit kick 刚刷新的正确快照，
// 但随后的 kick 读回同样正确的文本（点击已处理完、含新上屏词），自愈。
static void edit_reset() {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        g_com_text.clear();
        g_com_stamp = 0;
        g_com_title.clear();
        g_com_ctrl = nullptr;
        g_ed_text.clear();
        g_ed_stamp = 0;
        g_ed_pid = 0;
        g_ed_ctrl = nullptr;
        g_uia_text.clear();
        g_uia_stamp = 0;
        g_uia_pid = 0;
        g_uia_title.clear();
        // 证据链与 lua reset_history 同步清空（编辑键/点击分支两者成对调用）
        g_ev.clear();
    }
    kick();
}

// 证据链拒用日志（限频 2s：pick 每键调用，持续不一致时不刷屏）
static void evidence_reject_log(const char * ch, unsigned long long now) {
    if (now - g_ev_log_ms < 2000) return;
    g_ev_log_ms = now;
    log_msg("ctx: evidence reject ch=%s (snapshot lacks committed tail, "
            "fall back to history)", ch);
}

// lua 调用线程消费：四层上文的前三层判定（历史兜底由 lua 侧完成）。
// 返回 true 时 text/src 有效（src = "edit" | "com" | "uia"）。
// 次序：Edit 快通道（焦点控件指纹）→ COM（前台 Office：标题指纹 + 窗口
// 绑定快照的视图指纹）→ UIA。任一通道通过自身指纹后还要过证据链一致性
// 门；被拒则继续看下一通道。
static bool pick(std::string & text, const char *& src) {
    unsigned long long now = GetTickCount64();
    const char * rejected = nullptr;
    // Edit/RichEdit 快通道：焦点控件仍是快照来源控件（字段级指纹——同窗
    // Tab 换字段、切窗即刻失效，pid/标题指纹做不到）+ 新鲜 + 进程一致
    {
        HWND ctrl = ctxedit::focused_control();
        DWORD fgpid = foreground_pid();
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_ed_stamp && now - g_ed_stamp <= 2500 && !g_ed_text.empty() &&
            g_ed_ctrl && g_ed_ctrl == ctrl && g_ed_pid == fgpid) {
            if (g_ev.check(g_ed_text, g_ed_stamp) != ctxev::STALE) {
                text = g_ed_text;
                src = "edit";
                return true;
            }
            rejected = "edit";
        }
    }
    if (foreground_office() != OfficeKind::NONE) {
        // 标题指纹：发布后前台标题变了（WPS 切标签/切窗即换标题）→ 旧快照
        // 属于旧标签，拒用——挡住 ≤2s 轮询间隙的串档（commit kick 会立刻
        // 换上新标签文本）。任一侧标题取不到 → 保守放行。
        // 视图指纹（窗口绑定快照）：焦点文档视图已不是快照来源视图 → 拒旧
        wchar_t t[256] = {0};
        HWND fh = GetForegroundWindow();
        bool title_ok =
            (!fh || GetWindowTextW(fh, t, 256) <= 0);
        HWND ctrl = ctxedit::focused_control();
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_com_stamp && now - g_com_stamp <= 2500 && !g_com_text.empty() &&
            (!g_com_ctrl || g_com_ctrl == ctrl) &&
            (title_ok || g_com_title.empty() || g_com_title == t)) {
            if (g_ev.check(g_com_text, g_com_stamp) != ctxev::STALE) {
                text = g_com_text;
                src = "com";
                return true;
            }
            rejected = "com";
        }
    }
    {
        // UIA 快照：新鲜 && 前台进程 == 快照来源进程（防切窗残留文本误用）
        // + 标题指纹（2026-09-12）：pid 校验挡不住同进程多窗/多标签（Chrome
        // 双窗、Win11 记事本标签同 pid）——发布后标题变 = 已切窗/标签 →
        // 拒用，与 COM 同款；任一侧取不到标题 → 保守放行
        DWORD fg = foreground_pid();
        wchar_t t[256] = {0};
        HWND fh = GetForegroundWindow();
        bool title_ok = (!fh || GetWindowTextW(fh, t, 256) <= 0);
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_uia_stamp && now - g_uia_stamp <= 2500 && !g_uia_text.empty() &&
            g_uia_pid != 0 && g_uia_pid == fg &&
            (title_ok || g_uia_title.empty() || g_uia_title == t)) {
            if (g_ev.check(g_uia_text, g_uia_stamp) != ctxev::STALE) {
                text = g_uia_text;
                src = "uia";
                return true;
            }
            if (!rejected) rejected = "uia";
        }
    }
    if (rejected) evidence_reject_log(rejected, now);
    return false;
}

}  // namespace ctxlink


// ============================================================
// 异步模型加载
// ============================================================
static void load_model_async() {
    if (g_loaded.load() || g_loading.load()) return;
    g_loading.store(true);

    std::thread([]() {
#ifdef _WIN32
        // 加载期让渡 CPU（2026-09-04，与源码版同步）：模型读取+反量化+预热
        // 吃满 CPU/IO，会拖挂并发启动的进程（源码版实测 QQ 音乐等 CEF 应用
        // 秒级挂起）；warmup 前恢复 NORMAL——llama 的 decode worker 靠条件
        // 变量协同，低优先级下会被 NORMAL 线程饿死，卡在 warmup 不返回
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
#endif
        log_msg("loading model: %s", g_model_path.c_str());

        llama_backend_init();

        llama_model_params mparams = llama_model_default_params();
        // 锁页（2026-11-28 P1）：mmap + VirtualLock 常驻物理内存，消久闲后
        // 页被逐出的首键尖峰（代价：常驻 +~0.4GB）；锁失败 llama 内部告警、
        // 按普通 mmap 行为继续。A/B：RIME_LLM_MLOCK=0 回纯 mmap。
        {
            const char *mlk = getenv("RIME_LLM_MLOCK");
            mparams.load_mode = (mlk && mlk[0] == '0')
                                    ? LLAMA_LOAD_MODE_MMAP
                                    : LLAMA_LOAD_MODE_MMAP_MLOCK;
        }

        g_model = llama_model_load_from_file(g_model_path.c_str(), mparams);
        if (!g_model) {
            log_msg("ERROR: failed to load model");
            g_loading.store(false);
            return;
        }
        g_vocab = llama_model_get_vocab(g_model);
        // 2026-12-02: 12L 词表（36,864 词级 piece）→ 贪心分词；其它模型走 SPM
        g_tok_greedy = (llama_vocab_n_tokens(g_vocab) == 36864);
        g_pieces.clear();
        if (g_tok_greedy) {
            const int vs = llama_vocab_n_tokens(g_vocab);
            for (int i = 0; i < vs; i++) {
                const char *t = llama_vocab_get_text(g_vocab, i);
                if (t && *t) g_pieces.emplace(t, i);
            }
            log_msg("tokenizer: greedy pieces=%zu", g_pieces.size());
        }

        int n_thr = g_n_threads;

        llama_context_params cparams = llama_context_default_params();
        // 单 context（2026-12-04 Step A，与源码版同构）：CE 与 beam 共用此池
        // ——n_ctx 4096 / n_seq_max 256 取 beam 原参数。CE 的 seq 全在
        // [0..63] 分区（ctx seq 0 / worker 1..62 / 整句基座 63），beam 分区
        // [64..255]；两池合一省 ~98MB KV。g_n_ctx/g_n_seq_max 保留为 CE
        // 分区内的行为参数，不再是 context 参数。
        // 2026-12-14 与源码版同步：seq 池默认 768（一次性全句 b10 在 256
        // 池会耗尽丢假设；mirror LLAMA_MAX_SEQ 已抬 1024，kv_unified 下
        // KV 只随 n_ctx 走，加 seq 只增元数据）。env RIME_LLM_SEQ_MAX
        // [256,1024] 覆盖——须与 llm_beam.cc kMaxSeqs_rt 同值。
        cparams.n_ctx           = 4096;
        cparams.n_threads       = n_thr;
        cparams.n_threads_batch = n_thr;
        {
            const char *sq = getenv("RIME_LLM_SEQ_MAX");
            int n = (sq && *sq) ? atoi(sq) : 768;
            if (n < 256) n = 256;
            if (n > 1024) n = 1024;
            cparams.n_seq_max   = n;
        }
        // KV 统一池（2026-11-28）：llama 默认 kv_unified=false 把多 seq 批
        // 逐序列拆成独立 ubatch，每行独立付一遍全部权重（实测 marginal
        // 9.1ms/行）；unified 后 6.2ms/行（5 线程）、4.5ms/行（8 线程），
        // 且 KV 分配从 n_seq_max×n_ctx（20×512 ≈ 1.14GB）降到 1×n_ctx
        // （≈58MB）。本机限频下算力受限是根源（gemm 行数效率：1 行
        // 75 → 6 行 180 → 20 行 333 GFLOPS）。CE 位级一致性已验
        // （prof_s2 --ce-check：42 候选 × split/unified × 5/8 线程
        // Δ=0、排序零翻转、prep 重复零漂移）。A/B：RIME_LLM_KV_UNIFIED=0
        // 回分裂式。
        {
            const char *kvu = getenv("RIME_LLM_KV_UNIFIED");
            cparams.kv_unified = !(kvu && kvu[0] == '0');
        }

        g_ctx = llama_init_from_model(g_model, cparams);
        if (!g_ctx) {
            log_msg("ERROR: failed to create context");
            llama_model_free(g_model);
            g_model = nullptr;
            g_loading.store(false);
            return;
        }

#ifdef _WIN32
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
#endif

        // warmup（2026-12-02：12L 词表不能走 llama_tokenize——该 GGUF 的
        // tokenizer 元数据是占位 "llama"，llama_tokenize 会崩（实测 0xc0000005）；
        // 贪心模式改用「。」的真实 token id 预热，SPM 模式行为不变）
        {
            std::lock_guard<std::mutex> lock(g_mutex);
            llama_memory_clear(llama_get_memory(g_ctx), false);
            std::vector<llama_token> wt;
            if (g_tok_greedy) {
                wt = tokenize("。");
            } else {
                llama_token tokens[4];
                int n_tokens = llama_tokenize(g_vocab, "\n", 1, tokens, 4,
                                              true, true);
                if (n_tokens > 0) wt.assign(tokens, tokens + n_tokens);
            }
            if (!wt.empty()) {
                llama_batch batch = llama_batch_get_one(wt.data(),
                                                        (int)wt.size());
                llama_set_logits_ids(g_ctx, nullptr, 0);
                llama_set_ce_lse(g_ctx, false);
                llama_decode(g_ctx, batch);
            }
        }

        // 统一整句 beam：接收共享 context 与全局锁（2026-12-04 单 context
        // 合并，beam 分区 seq [64..255]），并预建词表/读音 trie；词表不符
        // （非 12L）自动停用。放在 g_loaded 之前——否则 Lua 侧 is_ready 已
        // 为真而 beam 尚未就绪，首键回退原生句。Init 内部自取 g_mutex
        //（此处不得持有）。
        rime_llm_beam::Beam::Instance().Init(g_model, g_vocab, n_thr,
                                             g_ctx, &g_mutex);
        g_loaded.store(true);
        g_loading.store(false);
        reset_prefix_state();
        log_msg("model ready (n_ctx=%d threads=%d)", g_n_ctx, n_thr);
    }).detach();
}

// 词典读音推导换表状态（定义随 lua_dict_lex；unload 先用）：
// 已换表来源 dict_path（空 = 编译期基准表）
static std::mutex g_lex_mu;
static std::string g_lex_applied;

// 卸载模型（model_path 变更时由 lua_newindex 调用，2026-09-01）：旧模型
// 驻留内存会让新路径被无视——卸载后下一次 prepare/score 懒加载新路径。
// 与源码版 llm_filter.cc 的 unload_model 同构（等待在途加载 + 锁内释放）。

static void unload_model() {
    while (g_loading.load())
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_loaded.load() || g_model || g_ctx) {
        // beam context 必须先于 model 释放
        rime_llm_beam::Beam::Instance().Shutdown();
        if (g_ctx) { llama_free(g_ctx); g_ctx = nullptr; }
        if (g_model) { llama_model_free(g_model); g_model = nullptr; }
        g_vocab = nullptr;
        g_tok_greedy = false;
        // 换表状态随 Beam 一起失效（新 Beam = 编译期基准表）
        { std::lock_guard<std::mutex> lk(g_lex_mu); g_lex_applied.clear(); }
        g_pieces.clear();
        g_loaded.store(false);
        g_prep_ready = false;
        g_prep_ctx.clear();
        g_prep_logits.clear();
        reset_prefix_state();
        log_msg("model unloaded (model_path changed)");
    }
}

// ============================================================
// 分词
// ============================================================
// 2026-12-02: Chime 12L 的词表是 36,864 词级 piece，SNLM 用贪心最长匹配
// （≤6 字、跳过空白、unk=1）——llama_tokenize 的 SPM 路径复现不了。
// 判据 = 词表大小 36,864（模型数据自决，不新增配置项/不改 GUI）。
static std::vector<std::string> utf8_chars(const char * s) {
    std::vector<std::string> out;
    for (size_t i = 0; s[i];) {
        unsigned char c = (unsigned char)s[i];
        int n = 1;
        if ((c & 0xE0) == 0xC0) n = 2;
        else if ((c & 0xF0) == 0xE0) n = 3;
        else if ((c & 0xF8) == 0xF0) n = 4;
        if (i + n > strlen(s)) n = 1;
        out.push_back(std::string(s + i, n));
        i += n;
    }
    return out;
}

static std::vector<llama_token> greedy_tokenize(const char * text) {
    std::vector<llama_token> ids;
    std::vector<std::string> ch = utf8_chars(text);
    size_t i = 0;
    while (i < ch.size()) {
        const std::string & c = ch[i];
        if (c == " " || c == "\t" || c == "\n" || c == "\r") { i++; continue; }
        size_t max_span = std::min<size_t>(6, ch.size() - i);
        bool hit = false;
        for (size_t span = max_span; span >= 1; span--) {
            std::string piece;
            for (size_t k = 0; k < span; k++) piece += ch[i + k];
            auto it = g_pieces.find(piece);
            if (it != g_pieces.end()) {
                ids.push_back(it->second);
                i += span;
                hit = true;
                break;
            }
        }
        if (!hit) { ids.push_back(1); i++; }  // Chime unk = 1
    }
    return ids;
}

static std::vector<llama_token> tokenize(const char * text) {
    // 模型未就绪（加载中 / 加载失败）绝不能进 llama_tokenize：g_vocab 为空 →
    // 0xC0000005。2026-12-18 沙箱实测：字词模式首个码型命中的键上
    // llm.tok_ids 先于模型加载完成被调用（pcall 拦不住原生访问违例）→
    // 宿主进程直接崩溃。返回空序列，lua 侧按"无 token 信息"回退（不判
    // 免费候选），模型就绪后的键自然恢复。
    if (!g_vocab) return std::vector<llama_token>();
    if (g_tok_greedy) return greedy_tokenize(text);
    std::vector<llama_token> toks(128);
    int n = llama_tokenize(g_vocab, text, (int)strlen(text),
                            toks.data(), (int)toks.size(), true, true);
    // llama_tokenize API 约定：buffer 不足时返回负值，-n 为所需 token 数。
    // 首次调用带 128 上限，超长文本（如整段上文）会返回负 → resize 后重试。
    if (n < 0) {
        toks.resize(-n);
        n = llama_tokenize(g_vocab, text, (int)strlen(text),
                           toks.data(), (int)toks.size(), true, true);
    }
    toks.resize(std::max(0, n));
    return toks;
}

// 推理用上文尾部文本（2026-11-12 调试窗口协议 v4，灰显用）：截尾保留的
// ids 逐 token 拼 piece —— 字节级 BPE 的各 token piece 恰好等于原文中
// 连续字节段，拼接 = 精确尾部（真实 token 边界，非字符数估算）；
// 未截尾（全文 ≤ max_ctx）时推理用全文。token 不足 min_tokens → 空
//（无推理）。

static std::string tokens_piece(const std::vector<llama_token> & ids) {
    std::string s;
    char buf[256];
    for (auto id : ids) {
        int n = llama_token_to_piece(g_vocab, id, buf, sizeof(buf), 0, true);
        if (n > 0) s.append(buf, n);
    }
    return s;
}

// ============================================================
// 增量上文前缀（2026-12-02，cap=32）：窗口 = 锚（末 max_ctx token）+ 提交追加。
// 提交后只 decode 新词（候选 seq 已有的 KV 直接续上）；超过 cap 才重置回末
// max_ctx（这一次重置在提交后由 plan_commit 后台做掉，不落在下一键路径上）。
// 状态只由“应用上文”驱动：增长（提交）/ 回退（退格：共同 token 前缀复用，
// 见 ensure_ctx_kv 的 shrink 分支）/ 重锚（光标移动、外部编辑、来源切换）。
// ============================================================
static constexpr int kCtxCap = llm_ctx::kCapTokens;
static std::mutex g_win_mu;
static std::string g_win_app;               // 上次的应用上文（lua 已去空白）
static std::vector<llama_token> g_win_ids;  // 窗口 ids（不含组合区已确认前缀）

// 应用上文去空白（与 lua 的 context 口径一致：commit_notifier 的提交文本可能
// 带空格，plan_commit 必须先归一化才能与 g_win_app 续接）。
static std::string strip_ws(const char * s) {
    std::string t;
    if (!s) return t;
    for (const char *p = s; *p; ++p)
        if (*p != ' ' && *p != '\t' && *p != '\n' && *p != '\r')
            t.push_back(*p);
    return t;
}

static void win_reanchor_locked(const std::string & app) {
    g_win_ids = tokenize(app.c_str());
    if ((int)g_win_ids.size() > g_max_ctx_tokens)
        g_win_ids.erase(g_win_ids.begin(), g_win_ids.end() - g_max_ctx_tokens);
}

// 推进前缀状态并返回窗口 ids（不含组合区已确认前缀；不含「。」锚）。
static std::vector<llama_token> win_ids_for(const std::string & app) {
    std::lock_guard<std::mutex> lk(g_win_mu);
    if (app == g_win_app) return g_win_ids;
    const bool dbg = getenv("RIME_LLM_CTX_DBG") != nullptr;
    if (dbg && !g_win_app.empty()) {
        size_t k = 0;
        while (k < app.size() && k < g_win_app.size() &&
               app[k] == g_win_app[k]) k++;
        log_msg("win: mismatch at %d app=%d prev=%d", (int)k, (int)app.size(),
                (int)g_win_app.size());
    }
    if (llm_ctx::is_growth(g_win_app, app)) {
        // 增长（提交）：只 tokenize 新增文本，窗口 KV 原样保留
        auto d = tokenize(app.substr(g_win_app.size()).c_str());
        g_win_ids.insert(g_win_ids.end(), d.begin(), d.end());
        if (dbg) log_msg("win: grow +%d -> %d", (int)d.size(),
                         (int)g_win_ids.size());
    } else if (llm_ctx::is_shrink(g_win_app, app)) {
        // 回退（退格）：新文本是旧文本的前缀。窗口只含末 |win| 个 token，
        // 与旧窗口取共同前缀——通常正好是旧窗口去掉被删词，0 decode。
        auto t = tokenize(app.c_str());
        if (t.size() > g_win_ids.size())
            t.erase(t.begin(), t.end() - g_win_ids.size());
        size_t c = 0;
        while (c < t.size() && c < g_win_ids.size() &&
               g_win_ids[c] == t[c]) c++;
        if (c == 0) {
            win_reanchor_locked(app);
        } else {
            g_win_ids.resize(c);
            g_win_ids.insert(g_win_ids.end(), t.begin() + c, t.end());
        }
        if (dbg) log_msg("win: shrink common=%d -> %d", (int)c,
                         (int)g_win_ids.size());
    } else {
        win_reanchor_locked(app);  // 光标移动 / 外部编辑 / 来源切换
        if (dbg) log_msg("win: reanchor app_len=%d -> %d", (int)app.size(),
                         (int)g_win_ids.size());
    }
    g_win_app = app;
    if ((int)g_win_ids.size() > kCtxCap &&
        (int)g_win_ids.size() > g_max_ctx_tokens) {
        // 跨 cap：重置到末 max_ctx（这就是下一窗的锚）
        g_win_ids.erase(g_win_ids.begin(), g_win_ids.end() - g_max_ctx_tokens);
    }
    return g_win_ids;
}

static void reset_prefix_state() {
    std::lock_guard<std::mutex> lk(g_win_mu);
    g_win_app.clear();
    g_win_ids.clear();
}

// 候选词 token 边界段显（2026-11-21 调试窗口协议 v7，"词"列；源码版
// llm_filter.cc 同款实现）：逐 token 拼 piece，每个 token 结束时若已拼出
// 完整 UTF-8 字符则封一段——分隔符只落在 token 边界 ∩ 字符边界：单 token
// 含多字不劈（标志/测试 在 Qwen3-0.6B 为单 token → 原样显示），一个字由
// 2 token 拼成 → 合并成一段（不劈字），多 token 词按真实边界分段
//（错事=[错][事] → 错/事，cmak=[cm][ak] → cm/ak）。段间 '/'。
// 拼接结果 = 原词文本（字节级 BPE 的 piece 拼接恰好还原原文）。
// ⚠ 字符完整性判定（2026-11-21 踩坑修正）：UTF-8 多字节字符**以续字节
// 结尾**（错 = E9 94 99，末字节 0x99 是续字节）——"末字节非续字节"判定
// 是反的，会让 CJK 永不封段、整词并一段（曾据此误报 错事/标志 等全为
// 单 token；评分路径 ce2 有值才暴露）。正确做法 = 用 lead 字节推断期望
// 长度、数续字节凑齐才算完整。
static std::string token_seg_display(const std::vector<llama_token> & ids) {
    std::string out, cur;
    char buf[256];
    int remain = 0;  // 当前字符还差的续字节数（0 = 处于字符边界）
    for (auto id : ids) {
        // 特殊词面守卫（2026-12-05 真机 <unk> 词列根因，源码版同款）：unk/
        // 控制/自定义 token 的 piece = 词面名（字面 "<unk>" 等，special=true
        // 原样拷 token_text），不是候选文本的还原——生僻字/扩展区字不在
        // Chime 词表 → tokenize 记 unk id → 词列显示 <unk> 而真菜单显示
        // 真字。任何一枚出现 → 整段段显作废（返回空串 → 查看器回落显示
        // 原词）。
        if (g_vocab && (llama_vocab_get_attr(g_vocab, id) &
                        (LLAMA_TOKEN_ATTR_UNKNOWN | LLAMA_TOKEN_ATTR_CONTROL |
                         LLAMA_TOKEN_ATTR_USER_DEFINED)))
            return std::string();
        int n = llama_token_to_piece(g_vocab, id, buf, sizeof(buf), 0, true);
        // 词面名直查（2026-12-05 真机复验补，源码版同款）：Chime GGUF 的
        // unk（id 1）属性位没标（UNKNOWN/CONTROL 都不在 → attr 守卫漏过），
        // token_to_piece 照样吐字面 "<unk>"——按词面直查兜底。
        if (n >= 5 && memcmp(buf, "<unk>", 5) == 0)
            return std::string();
        for (int k = 0; k < n; k++) {
            unsigned char b = (unsigned char)buf[k];
            cur += (char)b;
            if (remain > 0) {
                remain--;
            } else if (b < 0x80) {
                // ASCII：自身即完整字符，remain 保持 0
            } else if ((b & 0xE0) == 0xC0) {
                remain = 1;   // 2 字节字符（还差 1 续字节）
            } else if ((b & 0xF0) == 0xE0) {
                remain = 2;   // 3 字节字符（CJK 常态）
            } else {
                remain = 3;   // 4 字节字符（扩展区）
            }
        }
        if (remain == 0 && !cur.empty()) {  // token 结束且字符完整 → 封段
            if (!out.empty()) out += '/';
            out += cur;
            cur.clear();
        }
    }
    if (!cur.empty()) {  // 末段残字节（正常不可达）原样收尾，不丢字
        if (!out.empty()) out += '/';
        out += cur;
    }
    return out;
}

// ============================================================
// Softmax CE 辅助：-log(softmax(x)[target])
// 通用优化（2026-11-06，两版同步；不依赖特定指令集、不改评分语义）：
// ① 尾部跳过：与 max 相差 > kLseSkipNat 的项不做 exp——单项贡献
//    < e^-20 ≈ 2.1e-9，全词表（26 万封顶）总贡献 < 5.5e-4，即 lse 偏差
//    < 0.0006 nats，比候选间典型 CE 差（≥0.01）小一个数量级以上；
//    真实分布高度集中，跳过量通常 >90%（近乎均匀的病态分布退化为原速）。
// ② exp 用 float 版 expf（标量运算，无 SIMD 依赖），求和仍 double 累加。
// 实测（13900H 锁频）：单次全词表归一化 ~2ms → ~0.1ms；prep 命中路径
// 配合归一化量缓存（见 score_batch）CE1 段 ~0ms。
// ============================================================
static const float kLseSkipNat = 20.0f;  // 尾部跳过阈值（nats，误差界见上）

static double cross_entropy(const float * logits, int vs, int target_id) {
    float m = -1e30f;
    for (int k = 0; k < vs; k++) if (logits[k] > m) m = logits[k];
    const float cut = m - kLseSkipNat;
    double se = 0;
    for (int k = 0; k < vs; k++)
        if (logits[k] >= cut) se += expf(logits[k] - m);
    return -((double)(logits[target_id] - m) - log(se));
}

// 归一化 (max, logsumexp) 一次计算, 多目标 CE 共享复用:
// Step 1 所有候选对同一 ctx logits 打分, 原实现对每个候选重扫
// O(vocab) (5 候选取 5 次 -> 实测 CE1 段 ~6ms), 共享后一次扫描 + 查表
// (-> ~2ms)。2026-11-06 再叠加尾部跳过 + expf，且归一化量随 prep 状态
// 缓存——prep 命中路径完全免扫（CE1 段 ~0ms）。
static void logits_normalizer(const float * logits, int vs, float & m, double & lse) {
    m = -1e30f;
    for (int k = 0; k < vs; k++) if (logits[k] > m) m = logits[k];
    const float cut = m - kLseSkipNat;
    double se = 0;
    for (int k = 0; k < vs; k++)
        if (logits[k] >= cut) se += expf(logits[k] - m);
    lse = log(se);
}
static double ce_target(const float * logits, int target_id, float m, double lse) {
    return -((double)(logits[target_id] - m) - lse);
}

// 上文 + 组合区已确认前缀（2026-11-23 / 2026-12-02 增量）：应用上文经
// win_ids_for 维护（锚+追加，cap=32），组合区已确认前缀完整追加（确定 token，
// 不参与上文容量策略）。
// 统一上文规则（与源码版 ctx_ids_with_conf 同构）：上文字符 ≤1（含空）→
// 垫「。」（句首先验）；否则裸用。beam 与词 CE 同走此入口。
static std::vector<llama_token> ctx_ids_with_prefix(const char * context,
                                                    const char * prefix,
                                                    std::string * ctx_used = nullptr) {
    auto ids = win_ids_for(context ? context : "");
    if (prefix && *prefix) {
        auto pids = tokenize(prefix);
        if (!pids.empty()) ids.insert(ids.end(), pids.begin(), pids.end());
    }
    std::string piece = tokens_piece(ids);
    if (llm_ctx::should_anchor(utf8_chars(piece.c_str()).size())) {
        if (ctx_used) ctx_used->clear();
        return tokenize("。");
    }
    if (ctx_used) *ctx_used = std::move(piece);
    return ids;
}

// （2026-11-28 P0-2 第 2 段注：CE 后处理已改走镜像 ggml CE_LSE op 的图内
//  标量抽取——llama_get_ce_lse，宿主扫描与并行池双双退役，数值逐位不变。）

// ctx KV 就绪（调用方持 g_mutex）：返回 ctx 末位 logits（指向 g_prep_logits）
// 与归一化量；失败返回 nullptr。四条路径（2026-12-02 增第 ④ 条）：
//   ① prep 完全命中（ctx 相同）→ 零成本
//   ② 前缀延伸（新 ctx = 旧 prep ctx + 新增 token）→ 只 decode 增量：
//      提交/确认前缀后上文部分的 KV 原样保留（§11.8 协同）
//   ③ 否则全量重建（memory_clear + decode）
//   ④ 收缩/尾部替换（退格、改词）：保留共同 token 前缀的 KV，只 decode 尾部
//      ——因果模型每个 token 的 K/V 只依赖它之前的 token，截尾精确可复用
//（③ 只在新 ctx 与旧 KV 没有任何共同前缀时发生）
static const float * ensure_ctx_kv(const std::vector<llama_token> & ctx_ids,
                                   int vs, float & m, double & lse) {
    if (g_prep_ready && ctx_ids == g_prep_ctx && g_seq0_gen == g_prep_gen) {
        m = g_prep_m;
        lse = g_prep_lse;
        return g_prep_logits.data();
    }
    const int ctx_len = (int)ctx_ids.size();
    int from = 0;
    int mode = 0;  // 0=全量 1=延伸 2=收缩/尾部替换
    if (g_prep_ready && g_seq0_gen == g_prep_gen) {
        const int old_len = (int)g_prep_ctx.size();
        const int mlen = (std::min)(ctx_len, old_len);
        int c = 0;
        while (c < mlen && ctx_ids[c] == g_prep_ctx[c]) c++;
        if (c == old_len && ctx_len > c) {
            mode = 1;
            from = c;
        } else if (c > 0 && c < old_len) {
            mode = 2;
            from = c;
            // 纯收缩（新 ctx 恰是旧 ctx 的前缀）：保留 [0,c) 的 KV 即可，但
            // prep_logits 是旧末位的，末位 logits 必须重算 → 从 c-1 起 decode
            if (ctx_len == c) from = c - 1;
        }
    }
    auto * mem = llama_get_memory(g_ctx);
    if (mode == 0) {
        // 单 context 分区安全（2026-12-04 Step A，与源码版同构）：绝不清
        // 整池——beam 分区 [64..255] 的 KV 必须存活（beam 增量状态缓存按
        // KV 有效假设复用，整池 clear 会静默产出垃圾）。只清 CE 分区
        // [0..63]：seq 0 由下方全量重 decode；worker 残留防御性清除；整句
        // clear；seq 63 基座路径已退役。
        llama_memory_seq_rm(mem, 0, -1, -1);
        for (int sid = 1; sid < llm_ctx::kCeSeqEnd; sid++)
            llama_memory_seq_rm(mem, (llama_seq_id)sid, -1, -1);
    } else if (mode == 2) {
        llama_memory_seq_rm(mem, 0, (llama_pos)from, -1);
    }
    // 增量/收缩是主路径（提交/退格），只在这里留痕（全量不打，免日志膨胀）
    if (mode != 0)
        log_msg("ctx_kv: %s from=%d ctx=%d prep=%d gen=%ld",
                mode == 1 ? "extend" : "shrink", from, ctx_len,
                (int)g_prep_ctx.size(), g_seq0_gen);
    llama_batch b = llama_batch_init(ctx_len - from, 0, 1);
    int row = 0;
    for (int j = from; j < ctx_len; j++, row++) {
        b.token[row] = ctx_ids[j];
        b.pos[row] = j;
        b.n_seq_id[row] = 1;
        b.seq_id[row][0] = 0;
        b.logits[row] = (j + 1 == ctx_len) ? 1 : 0;
    }
    b.n_tokens = row;
    llama_set_logits_ids(g_ctx, nullptr, 0);
    llama_set_ce_lse(g_ctx, false);  // ctx 预填只用 logits（宿主 normalizer）
    bool ok = llama_decode(g_ctx, b) == 0;
    llama_batch_free(b);
    if (!ok) {
        if (mode != 0) {
            // 增量/收缩失败（KV 耗尽等）：置无效并回退全量重建一次（递归深度 1）
            g_prep_ready = false;
            return ensure_ctx_kv(ctx_ids, vs, m, lse);
        }
        return nullptr;
    }
    g_seq0_gen++;
    const float * cl = llama_get_logits_ith(g_ctx, ctx_len - from - 1);
    if (!cl) return nullptr;
    g_prep_logits.assign(cl, cl + vs);
    g_prep_gen = g_seq0_gen;
    g_prep_ctx = ctx_ids;
    logits_normalizer(g_prep_logits.data(), vs, g_prep_m, g_prep_lse);
    g_prep_ready = true;
    m = g_prep_m;
    lse = g_prep_lse;
    return g_prep_logits.data();
}

// ============================================================
// 核心评分：ctx 仅 1 次 decode + KV copy + 多序列分层并行候选 decode
//
// Step 1: decode ctx → 保存 logits → 所有候选的第 1 个 token CE 从此计算
// Step 2: KV copy ctx → worker seq，并行 decode 候选首 token → 第 2 token CE
//         （2026-11-07 前缀去重：step2 行按首 token 去重，共享行上每个
//          候选读各自的 CE 目标——CE 数学不变，省重复行）
// Step 3: 次 token 并行 decode → 第 3 token CE
//         （step3 行按 (首token, 次token) 对去重；同首 token 的后续对
//          seq_cp 出新 seq 携带 [ctx, c0] KV）
//
// 原理：P(tok_i0|ctx) 对所有 i 共享同一个 ctx_last hidden state
//       多 token 候选每个 seq 仅 1 个新 token，SSM 跨序列干扰可忽略
//       ith = batch 数组索引（不是 logits 标记序号）
// ============================================================
// 返回 true = 评分完成（结果可发布）；false = 中途取消（异步评分器代次
// 变化——新 submit 覆盖 / cancel，结果整体丢弃）。中断检查点 = 拿锁后 /
// CE1 后(Step2 前) / Step2 后(Step3 前)：批 decode 单步 ~10-25ms，Step
// 粒度中断足够（2026-11-22 异步基建，两版同构）。同步调用（lua_score/
// 冒烟）传缺省 nullptr/0，恒走完。
// CE step1 合批交接（2026-12-05）：lua_beam_sentences 前把评分窗超集候选
// 文本的 step1 行搭 beam 首位置 decode；抓到的 (max,lse,logits) 按首
// token 索引打包，经 g_last_handed → AsyncTask 快照交给 worker——
// score_batch Step2 对命中的行零 decode 直接取 CE2（KV 已在该 seq 上，
// step3 照常续 decode），未命中行回退独立补 decode（数值口径 = 图内
// CE_LSE 同式，仅 ubatch 形状差的低位浮点漂移，融合序不受影响）。
struct HandedStep1 {
    bool valid = false;
    int ctx_len = 0;
    std::vector<llama_token> ctx_ids;   // 防御比对（不匹配整组弃用）
    std::vector<llama_token> toks;      // 去重首 token（下标 i 的 seq = i+1）
    std::vector<float> rmax;
    std::vector<double> rlse;
    std::vector<std::vector<float>> logits;
    int n_seq = 0;                      // 已占 worker seq 数（1..n_seq）
};

static bool score_batch(const std::vector<llama_token> & ctx_ids,
                         const std::vector<std::vector<llama_token>> & cands,
                         std::vector<double> & scores_out,
                         std::vector<std::array<double, 3>> * ce3_out = nullptr,
                         bool * prep_hit_out = nullptr,
                         const std::atomic<long> * cancel_gen = nullptr,
                         long my_gen = 0,
                         const std::vector<rime_llm_beam::Result::PathRow> *
                             beam_paths = nullptr,
                         const HandedStep1 * handed = nullptr) {
    scores_out.assign(cands.size(), -1e10);
    if (ce3_out)  // 三分量初值 NaN（缺 token / 失败位 → 调试端显示空）
        ce3_out->assign(cands.size(), {NAN, NAN, NAN});
    if (prep_hit_out) *prep_hit_out = false;
    int n_cands = (int)cands.size();
    if (n_cands == 0) return true;

    auto cancelled = [&]() {
        return cancel_gen &&
               cancel_gen->load(std::memory_order_relaxed) != my_gen;
    };

    auto t0 = std::chrono::high_resolution_clock::now();
    std::unique_lock<std::mutex> lock(g_mutex);
    // 拿锁后先查一次：等待锁期间任务可能已被覆盖（白跑整段 Step1）
    if (cancelled()) return false;
    auto t1 = std::chrono::high_resolution_clock::now();
    double wait_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();


    int ctx_len = (int)ctx_ids.size();
    int vs = llama_vocab_n_tokens(g_vocab);

    // 按 token 数分组
    // 免费行扩容（2026-12-05）：token 序列 = beam 终态路径**前缀**的候选，
    // CE 分量直接取 beam 导出值（beam 侧按 ce_target 同式折算），不进
    // decode 行计划。beam 与本函数的 ubatch 形状不同 → 数值低位浮点差
    // （KV 内容相同），融合序不受影响。字词模式 paths 空 = 原行为。
    std::vector<int> beam_hit(n_cands, -1);
    if (beam_paths) {
        for (int i = 0; i < n_cands; i++) {
            const auto & t = cands[i];
            if (t.empty()) continue;
            for (size_t p = 0; p < beam_paths->size(); p++) {
                const auto & pr = (*beam_paths)[p];
                if ((int)t.size() > (int)pr.tids.size()) continue;
                bool eq = true;
                for (size_t k = 0; k < t.size(); k++) {
                    if (pr.tids[k] != (int)t[k]) { eq = false; break; }
                }
                if (eq) { beam_hit[i] = (int)p; break; }
            }
        }
    }
    std::vector<int> idx2, idx3;
    for (int i = 0; i < n_cands; i++) {
        if (beam_hit[i] >= 0) continue;
        if (cands[i].size() >= 2) idx2.push_back(i);
        if (cands[i].size() >= 3) idx3.push_back(i);
    }
    int M = (int)idx2.size();
    int K = (int)idx3.size();

    // 检测预解码状态：ctx 完全匹配 且 seq0 未被其他 decode 覆盖 → 跳过 Step 1
    // 代次匹配防止: 完整流程 score 覆盖 seq0 后, 旧 prep 状态被误用 (KV 与 logits 不一致)
    bool use_prep = g_prep_ready && ctx_ids == g_prep_ctx && g_seq0_gen == g_prep_gen;
    if (prep_hit_out) *prep_hit_out = use_prep;
    float m0 = 0;
    double lse0 = 0;
    double ms1 = 0;
    // ---- Step 1 ctx KV：prep 命中零成本 / 前缀延伸只 decode 增量 / 否则全量 ----
    // memory_clear 第 2 参：true=零化整个 KV cache（40 万次 decode 的
    // benchmark 会拖慢吞吐）；false=仅重置元数据。新序列的因果注意力
    // 掩码天然隔离旧 KV，无需显式归零。
    auto ts1_0 = std::chrono::high_resolution_clock::now();
    const float * ctx_logits = ensure_ctx_kv(ctx_ids, vs, m0, lse0);
    auto ts1_1 = std::chrono::high_resolution_clock::now();
    ms1 = std::chrono::duration<double, std::milli>(ts1_1 - ts1_0).count();
    if (!ctx_logits) return true;  // decode failed（结果全哨兵照常发布）

    // 所有候选的第 1 个 token CE (共享同一 ctx logits -> 归一化只算一次;
    // 2026-11-06 归一化量随 prep 缓存, 命中路径连扫描也免)
    auto ts_ce1_0 = std::chrono::high_resolution_clock::now();
    std::vector<double> ce_sum(n_cands, 0);
    for (int i = 0; i < n_cands; i++) {
        double c1 = ce_target(ctx_logits, cands[i][0], m0, lse0);
        ce_sum[i] = kCeW1 * c1;
        if (ce3_out) (*ce3_out)[i][0] = c1;  // 原始分量（未乘权重，调试展开用）
    }
    auto ts_ce1_1 = std::chrono::high_resolution_clock::now();
    double ms_ce1 =
        std::chrono::duration<double, std::milli>(ts_ce1_1 - ts_ce1_0).count();

    // beam 前缀候选覆盖 CE1（并补 CE2+ 分量）——放在 Step1 之后统一覆盖
    int n_beam_free = 0;
    for (int i = 0; i < n_cands; i++) {
        if (beam_hit[i] < 0) continue;
        const auto & pr = (*beam_paths)[(size_t)beam_hit[i]];
        const int nt = (int)cands[i].size();
        const int use = (std::min)(nt, 3);
        const double w[3] = {kCeW1, kCeW2, kCeW3};
        double cs = 0.0;
        for (int k = 0; k < use; k++) {
            cs += w[k] * pr.ces[(size_t)k];
            if (ce3_out) (*ce3_out)[i][k] = pr.ces[(size_t)k];
        }
        ce_sum[i] = cs;
        n_beam_free++;
    }
    if (n_beam_free > 0)
        log_msg("beam_rows: free=%d/%d paths=%zu", n_beam_free, n_cands,
                beam_paths ? beam_paths->size() : (size_t)0);

    // 中断检查（Step2 前）：非合批路径此时未分配 worker seq（无 KV 泄漏）；
    // 合批版 handed 行的 KV 已在 beam 里 decode（seq 1..n_seq）——取消一并
    // 释放（残留由下次 beam_sentences 预计划的 seq_rm 1..16 自愈兜底）。
    if (cancelled()) {
        if (handed && handed->valid && handed->ctx_len == ctx_len &&
                handed->ctx_ids == ctx_ids) {
            auto *memc = llama_get_memory(g_ctx);
            for (int s = 1; s <= handed->n_seq; s++)
                llama_memory_seq_rm(memc, s, 0, -1);
        }
        return false;
    }

    // ---- Step 2/3: 前缀去重批量 decode（2026-11-07，两版同步）----
    // 行按"已解码前缀"分组：step2 行 = 候选首 token（去重）；step3 行 =
    // (首token, 次token) 对（去重）。同一行上的多个候选从同一 logits 行
    // 读各自的 CE 目标——CE 数学与逐候选行完全一致，只省掉重复行的
    // decode 与 head 计算（标定语料实测 20.3% 行共享首 token、34.1% 窗
    // 省 ≥1 行）。seq 分配：每个 step2 行一条 worker seq（seq_cp 0→s）；
    // step3 对里该首 token 的第一个对复用 step2 seq，同首 token 的后续
    // 对 seq_cp(step2 seq→新 seq) 携带 [ctx, c0] KV——worker seq 总数 =
    // 不同前缀路径数 ≤ 候选数 ≤ max_candidates ≤ n_seq_max-1，天然不越界。
    double ms2a = 0, ms2b = 0, ms3 = 0;
    int seq_top = 0;  // 使用的最大 worker seq（尾部清理用）
    // step2 行：按首 token 去重（线性扫描，候选数 ≤ max_candidates）
    std::vector<llama_token> r2_tok;
    std::vector<std::vector<int>> r2_cands;
    for (int ci : idx2) {
        size_t u = 0;
        while (u < r2_tok.size() && r2_tok[u] != cands[ci][0]) u++;
        if (u == r2_tok.size()) {
            r2_tok.push_back(cands[ci][0]);
            r2_cands.emplace_back();
        }
        r2_cands[u].push_back(ci);
    }
    const int U = (int)r2_tok.size();
    // step3 行：按 (首token, 次token) 对去重
    struct Row3 { int base; llama_token tok1; std::vector<int> cands; int seq; };
    std::vector<Row3> rows3;
    for (int ci : idx3) {
        int base = -1;
        for (int u = 0; u < U; u++)
            if (r2_tok[u] == cands[ci][0]) { base = u; break; }
        int v = 0;
        while (v < (int)rows3.size() &&
               !(rows3[v].base == base && rows3[v].tok1 == cands[ci][1])) v++;
        if (v == (int)rows3.size()) rows3.push_back({base, cands[ci][1], {}, 0});
        rows3[v].cands.push_back(ci);
    }
    const int V = (int)rows3.size();

    bool step2_ok = false;
    // CE step1 合批（2026-12-05）：handed 命中的首 token 行零 decode 直接取
    // CE2（KV 已在 handed seq 上，step3 续 decode 照常）；缺失行回退独立
    // 补 decode。r2_seq[u] = 首 token 的 worker seq（step3 复用基准）。
    std::unordered_map<llama_token, int> hand_idx;
    bool hand_ok = handed && handed->valid && handed->ctx_len == ctx_len &&
                   handed->ctx_ids == ctx_ids;
    if (hand_ok) {
        for (int i = 0; i < (int)handed->toks.size(); i++)
            hand_idx[handed->toks[i]] = i;
    }
    std::vector<int> r2_seq(U, 0);
    int fresh = 0;  // 已分配到的最大 worker seq（handed 占 1..n_seq）

    // CE2+CE3 单批合并（2026-12-11，与源码版同构）：普通路径 step2/step3
    // 各一次 decode（各付一次权重流地板）。把 (c0,c1) 对拆成同一 seq 的两个
    // 连续位置一次 decode；代价是多 (V-covered) 行。默认仅在零额外行时合并。
    // A/B: RIME_LLM_MERGE23=-1 关；=N 放宽 slack。
    static const int kMerge23Slack = []() {
        const char *e = getenv("RIME_LLM_MERGE23");
        return e ? atoi(e) : 0;
    }();
    std::vector<int> first_pair((size_t)U, -1);
    int covered = 0;
    bool pair_bad = false;
    for (int v = 0; v < V; v++) {
        const int b = rows3[(size_t)v].base;
        if (b < 0 || b >= U) { pair_bad = true; break; }
        if (first_pair[(size_t)b] < 0) { first_pair[(size_t)b] = v; covered++; }
    }
    const int orphan = U - covered;
    const int merge_extra = (2 * V + orphan) - (U + V);
    const bool merge23 = !hand_ok && !pair_bad && V > 0 &&
                         merge_extra <= kMerge23Slack;
    if (merge23) {
        auto ts23_0 = std::chrono::high_resolution_clock::now();
        std::vector<int> o_seq((size_t)U, 0);
        auto *mem23 = llama_get_memory(g_ctx);
        for (int v = 0; v < V; v++) {
            rows3[(size_t)v].seq = ++fresh;
            llama_memory_seq_cp(mem23, 0, rows3[(size_t)v].seq, 0, -1);
        }
        for (int u = 0; u < U; u++) {
            if (first_pair[(size_t)u] >= 0) continue;
            o_seq[(size_t)u] = ++fresh;
            llama_memory_seq_cp(mem23, 0, o_seq[(size_t)u], 0, -1);
        }
        seq_top = fresh;
        const int total = 2 * V + orphan;
        llama_batch b23 = llama_batch_init(total, 0, 1);
        std::vector<int> rowA((size_t)V, -1), rowB((size_t)V, -1),
            rowO((size_t)U, -1);
        int rr = 0;
        for (int v = 0; v < V; v++) {
            const llama_seq_id sq = (llama_seq_id)rows3[(size_t)v].seq;
            rowA[(size_t)v] = rr;
            b23.token[rr] = r2_tok[(size_t)rows3[(size_t)v].base];
            b23.pos[rr] = (llama_pos)ctx_len;
            b23.n_seq_id[rr] = 1;
            b23.seq_id[rr][0] = sq;
            b23.logits[rr] = 1;
            rr++;
            rowB[(size_t)v] = rr;
            b23.token[rr] = rows3[(size_t)v].tok1;
            b23.pos[rr] = (llama_pos)(ctx_len + 1);
            b23.n_seq_id[rr] = 1;
            b23.seq_id[rr][0] = sq;
            b23.logits[rr] = 1;
            rr++;
        }
        for (int u = 0; u < U; u++) {
            if (first_pair[(size_t)u] >= 0) continue;
            rowO[(size_t)u] = rr;
            b23.token[rr] = r2_tok[(size_t)u];
            b23.pos[rr] = (llama_pos)ctx_len;
            b23.n_seq_id[rr] = 1;
            b23.seq_id[rr][0] = (llama_seq_id)o_seq[(size_t)u];
            b23.logits[rr] = 1;
            rr++;
        }
        b23.n_tokens = rr;
        llama_set_logits_ids(g_ctx, nullptr, 0);
        llama_set_ce_lse(g_ctx, true);
        const bool ok23 = llama_decode(g_ctx, b23) == 0;
        if (ok23) {
            for (int u = 0; u < U; u++) {
                const int row = first_pair[(size_t)u] >= 0
                                    ? rowA[(size_t)first_pair[(size_t)u]]
                                    : rowO[(size_t)u];
                const double *cl = llama_get_ce_lse(g_ctx, row);
                float *l = llama_get_logits_ith(g_ctx, row);
                if (!cl || !l) {
                    for (int ci : r2_cands[(size_t)u]) {
                        ce_sum[ci] = -1e10;
                        if (ce3_out) (*ce3_out)[ci] = {NAN, NAN, NAN};
                    }
                    continue;
                }
                const float rm = (float)cl[0];
                const double rlse = cl[1];
                for (int ci : r2_cands[(size_t)u]) {
                    const double c2 = -((double)(l[cands[ci][1]] - rm) - rlse);
                    ce_sum[ci] += kCeW2 * c2;
                    if (ce3_out) (*ce3_out)[ci][1] = c2;
                }
            }
            for (int v = 0; v < V; v++) {
                const int row = rowB[(size_t)v];
                const double *cl = llama_get_ce_lse(g_ctx, row);
                float *l = llama_get_logits_ith(g_ctx, row);
                if (!cl || !l) {
                    for (int ci : rows3[(size_t)v].cands) {
                        ce_sum[ci] = -1e10;
                        if (ce3_out) (*ce3_out)[ci] = {NAN, NAN, NAN};
                    }
                    continue;
                }
                const float rm = (float)cl[0];
                const double rlse = cl[1];
                for (int ci : rows3[(size_t)v].cands) {
                    const double c3 = -((double)(l[cands[ci][2]] - rm) - rlse);
                    ce_sum[ci] += kCeW3 * c3;
                    if (ce3_out) (*ce3_out)[ci][2] = c3;
                }
            }
            step2_ok = true;
        } else {
            for (int ci : idx2) ce_sum[ci] = -1e10;
            if (ce3_out)
                for (int ci : idx2) (*ce3_out)[ci] = {NAN, NAN, NAN};
            log_msg("WARN: step23 decode failed");
            g_prep_ready = false;
        }
        llama_batch_free(b23);
        auto ts23_1 = std::chrono::high_resolution_clock::now();
        ms2b = std::chrono::duration<double, std::milli>(ts23_1 - ts23_0).count();
        log_msg("merge23: U=%d V=%d orphan=%d rows=%d seqs=%d ok=%d", U, V,
                orphan, total, fresh, (int)step2_ok);
    }

    if (!merge23 && U > 0) {
        auto ts2_0 = std::chrono::high_resolution_clock::now();
        if (hand_ok) fresh = handed->n_seq;
        // 分配 seq：命中 handed 直接用其 seq；缺失行分配新 seq 待补 decode
        std::vector<int> miss;
        for (int u = 0; u < U; u++) {
            auto it = hand_ok ? hand_idx.find(r2_tok[u]) : hand_idx.end();
            if (it != hand_idx.end()) {
                r2_seq[u] = it->second + 1;   // handed 下标 i 的 seq = i+1
            } else {
                r2_seq[u] = ++fresh;
                miss.push_back(u);
            }
        }
        seq_top = fresh;
        auto ts2_kv = std::chrono::high_resolution_clock::now();

        step2_ok = true;
        if (!miss.empty()) {
            // KV copy ctx (seq 0) → 补 decode 行各一条 worker seq
            for (int u : miss)
                llama_memory_seq_cp(llama_get_memory(g_ctx), 0, r2_seq[u], 0, -1);

            llama_batch b2 = llama_batch_init((int)miss.size(), 0, (int)miss.size());
            int rr = 0;
            for (int u : miss) {
                b2.token[rr] = r2_tok[u];
                b2.pos[rr] = ctx_len;
                b2.n_seq_id[rr] = 1;
                b2.seq_id[rr][0] = r2_seq[u];
                b2.logits[rr] = 1;
                rr++;
            }
            b2.n_tokens = rr;
            llama_set_logits_ids(g_ctx, nullptr, 0);
            llama_set_ce_lse(g_ctx, true);
            step2_ok = llama_decode(g_ctx, b2) == 0;
            if (step2_ok) {
                // CE 标量抽取（2026-11-28 P0-2 第 2 段）：归一化 (max,lse) 在图内
                // 算好（ggml CE_LSE op，镜像 patch），宿主只做 O(1) 查表——无扫描
                // 无并行池。数值逐位同宿主扫描（同循环序 + 同 CRT expf/log）。
                for (int k = 0; k < rr; k++) {
                    int u = miss[k];
                    const double* cl = llama_get_ce_lse(g_ctx, k);
                    float* l = llama_get_logits_ith(g_ctx, k);
                    if (!cl || !l) {
                        for (int ci : r2_cands[u]) ce_sum[ci] = -1e10;
                        if (ce3_out) for (int ci : r2_cands[u]) (*ce3_out)[ci] = {NAN, NAN, NAN};
                        continue;
                    }
                    const float rm = (float)cl[0];    // float max 的 double 精确投影，还原 = 原值
                    const double rlse = cl[1];
                    for (int ci : r2_cands[u]) {
                        double c2 = -((double)(l[cands[ci][1]] - rm) - rlse);
                        ce_sum[ci] += kCeW2 * c2;
                        if (ce3_out) (*ce3_out)[ci][1] = c2;
                    }
                }
            } else {
                for (int ci : idx2) ce_sum[ci] = -1e10;
                if (ce3_out) for (int ci : idx2) (*ce3_out)[ci] = {NAN, NAN, NAN};
                log_msg("WARN: step2 decode failed");
                // 失败自愈：prep 命中路径无 memory_clear，decode 失败多为 KV 耗尽
                // （见下方 worker 清理说明）——置无效强制下次 score 走全流程重建
                g_prep_ready = false;
            }
            llama_batch_free(b2);
        }
        if (step2_ok) {
            // handed 命中行的 CE2（beam 合批 decode 时抓取；miss 行已在上方
            // 抽过——r2_cands 分区不相交，各候选恰一次）。数值 = 图内 CE_LSE
            // 同式，仅 ubatch 形状差的低位浮点漂移（KV 内容相同），融合序不受
            // 影响。
            for (int u = 0; u < U; u++) {
                auto it = hand_ok ? hand_idx.find(r2_tok[u]) : hand_idx.end();
                if (it == hand_idx.end()) continue;
                const int hi = it->second;
                const float rm = handed->rmax[hi];
                const double rlse = handed->rlse[hi];
                const std::vector<float> & hl = handed->logits[hi];
                for (int ci : r2_cands[u]) {
                    double c2 = -((double)(hl[cands[ci][1]] - rm) - rlse);
                    ce_sum[ci] += kCeW2 * c2;
                    if (ce3_out) (*ce3_out)[ci][1] = c2;
                }
            }
            if (hand_ok)
                log_msg("merge: hand rows=%d hit=%d miss=%d", U,
                        U - (int)miss.size(), (int)miss.size());
        }
        auto ts2_1 = std::chrono::high_resolution_clock::now();
        ms2a = std::chrono::duration<double, std::milli>(ts2_kv - ts2_0).count();
        ms2b = std::chrono::duration<double, std::milli>(ts2_1 - ts2_kv).count();
    }

    // ---- Step 3: 前缀 (c0,c1) 去重 decode ----
    if (!merge23 && V > 0 && step2_ok) {
        // 中断检查（Step3 前）：step2 worker seq 已分配，先释放再退出
        if (cancelled()) {
            auto *mem0 = llama_get_memory(g_ctx);
            for (int s = 1; s <= seq_top; s++)
                llama_memory_seq_rm(mem0, s, 0, -1);
            return false;
        }
        auto ts3_0 = std::chrono::high_resolution_clock::now();
        // seq 分配：每个首 token 的第一个对复用 step2 seq（合批版 = r2_seq，
        // handed 行的 KV 同样带 [ctx,c0]）；后续对
        // seq_cp(step2 seq → 新 seq)——拷贝发生在 step3 decode 的 update
        // 阶段，取的是 step2 后（ctx+c0）的状态，c1 尚未 decode
        {
            std::vector<int> base_cnt(U, 0);
            int fresh3 = seq_top;
            for (auto& r : rows3) {
                if (r.base < 0) continue;  // 理论不可达（idx3 ⊆ idx2），防御
                if (++base_cnt[r.base] == 1) {
                    r.seq = r2_seq[r.base];  // 复用 step2 seq（handed 或补 decode）
                } else {
                    r.seq = ++fresh3;
                    llama_memory_seq_cp(llama_get_memory(g_ctx),
                                        r2_seq[r.base], r.seq, 0, -1);
                }
            }
            seq_top = fresh3;
        }
        llama_batch b3 = llama_batch_init(V, 0, V);
        for (int v = 0; v < V; v++) {
            b3.token[v] = rows3[v].tok1;
            b3.pos[v] = ctx_len + 1;
            b3.n_seq_id[v] = 1;
            b3.seq_id[v][0] = rows3[v].seq;
            b3.logits[v] = 1;
        }
        b3.n_tokens = V;
        llama_set_logits_ids(g_ctx, nullptr, 0);
        llama_set_ce_lse(g_ctx, true);
        if (llama_decode(g_ctx, b3) == 0) {
            for (int v = 0; v < V; v++) {
                const double* cl = llama_get_ce_lse(g_ctx, v);
                float* l = llama_get_logits_ith(g_ctx, v);
                if (!cl || !l) {
                    for (int ci : rows3[v].cands) ce_sum[ci] = -1e10;
                    if (ce3_out) for (int ci : rows3[v].cands) (*ce3_out)[ci] = {NAN, NAN, NAN};
                    continue;
                }
                const float rm = (float)cl[0];
                const double rlse = cl[1];
                for (int ci : rows3[v].cands) {
                    double c3 = -((double)(l[cands[ci][2]] - rm) - rlse);
                    ce_sum[ci] += kCeW3 * c3;
                    if (ce3_out) (*ce3_out)[ci][2] = c3;
                }
            }
        } else {
            for (auto& r : rows3)
                for (int ci : r.cands) ce_sum[ci] = -1e10;
            if (ce3_out)
                for (auto& r : rows3)
                    for (int ci : r.cands) (*ce3_out)[ci] = {NAN, NAN, NAN};
            log_msg("WARN: step3 decode failed");
            g_prep_ready = false;  // 同 Step2：失败自愈
        }
        llama_batch_free(b3);
        auto ts3_1 = std::chrono::high_resolution_clock::now();
        ms3 = std::chrono::duration<double, std::milli>(ts3_1 - ts3_0).count();
    } else if (V > 0) {
        // step2 失败：idx3 候选直接置哨兵（旧实现跟随一次必败 decode，结果相同）
        for (auto& r : rows3)
            for (int ci : r.cands) ce_sum[ci] = -1e10;
        if (ce3_out)
            for (auto& r : rows3)
                for (int ci : r.cands) (*ce3_out)[ci] = {NAN, NAN, NAN};
    }

    // ---- Step 4（CE1-4 口径，2026-12-03 落地）已随 2026-12-07 用户令
    // 移除：字词回归 CE1-3（增益噪声级，省 1/3 CE decode）。原实现 =
    // 前缀 (c0,c1,c2) 去重 + seq 复用 step3 行的第四步 decode，历史见
    // git 与 2026-12-03 标定记录。

    // 尾长项（2026-12-07 尾锚改 3，与整句同式）：>3 token 的尾部不再
    // decode，线性补偿
    for (int i = 0; i < n_cands; i++) {
        if (ce_sum[i] <= -1e9) continue;
        const int nt = (int)cands[i].size();
        if (nt > 3) ce_sum[i] += kCeTailW * (double)(nt - 3);
    }

    // ---- worker 序列 KV 清理（2026-09-04 修"推理自停"根因，与源码版同步）----
    // seq_cp 是共享标记非复制：Step2/3 的 decode cell 在评分结束后仍归属
    // worker seq。prep 命中路径无 memory_clear，同 ctx 连续评分（退格重打/
    // 改码不换 ctx/失败重试）每轮净耗 cell —— n_ctx=64 约 6~7 轮耗尽
    // → decode 静默失败 → 全哨兵分且 prep_ready 仍真 → 卡死失败循环，
    // 仅 commit 触发 prepare 或重部署可解（非本机实测）。评分尾部立即释放
    // worker 归属：共享 cell 只去掉一个归属方，seq0 与 prep 状态不受影响，
    // prep 命中照常，每次评分净耗归零。2026-11-07 起清理 1..seq_top
    // （= 不同前缀路径数，含 step3 分叉的新 seq）。
    if (seq_top > 0) {
        auto *mem = llama_get_memory(g_ctx);
        for (int s = 1; s <= seq_top; s++)
            llama_memory_seq_rm(mem, s, 0, -1);
    }

    // ---- 输出分数 ----
    auto ts_sc_0 = std::chrono::high_resolution_clock::now();
    // 加权 CE 和取负（kCeW1/2/3 见配置区注释；2026-12-07 起字词 CE1-3 +
    // 尾锚 3（CE4 已去）；更早的尾部外推 2026-09-16 证伪删除）
    for (int i = 0; i < n_cands; i++) {
        scores_out[i] = ce_sum[i] > -1e9 ? -ce_sum[i] : -1e10;
    }

    // 注意: prep 状态不消耗——同一 ctx 期间可重复命中
    // (代次机制保证 seq0 被覆盖后自动失效, 无需主动清除)

    auto t_end = std::chrono::high_resolution_clock::now();
    double total_ms = std::chrono::duration<double, std::milli>(t_end - t0).count();
    double ms_score =
        std::chrono::duration<double, std::milli>(t_end - ts_sc_0).count();
    // 日志限频: 每 10 次记一次, 慢请求 (总耗时 > 100ms) 始终记录
    // 计时: wait=锁等待 S1=ctx decode(0 on prep) CE1=P(cand0|ctx)
    //       KV=KV copy S2=decode cand0 S3=decode cand1 score=加权求和
    if (++g_score_log_cnt % 10 == 1 || total_ms > 100)
        log_msg("score: wait=%.0fms S1=%.0fms CE1=%.0fms KV=%.0fms S2=%.0fms "
                "S3=%.0fms score=%.0fms total=%.0fms prep=%d ctx_tok=%d cand=%d "
                "r2=%d r3=%d",
                wait_ms, ms1, ms_ce1, ms2a, ms2b, ms3, ms_score, total_ms,
                use_prep ? 1 : 0, ctx_len, n_cands, U, V);
    return true;
}

// 快照刷新完成后预解码（2026-11-18）：从 ctxlink 线程调用，文本即
// consume 端（llm_context）会读到的那一份，保证 prepare 与 score 同源。
static void prepare_from_published_text(const std::string & text) {
    if (!g_loaded.load()) return;
    std::string t;
    t.reserve(text.size());
    for (char c : text) {
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') continue;
        t.push_back(c);
    }
    auto ids = ctx_ids_with_prefix(t.c_str(), "", nullptr);
    if (!ids.empty()) request_prepare_ids(std::move(ids));
}

// ============================================================
// 异步评分器（2026-11-22 异步基建，两版同构）
// 同步路径零 LLM：filter 每键 async_submit 投递，评分在持久工作线程执行；
// 字词模式 async_submit(immediate) + async_wait = 与既有同步评分等价的
// 行为（当前词重排零回归），整句模式 submit 不等待（0 LLM 打字流畅），
// 评分结果经 async_poll 在后续 query 收割回填。
// 任务槽覆盖式 + 代次中断（submit/cancel 递增 g_async_gen，score_batch
// 每 Step 边界检查）+ 40ms 去抖（非 immediate 任务，等编码稳定才开跑）。
// 指纹 = 上文 \x1f 候选 \x1e 拼接原串（lua 缓存键与 DLL 同构，无哈希冲突面；
// 上文/候选变化自然失效，无需维护失效链）。结果槽只存最近完成一份。
// ============================================================
static std::atomic<long> g_async_gen{1};
static std::mutex              g_async_mu;
static std::condition_variable g_async_cv;
static std::thread             g_async_thread;
static std::atomic<bool>       g_async_started{false};

static constexpr int kAsyncDebounceMs = 40;

struct AsyncTask {
    bool valid = false;
    long gen = 0;                 // 提交时的代次（中断判定基准）
    bool immediate = false;       // wait 模式：跳过去抖立即开跑
    std::string fingerprint;
    std::string context;          // 上文原串（worker 内 token 化 + ctx_used）
    // 2026-12-02 增量前缀：ctx 窗口在**提交线程**算好（前缀状态只在引擎线程
    // 推进），worker 直接使用——worker 重算会看到已推进的状态（把提交后的
    // 文本当退格），且与 prepare/plan 的 ids 不再一致，prep 永远 miss。
    std::vector<llama_token> ctx_ids;
    std::string ctx_used;         // 推理实际使用的上文尾（协议 v4 灰显）
    // 组合区已确认前缀（2026-11-23）：前缀软确认后追加在上文之后（完整不截断），
    // 上文部分 KV 可增量复用（§11.8 协同）
    std::string prefix;
    std::vector<std::string> cand_texts;
    // 子词（PM，部分覆盖候选）清单（2026-11-23）：整句模式才有；只做 token
    // 前缀复用评分（零 decode）与指纹绑定，不进评分窗
    std::vector<std::string> pm_texts;
    // 免费行扩容（2026-12-05）：beam 终态路径快照（lua_beam_sentences 时
    // 存全局，提交时拷贝进任务；worker 侧无竞态）——score_batch 对「token
    // 序列 = 某路径前缀」的候选取导出 CE、不进 decode 行计划。
    std::vector<rime_llm_beam::Result::PathRow> beam_paths;
    // CE step1 合批交接（2026-12-05）：beam_sentences 预计划 + 合批 decode
    // 的抓取结果（shared_ptr 免深拷贝；写读两端都在 g_mutex 内，发布经
    // g_async_mu 快照，无竞态）。
    std::shared_ptr<HandedStep1> handed;
    std::chrono::steady_clock::time_point enq_at;
};
// 免费行扩容（2026-12-05）：最近一次 beam_sentences 的终态路径快照
//（整句模式 lua 每键刷新；字词模式不调 beam_sentences = 恒空）
static std::vector<rime_llm_beam::Result::PathRow> g_last_beam_paths;
// CE step1 合批（2026-12-05）：最近一次 beam_sentences 的合批抓取
//（定义须在 HandedStep1 之后；提交时随任务发布，字词模式不刷新 = 不投）
static std::shared_ptr<HandedStep1> g_last_handed;
static AsyncTask g_async_task;

struct AsyncRes {
    bool valid = false;
    std::string fingerprint;
    std::vector<std::string> cand_texts;            // 原顺序
    std::vector<double> scores;
    std::vector<std::array<double, 3>> ce3;
    std::vector<std::string> segs;
    std::vector<std::string> pm_texts;   // 子词文本（提交序）
    std::vector<double> pm_scores;       // 子词复用分（-1e10 = 无前缀匹配）
    bool prep_hit = false;
    std::string ctx_used;
    double ev_ms = 0;
};
static AsyncRes g_async_result;

static std::string async_fingerprint(const char * context,
                                     const std::vector<std::string> & cands,
                                     const std::vector<std::string> & pm,
                                     const char * prefix = nullptr) {
    std::string fp = context ? context : "";
    // 已确认前缀（2026-11-23）：拼在上文后、候选前——确认前后上文相同但前缀
    // 不同，指纹必须区分（与 lua make_fp 同构，分隔符 \x1c）
    if (prefix && *prefix) {
        fp.push_back('\x1c');
        fp += prefix;
    }
    fp.push_back('\x1f');
    for (size_t i = 0; i < cands.size(); i++) {
        if (i) fp.push_back('\x1e');
        fp += cands[i];
    }
    // 子词清单也绑进指纹（2026-11-23）：子词复用分与候选集属同一快照，
    // 否则同 FM 不同 PM 的 query 会错命中缓存（与 lua make_fp 同构）
    if (!pm.empty()) {
        fp.push_back('\x1d');
        for (size_t i = 0; i < pm.size(); i++) {
            if (i) fp.push_back('\x1e');
            fp += pm[i];
        }
    }
    return fp;
}

static void pack_async_result(lua_State * L, const AsyncRes & r) {
    lua_newtable(L);
    lua_pushstring(L, r.fingerprint.c_str());
    lua_setfield(L, -2, "fp");
    lua_createtable(L, (int)r.cand_texts.size(), 0);
    for (size_t i = 0; i < r.cand_texts.size(); i++) {
        lua_pushstring(L, r.cand_texts[i].c_str());
        lua_rawseti(L, -2, (int)i + 1);
    }
    lua_setfield(L, -2, "cands");
    lua_createtable(L, 0, (int)r.cand_texts.size());
    for (size_t i = 0; i < r.cand_texts.size(); i++) {
        lua_pushnumber(L, r.scores[i]);
        lua_setfield(L, -2, r.cand_texts[i].c_str());
    }
    lua_setfield(L, -2, "scores");
    // CE 三分量（NaN / 哨兵位不设 = nil，与 get_ce3 语义一致）
    lua_createtable(L, 0, (int)r.cand_texts.size());
    for (size_t i = 0; i < r.cand_texts.size(); i++) {
        lua_createtable(L, 3, 0);
        for (int k = 0; k < 3; k++) {
            double v = r.ce3[i][k];
            if (v == v && v > -1e9) {
                lua_pushnumber(L, v);
                lua_rawseti(L, -2, k + 1);
            }
        }
        lua_setfield(L, -2, r.cand_texts[i].c_str());
    }
    lua_setfield(L, -2, "ce3");
    lua_createtable(L, 0, (int)r.cand_texts.size());
    for (size_t i = 0; i < r.cand_texts.size(); i++) {
        lua_pushstring(L, r.segs[i].c_str());
        lua_setfield(L, -2, r.cand_texts[i].c_str());
    }
    lua_setfield(L, -2, "segs");
    // 子词复用分（2026-11-23）：text → score，无前缀匹配者不设（= nil）
    lua_createtable(L, 0, (int)r.pm_texts.size());
    for (size_t i = 0; i < r.pm_texts.size() && i < r.pm_scores.size(); i++) {
        if (r.pm_scores[i] <= -1e9) continue;
        lua_pushnumber(L, r.pm_scores[i]);
        lua_setfield(L, -2, r.pm_texts[i].c_str());
    }
    lua_setfield(L, -2, "pm");
    lua_pushboolean(L, r.prep_hit ? 1 : 0);
    lua_setfield(L, -2, "prep");
    lua_pushstring(L, r.ctx_used.c_str());
    lua_setfield(L, -2, "ctx_used");
    lua_pushnumber(L, r.ev_ms);
    lua_setfield(L, -2, "ev_ms");
}

// 子词（PM，比等长词短的词典词）的零成本评分（2026-11-23 用户定案）：
// 复用满覆盖（FM）评分窗已算好的 token 前缀 CE——PM 的前 k 个 token 与某个
// FM 候选的前 k 个 token 逐位相同（k = min(PM token 数, 3)）时，其条件概率
// 与 FM 的同位置分量完全相同（同一上文 + 同一前缀），直接取加权和即可，
// 全程零 decode。无匹配（典型 = 单字 PM 而 FM 首 token 是多字 token）→
// 哨兵 -1e10，子词块这些条目保引擎序殿后（不参与排序）。
static void reuse_pm_scores(
    const std::vector<std::vector<llama_token>> & fm_ids,
    const std::vector<std::array<double, 3>> & fm_ce3,
    const std::vector<std::string> & pm_texts,
    std::vector<double> & out) {
    static constexpr double W[3] = {1.0, 1.10, 0.60};  // 与 kCeW 同值
    out.assign(pm_texts.size(), -1e10);
    for (size_t p = 0; p < pm_texts.size(); p++) {
        auto ids = tokenize(pm_texts[p].c_str());
        if (ids.empty()) continue;
        size_t need = ids.size() < 3 ? ids.size() : 3;
        for (size_t f = 0; f < fm_ids.size(); f++) {
            const auto & fm = fm_ids[f];
            if (fm.size() < need) continue;
            size_t k = 0;
            for (; k < need; k++)
                if (fm[k] != ids[k]) break;
            if (k < need) continue;          // 前缀不同：不可复用
            double s = 0;
            bool ok = true;
            for (size_t j = 0; j < need; j++) {
                double v = fm_ce3[f][j];
                if (!(v == v) || v <= -1e9) { ok = false; break; }
                s += W[j] * v;
            }
            if (ok) { out[p] = -s; break; }  // 同前缀的 FM 分量相同，取首个
        }
    }
}

static void async_worker_loop() {
    for (;;) {
        AsyncTask task;
        {
            std::unique_lock<std::mutex> lk(g_async_mu);
            g_async_cv.wait(lk, [] { return g_async_task.valid; });
            task = g_async_task;
            g_async_task.valid = false;          // 领走
            // 去抖：非 immediate 任务等 40ms 无更新才开跑；期间新任务到达
            //（notify 唤醒）则换新任务重新等。immediate（字词 wait 路径）跳过。
            if (!task.immediate) {
                for (;;) {
                    auto deadline = task.enq_at +
                        std::chrono::milliseconds(kAsyncDebounceMs);
                    bool updated = g_async_cv.wait_until(lk, deadline, [&] {
                        return g_async_task.valid &&
                               g_async_task.enq_at > task.enq_at;
                    });
                    if (!updated) break;
                    task = g_async_task;
                    g_async_task.valid = false;
                }
            }
        }
        // 领取后已被覆盖/取消（gen 前进）：丢弃，回到等待
        if (task.gen != g_async_gen.load(std::memory_order_relaxed)) continue;

        // 模型懒加载触发（与 lua_score 同语义：不在此等待加载——加载中任务
        // 直接发布失败结果，wait 路径上层 skip not_ready；processor 每键
        // prepare 与本触发点都会启动加载，就绪后后续任务正常评分）
        if (!g_loaded.load()) {
            if (!g_loading.load()) load_model_async();
            std::lock_guard<std::mutex> lk(g_async_mu);
            g_async_result = AsyncRes{};
            g_async_cv.notify_all();
            continue;
        }

        AsyncRes res;
        res.fingerprint = task.fingerprint;
        res.cand_texts = task.cand_texts;
        // token 化（模型已就绪）：候选 + 上文
        std::vector<std::vector<llama_token>> cand_ids;
        cand_ids.reserve(task.cand_texts.size());
        res.segs.reserve(task.cand_texts.size());
        for (auto & s : task.cand_texts) {
            auto ids = tokenize(s.c_str());
            if (ids.empty()) ids.push_back(0);
            res.segs.push_back(token_seg_display(ids));
            cand_ids.push_back(std::move(ids));
        }
        std::vector<llama_token> ctx_ids = task.ctx_ids;  // 提交线程已算好
        res.ctx_used = task.ctx_used;

        if (ctx_ids.empty() || (int)cand_ids.size() < 2) {
            std::lock_guard<std::mutex> lk(g_async_mu);
            g_async_result = AsyncRes{};         // 失败发布（valid=false）
            g_async_cv.notify_all();
            continue;
        }

        auto t0 = std::chrono::high_resolution_clock::now();
        std::vector<double> scores;
        bool done = false;
        try {
            done = score_batch(ctx_ids, cand_ids, res.scores, &res.ce3,
                               &res.prep_hit, &g_async_gen, task.gen,
                               &task.beam_paths, task.handed.get());
        } catch (...) {
            log_msg("ERROR: exception in async score_batch");
        }
        // 评分线程锁已释放：补跑被延迟的 prepare（原 lua_score 收尾动作）
        auto t1 = std::chrono::high_resolution_clock::now();
        res.ev_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
        if (done) {
            // 子词复用评分（2026-11-23）：只用已算好的 FM token/CE 做前缀
            // 匹配，零 decode——必须先于发布（面板/缓存统一读快照）
            if (!task.pm_texts.empty()) {
                reuse_pm_scores(cand_ids, res.ce3, task.pm_texts,
                                res.pm_scores);
                res.pm_texts = task.pm_texts;
            }
            res.valid = true;
            std::lock_guard<std::mutex> lk(g_async_mu);
            g_async_result = std::move(res);
            // "最近一次评分"快照（get_scores/get_ce3/get_seg/get_ctx_used
            // getter 兼容——假服务端/冒烟/研究路径仍可用）
            g_last_scores = g_async_result.scores;
            g_last_cands  = g_async_result.cand_texts;
            g_last_ce3    = g_async_result.ce3;
            g_last_seg    = g_async_result.segs;
            g_last_prep_hit = g_async_result.prep_hit;
            g_async_cv.notify_all();
        }
        // 中断（done=false）：不发布，结果槽留给新任务
    }
}

static int lua_async_submit(lua_State * L) {
    if (!g_loaded.load()) {   // 2026-12-02：ctx 窗口要在提交线程算（需词表）
        if (!g_loading.load()) load_model_async();
        lua_pushnil(L);
        return 1;
    }
    const char * context = luaL_checkstring(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);
    int immediate = lua_toboolean(L, 3);
    int n = (int)luaL_len(L, 2);
    if (n > 96) n = 96;   // 2026-11-26：候选输入上限与 seq 上限解耦（预算在过滤侧选）
    std::vector<std::string> cands;
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 2, i);
        const char * s = lua_tostring(L, -1);
        if (s && *s) cands.push_back(s);
        lua_pop(L, 1);
    }
    // 第 4 参（可选，2026-11-23）：子词（PM）文本表——只做 token 前缀复用
    // 评分（零 decode）与指纹绑定；字词模式不传（指纹格式保持不变）
    std::vector<std::string> pm;
    if (lua_istable(L, 4)) {
        int pn = (int)luaL_len(L, 4);
        if (pn > g_n_seq_max) pn = g_n_seq_max;
        for (int i = 1; i <= pn; i++) {
            lua_rawgeti(L, 4, i);
            const char * s = lua_tostring(L, -1);
            if (s && *s) pm.push_back(s);
            lua_pop(L, 1);
        }
    }
    // 第 5 参（可选，2026-11-23）：组合区已确认前缀（完整追加，不参与上文截断）
    const char * prefix = luaL_optstring(L, 5, "");
    // 2026-11-24：空上文 + 非空前缀 = 有临时上文（确认过 phrase），任务成立
    // ——ctx_ids_with_prefix 会把前缀拼进 ctx（旧判据只看 context 会误拒，
    // 使"选一次 phrase 后就能算 CE"失效）。
    if ((int)cands.size() < 2 ||
        ((!context || !*context) && (!prefix || !*prefix))) {
        lua_pushnil(L);   // 任务不成立（调用方走层1 序）
        return 1;
    }
    // 增量前缀窗口在提交线程推进（引擎线程按按键顺序），worker 只消费
    std::string ctx_used;
    std::vector<llama_token> ctx_ids =
        ctx_ids_with_prefix(context, prefix, &ctx_used);
    if (ctx_ids.empty()) {
        lua_pushnil(L);
        return 1;
    }
    if (!g_async_started.load()) {
        std::lock_guard<std::mutex> lk(g_async_mu);
        if (!g_async_started.load()) {
            g_async_thread = std::thread(async_worker_loop);
            g_async_thread.detach();     // 进程内常驻，随进程退出
            g_async_started.store(true);
        }
    }
    std::string fp;
    {
        std::lock_guard<std::mutex> lk(g_async_mu);
        long gen = g_async_gen.fetch_add(1, std::memory_order_relaxed) + 1;
        g_async_task = AsyncTask{};
        g_async_task.valid = true;
        g_async_task.gen = gen;
        g_async_task.immediate = immediate != 0;
        g_async_task.fingerprint = fp = async_fingerprint(context, cands, pm,
                                                          prefix);
        g_async_task.context = context;
        g_async_task.ctx_ids = ctx_ids;
        g_async_task.ctx_used = ctx_used;
        g_async_task.prefix = prefix ? prefix : "";
        g_async_task.cand_texts = std::move(cands);
        g_async_task.pm_texts = std::move(pm);
        g_async_task.beam_paths = g_last_beam_paths;
        g_async_task.handed = g_last_handed;
        g_async_task.enq_at = std::chrono::steady_clock::now();
    }
    g_async_cv.notify_all();
    lua_pushstring(L, fp.c_str());
    return 1;
}

// 字词模式：阻塞等待指纹匹配的评分结果（与既有同步评分等价的延迟面）。
// 超时返回 nil（模型加载中 / 评分未完成——上层 skip not_ready，评分线程
// 继续跑完发布，后续 query 可经 poll 收割）。
static int lua_async_wait(lua_State * L) {
    const char * fp = luaL_checkstring(L, 1);
    int timeout_ms = (int)luaL_optinteger(L, 2, 250);
    std::unique_lock<std::mutex> lk(g_async_mu);
    bool got = g_async_cv.wait_for(lk, std::chrono::milliseconds(timeout_ms),
                                   [&] {
        return g_async_result.valid && g_async_result.fingerprint == fp;
    });
    if (!got) { lua_pushnil(L); return 1; }
    pack_async_result(L, g_async_result);
    g_async_result.valid = false;                // 取走即清（lua 侧有缓存）
    return 1;
}

// 整句模式：非阻塞收割最近完成的评分结果（连同其指纹——收割方按指纹回填
// 缓存与语料挂账）。无就绪结果返回 nil。
static int lua_async_poll(lua_State * L) {
    std::lock_guard<std::mutex> lk(g_async_mu);
    if (!g_async_result.valid) { lua_pushnil(L); return 1; }
    pack_async_result(L, g_async_result);
    g_async_result.valid = false;
    return 1;
}

// 代次递增 + 清任务槽：提交/上下文变化后中断在跑的评分（省 CPU 与锁占用）。
// 结果槽保留——完成的评分成果仍可被后续 poll 收割回填。
static int lua_async_cancel(lua_State * L) {
    g_async_gen.fetch_add(1, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> lk(g_async_mu);
        g_async_task = AsyncTask{};
    }
    return 0;
}

// ============================================================
// 自动全量精算（2026-12-15，与源码版同构）：
//   · 每键常规 beam 排序后后台调度 beam10 全量精算（隐藏槽位，不进候选框）
//   · 额外选重键（默认反引号）就绪时由 processor 提交精算句；计算中吞键
//   · 独立提示条：计算中 / 键 精算：句（与首选不同时）；同一顶层 GDI 小窗，
//     不占常规候选框、不抢焦点、不可点击。
// 结果槽只保留当前输入（input+code）最新一代；下一键 submit 取消旧任务。
struct CloudJob {
  long long gen = 0;
  std::string input;
  std::string code;
  std::string ctx;
  std::string base_top;
  std::string key_disp;
  int sent_beam = 4;
  bool corr = false;
  bool xingma = false;
};
static std::mutex g_cloud_mu;
static std::condition_variable g_cloud_cv;
static std::atomic<bool> g_cloud_cancel{false};
static long long g_cloud_gen = 0;
static bool g_cloud_has_job = false;
static CloudJob g_cloud_job;
static std::chrono::steady_clock::time_point g_cloud_due{};
static std::string g_cloud_cur_input, g_cloud_cur_code;
static int g_cloud_result_state = 0;  // 0 none / 1 computing / 2 ready
static long long g_cloud_result_gen = -1;
static std::string g_cloud_result_text;
static double g_cloud_result_p = 0.0;
static std::atomic<bool> g_cloud_hint_cfg{true};  // 异步计算条（cloud_hint，默认开）
static std::atomic<bool> g_cloud_worker_started{false};
static const bool g_cloud_auto_on = [] {
  const char *e = getenv("RIME_LLM_AUTO_REBEAM");
  return !(e && e[0] == '0');
}();
static const int g_cloud_quiet_ms = [] {
  const char *e = getenv("RIME_LLM_CLOUD_QUIET_MS");
  if (!e || !*e) return 100;
  int v = atoi(e);
  return v < 0 ? 0 : (v > 1000 ? 1000 : v);
}();
static const double g_cloud_deadline_ms = [] {
  const char *e = getenv("RIME_LLM_CLOUD_DEADLINE_MS");
  if (!e || !*e) return 1000.0;
  double v = atof(e);
  return (v >= 50.0 && v <= 5000.0) ? v : 1000.0;
}();

// ── 独立提示条（分层小窗，样式复用 weasel.yaml 候选窗样式）──────────────
// 2026-12-16 用户令：提示条此前用系统 infobk 配色/消息字体，与候选框风格
// 相差太大。现读取 Rime 用户目录 build/weasel.yaml（与候选窗同一份配置：
// style/ 布局与配色方案 preset_color_schemes/<color_scheme>），按候选窗
// 同口径绘制（背景/边框/圆角/阴影/字体/文字色/内边距），任何 weasel 样式
// 修改都会随下一次提示条刷新生效。方案色格式默认 ABGR（与 librime 同）。
static std::string g_weasel_style_dir;
static std::wstring cloud_u8_to_w(const std::string &s) {
  if (s.empty()) return std::wstring();
  int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
  if (n <= 0) return std::wstring();
  std::wstring w((size_t)n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), &w[0], n);
  return w;
}

struct CloudHintStyle {
  int back_color = 0xffeceeee;   // 内部格式 AABBGGRR（同 UIStyle）
  int border_color = 0xffe0e0e0;
  int text_color = 0xff000000;
  int shadow_color = 0;
  int border = 3;
  int margin_x = 12;
  int margin_y = 12;
  int round_corner = 4;
  int shadow_radius = 0;
  int shadow_offset_x = 4;
  int shadow_offset_y = 4;
  int min_width = 0;
  int min_height = 0;
  int font_point = 14;
  std::wstring font_face = L"Microsoft YaHei";
};

static std::string cloud_hint_trim(const std::string &s) {
  size_t a = 0, b = s.size();
  while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r')) ++a;
  while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r')) --b;
  return s.substr(a, b - a);
}
static std::string cloud_hint_unquote(std::string s) {
  if (s.size() >= 2 &&
      ((s.front() == '"' && s.back() == '"') ||
       (s.front() == '\'' && s.back() == '\'')))
    s = s.substr(1, s.size() - 2);
  return s;
}
// 颜色字符串 → 内部 AABBGGRR（对应 _RimeGetColor 的默认 abgr 口径）
static int cloud_hint_parse_color(const std::string &raw,
                                  int fmt_kind,  // 0=abgr 1=argb 2=rgba
                                  int fallback) {
  std::string s = cloud_hint_unquote(cloud_hint_trim(raw));
  size_t start = 0;
  if (s.size() >= 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X'))
    start = 2;
  else if (!s.empty() && s[0] == '#')
    start = 1;
  else
    return fallback;
  std::string hex = s.substr(start);
  if (hex.size() == 3 || hex.size() == 4) {
    std::string exp;
    for (char c : hex) {
      exp.push_back(c);
      exp.push_back(c);
    }
    hex = exp;
  }
  if (hex.size() != 6 && hex.size() != 8) return fallback;
  for (char c : hex) {
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
          (c >= 'A' && c <= 'F')))
      return fallback;
  }
  unsigned long v = 0;
  try {
    v = std::stoul(hex, nullptr, 16);
  } catch (...) {
    return fallback;
  }
  if (hex.size() == 6) {
    if (fmt_kind != 2)
      v |= 0xff000000UL;
    else
      v = ((v << 8) | 0xffUL) & 0xffffffffUL;
  } else {
    v &= 0xffffffffUL;
  }
  if (fmt_kind == 1) {  // argb -> abgr 交换 R/B
    v = (v & 0xff00ff00UL) | ((v & 0x00ff0000UL) >> 16) |
        ((v & 0x000000ffUL) << 16);
  } else if (fmt_kind == 2) {  // rgba -> abgr
    unsigned long a = v & 0xff, b = (v >> 8) & 0xff, g = (v >> 16) & 0xff,
                  r = (v >> 24) & 0xff;
    v = (a << 24) | (b << 16) | (g << 8) | r;
  }
  return (int)v;
}

static bool cloud_hint_parse_style_yaml(const std::string &path,
                                        CloudHintStyle &out) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return false;
  std::unordered_map<std::string, std::string> kv;
  std::vector<std::pair<int, std::string>> stack;
  std::string line;
  while (std::getline(in, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    size_t hash = line.find('#');
    if (hash != std::string::npos) line = line.substr(0, hash);
    size_t i = 0;
    while (i < line.size() && (line[i] == ' ' || line[i] == '\t')) ++i;
    if (i >= line.size()) continue;
    int indent = (int)i;
    std::string body = line.substr(i);
    size_t colon = body.find(':');
    if (colon == std::string::npos) continue;
    std::string key = cloud_hint_unquote(cloud_hint_trim(body.substr(0, colon)));
    std::string val = cloud_hint_trim(body.substr(colon + 1));
    if (key.empty()) continue;
    while (!stack.empty() && indent <= stack.back().first) stack.pop_back();
    std::string p;
    for (const auto &e : stack) p += e.second + "/";
    p += key;
    if (val.empty()) {
      stack.push_back({indent, key});
    } else {
      kv[p] = cloud_hint_unquote(val);
    }
  }
  auto get_str = [&](const char *k, const std::string &def) -> std::string {
    auto it = kv.find(k);
    return it == kv.end() ? def : it->second;
  };
  auto get_int = [&](const char *k, int def) -> int {
    auto it = kv.find(k);
    if (it == kv.end()) return def;
    try {
      return std::stoi(it->second);
    } catch (...) {
      return def;
    }
  };
  CloudHintStyle s;
  s.font_face = cloud_u8_to_w(get_str("style/font_face", "Microsoft YaHei"));
  s.font_point = get_int("style/font_point", 14);
  s.margin_x = get_int("style/layout/margin_x", 12);
  s.margin_y = get_int("style/layout/margin_y", 12);
  s.border = get_int("style/layout/border",
                     get_int("style/layout/border_width", 3));
  s.round_corner = get_int("style/layout/corner_radius",
                           get_int("style/layout/round_corner", 4));
  s.shadow_radius = get_int("style/layout/shadow_radius", 0);
  s.shadow_offset_x = get_int("style/layout/shadow_offset_x", 4);
  s.shadow_offset_y = get_int("style/layout/shadow_offset_y", 4);
  s.min_width = get_int("style/layout/min_width", 0);
  s.min_height = get_int("style/layout/min_height", 0);
  std::string scheme = get_str("style/color_scheme", "aqua");
  std::string scheme_path = "preset_color_schemes/" + scheme + "/";
  auto sch = [&](const char *k, const std::string &def = "") -> std::string {
    return get_str((scheme_path + k).c_str(), def);
  };
  int fmt_kind = 0;
  {
    std::string f = sch("color_format", "abgr");
    if (f == "argb") fmt_kind = 1;
    else if (f == "rgba") fmt_kind = 2;
  }
  auto col = [&](const char *k, int fallback) -> int {
    auto it = kv.find(scheme_path + k);
    if (it == kv.end()) return fallback;
    return cloud_hint_parse_color(it->second, fmt_kind, fallback);
  };
  s.text_color = col("text_color", 0xff000000);
  s.back_color = col("back_color", 0xffffffff);
  s.text_color = col("candidate_text_color", s.text_color);
  s.border_color = col("border_color", s.text_color);
  s.shadow_color = col("shadow_color", 0);
  out = s;
  return true;
}

static std::mutex g_hint_style_mu;
static CloudHintStyle g_hint_style;
static long long g_hint_style_stamp = -1;
static std::string g_hint_style_loaded_path;
static void cloud_hint_reload_style_if_changed() {
  std::string path;
  const char *env = getenv("RIME_LLM_WEASEL_STYLE_YAML");
  if (env && *env) {
    path = env;
  } else {
    std::string dir = g_weasel_style_dir;
    if (dir.empty()) {
      const char *ad = getenv("APPDATA");
      if (ad && *ad) dir = std::string(ad) + "\\Rime";
    }
    if (dir.empty()) return;
    std::string p1 = dir + "\\build\\weasel.yaml";
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (GetFileAttributesExA(p1.c_str(), GetFileExInfoStandard, &fad))
      path = p1;
    else
      path = dir + "\\weasel.yaml";
  }
  WIN32_FILE_ATTRIBUTE_DATA fad{};
  if (!GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &fad)) return;
  long long stamp =
      ((long long)fad.ftLastWriteTime.dwHighDateTime << 32) |
      (long long)fad.ftLastWriteTime.dwLowDateTime;
  stamp ^= ((long long)fad.nFileSizeHigh << 32) | fad.nFileSizeLow;
  {
    std::lock_guard<std::mutex> lk(g_hint_style_mu);
    if (path == g_hint_style_loaded_path && stamp == g_hint_style_stamp)
      return;
    CloudHintStyle parsed;
    if (!cloud_hint_parse_style_yaml(path, parsed)) return;
    g_hint_style = parsed;
    g_hint_style_stamp = stamp;
    g_hint_style_loaded_path = path;
  }
}
static CloudHintStyle cloud_hint_style_snapshot() {
  std::lock_guard<std::mutex> lk(g_hint_style_mu);
  return g_hint_style;
}

static inline bool cloud_hint_color_transparent(int c) {
  return (c & 0xff000000) == 0;
}
static inline Gdiplus::Color cloud_hint_gdi_color(int c) {
  return Gdiplus::Color::MakeARGB(
      (BYTE)((c >> 24) & 0xff), (BYTE)(c & 0xff), (BYTE)((c >> 8) & 0xff),
      (BYTE)((c >> 16) & 0xff));
}
static std::wstring cloud_hint_trim_w(const std::wstring &s) {
  size_t a = 0, b = s.size();
  while (a < b && iswspace(s[a])) ++a;
  while (b > a && iswspace(s[b - 1])) --b;
  return s.substr(a, b - a);
}
static std::wstring cloud_hint_lower_w(std::wstring s) {
  for (auto &ch : s) ch = (wchar_t)towlower(ch);
  return s;
}
static Gdiplus::Font *cloud_hint_build_font(const std::wstring &spec,
                                            int font_point,
                                            int dpi) {
  int px = (int)std::ceil((double)(font_point > 0 ? font_point : 12) * dpi /
                          72.0);
  if (px < 8) px = 8;
  size_t pos = 0;
  while (pos <= spec.size()) {
    size_t comma = spec.find(L',', pos);
    std::wstring item = spec.substr(
        pos, comma == std::wstring::npos ? std::wstring::npos : comma - pos);
    pos = (comma == std::wstring::npos) ? spec.size() + 1 : comma + 1;
    size_t colon = item.find(L':');
    std::wstring name = cloud_hint_trim_w(item.substr(0, colon));
    bool bold = false, italic = false;
    if (colon != std::wstring::npos) {
      std::wstring suffix = cloud_hint_lower_w(item.substr(colon + 1));
      size_t p2 = 0;
      while (p2 <= suffix.size()) {
        size_t c2 = suffix.find(L':', p2);
        std::wstring tok = cloud_hint_lower_w(cloud_hint_trim_w(suffix.substr(
            p2, c2 == std::wstring::npos ? std::wstring::npos : c2 - p2)));
        p2 = (c2 == std::wstring::npos) ? suffix.size() + 1 : c2 + 1;
        if (tok == L"bold" || tok == L"heavy" || tok == L"black" ||
            tok == L"demi_bold" || tok == L"semi_bold" ||
            tok == L"extra_bold" || tok == L"ultra_bold" || tok == L"medium")
          bold = true;
        if (tok == L"italic" || tok == L"oblique") italic = true;
      }
    }
    if (name.empty()) continue;
    Gdiplus::FontFamily ff(name.c_str());
    if (ff.GetLastStatus() != Gdiplus::Ok) continue;
    INT style = (bold ? Gdiplus::FontStyleBold : 0) |
                (italic ? Gdiplus::FontStyleItalic : 0);
    Gdiplus::Font *f = new Gdiplus::Font(
        &ff, (Gdiplus::REAL)px, style, Gdiplus::UnitPixel);
    if (f && f->GetLastStatus() == Gdiplus::Ok) return f;
    delete f;
  }
  const Gdiplus::FontFamily *generic = Gdiplus::FontFamily::GenericSansSerif();
  return new Gdiplus::Font(generic, (Gdiplus::REAL)px,
                           Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
}

struct CloudHintState {
  std::mutex mu;
  std::condition_variable cv;
  std::wstring text;
  bool visible = false;
  HWND fg = nullptr;
  HWND hwnd = nullptr;
  bool started = false;
};
static CloudHintState &cloud_hint() {
  static CloudHintState *st = new CloudHintState();
  return *st;
}

// 窗口线程独占的渲染缓存（只在 cloud_hint_apply 中访问）
struct CloudHintRenderCache {
  Gdiplus::Font *font = nullptr;
  std::wstring font_face;
  int font_point = 0;
  int font_dpi = 0;
  bool gdiplus_ok = false;
};
static CloudHintRenderCache &cloud_hint_cache() {
  static CloudHintRenderCache *c = new CloudHintRenderCache();
  return *c;
}

struct CloudCandFind {
  HWND self;
  DWORD tid;
  RECT caret;
  HWND best;
  RECT best_rc;
  long best_dist;
};
static BOOL CALLBACK cloud_enum_cand(HWND h, LPARAM lp) {
  auto *f = reinterpret_cast<CloudCandFind *>(lp);
  if (!h || h == f->self || !IsWindowVisible(h)) return TRUE;
  DWORD pid = 0;
  if (GetWindowThreadProcessId(h, &pid) != f->tid) return TRUE;
  LONG_PTR ex = GetWindowLongPtrW(h, GWL_EXSTYLE);
  if (!(ex & WS_EX_LAYERED) || !(ex & WS_EX_NOACTIVATE)) return TRUE;
  RECT r{};
  if (!GetWindowRect(h, &r)) return TRUE;
  const int w = r.right - r.left, hgt = r.bottom - r.top;
  if (w < 40 || hgt < 20 || w > 1600 || hgt > 1000) return TRUE;
  long dx = 0, dy = 0;
  if (f->caret.left > r.right) dx = f->caret.left - r.right;
  else if (r.left > f->caret.right) dx = r.left - f->caret.right;
  if (f->caret.bottom < r.top) dy = r.top - f->caret.bottom;
  else if (r.bottom < f->caret.top) dy = f->caret.top - r.bottom;
  long dist = dx * 4 + dy;
  if (!f->best || dist < f->best_dist) {
    f->best = h;
    f->best_rc = r;
    f->best_dist = dist;
  }
  return TRUE;
}

static void cloud_hint_measure(Gdiplus::Font *font,
                               const std::wstring &text,
                               int *w,
                               int *h) {
  Gdiplus::Bitmap bmp(1, 1, PixelFormat32bppPARGB);
  Gdiplus::Graphics g(&bmp);
  Gdiplus::StringFormat fmt(Gdiplus::StringFormat::GenericTypographic());
  fmt.SetFormatFlags(fmt.GetFormatFlags() | Gdiplus::StringFormatFlagsNoWrap |
                     Gdiplus::StringFormatFlagsMeasureTrailingSpaces);
  Gdiplus::RectF box;
  g.MeasureString(text.c_str(), (INT)text.size(), font, Gdiplus::PointF(0, 0),
                  &fmt, &box);
  *w = (int)std::ceil(box.Width);
  *h = (int)std::ceil(box.Height);
}

struct CloudRect {
  int left = 0, top = 0, right = 0, bottom = 0;
  int Width() const { return right - left; }
  int Height() const { return bottom - top; }
  CloudRect() = default;
  CloudRect(int l, int t, int r, int b) : left(l), top(t), right(r), bottom(b) {}
};

static void cloud_hint_round_path(Gdiplus::GraphicsPath &p,
                                  const CloudRect &rc,
                                  int rad) {
  int w = rc.Width(), h = rc.Height();
  if (rad > w / 2) rad = w / 2;
  if (rad > h / 2) rad = h / 2;
  if (rad <= 0) {
    p.AddRectangle(Gdiplus::Rect(rc.left, rc.top, w, h));
    return;
  }
  const Gdiplus::REAL d = (Gdiplus::REAL)(rad * 2);
  p.AddArc((Gdiplus::REAL)rc.left, (Gdiplus::REAL)rc.top, d, d, 180, 90);
  p.AddArc((Gdiplus::REAL)(rc.right - rad * 2), (Gdiplus::REAL)rc.top, d, d,
           270, 90);
  p.AddArc((Gdiplus::REAL)(rc.right - rad * 2),
           (Gdiplus::REAL)(rc.bottom - rad * 2), d, d, 0, 90);
  p.AddArc((Gdiplus::REAL)rc.left, (Gdiplus::REAL)(rc.bottom - rad * 2), d, d,
           90, 90);
  p.CloseFigure();
}

static void cloud_hint_render(HWND hwnd,
                              const std::wstring &text,
                              const CloudHintStyle &style,
                              int dpi,
                              int win_w,
                              int win_h,
                              int offset_x,
                              int offset_y,
                              const CloudRect &content_rc) {
  HDC screen = ::GetDC(nullptr);
  if (!screen) return;
  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = win_w;
  bmi.bmiHeader.biHeight = -win_h;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;
  void *bits = nullptr;
  HBITMAP hbmp =
      CreateDIBSection(screen, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (!hbmp || !bits) {
    if (hbmp) DeleteObject(hbmp);
    ::ReleaseDC(nullptr, screen);
    return;
  }
  memset(bits, 0, (size_t)win_w * win_h * 4);
  HDC memdc = CreateCompatibleDC(screen);
  HGDIOBJ old = SelectObject(memdc, hbmp);
  CloudHintRenderCache &cache = cloud_hint_cache();
  {
    Gdiplus::Bitmap bmp(win_w, win_h, win_w * 4, PixelFormat32bppPARGB,
                        (BYTE *)bits);
    Gdiplus::Graphics g(&bmp);
    g.SetSmoothingMode(Gdiplus::SmoothingModeHighQuality);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAlias);
    g.SetCompositingMode(Gdiplus::CompositingModeSourceOver);
    g.SetCompositingQuality(Gdiplus::CompositingQualityHighQuality);
    const double scale = dpi / 96.0;
    auto S = [&](int v) { return (int)std::lround((double)v * scale); };
    const int radius = std::max(0, S(style.round_corner));
    const int border = std::max(0, S(style.border));
    const int blur_rad = std::max(0, S(style.shadow_radius));
    // 阴影（开启 shadow_radius/shadow_color 时；内窗以柔和外扩近似高斯模糊）
    if (blur_rad > 0 && !cloud_hint_color_transparent(style.shadow_color)) {
      const int ox = S(style.shadow_offset_x);
      const int oy = S(style.shadow_offset_y);
      const int alpha = (int)((style.shadow_color >> 24) & 0xff);
      const BYTE r = (BYTE)(style.shadow_color & 0xff);
      const BYTE gg = (BYTE)((style.shadow_color >> 8) & 0xff);
      const BYTE b = (BYTE)((style.shadow_color >> 16) & 0xff);
      for (int pass = 0; pass < 2; ++pass) {
        int grow = pass == 0 ? blur_rad : blur_rad / 2;
        int a = pass == 0 ? alpha / 3 : alpha / 2;
        CloudRect sr(offset_x + ox - grow, offset_y + oy - grow,
                     content_rc.right + ox + grow,
                     content_rc.bottom + oy + grow);
        Gdiplus::GraphicsPath spath;
        cloud_hint_round_path(spath, sr, radius + grow / 2);
        Gdiplus::SolidBrush sbrush(Gdiplus::Color::MakeARGB((BYTE)a, r, gg, b));
        g.FillPath(&sbrush, &spath);
      }
      CloudRect sr(offset_x + ox, offset_y + oy, content_rc.right + ox,
                   content_rc.bottom + oy);
      Gdiplus::GraphicsPath spath;
      cloud_hint_round_path(spath, sr, radius);
      Gdiplus::SolidBrush sbrush(Gdiplus::Color::MakeARGB((BYTE)alpha, r, gg, b));
      g.FillPath(&sbrush, &spath);
    }
    // 背景 + 边框（与候选窗同款：圆角背景 + border 宽度描边）
    {
      Gdiplus::GraphicsPath path;
      cloud_hint_round_path(path, content_rc, radius);
      if (!cloud_hint_color_transparent(style.back_color)) {
        Gdiplus::SolidBrush bg(cloud_hint_gdi_color(style.back_color));
        g.FillPath(&bg, &path);
      }
      if (border > 0 && !cloud_hint_color_transparent(style.border_color)) {
        Gdiplus::Pen pen(cloud_hint_gdi_color(style.border_color),
                         (Gdiplus::REAL)border);
        g.DrawPath(&pen, &path);
      }
    }
    // 文本
    if (cache.font) {
      const int margin_x = std::max(0, S(std::abs(style.margin_x)));
      const int margin_y = std::max(0, S(std::abs(style.margin_y)));
      Gdiplus::RectF tr((Gdiplus::REAL)(content_rc.left + margin_x),
                        (Gdiplus::REAL)(content_rc.top + margin_y),
                        (Gdiplus::REAL)std::max(0, content_rc.Width() -
                                                       margin_x * 2),
                        (Gdiplus::REAL)std::max(0, content_rc.Height() -
                                                       margin_y * 2));
      Gdiplus::StringFormat fmt(Gdiplus::StringFormat::GenericTypographic());
      fmt.SetFormatFlags(fmt.GetFormatFlags() |
                         Gdiplus::StringFormatFlagsNoWrap |
                         Gdiplus::StringFormatFlagsMeasureTrailingSpaces);
      fmt.SetAlignment(Gdiplus::StringAlignmentNear);
      fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
      fmt.SetTrimming(Gdiplus::StringTrimmingEllipsisCharacter);
      int tc = style.text_color;
      if (cloud_hint_color_transparent(tc)) tc = 0xff000000;
      Gdiplus::SolidBrush brush(cloud_hint_gdi_color(tc));
      g.DrawString(text.c_str(), (INT)text.size(), cache.font, tr, &fmt,
                   &brush);
    }
  }
  BLENDFUNCTION bf{AC_SRC_OVER, 0, 0xFF, AC_SRC_ALPHA};
  POINT src{0, 0};
  // 必须显式传 dst/size：分层窗创建时表面 0x0，SetWindowPos 不改变分层表面，
  // 传 NULL 会返回 TRUE 但什么也不显示（2026-12-16 实测）。
  RECT wr{};
  GetWindowRect(hwnd, &wr);
  POINT dst{wr.left, wr.top};
  SIZE sz{win_w, win_h};
  UpdateLayeredWindow(hwnd, screen, &dst, &sz, memdc, &src, 0, &bf,
                      ULW_ALPHA);
  SelectObject(memdc, old);
  DeleteDC(memdc);
  DeleteObject(hbmp);
  ::ReleaseDC(nullptr, screen);
}

static void cloud_hint_apply(HWND hwnd) {
  CloudHintState &st = cloud_hint();
  std::wstring text;
  bool want = false;
  HWND fg = nullptr;
  {
    std::lock_guard<std::mutex> lk(st.mu);
    text = st.text;
    want = st.visible;
    fg = st.fg;
  }
  if (!want || text.empty()) {
    ShowWindow(hwnd, SW_HIDE);
    return;
  }
  CloudHintStyle style = cloud_hint_style_snapshot();
  RECT caret{};
  DWORD pid = 0;
  DWORD tid = fg ? GetWindowThreadProcessId(fg, &pid) : 0;
  bool have_caret = false;
  if (tid) {
    GUITHREADINFO gti{sizeof(GUITHREADINFO)};
    if (GetGUIThreadInfo(tid, &gti) && gti.rcCaret.right > gti.rcCaret.left) {
      caret = gti.rcCaret;
      have_caret = true;
    }
  }
  if (!have_caret) {
    POINT pt{};
    GetCursorPos(&pt);
    caret = {pt.x, pt.y, pt.x + 2, pt.y + 18};
  }
  CloudCandFind cf{};
  cf.self = hwnd;
  cf.tid = tid;
  cf.caret = caret;
  cf.best_dist = 0x7fffffff;
  if (tid) EnumWindows(&cloud_enum_cand, (LPARAM)&cf);

  RECT work{};
  RECT ref = cf.best ? cf.best_rc : caret;
  HMONITOR mon = MonitorFromRect(&ref, MONITOR_DEFAULTTONEAREST);
  int dpi = 96;
  if (mon) {
    MONITORINFO mi{sizeof(MONITORINFO)};
    if (GetMonitorInfoW(mon, &mi)) work = mi.rcWork;
  }
  {
    UINT d = hwnd ? GetDpiForWindow(hwnd) : 0;
    if (d > 0) dpi = (int)d;
  }
  CloudHintRenderCache &cache = cloud_hint_cache();
  if (!cache.font || cache.font_face != style.font_face ||
      cache.font_point != style.font_point || cache.font_dpi != dpi) {
    if (cache.font) delete cache.font;
    cache.font = cloud_hint_build_font(style.font_face, style.font_point, dpi);
    cache.font_face = style.font_face;
    cache.font_point = style.font_point;
    cache.font_dpi = dpi;
  }
  const double scale = dpi / 96.0;
  auto S = [&](int v) { return (int)std::lround((double)v * scale); };
  const int margin_x = std::max(1, S(std::abs(style.margin_x)));
  const int margin_y = std::max(1, S(std::abs(style.margin_y)));
  const int border = std::max(0, S(style.border));
  const int shadow_radius = std::max(0, S(style.shadow_radius));
  const int shadow_ox = S(style.shadow_offset_x);
  const int shadow_oy = S(style.shadow_offset_y);
  int offset_x = 0, offset_y = 0;
  if (shadow_radius != 0) {
    offset_x = std::abs(shadow_ox) + shadow_radius * 2;
    offset_y = std::abs(shadow_oy) + shadow_radius * 2;
    if (shadow_ox != 0 || shadow_oy != 0) {
      offset_x -= shadow_radius / 2;
      offset_y -= shadow_radius / 2;
    }
  }
  offset_x += border * 2;
  offset_y += border * 2;
  int tw = 0, th = 0;
  if (cache.font) cloud_hint_measure(cache.font, text, &tw, &th);
  const int max_w = (int)std::lround(520.0 * scale);
  if (tw + margin_x * 2 > max_w) tw = std::max(0, max_w - margin_x * 2);
  if (th <= 0)
    th = (int)std::ceil((double)(style.font_point > 0 ? style.font_point : 12) *
                        dpi / 72.0);
  int inner_w = tw + margin_x * 2;
  const int min_w = std::abs(S(style.min_width));
  if (min_w > 0 && inner_w < min_w) inner_w = min_w;
  int inner_h = th + margin_y * 2;
  const int min_h = std::abs(S(style.min_height));
  if (min_h > 0 && inner_h < min_h) inner_h = min_h;
  const int box_w = inner_w + offset_x * 2;
  const int box_h = inner_h + offset_y * 2;
  CloudRect content_rc(offset_x, offset_y, box_w - offset_x,
                       box_h - offset_y);
  const int gap = S(4);
  const int cw = box_w - offset_x * 2;
  const int ch = box_h - offset_y * 2;
  // 候选窗窗口矩形含分层窗四周阴影/边框外边距（与 Layout.cpp offsetX/offsetY
  // 同口径）；扣掉后才是可见候选框，提示条与可见框左对齐并紧贴。
  RECT cand_rc{};
  bool have_cand = false;
  if (cf.best) {
    cand_rc.left = cf.best_rc.left + offset_x;
    cand_rc.top = cf.best_rc.top + offset_y;
    cand_rc.right = cf.best_rc.right - offset_x;
    cand_rc.bottom = cf.best_rc.bottom - offset_y;
    have_cand =
        cand_rc.right > cand_rc.left && cand_rc.bottom > cand_rc.top;
  }
  int cx = have_cand ? cand_rc.left : caret.left;
  int cy = have_cand ? cand_rc.bottom + gap : caret.bottom + gap;
  if (work.bottom > work.top && cy + ch > work.bottom) {
    cy = (have_cand ? cand_rc.top : caret.top) - gap - ch;
  }
  if (work.right > work.left && cx + cw > work.right) cx = work.right - cw;
  if (cx < work.left) cx = work.left;
  if (cy < work.top) cy = work.top;
  const int wx = cx - offset_x;
  const int wy = cy - offset_y;
  SetWindowPos(hwnd, HWND_TOPMOST, wx, wy, box_w, box_h,
               SWP_NOACTIVATE | SWP_SHOWWINDOW);
  cloud_hint_render(hwnd, text, style, dpi, box_w, box_h, offset_x, offset_y,
                    content_rc);
}

static LRESULT CALLBACK cloud_hint_proc(HWND hwnd,
                                        UINT msg,
                                        WPARAM wp,
                                        LPARAM lp) {
  switch (msg) {
    case WM_ERASEBKGND:
      return 1;
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_PAINT: {
      PAINTSTRUCT ps{};
      HDC hdc = BeginPaint(hwnd, &ps);
      EndPaint(hwnd, &ps);
      return 0;
    }
    case WM_APP + 1:
      cloud_hint_apply(hwnd);
      return 0;
    case WM_TIMER: {
      if (wp == 1) {
        CloudHintState &st = cloud_hint();
        std::lock_guard<std::mutex> lk(st.mu);
        if (st.visible && GetForegroundWindow() != st.fg) {
          st.visible = false;
          st.text.clear();
          ShowWindow(hwnd, SW_HIDE);
        }
      }
      return 0;
    }
    default:
      return DefWindowProcW(hwnd, msg, wp, lp);
  }
}

static void cloud_hint_thread() {
  CloudHintState &st = cloud_hint();
  CloudHintRenderCache &cache = cloud_hint_cache();
  if (!cache.gdiplus_ok) {
    Gdiplus::GdiplusStartupInput gsi;
    ULONG_PTR token = 0;
    if (Gdiplus::GdiplusStartup(&token, &gsi, nullptr) == Gdiplus::Ok)
      cache.gdiplus_ok = true;
  }
  HINSTANCE hi = GetModuleHandleW(nullptr);
  WNDCLASSEXW wc{sizeof(WNDCLASSEXW)};
  wc.lpfnWndProc = &cloud_hint_proc;
  wc.hInstance = hi;
  wc.lpszClassName = L"RimeLlmCloudHintBar";
  wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  wc.style = CS_HREDRAW | CS_VREDRAW;
  RegisterClassExW(&wc);
  HWND hwnd = CreateWindowExW(
      WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT |
          WS_EX_LAYERED,
      L"RimeLlmCloudHintBar", L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, hi,
      nullptr);
  {
    std::lock_guard<std::mutex> lk(st.mu);
    st.hwnd = hwnd;
    st.started = true;
  }
  st.cv.notify_all();
  if (!hwnd) return;
  SetTimer(hwnd, 1, 120, nullptr);
  MSG m;
  while (GetMessageW(&m, nullptr, 0, 0) > 0) {
    TranslateMessage(&m);
    DispatchMessageW(&m);
  }
}

static void cloud_hint_update(int state, const std::string &text,
                              const std::string &key) {
  static const bool ui_on = [] {
    const char *e = getenv("RIME_LLM_CLOUD_HINT");
    return !(e && e[0] == '0');
  }();
  if (!ui_on) return;
  if (!g_cloud_hint_cfg.load()) {
    // 异步计算条开关关闭：只隐藏提示条，不停止后台精算。
    CloudHintState &st = cloud_hint();
    std::lock_guard<std::mutex> lk(st.mu);
    st.text.clear();
    st.visible = false;
    if (st.hwnd) PostMessageW(st.hwnd, WM_APP + 1, 0, 0);
    return;
  }
  cloud_hint_reload_style_if_changed();
  CloudHintState &st = cloud_hint();
  if (state != 1 && (state != 2 || text.empty())) {
    // 隐藏请求不创建窗口线程（首次键前的 reset 不落盘/不建窗）。
    std::lock_guard<std::mutex> lk(st.mu);
    st.text.clear();
    st.visible = false;
    if (st.hwnd) PostMessageW(st.hwnd, WM_APP + 1, 0, 0);
    return;
  }
  {
    std::unique_lock<std::mutex> lk(st.mu);
    if (!st.started) {
      st.started = true;  // 先占位，避免重复起线程
      std::thread(cloud_hint_thread).detach();
      st.cv.wait_for(lk, std::chrono::milliseconds(500),
                     [&] { return st.hwnd != nullptr; });
    }
    if (state == 1) {
      st.text = L"⟳ 精算中…";
      st.visible = true;
    } else {
      std::wstring k = cloud_u8_to_w(key);
      if (k.empty()) k = L"`";
      st.text = k + L" 精算：" + cloud_u8_to_w(text);
      st.visible = true;
    }
    st.fg = GetForegroundWindow();
    if (st.hwnd) PostMessageW(st.hwnd, WM_APP + 1, 0, 0);
  }
}

static void cloud_worker_loop();

static void lua_push_opt_int(lua_State *L, const char *key, int def,
                             int *out) {
  lua_getfield(L, 3, key);
  if (lua_isnumber(L, -1)) *out = (int)lua_tointeger(L, -1);
  lua_pop(L, 1);
  (void)def;
}
static void lua_push_opt_bool(lua_State *L, const char *key, bool def,
                              bool *out) {
  lua_getfield(L, 3, key);
  if (lua_isboolean(L, -1)) *out = lua_toboolean(L, -1) != 0;
  lua_pop(L, 1);
  (void)def;
}
static std::string lua_opt_str_field(lua_State *L, const char *key,
                                     int idx, const std::string &def) {
  lua_getfield(L, idx, key);
  std::string r = def;
  if (lua_isstring(L, -1)) r = lua_tostring(L, -1);
  lua_pop(L, 1);
  return r;
}

// llm.cloud_rebeam_submit(code, ctx, opts) → bool
// opts: input, base_top, key, beam, corr, xingma
static int lua_cloud_rebeam_submit(lua_State *L) {
  if (!g_cloud_auto_on) {
    lua_pushboolean(L, 0);
    return 1;
  }
  const char *code = luaL_optstring(L, 1, "");
  const char *ctx = luaL_optstring(L, 2, "");
  CloudJob job;
  job.code = code ? code : "";
  job.ctx = ctx ? ctx : "";
  job.input = lua_opt_str_field(L, "input", 3, job.code);
  job.base_top = lua_opt_str_field(L, "base_top", 3, "");
  job.key_disp = lua_opt_str_field(L, "key", 3, "`");
  int beam = 4;
  if (lua_istable(L, 3)) {
    lua_push_opt_int(L, "beam", 4, &beam);
    lua_push_opt_bool(L, "corr", false, &job.corr);
    lua_push_opt_bool(L, "xingma", false, &job.xingma);
  }
  job.sent_beam = beam >= 1 && beam <= 32 ? beam : 4;
  if (job.code.empty() || job.input.empty() || !g_loaded.load() ||
      !rime_llm_beam::Beam::Instance().ready()) {
    lua_pushboolean(L, 0);
    return 1;
  }
  if (!g_cloud_worker_started.load()) {
    std::lock_guard<std::mutex> lk(g_cloud_mu);
    if (!g_cloud_worker_started.load()) {
      std::thread(cloud_worker_loop).detach();
      g_cloud_worker_started.store(true);
    }
  }
  {
    std::lock_guard<std::mutex> lk(g_cloud_mu);
    ++g_cloud_gen;
    const long long gen = g_cloud_gen;
    g_cloud_cancel.store(true);
    job.gen = gen;
    g_cloud_job = job;
    g_cloud_due = std::chrono::steady_clock::now() +
                  std::chrono::milliseconds(g_cloud_quiet_ms);
    g_cloud_has_job = true;
    g_cloud_cur_input = job.input;
    g_cloud_cur_code = job.code;
    g_cloud_result_state = 1;
    g_cloud_result_gen = gen;
    g_cloud_result_text.clear();
  }
  g_cloud_cv.notify_all();
  cloud_hint_update(1, "", job.key_disp);  // 立即显示「计算中」
  lua_pushboolean(L, 1);
  return 1;
}

// llm.cloud_set_hint_enabled(on)：异步计算条开关（方案 llm_rerank/cloud_hint；
// 2026-12-15 用户令，仅整句模式）。关 = 隐藏提示条，后台精算与选重键照常。
static int lua_cloud_set_hint_enabled(lua_State *L) {
  bool on = true;
  if (lua_isboolean(L, 1)) on = lua_toboolean(L, 1) != 0;
  else if (lua_isnumber(L, 1)) on = lua_tonumber(L, 1) != 0;
  g_cloud_hint_cfg.store(on);
  if (!on) cloud_hint_update(0, "", "");
  lua_pushboolean(L, 1);
  return 1;
}

// llm.cloud_rebeam_query(input, code) → state, text
// 0=无/不匹配/关闭，1=计算中（吞键），2=就绪（提交 text）
static int lua_cloud_rebeam_query(lua_State *L) {
  const char *input = luaL_optstring(L, 1, "");
  const char *code = luaL_optstring(L, 2, "");
  int st = 0;
  std::string text;
  {
    std::lock_guard<std::mutex> lk(g_cloud_mu);
    if (g_cloud_auto_on && input && code &&
        g_cloud_cur_input == input && g_cloud_cur_code == code &&
        g_cloud_result_gen == g_cloud_gen) {
      if (g_cloud_result_state == 1) st = 1;
      else if (g_cloud_result_state == 2 && !g_cloud_result_text.empty()) {
        st = 2;
        text = g_cloud_result_text;
      }
    }
  }
  lua_pushinteger(L, st);
  lua_pushstring(L, text.c_str());
  return 2;
}

// llm.cloud_rebeam_reset()：取消在途任务、清结果与提示（提交/退出组合）
static int lua_cloud_rebeam_reset(lua_State *L) {
  {
    std::lock_guard<std::mutex> lk(g_cloud_mu);
    ++g_cloud_gen;
    g_cloud_cancel.store(true);
    g_cloud_has_job = false;
    g_cloud_result_state = 0;
    g_cloud_result_gen = g_cloud_gen;
    g_cloud_result_text.clear();
    g_cloud_cur_input.clear();
    g_cloud_cur_code.clear();
    g_cloud_cv.notify_all();
  }
  cloud_hint_update(0, "", "");
  lua_pushboolean(L, 1);
  return 1;
}

static void cloud_worker_loop() {
  for (;;) {
    CloudJob job;
    {
      std::unique_lock<std::mutex> lk(g_cloud_mu);
      while (!g_cloud_has_job) g_cloud_cv.wait(lk);
      job = g_cloud_job;
      g_cloud_has_job = false;
      for (;;) {
        if (job.gen != g_cloud_gen) break;
        if (std::chrono::steady_clock::now() >= g_cloud_due) break;
        g_cloud_cv.wait_until(lk, g_cloud_due);
        if (g_cloud_has_job) {
          job = g_cloud_job;
          g_cloud_has_job = false;
        }
      }
      if (job.gen != g_cloud_gen) continue;
      g_cloud_cancel.store(false);
    }
    bool ok = false;
    rime_llm_beam::Result r;
    if (g_loaded.load() && g_ctx && g_vocab &&
        rime_llm_beam::Beam::Instance().ready()) {
      std::lock_guard<std::mutex> lk(g_mutex);
      if (!g_cloud_cancel.load()) {
        auto ids = ctx_ids_with_prefix(job.ctx.c_str(), "", nullptr);
        if (!ids.empty() && g_vocab) {
          const int vs = llama_vocab_n_tokens(g_vocab);
          float m = 0.0f;
          double lse = 0.0;
          const float *cl = ensure_ctx_kv(ids, vs, m, lse);
          if (cl) {
            std::vector<float> root(cl, cl + vs);
            std::vector<uint32_t> beam_ids(ids.begin(), ids.end());
            ok = rime_llm_beam::Beam::Instance().RunFull(
                job.code, beam_ids, root, nullptr, &g_cloud_cancel,
                g_cloud_deadline_ms, 10, job.corr && !job.xingma, &r);
          }
        }
      }
    }
    const bool cancelled = g_cloud_cancel.load();
    {
      std::lock_guard<std::mutex> lk(g_cloud_mu);
      if (job.gen != g_cloud_gen) continue;
      if (ok && r.ok && !r.sentences.empty() && !cancelled &&
          !r.sentences[0].text.empty()) {
        g_cloud_result_state = 2;
        g_cloud_result_gen = job.gen;
        g_cloud_result_text = r.sentences[0].text;
        g_cloud_result_p = !r.sentence_p.empty() ? r.sentence_p[0] : r.pfull;
      } else {
        g_cloud_result_state = 0;
        g_cloud_result_gen = job.gen;
        g_cloud_result_text.clear();
      }
    }
    if (ok && r.ok && !r.sentences.empty() && !cancelled &&
        !r.sentences[0].text.empty()) {
      if (r.sentences[0].text != job.base_top)
        cloud_hint_update(2, r.sentences[0].text, job.key_disp);
      else
        cloud_hint_update(0, "", "");
    } else {
      cloud_hint_update(0, "", "");
    }
  }
}

// ============================================================
// Lua API
// ============================================================
static int lua_prepare(lua_State * L) {
    // 懒加载触发点（2026-08-31 修 model_path 不生效）：加载不在 luaopen
    // 急切启动——那时 lua 侧还没把 schema 的 model_path 写进来，加载线程
    // 会拿默认路径开跑，配置形同虚设。首个触发方是 processor 的 prepare
    //（其 lua 在 require 后、prepare 前已设好 model_path），score 是兜底。
    if (!g_loaded.load()) {
        if (!g_loading.load()) load_model_async();
        lua_pushboolean(L, 0);
        return 1;
    }
    const char * context = luaL_checkstring(L, 1);
    auto ctx_ids = ctx_ids_with_prefix(context, luaL_optstring(L, 2, ""));
    if (ctx_ids.empty()) {
        lua_pushboolean(L, 0);
        return 1;
    }
    request_prepare_ids(std::move(ctx_ids));
    lua_pushboolean(L, 1);
    return 1;
}

// 提交后预热下一窗（2026-12-02）：文本 = 本次提交文本（可多段/整句）。
// 应用上文（g_win_app）在提交前是“不含组合区”的；提交文本里包含组合区
// 已确认段，拼上去正好是提交后的应用上文——不重复计。
// 超 cap 时在这里就把“重置到末 max_ctx”的 20-token prefill 后台做掉，
// 下一键的 ensure_ctx_kv 直接命中（S1≈0）；预测错（外部编辑）由下一窗
// 的实际上文自动纠正，最多白做一次 prefill。
static int lua_plan_commit(lua_State * L) {
    // 证据链入链（2026-12-22）：提交文本 = 上文快照的证据（lua 侧
    // commit_history 同源），先于下方一切早退登记——未加载/首词同样入链
    {
        const char * raw = luaL_optstring(L, 1, "");
        if (raw && *raw && !strip_ws(raw).empty()) {
            std::lock_guard<std::mutex> lk(ctxlink::g_mu);
            ctxlink::g_ev.append(raw, GetTickCount64());
        }
    }
    if (!g_loaded.load()) {
        lua_pushboolean(L, 0);
        return 1;
    }
    std::string add = strip_ws(luaL_optstring(L, 1, ""));
    if (add.empty()) {
        lua_pushboolean(L, 0);
        return 1;
    }
    std::string app;
    {
        std::lock_guard<std::mutex> lk(g_win_mu);
        if (g_win_app.empty()) {   // 还没有过窗口（首词）：交给下一键
            lua_pushboolean(L, 0);
            return 1;
        }
        app = g_win_app + add;
    }
    auto ids = win_ids_for(app);   // 推进状态：增长 / 超 cap 重置到末 max_ctx
    if (ids.empty()) {
        lua_pushboolean(L, 0);
        return 1;
    }
    log_msg("plan: commit ctx_tok=%d cap=%d", (int)ids.size(), kCtxCap);
    request_prepare_ids(std::move(ids));
    lua_pushboolean(L, 1);
    return 1;
}

// Chime 词表 unk 的 token id（2026-12-14 单字排序，与源码 llm_filter 同构）：
// 按词面 "<unk>" 识别一次并缓存（Chime 实际 id=1 但 unk 属性位没标——
// 12.05-3 段显守卫同源问题）。查不到（非 Chime 词表/未加载）返回 -1。
static llama_token unk_token_id() {
    static llama_token id = [] {
        if (!g_vocab) return (llama_token)-1;
        const int n = llama_vocab_n_tokens(g_vocab);
        for (int t = 0; t < n; t++) {
            const char * s = llama_vocab_get_text(g_vocab, (llama_token)t);
            if (s && strcmp(s, "<unk>") == 0) return (llama_token)t;
        }
        return (llama_token)-1;
    }();
    return id;
}

static int lua_score(lua_State * L) {
    if (!g_loaded.load()) {
        if (!g_loading.load()) load_model_async();
        lua_pushnil(L);
        return 1;
    }

    const char * context = luaL_checkstring(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);

    std::vector<std::string> cand_texts;
    int n = (int)luaL_len(L, 2);
    if (n < 2) { lua_pushnil(L); return 1; }
    if (n > 96) n = 96;   // 2026-11-26：候选输入上限与 seq 上限解耦
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 2, i);
        const char * s = lua_tostring(L, -1);
        if (s) cand_texts.push_back(s);
        lua_pop(L, 1);
    }
    if (cand_texts.size() < 2) { lua_pushnil(L); return 1; }

    std::string ctx_used;
    std::vector<llama_token> ctx_ids =
        ctx_ids_with_prefix(context, luaL_optstring(L, 3, ""), &ctx_used);
    if (ctx_ids.empty()) { lua_pushnil(L); return 1; }

    std::vector<std::vector<llama_token>> cand_ids;
    std::vector<std::string> cand_segs;  // token 边界段显（协议 v7 调试）
    cand_segs.reserve(cand_texts.size());
    for (auto & s : cand_texts) {
        auto ids = tokenize(s.c_str());
        if (ids.empty()) ids.push_back(0);
        cand_ids.push_back(ids);
        cand_segs.push_back(token_seg_display(ids));
    }

    std::vector<double> scores;
    std::vector<std::array<double, 3>> ce3;
    bool prep_hit = false;
    try {
        score_batch(ctx_ids, cand_ids, scores, &ce3, &prep_hit);
    } catch (...) {
        log_msg("ERROR: exception in score_batch");
        lua_pushnil(L);
        return 1;
    }

    // unk 候选置哨兵（2026-12-14 用户令「单字排序」，源码 llm_filter 同构）：
    // 词表外字 tokenize 成 unk（单 token），CE1(unk) 恒定且低于常用字（实测
    // luna kuan：髖寛窾梡 全 9.32 < 宽 11.23）——CE 升序键会把词表外字顶到
    // 常用字前面（宽被埋两页外）。词表外 = LM 无法判字 → 无证据：lua 侧
    // `v > -1e9` 检查自然跳过（cov=0，保持引擎原序）。
    {
        const llama_token unk = unk_token_id();
        if (unk >= 0)
            for (size_t i = 0; i < cand_ids.size(); i++)
                for (llama_token t : cand_ids[i])
                    if (t == unk) { scores[i] = -1e9; break; }
    }

    // 按分数降序排列
    std::vector<int> order(scores.size());
    for (int i = 0; i < (int)order.size(); i++) order[i] = i;
    std::sort(order.begin(), order.end(),
              [&](int a, int b) { return scores[a] > scores[b]; });

    g_last_scores = scores;
    g_last_cands  = cand_texts;
    g_last_ce3    = ce3;
    g_last_seg    = std::move(cand_segs);
    g_last_prep_hit = prep_hit;

    lua_newtable(L);
    for (int i = 0; i < (int)order.size(); i++) {
        lua_pushstring(L, cand_texts[order[i]].c_str());
        lua_rawseti(L, -2, i + 1);
    }
    lua_pushstring(L, ctx_used.c_str());
    lua_setfield(L, -2, "ctx_used");
    return 1;
}

// 墙钟毫秒（研究/基准用；steady_clock 单调，差值有效）
static int lua_now_ms(lua_State * L) {
    auto t = std::chrono::steady_clock::now().time_since_epoch();
    lua_pushnumber(L, std::chrono::duration<double, std::milli>(t).count());
    return 1;
}

static int lua_get_scores(lua_State * L) {
    std::lock_guard<std::mutex> lock(g_mutex);
    lua_newtable(L);
    for (size_t i = 0; i < g_last_cands.size(); i++) {
        lua_pushnumber(L, g_last_scores[i]);
        lua_setfield(L, -2, g_last_cands[i].c_str());
    }
    return 1;
}

// 上次 score 的 CE 三分量（2026-11-11 调试窗口协议 v2）：text → {c1, c2, c3}
// ——未乘 kCeW 权重的原始分量；缺 token / 评分失败位 = nil（lua 侧显示空）
static int lua_get_ce3(lua_State * L) {
    std::lock_guard<std::mutex> lock(g_mutex);
    lua_newtable(L);
    for (size_t i = 0; i < g_last_cands.size(); i++) {
        const auto & t = g_last_ce3[i];
        lua_createtable(L, 3, 0);
        for (int k = 0; k < 3; k++) {
            if (t[k] == t[k] && t[k] > -1e9) {   // NaN / 哨兵 → 不设（nil）
                lua_pushnumber(L, t[k]);
                lua_rawseti(L, -2, k + 1);
            }
        }
        lua_setfield(L, -2, g_last_cands[i].c_str());
    }
    return 1;
}

// 上次 score 的候选 token 边界段显（2026-11-21 调试窗口协议 v7）：
// text → "cm/ak"——段只落在 token 边界 ∩ 字符边界（单 token 多字不劈，
// 字内多 token 合并不劈字）；旧 DLL 无此函数时 lua 侧静默缺省
//（"词"列显示原词）。
static int lua_get_seg(lua_State * L) {
    std::lock_guard<std::mutex> lock(g_mutex);
    lua_newtable(L);
    for (size_t i = 0; i < g_last_cands.size(); i++) {
        lua_pushstring(L, g_last_seg[i].c_str());
        lua_setfield(L, -2, g_last_cands[i].c_str());
    }
    return 1;
}

// llm.tok_count(texts) → { [text] = ntok }：只算 token 数（不 decode），
// 2026-11-26：过滤侧按 CE 预算选候选用（1-token 候选免费）。
static int lua_tok_count(lua_State * L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    int n = (int)luaL_len(L, 1);
    if (n > 96) n = 96;
    lua_newtable(L);
    // 模型未就绪：不 tokenize（g_pieces 可能尚在装载——g_tok_greedy 先于
    // g_pieces 置位，越过 g_loaded 读会撞上半成品表），回空表
    if (!g_loaded.load()) return 1;
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        const char *s = lua_tostring(L, -1);
        lua_pop(L, 1);
        int nt = 0;
        if (s && *s) {
            auto ids = tokenize(s);
            nt = (int)ids.size();
        }
        const char *key = (s && *s) ? s : "";
        lua_pushstring(L, key);
        lua_pushinteger(L, nt);
        lua_settable(L, -3);
    }
    return 1;
}

// llm.tok_ids(texts) → { [text] = {id,...} }：token id 序列（不 decode）。
// 2026-12-03：过滤侧按「前 ce_cands + CE 免费候选」选窗——免费判定需要
// 前缀行（token id 序列）而非仅 token 数。
static int lua_tok_ids(lua_State * L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    int n = (int)luaL_len(L, 1);
    if (n > 96) n = 96;
    lua_newtable(L);
    if (!g_loaded.load()) return 1;   // 同 lua_tok_count：未就绪回空表
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        const char *s = lua_tostring(L, -1);
        lua_pop(L, 1);
        const char *key = (s && *s) ? s : "";
        lua_pushstring(L, key);
        if (s && *s) {
            auto ids = tokenize(s);
            lua_createtable(L, (int)ids.size(), 0);
            for (size_t k = 0; k < ids.size(); k++)
                lua_pushinteger(L, (lua_Integer)ids[k]),
                    lua_rawseti(L, -2, (int)k + 1);
        } else {
            lua_newtable(L);
        }
        lua_settable(L, -3);
    }
    return 1;
}

static int lua_is_ready(lua_State * L) {
    lua_pushboolean(L, g_loaded.load() ? 1 : 0);
    return 1;
}

// 光标上文（四层上文的前三层，2026-09-10）：成功返回 (text, "edit"|"com"|"uia")，
// 无可用快照返回 nil —— lua 侧回落 commit_history。
// COM/UIA/Edit 调用全部在后台线程（本函数只读 mutex 快照 + 前台窗口/焦点
// 控件判定，按键路径零阻塞）。2026-12-22 起快照须过证据链一致性门。
static int lua_llm_context(lua_State * L) {
    ctxlink::ensure_started();
    std::string text;
    const char * src = nullptr;
    if (ctxlink::pick(text, src)) {
        lua_pushstring(L, text.c_str());
        lua_pushstring(L, src);
        return 2;
    }
    lua_pushnil(L);
    return 1;
}

// commit 后触发：立即刷新 COM/UIA 快照（新词已入文档/控件，读链 ~6-13ms
// 异步完成，下一键即有新鲜上文）。
// 2026-11-18：带参数 1 时同时登记"快照刷新后立刻预解码"——kick 到快照更新
// 之间 ~50ms，按键路径此刻读到的还是旧文本，用它 prepare 会与满码 score 的
// ctx 不同源（真机 4 连 miss 的根因）。登记后由 ctxlink 线程在发布新鲜快照
// 的那一刻用同一份文本预解码。
static int lua_kick_context(lua_State * L) {
    ctxlink::kick();
    if (lua_toboolean(L, 1)) {
        ctxlink::g_prep_after_publish++;
    }
    return 0;
}

// 编辑键/点击信号（2026-09-12 信号层统一）：失效 COM/UIA 快照 + kick
// 延迟重读（语义见 ctxlink::edit_reset）。processor 在编辑键与点击检测
// 分支调用——快照制的失效信号不再只有 commit。
static int lua_edit_reset_context(lua_State * L) {
    ctxlink::ensure_started();
    ctxlink::edit_reset();
    return 0;
}

// 前台窗口切换检测（跨应用，2026-09-11）：插件版 lua 无焦点事件，经此
// 让 processor 在切换后重置历史上文（对齐源码版 focus:switch reset 语义
// ——真机踩坑：切新文档首词用旧窗口历史冒充上文标 AI·历史）。
// pid+HWND 双比对（2026-09-12）：仅比 pid 挡不住同应用多窗/多标签切换
// （Chrome 双窗、Win11 记事本标签，pid 相同），旧窗历史照样冒充；HWND
// 级对齐源码版 TSF prevFocus!=focus。候选窗不抢前台，打字中不误触。
static int lua_fg_changed(lua_State * L) {
    static DWORD last_pid = 0;
    static HWND last_hwnd = nullptr;
    DWORD cur_pid = ctxlink::foreground_pid();
    HWND cur_hwnd = GetForegroundWindow();
    bool changed = (last_pid != 0 && cur_pid != 0 &&
                    (cur_pid != last_pid || cur_hwnd != last_hwnd));
    last_pid = cur_pid;
    last_hwnd = cur_hwnd;
    // 切窗 = lua 侧 reset_history（processor 同分支）→ 证据链同步清空
    if (changed) {
        std::lock_guard<std::mutex> lk(ctxlink::g_mu);
        ctxlink::g_ev.clear();
    }
    lua_pushboolean(L, changed ? 1 : 0);
    return 1;
}

// 鼠标点击检测（2026-09-11 深夜用户定案：鼠标移动主要靠点击检测——
// 任何点击=光标可能移动→清历史上文兜底，不做例外排除——候选窗/工具
// 栏点击也清，上下文宁可变短不可错）。2026-09-12 起 processor 在点击
// 分支同时调 edit_reset_context 失效快照+重读（真文快照也是旧时刻的，
// 点击移光标后同样冒充）。
// GetAsyncKeyState LSB=自本进程上次查询以来按下过，专为轮询设计；
// 首次调用建立基线防进程历史点击误报。
static int lua_click_happened(lua_State * L) {
    static bool inited = false;
    short b = GetAsyncKeyState(VK_LBUTTON) | GetAsyncKeyState(VK_RBUTTON) |
              GetAsyncKeyState(VK_MBUTTON);
    bool clicked = inited && (b & 1);
    inited = true;
    lua_pushboolean(L, clicked ? 1 : 0);
    return 1;
}

// ============================================================
// 编码模式匹配（2026-09-30 取代 min_code_len/max_code_len 区间）
// ============================================================
// match_code(pattern, code) -> bool
//   全串匹配（与 Rime 自身 speller/auto_select_pattern 的语义一致，
//   其实现为 boost::regex_match）。这里用 std::regex（MSVC 标准库，
//   零新依赖）承载同一套 ECMAScript 语法——用户写的 .{4} / .{4,} /
//   .{3,4} / [abcde]{4} 在 boost 与 std::regex 下等价。
//   语义约定：
//     - 模式为空或 nil → 视为「总是匹配」（回退默认 .{4} 由调用方决定）
//     - 模式非法（编译异常）→ 回退默认模式并记日志，不抛给 lua
//     - 匹配对象是**输入编码串**（非候选词）
//   性能：仅当模式字符串变化时重新编译（用户改配置才触发）。
static const char *kDefaultCodePattern = ".{4}";  // 恰 4 码 = 原 min_code_len=4

// ensure_dir(path) -> bool（2026-11-21）：rime-lua 无 mkdir，lua 侧记录
// 文件收进用户文件夹 llm_rerank 子目录后，迁移/首写前用它建目录。
// 已存在 = true（幂等）。函数注册 setfield 直挂（同 match_code）。
static int lua_ensure_dir(lua_State * L) {
    const char *dir = luaL_checkstring(L, 1);
    if (!dir || !*dir || strlen(dir) >= MAX_PATH) {
        lua_pushboolean(L, 0);
        return 1;
    }
    BOOL ok = CreateDirectoryA(dir, nullptr);
    lua_pushboolean(L, (ok || GetLastError() == ERROR_ALREADY_EXISTS) ? 1 : 0);
    return 1;
}

static int lua_match_code(lua_State * L) {
    const char * pat = luaL_optstring(L, 1, NULL);
    const char * code = luaL_optstring(L, 2, "");
    if (!pat || !*pat) {          // 空模式 = 总是匹配
        lua_pushboolean(L, 1);
        return 1;
    }
    static std::string  last_pat;
    static std::regex   re;
    static bool         re_valid = false;
    if (last_pat != pat || (!re_valid && last_pat.empty())) {
        last_pat = pat;
        try {
            re = std::regex(pat, std::regex::ECMAScript);
            re_valid = true;
        } catch (const std::regex_error & e) {
            log_msg("[match_code] invalid pattern '%s' (%s) -> fallback '%s'",
                    pat, e.what(), kDefaultCodePattern);
            try {
                last_pat = kDefaultCodePattern;
                re = std::regex(kDefaultCodePattern, std::regex::ECMAScript);
                re_valid = true;
            } catch (...) {
                re_valid = false;
            }
        }
    }
    bool ok = false;
    if (re_valid) {
        try {
            ok = std::regex_match(std::string(code), re);
        } catch (...) {
            ok = false;
        }
    }
    lua_pushboolean(L, ok ? 1 : 0);
    return 1;
}

// ============================================================
// 实时调试行广播（2026-11-10）：live_write(line) — lua 侧拼好一行协议
// 文本（V/L/C/S/E/R），C++ 只负责管道广播。旧 DLL 无此函数时 lua 侧
// type 检查容错跳过（向后兼容）。
// ============================================================
static int lua_live_write(lua_State * L) {
    const char * line = luaL_optstring(L, 1, NULL);
    if (line && *line)
        live_broadcast(line);
    return 0;
}

// ============================================================
// __index / __newindex
// ============================================================
static int lua_index(lua_State * L) {
    const char * key = luaL_checkstring(L, 2);
    if (strcmp(key, "is_ready") == 0)       lua_pushcfunction(L, lua_is_ready);
    else if (strcmp(key, "get_scores") == 0) lua_pushcfunction(L, lua_get_scores);
    else if (strcmp(key, "get_ce3") == 0)    lua_pushcfunction(L, lua_get_ce3);
    else if (strcmp(key, "get_seg") == 0)    lua_pushcfunction(L, lua_get_seg);
    else if (strcmp(key, "prep_hit") == 0)   lua_pushboolean(L, g_last_prep_hit ? 1 : 0);
    else if (strcmp(key, "score") == 0)     lua_pushcfunction(L, lua_score);
    else if (strcmp(key, "prepare") == 0)   lua_pushcfunction(L, lua_prepare);
    else if (strcmp(key, "llm_context") == 0)    lua_pushcfunction(L, lua_llm_context);
    else if (strcmp(key, "kick_context") == 0)   lua_pushcfunction(L, lua_kick_context);
    else if (strcmp(key, "edit_reset_context") == 0) lua_pushcfunction(L, lua_edit_reset_context);
    else if (strcmp(key, "fg_changed") == 0)     lua_pushcfunction(L, lua_fg_changed);
    else if (strcmp(key, "click_happened") == 0) lua_pushcfunction(L, lua_click_happened);
    else if (strcmp(key, "live_write") == 0)     lua_pushcfunction(L, lua_live_write);
    else if (strcmp(key, "async_submit") == 0)   lua_pushcfunction(L, lua_async_submit);
    else if (strcmp(key, "async_wait") == 0)     lua_pushcfunction(L, lua_async_wait);
    else if (strcmp(key, "async_poll") == 0)     lua_pushcfunction(L, lua_async_poll);
    else if (strcmp(key, "async_cancel") == 0)   lua_pushcfunction(L, lua_async_cancel);
    else if (strcmp(key, "cloud_rebeam_submit") == 0) lua_pushcfunction(L, lua_cloud_rebeam_submit);
    else if (strcmp(key, "cloud_rebeam_query") == 0)  lua_pushcfunction(L, lua_cloud_rebeam_query);
    else if (strcmp(key, "cloud_rebeam_reset") == 0)  lua_pushcfunction(L, lua_cloud_rebeam_reset);
    else if (strcmp(key, "cloud_set_hint_enabled") == 0) lua_pushcfunction(L, lua_cloud_set_hint_enabled);
    else if (strcmp(key, "model_path") == 0) lua_pushstring(L, g_model_path.c_str());
    else if (strcmp(key, "max_ctx") == 0)   lua_pushinteger(L, g_max_ctx_tokens);
    else if (strcmp(key, "n_threads") == 0) lua_pushinteger(L, g_n_threads);
    else if (strcmp(key, "n_ctx") == 0)     lua_pushinteger(L, g_n_ctx);
    else if (strcmp(key, "n_seq_max") == 0) lua_pushinteger(L, g_n_seq_max);
    else lua_pushnil(L);
    return 1;
}

static int lua_newindex(lua_State * L) {
    const char * key = luaL_checkstring(L, 2);
    if (strcmp(key, "model_path") == 0) {
        std::string np = luaL_checkstring(L, 3);
        if (np != g_model_path) {
            g_model_path = np;
            // 路径变更：卸载旧模型（等待在途加载有界；free 毫秒级），
            // 下一次 prepare/score 以新路径懒加载
            if (g_loaded.load()) unload_model();
        }
    }
    else if (strcmp(key, "max_ctx") == 0)    g_max_ctx_tokens = (int)luaL_checkinteger(L, 3);
    else if (strcmp(key, "n_threads") == 0)  g_n_threads = (int)luaL_checkinteger(L, 3);
    else if (strcmp(key, "n_ctx") == 0)      g_n_ctx = (int)luaL_checkinteger(L, 3);
    else if (strcmp(key, "n_seq_max") == 0)  g_n_seq_max = (int)luaL_checkinteger(L, 3);
    else if (strcmp(key, "log_dir") == 0) {
        g_log_dir = luaL_checkstring(L, 3);  // RIME 用户目录 llm_rerank 子目录
        // 2026-11-21 记录文件收进子目录：设置目录时顺手确保存在（已存在
        // 无害），dll 侧 debug 写入不致因目录缺失回退 %TEMP%
        if (!g_log_dir.empty() && g_log_dir.size() < MAX_PATH)
            CreateDirectoryA(g_log_dir.c_str(), nullptr);
    }
    else if (strcmp(key, "weasel_style_dir") == 0) {
        // RIME 用户目录（weasel.yaml / build/weasel.yaml 所在）：异步提示条
        // 读取其样式与候选窗保持一致（2026-12-16）
        g_weasel_style_dir = luaL_checkstring(L, 3);
        std::lock_guard<std::mutex> lk(g_hint_style_mu);
        g_hint_style_stamp = -1;
        g_hint_style_loaded_path.clear();
    }
    return 0;
}

// ============================================================
// N-gram 组句器（2026-11-23 整句模式第②段）
// ============================================================
// 词表 = 方案词典（码）+ essay.txt（词频），模型 = 万象 LTS `.gram`。
// lua 侧负责路径解析（rime_api.get_shared_data_dir / get_user_data_dir），
// DLL 只加载一次（路径组合不变则跳过），生成走内部互斥。
namespace {
std::mutex g_ngram_mu;
rime_llm::ngram::Engine *g_ngram = nullptr;
std::string g_ngram_sig;

double ngram_opt_num(lua_State *L, int idx, const char *key, double def) {
  lua_getfield(L, idx, key);
  const double v = lua_isnumber(L, -1) ? lua_tonumber(L, -1) : def;
  lua_pop(L, 1);
  return v;
}

int lua_ngram_load(lua_State *L) {
  const char *gram = luaL_optstring(L, 1, "");
  const char *dict_dir = luaL_checkstring(L, 2);
  const char *essay = luaL_optstring(L, 4, "");
  const char *cache = luaL_optstring(L, 5, "");
  std::vector<std::string> files;
  if (lua_istable(L, 3)) {
    const int n = (int)luaL_len(L, 3);
    for (int i = 1; i <= n; ++i) {
      lua_geti(L, 3, i);
      const char *s = lua_tostring(L, -1);
      if (s && *s) files.push_back(s);
      lua_pop(L, 1);
    }
  }
  if (files.empty()) {
    lua_pushboolean(L, 0);
    lua_pushliteral(L, "dict_files empty");
    return 2;
  }
  std::string sig = gram;
  sig += '\x1f';
  sig += dict_dir;
  sig += '\x1f';
  sig += essay;
  sig += '\x1f';
  sig += cache;
  for (size_t i = 0; i < files.size(); ++i) {
    sig += '\x1e';
    sig += files[i];
  }
  std::lock_guard<std::mutex> lk(g_ngram_mu);
  if (g_ngram && sig == g_ngram_sig) {
    lua_pushboolean(L, 1);
    return 1;
  }
  if (!g_ngram) g_ngram = new rime_llm::ngram::Engine();
  if (!g_ngram->Load(gram, dict_dir, files, essay, cache)) {
    g_ngram_sig.clear();
    lua_pushboolean(L, 0);
    lua_pushstring(L, g_ngram->error().c_str());
    return 2;
  }
  g_ngram_sig = sig;
  lua_pushboolean(L, 1);
  return 1;
}

int lua_ngram_status(lua_State *L) {
  std::lock_guard<std::mutex> lk(g_ngram_mu);
  lua_pushstring(L, g_ngram ? g_ngram->status().c_str() : "");
  return 1;
}

// ngram_sentences[_cached] 共用：参数表解析 + 结果压栈。
rime_llm::ngram::Params ngram_parse_params(lua_State *L, int idx) {
  rime_llm::ngram::Params p;
  if (lua_istable(L, idx)) {
    p.topk = (int)ngram_opt_num(L, idx, "topk", p.topk);
    p.beam = (int)ngram_opt_num(L, idx, "beam", p.beam);
    p.ctx_tail = (int)ngram_opt_num(L, idx, "ctx_tail", p.ctx_tail);
    p.max_len = (int)ngram_opt_num(L, idx, "max_len", p.max_len);
    p.min_len = (int)ngram_opt_num(L, idx, "min_len", p.min_len);
    p.collocation_penalty =
        ngram_opt_num(L, idx, "collocation_penalty", p.collocation_penalty);
    p.non_collocation_penalty =
        ngram_opt_num(L, idx, "non_collocation_penalty",
                      p.non_collocation_penalty);
    p.weak_collocation_penalty =
        ngram_opt_num(L, idx, "weak_collocation_penalty",
                      p.weak_collocation_penalty);
    p.rear_penalty = ngram_opt_num(L, idx, "rear_penalty", p.rear_penalty);
    p.min_weight = ngram_opt_num(L, idx, "min_weight", p.min_weight);
    p.max_edges = (int)ngram_opt_num(L, idx, "max_edges", p.max_edges);
    p.max_edges_abbrev =
        (int)ngram_opt_num(L, idx, "max_edges_abbrev", p.max_edges_abbrev);
    p.min_syllables =
        (int)ngram_opt_num(L, idx, "min_syllables", p.min_syllables);
  }
  return p;
}

int ngram_push_sentences(lua_State *L,
                         const std::vector<rime_llm::ngram::Sentence> &out) {
  lua_newtable(L);
  int n = 0;
  for (size_t i = 0; i < out.size(); ++i) {
    const rime_llm::ngram::Sentence &s = out[i];
    lua_newtable(L);
    lua_pushlstring(L, s.text.c_str(), s.text.size());
    lua_setfield(L, -2, "text");
    lua_pushnumber(L, s.score);
    lua_setfield(L, -2, "score");
    lua_newtable(L);
    for (size_t w = 0; w < s.words.size(); ++w) {
      lua_newtable(L);
      lua_pushlstring(L, s.words[w].word.c_str(), s.words[w].word.size());
      lua_setfield(L, -2, "w");
      lua_pushinteger(L, s.words[w].code_end);
      lua_setfield(L, -2, "e");
      lua_seti(L, -2, (lua_Integer)w + 1);
    }
    lua_setfield(L, -2, "words");
    if (!s.words.empty()) {
      lua_pushlstring(L, s.words[0].word.c_str(), s.words[0].word.size());
      lua_setfield(L, -2, "lead");
      lua_pushinteger(L, s.words[0].code_end);
      lua_setfield(L, -2, "lead_end");
    }
    lua_seti(L, -2, (lua_Integer)(++n));
  }
  return 1;
}

int lua_ngram_sentences(lua_State *L) {
  const char *code = luaL_checkstring(L, 1);
  const char *ctx = luaL_optstring(L, 2, "");
  const rime_llm::ngram::Params p = ngram_parse_params(L, 3);
  std::vector<rime_llm::ngram::Sentence> out;
  {
    std::lock_guard<std::mutex> lk(g_ngram_mu);
    if (!g_ngram) {
      lua_pushnil(L);
      return 1;
    }
    out = g_ngram->Generate(code, ctx, p);
  }
  return ngram_push_sentences(L, out);
}

// 增量组句：跨键复用逐码位剪枝 beam，结果与 Generate 逐位一致（见
// ngram.cpp 的 GenerateCached 注释）。有效性不满足自动回落全量。
int lua_ngram_sentences_cached(lua_State *L) {
  const char *code = luaL_checkstring(L, 1);
  const char *ctx = luaL_optstring(L, 2, "");
  const rime_llm::ngram::Params p = ngram_parse_params(L, 3);
  std::vector<rime_llm::ngram::Sentence> out;
  {
    std::lock_guard<std::mutex> lk(g_ngram_mu);
    if (!g_ngram) {
      lua_pushnil(L);
      return 1;
    }
    out = g_ngram->GenerateCached(code, ctx, p);
  }
  return ngram_push_sentences(L, out);
}

// 用户词频 token 先验（2026-12-09 用户令）：Lua 账本增量同步到 beam。
// 账本载入 → clear + 全量 put；bump/refund → 单条 put/erase；每键
// beam_uf_now(全局 tick) 让 eff 按查询式衰减（τ=400，与层1 同源）。
static int lua_beam_uf_clear(lua_State *L) {
  rime_llm_beam::Beam::Instance().UserFreqClear();
  return 0;
}

static int lua_beam_uf_put(lua_State *L) {
  const char *w = luaL_checkstring(L, 1);
  const char *c = luaL_optstring(L, 2, "");
  const double dee = (double)luaL_checknumber(L, 3);
  const long long tick = (long long)luaL_checkinteger(L, 4);
  rime_llm_beam::Beam::Instance().UserFreqPut(w, c, dee, tick);
  return 0;
}

static int lua_beam_uf_erase(lua_State *L) {
  const char *w = luaL_checkstring(L, 1);
  const char *c = luaL_optstring(L, 2, "");
  rime_llm_beam::Beam::Instance().UserFreqErase(w, c);
  return 0;
}

static int lua_beam_uf_now(lua_State *L) {
  rime_llm_beam::Beam::Instance().UserFreqSetNow(
      (long long)luaL_checkinteger(L, 1));
  return 0;
}

// llm.reset_cache() → bool（2026-12-13 反引号全量重算键，源码版 12.13-7
// 同构）：Beam::ResetCache 弃增量缓存与 seq 池——处理器反引号分支置
// _G.llm_rebeam_pending，filter 消费时先 reset 再以 beam8 跑本键，下一键
// 正常束宽自动冷跑一次。Beam::ResetCache 自持 ctx_mu 锁（llm_beam.cc），
// 无并发推理时调用安全（filter 在 beam 入口先 async_cancel）。
int lua_reset_cache(lua_State *L) {
  rime_llm_beam::Beam::Instance().ResetCache();
  lua_pushboolean(L, rime_llm_beam::Beam::Instance().ready() ? 1 : 0);
  return 1;
}

// llm.supports_reading(text, slice) → bool（2026-12-14 同步源码版，单字排序）
//   beam 读音表里 text 能否读成 code slice（全拼相等 / 音节拼接前缀 / 首字母
//   缩写）。lua 层内 CE 证据门用：引擎 dict 的 0% 权重读音（luna 还 xuan）
//   在 beam 表里读不出 → 不发 CE 证据（否则 CE1 只看字频会把 还 顶到前面）。
//   表里没有该文本 / 模型未就绪 → true（不拦，保持旧行为）。
int lua_supports_reading(lua_State *L) {
  const char *text = luaL_checkstring(L, 1);
  const char *slice = luaL_optstring(L, 2, "");
  lua_pushboolean(L,
                  rime_llm_beam::Beam::Instance().SupportsReading(text, slice)
                      ? 1
                      : 0);
  return 1;
}

// llm.single_char_exact_reading(text, slice) → 1/0/-1（2026-12-14 同步
// 源码版：无 syll_chars.tsv 时单字 tier fallback；语义见 Beam 头注释）。
int lua_single_char_exact_reading(lua_State *L) {
  const char *text = luaL_checkstring(L, 1);
  const char *slice = luaL_optstring(L, 2, "");
  lua_pushinteger(L,
                  rime_llm_beam::Beam::Instance().SingleCharExactReading(
                      text, slice));
  return 1;
}

// llm.beam_sentences(code, ctx) → 表 或 nil（2026-12-03 统一整句模式；
// 2026-12-04 Step B 前缀交接 + OOV 词边界候选）
//   候选 1 = beam 首选满句；候选 2 由 Lua 侧决定（全自信时第二句 / 不全
//   自信时最长自信前缀）。字段：
//     { ok, full_confident, prefix, prefix_end, n_tokens, ms, pfull,
//       sentences = { { text, score, words = { { w = 词, e = 码偏移 } } } },
//       words = { { text, start, end, share, pieces } }   -- OOV 注入原料
//     }
//   前缀交接（2026-12-04 Step B，统一上文规则）：与词 CE 共用 ctx_ids_with_prefix
//   推进 g_win 前缀状态 + ensure_ctx_kv 落 KV（共享池 seq 0），beam 根假设
//   seq_cp 自 seq 0——beam 不再自行 prefill 上文。
//   模型未就绪 / 非 12L 词表 / 码不可达 → nil（Lua 回退原生句）。
int lua_beam_sentences(lua_State *L) {
  const char *code = luaL_checkstring(L, 1);
  const char *ctx = luaL_optstring(L, 2, "");
  if (!g_loaded.load() || !rime_llm_beam::Beam::Instance().ready()) {
    lua_pushnil(L);
    return 1;
  }
  // CE step1 合批（2026-12-05，源码版同构）：可选第 3 参 = 候选文本表
  //（lua 收集池），C++ 预计划 step1 行（去重首 token、seq_cp worker seq）
  // 搭 beam 首位置 decode。**默认关（A/B 判负，见源码版注释）**：
  // RIME_LLM_CE_MERGE=1 才启用。
  static const bool ce_merge = [] {
    const char *e = getenv("RIME_LLM_CE_MERGE");
    return e && e[0] == '1';
  }();
  std::vector<std::string> cand_texts;
  if (ce_merge && lua_istable(L, 3)) {
    int n = (int)lua_rawlen(L, 3);
    for (int i = 1; i <= n && i <= 32; i++) {
      lua_rawgeti(L, 3, i);
      if (lua_isstring(L, -1))
        cand_texts.emplace_back(lua_tostring(L, -1));
      lua_pop(L, 1);
    }
  }
  // 束宽配置（2026-12-07 sent_beam 配置项）：可选第 4 参表 {beam=N}——
  // lua 读 schema llm_rerank/sent_beam（钳 [4,8]）传入，Run 前 SetBeam
  //（增量缓存键 cache.beam 使变宽自动冷跑）。缺省保持 Init 的 env/8。
  // 2026-12-14 纠错并入全量重算（源码版同构）：opts.corr = true 时 Run 前
  // SetCorrection(true)，函数退出（含失败路径）经 RAII 恢复 false——编辑边
  // 只作用于本次重算，按键路径保持零编辑边。形码由 lua 侧判定不传。
  bool rb_corr = false;
  if (lua_istable(L, 4)) {
    lua_getfield(L, 4, "beam");
    if (lua_isnumber(L, -1)) {
      int b = (int)lua_tointeger(L, -1);
      if (b >= 1 && b <= 32)
        rime_llm_beam::Beam::Instance().SetBeam(b);
    }
    lua_pop(L, 1);
    lua_getfield(L, 4, "corr");
    if (lua_isboolean(L, -1)) rb_corr = lua_toboolean(L, -1) != 0;
    lua_pop(L, 1);
  }
  if (rb_corr) rime_llm_beam::Beam::Instance().SetCorrection(true);
  struct CorrRestore {
    ~CorrRestore() { rime_llm_beam::Beam::Instance().SetCorrection(false); }
  } corr_restore;
  // Step B + 预计划 + 合批 Run：同一把 g_mutex 连续覆盖 seq_cp 与 decode
  //（否则 worker 的评分尾清理可能擦掉刚 cp 的 KV）。
  std::vector<uint32_t> beam_ids;
  std::vector<float> beam_root;
  rime_llm_beam::Result r;
  g_last_beam_paths.clear();   // 免费行扩容：beam 未跑/失败不留旧路径
  g_last_handed.reset();       // 合批：同上
  bool ok = false;
  std::string beam_ctx_used;
  {
    std::vector<llama_token> ce_rows_tok;
    {
      std::lock_guard<std::mutex> lk(g_mutex);
      auto ids = ctx_ids_with_prefix(ctx, "", &beam_ctx_used);
      if (!ids.empty() && g_vocab) {
        int vs = llama_vocab_n_tokens(g_vocab);
        float m = 0;
        double lse = 0;
        const float *cl = ensure_ctx_kv(ids, vs, m, lse);
        if (cl) {
          beam_root.assign(cl, cl + vs);
          beam_ids.assign(ids.begin(), ids.end());
          // ═══ 预计划：候选文本 → 首 token 去重（cap 16 行）═══
          if (!cand_texts.empty()) {
            auto *mem = llama_get_memory(g_ctx);
            for (int s = 1; s <= 16; s++)   // 残留兜底
              llama_memory_seq_rm(mem, s, 0, -1);
            for (const auto &t : cand_texts) {
              if ((int)ce_rows_tok.size() >= 16)
                break;
              auto tks = tokenize(t.c_str());
              if (tks.size() < 2)
                continue;   // 单 token 候选 CE1 免费，无 step1 行
              bool dup = false;
              for (int q = 0; q < (int)ce_rows_tok.size(); q++)
                if (ce_rows_tok[q] == tks[0]) {
                  dup = true;
                  break;
                }
              if (!dup)
                ce_rows_tok.push_back(tks[0]);
            }
            for (int s = 0; s < (int)ce_rows_tok.size(); s++)
              llama_memory_seq_cp(mem, 0, s + 1, 0, -1);
          }
        }
        // 合批 Run（持锁、no-lock 重载；extra 空 = 纯 beam，行为同旧）
        if (!beam_ids.empty()) {
          rime_llm_beam::ExtraOut ex;
          std::vector<rime_llm_beam::ExtraRow> xrows;
          xrows.reserve(ce_rows_tok.size());
          for (int s = 0; s < (int)ce_rows_tok.size(); s++)
            xrows.push_back({s + 1, ce_rows_tok[s], (int)ids.size()});
          ok = rime_llm_beam::Beam::Instance().Run(
              code, beam_ids, beam_root, nullptr, &r,
              xrows.empty() ? nullptr : &xrows,
              xrows.empty() ? nullptr : &ex);
          if (ok && ex.decoded) {
            g_last_handed = std::make_shared<HandedStep1>();
            g_last_handed->valid = true;
            g_last_handed->ctx_len = (int)ids.size();
            g_last_handed->ctx_ids.assign(ids.begin(), ids.end());
            g_last_handed->toks = ce_rows_tok;
            g_last_handed->rmax = std::move(ex.rmax);
            g_last_handed->rlse = std::move(ex.rlse);
            g_last_handed->logits = std::move(ex.logits);
            g_last_handed->n_seq = (int)ce_rows_tok.size();
          } else if (!ce_rows_tok.empty()) {
            // 未合批成功：清残留（下次 beam_sentences 预计划 seq_rm 兜底）
            auto *mem2 = llama_get_memory(g_ctx);
            for (int s = 1; s <= (int)ce_rows_tok.size(); s++)
              llama_memory_seq_rm(mem2, s, 0, -1);
          }
        }
      }
    }
    if (beam_ids.empty()) {
      ok = rime_llm_beam::Beam::Instance().Run(code, ctx, nullptr, &r);
    }
  }
  if (!ok || !r.ok) {
    g_last_handed.reset();
    lua_pushnil(L);
    return 1;
  }
  g_last_beam_paths = r.paths;  // 免费行扩容：供 async_submit 快照
  lua_newtable(L);
  lua_pushboolean(L, 1);
  lua_setfield(L, -2, "ok");
  lua_pushboolean(L, r.full_confident ? 1 : 0);
  lua_setfield(L, -2, "full_confident");
  lua_pushstring(L, r.prefix.c_str());
  lua_setfield(L, -2, "prefix");
  lua_pushinteger(L, (lua_Integer)r.prefix_end);
  lua_setfield(L, -2, "prefix_end");
  lua_pushinteger(L, (lua_Integer)r.n_tokens);
  lua_setfield(L, -2, "n_tokens");
  lua_pushnumber(L, (lua_Number)r.ms);
  lua_setfield(L, -2, "ms");
  lua_pushstring(L, beam_ctx_used.c_str());
  lua_setfield(L, -2, "ctx_used");
  lua_pushnumber(L, (lua_Number)r.pfull);
  lua_setfield(L, -2, "pfull");
  // 每句置信（2026-12-10，与源码版 Result.sentence_p 同构）：数组，与
  // sentences 对齐——Lua 候选槽位（第二句 vs 前缀）决策用 sp[2]。
  lua_newtable(L);
  for (size_t i = 0; i < r.sentence_p.size(); i++) {
    lua_pushnumber(L, (lua_Number)r.sentence_p[i]);
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_setfield(L, -2, "sp");
  // 首选句逐音节码终点（2026-12-18，67890 逐字码偏移；对应 sentences[1]）
  lua_pushstring(L, "syl_ends");
  lua_createtable(L, (int)r.top_syl_ends.size(), 0);
  for (size_t i = 0; i < r.top_syl_ends.size(); i++) {
    lua_pushinteger(L, (lua_Integer)r.top_syl_ends[i]);
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_rawset(L, -3);
  // 用户词频先验调试（2026-12-09 协议 v10，与源码版 B/U 行同源）：
  // uf_on/uf_tick/uf_entries + uf_hits[{text,start,end,eff,bonus}]。
  lua_pushboolean(L, r.uf_on ? 1 : 0);
  lua_setfield(L, -2, "uf_on");
  lua_pushinteger(L, (lua_Integer)r.uf_tick);
  lua_setfield(L, -2, "uf_tick");
  lua_pushinteger(L, (lua_Integer)r.uf_entries);
  lua_setfield(L, -2, "uf_entries");
  lua_newtable(L);
  for (size_t i = 0; i < r.uf_hits.size(); i++) {
    const rime_llm_beam::UserHit &h = r.uf_hits[i];
    lua_newtable(L);
    lua_pushstring(L, h.text.c_str());
    lua_setfield(L, -2, "text");
    lua_pushinteger(L, (lua_Integer)h.start);
    lua_setfield(L, -2, "start");
    lua_pushinteger(L, (lua_Integer)h.end);
    lua_setfield(L, -2, "end");
    lua_pushnumber(L, (lua_Number)h.eff);
    lua_setfield(L, -2, "eff");
    lua_pushnumber(L, (lua_Number)h.bonus);
    lua_setfield(L, -2, "bonus");
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_setfield(L, -2, "uf_hits");
  lua_newtable(L);
  for (size_t i = 0; i < r.sentences.size(); i++) {
    const rime_llm_beam::Sentence &s = r.sentences[i];
    lua_newtable(L);
    lua_pushstring(L, s.text.c_str());
    lua_setfield(L, -2, "text");
    lua_pushnumber(L, (lua_Number)s.score);
    lua_setfield(L, -2, "score");
    lua_newtable(L);
    for (size_t j = 0; j < s.words.size(); j++) {
      lua_newtable(L);
      lua_pushstring(L, s.words[j].text.c_str());
      lua_setfield(L, -2, "w");
      lua_pushinteger(L, (lua_Integer)s.words[j].code_end);
      lua_setfield(L, -2, "e");
      lua_rawseti(L, -2, (lua_Integer)j + 1);
    }
    lua_setfield(L, -2, "words");
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_setfield(L, -2, "sentences");
  // OOV 注入原料（2026-12-04，仅整句模式）：beam 词边界候选（单/多 piece，
  // share 降序、每 span ≤4、cap 16——排序与裁剪在 beam 侧已做，Lua 只做
  // 终审仲裁）。
  lua_newtable(L);
  for (size_t i = 0; i < r.words.size(); i++) {
    const rime_llm_beam::WordCand &w = r.words[i];
    lua_newtable(L);
    lua_pushstring(L, w.text.c_str());
    lua_setfield(L, -2, "text");
    lua_pushinteger(L, (lua_Integer)w.start);
    lua_setfield(L, -2, "start");
    lua_pushinteger(L, (lua_Integer)w.end);
    lua_setfield(L, -2, "end");
    lua_pushnumber(L, (lua_Number)w.share);
    lua_setfield(L, -2, "share");
    lua_pushnumber(L, (lua_Number)w.alpha);
    lua_setfield(L, -2, "alpha");
    lua_pushinteger(L, (lua_Integer)w.pieces);
    lua_setfield(L, -2, "pieces");
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_setfield(L, -2, "words");
  // 满覆盖重排词池（2026-12-09）：share 降序、每 span ≤8、cap 64；Lua 侧
  // 用它把「beam 到的字词」在同类型层内提权（OOV 注入仍只用 words）。
  lua_newtable(L);
  for (size_t i = 0; i < r.rank_words.size(); i++) {
    const rime_llm_beam::WordCand &w = r.rank_words[i];
    lua_newtable(L);
    lua_pushstring(L, w.text.c_str());
    lua_setfield(L, -2, "text");
    lua_pushinteger(L, (lua_Integer)w.start);
    lua_setfield(L, -2, "start");
    lua_pushinteger(L, (lua_Integer)w.end);
    lua_setfield(L, -2, "end");
    lua_pushnumber(L, (lua_Number)w.share);
    lua_setfield(L, -2, "share");
    lua_pushnumber(L, (lua_Number)w.alpha);
    lua_setfield(L, -2, "alpha");
    lua_pushinteger(L, (lua_Integer)w.pieces);
    lua_setfield(L, -2, "pieces");
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_setfield(L, -2, "rank_words");
  return 1;
}

// llm.dict_lex(dict_path, cache_path) → 统计字符串 或 nil（2026-12-04
// 方案词典自动读音推导；与源码版 apply_dict_lex 同构，词典/缓存路径解析
// 在 Lua 侧——插件 DLL 不链接 rime api）。
// 推导（首键一次性，LoadCache 命中免推导）→ 自动换表判据（非字母码 ∨
// toned_frac≥0.01 ∨ unknown_syls_frac≥0.1）→ Beam::ApplyLex 换表。
// 切方案还原：同一进程 F4 切方案共享一个 Beam 单例——wugniu/terra 换表后
// 切回无调方案（判据不过 = kept），自动还原编译期表（g_lex_applied 记
// 换表来源；每次切模型卸载后清零）。
// env RIME_LLM_DICT_LEX=0 关 / =1 强制（含无调词典）。
// 由 SnapshotForLex 的基准读音构造还原条目（Init 建表即每读音一条 trie
// 路径，还原逐条重建）。
static bool restore_builtin_lex() {
  std::vector<std::string> texts;
  std::vector<std::vector<std::vector<std::string>>> base;
  rime_llm_beam::Beam::Instance().SnapshotForLex(&texts, &base);
  std::vector<rime_llm_beam::LexEntry> entries;
  for (size_t tid = 0; tid < base.size(); tid++) {
    for (const auto &syls : base[tid]) {
      rime_llm_beam::LexEntry e;
      e.tid = (int)tid;
      e.syls = syls;
      entries.push_back(std::move(e));
    }
  }
  return rime_llm_beam::Beam::Instance().ApplyLex(entries);
}

int lua_dict_lex(lua_State *L) {
  static const int k_mode = []() {
    const char *e = getenv("RIME_LLM_DICT_LEX");
    if (!e || !*e) return -1;  // -1 = 自动
    return e[0] == '0' ? 0 : (e[0] == '1' ? 1 : -1);
  }();
  if (k_mode == 0) { lua_pushnil(L); return 1; }
  const char *dict_path = luaL_checkstring(L, 1);
  const char *cache_path = luaL_optstring(L, 2, "");
  // 形码（2026-12-08）：第 3 参 = xingma → 关词典繁→简归一化（码由字形派生）。
  const bool xingma = lua_toboolean(L, 3) != 0;
  const bool t2s = !xingma;
  // 先验表（2026-12-08）：第 4 参 = sentence_bias.tsv 绝对路径（可空）。
  // **形码忽略**（2026-12-09 修，源码版同款）：先验是「字 + 拼音读音」，
  // 形码码会与拼音字面撞键（巧码 的=di 命中 C 的 di -12 → 的 全判给同码
  // 的 图/帆/峰）。lua 侧已传空串，这里再兜一层。
  const char *prior_path =
      xingma ? "" : luaL_optstring(L, 4, "");
  // 方案 schema 路径（2026-12-19 speller/algebra 投影）：第 5 参（可空；
  // 空/文件不可解析/规则不支持 = 不投影，保持旧行为）。形码忽略。
  const char *schema_path =
      xingma ? "" : luaL_optstring(L, 5, "");
  if (!g_loaded.load() || !dict_path || !dict_path[0]) {
    lua_pushnil(L);
    return 1;
  }
  rime_llm_dict_lex::PriorTable prior;
  if (prior_path && prior_path[0])
    rime_llm_dict_lex::LoadPriorTable(prior_path, &prior);
  rime_llm_algebra::Projection alg;
  if (schema_path && schema_path[0]) alg.LoadSchema(schema_path);
  const uint32_t alg_hash = alg.hash();
  unsigned nv_expect = 0;
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    nv_expect = g_vocab ? (unsigned)llama_vocab_n_tokens(g_vocab) : 0;
  }
  rime_llm_dict_lex::LexResult res;
  bool ok = nv_expect && cache_path[0] &&
            rime_llm_dict_lex::LoadCache(cache_path, dict_path, prior_path,
                                         nv_expect, &res, t2s, alg_hash);
  if (!ok) {
    // 推导源快照（短持锁拷贝）；推导与建 trie 都在推理锁外。
    std::vector<std::string> texts;
    std::vector<std::vector<std::vector<std::string>>> base;
    rime_llm_beam::Beam::Instance().SnapshotForLex(&texts, &base);
    ok = rime_llm_dict_lex::Derive(dict_path, prior_path, prior, texts, base,
                                   &res, t2s, &alg);
    if (ok && cache_path[0])
      rime_llm_dict_lex::SaveCache(cache_path, res);
  }
  if (!ok) {
    lua_pushstring(L, "derive failed");
    return 1;
  }
  // 自动换表判据（2026-12-04）：非字母码（异形码）∨ 显著带调（terra 类）
  // ∨ 推导音节大量逸出编译期音节集（形码/方言异体系）→ 换表；否则（luna
  // 类无调全拼）保持编译期表——若此前换过别方案词典（F4 切回），还原。
  // 2026-12-19：方案 speller/algebra 投影生效（如双拼/拼读双拼）同样换表
  //（拼写=输入码形，trie 仍按规范读音建，自建格按投影边表建边）。
  const bool need = !res.alpha_codes || res.toned_frac >= 0.01 ||
                    res.unknown_syls_frac >= 0.1 || res.algebra_applied;
  char buf[512];
  if (k_mode < 0 && !need) {
    bool was_applied = false;
    {
      std::lock_guard<std::mutex> lk(g_lex_mu);
      was_applied = !g_lex_applied.empty();
    }
    bool restored = false;
    if (was_applied && restore_builtin_lex()) {
      std::lock_guard<std::mutex> lk(g_lex_mu);
      g_lex_applied.clear();
      restored = true;
    }
    // 2026-12-08 全拼类多音词偏置（源码版同构）：**只覆盖先验、不重建
    // 表**（结构零扰动，只有路径分变化）。无先验行时走原路（零行为变化）。
    if (res.prior_hits > 0 &&
        rime_llm_beam::Beam::Instance().ApplyPriors(res.entries)) {
      snprintf(buf, sizeof(buf),
               "%s+priors covered=%d/%d prior=%d toned=%.2f unknown_syls=%.2f "
               "%.0fms",
               restored ? "builtin restored; " : "kept ", res.covered,
               res.cjk_tokens, res.prior_hits, res.toned_frac,
               res.unknown_syls_frac, res.seconds * 1000.0);
    } else {
      snprintf(buf, sizeof(buf),
               "%scovered=%d/%d prior=0 toned=%.2f unknown_syls=%.2f %.0fms",
               restored ? "builtin restored " : "kept ", res.covered,
               res.cjk_tokens, res.toned_frac, res.unknown_syls_frac,
               res.seconds * 1000.0);
    }
    lua_pushstring(L, buf);
    return 1;
  }
  if (rime_llm_beam::Beam::Instance().ApplyLex(
          res.entries, res.algebra_applied, &res.proj_edges)) {
    {
      std::lock_guard<std::mutex> lk(g_lex_mu);
      g_lex_applied = dict_path;
    }
    snprintf(buf, sizeof(buf),
             "applied covered=%d/%d word=%d entries=%zu prior=%d alpha=%d "
             "toned=%.2f unknown_syls=%.2f alg=%d proj=%zu %.0fms",
             res.covered, res.cjk_tokens, res.word_hits, res.entries.size(),
             res.prior_hits, (int)res.alpha_codes, res.toned_frac,
             res.unknown_syls_frac, (int)res.algebra_applied,
             res.proj_edges.size(), res.seconds * 1000.0);
    lua_pushstring(L, buf);
  } else {
    lua_pushstring(L, "apply rejected");
  }
  return 1;
}

// 非规范形改写表装载（2026-12-08）：第 1 参 = 文件绝对路径（空 = 清空）。
// 与词典推导解耦——无词典/未换表的方案（luna 类）也要改写。
int lua_set_rewrites(lua_State *L) {
  const char *path = luaL_optstring(L, 1, "");
  std::vector<std::pair<std::string, std::string>> rw;
  bool loaded = false;
  if (path && path[0])
    loaded = rime_llm_dict_lex::LoadRewriteTable(path, &rw);
  rime_llm_beam::Beam::Instance().SetRewrites(rw);
  char buf[256];
  snprintf(buf, sizeof(buf), "rewrites=%zu src=%s", rw.size(),
           (loaded ? (path ? path : "file") : "none"));
  lua_pushstring(L, buf);
  return 1;
}
}  // namespace

// ============================================================
// 模块入口
// ============================================================
extern "C" __declspec(dllexport) int luaopen_rime_llm(lua_State * L) {
    lua_newtable(L);

    lua_pushcfunction(L, lua_score);
    lua_setfield(L, -2, "score");


    lua_pushcfunction(L, lua_now_ms);
    lua_setfield(L, -2, "now_ms");

    lua_pushcfunction(L, lua_supports_reading);
    lua_setfield(L, -2, "supports_reading");

    lua_pushcfunction(L, lua_single_char_exact_reading);
    lua_setfield(L, -2, "single_char_exact_reading");

    lua_pushcfunction(L, lua_prepare);
    lua_setfield(L, -2, "prepare");

    // 提交后预热下一窗（2026-12-02，增量前缀）
    lua_pushcfunction(L, lua_plan_commit);
    lua_setfield(L, -2, "plan_commit");

    lua_pushcfunction(L, lua_is_ready);
    lua_setfield(L, -2, "is_ready");
    lua_pushcfunction(L, lua_tok_count);
    lua_setfield(L, -2, "tok_count");
    lua_pushcfunction(L, lua_tok_ids);
    lua_setfield(L, -2, "tok_ids");

    // LTR 候选排序树表推理（2026-12-10，与源码版同模型；纯查表零 decode）

    // 光标上文旁路（2026-09-10 三层上文前两层）：函数注册与 score/prepare
    // 同款（setfield 直挂，不走 __newindex 属性语义）
    lua_pushcfunction(L, lua_llm_context);
    lua_setfield(L, -2, "llm_context");

    lua_pushcfunction(L, lua_kick_context);
    lua_setfield(L, -2, "kick_context");

    lua_pushcfunction(L, lua_edit_reset_context);
    lua_setfield(L, -2, "edit_reset_context");

    lua_pushcfunction(L, lua_fg_changed);
    lua_setfield(L, -2, "fg_changed");

    lua_pushcfunction(L, lua_click_happened);
    lua_setfield(L, -2, "click_happened");

    // 实时调试行广播（2026-11-10）：函数注册同款（setfield 直挂，
    // 不走 __newindex 属性语义——可写属性预填充禁令不适用于函数）
    lua_pushcfunction(L, lua_live_write);
    lua_setfield(L, -2, "live_write");

    // 异步评分器（2026-11-22 异步基建）：submit/wait/poll/cancel 直挂
    lua_pushcfunction(L, lua_async_submit);
    lua_setfield(L, -2, "async_submit");
    lua_pushcfunction(L, lua_async_wait);
    lua_setfield(L, -2, "async_wait");
    lua_pushcfunction(L, lua_async_poll);
    lua_setfield(L, -2, "async_poll");
    lua_pushcfunction(L, lua_async_cancel);
    lua_setfield(L, -2, "async_cancel");

    // 自动全量精算（2026-12-15）：后台 beam10 隐藏槽位 + 额外选重键查询
    lua_pushcfunction(L, lua_cloud_rebeam_submit);
    lua_setfield(L, -2, "cloud_rebeam_submit");
    lua_pushcfunction(L, lua_cloud_rebeam_query);
    lua_setfield(L, -2, "cloud_rebeam_query");
    lua_pushcfunction(L, lua_cloud_rebeam_reset);
    lua_setfield(L, -2, "cloud_rebeam_reset");
    lua_pushcfunction(L, lua_cloud_set_hint_enabled);
    lua_setfield(L, -2, "cloud_set_hint_enabled");

    // N-gram 组句器（2026-11-23 整句模式第②段）：load/sentences/status
    lua_pushcfunction(L, lua_ngram_load);
    lua_setfield(L, -2, "ngram_load");
    lua_pushcfunction(L, lua_ngram_sentences);
    lua_setfield(L, -2, "ngram_sentences");
    lua_pushcfunction(L, lua_ngram_sentences_cached);
    lua_setfield(L, -2, "ngram_sentences_cached");
    lua_pushcfunction(L, lua_ngram_status);
    lua_setfield(L, -2, "ngram_status");

    // 统一整句 LLM beam（2026-12-03）：候选 1/2 直接出句
    lua_pushcfunction(L, lua_beam_sentences);
    lua_setfield(L, -2, "beam_sentences");
    // 用户词频 token 先验（2026-12-09）：账本增量镜像
    lua_pushcfunction(L, lua_beam_uf_clear);
    lua_setfield(L, -2, "beam_uf_clear");
    lua_pushcfunction(L, lua_beam_uf_put);
    lua_setfield(L, -2, "beam_uf_put");
    lua_pushcfunction(L, lua_beam_uf_erase);
    lua_setfield(L, -2, "beam_uf_erase");
    lua_pushcfunction(L, lua_beam_uf_now);
    lua_setfield(L, -2, "beam_uf_now");

    // 方案词典自动读音推导（2026-12-04）：带调/方言/形码首键自动换表
    lua_pushcfunction(L, lua_dict_lex);
    lua_setfield(L, -2, "dict_lex");

    // 增量缓存重置（2026-12-13 反引号全量重算键消费端）
    lua_pushcfunction(L, lua_reset_cache);
    lua_setfield(L, -2, "reset_cache");

    // 非规范形改写表（2026-12-08）：与词典推导解耦，按方案一次性装载
    lua_pushcfunction(L, lua_set_rewrites);
    lua_setfield(L, -2, "set_rewrites");

    // 目录确保（2026-11-21）：llm_rerank 子目录收纳记录文件，lua 侧
    // 迁移/首写前调用（rime-lua 无 mkdir）
    lua_pushcfunction(L, lua_ensure_dir);
    lua_setfield(L, -2, "ensure_dir");

    // 编码模式匹配（2026-09-30）：取代 min_code_len/max_code_len 区间，
    // 与 Rime 自身 auto_select_pattern 同语义（全串匹配）
    lua_pushcfunction(L, lua_match_code);
    lua_setfield(L, -2, "match_code");
    lua_pushstring(L, kDefaultCodePattern);
    lua_setfield(L, -2, "default_code_pattern");

    // 可写属性（model_path/max_ctx/n_threads/n_ctx/n_seq_max/min_tokens）
    // 严禁在此预填充为原始字段——Lua 的 __newindex 只对表中不存在的键
    // 触发，预填充过的键被赋值时只是 rawset 覆盖，永远到不了 C++ setter
    //（2026-08-31 终审定位：model_path 配置自插件版诞生即被此吞掉，一直
    // 靠默认路径恰好正确掩盖）。读由 __index 动态服务，写走 __newindex。
    lua_newtable(L);
    lua_pushcfunction(L, lua_index);
    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, lua_newindex);
    lua_setfield(L, -2, "__newindex");
    lua_setmetatable(L, -2);

    // 不在此启动模型加载（2026-08-31）：require 时 model_path 尚未由 lua
    // 写入，急切加载会锁定默认路径——加载改由 prepare/score 懒触发。
    return 1;
}
