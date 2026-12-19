// llm_dict_lex.cc — 方案词典自动读音推导（见 llm_dict_lex.h）。
#include "llm_dict_lex.h"

#include <windows.h>
#include <sys/stat.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <unordered_map>
#include <unordered_set>

#include "llm_t2s_table.h"

namespace rime_llm_dict_lex {

namespace {

// 音节序列上限：与 beam 的 kMaxDepth 对齐（更深的读音永不可达，直接裁掉
// 省 trie）。
constexpr size_t kMaxSyls = 5;
// 逐字候选读音上限（权重降序）。
constexpr size_t kCharCap = 4;
// 每 token 读音条目上限（权重乘积降序）。
constexpr size_t kTokenCap = 8;
// 组合枚举保险丝。
constexpr size_t kComboCap = 4096;
// 词面归一化变体上限（T2S 多对一：单字最多几个简候选；实测方言词典
// 词面变体 max=4，8 是保险丝）。
constexpr size_t kWordVarCap = 8;

bool tone_digit_tail(const std::string &c) {
  return !c.empty() && c.back() >= '1' && c.back() <= '5';
}

std::string strip_tone(const std::string &c) {
  return tone_digit_tail(c) ? c.substr(0, c.size() - 1) : c;
}

// 剥调（1-6；粤拼有 6 个调）——只用于「码形是否普通话」判定，不用于
// 投影过滤（后者仍按 terra 的 1-5 约定）。
std::string strip_tone6(const std::string &c) {
  if (!c.empty() && c.back() >= '1' && c.back() <= '6')
    return c.substr(0, c.size() - 1);
  return c;
}

// 字母码判定（音节连写/空格分隔兼容）：一段或多段 [a-z]+，每段后可选
// 1 位调号 [1-5]，段间允许空格。zhong1guo2 / bo4 hua4 / ni3 / zhong /
// 形码 udtg 都算；含其它符号不算。
bool alpha_code(const std::string &c) {
  size_t i = 0;
  bool seg = false;
  while (i < c.size()) {
    if (c[i] == ' ') {
      i++;
      continue;
    }
    size_t s = i;
    while (i < c.size() && c[i] >= 'a' && c[i] <= 'z') i++;
    if (i == s) return false;
    seg = true;
    if (i < c.size() && c[i] >= '1' && c[i] <= '5') i++;
  }
  return seg;
}

// 带调判定：串内出现段尾调号（zhong1guo2 / ni3）。
bool toned_code(const std::string &c) {
  for (size_t i = 1; i < c.size(); i++)
    if (c[i] >= '1' && c[i] <= '5' && c[i - 1] >= 'a' && c[i - 1] <= 'z')
      return true;
  return false;
}

// token 表面 = 纯 CJK（非空、字节 3 的倍数、逐字 3 字节 UTF-8 lead）。
bool pure_cjk(const std::string &t) {
  if (t.empty() || t.size() % 3) return false;
  for (size_t i = 0; i < t.size(); i += 3)
    if (((unsigned char)t[i] & 0xE0) != 0xE0) return false;
  return true;
}

std::vector<std::string> split_chars(const std::string &t) {
  std::vector<std::string> out;
  out.reserve(t.size() / 3);
  for (size_t i = 0; i + 2 < t.size(); i += 3)
    out.emplace_back(t, i, 3);
  return out;
}

bool read_file(const std::string &path, std::string *out) {
  FILE *f = fopen(path.c_str(), "rb");
  if (!f) return false;
  fseek(f, 0, SEEK_END);
  long n = ftell(f);
  if (n < 0) {
    fclose(f);
    return false;
  }
  fseek(f, 0, SEEK_SET);
  out->resize((size_t)n);
  size_t got = n ? fread(&(*out)[0], 1, (size_t)n, f) : 0;
  fclose(f);
  return got == (size_t)n;
}

bool stat_file(const std::string &path, unsigned long long *mtime,
               unsigned long long *size) {
  struct __stat64 st;
  if (_stat64(path.c_str(), &st) != 0) return false;
  *mtime = (unsigned long long)st.st_mtime;
  *size = (unsigned long long)st.st_size;
  return true;
}

// ── 繁→简归一化桥（llm_t2s_table.h：繁字 \t 简1 简2 …，懒解析一次）──
// 2026-12-08：方向从「token 简→繁展开」改为「词典繁→简归一化」——Chime
// token 是简体，把词典（字 + 词）拉到同一空间做等值匹配。多对一在解析期
// 合并（同形不同码全部保留），词级命中因此从「token 字面恰好是繁体词条」
// 扩展到全部简体词面；对简体词典是恒等变换（零行为变化）。
const std::unordered_map<std::string, std::vector<std::string>> &t2s_table() {
  static const auto m = [] {
    std::unordered_map<std::string, std::vector<std::string>> mm;
    for (int ci = 0; ci < kRimeLlmT2SChunkCount; ci++) {
      const char *p = kRimeLlmT2SChunks[ci];
      while (*p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        const char *tab = (const char *)memchr(p, '\t', len);
        if (tab) {
          std::string trad(p, (size_t)(tab - p));
          std::string rest(tab + 1, len - (size_t)(tab - p) - 1);
          std::vector<std::string> vs;
          size_t i = 0;
          while (i < rest.size()) {
            size_t j = rest.find(' ', i);
            if (j == std::string::npos) j = rest.size();
            if (j > i) vs.emplace_back(rest, i, j - i);
            i = j + 1;
          }
          if (!vs.empty()) mm.emplace(std::move(trad), std::move(vs));
        }
        if (!nl) break;
        p = nl + 1;
      }
    }
    return mm;
  }();
  return m;
}

// 单字简候选；无映射 = nullptr（调用方按原字处理）。
const std::vector<std::string> *simp_of(const std::string &ch) {
  const auto &tab = t2s_table();
  auto it = tab.find(ch);
  return it == tab.end() ? nullptr : &it->second;
}

// 词面归一化变体：逐字取简候选、笛卡尔积，主映射在前，上限 kWordVarCap。
// 简体词 = 单变体且等于原词（恒等路径，零额外开销）。
void simp_variants(const std::string &text, std::vector<std::string> *out) {
  out->assign(1, std::string());
  for (size_t i = 0; i + 2 < text.size(); i += 3) {
    const std::string ch(text, i, 3);
    const std::vector<std::string> *vs = simp_of(ch);
    std::vector<std::string> next;
    next.reserve(out->size() * (vs ? vs->size() : 1));
    for (const auto &p : *out) {
      if (!vs) {
        next.push_back(p + ch);
        continue;
      }
      for (const auto &v : *vs) next.push_back(p + v);
    }
    if (next.size() > kWordVarCap) next.resize(kWordVarCap);
    out->swap(next);
  }
}

// 表内容指纹（FNV-1a 32）：缓存键的一部分——表变（新 dll）自动失效旧缓存，
// 不需要手工删 beam_lex.bin。
uint32_t t2s_hash() {
  static const uint32_t h = [] {
    uint32_t v = 2166136261u;
    for (int ci = 0; ci < kRimeLlmT2SChunkCount; ci++)
      for (const char *p = kRimeLlmT2SChunks[ci]; *p; p++)
        v = (v ^ (uint32_t)(unsigned char)*p) * 16777619u;
    return v;
  }();
  return h;
}

// ── 词典解析 ──
struct DictReading {
  std::string code;
  double weight = 1.0;
};

struct DictData {
  // 字（单 CJK 字）与词（多字词条）→ 读音列表（权重降序、同码去重）。
  std::unordered_map<std::string, std::vector<DictReading>> chars, words;
  bool alpha_codes = false;      // 码形以字母段（连写兼容）为主
  double toned_frac = 0.0;       // 带调数字尾码占比（带调方案判据）
  // 跨文件累计（import_tables 分卷合并后重算联合占比；parse_dict 逐文件累加）
  size_t total_codes = 0, alpha_cnt = 0, toned_cnt = 0;
};

void sort_dedupe(std::vector<DictReading> *v) {
  std::stable_sort(v->begin(), v->end(),
                   [](const DictReading &a, const DictReading &b) {
                     return a.weight > b.weight;
                   });
  size_t w = 0;
  for (size_t i = 0; i < v->size(); i++) {
    if (w && (*v)[i].code == (*v)[w - 1].code) continue;  // 保最大权重
    (*v)[w++] = (*v)[i];
  }
  v->resize(w);
}

// 词典码是否「普通话音节形」（2026-12-08）：抽样单字桶码，剥调 1-6 后
// 音节 ∈ 编译期基准音节集的比例 ≥90%。terra/地球拼音 → true；
// 粤拼（aa/eo/oe/ng-/-p/-t/-k 等）→ false。用于两条保护：
//   ① 带调类别表（design_toned）只给普通话音节形的方案用；
//   ② 基准投影过滤（无调投影 ∈ Chime 读音集）只对普通话类启用。
// 不做方言特调——判据只看码形是否落在编译期音节集里。
bool codes_look_mandarin(const DictData &d,
                         const std::unordered_set<std::string> &base_syls) {
  if (base_syls.empty()) return false;
  size_t n = 0, ok = 0;
  for (const auto &kv : d.chars) {
    for (const auto &r : kv.second) {
      size_t i = 0;
      while (i < r.code.size()) {
        size_t j = r.code.find(' ', i);
        if (j == std::string::npos) j = r.code.size();
        std::string syl = strip_tone6(r.code.substr(i, j - i));
        if (!syl.empty()) {
          n++;
          if (base_syls.count(syl)) ok++;
        }
        i = j + 1;
      }
      if (n >= 300) break;
    }
    if (n >= 300) break;
  }
  return n > 0 && ok * 10 >= n * 9;
}

bool parse_dict(const std::string &path, DictData *d, bool t2s) {
  std::string data;
  if (!read_file(path, &data)) return false;
  size_t pos = 0;
  if (data.compare(0, 3, "\xEF\xBB\xBF") == 0) pos = 3;
  // 条目段 = YAML 前言结束行「...」之后（无该标记 = 不是可解析的词典
  // 源）。行尾 CRLF/LF 都兼容（terra = CRLF）。
  size_t marker = data.find("\n...\r\n", pos);
  if (marker == std::string::npos) marker = data.find("\n...\n", pos);
  if (marker == std::string::npos) return false;
  size_t cur = marker + (data.compare(marker, 6, "\n...\r\n") == 0 ? 6 : 5);

  // 头部 columns: 列表（2026-12-05）：[- text, - code, - weight] 重排字段
  // 语义。两列词典（雾凇 tencent 卷 = columns: [text, weight]，编译期自动
  // 注音）没有码列——码缺失行整行跳过（权重串当码会污染占比与读音桶）。
  int idx_text = 0, idx_code = 1, idx_weight = 2;
  bool has_code_col = true;  // 头部未声明 columns = 默认三列（text/code/weight）
  {
    bool in_cols = false;
    bool cols_declared = false;
    int ci = 0;
    size_t h = pos;
    while (h < (size_t)marker) {
      size_t eol = data.find('\n', h);
      if (eol == std::string::npos || eol > (size_t)marker) eol = marker;
      std::string hl = data.substr(h, eol - h);
      h = eol + 1;
      if (!hl.empty() && hl.back() == '\r') hl.pop_back();
      size_t b = hl.find_first_not_of(" \t");
      if (b == std::string::npos) continue;
      size_t e = hl.find_last_not_of(" \t");
      std::string t = hl.substr(b, e - b + 1);
      if (!in_cols) {
        if (t.compare(0, 8, "columns:") == 0) {
          in_cols = true;
          ci = 0;
          cols_declared = true;
          has_code_col = false;  // 声明了 columns：默认无码列，见到 code 才有
        }
        continue;
      }
      if (!t.empty() && t[0] == '-') {
        std::string name = t.substr(1);
        size_t hc = name.find('#');
        if (hc != std::string::npos) name = name.substr(0, hc);
        size_t b2 = name.find_first_not_of(" \t");
        if (b2 != std::string::npos) {
          size_t e2 = name.find_last_not_of(" \t\r");
          std::string nm = name.substr(b2, e2 - b2 + 1);
          if (nm == "text")
            idx_text = ci;
          else if (nm == "code") {
            idx_code = ci;
            has_code_col = true;
          } else if (nm == "weight")
            idx_weight = ci;
          ci++;
        }
      } else {
        in_cols = false;
      }
    }
  }

  std::string line;
  while (cur < data.size()) {
    size_t eol = data.find('\n', cur);
    if (eol == std::string::npos) eol = data.size();
    line.assign(data, cur, eol - cur);
    cur = eol + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty() || line[0] == '#') continue;
    if (!has_code_col) continue;  // 两列自动注音卷：无码可用，整卷不参与推导
    // 按 columns 语义取字段（默认 text/code/weight）
    std::string fields[4];
    int nf = 0;
    {
      size_t s2 = 0;
      while (nf < 4) {
        size_t tb = line.find('\t', s2);
        if (tb == std::string::npos) {
          fields[nf++] = line.substr(s2);
          break;
        }
        fields[nf++] = line.substr(s2, tb - s2);
        s2 = tb + 1;
      }
    }
    if (nf <= idx_code) continue;  // 无码列（tencent 类自动注音卷）→ 跳过
    std::string text = idx_text < nf ? fields[idx_text] : "";
    std::string code = fields[idx_code];
    double weight = 1.0;
    if (nf > idx_weight && !fields[idx_weight].empty()) {
      std::string w = fields[idx_weight];
      if (!w.empty() && w.back() == '%') w.pop_back();  // terra: 「97%」
      weight = atof(w.c_str());
      if (weight <= 0) weight = 1.0;
    }
    if (text.empty() || code.empty()) continue;

    d->total_codes++;
    if (alpha_code(code)) d->alpha_cnt++;
    if (toned_code(code)) d->toned_cnt++;

    DictReading rd;
    rd.code = code;
    rd.weight = weight;
    // 2026-12-08：词典侧繁→简归一化。单字/多字都按简变体建键（简体词 =
    // 恒等单键）；同形多源（多个繁体词条 → 同一简体词面）在桶里合并，
    // 码形全部保留——多对一由输入码 + LM 在 beam 里消歧，推导期不裁决。
    std::vector<std::string> keys;
    if (t2s) simp_variants(text, &keys);
    if (keys.empty()) keys.push_back(text);
    const bool one_char =
        text.size() == 3 && ((unsigned char)text[0] & 0xE0) == 0xE0;
    for (auto &k : keys) {
      DictReading copy = rd;
      if (one_char)
        d->chars[k].push_back(std::move(copy));
      else if (text.size() > 3)
        d->words[k].push_back(std::move(copy));
    }
  }
  for (auto &kv : d->chars) sort_dedupe(&kv.second);
  for (auto &kv : d->words) sort_dedupe(&kv.second);
  d->alpha_codes =
      d->total_codes > 0 && d->alpha_cnt * 10 >= d->total_codes * 9;
  d->toned_frac = d->total_codes > 0
                      ? (double)d->toned_cnt / (double)d->total_codes
                      : 0.0;
  // 桶空与否不在本函数判（tencent 类两列卷合法为空；汇总判空在 Derive
  // 的 imports 合并之后统一做）
  return true;
}

// 主词典 YAML 头部的 import_tables 分卷列表（雾凇 rime_ice.dict.yaml 形态：
// 头部 config 区「import_tables:」下「  - cn_dicts/8105」逐行；# 注释行
// 跳过；其它顶层键 = 列表结束。「...」行 = 头部区结束）。
std::vector<std::string> header_imports(const std::string &data) {
  std::vector<std::string> out;
  bool in_list = false;
  size_t cur = 0;
  if (data.compare(0, 3, "\xEF\xBB\xBF") == 0) cur = 3;
  while (cur < data.size()) {
    size_t eol = data.find('\n', cur);
    if (eol == std::string::npos) eol = data.size();
    std::string line;
    line.assign(data, cur, eol - cur);
    cur = eol + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line == "...") break;
    size_t b = line.find_first_not_of(" \t");
    if (b == std::string::npos) continue;
    size_t e = line.find_last_not_of(" \t");
    std::string t = line.substr(b, e - b + 1);
    if (!t.empty() && t[0] == '#') continue;
    if (!in_list) {
      if (t.compare(0, 14, "import_tables:") == 0) in_list = true;
      continue;
    }
    if (!t.empty() && t[0] == '-') {
      std::string name = t.substr(1);
      // 行内注释剥离（雾凇：「  - cn_dicts/8105     # 字表」）
      size_t hc = name.find('#');
      if (hc != std::string::npos) name = name.substr(0, hc);
      size_t b2 = name.find_first_not_of(" \t");
      if (b2 == std::string::npos) continue;
      size_t e2 = name.find_last_not_of(" \t\r");
      name = name.substr(b2, e2 - b2 + 1);
      if (!name.empty()) out.push_back(name);
    } else {
      in_list = false;
    }
  }
  return out;
}

