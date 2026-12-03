// llm_beam.cc — LLM 整句 beam（Route A 移植，见 llm_beam.h 头注释）。
// 插件版：无 RimeLattice，音节格自建 = 全拼边 + 简拼边（首字母 / zh·ch·sh）；
// 整码存在全拼路径时只留全拼边（与源码版外部格口径一致）。
#include "llm_beam.h"

#include "llm_pinyin_table.h"

#include <algorithm>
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
constexpr int kMaxDepth = 5;    // token 读音音节数上限（词表实际最大 4）
constexpr int kMaxSurfSpan = 6; // 贪心分词单 token 最大字数
// beam 逐候选 seq 上限 = llama LLAMA_MAX_SEQ（硬上限 256，不能调大）。
// 长码的 parent seq 累积由 PruneSeqs 按预算裁剪（2026-12-03 长句断言修）。
constexpr int kMaxSeqs = 256;

struct TrieNode {
  std::unordered_map<std::string, int> child;
  std::vector<uint32_t> tids;
};

struct SEdge {
  uint32_t tid = 0;
  int end = 0;
  float chan = 0.0f;
};

struct Hyp {
  std::string text;
  std::vector<uint32_t> tseq;   // 句内 token id（不含 prefix）
  std::vector<int> pend;        // 每个 token 结束的 code 偏移
  std::vector<float> pdelta;    // 每步「首选边 − 最优异边」log 概率差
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
  double total() const { return lm + chan; }
};

struct CacheHyp {
  std::string text;
  std::vector<uint32_t> tseq;
  std::vector<int> pend;
  std::vector<float> pdelta;
  int parent_seq = 0;
  uint32_t pending = 0;
  int ntok = 0;
  double lm = 0.0;
  double chan = 0.0;
  double best_path_total = 0.0;
  int src_pos = 0;
};

struct CacheState {
  int seq = -1;
  std::vector<float> logits;
};

