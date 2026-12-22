//
// llm_ctx_evidence.h - 上文快照「证据链」一致性门（插件版 ctxlink，2026-12-22）
//
// 快照制（COM / Edit 快通道 / UIA）的三类冒充：①宿主慢半拍——commit kick
// 后 ~50ms 读到的还是没写入新词的旧文本（prepare/score 不同源的根因之一）；
// ②同标题同进程下切了字段/标签/文档，pid+标题指纹挡不住；③画布替身框、
// 占位提示、镜像文本等宿主怪象。共同特征：快照里找不到「刚才确实提交过
// 的文本」。输入法自己最清楚的受控状态就是本会话提交了什么（plan_commit
// 的提交文本，lua 侧 commit_history 同源）——以它为证据：
//
//   快照含提交尾部 → 一致，采信；
//   不含 且 快照采集于提交后 grace 内 → 判「慢半拍/串档」拒用（lua 落历史，
//       历史里有刚提交的词，宁短不错）；
//   不含 且 快照采集晚于提交 grace 之外 → 宿主内容被外部改动（Ctrl+A 覆盖、
//       宿主自动补全改写、用户 Tab 到了别的字段），以快照为准并重定基
//      （外部改动是事实，旧提交尾部作废）。
//
// 纯逻辑、无时间源依赖（时刻由调用方传入），可被独立单测直接包含。
// 无锁：由持有方（ctxlink::g_mu）保护。
//
#ifndef LLM_CTX_EVIDENCE_H_
#define LLM_CTX_EVIDENCE_H_

#include <cstddef>
#include <string>

namespace ctxev {

constexpr std::size_t kTailChars = 64;   // 已提交尾部保留字数（UTF-8 字符）
constexpr std::size_t kProbeChars = 32;  // 比对探针长度：提交尾部末 32 字
constexpr unsigned long long kGraceMs = 600;  // 慢半拍解释窗：提交后 600ms 内
                                              // 采到的快照不以前者解释

// UTF-8 串末 n 个字符（不在多字节序列中间截断）
inline std::string utf8_tail(const std::string & s, std::size_t n) {
    if (n == 0 || s.empty()) return std::string();
    std::size_t chars = 0, i = s.size();
    while (i > 0) {
        --i;
        if ((static_cast<unsigned char>(s[i]) & 0xC0) != 0x80) {
            if (++chars >= n) break;
        }
    }
    return s.substr(i);
}

enum Verdict { CONSISTENT = 0, EXTERNAL = 1, STALE = -1 };

struct Evidence {
    std::string tail;                   // 本会话已提交文本尾（UTF-8）
    unsigned long long commit_ms = 0;   // 最近一次提交时刻（与快照同一时钟）

    bool active() const { return !tail.empty(); }

    void clear() {
        tail.clear();
        commit_ms = 0;
    }

    // 提交文本入链（now_ms 与快照戳同源）。空白串忽略。
    void append(const std::string & utf8, unsigned long long now_ms) {
        if (utf8.empty()) return;
        tail = utf8_tail(tail + utf8, kTailChars);
        commit_ms = now_ms;
    }

    // 快照 snap（采集时刻 snap_ms）是否采信。EXTERNAL 时尾部已重定基。
    Verdict check(const std::string & snap, unsigned long long snap_ms) {
        if (tail.empty()) return CONSISTENT;
        if (snap.find(utf8_tail(tail, kProbeChars)) != std::string::npos)
            return CONSISTENT;
        if (snap_ms > commit_ms + kGraceMs) {
            tail = utf8_tail(snap, kTailChars);
            return EXTERNAL;
        }
        return STALE;
    }
};

}  // namespace ctxev

#endif  // LLM_CTX_EVIDENCE_H_