// 分卷 DictData 合并：桶追加 + 重排序去重，计数累计（联合占比由调用方重算）。
void merge_dict_data(DictData *dst, DictData *src) {
  for (auto &kv : src->chars) {
    auto &v = dst->chars[kv.first];
    v.insert(v.end(), kv.second.begin(), kv.second.end());
    sort_dedupe(&v);
  }
  for (auto &kv : src->words) {
    auto &v = dst->words[kv.first];
    v.insert(v.end(), kv.second.begin(), kv.second.end());
    sort_dedupe(&v);
  }
  dst->total_codes += src->total_codes;
  dst->alpha_cnt += src->alpha_cnt;
  dst->toned_cnt += src->toned_cnt;
}

// 字读音（直接命中 + 简→繁桥变体读音**并集**——简体字在词典里可能只有
// 罕见读（体=bèn），常用读挂在繁体词条（體=ti）；带 memo、每字 ≤4 条）。
using CharMemo =
    std::unordered_map<std::string, std::vector<DictReading>>;

const std::vector<DictReading> *char_read(const DictData &d,
                                          const std::string &ch,
                                          CharMemo *memo, bool t2s) {
  auto it = memo->find(ch);
  if (it != memo->end()) return it->second.empty() ? nullptr : &it->second;
  std::vector<DictReading> v;
  // t2s：词典已按简变体归一化；token 侧可能带繁字 → 取该字全部简候选并集。
  // 形码（t2s=false）：只查原字（码由字形派生）。
  if (t2s) {
    const std::vector<std::string> *vs = simp_of(ch);
    if (vs) {
      for (const auto &s : *vs) {
        auto dit = d.chars.find(s);
        if (dit != d.chars.end())
          v.insert(v.end(), dit->second.begin(), dit->second.end());
      }
    }
  }
  // 原字直查兜底（无 T2S 映射的字/方言字；映射含自身时与上面去重）。
  auto direct = d.chars.find(ch);
  if (direct != d.chars.end())
    v.insert(v.end(), direct->second.begin(), direct->second.end());
  sort_dedupe(&v);  // 权重降序、同码去重
  if (v.size() > kCharCap) v.resize(kCharCap);
  bool empty = v.empty();
  memo->emplace(ch, std::move(v));
  return empty ? nullptr : &(*memo)[ch];
}

