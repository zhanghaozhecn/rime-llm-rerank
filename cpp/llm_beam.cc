// llm_beam.cc — LLM 整句 beam（Route A 移植，见 llm_beam.h 头注释）。
// 插件版：无 RimeLattice，音节格自建 = 全拼边 + 简拼边（首字母 / zh·ch·sh）；
// 整码存在全拼路径时只留全拼边（与源码版外部格口径一致）。其余与源码版
// llm_beam.cc 同构（2026-12-04 同步：单 context 分区 / Step B 前缀交接 /
// OOV 词边界 emit / 词典读音表 ApplyLex / walk 记忆化 / seq 池耗尽降级）。
#include "llm_beam.h"
#include "llm_ctx_common.h"

#include "llm_pinyin_table.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace rime_llm_beam {

namespace {

constexpr float kLogZ = 12.521881f;

// 免费行扩容（2026-12-05）：行归一化 + 每步绝对 CE 导出开关。kLogZ 常数
// 只用于 beam 搜索排序（官方 snlm 校准值）；导出给 score_batch 的 CE 必须与
// ce_target 同式（动态行 lse），否则词候选 CE 尺度错、融合序被污染。
// 2026-12-11 默认关闭：Result.paths 恒空（终态桶 slp/tseq 不匹配），免费行
// 命中 0，宿主 36k 词表扫描 ~6.5ms/键；A/B：RIME_LLM_BEAM_ROWS=1 恢复。
static const bool kBeamRows = [] {
  const char *e = getenv("RIME_LLM_BEAM_ROWS");
  return e && e[0] != '0';
}();

// CE_LSE 跳过（2026-12-11）：beam 只用 logits（kLogZ 常量）；关掉图内
// (max,skip-logsumexp) 省每行 ~0.145ms 词表扫描。A/B：=0 恢复。
static const bool kBeamCeLseOff = [] {
  const char *e = getenv("RIME_LLM_CE_LSE_BEAM");
  return !(e && e[0] == '0');
}();

// 稀疏 head（2026-12-11）：beam 步只算 lattice 边的 logits（gather
// 输出词表行）；CE/ctx 保持满 head。与 kBeamRows 互斥。A/B：=0 关闭。
static const bool kSparseHead = [] {
  const char *e = getenv("RIME_LLM_SPARSE_HEAD");
  return !(e && e[0] == '0');
}();

// 行 (max, logΣexp)——与 ensure_ctx_kv 的归一化量同口径（相对最大值）。
// 截尾：exp(−16) ≈ 1e-7，对 lse 影响可忽略；截掉后 exp 调用只剩头部几百
// 个 token，整行两遍扫描 ~40µs。
static void beam_row_norm(const float *lg, int n, float *m_out,
                          double *lse_out) {
  float m = lg[0];
  for (int t = 1; t < n; t++) m = (std::max)(m, lg[t]);
  double acc = 0.0;
  for (int t = 0; t < n; t++) {
    const double d = (double)lg[t] - (double)m;
    if (d > -16.0) acc += std::exp(d);
  }
  *m_out = m;
  *lse_out = std::log(acc);
}
constexpr int kMaxDepth = 5;    // token 读音音节数上限（词表实际最大 4）
constexpr int kMaxSurfSpan = 6; // 贪心分词单 token 最大字数
// beam 逐候选 seq 上限 = llama LLAMA_MAX_SEQ（mirror 头文件已抬 1024）。
// 长码的 parent seq 累积由 PruneSeqs 按预算裁剪（2026-12-03 长句断言修）。
// 2026-12-14 与源码版同步：默认 768（一次性全句 b10 在 256 池耗尽丢假设），
// env RIME_LLM_SEQ_MAX [256,1024] 覆盖。
static int kMaxSeqs_rt() {
  static const int v = [] {
    const char *e = getenv("RIME_LLM_SEQ_MAX");
    int n = e && *e ? atoi(e) : 768;
    if (n < 256) n = 256;
    if (n > 1024) n = 1024;
    return n;
  }();
  return v;
}
// 单 context 分区（2026-12-04 Step A）：beam 与词 CE 共用 filter 的一个
// llama_context（n_ctx 4096 / n_seq_max 256）。CE 分区 [0..63]（ctx seq 0、
// worker 行 1..、整句基座 19——全部维持现值不动），beam 分区 [64..255]：
// prefix seq = kSeqBase，假设行 AllocSeq 从 kSeqBase+1 起。容量 192 ≥
// PruneSeqs 预算 96 + 本键新分配余量。
constexpr int kSeqBase = llm_ctx::kBeamSeqBase;

struct TrieNode {
  std::unordered_map<std::string, int> child;
  std::vector<uint32_t> tids;
  // 与 tids 平行（2026-12-08：sentence_bias.tsv 读音先验；缺省 0）。
  std::vector<float> priors;
};

struct SEdge {
  uint32_t tid = 0;
  int end = 0;
  float chan = 0.0f;
  // 2026-12-14 纠错（与源码 12-09 通道同构）：该 token 边途经的编辑数 /
  // 最后一个编辑的音节起点
  int edits = 0;
  int last_edit = -1;
  // 2026-12-10 OOV 生成门（与源码版同构）：该 token 的码是否完整全拼
  //（途经音节边全为 type 0）；false = 含简拼/补全/模糊边，OOV 池不收。
  bool full = false;
};

struct Hyp {
  std::string text;
  std::vector<uint32_t> tseq;   // 句内 token id（不含 prefix）
  std::vector<int> pend;        // 每个 token 结束的 code 偏移
  std::vector<float> pdelta;    // 每步「首选边 − 最优异边」log 概率差
  // 免费行扩容（2026-12-05）：每步**绝对 CE**（ce_target 同式：动态行
  // lse 折算；kLogZ 常数只用于 beam 搜索排序，不能当 CE 导出）。
  std::vector<double> slp;
  int parent_seq = 0;
  uint32_t pending = 0;
  int ntok = 0;                 // 含 prefix 的总 token 数
  double lm = 0.0;
  double chan = 0.0;
  double best_path_total = 0.0;
  int src_pos = 0;
  // 增量状态缓存（2026-12-03 晚）：上一轮在该位置已 decode 完 pending 的
  // KV seq 与 logits 行；命中 = 本键不再 decode，直接用它做扩展。
  int state_seq = -1;
  const std::vector<float> *state_logits = nullptr;
  // 2026-12-14 纠错：累计编辑数 / 最后编辑位置（分配策略与日志用）
  int edits = 0;
  int last_edit = -1;
  bool all_full = true;   // 2026-12-10 OOV 生成门：路径全为完整全拼
  double total() const { return lm + chan; }
};

struct CacheHyp {
  std::string text;
  std::vector<uint32_t> tseq;
  std::vector<int> pend;
  std::vector<float> pdelta;
  std::vector<double> slp;   // 与 Hyp.slp 同口径（增量快照跨键携带）
  int parent_seq = 0;
  uint32_t pending = 0;
  int ntok = 0;
  double lm = 0.0;
  double chan = 0.0;
  double best_path_total = 0.0;
  int src_pos = 0;
  int edits = 0;
  int last_edit = -1;
  bool all_full = true;   // 2026-12-10 OOV 生成门（同 Hyp.all_full）
};

struct CacheState {
  int seq = -1;
  std::vector<float> logits;
};

struct BeamCache {
  bool valid = false;
  std::string code;
  std::vector<uint32_t> ctx_ids;  // 上文键（Step B：统一为 token 序列比较）
  int beam = 0;
  std::vector<std::vector<std::pair<int, CacheHyp>>> out;
  // (位置, 文本) → 该位置已 decode 完 pending 的状态（末 16 个位置）
  std::vector<std::pair<std::string, CacheState>> states;
  // 前缀 logits（与 ctx 绑定）：增量时重做 root 展开，补上「追加字符后才
  // 完整」的 0 起点长词边（如 中华人民 0→14），否则冷/增量会分叉。
  std::vector<float> root_logits;
  // 每位置活性前缀快照（text, lm），置信 p_j 用。增量时冻结区（< reuse_until）
  // 的位置本键不再重算 → 直接复用上一轮快照，否则自信前缀会比冷算短一档
  // （2026-12-03 实测 zhonghuarenmingo：增量前缀比冷算少一截）。
  std::vector<std::vector<std::pair<std::string, double>>> pos_hyps;
};

std::string state_key(int pos, const std::vector<uint32_t> &tseq) {
  // 2026-12-03 修：键必须含 **token 序列**而不只是表面文本——同一表面文本
  // 可能有多种分词（中+华 vs 中华），KV/logits 不同；按文本复用会把别的
  // 分词的状态塞给当前路径，后续 token 的 logprob 偏 ~0.5 nats（实测
  // zhonghuarenming 增量前缀 0.777 vs 冷算 0.815，跨 τ=0.8 分叉）。
  std::string k = std::to_string(pos);
  k.push_back('\x1f');
  for (size_t i = 0; i < tseq.size(); i++) {
    if (i) k.push_back(',');
    k += std::to_string(tseq[i]);
  }
  return k;
}

bool is_space(char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

bool is_cjk_cp(uint32_t cp) { return cp >= 0x4E00 && cp <= 0x9FA5; }

uint32_t last_cp(const std::string &s) {
  if (s.empty()) return 0;
  size_t i = s.size();
  while (i > 0 && ((unsigned char)s[i - 1] & 0xC0) == 0x80) i--;
  if (i == 0) return 0;
  unsigned char c = (unsigned char)s[i - 1];
  size_t len = s.size() - (i - 1);
  uint32_t cp = c;
  if (len == 2) {
    cp = ((c & 0x1F) << 6) | ((unsigned char)s[i] & 0x3F);
  } else if (len == 3) {
    cp = ((c & 0x0F) << 12) | (((unsigned char)s[i] & 0x3F) << 6) |
         ((unsigned char)s[i + 1] & 0x3F);
  }
  return cp;
}

uint32_t first_cp(const std::string &s) {
  if (s.empty()) return 0;
  unsigned char c = (unsigned char)s[0];
  if (c < 0x80) return c;
  if ((c & 0xE0) == 0xC0)
    return ((c & 0x1F) << 6) | ((unsigned char)s[1] & 0x3F);
  if ((c & 0xF0) == 0xE0)
    return ((c & 0x0F) << 12) | (((unsigned char)s[1] & 0x3F) << 6) |
           ((unsigned char)s[2] & 0x3F);
  return c;
}

std::string append_surface(const std::string &prefix, const std::string &tok) {
  if (prefix.empty()) return tok;
  std::string out = prefix;
  uint32_t p = last_cp(prefix), q = first_cp(tok);
  bool pc = is_cjk_cp(p), qc = is_cjk_cp(q);
  bool pa = (p < 0x80) && (isalnum((int)p) != 0);
  bool qa = (q < 0x80) && (isalnum((int)q) != 0);
  if ((pc && qa) || (pa && qc) || (pa && qa)) out.push_back(' ');
  out += tok;
  return out;
}

// 非规范形词形转换（2026-12-08，源码版同构）：beam 终态文本改写（左→右
// 扫描、长模式优先——「甚么」是「为甚么」的子串）。只处理等长词对（装载
// 侧已保证），字节位置不动：Sentence.words 的字节 span 与 prefix_end 偏移
// 保持有效。改写不触碰 beam 搜索与 token 序列——LM 概率质量不丢（扣分制
// 曾致 想像→想向 同音墙副作用）。
std::string rewrite_text(
    const std::vector<std::pair<std::string, std::string>> &rw,
    const std::string &text, int *hits) {
  if (rw.empty() || text.empty()) return text;
  std::string out;
  out.reserve(text.size());
  size_t i = 0;
  while (i < text.size()) {
    bool hit = false;
    for (const auto &kv : rw) {
      const size_t n = kv.first.size();
      if (n && i + n <= text.size() && text.compare(i, n, kv.first) == 0) {
        out += kv.second;
        i += n;
        hit = true;
        if (hits) (*hits)++;
        break;
      }
    }
    if (!hit) out.push_back(text[i++]);
  }
  return out;
}

float logaddexp(float a, float b) {
  if (a == -INFINITY) return b;
  if (b == -INFINITY) return a;
  float m = (std::max)(a, b);
  return m + std::log(std::exp(a - m) + std::exp(b - m));
}

float edge_penalty(int type) {
  if (type == 1) return std::log(0.1f);   // 简拼 / 补全
  if (type == 2) return std::log(0.5f);   // 模糊音
  if (type == 3) return std::log(0.01f);  // 纠错编辑边（2026-12-14 插件同步）
  return 0.0f;
}

void beam_log(const char *fmt, ...) {
  static const bool on = [] {
    const char *e = getenv("RIME_LLM_BEAM_DBG");
    return e && e[0] == '1';
  }();
  if (!on) return;
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
}

int env_int(const char *name, int def, int lo, int hi) {
  const char *e = getenv(name);
  if (!e || !*e) return def;
  int v = atoi(e);
  return v < lo || v > hi ? def : v;
}

float env_float(const char *name, float def, float lo, float hi) {
  const char *e = getenv(name);
  if (!e || !*e) return def;
  float v = (float)atof(e);
  return v < lo || v > hi ? def : v;
}

// ── 纠错编辑边（2026-12-14 插件同步，源码 12-09 通道原样移植）──
// 与 probe-scratch/typo/typo_model.py 同一模型：每字母 p 发生一次事件，
// q_sub 替换（target→typed 邻键）/ 1−q_sub 换位；核 h/v/d/far 四档份额，
// 同手 ×1 / 跨手 ×cross。边代价 = −log P(typed|intended)（nats，含
// (1−p) 归一化）。默认合法窗口也生成（合法窗边加 VALID_PEN 1 nat 惩罚，
// VALIDWIN=1 退回只非法窗口）。
constexpr float kTypoInf = -1e30f;

struct TypoKeyCoord {
  float x, y;
};

int typo_key_idx(char c) {
  return (c >= 'a' && c <= 'z') ? c - 'a' : -1;
}

bool typo_left_hand(int idx) {
  static const char *kLeft = "qwertasdfgzxcvb";
  char c = (char)('a' + idx);
  return std::strchr(kLeft, c) != nullptr;
}

const std::array<TypoKeyCoord, 26> &typo_layout() {
  static const auto a = [] {
    std::array<TypoKeyCoord, 26> r{};
    const char *rows[3] = {"qwertyuiop", "asdfghjkl", "zxcvbnm"};
    const float off[3] = {0.0f, 0.25f, 0.5f};
    for (int row = 0; row < 3; row++)
      for (int c = 0; rows[row][c]; c++) {
        int idx = typo_key_idx(rows[row][c]);
        if (idx >= 0) r[(size_t)idx] = {c + off[row], (float)row};
      }
    return r;
  }();
  return a;
}

// 0=h 同行左右；1=v 相邻行错位（|dx|<=0.75）；2=d 对角；3=far
int typo_bin(int t, int y) {
  const auto &a = typo_layout();
  const float dx = std::fabs(a[(size_t)t].x - a[(size_t)y].x);
  const float dy = std::fabs(a[(size_t)t].y - a[(size_t)y].y);
  if (dy == 0.0f) return std::fabs(dx - 1.0f) < 1e-6f ? 0 : 3;
  if (dy == 1.0f) {
    if (dx <= 0.75f) return 1;
    if (dx <= 1.5f) return 2;
  }
  return 3;
}

struct TypoTable {
  float sub[26][26];  // −log P(typed|intended)，含 q_sub 与 (1−p) 归一化
  float trans[2];     // [0]=同手 [1]=跨手
  float miss;         // 漏键（typed 少一字母）：−log P(typed|intended)
  float extra;        // 多键（typed 多一字母）：−log P(typed|intended)
};

const TypoTable &typo_table() {
  static const TypoTable t = [] {
    TypoTable T{};
    const char *mode = getenv("RIME_LLM_CORR_KERNEL");
    const std::string m = mode ? mode : "w";
    float k[4] = {0.517f, 0.238f, 0.023f, 0.221f};  // 个人数据（串击，688 替换）
    if (m == "h2") {
      k[0] = 1.0f; k[1] = k[2] = k[3] = 0.0f;
    } else if (m == "s6") {
      k[0] = 0.685f; k[1] = 0.315f; k[2] = k[3] = 0.0f;
    } else if (m == "d8") {
      k[0] = 0.665f; k[1] = 0.306f; k[2] = 0.029f; k[3] = 0.0f;
    }
    const float p = env_float("RIME_LLM_CORR_P", 0.05f, 1e-4f, 0.5f);
    const float qsub = env_float("RIME_LLM_CORR_QSUB", 0.637f, 0.05f, 0.95f);
    const float cross = env_float("RIME_LLM_CORR_CROSS", 0.60f, 0.02f, 1.0f);
    const float l1p = std::log1p(-p);
    for (int ti = 0; ti < 26; ti++) {
      int cnt[4] = {0, 0, 0, 0};
      for (int yi = 0; yi < 26; yi++)
        if (yi != ti) cnt[typo_bin(ti, yi)]++;
      float w[26] = {0.0f};
      float wsum = 0.0f;
      for (int yi = 0; yi < 26; yi++) {
        if (yi == ti) continue;
        const int b = typo_bin(ti, yi);
        float v = cnt[b] ? k[b] / (float)cnt[b] : 0.0f;
        if (typo_left_hand(ti) != typo_left_hand(yi)) v *= cross;
        w[yi] = v;
        wsum += v;
      }
      for (int yi = 0; yi < 26; yi++) {
        if (w[yi] <= 0.0f || wsum <= 0.0f) {
          T.sub[ti][yi] = kTypoInf;
          continue;
        }
        const float prob = p * qsub * w[yi] / wsum;
        T.sub[ti][yi] = prob > 0.0f ? std::log(prob) - l1p : kTypoInf;
      }
    }
    const float qtr = 1.0f - qsub;
    for (int c = 0; c < 2; c++) {
      const float bias = c ? 0.75f : 0.25f;  // c=1 跨手（拼音换位以跨手为主）
      const float x = p * qtr * bias;
      T.trans[(size_t)c] = x > 0.0f ? std::log(x) - 2.0f * l1p : kTypoInf;
    }
    // 漏键 / 多键通道（2026-12-16）：与替换、换位并列的独立通道，默认开启。
    // 概率分开标定（Sogou 真实拼音纠错对：删除 47% / 插入 28%，漏键比多键
    // 常见）；与替换同口径的 −log P + (1−p) 归一化。设 0 关闭该通道。
    const float pmiss = env_float("RIME_LLM_CORR_PMISS", 0.012f, 0.0f, 0.5f);
    const float pextra = env_float("RIME_LLM_CORR_PEXTRA", 0.008f, 0.0f, 0.5f);
    T.miss = pmiss > 0.0f ? std::log(pmiss) - std::log1p(-pmiss) : kTypoInf;
    T.extra = pextra > 0.0f ? std::log(pextra) - std::log1p(-pextra) : kTypoInf;
    return T;
  }();
  return t;
}

bool is_letters_code(const std::string &code) {
  if (code.size() < 2) return false;
  for (char c : code)
    if (c < 'a' || c > 'z') return false;
  return true;
}

}  // namespace

struct Beam::Impl {
  llama_model *model = nullptr;
  const llama_vocab *vocab = nullptr;
  int n_threads = 4;
  int n_vocab = 0;
  std::vector<std::string> tok_text;
  std::unordered_map<std::string, uint32_t> tok_id;
  std::vector<char> trad;
  std::vector<TrieNode> trie;
  std::unordered_set<std::string> syls;
  // 2026-12-19 方案 speller/algebra 投影：输入拼写 → [(规范音节, beam 类型)]。
  // algebra_lex = 读音表由投影驱动：自建音节格按本表建边（输入码子串 L →
  // end=st+L、trie 键=规范音节）；不再合成首字母简拼边，零声母 OOV 门也
  // 不按拼音首字母判（码形未必是拼音）。与 sup 同锁（sup_mu）读写。
  std::unordered_map<std::string, std::vector<std::pair<std::string, uint8_t>>>
      in_map;
  int max_in_syl = 0;  // 输入拼写最大字节长（自建格窗口上限）
  bool algebra_lex = false;
  int max_syl = 6;
  // 编译期基准读音（2026-12-04，Init 解析 llm_pinyin_table.h 留存）：
  // tid → 读音列表（读音 = 音节序列），词典推导（llm_dict_lex）的投影
  // 过滤基准。ApplyLex 换表不动它。
  std::vector<std::vector<std::vector<std::string>>> base_readings;
  // 读音支持表（2026-12-14 同步源码版）：text → 读音（音节序列）。Init 由
  // 编译期 chunk 填充、ApplyLex 换表时整体重建。供桥 `llm.supports_reading`
  // 查询——lua 层内 CE 证据门（引擎 dict 的 0% 权重读音，如 luna 还 xuan，
  // 在 beam 表里读不出 → 不发 CE 证据，否则 CE1 只看字频会把 还 顶到前面）。
  // 独立锁（与 ctx_mu 无关）。
  std::unordered_map<std::string, std::vector<std::vector<std::string>>> sup;
  mutable std::mutex sup_mu;
  int beam = 8;
  // 纠错编辑边（2026-12-14 插件同步）：一次性全量重算（`` ` ``）时由
  // bridge 置位、Run 后恢复；按键路径保持 false（源码 12-09 通道语义）。
  bool corr = false;
  // 后台自动精算（2026-12-15 同步源码版）：bg=true 时不读/不写增量缓存。
  bool bg = false;
  int bg_max_edits = -1;
  const std::atomic<bool> *cancel = nullptr;
  bool has_deadline = false;
  std::chrono::steady_clock::time_point deadline;
  float conf_tau = 0.99f;  // 前缀概率质量阈值（>0）；<0 = 回退边距规则
  float conf_delta = 3.0f; // 边距规则阈值（调试用）
  int ctx_size = 4096;  // 已废弃（Step A 后 n_ctx 归 filter 的共享 context）
  int sent_words = 16;  // 词边界 emit 上限（RIME_LLM_SENT_WORDS，0=关）
  int oov_pieces = 2;   // 多 piece 拼词最大 piece 数（RIME_LLM_OOV_PIECES）
  // ── 用户词频 token 先验（2026-12-09 用户令）──
  // 账本镜像（词 → [(码, dee, tick)]）；eff = dee·exp((tick−now)/400) 查询式
  // 衰减（与层1 同源）。增量 put/erase 由 lua/filter 在载入/bump/refund 时调。
  struct UserFreqRec {
    double dee = 0;
    long long tick = 0;
  };
  bool uf_on = true;
  float uf_beta = 2.0f;
  float uf_cap = 6.0f;
  int uf_minlen = 2;
  long long uf_now = 0;
  // 镜像读写锁：lua 侧同线程，但与 filter 共 DLL/模块时仍统一加锁（读侧
  // 每次 token 边一次，uncontended ~20ns）。
  mutable std::mutex uf_mu;
  std::unordered_map<std::string,
                     std::vector<std::pair<std::string, UserFreqRec>>>
      uf;