struct BeamCache {
  bool valid = false;
  std::string code;
  std::string ctx;
  int beam = 0;
  std::vector<std::vector<std::pair<int, CacheHyp>>> out;
  // (位置, 文本) → 该位置已 decode 完 pending 的状态（末 16 个位置）
  std::vector<std::pair<std::string, CacheState>> states;
  // 前缀 logits（与 ctx 绑定）：增量时重做 root 展开，补上「追加字符后才
  // 完整」的 0 起点长词边（如 中华人民 0→14），否则冷/增量会分叉。
  std::vector<float> root_logits;
  // 每位置活性前缀快照（text, lm），置信 p_j 用。增量时冻结区（< reuse_until）
  // 的位置本键不再重算 → 直接复用上一轮快照，否则自信前缀会比冷算短一档。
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

float logaddexp(float a, float b) {
  if (a == -INFINITY) return b;
  if (b == -INFINITY) return a;
  float m = (std::max)(a, b);
  return m + std::log(std::exp(a - m) + std::exp(b - m));
}

float edge_penalty(int type) {
  if (type == 1) return std::log(0.1f);   // 简拼 / 补全
  if (type == 2) return std::log(0.5f);   // 模糊音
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
  int max_syl = 6;
  int closure_ids[4] = {-1, -1, -1, -1};
  int beam = 8;
  float conf_tau = 0.99f;  // 前缀概率质量阈值（>0）；<0 = 回退边距规则
  float conf_delta = 3.0f; // 边距规则阈值（调试用）
  int ctx_size = 4096;
  llama_context *ctx = nullptr;

  std::mutex mu;
  std::vector<int> free_seqs;
  std::vector<char> seq_inuse;
  int max_seq = 1;
  BeamCache cache;

  llama_memory_t mem() { return llama_get_memory(ctx); }

  int AllocSeq() {
    int id;
    if (!free_seqs.empty()) {
      id = free_seqs.back();
      free_seqs.pop_back();
    } else {
      id = max_seq++;
      if ((int)seq_inuse.size() <= id) seq_inuse.resize(id + 1, 0);
    }
    seq_inuse[id] = 1;
    return id;
  }

  void ReleaseSeq(int id) {
    if (id <= 0 || id >= (int)seq_inuse.size() || !seq_inuse[id]) return;
    seq_inuse[id] = 0;
    llama_memory_seq_rm(mem(), (llama_seq_id)id, -1, -1);
    free_seqs.push_back(id);
  }

  void ResetSeqAlloc() {
    llama_memory_clear(mem(), false);
    free_seqs.clear();
    seq_inuse.assign(1, 0);
    seq_inuse[0] = 1;
    max_seq = 1;
  }

  // 缓存全量入边后，保留的 parent seq 会随码长累积（每位置 ≤ beam 个），
  // 长句（35+ 码）可超过 llama 的 LLAMA_MAX_SEQ=256 → seq_cp 断言崩溃
  // （2026-12-03 wiki 长句标定实锤）。这里按 **src 从新到旧** 保留，
  // 超出预算的旧父路径把 parent_seq 置 -1（下次重放时从 prefix+tseq 重
  // decode，正确但慢一点）；预算留 64 个给本键新分配的 seq。
  void PruneSeqs(std::vector<std::vector<std::pair<int, CacheHyp>>> &out,
                 const std::vector<std::pair<std::string, CacheState>> &states) {
    const size_t budget = (size_t)kMaxSeqs - 160;  // 留 160 给本键新分配
    std::unordered_set<int> keep;
    // 状态缓存里的 KV 必须保活（下一键直接复用，不再 decode）
    for (auto &st : states) {
      int s = st.second.seq;
      if (s > 0 && s < max_seq) keep.insert(s);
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
        if (q > 0 && q < max_seq)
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
    for (int id = 1; id < max_seq; id++)
      if (!keep.count(id)) ReleaseSeq(id);
  }

  bool EnsureCtx() {
    if (ctx) return true;
    if (!model) return false;
    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = ctx_size;
    cp.n_batch = 2048;
    cp.n_threads = n_threads;
    cp.n_threads_batch = n_threads;
    cp.n_seq_max = kMaxSeqs;
    cp.kv_unified = true;
    ctx = llama_init_from_model(model, cp);
    if (!ctx) {
      beam_log("beam: context create failed");
      return false;
    }
    free_seqs.clear();
    seq_inuse.assign(1, 0);
    seq_inuse[0] = 1;
    max_seq = 1;
    beam_log("beam: ctx ready n_ctx=%d threads=%d", ctx_size, n_threads);
    return true;
  }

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

bool Beam::Init(llama_model *model, const llama_vocab *vocab, int n_threads) {
  if (!model || !vocab) return false;
  const int nv = llama_vocab_n_tokens(vocab);
  if (nv != 36864) {
    beam_log("beam: vocab %d != 36864, disabled", nv);
    ready_ = false;
    return false;
  }
  if (!impl_) impl_ = new Impl();
  Impl &s = *impl_;
  std::lock_guard<std::mutex> lk(s.mu);
  if (s.ctx) {
    llama_free(s.ctx);
    s.ctx = nullptr;
  }
  s.cache = BeamCache{};
  s.model = model;
  s.vocab = vocab;
  s.n_vocab = nv;
  s.n_threads = n_threads > 0 ? n_threads : 4;
  s.beam = env_int("RIME_LLM_SENT_BEAM", 8, 1, 32);
  s.ctx_size = env_int("RIME_LLM_SENT_CTX", 4096, 1024, 8192);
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

  s.trie.clear();
  s.trie.push_back(TrieNode{});
  s.syls.clear();
  s.max_syl = 1;
  auto add_line = [&s](const char *line, size_t len) {
    // tid \t reading_index \t syl1 syl2 ...
    size_t p1 = 0;
    while (p1 < len && line[p1] != '\t') p1++;
    if (p1 >= len) return;
    size_t p2 = p1 + 1;
    while (p2 < len && line[p2] != '\t') p2++;
    if (p2 >= len) return;
    long tid = strtol(std::string(line, p1).c_str(), nullptr, 10);
    if (tid < 0 || tid >= (long)s.n_vocab) return;
    int node = 0;
    size_t i = p2 + 1;
    while (i < len) {
      size_t j = i;
      while (j < len && line[j] != ' ') j++;
      if (j > i) {
        std::string syl(line + i, j - i);
        s.syls.insert(syl);
        if ((int)syl.size() > s.max_syl) s.max_syl = (int)syl.size();
        auto it = s.trie[(size_t)node].child.find(syl);
        if (it == s.trie[(size_t)node].child.end()) {
          int nxt = (int)s.trie.size();
          s.trie[(size_t)node].child.emplace(syl, nxt);
          s.trie.push_back(TrieNode{});
          node = nxt;
        } else {
          node = it->second;
        }
      }
      i = j + 1;
    }
    s.trie[(size_t)node].tids.push_back((uint32_t)tid);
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

  const char *cl[4] = {"。", "，", "？", "！"};
  for (int i = 0; i < 4; i++) {
    auto it = s.tok_id.find(cl[i]);
    s.closure_ids[i] = it == s.tok_id.end() ? -1 : (int)it->second;
  }

  ready_ = !s.trie.empty() && s.trie[0].child.size() > 0;
  beam_log("beam: init ok vocab=%d trie_nodes=%d syls=%d trad=%d beam=%d",
           nv, (int)s.trie.size(), (int)s.syls.size(), kRimeBeamTradCount,
           s.beam);
  return ready_;
}

void Beam::Shutdown() {
  if (!impl_) return;
  Impl &s = *impl_;
  std::lock_guard<std::mutex> lk(s.mu);
  if (s.ctx) {
    llama_free(s.ctx);
    s.ctx = nullptr;
  }
  s.cache = BeamCache{};
  s.model = nullptr;
  s.vocab = nullptr;
  s.tok_text.clear();
  s.tok_id.clear();
  s.trad.clear();
  s.trie.clear();
  s.syls.clear();
  ready_ = false;
}

void Beam::ResetCache() {
  if (!impl_) return;
  Impl &s = *impl_;
  std::lock_guard<std::mutex> lk(s.mu);
  if (s.ctx) s.ResetSeqAlloc();
  s.cache = BeamCache{};
}

bool Beam::Run(const std::string &code, const std::string &ctx,
               const std::vector<LatEdge> *lattice, Result *out) {
  if (!ready_ || !impl_ || !out) return false;
  Impl &s = *impl_;
  std::lock_guard<std::mutex> lk(s.mu);
  if (!s.EnsureCtx()) return false;
  return RunLocked(code, ctx, lattice, out);
}

bool Beam::RunLocked(const std::string &code, const std::string &ctx,
                     const std::vector<LatEdge> *lattice, Result *out) {
  Impl &s = *impl_;
  const int n = (int)code.size();
  if (n == 0) return false;
  beam_log("beam: enter code='%s' n=%d lat=%d", code.c_str(), n,
           lattice ? (int)lattice->size() : -1);
  const auto t_start = std::chrono::steady_clock::now();

  llama_memory_t mem = s.mem();

  const std::vector<uint32_t> prefix_ids = s.BuildPrefixIds(ctx);
  const int prefix_len = (int)prefix_ids.size();

  // ── 音节格（外部 RimeLattice 优先，缺失回退全拼音节集）──
  struct SylEdge {
    int end;
    std::string syl;
    int type;
  };
  std::vector<std::vector<SylEdge>> syl((size_t)n);
  std::vector<std::vector<SylEdge>> syl_ext((size_t)n);
  std::vector<std::vector<SylEdge>> syl_own((size_t)n);
  bool have_ext = false;
  if (lattice && !lattice->empty()) {
    for (const auto &le : *lattice) {
      if (le.start < 0 || le.start >= n || le.end <= le.start || le.end > n)
        continue;
      syl_ext[(size_t)le.start].push_back({le.end, le.syllable, le.type});
      have_ext = true;
    }
  }
  for (int st = 0; st < n; st++) {
    auto &own = syl_own[(size_t)st];
    for (int L = 1; L <= s.max_syl && st + L <= n; L++) {
      std::string sub = code.substr((size_t)st, (size_t)L);
      if (s.syls.count(sub)) own.push_back({st + L, sub, 0});
    }
    // 简拼边（插件版自建格；源码版这层由 RimeLattice 提供）：首字母消费
    // 1 码、zh/ch/sh 两字母消费 2 码，边类型 1（罚 log 0.1）。同一音节可能
    // 同时出 1 码与 2 码边（zh 族），由后面的 (tid,end) 去重取最大 chan。
    for (const auto &syl : s.syls) {
      if (syl.empty() || syl[0] != code[(size_t)st]) continue;
      own.push_back({st + 1, syl, 1});
      const bool zcs = (syl[0] == 'z' || syl[0] == 'c' || syl[0] == 's');
      if (zcs && syl.size() >= 3 && syl[1] == 'h' && st + 2 <= n &&
          code[(size_t)st + 1] == 'h')
        own.push_back({st + 2, syl, 1});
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
  // 原型 92.6%）。纯简拼/模糊输入没有全正常路径，缩写边走保留。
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
          if (v[k].type == 0) v[w++] = v[k];
        v.resize(w);
      }
    }
  }

  // ── token 边（trie × 音节格），按 (tid,end) 去重取最大 chan ──
  std::vector<std::vector<SEdge>> edges((size_t)n);
  for (int st = 0; st < n; st++) {
    if (syl[(size_t)st].empty()) continue;
    struct St {
      int cur;
      int node;
      int depth;
      float pen;
    };
    std::vector<St> stack;
    for (const auto &e : syl[(size_t)st]) {
      auto it = s.trie[0].child.find(e.syl);
      if (it != s.trie[0].child.end())
        stack.push_back({e.end, it->second, 1, edge_penalty(e.type)});
    }
    std::unordered_map<uint64_t, float> best;
    while (!stack.empty()) {
      St x = stack.back();
      stack.pop_back();
      for (uint32_t tid : s.trie[(size_t)x.node].tids) {
        float c = x.pen;
        if (s.trad[(size_t)tid]) c -= 4.80f;
        uint64_t key = ((uint64_t)tid << 32) | (uint32_t)x.cur;
        auto it = best.find(key);
        if (it == best.end() || c > it->second) best[key] = c;
      }
      if (x.depth < kMaxDepth && x.cur < n) {
        for (const auto &e : syl[(size_t)x.cur]) {
          auto it = s.trie[(size_t)x.node].child.find(e.syl);
          if (it != s.trie[(size_t)x.node].child.end())
            stack.push_back(
                {e.end, it->second, x.depth + 1, x.pen + edge_penalty(e.type)});
        }
      }
    }
    edges[(size_t)st].reserve(best.size());
    for (const auto &kv : best)
      edges[(size_t)st].push_back({(uint32_t)(kv.first >> 32),
                                   (int)(uint32_t)(kv.first & 0xffffffffu),
                                   kv.second});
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
  if (cache.valid && cache.ctx == ctx && cache.beam == s.beam &&
      !cache.out.empty()) {
    const std::string &old = cache.code;
    const bool append =
        code.size() >= old.size() && code.compare(0, old.size(), old) == 0;
    const bool shrink =
        old.size() >= code.size() && old.compare(0, code.size(), code) == 0;
    if (append || shrink) {
      const int common = (int)(std::min)(code.size(), old.size());
      int back = 8;
      // 2026-12-03：**0 起点的边不参与 back**——root 展开每键都用缓存的
      // 前缀 logits 重做，追加字符后才完整的长词边会从 root 重新生成；
      // 若算进 back，common−0 会把窗口吃满、退化为全量重算。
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

  std::vector<float> root_logits;
  if (!reused) {
    cache = BeamCache{};
    s.ResetSeqAlloc();
    llama_batch b = llama_batch_init((int)prefix_ids.size(), 0, 1);
    for (size_t i = 0; i < prefix_ids.size(); i++) {
      b.token[i] = prefix_ids[i];
      b.pos[i] = (llama_pos)i;
      b.n_seq_id[i] = 1;
      b.seq_id[i][0] = 0;
      b.logits[i] = (i + 1 == prefix_ids.size()) ? 1 : 0;
    }
    b.n_tokens = (int)prefix_ids.size();
    if (llama_decode(s.ctx, b) != 0) {
      beam_log("beam: prefix decode failed prefix_len=%d", prefix_len);
      llama_batch_free(b);
      return false;
    }
    llama_batch_free(b);
    root_logits.assign((size_t)s.n_vocab, 0.0f);
    const float *lg = llama_get_logits_ith(s.ctx, prefix_len - 1);
    if (!lg) return false;
    std::memcpy(root_logits.data(), lg, sizeof(float) * (size_t)s.n_vocab);
    cache.root_logits = root_logits;
  }

  std::vector<std::vector<Hyp>> buckets((size_t)n + 1);
  std::vector<std::vector<std::pair<int, CacheHyp>>> next_out((size_t)n);
  // 置信用：每个位置的活性前缀快照（text, 合并后 lm），剪枝后记录
  std::vector<std::vector<std::pair<std::string, double>>> pos_hyps(
      (size_t)n + 1);
  // 增量：冻结区（< reuse_until）的位置快照复用上一轮（本键不再重算）。
  if (reused && cache.pos_hyps.size() > (size_t)reuse_until) {
    for (int i = 0; i < reuse_until; i++)
      pos_hyps[(size_t)i] = cache.pos_hyps[(size_t)i];
  }
  std::vector<std::pair<std::string, CacheState>> new_states;
  int dbg_rows = 0, dbg_hits = 0, dbg_miss = 0;

  if (reused) {
    // 状态索引：上一轮末 8 位置已 decode 的 (pos,text) → KV seq + logits。
    std::unordered_map<std::string, const CacheState *> smap;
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
          h.parent_seq = ch.parent_seq;
          h.pending = ch.pending;
          h.ntok = ch.ntok;
          h.lm = ch.lm;
          h.chan = ch.chan;
          h.best_path_total = ch.best_path_total;
          h.src_pos = ch.src_pos;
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
             reused ? cache.root_logits.size() : root_logits.size());
  }
  const std::vector<float> &rl = reused ? cache.root_logits : root_logits;
  if (!rl.empty() && !edges[0].empty()) {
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
      h.parent_seq = 0;
      h.pending = e.tid;
      h.ntok = prefix_len + 1;
      h.lm = lp;
      h.chan = e.chan;
      h.best_path_total = lp + e.chan;
      h.src_pos = 0;
      buckets[(size_t)e.end].push_back(std::move(h));
    }
  }

  std::vector<uint32_t> cids;
  for (int i = 0; i < 4; i++)
    if (s.closure_ids[i] >= 0) cids.push_back((uint32_t)s.closure_ids[i]);

  for (int pos = start_pos; pos <= n; pos++) {
    if (buckets[(size_t)pos].empty() || !can[(size_t)pos]) continue;

    // 同文本合并（logaddexp），保留 best_path_total 最高的路径做词边界
    std::unordered_map<std::string, int> merge;
    std::vector<Hyp> active;
    // 每个合并文本的**全部入边路径**（2026-12-03）：缓存若只存胜出路径，
    // 冻结区父位置的次优路径会在窗口推进后永久丢失，后续位置的合并质量
    // 偏低（实测 zhonghuarenming 增量前缀 0.777 vs 冷算 0.815）。这里把
    // 每条入边都记进 contrib，next_out 全量落缓存，重放时再做一次合并。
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
          ex.ntok = h.ntok;
          ex.chan = h.chan;
          ex.best_path_total = h.best_path_total;
          ex.src_pos = h.src_pos;
          ex.state_seq = h.state_seq;
          ex.state_logits = h.state_logits;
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
        ch.parent_seq = p.parent_seq;
        ch.pending = p.pending;
        ch.ntok = p.ntok;
        ch.lm = p.lm;
        ch.chan = p.chan;
        ch.best_path_total = p.best_path_total;
        ch.src_pos = p.src_pos;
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
    bool early = false;
    int cap = s.beam;
    if (pos < n && (int)active.size() > s.beam) {
      double spread = active[0].total() - active[(size_t)s.beam - 1].total();
      if (pos <= 6 && spread < 6.5) {
        early = true;
        cap = s.beam * 2;
      }
    }
    if ((int)active.size() > cap) active.resize((size_t)cap);
    if (pos < n && active.size() > 2) {
      double best_active = active[0].total();
      double margin = early ? 12.5 : 9.5;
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
    }

    const int m = (int)active.size();
    std::vector<int> seq((size_t)m, -1);
    std::vector<int> logit_row((size_t)m, -1);
    std::vector<const float *> rowptr((size_t)m, nullptr);
    int total_rows = 0;
    for (int i = 0; i < m; i++) {
      if (active[(size_t)i].state_seq >= 0) {
        // 状态缓存命中：KV 与 logits 都沿用上一轮，零 decode
        seq[(size_t)i] = active[(size_t)i].state_seq;
        rowptr[(size_t)i] = active[(size_t)i].state_logits->data();
        continue;
      }
      seq[(size_t)i] = s.AllocSeq();
      if (active[(size_t)i].parent_seq >= 0)
        total_rows += 1;
      else
        total_rows += prefix_len + (int)active[(size_t)i].tseq.size();
    }
    llama_batch b = llama_batch_init(total_rows > 0 ? total_rows : 1, 0, 1);
    b.n_tokens = 0;
    int row = 0;
    int dbg_cached_now = 0;
    for (int i = 0; i < m; i++)
      if (active[(size_t)i].state_seq >= 0) {
        dbg_cached_now++;
        dbg_hits++;
      }
    dbg_rows += total_rows;
    beam_log("beam: pos=%d m=%d cached=%d rows=%d", pos, m, dbg_cached_now,
             total_rows);
    if (total_rows > 0) {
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
      b.n_tokens = row;
      if (llama_decode(s.ctx, b) != 0) {
        beam_log("beam: decode failed pos=%d m=%d rows=%d max_seq=%d reused=%d",
                 pos, m, row, s.max_seq, (int)reused);
        llama_batch_free(b);
        return false;
      }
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
      if (!cids.empty()) {
        for (int i = 0; i < m; i++) {
          const float *lg = logits_of(i);
          if (!lg) continue;
          double best = -INFINITY;
          for (uint32_t t : cids)
            best = (std::max)(best, (double)(lg[t] - kLogZ));
          double se = 0.0;
          for (uint32_t t : cids) se += std::exp((double)(lg[t] - kLogZ) - best);
          double lse = best + std::log((std::max)(se, 1e-12));
          double cl = (std::max)(-9.5, (std::min)(0.0, lse));
          active[(size_t)i].lm += 1.05 * cl;
        }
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
        // τ 标定日志（RIME_LLM_BEAM_DBG=1）：逐 token 边界置信与文本。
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
      out->ok = !out->sentences.empty();
      out->ms = std::chrono::duration<double, std::milli>(
                    std::chrono::steady_clock::now() - t_start)
                    .count();
      cache.valid = true;
      cache.code = code;
      cache.ctx = ctx;
      cache.beam = s.beam;
      cache.out = std::move(next_out);
      cache.states = std::move(new_states);
      cache.pos_hyps = std::move(pos_hyps);
      s.PruneSeqs(cache.out, cache.states);
      char dbuf[96] = {0};
      {
        int w = 0;
        for (size_t j = 0; j < top.pdelta.size() && j < 5 && w < 90; j++)
          w += snprintf(dbuf + w, sizeof(dbuf) - (size_t)w, "%s%.2f",
                        j ? "," : "", top.pdelta[j]);
      }
      char tbuf[160] = {0};
      {
        int w = 0;
        for (size_t j = 0; j < top.tseq.size() && w < 150; j++)
          w += snprintf(tbuf + w, sizeof(tbuf) - (size_t)w, "%s%u",
                        j ? "," : "", top.tseq[j]);
      }
      beam_log("beam: code='%s' n=%d used_ext=%d sents=%zu top='%s' conf=%d/%d "
               "pfx='%s' pfull=%.3f lm=%.4f chan=%.4f t=[%s] rows=%d hits=%d "
               "miss=%d delta=[%s] %.1fms",
               code.c_str(), n, (int)used_external, out->sentences.size(),
               out->sentences.empty() ? "" : out->sentences[0].text.c_str(),
               conf_steps, out->n_tokens, out->prefix.c_str(), p_full, top.lm,
               top.chan, tbuf, dbg_rows, dbg_hits, dbg_miss, dbuf, out->ms);
      return true;
    }

    // 扩展
    for (int i = 0; i < m; i++) {
      const float *lg = logits_of(i);
      if (!lg) continue;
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
        h.parent_seq = seq[(size_t)i];
        h.pending = e.tid;
        h.ntok = active[(size_t)i].ntok + 1;
        h.lm = active[(size_t)i].lm + step_lp;
        h.chan = active[(size_t)i].chan + e.chan;
        h.best_path_total = h.lm + h.chan;
        h.src_pos = pos;
        buckets[(size_t)e.end].push_back(std::move(h));
      }
    }
  }
  beam_log("beam: no final bucket code='%s' n=%d start=%d", code.c_str(), n,
           start_pos);
  return false;
}

}  // namespace rime_llm_beam