// 词条码 → 逐字音节切分（**调用方先剥空格**；按每字读音 DP 回溯）。
bool split_word_code(const DictData &d, CharMemo *memo,
                     const std::string &code,
                     const std::vector<std::string> &chars, size_t ci,
                     size_t pos, std::vector<std::string> *out, bool t2s) {
  if (ci == chars.size()) return pos == code.size();
  const std::vector<DictReading> *rs = char_read(d, chars[ci], memo, t2s);
  if (!rs) return false;
  for (const auto &r : *rs) {
    if (pos + r.code.size() <= code.size() &&
        code.compare(pos, r.code.size(), r.code) == 0) {
      out->push_back(r.code);
      if (split_word_code(d, memo, code, chars, ci + 1,
                          pos + r.code.size(), out, t2s))
        return true;
      out->pop_back();
    }
  }
  return false;
}

// 2026-12-08 先验查表（与源码版同构）：单字 token → C（字+读音），多字
// token → W（词+码）。词级优先由键的构造保证——多字 token 只查 W（词表
// 未收录 = 0，不叠字级，避免 补给 jǐ / 增长 zhǎng 被字级低频先验误伤）。
float PriorForEntry(const PriorTable &pt, const std::string &text,
                    const std::vector<std::string> &syls) {
  if (!pt.loaded || text.empty()) return 0.0f;
  if (text.size() == 3 && ((unsigned char)text[0] & 0xE0) == 0xE0) {
    if (syls.size() != 1) return 0.0f;
    auto it = pt.chars.find(text + "\t" + syls[0]);
    return it == pt.chars.end() ? 0.0f : it->second;
  }
  if (text.size() > 3) {
    std::string code;
    for (const auto &s : syls) {
      if (!code.empty()) code.push_back(' ');
      code += s;
    }
    float p = 0.0f;
    auto it = pt.words.find(text + "\t" + code);
    if (it != pt.words.end()) p += it->second;
    auto bit = pt.boosts.find(text);
    if (bit != pt.boosts.end()) p += bit->second;
    return p;
  }
  return 0.0f;
}

}  // namespace

