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
#include <mutex>
#include <string>
#include <utility>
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

// 编码约束词候选（2026-12-04 统一解码 Step C；2026-12-04 晚 OOV 注入扩展）：
// beam 逐步扩展的每个 token 都是 trie 终端的词级 piece 完成项——单 piece
// 直接成词，另沿假设回看拼 2..`RIME_LLM_OOV_PIECES` 个相邻 piece 成多
// piece 词（充电|宝 → 充电宝，零额外 decode）；filter 终审后注入候选列表。
struct WordCand {
  std::string text;
  int start = 0;      // 覆盖 code 起点
  int end = 0;        // 覆盖 code 终点
  double alpha = 0.0; // 路径质量 h.total()（跨路径 logaddexp 合并）
  double share = 0.0; // alpha / 末位置桶总质量（0..1；剪枝截尾 → 略偏高）
  int pieces = 1;     // 构成 piece 数（多 piece = 相邻 token 拼接）
  // 2026-12-10：该词码是否完整全拼。OOV 池只收 full=true；rank_words
  //（层内提权池）不过滤——简拼输入也要能提权。
  bool full = true;
};

// CE step1 合批（2026-12-05）：lua 在 beam_sentences 前把评分窗超集候选
// 文本交进来，C++ 预计划（去重首 token + seq_cp worker seq）后搭 beam 首个
// 位置 decode 的同一批次——省掉 score_batch 独立 step2 decode 的一道
// ~8.7ms 权重流式地板。抓取的 (max,lse,logits) 经 HandedStep1 快照随
// async_submit 交给 worker。
struct ExtraRow {
  int seq = 0;
  int token = 0;
  int pos = 0;
};
struct ExtraOut {
  bool decoded = false;               // 合批 decode 真的发生且成功
  std::vector<float> rmax;            // 每行 CE_LSE max
  std::vector<double> rlse;           // 每行 CE_LSE lse
  std::vector<std::vector<float>> logits;  // 每行全词表 logits（抓取副本）
};

// 用户词频先验命中（2026-12-09 控制台协议 v10，两版同构）：首选路径上
// 实际吃到 bonus 的 token（只记 bonus>0 的多字词；单字/未命中不出现）。
struct UserHit {
  std::string text;    // token 词面
  int start = 0;       // 覆盖 code 起点（绝对偏移，与 rank_words 同坐标）
  int end = 0;         // 覆盖 code 终点
  double eff = 0.0;    // 查询 eff（已按 uf_tick 衰减）
  float bonus = 0.0f;  // 实际加到 token 边 chan 上的 nats
};

struct Result {
  bool ok = false;
  std::vector<Sentence> sentences;   // 分数降序、文本去重
  bool full_confident = false;       // 首选句整句自信
  std::string prefix;                // 首选句的最长自信**严格前缀**（可空）
  int prefix_end = 0;                // prefix 覆盖的 code 偏移
  int n_tokens = 0;                  // 首选句 token 数
  double pfull = 0.0;                // 整句置信 p_末（调试 GUI B 行，2026-12-04）
  // 每句置信（2026-12-10 用户令，候选槽位标定依据；与源码版同构）：
  // 与 sentences 对齐；p_i = 终态位置快照里该句文本的 LM 质量 / 总质量
  // （与 pj 同口径，p_1 ≈ pfull）。Lua 侧候选 2/3 决策用 sentence_p[2]。
  std::vector<double> sentence_p;
  // 首选句逐音节码终点（2026-12-18，同步源码 v2026.12.18-1 的 67890 逐字码
  // 偏移）：多音节 token 在音节格上回溯切出音节边界；任一 token 切不开则
  // 整体为空（调用方回退词终点口径并按字数校验）。
  std::vector<int> top_syl_ends;
  std::vector<WordCand> words;       // 词边界候选（share 降序、(text,start,end)
                                     // logaddexp 合并、每 span ≤4、cap 16）
  // 满覆盖重排词池（2026-12-09 用户令）：与 words 同源（merged 后 share 降序），
  // 但每 span ≤8、cap 64——供 filter 把「LLM beam 到的字词」在同类型层内
  // 提权；OOV 仍只用 words 池，两池互不影响。
  std::vector<WordCand> rank_words;
  // 用户词频先验调试（2026-12-09 控制台协议 v10）：开关 / 查询 tick /
  // 镜像条目数 + 首选路径命中词（B/U 行数据源）。
  bool uf_on = false;
  long long uf_tick = 0;
  size_t uf_entries = 0;
  std::vector<UserHit> uf_hits;
  // 免费行扩容（2026-12-05）：终态活性假设导出——词候选 token 序列为某条
  // 路径**前缀**时，score_batch 直接取 ces[k] 当 CE 分量（与 ce_target 同
  // 式：动态行 lse 折算的绝对 CE），该候选不进 decode 行计划。beam 与
  // score_batch 的 ubatch 形状不同 → 数值有低位的浮点差（同 KV 内容），
  // 融合序不受影响。
  struct PathRow {
    std::vector<int> tids;
    std::vector<double> ces;
  };
  std::vector<PathRow> paths;
  double ms = 0.0;
};

