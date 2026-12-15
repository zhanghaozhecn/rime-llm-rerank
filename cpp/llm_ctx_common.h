//
// llm_ctx_common.h - 两版共用的上下文窗口纯逻辑 / 常量（源码版 + 插件版）
//
// 规范副本：本文件在 rime-llm-ime 与 rime-llm-rerank 两仓各放一份，内容必须
// 逐字节一致（插件 CMakeLists 在本机存在相邻源码仓时做 SHA1 校验）。
// 只放无重依赖的纯逻辑；需要 llama/rime 的 KV 操作仍留在各实现文件。
//
#ifndef LLM_CTX_COMMON_H_
#define LLM_CTX_COMMON_H_

#include <cstddef>
#include <string>

namespace llm_ctx {

constexpr int kVersion = 1;
constexpr int kDefaultMaxTokens = 20;  // 推理窗口截尾 token 上限
constexpr int kCapTokens = 32;         // 增量窗口超过该 token 数后重置到末 max_tokens
constexpr int kCeSeqEnd = 64;          // CE 分区 seq [0, kCeSeqEnd)
constexpr int kBeamSeqBase = 64;       // beam 分区起始 seq
constexpr int kFallbackBytesPerToken = 4;

// 统一上文规则：上文字符 ≤1（含空）→ 「。」锚；≥2 裸用。
inline bool should_anchor(std::size_t chars) { return chars <= 1; }

// 历史兜底缓冲（无 TSF/UIA 时）保留的字节上界：按 max_tokens 推导。
inline std::size_t fallback_byte_cap(int max_tokens) {
  const int n = max_tokens > 0 ? max_tokens : kDefaultMaxTokens;
  return static_cast<std::size_t>(n) *
         static_cast<std::size_t>(kFallbackBytesPerToken);
}

// 增量窗口状态转移判定（纯文本前缀关系）。
inline bool is_growth(const std::string &prev, const std::string &app) {
  return !prev.empty() && app.size() > prev.size() &&
         app.compare(0, prev.size(), prev) == 0;
}

inline bool is_shrink(const std::string &prev, const std::string &app) {
  return !prev.empty() && app.size() < prev.size() &&
         prev.compare(0, app.size(), app) == 0;
}

}  // namespace llm_ctx

#endif  // LLM_CTX_COMMON_H_