// ── 先验表（2026-12-08，sentence_bias.tsv；与源码版同构）──
// C\t字\t读音\tlogP；W\t词\t码\tlogP；B\t词面\t正分；N\t文本\t惩罚（停发）；
// R\t非规范形\t规范形（等长替换——不等长跳过）。
bool LoadPriorTable(const std::string &path, PriorTable *out) {
  if (!out) return false;
  *out = PriorTable();
  std::string data;
  if (!read_file(path, &data)) return false;
  size_t pos = 0;
  if (data.compare(0, 3, "\xEF\xBB\xBF") == 0) pos = 3;
  while (pos < data.size()) {
    size_t eol = data.find('\n', pos);
    if (eol == std::string::npos) eol = data.size();
    std::string line = data.substr(pos, eol - pos);
    pos = eol + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty() || line[0] == '#') continue;
    std::string f[4];
    int nf = 0;
    size_t s2 = 0;
    while (nf < 4) {
      size_t tb = line.find('\t', s2);
      if (tb == std::string::npos) {
        f[nf++] = line.substr(s2);
        break;
      }
      f[nf++] = line.substr(s2, tb - s2);
      s2 = tb + 1;
    }
    if (nf < 3 || f[0].empty()) continue;
    if (f[0] == "C" && nf >= 4)
      out->chars[f[1] + "\t" + f[2]] = (float)atof(f[3].c_str());
    else if (f[0] == "W" && nf >= 4)
      out->words[f[1] + "\t" + f[2]] = (float)atof(f[3].c_str());
    else if (f[0] == "B" && nf >= 3)
      out->boosts[f[1]] = (float)atof(f[2].c_str());
    else if (f[0] == "R" && nf >= 3 && !f[1].empty() && !f[2].empty() &&
             f[1].size() == f[2].size())
      out->rewrites.emplace_back(f[1], f[2]);
  }
  out->loaded = true;
  return true;
}

// ── 异形词/词形转换表（2026-12-08，sentence_rewrites.tsv，用户可编辑）──
// 每行 `非规范形<TAB>规范形`（兼容生成件三列 `R\t非\t规`），# 注释；等长
// （UTF-8 字节）替换，不等长/空行跳过。文件缺失 = false（按空表处理）。
bool LoadRewriteTable(const std::string &path,
                      std::vector<std::pair<std::string, std::string>> *out) {
  if (!out) return false;
  out->clear();
  std::string data;
  if (!read_file(path, &data)) return false;
  size_t pos = 0;
  if (data.compare(0, 3, "\xEF\xBB\xBF") == 0) pos = 3;
  while (pos < data.size()) {
    size_t eol = data.find('\n', pos);
    if (eol == std::string::npos) eol = data.size();
    std::string line = data.substr(pos, eol - pos);
    pos = eol + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty() || line[0] == '#') continue;
    size_t tb = line.find('\t');
    if (tb == std::string::npos || tb == 0 || tb + 1 >= line.size()) continue;
    std::string from = line.substr(0, tb);
    std::string to = line.substr(tb + 1);
    if (from == "R") {  // 兼容生成件三列 R 行
      size_t t2 = to.find('\t');
      if (t2 != std::string::npos) {
        from = to.substr(0, t2);
        to = to.substr(t2 + 1);
      }
    }
    if (from.empty() || to.empty() || from == to) continue;
    if (from.size() != to.size()) continue;  // 等长（UTF-8 字节）替换
    out->emplace_back(std::move(from), std::move(to));
  }
  return true;
}

