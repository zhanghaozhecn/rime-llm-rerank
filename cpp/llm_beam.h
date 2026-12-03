// llm_beam.h — LLM 整句 beam（Route A）移植：词级 SNLM + Rime 音节格。
//
// 2026-12-03 用户定案「统一整句模式」：整句候选 1 = LLM beam 首选句，
// 候选 2 = 全自信时的第二句 / 不全自信时的最长自信前缀（前缀可跨多个
// token/词）。不再使用 ngram 组句、句子 CE、前缀自动确认。
//
// 算法与 probe-scratch/chime_conv/routea12l.cpp 同构：音节同步 bucket +
// 逐 beam 惰性 KV（parent_seq + pending）、同文本 logaddexp 合并、闭句标点
// 加分（。，？！）、前缀 "。" + 上文尾部。音节格优先用 script_translator
// 发布的 RimeLattice（全拼/简拼/模糊音/双拼同源），缺失时按全拼音节集
// 自建（与原型一致）。
//
// 置信（规则，不依赖 ngram）：沿首选路径逐 token 记录「首选边相对最优
// 异边」的 log 概率差；从头连续 ≥ 阈值（默认 3.0 nats）的 token 数为
// 自信长度。全部 token 自信 = 整句自信。
#ifndef RIME_GEAR_LLM_BEAM_H_
#define RIME_GEAR_LLM_BEAM_H_

#include <atomic>
#include <string>
#include <vector>

#include "llama.h"

namespace rime_llm_beam {

// 一条音节边（与 llm_filter 的 LlmLatticeEdge 同坐标系；type 为组句器
// 边类：0 全拼 / 1 简拼-补全 / 2 模糊）。
struct LatEdge {
  int start = 0;
  int end = 0;
  std::string syllable;
  int type = 0;
};

struct Word {
  std::string text;
  int code_end = 0;   // 该词覆盖到 code[0..code_end) 结束
};

struct Sentence {
  std::string text;
  std::vector<Word> words;
  double score = 0.0;
};

struct Result {
  bool ok = false;
  std::vector<Sentence> sentences;   // 分数降序、文本去重
  bool full_confident = false;       // 首选句整句自信
  std::string prefix;                // 首选句的最长自信**严格前缀**（可空）
  int prefix_end = 0;                // prefix 覆盖的 code 偏移
  int n_tokens = 0;                  // 首选句 token 数
  double ms = 0.0;
};

class Beam {
 public:
  static Beam &Instance();

  // 模型就绪后调用（load_model 线程）。vocab 词表须为 Chime 36,864。
  bool Init(llama_model *model, const llama_vocab *vocab, int n_threads);
  // 模型卸载前调用（先于 llama_model_free）。
  void Shutdown();
  void ResetCache();
  bool ready() const { return ready_.load(); }

  // code = 活动段切片；ctx = 归一化上文（不含组合区）。
  // lattice 非空且与 code 同坐标系时用它；否则自建全拼 + 简拼音节格
  // （插件版无 RimeLattice）。
  bool Run(const std::string &code, const std::string &ctx,
           const std::vector<LatEdge> *lattice, Result *out);

 private:
  Beam() = default;
  Beam(const Beam &) = delete;
  Beam &operator=(const Beam &) = delete;

  struct Impl;
  Impl *impl_ = nullptr;
  std::atomic<bool> ready_{false};

  bool RunLocked(const std::string &code, const std::string &ctx,
                 const std::vector<LatEdge> *lattice, Result *out);
};

}  // namespace rime_llm_beam

#endif  // RIME_GEAR_LLM_BEAM_H_
