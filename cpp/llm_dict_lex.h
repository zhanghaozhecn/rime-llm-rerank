// llm_dict_lex.h — 方案词典自动读音推导（2026-12-04）。
//
// 目的：带调拼音 / 方言拼音 / 固定码形码方案的整句模式，读音配置必须
// 全自动（方案使用者零配置）。本组件从方案 script_translator 使用的
// 词典（<dict>.dict.yaml）解析字/词读音，为 Chime 词表的每个 CJK
// token 推导读音（音节序列），产出 Beam::ApplyLex 换表条目。
//
// 关键点：
// - 词典码 = canonical 音节串（如 terra 的 zhong1；形码 = 2 码块），
//   与 script_translator 发布的 RimeLattice canonical 音节同源，beam
//   trie 直接可用；
// - Chime token 表面为简体：词典侧（字 + 词）先做繁→简归一化再建桶
//   （llm_t2s_table.h，OpenCC TSCharacters 生成），token 侧同样归一化后
//   等值匹配。多对一（同形多源）在解析期合并、码形全保留，由输入码 +
//   LM 在 beam 里消歧；简体词典是恒等变换；
// - 拼音形码用 Chime 无调基准读音做投影过滤（组合的无调投影 ∈ 该
//   token 基准读音集才保留），防组合爆炸 + 去错组合；非拼音码（形码）
//   不过滤，按权重 cap；
// - 推导结果缓存 llm_rerank/<方案>/beam_lex.bin（键 = dict 路径 +
//   mtime + size + n_vocab + import_tables 各卷 mtime/size + T2S 表指纹）。
#ifndef RIME_GEAR_LLM_DICT_LEX_H_
#define RIME_GEAR_LLM_DICT_LEX_H_

#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "llm_algebra.h"
#include "llm_beam.h"

namespace rime_llm_dict_lex {

// ── 整句读音/规范形先验表（2026-12-08，与源码版同构）──
// sentence_bias.tsv：C 字 读音 logP / W 词 码 logP / N 文本 惩罚 / R 改写。
// 单字 token 查 chars（键 = 字 + "\t" + 音节）；多字 token 查 words（键 =
// 词 + "\t" + 空格连接码）；B 行按词面加正先验。N 行已停发（改写制取代），
// 机制保留供 A/B——插件版暂不消费（ngram 惩罚为空表）。
struct PriorTable {
  std::unordered_map<std::string, float> chars;
  std::unordered_map<std::string, float> words;
  std::unordered_map<std::string, float> boosts;
  std::vector<std::pair<std::string, std::string>> rewrites;
  bool loaded = false;
};

// 读先验表；文件缺失/为空 = 打开失败（调用方按空表处理，行为不变）。
bool LoadPriorTable(const std::string &path, PriorTable *out);

// 读异形词/词形转换表：每行 `非规范形<TAB>规范形`（兼容生成件三列 R 行），
// # 注释；等长（UTF-8 字节）替换，不等长/空行跳过。缺失 = false。
bool LoadRewriteTable(const std::string &path,
                      std::vector<std::pair<std::string, std::string>> *out);

// 推导结果：token 读音条目（tid 升序）+ 统计。
struct LexResult {
  std::vector<rime_llm_beam::LexEntry> entries;
  int covered = 0;            // 有读音的 CJK token 数
  int cjk_tokens = 0;         // CJK token 总数
  int word_hits = 0;          // 词级读音命中的 token 数
  int base_filtered = 0;      // 拼音投影过滤保留的组合数（诊断）
  double seconds = 0.0;       // 推导耗时
  bool alpha_codes = false;   // 词典码形以字母段为主（连写兼容；luna/terra/形码均真）
  double toned_frac = 0.0;    // 带调数字尾码占比（terra ≈1；luna/形码 ≈0）
  // 是否做词典侧繁→简归一化（2026-12-08：形码关——码由字形派生，繁体字的码
  // 不属于简体字面）。缓存键一部分（v5 起写入）。
  bool t2s = true;
  double unknown_syls_frac = 0.0;  // 推导音节 ∉ 编译期音节集 占比（异体系判据）
  // 2026-12-19 方案 speller/algebra 投影（llm_algebra）：字典规范读音 →
  // 用户可输入拼写边表（ProjEdge：拼写 → 规范音节 + 类型）。hash = 规则
  // 内容指纹（缓存键一部分）；applied = 投影生效（条目读音表需按拼写表
  // 建自建音节格，lua 侧 need 判据含本项）。
  uint32_t algebra_hash = 0;
  bool algebra_applied = false;
  std::vector<rime_llm_beam::ProjEdge> proj_edges;
  std::string dict_path;
  unsigned long long dict_mtime = 0;
  unsigned long long dict_size = 0;
  unsigned int n_vocab = 0;
  // import_tables 分卷（2026-12-05）：主 dict 头部引用的卷文件——缓存键
  // 一部分，任一卷缺失/变更 = 重推导。
  struct VolRef {
    std::string path;
    unsigned long long mtime = 0;
    unsigned long long size = 0;
  };
  std::vector<VolRef> vols;
  // 先验表（2026-12-08）：缓存键一部分——路径/mtime/size 变更 = 重推导。
  int prior_hits = 0;         // 附上先验的条目数（诊断）
  std::string prior_path;
  unsigned long long prior_mtime = 0;
  unsigned long long prior_size = 0;
};

// 推导：dict 文件 + token 表面 + 编译期基准读音（投影过滤基准）+ 先验表
// → 结果。prior_path 为空或表未加载 = 不附先验（prior 全 0，行为与旧版
// 一致）；路径仍记入缓存键（文件后来出现 = mtime 变化 → 重推导）。
bool Derive(const std::string &dict_path, const std::string &prior_path,
            const PriorTable &prior,
            const std::vector<std::string> &tok_text,
            const std::vector<std::vector<std::vector<std::string>>> &base,
            LexResult *out, bool t2s = true,
            const rime_llm_algebra::Projection *alg = nullptr);

// 缓存（llm_rerank/<方案>/beam_lex.bin）。Load 校验头（dict 路径一致 +
// mtime + size + n_vocab + 先验表签名 + algebra 规则指纹一致），失配返回
// false。
bool LoadCache(const std::string &cache_path,
               const std::string &dict_path_expect,
               const std::string &prior_path_expect, unsigned n_vocab_expect,
               LexResult *out, bool t2s_expect = true,
               uint32_t algebra_hash_expect = 0);
bool SaveCache(const std::string &cache_path, const LexResult &res);

}  // namespace rime_llm_dict_lex

#endif  // RIME_GEAR_LLM_DICT_LEX_H_