bool Derive(const std::string &dict_path, const std::string &prior_path,
            const PriorTable &prior,
            const std::vector<std::string> &tok_text,
            const std::vector<std::vector<std::vector<std::string>>> &base,
            LexResult *out, bool t2s,
            const rime_llm_algebra::Projection *alg) {
  if (!out) return false;
  *out = LexResult();
  out->dict_path = dict_path;
  out->t2s = t2s;
  out->n_vocab = (unsigned int)tok_text.size();
  // 先验表签名（缓存键）：文件不存在 → 0/0（后来出现会改变签名）。
  out->prior_path = prior_path;
  if (!prior_path.empty())
    stat_file(prior_path, &out->prior_mtime, &out->prior_size);
  if (!stat_file(dict_path, &out->dict_mtime, &out->dict_size)) return false;
  const auto t0 = std::chrono::steady_clock::now();

  DictData d;
  // 主 dict 先解析（雾凇类主文件 TSV 段只有 ASCII 字母桥——不进字/词桶
  // = parse_dict 返回 false；有 import_tables 时不能在此返回，先解卷再判空）
  bool main_ok = parse_dict(dict_path, &d, t2s);
  // import_tables 分卷（2026-12-05，雾凇类：词条在主 dict 引用的卷文件
  // 里）。相对主 dict 所在目录解析；缺 .dict.yaml 后缀自动补；任一卷
  // 缺失/不可解析 → 推导失败保持编译期表（部分词表推导会给出错误读音，
  // 宁缺毋滥）。卷数保险丝 16。
  bool has_imports = false;
  {
    std::string data;
    if (read_file(dict_path, &data)) {
      for (const auto &imp : header_imports(data)) {
        has_imports = true;
        if (out->vols.size() >= 16) return false;
        size_t slash = dict_path.find_last_of("\\/");
        std::string dir =
            slash == std::string::npos ? "" : dict_path.substr(0, slash + 1);
        std::string vol = dir + imp;
        if (vol.size() < 10 ||
            vol.compare(vol.size() - 10, 10, ".dict.yaml") != 0)
          vol += ".dict.yaml";
        DictData vd;
        if (!parse_dict(vol, &vd, t2s)) return false;
        merge_dict_data(&d, &vd);
        unsigned long long vm = 0, vs = 0;
        stat_file(vol, &vm, &vs);
        out->vols.push_back({vol, vm, vs});
      }
    }
  }
  if (!main_ok && !has_imports) return false;
  if (d.chars.empty() && d.words.empty()) return false;
  // 分卷合并后重算联合占比（parse_dict 写的是末文件口径，此处覆盖为并集）
  d.alpha_codes = d.total_codes > 0 && d.alpha_cnt * 10 >= d.total_codes * 9;
  d.toned_frac = d.total_codes > 0
                     ? (double)d.toned_cnt / (double)d.total_codes
                     : 0.0;
  out->alpha_codes = d.alpha_codes;
  out->toned_frac = d.toned_frac;

  // 编译期音节基集（推导音节相对它的未知占比 = 形码/异体系判据）。
  std::unordered_set<std::string> base_syls;
  for (size_t tid = 0; tid < base.size(); tid++)
    for (const auto &reading : base[tid])
      for (const auto &syl : reading) base_syls.insert(syl);
  // 带调 + 普通话形 才启用基准投影过滤（组合的无调投影 ∈ Chime 读音集）；
  // 无调（luna）/形码/异体系（粤拼等）不可投影，按权重 cap。
  const bool mandarin_like = d.alpha_codes &&
                             codes_look_mandarin(d, base_syls);
  const bool project_filter = mandarin_like && d.toned_frac >= 0.5;
  std::unordered_map<int, std::unordered_set<std::string>> base_set;
  if (project_filter) {
    for (size_t tid = 0; tid < base.size(); tid++) {
      for (const auto &reading : base[tid]) {
        std::string proj;
        for (const auto &syl : reading) {
          if (!proj.empty()) proj.push_back(' ');
          proj += strip_tone(syl);
        }
        base_set[(int)tid].insert(std::move(proj));
      }
    }
  }

  CharMemo memo;
  std::unordered_set<std::string> derived_syls;  // 推导音节全集（异体系判据）
  std::vector<std::string> chars;
  std::vector<const std::vector<DictReading> *> per_char;
  for (int tid = 0; tid < (int)tok_text.size(); tid++) {
    const std::string &t = tok_text[(size_t)tid];
    if (!pure_cjk(t)) continue;
    out->cjk_tokens++;
    chars = split_chars(t);
    if (chars.empty() || chars.size() > kMaxSyls) continue;

    // ① 词级读音（优先；词码连写/空格分隔均可，先剥空格再按每字
    // 读音切分成音节序列）。2026-12-08：token 侧也做繁→简归一化后查
    // 词桶（词典已归一化）——覆盖面从「字面繁体 token」扩到全部简体
    // 词面；同一词面的多源码形全部取（权重降序、同码去重），kTokenCap
    // 为条数保险（实测方言词典同形多源 max=4 码，cap 不触发）。
    std::vector<std::vector<std::string>> readings;
    bool from_word = false;
    std::vector<std::string> wkeys;
    if (t2s) simp_variants(t, &wkeys);
    if (wkeys.empty()) wkeys.push_back(t);
    std::vector<const DictReading *> wc;
    for (const auto &k : wkeys) {
      auto wit = d.words.find(k);
      if (wit == d.words.end()) continue;
      for (const auto &r : wit->second) wc.push_back(&r);
    }
    if (!wc.empty()) {
      std::stable_sort(wc.begin(), wc.end(),
                       [](const DictReading *a, const DictReading *b) {
                         return a->weight > b->weight;
                       });
      std::unordered_set<std::string> seen_code;
      std::unordered_set<std::string> seen;
      for (const DictReading *pr : wc) {
        if (readings.size() >= kTokenCap) break;
        if (!seen_code.insert(pr->code).second) continue;  // 多源同码去重
        std::vector<std::string> seq;
        bool ok = false;
        // 带空格且段数 == 字数：直接按段取音节（不依赖单字桶；方言词典
        // 常见「词条有、单字缺」，DP 会整条失败）。
        size_t nseg = 1;
        for (char c : pr->code)
          if (c == ' ') nseg++;
        if (pr->code.find(' ') != std::string::npos &&
            nseg == chars.size()) {
          size_t i = 0;
          while (i <= pr->code.size()) {
            size_t j = pr->code.find(' ', i);
            if (j == std::string::npos) j = pr->code.size();
            if (j > i) seq.push_back(pr->code.substr(i, j - i));
            i = j + 1;
          }
          ok = seq.size() == chars.size();
          if (!ok) seq.clear();
        }
        if (!ok) {
          std::string code_flat;
          code_flat.reserve(pr->code.size());
          for (char c : pr->code)
            if (c != ' ') code_flat.push_back(c);
          ok = split_word_code(d, &memo, code_flat, chars, 0, 0, &seq, t2s);
        }
        if (ok) {
          std::string key;
          for (const auto &s : seq) {
            if (!key.empty()) key.push_back(' ');
            key += s;
          }
          if (seen.insert(std::move(key)).second) {
            readings.push_back(std::move(seq));
            from_word = true;
          }
        }
      }
    }

    // ② 逐字组合（权重乘积降序；拼音形按基准投影过滤）。
    if (readings.empty()) {
      per_char.clear();
      bool miss = false;
      for (const auto &ch : chars) {
        const std::vector<DictReading> *rs = char_read(d, ch, &memo, t2s);
        if (!rs) {
          miss = true;
          break;
        }
        per_char.push_back(rs);
      }
      if (!miss) {
        struct Combo {
          std::vector<std::string> syls;
          double w;
        };
        std::vector<Combo> combos;
        std::vector<std::string> cur_syls;
        // 深度优先枚举（每字 ≤kCharCap 条；总量保险丝 kComboCap）。
        std::function<void(size_t, double)> walk = [&](size_t ci, double w) {
          if (combos.size() >= kComboCap) return;
          if (ci == per_char.size()) {
            if (cur_syls.size() <= kMaxSyls)
              combos.push_back({cur_syls, w});
            return;
          }
          for (const auto &r : *per_char[ci]) {
            cur_syls.push_back(r.code);
            walk(ci + 1, w * r.weight);
            cur_syls.pop_back();
          }
        };
        walk(0, 1.0);
        if (project_filter) {
          auto bs = base_set.find(tid);
          if (bs != base_set.end()) {
            size_t w = 0;
            for (size_t i = 0; i < combos.size(); i++) {
              std::string proj;
              for (const auto &syl : combos[i].syls) {
                if (!proj.empty()) proj.push_back(' ');
                proj += strip_tone(syl);
              }
              if (bs->second.count(proj)) {
                out->base_filtered++;
                combos[w++] = combos[i];
              }
            }
            combos.resize(w);
          }
        }
        std::stable_sort(combos.begin(), combos.end(),
                         [](const Combo &a, const Combo &b) {
                           return a.w > b.w;
                         });
        for (size_t i = 0;
             i < combos.size() && readings.size() < kTokenCap; i++)
          readings.push_back(std::move(combos[i].syls));
      }
    }

    if (readings.empty()) continue;
    out->covered++;
    if (from_word) out->word_hits++;
    for (auto &seq : readings) {
      for (const auto &syl : seq) derived_syls.insert(syl);
      // 2026-12-08 读音先验（sentence_bias.tsv）：单字用字+读音，多字用
      // 词+空格码；词级优先，未收录 = 0（不叠字级）。
      const std::string &surface = tok_text[(size_t)tid];
      float p = PriorForEntry(prior, surface, seq);
      if (p != 0.0f) out->prior_hits++;
      rime_llm_beam::LexEntry e;
      e.tid = tid;
      e.syls = std::move(seq);
      e.prior = p;
      out->entries.push_back(std::move(e));
    }
  }
  // 推导音节相对编译期音节基集的未知占比：≈0 = 同体系（luna 类，保持
  // 编译期表）；显著 >0 = 带调/异体系/形码（需要换表）。
  if (!derived_syls.empty()) {
    size_t unknown = 0;
    for (const auto &syl : derived_syls)
      if (!base_syls.count(syl)) unknown++;
    out->unknown_syls_frac = (double)unknown / (double)derived_syls.size();
  }
  // 2026-12-19 方案 speller/algebra 投影：为出现的每个规范音节算「输入
  // 拼写 → 规范音节 + 类型」边（librime prism spelling→syllable 同源）。
  // 换表判据维持规范读音统计口径（need_canonical）；含改写型规则（xform/
  // xlit）的方案即使无调也投影（双拼类）。投影后拼写与规范读音全同 =
  // 无实际变化 → applied=false（保持旧行为）。
  if (alg && alg->loaded()) {
    out->algebra_hash = alg->hash();
    const bool need_canonical = !d.alpha_codes || d.toned_frac >= 0.01 ||
                                out->unknown_syls_frac >= 0.1;
    if (need_canonical || alg->has_conversion()) {
      std::unordered_set<std::string> uniq;
      for (const auto &e : out->entries)
        for (const auto &sy : e.syls) uniq.insert(sy);
      std::vector<rime_llm_beam::ProjEdge> pe;
      bool changed = false;
      auto beam_type = [](unsigned char t) -> uint8_t {
        if (t == 2) return 1;  // 简拼
        if (t == 1) return 2;  // 模糊
        return 0;
      };
      for (const auto &s : uniq) {
        std::vector<rime_llm_algebra::Spelling> vs;
        alg->Apply(s, &vs);
        for (const auto &sp : vs) {
          if (sp.str.empty()) continue;
          if (sp.str != s) changed = true;
          rime_llm_beam::ProjEdge e;
          e.spelling = sp.str;
          e.canonical = s;
          e.type = beam_type(sp.type);
          pe.push_back(std::move(e));
        }
      }
      if (changed && !pe.empty()) {
        out->proj_edges = std::move(pe);
        out->algebra_applied = true;
      }
    }
  }
  out->seconds = std::chrono::duration<double>(
                     std::chrono::steady_clock::now() - t0).count();
  return true;
}