  static int char_len(const std::string &t) {
    int n = 0;
    for (unsigned char ch : t)
      if ((ch & 0xc0) != 0x80) n++;
    return n;
  }

  // 两级查询（与 llm_filter user_freq_eff 同口径）：精确 (词,码) 命中取
  // 该条目；miss 回退词级聚合 Σ 各码形（同词 entry 很少，直接遍历）。
  double uf_eff(const std::string &w, const std::string &code, int st,
                int en) const {
    if (!uf_on) return 0.0;
    std::lock_guard<std::mutex> lk(uf_mu);
    if (uf.empty()) return 0.0;
    auto it = uf.find(w);
    if (it == uf.end()) return 0.0;
    const int len = en - st;
    double agg = 0.0, exact = -1.0;
    for (const auto &ce : it->second) {
      const double eff =
          ce.second.dee *
          std::exp((double)(ce.second.tick - uf_now) / 400.0);
      agg += eff;
      if ((int)ce.first.size() == len &&
          code.compare((size_t)st, (size_t)len, ce.first) == 0)
        exact = eff;
    }
    return exact >= 0.0 ? exact : agg;
  }

  // token 边加项：β·log1p(eff)，单 token cap；只给 ≥uf_minlen 字的词。
  float uf_bonus(const std::string &w, const std::string &code, int st,
                 int en) const {
    if (!uf_on || char_len(w) < uf_minlen) return 0.0f;
    const double e = uf_eff(w, code, st, en);
    if (e <= 0.0) return 0.0f;
    double b = (double)uf_beta * std::log1p(e);
    if (b > (double)uf_cap) b = (double)uf_cap;
    return (float)b;
  }
  llama_context *ctx = nullptr;  // 外部共享 context（filter 持有，非本侧所有）
  std::mutex *ctx_mu = nullptr;  // 推理全局锁 = filter 的 g_mutex
  std::vector<int> free_seqs;
  std::vector<char> seq_inuse;
  int max_seq = 1;
  BeamCache cache;
  // 非规范形词形转换（2026-12-08，sentence_rewrites.tsv）：终态文本改写。
  // 装载时按模式字节长度降序排（「甚么」⊂「为甚么」须先试长模式）。
  std::vector<std::pair<std::string, std::string>> rewrites;

  llama_memory_t mem() { return llama_get_memory(ctx); }

  // 由 (tid, 音节序列[, 先验]) 条目重建 trie / syls / max_syl（Init 与
  // ApplyLex 共用；2026-12-04 词典读音表换表；2026-12-08 先验）。
  void BuildTrie(
      const std::vector<std::pair<int, std::vector<std::string>>> &entries,
      const std::vector<float> *priors = nullptr) {
    trie.clear();
    trie.push_back(TrieNode{});
    syls.clear();
    max_syl = 1;
    for (size_t ei = 0; ei < entries.size(); ei++) {
      const auto &ent = entries[ei];
      int node = 0;
      for (const auto &syl : ent.second) {
        syls.insert(syl);
        if ((int)syl.size() > max_syl) max_syl = (int)syl.size();
        auto it = trie[(size_t)node].child.find(syl);
        if (it != trie[(size_t)node].child.end()) {
          node = it->second;
        } else {
          int nxt = (int)trie.size();
          trie[(size_t)node].child.emplace(syl, nxt);
          trie.push_back(TrieNode{});
          node = nxt;
        }
      }
      trie[(size_t)node].tids.push_back((uint32_t)ent.first);
      trie[(size_t)node].priors.push_back(
          priors && ei < priors->size() ? (*priors)[ei] : 0.0f);
    }
  }

  // 输入切片按 algebra 拼写表展开为规范音节拼接串集合（DP）。调用方持
  // sup_mu（与 in_map 同锁）。无完整切分/非 algebra 表 → false。
  bool MapSlice(const std::string &slice,
                std::unordered_set<std::string> *out) const {
    out->clear();
    if (slice.empty() || in_map.empty() || max_in_syl <= 0) return false;
    const size_t n = slice.size();
    std::vector<std::unordered_set<std::string>> dp(n + 1);
    dp[0].insert(std::string());
    for (size_t i = 0; i < n; i++) {
      if (dp[i].empty()) continue;
      const int mx = (std::min)(max_in_syl, (int)(n - i));
      for (int L = 1; L <= mx; L++) {
        auto it = in_map.find(slice.substr(i, (size_t)L));
        if (it == in_map.end()) continue;
        for (const auto &kv : it->second) {
          for (const auto &pre : dp[i])
            dp[i + (size_t)L].insert(pre + kv.first);
        }
      }
    }
    *out = std::move(dp[n]);
    return !out->empty();
  }

  int AllocSeq() {
    int id;
    if (!free_seqs.empty()) {
      id = free_seqs.back();
      free_seqs.pop_back();
    } else {
      // 池耗尽防护（2026-12-04）：长码冷键单键可分配 >192 可用量（16×6+
      // 8×(n−6)，n≥22 即超）——旧实现无上界，id ≥ 256 直接触发 llama
      // seq_to_stream 断言崩溃（wx1000 逐键标定实测 chuagzaoch）。返回
      // -1，由调用方丢弃该假设（优雅降级）。
      if (max_seq >= kMaxSeqs_rt()) return -1;
      id = max_seq++;
      if ((int)seq_inuse.size() <= id) seq_inuse.resize(id + 1, 0);
    }
    seq_inuse[id] = 1;
    return id;
  }

  void ReleaseSeq(int id) {
    if (id <= kSeqBase || id >= (int)seq_inuse.size() || !seq_inuse[id]) return;
    seq_inuse[id] = 0;
    llama_memory_seq_rm(mem(), (llama_seq_id)id, -1, -1);
    free_seqs.push_back(id);
  }

  void ResetSeqAlloc() {
    // 单 context 分区安全（2026-12-04 Step A）：绝不清整池——CE 分区
    // [0..kSeqBase) 里 seq 0（ctx）的 KV 必须存活。只释放 beam 分区
    // [kSeqBase, max_seq)（含旧 prefix seq）。
    for (int id = kSeqBase; id < (int)seq_inuse.size(); id++)
      if (seq_inuse[id])
        llama_memory_seq_rm(mem(), (llama_seq_id)id, -1, -1);
    free_seqs.clear();
    seq_inuse.assign(kSeqBase + 1, 0);
    seq_inuse[kSeqBase] = 1;  // prefix seq 常驻
    max_seq = kSeqBase + 1;
  }

  // 缓存全量入边后，保留的 parent seq 会随码长累积（每位置 ≤ beam 个），
  // 长句（35+ 码）可超过 llama 的 LLAMA_MAX_SEQ=256 → seq_cp 断言崩溃
  // （2026-12-03 wiki 长句标定实锤）。这里按 **src 从新到旧** 保留，
  // 超出预算的旧父路径把 parent_seq 置 -1（下次重放时从 prefix+tseq 重
  // decode，正确但慢一点）；预算留 64 个给本键新分配的 seq。
  void PruneSeqs(std::vector<std::vector<std::pair<int, CacheHyp>>> &out,
                 const std::vector<std::pair<std::string, CacheState>> &states) {
    const size_t budget = (size_t)kMaxSeqs_rt() - 160;  // 留 160 给本键新分配
    std::unordered_set<int> keep;
    // 状态缓存里的 KV 必须保活（下一键直接复用，不再 decode）
    for (auto &st : states) {
      int s = st.second.seq;
      if (s > kSeqBase && s < max_seq) keep.insert(s);
    }
    struct Ref {
      int src;
      int dst;
      size_t idx;
      int seq;
    };
    std::vector<Ref> refs;
    for (size_t s = 0; s < out.size(); s++)
      for (size_t i = 0; i < out[s].size(); i++) {
        int q = out[s][i].second.parent_seq;
        if (q > kSeqBase && q < max_seq)
          refs.push_back({(int)s, out[s][i].first, i, q});
      }
    std::sort(refs.begin(), refs.end(), [](const Ref &a, const Ref &b) {
      if (a.src != b.src) return a.src > b.src;
      return a.dst > b.dst;
    });
    for (const auto &r : refs) {
      if (keep.count(r.seq)) continue;
      if (keep.size() >= budget) {
        out[(size_t)r.src][r.idx].second.parent_seq = -1;
        continue;
      }
      keep.insert(r.seq);
    }
    for (int id = kSeqBase + 1; id < max_seq; id++)
      if (!keep.count(id)) ReleaseSeq(id);
  }

  // 后台自动精算每位置后释放不再被引用的 seq（源码版 PruneBgSeqs 同构）。
  void PruneBgSeqs(std::vector<std::vector<Hyp>> &buckets) {
    std::unordered_set<int> keep;
    for (auto &st : cache.states)
      if (st.second.seq > kSeqBase) keep.insert(st.second.seq);
    for (auto &v : cache.out)
      for (auto &kv : v)
        if (kv.second.parent_seq > kSeqBase) keep.insert(kv.second.parent_seq);
    for (auto &v : buckets)
      for (auto &h : v)
        if (h.parent_seq > kSeqBase) keep.insert(h.parent_seq);
    for (int id = kSeqBase + 1; id < max_seq; id++)
      if (!keep.count(id)) ReleaseSeq(id);
  }

  // EnsureCtx 已随单 context 合并移除（2026-12-04 Step A）：ctx 由
  // Beam::Init 从 filter 接收，Run 直接检查 s.ctx。

  std::vector<uint32_t> Tokenize(const std::string &text) const {
    std::vector<std::string> ch;
    for (size_t i = 0; i < text.size();) {
      unsigned char c = (unsigned char)text[i];
      int n = 1;
      if ((c & 0xE0) == 0xC0) n = 2;
      else if ((c & 0xF0) == 0xE0) n = 3;
      else if ((c & 0xF8) == 0xF0) n = 4;
      if (i + (size_t)n > text.size()) n = 1;
      ch.push_back(text.substr(i, (size_t)n));
      i += (size_t)n;
    }
    std::vector<uint32_t> ids;
    size_t i = 0;
    while (i < ch.size()) {
      if (ch[i].size() == 1 && is_space(ch[i][0])) {
        i++;
        continue;
      }
      size_t max_span = (std::min)((size_t)kMaxSurfSpan, ch.size() - i);
      bool hit = false;
      for (size_t span = max_span; span >= 1; span--) {
        std::string piece;
        for (size_t k = 0; k < span; k++) piece += ch[i + k];
        auto it = tok_id.find(piece);
        if (it != tok_id.end()) {
          ids.push_back(it->second);
          i += span;
          hit = true;
          break;
        }
      }
      if (!hit) {
        ids.push_back(1);  // Chime unk
        i++;
      }
    }
    return ids;
  }