// 词典读音表条目（2026-12-04 llm_dict_lex 推导产物）：token id → 音节
// 序列读音（方案词典 canonical 码，如 terra 的 zhong1；形码 = 2 码块）。
struct LexEntry {
  int tid = 0;
  std::vector<std::string> syls;  // 音节序列（trie 路径 = 逐音节子节点）
  // 2026-12-08 整句读音先验（log P，负值=降权；0 = 无）。llm_dict_lex 从
  // sentence_bias.tsv 查得：单字 token 用字+读音，多字 token 用词+码。
  float prior = 0.0f;
};

// 2026-12-19 方案 speller/algebra 投影边：输入拼写 → 规范音节（trie 键）。
// 插件版无 RimeLattice；algebra 方案（拼读双拼/双拼/带调等）由 llm_dict_lex
// 注入本表，beam 自建音节格按「输入码子串 → 规范音节」建边（与 librime
// prism 的 spelling→syllable 映射同源，trie 仍按规范读音建）。
struct ProjEdge {
  std::string spelling;   // 用户可输入拼写（如 jn / vs / jin）
  std::string canonical;  // 词典规范读音（trie 键，如 jin1）
  uint8_t type = 0;       // beam 边类型：0 正常 / 1 简拼 / 2 模糊
};

class Beam {
 public:
  static Beam &Instance();

  // 模型就绪后调用（load_model 线程）。ext_ctx = filter 的共享 context
  //（2026-12-04 单 context 合并，beam 分区 seq [64..255]）；ctx_mu =
  // 推理全局锁（filter 的 g_mutex）。vocab 词表须为 Chime 36,864。
  bool Init(llama_model *model, const llama_vocab *vocab, int n_threads,
            llama_context *ext_ctx, std::mutex *ctx_mu);
  // 模型卸载前调用（先于 llama_model_free）。**调用方必须已持 ctx_mu**
  //（unload_model 持 g_mutex 调入）；本函数不加锁、不释放 ctx
  //（ctx 归 filter），只解除引用。
  void Shutdown();
  void ResetCache();
  bool ready() const { return ready_.load(); }

  // 束宽配置（2026-12-07 用户定案 sent_beam 配置项）：运行期改宽度——
  // 增量缓存键 cache.beam 使变宽自动冷跑（无需额外失效）。raw 钳 [1,32]；
  // config 层（schema sent_beam）钳 [4,8]。未调用时用 Init 的 env 兜底值。
  void SetBeam(int beam);

  // 纠错编辑边开关（2026-12-14 插件同步，源码 12-09 通道）：一次性全量
  // 重算（`` ` ``）时置位、Run 后恢复 false；按键路径保持零编辑边。
  // 形码由调用方判定不启用（字母码非拼音）。默认 false。
  void SetCorrection(bool on);

  // 用户词频先验（2026-12-09 用户令）：整句模式 token 边加
  // β·log1p(eff(word, code_slice))——让 beam 组句贴合用户习惯，不新增
  // 推理预算。lua/filter 在账本载入/增量 bump/refund 时灌入；beam 按
  // (词,码) 精确命中，miss 回退词级聚合（与层1 同源），eff 用 UserFreqSetNow
  // 的 tick 做查询式衰减（τ=400）。只作用于 ≥MINLEN 字的词 token。
  // 开关/参数：RIME_LLM_BEAM_USERFREQ（1=开）、RIME_LLM_BEAM_FREQ_BETA
  // （2.0）、RIME_LLM_BEAM_FREQ_CAP（6.0 nats）、RIME_LLM_BEAM_FREQ_MINLEN
  // （2 字）。空账本 = 零扰动。
  void UserFreqClear();
  void UserFreqPut(const std::string &word, const std::string &code,
                   double dee, long long tick);
  void UserFreqErase(const std::string &word, const std::string &code);
  void UserFreqSetNow(long long tick);

  // code = 活动段切片；ctx = 归一化上文（不含组合区）。
  // lattice 非空且与 code 同坐标系时使用它，否则按全拼音节集自建。
  bool Run(const std::string &code, const std::string &ctx,
           const std::vector<LatEdge> *lattice, Result *out);

  // 前缀交接（2026-12-04 Step B，统一上文规则）：ctx_ids = filter 权威
  // 上下文 token（与词 CE 同一序列，KV 已在共享池 seq 0 上），
  // root_logits = ctx 末位 logits（filter 的 ensure_ctx_kv 产出）。
  // beam 不再 prefill 上文——根假设 seq_cp 自 seq 0。
  bool Run(const std::string &code, const std::vector<uint32_t> &ctx_ids,
           const std::vector<float> &root_logits,
           const std::vector<LatEdge> *lattice, Result *out);