// ── 缓存（纯二进制、逐字段序列化，无对齐歧义）──

namespace {

// v7 = 方案 speller/algebra 投影边表 + algebra 规则指纹（2026-12-19）；
// v6 = 先验表签名 + 每条目 prior（2026-12-08：sentence_bias.tsv 读音偏置）；
// v5 = t2s 开关（形码不做繁→简归一化）；v4 = 繁简归一化
//（头附 T2S 表内容指纹，FNV-1a 32——表变（新 dll）旧缓存自动失效）。
constexpr char kCacheMagic[12] = {'R', 'L', 'L', 'M', 'B', 'L',
                                  'E', 'X', 'v', '7', '\0', '\0'};

bool wr(FILE *f, const void *p, size_t n) { return fwrite(p, 1, n, f) == n; }
bool rd(FILE *f, void *p, size_t n) { return fread(p, 1, n, f) == n; }
template <typename T>
bool wr_num(FILE *f, T v) { return wr(f, &v, sizeof(v)); }
template <typename T>
bool rd_num(FILE *f, T *v) { return rd(f, v, sizeof(*v)); }

bool wr_str(FILE *f, const std::string &s) {
  if (!wr_num<uint32_t>(f, (uint32_t)s.size())) return false;
  return s.empty() || wr(f, s.data(), s.size());
}
bool rd_str(FILE *f, std::string *s) {
  uint32_t n = 0;
  if (!rd_num<uint32_t>(f, &n)) return false;
  s->resize(n);
  return n == 0 || rd(f, &(*s)[0], n);
}

}  // namespace