  std::vector<uint32_t> BuildPrefixIds(const std::string &left_ctx) const {
    std::string pfx;
    if (left_ctx.empty()) {
      pfx = "。，";
    } else {
      std::vector<std::string> chars;
      for (size_t i = 0; i < left_ctx.size();) {
        unsigned char c = (unsigned char)left_ctx[i];
        int len = 1;
        if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        if (i + (size_t)len > left_ctx.size()) len = 1;
        chars.push_back(left_ctx.substr(i, (size_t)len));
        i += (size_t)len;
      }
      size_t start = chars.size() > 96 ? chars.size() - 96 : 0;
      std::string tail;
      for (size_t i = start; i < chars.size(); i++) tail += chars[i];
      if (!tail.empty() && tail.compare(0, 3, "。") == 0)
        pfx = tail;
      else
        pfx = "。" + tail;
    }
    std::vector<uint32_t> ids = Tokenize(pfx);
    if (ids.empty()) ids.push_back(0);
    return ids;
  }
};

Beam &Beam::Instance() {
  static Beam inst;
  return inst;
}

bool Beam::Init(llama_model *model, const llama_vocab *vocab, int n_threads,
                llama_context *ext_ctx, std::mutex *ctx_mu) {
  if (!model || !vocab || !ext_ctx || !ctx_mu) return false;
  const int nv = llama_vocab_n_tokens(vocab);
  if (nv != 36864) {
    beam_log("beam: vocab %d != 36864, disabled", nv);
    ready_ = false;
    return false;
  }
  if (!impl_) impl_ = new Impl();
  Impl &s = *impl_;
  std::lock_guard<std::mutex> lk(*ctx_mu);
  // 单 context（2026-12-04 Step A）：不再自建 context，接收 filter 的
  // 共享 ctx 与全局锁；ctx 的释放归 filter（llama_free(g_ctx)）。
  s.ctx = ext_ctx;
  s.ctx_mu = ctx_mu;
  s.cache = BeamCache{};
  s.model = model;
  s.vocab = vocab;
  s.n_vocab = nv;
  s.n_threads = n_threads > 0 ? n_threads : 4;
  // 兜底默认 4（2026-12-13 用户令，源码 12.13-7 同构；lua 每次显式传
  // cfg.sent_beam，此处只在缺省/未传参时生效）
  s.beam = env_int("RIME_LLM_SENT_BEAM", 4, 1, 32);
  s.sent_words = env_int("RIME_LLM_SENT_WORDS", 16, 0, 64);
  // 用户词频进 beam（2026-12-09 用户令）：默认开；β/cap/minlen 可调，
  // 空账本零扰动。
  s.uf_on = env_int("RIME_LLM_BEAM_USERFREQ", 1, 0, 1) != 0;
  s.uf_beta = env_float("RIME_LLM_BEAM_FREQ_BETA", 2.0f, 0.0f, 100.0f);
  s.uf_cap = env_float("RIME_LLM_BEAM_FREQ_CAP", 6.0f, 0.0f, 100.0f);
  s.uf_minlen = env_int("RIME_LLM_BEAM_FREQ_MINLEN", 2, 1, 8);
  // 多 piece 词（2026-12-04 晚，用户定案：2-piece 为主，3/4 实测定）：
  // 扩展循环沿假设回看拼词的最大 piece 数（1 = 仅单 piece，旧行为）。
  s.oov_pieces = env_int("RIME_LLM_OOV_PIECES", 2, 1, 4);
  // seq 分区分配器：beam 分区 [kSeqBase..255]，prefix seq = kSeqBase 常驻。
  s.free_seqs.clear();
  s.seq_inuse.assign(kSeqBase + 1, 0);
  s.seq_inuse[kSeqBase] = 1;
  s.max_seq = kSeqBase + 1;
  {
    // 自信阈值 = 前缀在 beam 活性假设中的概率质量占比（0..1）。
    // 2026-12-03 标定（wiki176，空上文）：τ=0.8 → 覆盖 135、精度 98.52%
    // （现役前缀门 98.5% 口径）；τ=0.5 精度仅 95.71%。默认 0.8。
    const char *e = getenv("RIME_LLM_SENT_CONF_TAU");
    double v = e && *e ? atof(e) : 0.99;  // wiki176 模拟打字：τ=0.99 时
    // 整句 81/82=98.78%、连续自信前缀 31/31=100%（见 memory §13）
    s.conf_tau = (float)(v > 0.0 && v <= 1.0 ? v : 0.99);
    // 兼容旧名 RIME_LLM_SENT_CONF_DELTA：仍覆盖为 nats 边距（仅调试）
    const char *e2 = getenv("RIME_LLM_SENT_CONF_DELTA");
    if (e2 && *e2) {
      double d = atof(e2);
      if (d > 0.0 && d <= 30.0) s.conf_tau = -1.0f;  // 负值 = 用边距规则
      s.conf_delta = (float)(d > 0.0 && d <= 30.0 ? d : 3.0);
    }
  }

  s.tok_text.assign((size_t)nv, std::string());
  s.tok_id.clear();
  s.tok_id.reserve((size_t)nv);
  for (int i = 0; i < nv; i++) {
    const char *t = llama_vocab_get_text(vocab, i);
    if (!t) continue;
    s.tok_text[(size_t)i] = t;
    if (*t) s.tok_id.emplace(s.tok_text[(size_t)i], (uint32_t)i);
  }
  s.trad.assign((size_t)nv, 0);
  for (int i = 0; i < kRimeBeamTradCount; i++) {
    int id = kRimeBeamTradIds[i];
    if (id >= 0 && id < nv) s.trad[(size_t)id] = 1;
  }

  // 编译期读音表解析（2026-12-04 重构）：先收 (tid, 音节序列) 条目，
  // 再统一建 trie——Init 与 ApplyLex（词典推导读音表换表）共用同一
  // BuildTrie；基准读音留存 base_readings 供词典推导投影过滤。
  std::vector<std::pair<int, std::vector<std::string>>> base_entries;
  s.base_readings.assign((size_t)nv, {});
  auto add_line = [&](const char *line, size_t len) {
    // tid \t reading_index \t syl1 syl2 ...
    size_t p1 = 0;
    while (p1 < len && line[p1] != '\t') p1++;
    if (p1 >= len) return;
    size_t p2 = p1 + 1;
    while (p2 < len && line[p2] != '\t') p2++;
    if (p2 >= len) return;
    long tid = strtol(std::string(line, p1).c_str(), nullptr, 10);
    if (tid < 0 || tid >= (long)s.n_vocab) return;
    std::vector<std::string> seq;
    size_t i = p2 + 1;
    while (i < len) {
      size_t j = i;
      while (j < len && line[j] != ' ') j++;
      if (j > i) seq.emplace_back(line + i, j - i);
      i = j + 1;
    }
    if (seq.empty()) return;
    s.base_readings[(size_t)tid].push_back(seq);
    base_entries.emplace_back((int)tid, std::move(seq));
  };
  for (int ci = 0; ci < kRimeBeamPinyinChunkCount; ci++) {
    const char *p = kRimeBeamPinyinChunks[ci];
    while (*p) {
      const char *nl = strchr(p, '\n');
      size_t len = nl ? (size_t)(nl - p) : strlen(p);
      if (len) add_line(p, len);
      if (!nl) break;
      p = nl + 1;
    }
  }
  s.BuildTrie(base_entries);
  {
    // 读音支持表（2026-12-14）：与 trie 同源；ApplyLex 换表时整体重建。
    // 2026-12-19 algebra 投影表同批清空（Init 重建编译期表 = 非投影态）。
    std::lock_guard<std::mutex> lk(s.sup_mu);
    s.sup.clear();
    s.in_map.clear();
    s.max_in_syl = 0;
    s.algebra_lex = false;
    s.sup.reserve(base_entries.size());
    for (const auto &e : base_entries) {
      if (e.first < 0 || e.first >= nv || e.second.empty()) continue;
      s.sup[s.tok_text[(size_t)e.first]].push_back(e.second);
    }
  }
  base_entries.clear();
  base_entries.shrink_to_fit();

  ready_ = !s.trie.empty() && s.trie[0].child.size() > 0;
  beam_log("beam: init ok vocab=%d trie_nodes=%d syls=%d trad=%d beam=%d",
           nv, (int)s.trie.size(), (int)s.syls.size(), kRimeBeamTradCount,
           s.beam);
  return ready_;
}

void Beam::Shutdown() {
  if (!impl_) return;
  Impl &s = *impl_;
  // 单 context（Step A）：调用方（unload_model）已持 g_mutex，本函数
  // **不再加锁**、也不再 llama_free——ctx 由 filter 释放，这里只解除引用。
  s.ctx = nullptr;
  s.ctx_mu = nullptr;
  s.cache = BeamCache{};
  s.model = nullptr;
  s.vocab = nullptr;
  s.tok_text.clear();
  s.tok_id.clear();
  s.trad.clear();
  s.base_readings.clear();
  {
    std::lock_guard<std::mutex> lk(s.sup_mu);
    s.sup.clear();
  }
  s.trie.clear();
  s.syls.clear();
  s.algebra_lex = false;
  {
    std::lock_guard<std::mutex> lk(s.sup_mu);
    s.in_map.clear();
    s.max_in_syl = 0;
  }
  ready_ = false;
}

void Beam::ResetCache() {
  if (!impl_) return;
  Impl &s = *impl_;
  if (!s.ctx_mu) return;
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  if (s.ctx) s.ResetSeqAlloc();
  s.cache = BeamCache{};
}

// 束宽配置（2026-12-07 sent_beam 配置项）：调用方在 ensure-Init 之后调用。
// 增量缓存键 cache.beam（:857/…:1557）使变宽自动冷跑，无需额外失效。
void Beam::SetBeam(int beam) {
  if (!impl_) return;   // Init 前无意义（bridge 在 ensure-Init 之后调用）
  Impl &s = *impl_;
  if (beam < 1) beam = 1;
  if (beam > 32) beam = 32;
  if (!s.ctx_mu) return;
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  s.beam = beam;
}

// 纠错编辑边开关（2026-12-14 插件同步，源码 12-09 通道）：一次性全量重算
// （`` ` ``）时置位、Run 后恢复；按键路径恒 false。形码由调用方判定不启用。
void Beam::SetCorrection(bool on) {
  if (!impl_) return;
  Impl &s = *impl_;
  if (!s.ctx_mu) return;
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  s.corr = on;
}

// 用户词频 token 先验（2026-12-09 用户令）：增量账本镜像。
// 调用方与 beam Run 同一会话线程（lua processor/filter；源码 OnCommit/
// filter），与既有层1 账本读取的单线程假设一致；不持 ctx 锁（Run 会长时间
// 持锁，put 在 commit 后/载入时发生，锁会互等）。
void Beam::UserFreqClear() {
  if (!impl_) return;
  std::lock_guard<std::mutex> lk(impl_->uf_mu);
  impl_->uf.clear();
}

void Beam::UserFreqPut(const std::string &word, const std::string &code,
                       double dee, long long tick) {
  if (!impl_ || word.empty() || dee <= 0.0) return;
  std::lock_guard<std::mutex> lk(impl_->uf_mu);
  auto &v = impl_->uf[word];
  for (auto &e : v) {
    if (e.first == code) {
      e.second = Impl::UserFreqRec{dee, tick};
      return;
    }
  }
  v.emplace_back(code, Impl::UserFreqRec{dee, tick});
}

void Beam::UserFreqErase(const std::string &word, const std::string &code) {
  if (!impl_) return;
  std::lock_guard<std::mutex> lk(impl_->uf_mu);
  auto it = impl_->uf.find(word);
  if (it == impl_->uf.end()) return;
  auto &v = it->second;
  for (auto e = v.begin(); e != v.end(); ++e) {
    if (e->first == code) {
      v.erase(e);
      break;
    }
  }
  if (v.empty()) impl_->uf.erase(it);
}

void Beam::UserFreqSetNow(long long tick) {
  if (!impl_) return;
  std::lock_guard<std::mutex> lk(impl_->uf_mu);
  impl_->uf_now = tick;
}

void Beam::SnapshotForLex(
    std::vector<std::string> *texts,
    std::vector<std::vector<std::vector<std::string>>> *base) {
  if (!impl_ || !texts || !base) return;
  Impl &s = *impl_;
  if (!s.ctx_mu) {  // 未接线（未 Init）：尽力拷贝，不持锁
    *texts = s.tok_text;
    *base = s.base_readings;
    return;
  }
  // 短持 ctx 锁拷贝（词表面 ~2MB + 基准读音 ~3MB，一次性）。
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  *texts = s.tok_text;
  *base = s.base_readings;
}

bool Beam::ApplyLex(const std::vector<LexEntry> &entries, bool algebra_lex,
                    const std::vector<ProjEdge> *proj) {
  if (!impl_ || !ready_.load() || entries.empty()) return false;
  Impl &s = *impl_;
  if (!s.ctx || !s.ctx_mu) return false;
  // ① 锁外重建 trie（纯 CPU；推导表几万~几十万条，几十 ms）。临时
  // Impl 只为复用 BuildTrie，llama 指针全空不触碰。
  std::vector<std::pair<int, std::vector<std::string>>> flat;
  std::vector<float> priors;
  flat.reserve(entries.size());
  priors.reserve(entries.size());
  for (const auto &e : entries) {
    if (e.tid < 0 || e.tid >= s.n_vocab || e.syls.empty()) continue;
    flat.emplace_back(e.tid, e.syls);
    priors.push_back(e.prior);
  }
  if (flat.empty()) return false;
  Impl tmp;
  tmp.BuildTrie(flat, &priors);
  if (tmp.trie.empty() || tmp.trie[0].child.empty()) return false;
  // 输入拼写 → 规范音节边表（algebra 投影方案）：只保留 trie 里存在的规范
  // 音节（词表未覆盖的音节永不成为路径）。逐拼写去重（同拼写同音节取小 type）。
  std::unordered_map<std::string,
                     std::vector<std::pair<std::string, uint8_t>>>
      imap;
  int max_in = 0;
  if (algebra_lex && proj && !proj->empty()) {
    imap.reserve(proj->size() * 2);
    for (const auto &pe : *proj) {
      if (pe.spelling.empty() || pe.canonical.empty()) continue;
      if (!tmp.syls.count(pe.canonical)) continue;
      imap[pe.spelling].emplace_back(pe.canonical, pe.type);
      if ((int)pe.spelling.size() > max_in)
        max_in = (int)pe.spelling.size();
    }
    for (auto &kv : imap) {
      auto &v = kv.second;
      std::sort(v.begin(), v.end(),
                [](const std::pair<std::string, uint8_t> &a,
                   const std::pair<std::string, uint8_t> &b) {
                  if (a.first != b.first) return a.first < b.first;
                  return a.second < b.second;
                });
      v.erase(std::unique(v.begin(), v.end()), v.end());
      // 同一规范音节同拼写多类型取最优（小）
      size_t w = 0;
      for (size_t k = 0; k < v.size(); k++) {
        if (w && v[k].first == v[w - 1].first) {
          if (v[k].second < v[w - 1].second) v[w - 1].second = v[k].second;
          continue;
        }
        v[w++] = v[k];
      }
      v.resize(w);
    }
    if (imap.empty()) {
      algebra_lex = false;
      max_in = 0;
    }
  }
  // ② 锁内换表 + 重置增量状态缓存（KV seq 复用 / pos_hyps 快照跨读音
  // 表不可信；prefix seq 在 beam 分区，ResetSeqAlloc 连它一起清）。
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  s.trie = std::move(tmp.trie);
  s.syls = std::move(tmp.syls);
  s.algebra_lex = algebra_lex;
  s.max_syl = tmp.max_syl;
  s.cache = BeamCache{};
  s.ResetSeqAlloc();
  {
    // 读音支持表同步重建（2026-12-14）：换表后「读得出什么音」以新表为准。
    std::lock_guard<std::mutex> slk(s.sup_mu);
    s.in_map = std::move(imap);
    s.max_in_syl = max_in;
    s.sup.clear();
    s.sup.reserve(flat.size());
    for (const auto &f : flat)
      s.sup[s.tok_text[(size_t)f.first]].push_back(f.second);
  }
  beam_log("lex: applied entries=%d trie_nodes=%d syls=%d max_syl=%d alg=%d "
           "in_map=%zu max_in_syl=%d",
           (int)flat.size(), (int)s.trie.size(), (int)s.syls.size(), s.max_syl,
           (int)algebra_lex, s.in_map.size(), s.max_in_syl);
  return true;
}

// 2026-12-14 同步源码版：读音支持查询（lua 层内 CE 证据门）。三档宽松匹配
// ——全拼相等 / 音节拼接前缀 / 首字母缩写。表里没有该文本 → true（不拦：
// 引擎独有的词保持旧行为；表里有却读不出这个音才是要拦的情形）。
bool Beam::SupportsReading(const std::string &text,
                           const std::string &slice) const {
  if (!impl_ || !ready_.load()) return true;
  Impl &s = *impl_;
  if (text.empty() || slice.empty()) return true;
  std::string cat, ini;
  std::lock_guard<std::mutex> lk(s.sup_mu);
  auto it = s.sup.find(text);
  if (it == s.sup.end()) return true;
  // algebra 投影方案：切片按拼写表展开成规范音节拼接串集合（无映射 =
  // 切片不可完整切分/非整拼，保守放行，与「表里无该文本」同口径）。
  std::unordered_set<std::string> canon;
  bool mapped = false;
  if (s.algebra_lex) {
    if (!s.MapSlice(slice, &canon) || canon.empty()) return true;
    mapped = true;
  }
  for (const auto &rd : it->second) {
    cat.clear();
    ini.clear();
    for (const auto &sy : rd) {
      cat += sy;
      if (!sy.empty()) ini.push_back(sy[0]);
    }
    if (!mapped) {
      if (cat == slice) return true;
      if (cat.size() > slice.size() &&
          cat.compare(0, slice.size(), slice) == 0)
        return true;
      if (ini == slice) return true;
    } else {
      for (const auto &c : canon) {
        if (cat == c) return true;
        if (cat.size() > c.size() && cat.compare(0, c.size(), c) == 0)
          return true;
      }
      if (ini == slice) return true;
    }
  }
  return false;
}

int Beam::SingleCharExactReading(const std::string &text,
                                 const std::string &slice) const {
  if (!impl_ || !ready_.load()) return -1;
  Impl &s = *impl_;
  if (text.empty() || slice.empty()) return -1;
  std::lock_guard<std::mutex> lk(s.sup_mu);
  auto it = s.sup.find(text);
  if (it == s.sup.end()) return -1;
  std::unordered_set<std::string> canon;
  bool mapped = false;
  if (s.algebra_lex) {
    if (!s.MapSlice(slice, &canon) || canon.empty()) return -1;
    mapped = true;
  }
  bool prefix = false;
  for (const auto &rd : it->second) {
    std::string cat;
    for (const auto &sy : rd) cat += sy;
    if (!mapped) {
      if (cat == slice) return 1;
      if (cat.size() > slice.size() &&
          cat.compare(0, slice.size(), slice) == 0)
        prefix = true;
      if (slice.size() > cat.size() &&
          slice.compare(0, cat.size(), cat) == 0)
        prefix = true;
    } else {
      for (const auto &c : canon) {
        if (cat == c) return 1;
        if (cat.size() > c.size() && cat.compare(0, c.size(), c) == 0)
          prefix = true;
        if (c.size() > cat.size() && c.compare(0, cat.size(), cat) == 0)
          prefix = true;
      }
    }
  }
  return prefix ? 0 : -1;
}

// 2026-12-08 只改先验、不换表（全拼类方案）：walk 现有 trie，按 (音节路径,
// tid) 覆盖 priors。trie 结构与 syls 不动、缓存不动——行为变化只来自路径分。
bool Beam::ApplyPriors(const std::vector<LexEntry> &entries) {
  if (!impl_ || !ready_.load() || entries.empty()) return false;
  Impl &s = *impl_;
  if (!s.ctx_mu) return false;
  std::unordered_map<std::string, float> tab;
  tab.reserve(entries.size() * 2);
  for (const auto &e : entries) {
    if (e.tid < 0 || e.syls.empty() || e.prior == 0.0f) continue;
    std::string k;
    for (const auto &sy : e.syls) {
      k += sy;
      k.push_back('/');
    }
    k.push_back('\x1f');
    k += std::to_string(e.tid);
    tab.emplace(std::move(k), e.prior);
  }
  if (tab.empty()) return false;
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  struct W {
    int node;
    std::string path;
  };
  std::vector<W> stack;
  stack.push_back({0, std::string()});
  int hits = 0;
  while (!stack.empty()) {
    W w = std::move(stack.back());
    stack.pop_back();
    TrieNode &tn = s.trie[(size_t)w.node];
    if (!tn.tids.empty()) {
      if (tn.priors.size() < tn.tids.size())
        tn.priors.resize(tn.tids.size(), 0.0f);
      for (size_t ti = 0; ti < tn.tids.size(); ti++) {
        std::string k = w.path;
        k.push_back('\x1f');
        k += std::to_string(tn.tids[ti]);
        auto it = tab.find(k);
        if (it != tab.end()) {
          tn.priors[ti] = it->second;
          hits++;
        }
      }
    }
    for (const auto &kv : tn.child) {
      std::string p = w.path;
      p += kv.first;
      p.push_back('/');
      stack.push_back({kv.second, std::move(p)});
    }
  }
  beam_log("lex: priors overlaid hits=%d entries=%d (trie kept)", hits,
           (int)entries.size());
  return hits > 0;
}

void Beam::SetRewrites(
    const std::vector<std::pair<std::string, std::string>> &rewrites) {
  if (!impl_) return;
  Impl &s = *impl_;
  if (!s.ctx_mu) return;
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  s.rewrites = rewrites;
  // 最长模式优先（前缀包含关系：为甚么 ⊃ 甚么）。
  std::stable_sort(s.rewrites.begin(), s.rewrites.end(),
                   [](const auto &a, const auto &b) {
                     return a.first.size() > b.first.size();
                   });
  beam_log("bias: rewrites=%d", (int)s.rewrites.size());
}

bool Beam::Run(const std::string &code, const std::string &ctx,
               const std::vector<LatEdge> *lattice, Result *out) {
  if (!ready_ || !impl_ || !out) return false;
  Impl &s = *impl_;
  if (!s.ctx || !s.ctx_mu) return false;
  // 全局推理锁 = filter 的 g_mutex（单 context 串行纪律）。调用方
  // （filter sentence-mode 路径）此刻不得持锁。
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  auto pfx = s.BuildPrefixIds(ctx);
  return RunLocked(code, pfx, {}, false, lattice, out);
}

bool Beam::Run(const std::string &code, const std::vector<uint32_t> &ctx_ids,
               const std::vector<float> &root_logits,
               const std::vector<LatEdge> *lattice, Result *out) {
  if (!ready_ || !impl_ || !out) return false;
  Impl &s = *impl_;
  if (!s.ctx || !s.ctx_mu) return false;
  // 前缀交接（Step B）：ctx_ids 必须与根 logits 同源（filter 的
  // ensure_ctx_kv 已把 KV 落在共享池 seq 0 上）。
  if (ctx_ids.empty() || (int)root_logits.size() != s.n_vocab) return false;
  std::lock_guard<std::mutex> lk(*s.ctx_mu);
  return RunLocked(code, ctx_ids, root_logits, true, lattice, out);
}

bool Beam::Run(const std::string &code, const std::vector<uint32_t> &ctx_ids,
               const std::vector<float> &root_logits,
               const std::vector<LatEdge> *lattice, Result *out,
               const std::vector<ExtraRow> *extra, ExtraOut *extra_out) {
  if (!ready_ || !impl_ || !out) return false;
  Impl &s = *impl_;
  if (!s.ctx || !s.ctx_mu) return false;
  if (ctx_ids.empty() || (int)root_logits.size() != s.n_vocab) return false;
  if (extra && (!extra_out || extra->empty())) {
    extra = nullptr;
    extra_out = nullptr;
  }
  // 合批版不加锁：调用方（rime_llm.cpp 预计划块）已在 g_mutex 内（seq_cp
  // 与本 decode 必须同一锁串行）。
  return RunLocked(code, ctx_ids, root_logits, true, lattice, out, extra,
                   extra_out);
}

bool Beam::RunFull(const std::string &code,
                   const std::vector<uint32_t> &ctx_ids,
                   const std::vector<float> &root_logits,
                   const std::vector<LatEdge> *lattice,
                   const std::atomic<bool> *cancel, double deadline_ms,
                   int beam, bool corr, Result *out) {
  if (!ready_ || !impl_ || !out) return false;
  Impl &s = *impl_;
  if (!s.ctx || !s.ctx_mu) return false;
  if (ctx_ids.empty() || (int)root_logits.size() != s.n_vocab) return false;
  const int beam_save = s.beam;
  const bool corr_save = s.corr;
  const bool bg_save = s.bg;
  const int bg_max_save = s.bg_max_edits;
  const bool has_dl_save = s.has_deadline;
  const auto dl_save = s.deadline;
  const std::atomic<bool> *cancel_save = s.cancel;
  s.beam = beam < 1 ? 1 : (beam > 32 ? 32 : beam);
  s.corr = corr;
  s.bg = true;
  s.bg_max_edits = -1;
  s.cancel = cancel;
  s.has_deadline = deadline_ms > 0.0;
  if (s.has_deadline)
    s.deadline = std::chrono::steady_clock::now() +
                 std::chrono::milliseconds((long long)deadline_ms);
  s.cache = BeamCache{};
  s.ResetSeqAlloc();
  const bool ok = RunLocked(code, ctx_ids, root_logits, true, lattice, out);
  s.beam = beam_save;
  s.corr = corr_save;
  s.bg = bg_save;
  s.bg_max_edits = bg_max_save;
  s.has_deadline = has_dl_save;
  s.deadline = dl_save;
  s.cancel = cancel_save;
  s.ResetSeqAlloc();
  return ok;
}

bool Beam::RunLocked(const std::string &code,
                     const std::vector<uint32_t> &prefix_ids,
                     const std::vector<float> &root_logits_in,
                     bool ext_prefix, const std::vector<LatEdge> *lattice,
                     Result *out, const std::vector<ExtraRow> *extra,
                     ExtraOut *extra_out) {
  Impl &s = *impl_;
  const int n = (int)code.size();
  if (n == 0) return false;
  if (s.cancel && s.cancel->load()) return false;
  if (s.has_deadline && std::chrono::steady_clock::now() > s.deadline)
    return false;
  beam_log("beam: enter code='%s' n=%d lat=%d ext=%d", code.c_str(), n,
           lattice ? (int)lattice->size() : -1, ext_prefix ? 1 : 0);
  const auto t_start = std::chrono::steady_clock::now();

  llama_memory_t mem = s.mem();

  const int prefix_len = (int)prefix_ids.size();

  // CE step1 合批状态（跨位置：只附首个 decode 一次）
  bool extra_attached = false;

  // ── 音节格（外部 RimeLattice 优先，缺失回退全拼音节集）──
  struct SylEdge {
    int end;
    std::string syl;
    int type;
    float cost;   // 通道代价（log 概率；普通边 = edge_penalty(type)，编辑边 = log P）
    bool typo;    // 是否纠错编辑边
  };
  std::vector<std::vector<SylEdge>> syl((size_t)n);
  // 跨音节换位边（2026-12-14 同步源码版）：相邻两键打反**不分音节内外**——
  // 跨边界时两个音节的 typed 区间互相交错（意图 tian|qi 打成 tiaqni：tian
  // 取 t,i,a + n@4，qi 取 q@3 + i），单音节连续区间表达不了 → 「音节对边」
  // 一次吃掉两个音节（代价 = 一次换位）。
  struct PairEdge {
    int end;
    std::string a, b;
    float cost;
  };
  std::vector<std::vector<PairEdge>> pair_edges((size_t)n);
  std::vector<std::vector<SylEdge>> syl_ext((size_t)n);
  std::vector<std::vector<SylEdge>> syl_own((size_t)n);
  bool have_ext = false;
  if (lattice && !lattice->empty()) {
    for (const auto &le : *lattice) {
      if (le.start < 0 || le.start >= n || le.end <= le.start || le.end > n)
        continue;
      syl_ext[(size_t)le.start].push_back(
          {le.end, le.syllable, le.type, edge_penalty(le.type), false});
      have_ext = true;
    }
  }
  const int max_lat_syl = s.algebra_lex ? s.max_in_syl : s.max_syl;
  {
    std::lock_guard<std::mutex> slk(s.sup_mu);
    for (int st = 0; st < n; st++) {
      auto &own = syl_own[(size_t)st];
      if (s.algebra_lex) {
        // algebra 投影方案（2026-12-19）：输入码子串 → 规范音节边，与
        // librime prism 的 spelling→syllable 映射同源。边类型来自方案
        // algebra（xform/derive=正常、abbrev=简拼、fuzz=模糊）；拼写表
        // 已含方案声明的简拼/派生，不再合成首字母简拼边。
        for (int L = 1; L <= max_lat_syl && st + L <= n; L++) {
          std::string sub = code.substr((size_t)st, (size_t)L);
          auto it = s.in_map.find(sub);
          if (it == s.in_map.end()) continue;
          for (const auto &ce : it->second) {
            int ty = (int)ce.second;
            own.push_back(
                {st + L, ce.first, ty, edge_penalty(ty), false});
          }
        }
        continue;
      }
      for (int L = 1; L <= s.max_syl && st + L <= n; L++) {
        std::string sub = code.substr((size_t)st, (size_t)L);
        if (s.syls.count(sub))
          own.push_back({st + L, sub, 0, 0.0f, false});
      }
      // 简拼边（插件版自建格；源码版这层由 RimeLattice 提供）：首字母消费
      // 1 码、zh/ch/sh 两字母消费 2 码，边类型 1（罚 log 0.1）。同一音节可能
      // 同时出 1 码与 2 码边（zh 族），由后面的 (tid,end) 去重取最大 chan。
      for (const auto &syl : s.syls) {
        if (syl.empty() || syl[0] != code[(size_t)st]) continue;
        own.push_back({st + 1, syl, 1, edge_penalty(1), false});
        const bool zcs = (syl[0] == 'z' || syl[0] == 'c' || syl[0] == 's');
        if (zcs && syl.size() >= 3 && syl[1] == 'h' && st + 2 <= n &&
            code[(size_t)st + 1] == 'h')
          own.push_back({st + 2, syl, 1, edge_penalty(1), false});
      }
    }
  }
  auto covers = [n](const std::vector<std::vector<SylEdge>> &g) {
    std::vector<char> c((size_t)n + 1, 0);
    c[(size_t)n] = 1;
    for (int i = n - 1; i >= 0; i--)
      for (const auto &e : g[(size_t)i])
        if (c[(size_t)e.end]) {
          c[(size_t)i] = 1;
          break;
        }
    return c[0] != 0;
  };
  // 全拼音节集可完整覆盖 → 用自建格（与 Route A 原型同源；Rime 的
  // SyllableGraph 在个别音节拼写/缩写边上与 Chime 读音表不一致，实测
  // wiki176 strict 87.5% vs 原型 92.6%）。插件版自建格含简拼边，
  // 简拼/混合输入也走自建（模糊/双拼仍需外部格，插件版不提供）。
  bool used_external = false;
  if (covers(syl_own)) {
    syl.swap(syl_own);
  } else if (have_ext) {
    syl.swap(syl_ext);
    used_external = true;
  } else {
    syl.swap(syl_own);
  }

  // 全拼优先剪枝（与 Route A 原型同口径）：整码存在「全正常边」路径时，
  // 丢弃简拼/补全/模糊边——它们会稀释 beam（实测 wiki176 strict 87.5% vs
  // 原型 92.6%）。纯简拼/模糊输入没有全正常路径，缩写边走保留。插件版
  // 自建格含简拼边，剪枝无条件执行（canon[0] 为假时块内自然不剪）。
  {
    std::vector<char> canon((size_t)n + 1, 0);
    canon[(size_t)n] = 1;
    for (int i = n - 1; i >= 0; i--)
      for (const auto &e : syl[(size_t)i])
        if (e.type == 0 && canon[(size_t)e.end]) {
          canon[(size_t)i] = 1;
          break;
        }
    if (canon[0]) {
      for (auto &v : syl) {
        size_t w = 0;
        for (size_t k = 0; k < v.size(); k++)
          // 2026-12-14 纠错：编辑边 type 0（cost 为 log P），经全拼剪枝保留
          if (v[k].type == 0) v[w++] = v[k];
        v.resize(w);
      }
    }
  }

  // ── 纠错编辑边（2026-12-14 插件同步，源码 12-09 通道）──
  // 在选定的音节格上追加「打错一个字母」的边：邻键替换 / 相邻换位，
  // 代价 = −log P(typed|intended)（与 typo_model.py 同模型）。默认合法窗口
  // 也造边（RIME_LLM_CORR_VALIDWIN=0，合法窗加 RIME_LLM_CORR_VALID_PEN=1
  // nat 先验惩罚；=1 退回只非法窗口）；每位置 cap。
  // s.corr 由 bridge 在一次性重算时设置；code 必须纯字母。
  // 2026-12-19 algebra 投影方案不启用编辑边：纠错模型/窗口按全拼字母
  // 音节长度设计，投影拼写表（2 码/双拼等）无对应关系（保持关闭）。
  if (s.corr && is_letters_code(code) && !s.algebra_lex) {
    const TypoTable &T = typo_table();
    const int maxe = env_int("RIME_LLM_CORR_MAXE", 6, 1, 32);
    const bool skip_valid = env_int("RIME_LLM_CORR_VALIDWIN", 0, 0, 1) != 0;
    // 合法窗口放开（2026-12-16）：VALIDWIN=0 时合法窗口也造边；这类窗口存在
    // 「没打错」的解释（成本 0），纠错路径必须额外付 VALID_PEN nats 才允许
    // 压过无错路径（越界/正确路径优先）。
    const float valid_pen =
        env_float("RIME_LLM_CORR_VALID_PEN", 1.0f, 0.0f, 20.0f);
    // 换位只发生在**异手**相邻键（同手两键连续按下不会反序——Grudin 1983 /
    // 搜狗 P11-2085 结论二；2026-12-14 用户令）。0 = 恢复同手换位。
    const bool trans_hand = env_int("RIME_LLM_CORR_TRANS_HAND", 1, 0, 1) != 0;
    size_t extra_edges = 0;
    size_t pair_n = 0;
    for (int st = 0; st < n; st++) {
      struct Cand {
        float cost;
        std::string syl;
      };
      std::vector<Cand> cands;
      const int maxL = std::min(s.max_syl, n - st);
      for (int L = 2; L <= maxL; L++) {
        std::string sub = code.substr((size_t)st, (size_t)L);
        const bool win_valid = s.syls.count(sub) != 0;
        if (skip_valid && win_valid) continue;
        const float adj = win_valid ? valid_pen : 0.0f;
        // 邻键替换（窗口内单字母）
        for (int k = 0; k < L; k++) {
          const char orig = sub[(size_t)k];
          const int ti = typo_key_idx(orig);
          if (ti < 0) continue;
          for (int yi = 0; yi < 26; yi++) {
            if (yi == ti) continue;
            const float c = T.sub[ti][yi];
            if (c <= -1e29f) continue;   // 该档权重 0（如 H2 的垂直/对角）
            sub[(size_t)k] = (char)('a' + yi);
            if (s.syls.count(sub)) cands.push_back({c - adj, sub});
            sub[(size_t)k] = orig;
          }
        }
        // 相邻换位（窗口内）
        for (int k = 0; k + 1 < L; k++) {
          const char a = sub[(size_t)k], b = sub[(size_t)k + 1];
          if (a == b) continue;
          const int ai = typo_key_idx(a), bi = typo_key_idx(b);
          if (ai < 0 || bi < 0) continue;
          const bool cross = typo_left_hand(ai) != typo_left_hand(bi);
          if (!cross && trans_hand) continue;
          std::swap(sub[(size_t)k], sub[(size_t)k + 1]);
          if (s.syls.count(sub)) {
            const float tc = T.trans[cross ? 1 : 0];
            if (tc > -1e29f) cands.push_back({tc - adj, sub});
          }
          std::swap(sub[(size_t)k], sub[(size_t)k + 1]);
        }
      }
      if (cands.empty()) continue;
      std::sort(cands.begin(), cands.end(), [](const Cand &a, const Cand &b) {
        // cost = log P（负值）：越大越好，降序取前 maxe。
        if (a.cost != b.cost) return a.cost > b.cost;
        return a.syl < b.syl;
      });
      int added = 0;
      std::unordered_set<std::string> seen;
      for (const auto &c : cands) {
        if (added >= maxe) break;
        if (!seen.insert(c.syl).second) continue;
        // 替换/换位不改变窗口长度 ⇒ end = st + syl.size()
        syl[(size_t)st].push_back(
            {st + (int)c.syl.size(), c.syl, 0, c.cost, true});
        extra_edges++;
        added++;
      }
    }
    // ── 漏键 / 多键编辑边（2026-12-16，与源码版同构）──
    // 默认合法窗口也生成（VALIDWIN=0，合法窗加 VALID_PEN）；VALIDWIN=1 只非法窗口；独立每位置 cap
    //（RIME_LLM_CORR_MAXE_DI，默认 6，不挤占同长替换/换位边配额）。
    //   漏键（少打一字母）：意图音节 = typed 窗口插入一字母（|syl| = L+1）
    //     → 消费 typed[st,st+L)，end = st+L（≠ st+syl.size()）
    //   多键（多打一字母）：意图音节 = typed 窗口删去一字母（|syl| = L−1）
    //     → 消费 typed[st,st+L)，end = st+L
    // 代价 = T.miss / T.extra（通道先验，不含按键距离）。
    if (T.miss > -1e29f || T.extra > -1e29f) {
      const int maxe_di = env_int("RIME_LLM_CORR_MAXE_DI", 6, 1, 32);
      size_t miss_n = 0, extra_n = 0;
      // 窗口能否被现有音节集完全切分（单/多音节）。漏键/多键会改变长度，
      // 跨音节窗口（如 ni|tao → niao）若按单音节检查会漏判成非法，导致
      // 干净输入被折叠成另一句；这里用整窗可切分判断，可切分即跳过。
      auto can_seg = [&](const std::string &w) -> bool {
        const int L = (int)w.size();
        std::vector<char> ok((size_t)L + 1, 0);
        ok[0] = 1;
        for (int i = 0; i < L; i++) {
          if (!ok[(size_t)i]) continue;
          const int mx = (std::min)(s.max_syl, L - i);
          for (int len = 2; len <= mx; len++)  // 单字母音节（a/e/o）不参与切分
            if (s.syls.count(w.substr((size_t)i, (size_t)len)))
              ok[(size_t)(i + len)] = 1;
        }
        return ok[(size_t)L] != 0;
      };
      for (int st = 0; st < n; st++) {
        struct DiCand {
          float cost;
          std::string syl;
          int end;
          bool miss;
        };
        std::vector<DiCand> dc;
        // 漏键：typed 窗口比意图音节少一字母
        if (T.miss > -1e29f) {
          const int maxL = (std::min)(s.max_syl - 1, n - st);
          for (int L = 2; L <= maxL; L++) {
            const std::string sub = code.substr((size_t)st, (size_t)L);
            const bool win_valid = can_seg(sub);
            if (skip_valid && win_valid) continue;
            const float adj = win_valid ? valid_pen : 0.0f;
            for (int p = 0; p <= L; p++) {
              std::string cand;
              cand.reserve((size_t)L + 1);
              cand.append(sub, 0, (size_t)p);
              cand.push_back('a');
              cand.append(sub, (size_t)p, (size_t)(L - p));
              for (char c = 'a'; c <= 'z'; c++) {
                cand[(size_t)p] = c;
                if (s.syls.count(cand))
                  dc.push_back({T.miss - adj, cand, st + L, true});
              }
            }
          }
        }
        // 多键：typed 窗口比意图音节多一字母
        if (T.extra > -1e29f) {
          const int maxL = (std::min)(s.max_syl + 1, n - st);
          for (int L = 3; L <= maxL; L++) {
            const std::string sub = code.substr((size_t)st, (size_t)L);
            const bool win_valid = can_seg(sub);
            if (skip_valid && win_valid) continue;
            const float adj = win_valid ? valid_pen : 0.0f;
            for (int p = 0; p < L; p++) {
              std::string cand = sub.substr(0, (size_t)p);
              cand.append(sub, (size_t)(p + 1), (size_t)(L - p - 1));
              if (s.syls.count(cand))
                dc.push_back({T.extra - adj, cand, st + L, false});
            }
          }
        }
        if (dc.empty()) continue;
        std::sort(dc.begin(), dc.end(), [](const DiCand &a, const DiCand &b) {
          if (a.cost != b.cost) return a.cost > b.cost;
          if (a.end != b.end) return a.end < b.end;
          return a.syl < b.syl;
        });
        int added = 0;
        std::unordered_set<std::string> seen;
        for (const auto &c : dc) {
          if (added >= maxe_di) break;
          if (!seen.insert(c.syl + '\x1f' + std::to_string(c.end)).second)
            continue;
          syl[(size_t)st].push_back({c.end, c.syl, 0, c.cost, true});
          if (c.miss)
            miss_n++;
          else
            extra_n++;
          added++;
        }
      }
      beam_log("corr_di: code='%s' miss_edges=%zu extra_edges=%zu",
               code.c_str(), miss_n, extra_n);
    }

    // 跨音节换位（2026-12-14 用户令：换位不分音节内外）：相邻两键打反且反的
    // 正是音节边界两端。此时前音节 = typed[st,p-1) + typed[p]、后音节 =
    // typed[p-1] + typed[p+1,e)——两个 typed 区间交错 → 改生成音节对边。
    // typed 切片本身能干净切成两音节时跳过（无事可纠，同 skip_valid 口径）。
    for (int st = 0; st < n; st++) {
      for (int la = 1; la <= s.max_syl && st + la < n; la++) {
        const int p = st + la;
        for (int lb = 1; lb <= s.max_syl && p + lb <= n; lb++) {
          const int e = p + lb;
          if (e <= p || p - 1 < st) continue;
          const char x = code[(size_t)(p - 1)];
          const char y = code[(size_t)p];
          if (x == y) continue;
          const int xi = typo_key_idx(x), yi = typo_key_idx(y);
          if (xi < 0 || yi < 0) continue;
          const bool cross = typo_left_hand(xi) != typo_left_hand(yi);
          if (!cross && trans_hand) continue;
          const float tc = T.trans[cross ? 1 : 0];
          if (tc <= -1e29f) continue;
          std::string a = code.substr((size_t)st, (size_t)(p - 1 - st));
          a.push_back(y);
          std::string b;
          b.push_back(x);
          b.append(code, (size_t)(p + 1), (size_t)(e - p - 1));
          if (!s.syls.count(a) || !s.syls.count(b)) continue;
          bool clean_pair = false;
          if (skip_valid || valid_pen > 0.0f) {
            const std::string a0 = code.substr((size_t)st, (size_t)la);
            const std::string b0 = code.substr((size_t)p, (size_t)lb);
            clean_pair = s.syls.count(a0) && s.syls.count(b0);
            if (skip_valid && clean_pair) continue;
          }
          pair_edges[(size_t)st].push_back(
              {e, a, b, tc - (clean_pair ? valid_pen : 0.0f)});
          pair_n++;
        }
      }
    }
    beam_log("corr: code='%s' kernel=%s extra_edges=%zu pair_edges=%zu", code.c_str(),
             getenv("RIME_LLM_CORR_KERNEL") ? getenv("RIME_LLM_CORR_KERNEL") : "w",
             extra_edges, pair_n);
  }

  // ── token 边（trie × 音节格），按 (tid,end) 去重取最大 chan ──
  // OOV 完整全拼更严口径（2026-12-10 用户令，与源码版同构，A/B
  // RIME_LLM_OOV_ZERO_APOS=0）：零声母音节（a/e/o 开头）只有输入里显式
  // 带 ' 才算完整全拼——隐式切分（xian = xi+an）有歧义，不生成 OOV。
  static const bool zero_apos = [] {
    const char *e = getenv("RIME_LLM_OOV_ZERO_APOS");
    return !(e && e[0] == '0');
  }();
  auto edge_full = [&](int st, const SylEdge &e) {
    // 2026-12-14 纠错：编辑边不算完整全拼（OOV 池不收纠错词，源码同构）
    if (e.type != 0 || e.typo) return false;
    if (zero_apos && !s.algebra_lex && !e.syl.empty()) {
      const char c0 = e.syl[0];
      if (c0 == 'a' || c0 == 'e' || c0 == 'o')
        // 显式分隔：零声母边前一字符是 '（Rime 把 ' 吸进前一个音节切片）
        return st > 0 && code[(size_t)st - 1] == '\'';
    }
    return true;
  };
  std::vector<std::vector<SEdge>> edges((size_t)n);
  for (int st = 0; st < n; st++) {
    if (s.cancel && s.cancel->load()) return false;
    if (s.has_deadline && std::chrono::steady_clock::now() > s.deadline)
      return false;
    if (syl[(size_t)st].empty()) continue;
    struct St {
      int cur;
      int node;
      int depth;
      float pen;
      int edits;
      int last_edit;
      bool full;   // 2026-12-10：本路径全为完整全拼音节边
    };
    std::vector<St> stack;
    // 音节对边种子（跨音节换位，2026-12-14 同步）：从 root 连续过两个音节。
    for (const auto &pe : pair_edges[(size_t)st]) {
      auto i1 = s.trie[0].child.find(pe.a);
      if (i1 == s.trie[0].child.end()) continue;
      auto i2 = s.trie[(size_t)i1->second].child.find(pe.b);
      if (i2 == s.trie[(size_t)i1->second].child.end()) continue;
      stack.push_back({pe.end, i2->second, 2, pe.cost, 1, st, false});
    }
    for (const auto &e : syl[(size_t)st]) {
      auto it = s.trie[0].child.find(e.syl);
      if (it != s.trie[0].child.end())
        stack.push_back({e.end, it->second, 1, e.cost,
                         e.typo ? 1 : 0, e.typo ? st : -1,
                         edge_full(st, e)});
    }
    struct Best {
      float chan;
      int edits;
      int last_edit;
      bool full;   // 任一到达路径为完整全拼（OOV 生成门）
    };
    std::unordered_map<uint64_t, Best> best;
    // 状态记忆化（2026-12-04 词典读音表）：同一 (trie 节点, code 位置)
    // 经多条调号组合路径到达——pen 沿路径单调累加，低 pen 的重复状态对
    // (tid,end)→max(chan) 无增益，直接剪（否则 4^n 调组合把 walk 炸到
    // 秒级，实测 terra 换表后逐键 2.3s → 剪后回落）。
    // 2026-12-10：键加 full 位（全拼/简拼路径的 full 标记不能互相覆盖）。
    std::unordered_map<uint64_t, float> visited;
    while (!stack.empty()) {
      St x = stack.back();
      stack.pop_back();
      uint64_t vk = ((uint64_t)x.node << 40) |
                    ((uint64_t)(uint32_t)x.cur << 8) |
                    (uint64_t)(x.edits & 0x7f) |
                    (x.full ? 0x80ull : 0ull);
      auto vit = visited.find(vk);
      if (vit != visited.end()) {
        if (x.pen <= vit->second) continue;
        vit->second = x.pen;
      } else {
        visited.emplace(vk, x.pen);
      }
      {
        const TrieNode &tn = s.trie[(size_t)x.node];
        for (size_t ti = 0; ti < tn.tids.size(); ti++) {
          const uint32_t tid = tn.tids[ti];
          float c = x.pen;
          // 2026-12-08 读音先验（sentence_bias.tsv；与 tids 平行）。
          if (ti < tn.priors.size()) c += tn.priors[ti];
          if (s.trad[(size_t)tid]) c -= 4.80f;
          uint64_t key = ((uint64_t)tid << 32) | (uint32_t)x.cur;
          auto it = best.find(key);
          if (it == best.end()) {
            best[key] = {c, x.edits, x.last_edit, x.full};
          } else {
            const bool any_full = it->second.full || x.full;
            // 同分取编辑数少的路径（纠错：更接近用户意图）
            if (c > it->second.chan ||
                (c == it->second.chan && x.edits < it->second.edits))
              it->second = {c, x.edits, x.last_edit, any_full};
            else
              it->second.full = any_full;
          }
        }
      }
      if (x.depth < kMaxDepth && x.cur < n) {
        for (const auto &e : syl[(size_t)x.cur]) {
          auto it = s.trie[(size_t)x.node].child.find(e.syl);
          if (it != s.trie[(size_t)x.node].child.end())
            stack.push_back({e.end, it->second, x.depth + 1, x.pen + e.cost,
                             x.edits + (e.typo ? 1 : 0),
                             e.typo ? x.cur : x.last_edit,
                             x.full && edge_full(x.cur, e)});
        }
        // 音节对边（跨音节换位）：深度 +2、编辑 +1、full=false（编辑边不算
        // 完整全拼——OOV 池门与窗口换位同口径）。
        for (const auto &pe : pair_edges[(size_t)x.cur]) {
          auto i1 = s.trie[(size_t)x.node].child.find(pe.a);
          if (i1 == s.trie[(size_t)x.node].child.end()) continue;
          auto i2 = s.trie[(size_t)i1->second].child.find(pe.b);
          if (i2 == s.trie[(size_t)i1->second].child.end()) continue;
          stack.push_back({pe.end, i2->second, x.depth + 2, x.pen + pe.cost,
                           x.edits + 1, x.cur, false});
        }
      }
    }
    edges[(size_t)st].reserve(best.size());
    // 用户词频 token 先验（2026-12-09）：同一 (tid,end) 只加一次（dedupe 后
    // 的 best 上），与音节路径无关；空账本/单字词/eff=0 → 零改动。
    if (s.uf_on && !s.uf.empty()) {
      for (auto &kv : best) {
        const uint32_t tid = (uint32_t)(kv.first >> 32);
        const int en = (int)(uint32_t)(kv.first & 0xffffffffu);
        kv.second.chan += s.uf_bonus(s.tok_text[(size_t)tid], code, st, en);
      }
    }
    for (const auto &kv : best)
      edges[(size_t)st].push_back({(uint32_t)(kv.first >> 32),
                                   (int)(uint32_t)(kv.first & 0xffffffffu),
                                   kv.second.chan, kv.second.edits,
                                   kv.second.last_edit, kv.second.full});
    std::sort(edges[(size_t)st].begin(), edges[(size_t)st].end(),
              [](const SEdge &a, const SEdge &b) {
                if (a.end != b.end) return a.end < b.end;
                return a.tid < b.tid;
              });
  }

  std::vector<char> can((size_t)n + 1, 0);
  can[(size_t)n] = 1;
  for (int i = n - 1; i >= 0; i--) {
    for (const auto &e : edges[(size_t)i])
      if (can[(size_t)e.end]) {
        can[(size_t)i] = 1;
        break;
      }
  }
  if (!can[0]) {
    beam_log("beam: unreachable code='%s' used_ext=%d edges0=%zu", code.c_str(),
             (int)used_external, edges.empty() ? 0 : edges[0].size());
    return false;
  }

  // ── 增量复用（2026-12-03 晚，状态缓存版）──
  // 追加字符不改变**结束于 < common** 的格边；结束于/跨过 common 的边可能
  // 新增（shen→sheng、共）。安全窗口 = common − back，其中 back 取「所有
  // 结束 ≥ common 的 token 边」的最大字符跨度——比固定 8 更精确：4 音节长词
  // 会把 back 推到 10+，避免丢失冷路径（实测 zhonghuarenmingong 曾差 top1）。
  // 窗口内每个位置的状态（KV+logits）都由上一轮缓存，重放时零 decode。
  int start_pos = 1;
  bool reused = false;
  int reuse_until = 0;
  int reuse_common = 0;
  BeamCache &cache = s.cache;
  if (!s.bg && cache.valid && cache.ctx_ids == prefix_ids &&
      cache.beam == s.beam && !cache.out.empty()) {
    const std::string &old = cache.code;
    const bool append =
        code.size() >= old.size() && code.compare(0, old.size(), old) == 0;
    const bool shrink =
        old.size() >= code.size() && old.compare(0, code.size(), code) == 0;
    if (append || shrink) {
      const int common = (int)(std::min)(code.size(), old.size());
      int back = 8;
      // 2026-12-03：**0 起点的边不参与 back**——root 展开每键都用缓存的
      // 前缀 logits 重做，追加字符后才完整的长词边（中华人民 0→14）会从
      // root 重新生成；若把它算进 back，common−0 会把窗口吃满、退化为
      // 全量重算（zhonghuarenm ~250ms）。从 st=1 起算只覆盖「父位置在
      // 冻结区、本键不会再展开」的跨窗边。
      for (int st = 1; st < common; st++)
        for (const auto &e : edges[(size_t)st])
          if (e.end >= common && common - st > back) back = common - st;
      // 安全上限 10：seq 池硬上限 256（LLAMA_MAX_SEQ），窗口每位置最多
      // cap 个 seq——窗口越大分配越多，长码会溢出（2026-12-03 断言）。
      // 超出 10 的长 token 边改由「冻结区父路径 parent_seq=-1 重 decode」
      // 兜底（PruneSeqs 预算同步收紧），质量不受影响、只是慢一点。
      if (back > 10) back = 10;
      int ru = common - back;
      if (ru >= 1 && (int)cache.out.size() >= ru) {
        reuse_until = ru;
        reuse_common = common;   // 结束于旧末位的转移不复用（格边已变）
        reused = true;
      }
    }
  }
  {
    static const bool no_reuse = [] {
      const char *e = getenv("RIME_LLM_BEAM_NOREUSE");
      return e && e[0] == '1';
    }();
    if (no_reuse) reused = false;
  }

  // 根 logits：ext_prefix（Step B 前缀交接）= filter 的 ensure_ctx_kv
  // 产出（KV 已在共享池 seq 0 上，这里不再 prefill）；legacy = 自 decode
  // prefix 到 seq kSeqBase 后读取。reused 时统一走 cache.root_logits。
  std::vector<float> root_own;
  const std::vector<float> *rootp = &root_logits_in;
  if (!reused) {
    if (!s.bg) {
      cache = BeamCache{};
      s.ResetSeqAlloc();
    }
    if (ext_prefix) {
      // 前缀交接：不下发本键用不到的根 logits 时也要落 cache，供下一键
      // reused 复用（cache.root_logits）。
      if (!s.bg) cache.root_logits = root_logits_in;
    } else {
      llama_batch b = llama_batch_init((int)prefix_ids.size(), 0, 1);
      for (size_t i = 0; i < prefix_ids.size(); i++) {
        b.token[i] = prefix_ids[i];
        b.pos[i] = (llama_pos)i;
        b.n_seq_id[i] = 1;
        b.seq_id[i][0] = (llama_seq_id)kSeqBase;
        b.logits[i] = (i + 1 == prefix_ids.size()) ? 1 : 0;
      }
      b.n_tokens = (int)prefix_ids.size();
      // legacy 前缀路径保持满 head（root 边集每键可能新增长词）
      llama_set_logits_ids(s.ctx, nullptr, 0);
      llama_set_ce_lse(s.ctx, kBeamCeLseOff ? false : true);
      if (llama_decode(s.ctx, b) != 0) {
        beam_log("beam: prefix decode failed prefix_len=%d", prefix_len);
        llama_batch_free(b);
        return false;
      }
      llama_batch_free(b);
      root_own.assign((size_t)s.n_vocab, 0.0f);
      const float *lg = llama_get_logits_ith(s.ctx, prefix_len - 1);
      if (!lg) return false;
      std::memcpy(root_own.data(), lg, sizeof(float) * (size_t)s.n_vocab);
      if (!s.bg) cache.root_logits = root_own;
      rootp = &root_own;
    }
  }

  std::vector<std::vector<Hyp>> buckets((size_t)n + 1);
  std::vector<std::vector<std::pair<int, CacheHyp>>> next_out((size_t)n);
  // 置信用：每个位置的活性前缀快照（text, 合并后 lm），剪枝后记录
  std::vector<std::vector<std::pair<std::string, double>>> pos_hyps(
      (size_t)n + 1);
  // OOV 词 share 分母（2026-12-04）：每个位置桶在 merge+prune 后的活性
  // 质量合计（logaddexp of h.total()）——share = 词 alpha / pos_total[end]。
  std::vector<double> pos_total((size_t)n + 1, -INFINITY);
  // 增量：冻结区（< reuse_until）的位置快照直接复用上一轮——这些位置的
  // 活性假设本键不再重算，缺了会让早期 token 边界的 p_j=0、自信前缀变短。
  if (reused && cache.pos_hyps.size() > (size_t)reuse_until) {
    for (int i = 0; i < reuse_until; i++)
      pos_hyps[(size_t)i] = cache.pos_hyps[(size_t)i];
  }
  std::vector<std::pair<std::string, CacheState>> new_states;
  int dbg_rows = 0, dbg_hits = 0, dbg_miss = 0;
  // 状态扩展查表（2026-12-25，与源码版同构）：smap 提到位置循环可见——窗口内
  // 新展开的子假设也按 (pos,tseq) 查上一键状态表（见循环内 xpos 段）。dbg_x_*
  // 为只读计数。
  int dbg_x_pos = 0, dbg_x_full = 0, dbg_x_hit = 0, dbg_x_miss = 0;
  std::unordered_map<std::string, const CacheState *> smap;

  if (reused) {
    // 状态索引：上一轮末 8 位置已 decode 的 (pos,text) → KV seq + logits。
    smap.reserve(cache.states.size() * 2 + 1);
    for (const auto &st : cache.states) smap.emplace(st.first, &st.second);
    beam_log("beam: cache states=%zu out_src=%zu", cache.states.size(),
             cache.out.size());
    // 重放**所有** src 的转移：dst ≥ reuse_until 的进入 bucket（并尝试挂上
    // 状态缓存）；dst < reuse_until 且 src < reuse_until 的保留在 next_out
    // 供新缓存使用。这样复用窗口内每个位置都能直接命中缓存状态，不再逐位
    // 重新 decode。
    for (int src = 0; src < (int)cache.out.size(); src++) {
      for (const auto &kv : cache.out[(size_t)src]) {
        int dst = kv.first;
        const CacheHyp &ch = kv.second;
        if (src == 0) {
          // 0 起点的边已由上面的 root 展开用新格重建（含新出现的长词边）；
          // 只把 < start_pos 的旧转移留给缓存。
          if (dst < reuse_until && dst < (int)next_out.size())
            next_out[0].push_back(kv);
          continue;
        }
        // 只重放「父位置在冻结区」的转移（src < reuse_until）：这些父假设
        // 本键不会再被展开，缺少它们会丢路径；src ≥ reuse_until 的转移会被
        // 本键重新生成，若同时重放就会把同一质量算两遍（logaddexp 膨胀，
        // 实测 shuiwudaochu 各句 +1~2 nats、首选翻转）。
        if (src > 0 && src < reuse_until && dst >= reuse_until &&
            dst < reuse_common && dst <= n) {
          Hyp h;
          h.text = ch.text;
          h.tseq = ch.tseq;
          h.pend = ch.pend;
          h.pdelta = ch.pdelta;
          h.slp = ch.slp;
          h.parent_seq = ch.parent_seq;
          h.pending = ch.pending;
          h.ntok = ch.ntok;
          h.lm = ch.lm;
          h.chan = ch.chan;
          h.best_path_total = ch.best_path_total;
          h.src_pos = ch.src_pos;
          h.edits = ch.edits;
          h.last_edit = ch.last_edit;
          h.all_full = ch.all_full;
          static const bool no_state = [] {
            const char *e = getenv("RIME_LLM_BEAM_NOSTATE");
            return e && e[0] == '1';
          }();
          auto it = no_state ? smap.end()
                             : smap.find(state_key(dst, ch.tseq));
          if (it != smap.end()) {
            h.state_seq = it->second->seq;
            h.state_logits = &it->second->logits;
          } else {
            dbg_miss++;
          }
          buckets[(size_t)dst].push_back(std::move(h));
        } else if (dst < reuse_until && src < reuse_until) {
          next_out[(size_t)src].push_back(kv);
        }
      }
    }
    start_pos = reuse_until;
  }

  if (code == "nihaoshiji") {
    int e510 = 0;
    for (const auto &e : edges[5])
      if (e.end == 10) e510++;
    beam_log("dbg n=10 edges5=%zu to10=%d ru=%d reused=%d root_sz=%zu",
             edges[5].size(), e510, reuse_until, (int)reused,
             reused ? cache.root_logits.size() : rootp->size());
  }
  const std::vector<float> &rl = reused ? cache.root_logits : *rootp;
  // 词边界 emit（2026-12-04 统一解码 Step C）：假设每步的 token 都是 trie
  // 终端的词级 piece 完成项，按路径质量 alpha（= h.total()，含繁体/通道罚）
  // 收集——OOV 注入的池原料，fill 时跨路径 logaddexp 合并并算 share。
  std::vector<WordCand> word_cands;
  auto emit_word = [&](const SEdge &e, int wstart, double alpha, bool full) {
    if (s.sent_words <= 0) return;
    word_cands.push_back(
        {s.tok_text[(size_t)e.tid], wstart, e.end, alpha, 0.0, 1, full});
  };
  if (!rl.empty() && !edges[0].empty()) {
    // 根行归一化（免费行扩容）：根假设每步的绝对 CE 用动态行 lse 折算
    float rm0 = 0.0f;
    double rlse0 = 0.0;
    if (kBeamRows) beam_row_norm(rl.data(), (int)rl.size(), &rm0, &rlse0);
    float best = -INFINITY;
    for (const auto &e : edges[0]) {
      if (!can[(size_t)e.end] || e.end < start_pos) continue;
      float lp = rl[(size_t)e.tid] - kLogZ + e.chan;
      best = (std::max)(best, lp);
    }
    float best_lm = -INFINITY;
    uint32_t best_tid = UINT32_MAX;
    for (const auto &e : edges[0]) {
      if (!can[(size_t)e.end] || e.end < start_pos) continue;
      float lp = rl[(size_t)e.tid] - kLogZ;
      if (lp > best_lm) {
        best_lm = lp;
        best_tid = e.tid;
      }
    }
    float second_lm = -INFINITY;
    for (const auto &e : edges[0]) {
      if (!can[(size_t)e.end] || e.end < start_pos || e.tid == best_tid) continue;
      float lp = rl[(size_t)e.tid] - kLogZ;
      second_lm = (std::max)(second_lm, lp);
    }
    const float floor = best - 14.5f;
    for (const auto &e : edges[0]) {
      if (!can[(size_t)e.end] || e.end < start_pos) continue;
      float lp = rl[(size_t)e.tid] - kLogZ;
      if (lp + e.chan < floor) continue;
      float delta = 20.0f;
      if (second_lm > -1e30f)
        delta = (e.tid == best_tid) ? (best_lm - second_lm)
                                    : (lp - best_lm);
      Hyp h;
      h.text = s.tok_text[(size_t)e.tid];
      h.tseq.push_back(e.tid);
      h.pend.push_back(e.end);
      h.pdelta.push_back(delta);
      if (kBeamRows)
        h.slp.push_back(
            -(((double)rl[(size_t)e.tid] - (double)rm0) - rlse0));
      // 根假设的 KV 父：ext_prefix（Step B）= 共享池 seq 0（filter ctx，
      // KV 已就绪）；legacy = 本分区 prefix seq kSeqBase（上方自 decode）。
      h.parent_seq = ext_prefix ? 0 : kSeqBase;
      h.pending = e.tid;
      h.ntok = prefix_len + 1;
      h.lm = lp;
      h.chan = e.chan;
      h.best_path_total = lp + e.chan;
      h.src_pos = 0;
      h.edits = e.edits;
      h.last_edit = e.last_edit;
      h.all_full = e.full;
      buckets[(size_t)e.end].push_back(std::move(h));
      emit_word(e, 0, (double)(lp + e.chan), e.full);
    }
  }

  // 稀疏 head 的 id 集：该位置的格边 token（去重）
  auto make_sparse_ids = [&](int pos) {
    std::vector<int32_t> ids;
    if (pos < n)
      for (const auto &e : edges[(size_t)pos]) ids.push_back((int32_t)e.tid);
    std::sort(ids.begin(), ids.end());
    ids.erase(std::unique(ids.begin(), ids.end()), ids.end());
    return ids;
  };

    // 状态扩展查表（2026-12-25，缺省开；RIME_LLM_STATE_EXT=0 回到只对冻结区重放
    // 查表）：缓存状态原先只对「冻结区重放」查表，窗口内新展开的子假设从不
    // 复用 → 相邻键约 6 成解码位置重复 decode。现按 (pos,tseq) 查上一键状态表，
    // 全命中即跳过该位置的 decode（PruneSeqs 已保活这些 seq）。
    // ⚠ 不是位级不变：缓存行与新 decode 行数值不等价——repack 核按批行数分发
    // （>3 行 gemm / 其余 gemv），父链 KV 也随上游批形状漂移。源码版 wx1000
    // 质量门：每键 decode 调用 −47%，整句 SER 7.5%→7.8%（净 −3/1000，本底 ±2），
    // 用户接受（2026-12-25）。全有或全无：只挂一部分会改变其余行的批形状。
    static const int state_ext = env_int("RIME_LLM_STATE_EXT", 1, 0, 1);

  for (int pos = start_pos; pos <= n; pos++) {
    if (s.cancel && s.cancel->load()) return false;
    if (s.has_deadline && std::chrono::steady_clock::now() > s.deadline)
      return false;
    if (buckets[(size_t)pos].empty() || !can[(size_t)pos]) continue;

    // 同文本合并（logaddexp），保留 best_path_total 最高的路径做词边界
    std::unordered_map<std::string, int> merge;
    std::vector<Hyp> active;
    // 每个合并文本的**全部入边路径**（2026-12-03）：缓存若只存胜出路径，
    // 冻结区父位置的次优路径会在窗口推进后永久丢失，后续位置合并质量偏低
    // （实测 zhonghuarenming 增量前缀 0.777 vs 冷算 0.815，跨 τ 分叉）。
    std::vector<std::vector<Hyp>> contrib;
    active.reserve(buckets[(size_t)pos].size());
    contrib.reserve(buckets[(size_t)pos].size());
    for (auto &h : buckets[(size_t)pos]) {
      auto it = merge.find(h.text);
      if (it == merge.end()) {
        merge.emplace(h.text, (int)active.size());
        contrib.emplace_back();
        contrib.back().push_back(h);
        active.push_back(std::move(h));
      } else {
        int idx = it->second;
        contrib[(size_t)idx].push_back(h);
        Hyp &ex = active[(size_t)idx];
        double a = ex.total(), b = h.total();
        double m = (std::max)(a, b);
        double merged = m + std::log(std::exp(a - m) + std::exp(b - m));
        if (h.best_path_total > ex.best_path_total) {
          ex.parent_seq = h.parent_seq;
          ex.pending = h.pending;
          ex.tseq = h.tseq;
          ex.pend = h.pend;
          ex.pdelta = h.pdelta;
          ex.slp = h.slp;
          ex.ntok = h.ntok;
          ex.chan = h.chan;
          ex.best_path_total = h.best_path_total;
          ex.src_pos = h.src_pos;
          ex.state_seq = h.state_seq;
          ex.state_logits = h.state_logits;
          ex.edits = h.edits;
          ex.last_edit = h.last_edit;
          ex.all_full = h.all_full;
        }
        ex.lm = merged - ex.chan;
      }
    }
    // 全量入边落缓存（见 contrib 注释）：重放时再合并，避免冻结区次优路径
    // 丢失。顺序无关（记录发生在排序/剪枝之前）。
    for (size_t i = 0; i < active.size(); i++) {
      for (const auto &p : contrib[i]) {
        if (p.src_pos < 0 || p.src_pos >= n) continue;
        CacheHyp ch;
        ch.text = p.text;
        ch.tseq = p.tseq;
        ch.pend = p.pend;
        ch.pdelta = p.pdelta;
        ch.slp = p.slp;
        ch.parent_seq = p.parent_seq;
        ch.pending = p.pending;
        ch.ntok = p.ntok;
        ch.lm = p.lm;
        ch.chan = p.chan;
        ch.best_path_total = p.best_path_total;
        ch.src_pos = p.src_pos;
        ch.edits = p.edits;
        ch.last_edit = p.last_edit;
        ch.all_full = p.all_full;
        next_out[(size_t)p.src_pos].push_back({pos, std::move(ch)});
      }
    }
    std::sort(active.begin(), active.end(), [](const Hyp &a, const Hyp &b) {
      double ta = a.total(), tb = b.total();
      if (ta != tb) return ta > tb;
      return a.text < b.text;
    });

    // 2026-12-03 晚：early 加宽减半（原 3×→2×，cap 18/24 → 16）。
    // 完全取消加宽时 wiki176 strict 掉 5pp（154 vs 163），不可接受；2× 取折中。
    // 2026-12-10 与源码版同步：参数全部可调；A/B（295 句）pos≤4 与 pos≤6
    // top1 相同而每键 rows p95 60→54、max 166→100 → 默认 pos≤4。
    //   RIME_LLM_BEAM_WIDEN_POS / _SPREAD / _MULT / _MARGIN；NOWIDEN=1 关。
    static const bool no_widen = [] {
      const char *e = getenv("RIME_LLM_BEAM_NOWIDEN");
      return e && e[0] == '1';
    }();
    static const int widen_pos = env_int("RIME_LLM_BEAM_WIDEN_POS", 4, 0, 64);
    static const float widen_spread = env_float("RIME_LLM_BEAM_WIDEN_SPREAD",
                                                6.5f, 0.0f, 100.0f);
    static const float widen_mult = env_float("RIME_LLM_BEAM_WIDEN_MULT", 2.0f,
                                              1.0f, 3.0f);
    static const float widen_margin = env_float("RIME_LLM_BEAM_WIDEN_MARGIN",
                                                12.5f, 0.0f, 100.0f);
    bool early = false;
    int cap = s.beam;
    if (!no_widen && pos < n && (int)active.size() > s.beam) {
      double spread = active[0].total() - active[(size_t)s.beam - 1].total();
      if (pos <= widen_pos && spread < widen_spread) {
        early = true;
        int wcap = (int)((double)s.beam * widen_mult + 0.5);
        if (wcap < s.beam) wcap = s.beam;
        if (wcap > s.beam * 3) wcap = s.beam * 3;
        cap = wcap;
      }
    }
    if ((int)active.size() > cap) active.resize((size_t)cap);
    if (pos < n && active.size() > 2) {
      double best_active = active[0].total();
      double margin = early ? widen_margin : 9.5;
      size_t w = 0;
      for (size_t i = 0; i < active.size(); i++)
        if (active[i].total() >= best_active - margin) {
          if (w != i) active[w] = std::move(active[i]);
          w++;
        }
      active.resize(w);
    }
    if (!active.empty()) {
      auto &snap = pos_hyps[(size_t)pos];
      snap.reserve(active.size());
      for (const auto &h : active) snap.push_back({h.text, h.lm});
      // OOV share 分母：merge+prune 后活性质量合计（seq 压缩截断前取，
      // 质量口径不受分配容量影响）；剪枝 floor 截尾 → share 略偏高。
      double mx = -INFINITY;
      for (const auto &h : active) mx = (std::max)(mx, h.total());
      double se = 0.0;
      for (const auto &h : active) se += std::exp(h.total() - mx);
      pos_total[(size_t)pos] = mx + std::log((std::max)(se, 1e-300));
    }

    int m = (int)active.size();  // seq 分配压缩后可能变小（池耗尽丢弃）
    int xunc = 0, xhit = 0;
    std::vector<std::pair<int, const CacheState *>> xfound;
    if (!smap.empty()) {
      for (int i = 0; i < m; i++) {
        if (active[(size_t)i].state_seq >= 0) continue;
        xunc++;
        auto it = smap.find(state_key(pos, active[(size_t)i].tseq));
        if (it != smap.end()) xfound.emplace_back(i, it->second);
      }
      xhit = (int)xfound.size();
    }
    const bool xall = xunc > 0 && xhit == xunc;
    if (state_ext && xall) {
      for (const auto &f : xfound) {
        active[(size_t)f.first].state_seq = f.second->seq;
        active[(size_t)f.first].state_logits = &f.second->logits;
      }
    }
    if (xunc > 0) {
      dbg_x_pos++;
      dbg_x_hit += xhit;
      dbg_x_miss += xunc - xhit;
      if (xall) dbg_x_full++;
    }
    beam_log("beam: xpos=%d m=%d uncached=%d xhit=%d xmiss=%d", pos, m, xunc,
             xhit, xunc - xhit);
    std::vector<int> seq((size_t)m, -1);
    std::vector<int> logit_row((size_t)m, -1);
    std::vector<const float *> rowptr((size_t)m, nullptr);
    int total_rows = 0;
    // seq 分配（保序压缩）：池耗尽（AllocSeq=-1）时丢弃该假设——分数降序
    // 遍历保证先丢低分项，优雅降级替代 llama seq_cp 断言崩溃（2026-12-04）。
    int seq_exhausted = 0;
    {
      int w = 0;
      for (int i = 0; i < m; i++) {
        if (active[(size_t)i].state_seq >= 0) {
          // 状态缓存命中：KV 与 logits 都沿用上一轮，零 decode
          seq[(size_t)w] = active[(size_t)i].state_seq;
          rowptr[(size_t)w] = active[(size_t)i].state_logits->data();
          if (w != i) active[(size_t)w] = std::move(active[(size_t)i]);
          w++;
          continue;
        }
        int sq = s.AllocSeq();
        if (sq < 0) {
          seq_exhausted++;
          continue;
        }
        seq[(size_t)w] = sq;
        if (active[(size_t)i].parent_seq >= 0)
          total_rows += 1;
        else
          total_rows += prefix_len + (int)active[(size_t)i].tseq.size();
        if (w != i) active[(size_t)w] = std::move(active[(size_t)i]);
        w++;
      }
      if (seq_exhausted)
        beam_log("beam: seq pool exhausted, dropped %d hyps at pos=%d",
                 seq_exhausted, pos);
      m = w;
      active.resize((size_t)w);  // 同步压缩（contrib/扩展循环按 active.size() 走）
    }
    // CE step1 合批行（2026-12-05）：只附在本键首个位置 decode 一次；
    // 之后位置（回删/多音节键的续 decode）不再附。
    const int n_extra =
        (extra && extra_out && !extra_attached) ? (int)extra->size() : 0;
    // 稀疏 head：只在纯 beam 批启用（extra 行要满 logits + CE_LSE）。
    // 2026-12-11 修（与源码版同构）：末 16 个位置（进 CacheState.logits 的
    // 窗口）必须满 head——稀疏行其余 token 是 -inf，缓存后下一键代码变长、
    // 该位置解锁的新长词 token 仍为 -inf → 路径不可达（wx1000 93%→47%）。
    const bool cacheable_pos = pos >= n - 16;
    const bool sparse_step =
        kSparseHead && !kBeamRows && n_extra == 0 && !cacheable_pos;
    std::vector<int32_t> sparse_ids;
    if (sparse_step) sparse_ids = make_sparse_ids(pos);
    const int batch_rows = total_rows + n_extra;
    llama_batch b = llama_batch_init(batch_rows > 0 ? batch_rows : 1, 0, 1);
    b.n_tokens = 0;
    int row = 0;
    int dbg_cached_now = 0;
    for (int i = 0; i < m; i++)
      if (active[(size_t)i].state_seq >= 0) {
        dbg_cached_now++;
        dbg_hits++;
      }
    dbg_rows += total_rows;
    beam_log("beam: pos=%d m=%d cached=%d rows=%d extra=%d", pos, m,
             dbg_cached_now, total_rows, n_extra);
    if (batch_rows > 0) {
      for (int i = 0; i < m; i++) {
        if (active[(size_t)i].state_seq >= 0) continue;
        if (active[(size_t)i].parent_seq >= 0) {
          llama_memory_seq_cp(mem, (llama_seq_id)active[(size_t)i].parent_seq,
                              (llama_seq_id)seq[(size_t)i], 0, -1);
          b.token[row] = active[(size_t)i].pending;
          b.pos[row] = (llama_pos)(active[(size_t)i].ntok - 1);
          b.n_seq_id[row] = 1;
          b.seq_id[row][0] = (llama_seq_id)seq[(size_t)i];
          b.logits[row] = 1;
          logit_row[(size_t)i] = row;
          row++;
        } else {
          const int r0 = row;
          for (int j = 0; j < prefix_len; j++, row++) {
            b.token[row] = prefix_ids[(size_t)j];
            b.pos[row] = j;
            b.n_seq_id[row] = 1;
            b.seq_id[row][0] = (llama_seq_id)seq[(size_t)i];
            b.logits[row] = 0;
          }
          const int nt = (int)active[(size_t)i].tseq.size();
          for (int j = 0; j < nt; j++, row++) {
            b.token[row] = active[(size_t)i].tseq[(size_t)j];
            b.pos[row] = prefix_len + j;
            b.n_seq_id[row] = 1;
            b.seq_id[row][0] = (llama_seq_id)seq[(size_t)i];
            b.logits[row] = (j + 1 == nt) ? 1 : 0;
          }
          logit_row[(size_t)i] = r0 + prefix_len + nt - 1;
        }
      }
      // 附 extra 行（worker seq KV 已由调用方 seq_cp 备好；logits=1 触发
      // 输出与图内 CE_LSE）。
      const int extra_row_base = row;
      for (int e = 0; e < n_extra; e++, row++) {
        b.token[row] = (llama_token)(*extra)[(size_t)e].token;
        b.pos[row] = (llama_pos)(*extra)[(size_t)e].pos;
        b.n_seq_id[row] = 1;
        b.seq_id[row][0] = (llama_seq_id)(*extra)[(size_t)e].seq;
        b.logits[row] = 1;
      }
      b.n_tokens = row;
      if (sparse_step && !sparse_ids.empty())
        llama_set_logits_ids(s.ctx, sparse_ids.data(), (int32_t)sparse_ids.size());
      else
        llama_set_logits_ids(s.ctx, nullptr, 0);
      llama_set_ce_lse(s.ctx, kBeamCeLseOff ? (n_extra > 0) : true);
      if (llama_decode(s.ctx, b) != 0) {
        beam_log("beam: decode failed pos=%d m=%d rows=%d max_seq=%d reused=%d",
                 pos, m, row, s.max_seq, (int)reused);
        llama_batch_free(b);
        return false;
      }
      // 抓取 extra 行的 logits + CE_LSE（下一次 decode 会覆盖输出缓冲，
      // 必须在本批 decode 后立即复制）。任一行抓取失败 → decoded=false，
      // 调用方整组回退独立 step2 decode。
      if (n_extra > 0) {
        extra_out->decoded = true;
        extra_out->rmax.assign((size_t)n_extra, 0.0f);
        extra_out->rlse.assign((size_t)n_extra, 0.0);
        extra_out->logits.assign((size_t)n_extra, {});
        for (int e = 0; e < n_extra; e++) {
          int rr = extra_row_base + e;
          const double *cl = llama_get_ce_lse(s.ctx, rr);
          const float *l = llama_get_logits_ith(s.ctx, rr);
          if (cl && l) {
            extra_out->rmax[(size_t)e] = (float)cl[0];
            extra_out->rlse[(size_t)e] = cl[1];
            extra_out->logits[(size_t)e].assign(l, l + s.n_vocab);
          } else {
            extra_out->decoded = false;
            beam_log("beam: extra row capture failed e=%d", e);
            break;
          }
        }
      }
      extra_attached = true;  // 首个 decode 已带过（无论成败）
    }
    llama_batch_free(b);
    auto logits_of = [&](int i) -> const float * {
      if (rowptr[(size_t)i]) return rowptr[(size_t)i];
      return llama_get_logits_ith(s.ctx, logit_row[(size_t)i]);
    };
    // 末 16 位置的状态入缓存（覆盖 back 窗口；下一键直接复用，不再 decode）
    if (pos >= n - 16) {
      for (int i = 0; i < m; i++) {
        const float *lg = logits_of(i);
        if (!lg) continue;
        CacheState st;
        st.seq = seq[(size_t)i];
        st.logits.assign(lg, lg + s.n_vocab);
        new_states.push_back({state_key(pos, active[(size_t)i].tseq),
                              std::move(st)});
      }
    }

    if (pos == n) {
      if (s.bg && s.bg_max_edits >= 0) {
        std::vector<Hyp> keep;
        keep.reserve(active.size());
        for (auto &h : active)
          if (h.edits <= s.bg_max_edits) keep.push_back(std::move(h));
        if (!keep.empty()) active.swap(keep);
      }
      std::sort(active.begin(), active.end(), [](const Hyp &a, const Hyp &b) {
        double ta = a.total(), tb = b.total();
        if (ta != tb) return ta > tb;
        return a.text < b.text;
      });
      // 置信：沿首选路径逐 token 前缀，在该 token 结束位置的活性假设里
      // 计算「所有以该前缀开头的假设」的概率质量占比 p_j。
      //   整句自信 = p_末 ≥ τ；否则自信前缀 = 最长的 p_j ≥ τ 的严格前缀。
      const Hyp &top = active[0];
      int conf_steps = 0;   // 连续自信 token 数（仅日志）
      double p_full = 0.0;
      std::vector<double> pj;
      std::vector<std::string> pj_text;
      if (s.conf_tau > 0.0f) {
        std::string pref;
        pj.reserve(top.tseq.size());
        for (size_t j = 0; j < top.tseq.size(); j++) {
          pref = append_surface(pref, s.tok_text[top.tseq[j]]);
          const int ep = top.pend[j];
          const auto &snap = pos_hyps[(size_t)ep];
          double mx = -1e300;
          for (const auto &kv : snap)
            if (kv.second > mx) mx = kv.second;
          double tot = 0.0, mass = 0.0;
          for (const auto &kv : snap) {
            double w = std::exp(kv.second - mx);
            tot += w;
            if (kv.first == pref) mass += w;
          }
          pj.push_back(tot > 0.0 ? mass / tot : 0.0);
          pj_text.push_back(pref);
        }
        // τ 标定日志（RIME_LLM_BEAM_DBG=1）：逐 token 边界的置信与文本，
        // 供 calib_tau.py 用 wiki 语料模拟打字扫 τ（pts=0.98:今天;…）。
        {
          std::string pd;
          for (size_t j = 0; j < pj.size(); j++) {
            char pb[64];
            snprintf(pb, sizeof(pb), "%s%.4f:%s", j ? ";" : "", pj[j],
                     pj_text[j].c_str());
            pd += pb;
          }
          beam_log("beam: pj code='%s' n=%d pfull=%.4f pts=%s", code.c_str(), n,
                   pj.empty() ? 0.0 : pj.back(), pd.c_str());
        }
        for (size_t j = 0; j < pj.size(); j++) {
          if (pj[j] >= s.conf_tau)
            conf_steps++;
          else
            break;
        }
        if (!pj.empty()) p_full = pj.back();
      } else {
        for (size_t j = 0; j < top.pdelta.size(); j++) {
          if (top.pdelta[j] >= s.conf_delta)
            conf_steps++;
          else
            break;
        }
        p_full = conf_steps == (int)top.tseq.size() ? 1.0 : 0.0;
      }
      out->sentences.clear();
      const int outn = (std::min)((int)active.size(), (std::max)(s.beam, 5));
      std::unordered_set<std::string> seen;
      for (int i = 0; i < outn; i++) {
        if (!seen.insert(active[(size_t)i].text).second) continue;
        Sentence sent;
        sent.text = active[(size_t)i].text;
        sent.score = active[(size_t)i].total();
        for (size_t j = 0; j < active[(size_t)i].tseq.size(); j++)
          sent.words.push_back(
              {s.tok_text[active[(size_t)i].tseq[j]], active[(size_t)i].pend[j]});
        out->sentences.push_back(std::move(sent));
      }
      out->n_tokens = (int)top.tseq.size();
      // 首选句逐音节码终点（2026-12-18，同步源码 v2026.12.18-1）：token 边界
      //（pend）≠ 字边界——多音节 token 在 [prev,end) 内按「边数 == 该词读音
      // 的音节数」在本键音节格上回溯切分（优先全拼边）。读音取 sup（与 trie
      // 同源）；读音表缺条目时按 UTF-8 字数试。任一 token 切不开 → 整体留空
      //（Lua 67890 快照回退原词终点口径并按字数校验，不劫持数字键）。
      out->top_syl_ends.clear();
      {
        auto split_span = [&](int a, int b, int k, std::vector<int> *ends) {
          if (k <= 0 || b <= a || b > n) return false;
          std::vector<std::vector<char>> okp(
              (size_t)k + 1, std::vector<char>((size_t)n + 1, 0));
          okp[0][(size_t)a] = 1;
          for (int e = 0; e < k; e++)
            for (int p = a; p < b; p++) {
              if (!okp[(size_t)e][(size_t)p]) continue;
              for (const auto &ed : syl[(size_t)p])
                if (ed.end > p && ed.end <= b)
                  okp[(size_t)e + 1][(size_t)ed.end] = 1;
            }
          if (!okp[(size_t)k][(size_t)b]) return false;
          std::vector<int> rev;
          int cur = b;
          for (int e = k; e > 0; e--) {
            int best = -1, best_type = 9;
            for (int p = a; p < cur; p++) {
              if (!okp[(size_t)e - 1][(size_t)p]) continue;
              for (const auto &ed : syl[(size_t)p])
                if (ed.end == cur && ed.type < best_type) {
                  best = p;
                  best_type = ed.type;
                }
            }
            if (best < 0) return false;
            rev.push_back(cur);
            cur = best;
          }
          ends->clear();
          for (auto it = rev.rbegin(); it != rev.rend(); ++it)
            ends->push_back(*it);
          return true;
        };
        int prev = 0;
        bool full = true;
        std::vector<int> all;
        std::vector<int> part;
        for (size_t j = 0; j < top.tseq.size(); j++) {
          const int e = top.pend[j];
          if (e <= prev || e > n) {
            full = false;
            break;
          }
          const std::string &txt = s.tok_text[top.tseq[j]];
          bool done = false;
          {
            std::lock_guard<std::mutex> slk(s.sup_mu);
            auto it = s.sup.find(txt);
            if (it != s.sup.end())
              for (const auto &rd : it->second)
                if (split_span(prev, e, (int)rd.size(), &part)) {
                  done = true;
                  break;
                }
          }
          if (!done) {
            int nch = 0;
            for (unsigned char ch : txt)
              if (ch < 0x80 || ch >= 0xC0) nch++;
            if (nch >= 1 && split_span(prev, e, nch, &part)) done = true;
          }
          if (!done) {
            full = false;
            break;
          }
          all.insert(all.end(), part.begin(), part.end());
          prev = e;
        }
        if (full && !all.empty()) out->top_syl_ends = std::move(all);
      }
      // 每句置信（2026-12-14 修订，源码版同构）：终态 active 集按
      // **total()（lm+chan，与最终排序同口径）** 求各句文本质量占比——旧
      // 口径读 pos_hyps 快照的纯 lm 权重，简拼混拼下 chan 罚差异大，会出
      // 现 p2>p1 与排序倒挂（实测 jttqzm：top lm 占比 5.7% < 第二句
      // 14.9%，而总分 top 胜）；comment 显示「该句概率」须与排序自洽。
      out->sentence_p.clear();
      {
        double mx = -1e300;
        for (const auto &h : active) mx = (std::max)(mx, h.total());
        double tot = 0.0;
        for (const auto &h : active) tot += std::exp(h.total() - mx);
        for (const auto &sent : out->sentences) {
          double m = 0.0;
          for (const auto &h : active)
            if (h.text == sent.text) m += std::exp(h.total() - mx);
          out->sentence_p.push_back(tot > 0.0 ? m / tot : 0.0);
        }
      }
      // 用户词频先验调试（2026-12-09 控制台协议 v10，与源码版同构）：
      // 沿首选路径按终态 token 边界重算 (eff, bonus)，只记 bonus>0 的多字
      // 词；uf_entries = 镜像 (词,码) 记录总数。B/U 行数据源。
      out->uf_on = s.uf_on;
      out->uf_tick = s.uf_now;
      out->uf_hits.clear();
      {
        std::lock_guard<std::mutex> lk(s.uf_mu);
        size_t ne = 0;
        for (const auto &kv : s.uf) ne += kv.second.size();
        out->uf_entries = ne;
      }
      if (s.uf_on) {
        for (size_t j = 0; j < top.tseq.size(); j++) {
          const int st0 = j ? top.pend[j - 1] : 0;
          const int en = top.pend[j];
          if (en <= st0 || st0 < 0 || (size_t)en > code.size()) continue;
          const std::string &w = s.tok_text[top.tseq[j]];
          const float b = s.uf_bonus(w, code, st0, en);
          if (b <= 0.0f) continue;
          UserHit h;
          h.text = w;
          h.start = st0;
          h.end = en;
          h.eff = s.uf_eff(w, code, st0, en);
          h.bonus = b;
          out->uf_hits.push_back(std::move(h));
        }
      }
      // 免费行扩容（2026-12-05）：导出终态活性假设（token 路径 + 每步绝对
      // CE）——词候选 token 序列为某条路径前缀时，score_batch 零 decode 取
      // CE。与 sentences 同一批假设（total 降序）；cap 32。
      out->paths.clear();
      if (kBeamRows) {
        std::unordered_set<std::string> pseen;
        const int pn = (std::min)((int)active.size(), 32);
        for (int i = 0; i < pn; i++) {
          const auto &h = active[(size_t)i];
          if ((int)h.slp.size() != (int)h.tseq.size() || h.tseq.empty())
            continue;  // 快照不含 slp 的旧档/异常：跳过
          std::string key;
          key.reserve(h.tseq.size() * 5);
          for (auto t : h.tseq) {
            char b[12];
            snprintf(b, sizeof(b), "%x,", (unsigned)t);
            key += b;
          }
          if (!pseen.insert(key).second) continue;
          Result::PathRow pr;
          pr.tids.reserve(h.tseq.size());
          for (auto t : h.tseq) pr.tids.push_back((int)t);
          pr.ces.assign(h.slp.begin(), h.slp.end());
          out->paths.push_back(std::move(pr));
        }
      }
      out->words.clear();
      if (s.sent_words > 0 && !word_cands.empty()) {
        // OOV 池（2026-12-04 晚，多 piece）：① 按 (text,start,end) logaddexp
        // 合并 alpha（同一词可由多条路径/多种切分到达——充电|宝 与 充|电宝
        // 拼出同文本自动合一）；② share = alpha / pos_total[end] 全量先算；
        // ③ **cap 按 share 降序**——raw alpha 随 token 数累积变负，跨 span
        // 比较系统性偏短词，share 才是跨 span 可比量（多 piece 拼词不被挤
        // 掉）；④ 每 span ≤4 防单 span 独占（OOV 价值按覆盖长度组织）。
        std::unordered_map<std::string, int> wmerge;
        std::vector<WordCand> merged;
        merged.reserve(word_cands.size());
        for (auto &w : word_cands) {
          std::string key = w.text;
          key += "\x1f";
          key += std::to_string(w.start);
          key += "\x1f";
          key += std::to_string(w.end);
          auto it = wmerge.find(key);
          if (it == wmerge.end()) {
            wmerge.emplace(std::move(key), (int)merged.size());
            merged.push_back(std::move(w));
          } else {
            WordCand &ex = merged[(size_t)it->second];
            const double a = ex.alpha, b = w.alpha;
            const double mx = (std::max)(a, b);
            ex.alpha = mx + std::log(std::exp(a - mx) + std::exp(b - mx));
            ex.full = ex.full || w.full;   // 任一全拼路径 → 可作 OOV
          }
        }
        for (auto &w : merged) {
          const double pt = (w.end >= 0 && w.end <= n)
                                ? pos_total[(size_t)w.end]
                                : -INFINITY;
          w.share = (pt > -1e299 && w.alpha > pt - 700.0)
                        ? std::exp(w.alpha - pt)
                        : 0.0;
          if (w.share > 1.0) w.share = 1.0;
        }
        std::sort(merged.begin(), merged.end(),
                  [](const WordCand &a, const WordCand &b) {
                    if (a.share != b.share) return a.share > b.share;
                    if (a.end != b.end) return a.end > b.end;  // 覆盖长者优先
                    if (a.alpha != b.alpha) return a.alpha > b.alpha;
                    return a.text < b.text;
                  });
        std::unordered_map<std::string, int> span_cnt;
        for (const auto &w : merged) {
          if ((int)out->words.size() >= s.sent_words) break;
          // 2026-12-10 用户令：OOV 池只收完整全拼词（简拼/补全/模糊不注入）
          if (!w.full) continue;
          std::string skey = std::to_string(w.start);
          skey += "\x1f";
          skey += std::to_string(w.end);
          auto sc = span_cnt.find(skey);
          if (sc == span_cnt.end())
            sc = span_cnt.emplace(std::move(skey), 0).first;
          if (sc->second >= 4) continue;
          sc->second++;
          out->words.push_back(w);
        }
        // 满覆盖重排词池（2026-12-09）：同一 merged（share 降序），每 span
        // ≤8、cap 64——filter 用来给「LLM beam 到的字词」在同类型层内提权；
        // OOV 池 words 仍按原 cap，互不影响。
        out->rank_words.clear();
        {
          std::unordered_map<std::string, int> rspan;
          for (const auto &w : merged) {
            if ((int)out->rank_words.size() >= 64) break;
            std::string skey = std::to_string(w.start);
            skey += "\x1f";
            skey += std::to_string(w.end);
            auto sc = rspan.find(skey);
            if (sc == rspan.end())
              sc = rspan.emplace(std::move(skey), 0).first;
            if (sc->second >= 8) continue;
            sc->second++;
            out->rank_words.push_back(w);
          }
        }
      }
      out->full_confident =
          s.conf_tau > 0.0f ? (!pj.empty() && p_full >= s.conf_tau)
                            : (conf_steps == (int)top.tseq.size());
      out->prefix.clear();
      out->prefix_end = 0;
      if (!out->full_confident) {
        // 最长的自信**严格前缀**（p_j ≥ τ）；没有则第二句兜底。
        // 2026-12-03 wiki176 模拟打字标定：必须**连续**自信（p_0..p_j 全部
        // ≥ τ），遇到第一个不达标就停——旧写法取「最后一个 ≥ τ 的 j」，
        // 早期边界不达标但后面某个边界碰巧 ≥ τ 时会给出长前缀，实测
        // τ=0.8 前缀精度仅 ~78%（如「这种造福」vs 期望「这种造富」）。
        // 连续口径 τ=0.95 在 wiki176 上精度 100%（见 memory §13）。
        int best = -1;
        if (s.conf_tau > 0.0f) {
          for (size_t j = 0; j + 1 < pj.size(); j++) {
            if (pj[j] < s.conf_tau) break;
            best = (int)j;
          }
        } else {
          best = conf_steps > 0 ? conf_steps - 1 : -1;
          if (best >= (int)top.tseq.size() - 1) best = (int)top.tseq.size() - 2;
        }
        if (best >= 0) {
          std::string pfx;
          for (int j = 0; j <= best; j++)
            pfx = append_surface(pfx, s.tok_text[top.tseq[(size_t)j]]);
          out->prefix = pfx;
          out->prefix_end = top.pend[(size_t)best];
        }
      }
      // 非规范形词形转换（2026-12-08，sentence_rewrites.tsv）：只改表面
      // 文本，token 序列与分数不动——pfull/CE 仍对应原始 token 路径
      //（改写制的固有近似）。等长替换 → 字节 span 不动，words 文本按原
      // span 从新文本切片（跨 token 模式也能命中）。
      if (!s.rewrites.empty()) {
        int hits = 0;
        for (auto &sent : out->sentences) {
          std::string nt = rewrite_text(s.rewrites, sent.text, &hits);
          if (nt == sent.text) continue;
          size_t off = 0;
          for (auto &w : sent.words) {
            const size_t len = w.text.size();
            if (off + len <= nt.size()) w.text = nt.substr(off, len);
            off += len;
          }
          sent.text = std::move(nt);
        }
        if (!out->prefix.empty())
          out->prefix = rewrite_text(s.rewrites, out->prefix, &hits);
        for (auto &w : out->words)
          w.text = rewrite_text(s.rewrites, w.text, &hits);
        if (hits)
          beam_log("beam: rewrite hits=%d top='%s'", hits,
                   out->sentences.empty() ? ""
                                          : out->sentences[0].text.c_str());
      }
      out->ok = !out->sentences.empty();
      out->pfull = p_full;  // 调试 GUI B 行（2026-12-04 协议 v9）
      out->ms = std::chrono::duration<double, std::milli>(
                    std::chrono::steady_clock::now() - t_start)
                    .count();
      if (!s.bg) {
        cache.valid = true;
        cache.code = code;
        cache.ctx_ids = prefix_ids;
        cache.beam = s.beam;
        cache.out = std::move(next_out);
        cache.states = std::move(new_states);
        cache.pos_hyps = std::move(pos_hyps);
        s.PruneSeqs(cache.out, cache.states);
      }
      char dbuf[96] = {0};
      {
        int w = 0;
        for (size_t j = 0; j < top.pdelta.size() && j < 5 && w < 90; j++)
          w += snprintf(dbuf + w, sizeof(dbuf) - (size_t)w, "%s%.2f",
                        j ? "," : "", top.pdelta[j]);
      }
      beam_log("beam: code='%s' n=%d used_ext=%d sents=%zu top='%s' conf=%d/%d "
               "pfx='%s' pfull=%.3f rows=%d hits=%d miss=%d delta=[%s] %.1fms "
               "xhit=%d xmiss=%d xfull=%d/%d",
               code.c_str(), n, (int)used_external, out->sentences.size(),
               out->sentences.empty() ? "" : out->sentences[0].text.c_str(),
               conf_steps, out->n_tokens, out->prefix.c_str(), p_full, dbg_rows,
               dbg_hits, dbg_miss, dbuf, out->ms, dbg_x_hit, dbg_x_miss,
               dbg_x_full, dbg_x_pos);
      if (!out->words.empty()) {
        std::string ws;
        for (size_t i = 0; i < out->words.size() && i < 8; i++) {
          char wb[96];
          snprintf(wb, sizeof(wb), "%s@%d-%d:%.3f", out->words[i].text.c_str(),
                   out->words[i].start, out->words[i].end,
                   out->words[i].share);
          if (i) ws += "|";
          ws += wb;
        }
        beam_log("beam: words n=%zu [%s]", out->words.size(), ws.c_str());
      }
      return true;
    }

    // 扩展
    for (int i = 0; i < m; i++) {
      const float *lg = logits_of(i);
      if (!lg) continue;
      // 行归一化（免费行扩容）：该假设本步 decode 行的动态 lse
      float rm1 = 0.0f;
      double rlse1 = 0.0;
      if (kBeamRows) beam_row_norm(lg, s.n_vocab, &rm1, &rlse1);
      const auto &es = edges[(size_t)pos];
      float best_delta = -INFINITY;
      float best_lm = -INFINITY;
      uint32_t best_tid = UINT32_MAX;
      for (const auto &e : es) {
        if (!can[(size_t)e.end]) continue;
        float lp = lg[e.tid] - kLogZ;
        if (lp > best_lm) {
          best_lm = lp;
          best_tid = e.tid;
        }
        best_delta = (std::max)(best_delta, lp + e.chan);
      }
      float second_lm = -INFINITY;
      for (const auto &e : es) {
        if (!can[(size_t)e.end] || e.tid == best_tid) continue;
        second_lm = (std::max)(second_lm, lg[e.tid] - kLogZ);
      }
      const float floor = best_delta - 12.5f;
      for (const auto &e : es) {
        if (!can[(size_t)e.end]) continue;
        const float step_lp = lg[e.tid] - kLogZ;
        if (step_lp + e.chan < floor) continue;
        float delta = 20.0f;
        if (second_lm > -1e30f)
          delta = (e.tid == best_tid) ? (best_lm - second_lm)
                                      : (step_lp - best_lm);
        Hyp h;
        h.text = append_surface(active[(size_t)i].text,
                                s.tok_text[(size_t)e.tid]);
        h.tseq = active[(size_t)i].tseq;
        h.tseq.push_back(e.tid);
        h.pend = active[(size_t)i].pend;
        h.pend.push_back(e.end);
        h.pdelta = active[(size_t)i].pdelta;
        h.pdelta.push_back(delta);
        if (kBeamRows) {
          h.slp = active[(size_t)i].slp;
          h.slp.push_back(
              -(((double)lg[e.tid] - (double)rm1) - rlse1));
        }
        h.parent_seq = seq[(size_t)i];
        h.pending = e.tid;
        h.ntok = active[(size_t)i].ntok + 1;
        h.lm = active[(size_t)i].lm + step_lp;
        h.chan = active[(size_t)i].chan + e.chan;
        h.best_path_total = h.lm + h.chan;
        h.src_pos = pos;
        // 2026-12-10 OOV 生成门：整条路径（含本 token）必须完整全拼
        const bool cur_full = active[(size_t)i].all_full && e.full;
        h.all_full = cur_full;
        // 2026-12-14 纠错：累计编辑数 / 最后编辑位置（源码同构）
        h.edits = active[(size_t)i].edits + e.edits;
        h.last_edit =
            e.last_edit >= 0 ? e.last_edit : active[(size_t)i].last_edit;
        // alpha = h.total()（h.lm+h.chan，经父路径累积）——h 下一行即 move，
        // 先按父假设显式算好（2026-12-04 OOV：步内分 → 路径质量）。
        const double walpha = active[(size_t)i].lm + (double)step_lp +
                              active[(size_t)i].chan + (double)e.chan;
        // 多 piece 词（2026-12-04 晚，用户定案 2-piece 为主）：沿假设回看
        // 1..N-1 个父 token 拼接成词——「span 限定的 beam 自身 k-best 路径」
        // （memory §6 原定案），零额外 decode；同一假设各深度共享 alpha/
        // share，(text,start,end) 在 fill 时合并。h 此处尚未 move。
        // 2026-12-10：full 标记 = 整条路径是否完整全拼（OOV 池门；rank 池
        // 仍全收）。
        if (s.oov_pieces > 1 && s.sent_words > 0) {
          const int m2 = (int)h.tseq.size();
          for (int p = 2; p <= s.oov_pieces; p++) {
            const int b = m2 - p;
            if (b < 0) break;
            const int wstart = (b == 0) ? 0 : h.pend[(size_t)(b - 1)];
            std::string wt;
            for (int j = b; j < m2; j++)
              wt += s.tok_text[(size_t)h.tseq[(size_t)j]];
            word_cands.push_back(
                {std::move(wt), wstart, e.end, walpha, 0.0, p, cur_full});
          }
        }
        buckets[(size_t)e.end].push_back(std::move(h));
        emit_word(e, pos, walpha, cur_full);
      }
    }
    if (s.bg) s.PruneBgSeqs(buckets);
  }
  beam_log("beam: no final bucket code='%s' n=%d start=%d", code.c_str(), n,
           start_pos);
  return false;
}

}  // namespace rime_llm_beam