  // CE step1 合批版（2026-12-05）：extra 行搭本键**首个**位置 decode 的
  // 同批次（只附一次）；decode 成功后抓各行 logits + CE_LSE 到 extra_out。
  // 返回 false 或 extra_out->decoded=false 时调用方须回退独立 step2 decode
  // 并自行清理 extra 行的 worker seq。须持 ctx_mu 调用（合例行与 beam
  // 共享同一 ubatch，必须同一锁内）——本重载**不再自行加锁**。
  bool Run(const std::string &code, const std::vector<uint32_t> &ctx_ids,
           const std::vector<float> &root_logits,
           const std::vector<LatEdge> *lattice, Result *out,
           const std::vector<ExtraRow> *extra, ExtraOut *extra_out);

  // 自动全量精算（2026-12-15，源码版同构）：按给定束宽冷搜整码（不读/
  // 不写增量缓存，清空 beam 分区 seq 后重建），带取消标志与 deadline。
  // 须持 ctx_mu 调用（同合批版）。
  bool RunFull(const std::string &code, const std::vector<uint32_t> &ctx_ids,
               const std::vector<float> &root_logits,
               const std::vector<LatEdge> *lattice,
               const std::atomic<bool> *cancel, double deadline_ms, int beam,
               bool corr, Result *out);

  // 词典读音推导源快照（2026-12-04，llm_dict_lex 消费）：token 表面 +
  // 编译期基准读音（tid → 读音列表，读音 = 音节序列）。内部短持 ctx 锁
  // 拷贝（约几 MB，一次性）。
  void SnapshotForLex(std::vector<std::string> *texts,
                      std::vector<std::vector<std::vector<std::string>>> *base);
  // 换词典读音表（llm_dict_lex 推导产物，2026-12-04）：trie 在锁外重建
  //（纯 CPU，几十 ms），ctx 锁内换指针 + 重置增量状态缓存（KV seq 复用/
  // pos_hyps 快照跨读音表不可信）。失败（空表/未就绪）返回 false，现表
  // 保持不变。
  // algebra_lex = 本次换表来自方案 speller/algebra 投影；proj = 输入拼写 →
  // 规范音节边表（拼写即用户输入码形，已含方案声明的简拼/派生；自建格
  // 按 proj 建边，不再合成首字母简拼边）。
  bool ApplyLex(const std::vector<LexEntry> &entries, bool algebra_lex = false,
                const std::vector<ProjEdge> *proj = nullptr);

  // 只覆盖先验、不换表（2026-12-08，源码版同构）：全拼类方案判据不过、
  // 保持编译期读音表时，按 (音节路径,tid) 覆盖 trie 先验。trie 结构与
  // syls 不动、缓存不动——行为变化只来自路径分。无命中返回 false。
  bool ApplyPriors(const std::vector<LexEntry> &entries);

  // 2026-12-14 同步源码版（单字排序）：该文本在 beam 读音表里能否读成 code
  // slice——全拼相等 / 音节拼接前缀 / 首字母缩写任一命中即 true。表里没有该
  // 文本 → true（不拦）。lua 层内 CE 证据门用：引擎 dict 的 0% 权重读音
  //（luna 还 xuan）在 beam 表里读不出，CE1 只反映字频 → 会把 还 顶到前面。
  bool SupportsReading(const std::string &text, const std::string &slice) const;

  // 2026-12-14 同步源码版：单字整读 fallback（无 syll_chars.tsv 的方案）：
  // 1=读音拼接恰等于 slice；0=读音与 slice 互为前缀（tier1）；-1=未就绪/
  // 表内无该文本/读音对不上（不判 tier）。
  int SingleCharExactReading(const std::string &text,
                             const std::string &slice) const;

  // 非规范形词形转换（2026-12-08，源码版同构）：终态文本改写（左→右扫描、
  // 长模式优先、等长替换）。只改表面文本，token 序列与分数不动；装载时按
  // 模式字节长度降序排。空表 = 关闭（形码 / 用户清空）。
  void SetRewrites(
      const std::vector<std::pair<std::string, std::string>> &rewrites);

 private:
  Beam() = default;
  Beam(const Beam &) = delete;
  Beam &operator=(const Beam &) = delete;

  struct Impl;
  Impl *impl_ = nullptr;
  std::atomic<bool> ready_{false};

  bool RunLocked(const std::string &code,
                 const std::vector<uint32_t> &prefix_ids,
                 const std::vector<float> &root_logits, bool ext_prefix,
                 const std::vector<LatEdge> *lattice, Result *out,
                 const std::vector<ExtraRow> *extra = nullptr,
                 ExtraOut *extra_out = nullptr);
};

}  // namespace rime_llm_beam

#endif  // RIME_GEAR_LLM_BEAM_H_