bool SaveCache(const std::string &cache_path, const LexResult &res) {
  FILE *f = fopen(cache_path.c_str(), "wb");
  if (!f) return false;
  bool ok = wr(f, kCacheMagic, sizeof(kCacheMagic)) &&
            wr_num<uint32_t>(f, t2s_hash()) &&
            wr_num<uint32_t>(f, res.algebra_hash) &&
            wr_num<uint8_t>(f, (uint8_t)(res.algebra_applied ? 1 : 0)) &&
            wr_num<uint32_t>(f, res.n_vocab) &&
            wr_num<uint32_t>(f, (uint32_t)res.entries.size()) &&
            wr_num<uint32_t>(f, (uint32_t)res.covered) &&
            wr_num<uint32_t>(f, (uint32_t)res.cjk_tokens) &&
            wr_num<uint32_t>(f, (uint32_t)res.word_hits) &&
            wr_num<uint32_t>(f, (uint32_t)res.base_filtered) &&
            wr_num<uint8_t>(f, (uint8_t)(res.alpha_codes ? 1 : 0)) &&
            wr_num<uint8_t>(f, (uint8_t)(res.t2s ? 1 : 0)) &&
            wr_num<uint8_t>(f, (uint8_t)0) &&
            wr_num<uint8_t>(f, (uint8_t)0) &&
            wr_num<double>(f, res.seconds) &&
            wr_num<double>(f, res.toned_frac) &&
            wr_num<double>(f, res.unknown_syls_frac) &&
            wr_num<uint64_t>(f, res.dict_mtime) &&
            wr_num<uint64_t>(f, res.dict_size) &&
            wr_str(f, res.dict_path) &&
            wr_num<uint32_t>(f, (uint32_t)res.prior_hits) &&
            wr_str(f, res.prior_path) &&
            wr_num<uint64_t>(f, res.prior_mtime) &&
            wr_num<uint64_t>(f, res.prior_size) &&
            wr_num<uint32_t>(f, (uint32_t)res.vols.size());
  for (const auto &v : res.vols) {
    if (!ok) break;
    ok = wr_str(f, v.path) && wr_num<uint64_t>(f, v.mtime) &&
         wr_num<uint64_t>(f, v.size);
  }
  for (const auto &e : res.entries) {
    if (!ok) break;
    ok = wr_num<int32_t>(f, (int32_t)e.tid) &&
         wr_num<uint8_t>(f, (uint8_t)e.syls.size()) &&
         wr_num<float>(f, e.prior);
    for (const auto &syl : e.syls)
      ok = ok && wr_str(f, syl);
  }
  if (ok) ok = wr_num<uint32_t>(f, (uint32_t)res.proj_edges.size());
  for (const auto &pe : res.proj_edges) {
    if (!ok) break;
    ok = wr_str(f, pe.spelling) && wr_str(f, pe.canonical) &&
         wr_num<uint8_t>(f, pe.type);
  }
  fclose(f);
  if (!ok) remove(cache_path.c_str());
  return ok;
}

bool LoadCache(const std::string &cache_path,
               const std::string &dict_path_expect,
               const std::string &prior_path_expect, unsigned n_vocab_expect,
               LexResult *out, bool t2s_expect,
               uint32_t algebra_hash_expect) {
  if (!out) return false;
  FILE *f = fopen(cache_path.c_str(), "rb");
  if (!f) return false;
  auto fail = [f]() {
    fclose(f);
    return false;
  };
  char magic[12];
  uint32_t t2s_sig = 0, alg_hash = 0;
  uint8_t alg_applied = 0;
  uint32_t n_vocab = 0, n_entries = 0;
  uint32_t covered = 0, cjk = 0, word_hits = 0, base_filtered = 0;
  uint32_t prior_hits = 0;
  uint8_t alpha = 0, t2s_b = 0, pad1 = 0, pad2 = 0;
  double seconds = 0.0, toned_frac = 0.0, unknown_frac = 0.0;
  uint64_t mtime = 0, size = 0;
  uint64_t prior_mtime = 0, prior_size = 0;
  std::string dict_path, prior_path;
  LexResult r;
  if (!rd(f, magic, sizeof(magic)) ||
      memcmp(magic, kCacheMagic, sizeof(magic)) != 0 ||
      !rd_num<uint32_t>(f, &t2s_sig) || t2s_sig != t2s_hash() ||
      !rd_num<uint32_t>(f, &alg_hash) || !rd_num<uint8_t>(f, &alg_applied) ||
      !rd_num<uint32_t>(f, &n_vocab) ||
      !rd_num<uint32_t>(f, &n_entries) ||
      !rd_num<uint32_t>(f, &covered) || !rd_num<uint32_t>(f, &cjk) ||
      !rd_num<uint32_t>(f, &word_hits) ||
      !rd_num<uint32_t>(f, &base_filtered) || !rd_num<uint8_t>(f, &alpha) ||
      !rd_num<uint8_t>(f, &t2s_b) || !rd_num<uint8_t>(f, &pad1) ||
      !rd_num<uint8_t>(f, &pad2) || !rd_num<double>(f, &seconds) ||
      !rd_num<double>(f, &toned_frac) || !rd_num<double>(f, &unknown_frac) ||
      !rd_num<uint64_t>(f, &mtime) || !rd_num<uint64_t>(f, &size) ||
      !rd_str(f, &dict_path) || !rd_num<uint32_t>(f, &prior_hits) ||
      !rd_str(f, &prior_path) || !rd_num<uint64_t>(f, &prior_mtime) ||
      !rd_num<uint64_t>(f, &prior_size))
    return fail();
  // t2s 开关必须与本次期望一致（形码 = false）。
  if ((t2s_b != 0) != t2s_expect) return fail();
  // algebra 规则指纹必须与当前方案一致（规则改了 = 重推导）。
  if (alg_hash != algebra_hash_expect) return fail();
  uint32_t n_vols = 0;
  if (!rd_num<uint32_t>(f, &n_vols)) return fail();
  for (uint32_t i = 0; i < n_vols; i++) {
    LexResult::VolRef v;
    uint64_t vm = 0, vs = 0;
    if (!rd_str(f, &v.path) || !rd_num<uint64_t>(f, &vm) ||
        !rd_num<uint64_t>(f, &vs))
      return fail();
    v.mtime = vm;
    v.size = vs;
    r.vols.push_back(std::move(v));
  }
  r.n_vocab = n_vocab;
  r.covered = (int)covered;
  r.cjk_tokens = (int)cjk;
  r.word_hits = (int)word_hits;
  r.base_filtered = (int)base_filtered;
  r.alpha_codes = alpha != 0;
  r.t2s = t2s_b != 0;
  r.algebra_hash = alg_hash;
  r.algebra_applied = alg_applied != 0;
  r.toned_frac = toned_frac;
  r.unknown_syls_frac = unknown_frac;
  r.seconds = seconds;
  r.dict_mtime = mtime;
  r.dict_size = size;
  r.dict_path = dict_path;
  r.prior_hits = (int)prior_hits;
  r.prior_path = prior_path;
  r.prior_mtime = prior_mtime;
  r.prior_size = prior_size;
  r.entries.reserve(n_entries);
  for (uint32_t i = 0; i < n_entries; i++) {
    int32_t tid = 0;
    uint8_t ns = 0;
    float prior = 0.0f;
    if (!rd_num<int32_t>(f, &tid) || !rd_num<uint8_t>(f, &ns) ||
        !rd_num<float>(f, &prior))
      return fail();
    rime_llm_beam::LexEntry e;
    e.tid = (int)tid;
    e.prior = prior;
    e.syls.resize(ns);
    for (uint8_t k = 0; k < ns; k++)
      if (!rd_str(f, &e.syls[k])) return fail();
    r.entries.push_back(std::move(e));
  }
  {
    uint32_t n_pe = 0;
    if (!rd_num<uint32_t>(f, &n_pe)) return fail();
    if (n_pe > 1000000u) return fail();
    r.proj_edges.reserve(n_pe);
    for (uint32_t i = 0; i < n_pe; i++) {
      rime_llm_beam::ProjEdge pe;
      uint8_t ty = 0;
      if (!rd_str(f, &pe.spelling) || !rd_str(f, &pe.canonical) ||
          !rd_num<uint8_t>(f, &ty))
        return fail();
      pe.type = ty;
      r.proj_edges.push_back(std::move(pe));
    }
  }
  fclose(f);
  // 缓存键：词典路径一致 + 该文件 mtime/size 未变 + 词表尺寸一致，任一
  // 失配 = 重推导。
  if (r.dict_path != dict_path_expect || r.n_vocab != n_vocab_expect)
    return false;
  unsigned long long cur_mtime = 0, cur_size = 0;
  if (!stat_file(r.dict_path, &cur_mtime, &cur_size)) return false;
  if (cur_mtime != r.dict_mtime || cur_size != r.dict_size) return false;
  // 分卷同样校验 mtime/size（任一卷变更 = 重推导）
  for (const auto &v : r.vols) {
    unsigned long long vm = 0, vs = 0;
    if (!stat_file(v.path, &vm, &vs)) return false;
    if (vm != v.mtime || vs != v.size) return false;
  }
  // 先验表签名（2026-12-08）：路径一致 + mtime/size 未变（文件后来出现/
  // 删除/编辑 = 重推导）。
  if (r.prior_path != prior_path_expect) return false;
  if (!prior_path_expect.empty()) {
    unsigned long long pm = 0, ps = 0;
    if (!stat_file(prior_path_expect, &pm, &ps)) {
      if (r.prior_mtime != 0 || r.prior_size != 0) return false;
    } else if (pm != r.prior_mtime || ps != r.prior_size) {
      return false;
    }
  } else if (r.prior_mtime != 0 || r.prior_size != 0) {
    return false;
  }
  *out = r;
  return true;
}

}  // namespace rime_llm_dict_lex
