// llm_dict_lex.cc — 方案词典自动读音推导（见 llm_dict_lex.h）。
#include "llm_dict_lex.h"

#include <windows.h>
#include <sys/stat.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <unordered_map>
#include <unordered_set>

#include "llm_s2t_table.h"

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

bool tone_digit_tail(const std::string &c) {
  return !c.empty() && c.back() >= '1' && c.back() <= '5';
}

std::string strip_tone(const std::string &c) {
  return tone_digit_tail(c) ? c.substr(0, c.size() - 1) : c;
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

// ── 简→繁桥（llm_s2t_table.h：简字 \t 繁1 繁2 …，懒解析一次）──
const std::unordered_map<std::string, std::vector<std::string>> &s2t_table() {
  static const auto m = [] {
    std::unordered_map<std::string, std::vector<std::string>> mm;
    for (int ci = 0; ci < kRimeLlmS2TChunkCount; ci++) {
      const char *p = kRimeLlmS2TChunks[ci];
      while (*p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        const char *tab = (const char *)memchr(p, '\t', len);
        if (tab) {
          std::string sim(p, (size_t)(tab - p));
          std::string rest(tab + 1, len - (size_t)(tab - p) - 1);
          std::vector<std::string> vs;
          size_t i = 0;
          while (i < rest.size()) {
            size_t j = rest.find(' ', i);
            if (j == std::string::npos) j = rest.size();
            if (j > i) vs.emplace_back(rest, i, j - i);
            i = j + 1;
          }
          if (!vs.empty()) mm.emplace(std::move(sim), std::move(vs));
        }
        if (!nl) break;
        p = nl + 1;
      }
    }
    return mm;
  }();
  return m;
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

bool parse_dict(const std::string &path, DictData *d) {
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
    // 单字 = 1 个 3 字节 UTF-8 字；其余（多字词条）进词桶。
    if (text.size() == 3 && ((unsigned char)text[0] & 0xE0) == 0xE0)
      d->chars[text].push_back(std::move(rd));
    else if (text.size() > 3)
      d->words[text].push_back(std::move(rd));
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
                                          CharMemo *memo) {
  auto it = memo->find(ch);
  if (it != memo->end()) return it->second.empty() ? nullptr : &it->second;
  std::vector<DictReading> v;
  auto direct = d.chars.find(ch);
  if (direct != d.chars.end())
    v.insert(v.end(), direct->second.begin(), direct->second.end());
  auto sit = s2t_table().find(ch);
  if (sit != s2t_table().end()) {
    for (const auto &t : sit->second) {
      auto dit = d.chars.find(t);
      if (dit != d.chars.end())
        v.insert(v.end(), dit->second.begin(), dit->second.end());
    }
  }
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
                     size_t pos, std::vector<std::string> *out) {
  if (ci == chars.size()) return pos == code.size();
  const std::vector<DictReading> *rs = char_read(d, chars[ci], memo);
  if (!rs) return false;
  for (const auto &r : *rs) {
    if (pos + r.code.size() <= code.size() &&
        code.compare(pos, r.code.size(), r.code) == 0) {
      out->push_back(r.code);
      if (split_word_code(d, memo, code, chars, ci + 1,
                          pos + r.code.size(), out))
        return true;
      out->pop_back();
    }
  }
  return false;
}

}  // namespace

bool Derive(const std::string &dict_path,
            const std::vector<std::string> &tok_text,
            const std::vector<std::vector<std::vector<std::string>>> &base,
            LexResult *out) {
  if (!out) return false;
  *out = LexResult();
  out->dict_path = dict_path;
  out->n_vocab = (unsigned int)tok_text.size();
  if (!stat_file(dict_path, &out->dict_mtime, &out->dict_size)) return false;
  const auto t0 = std::chrono::steady_clock::now();

  DictData d;
  // 主 dict 先解析（雾凇类主文件 TSV 段只有 ASCII 字母桥——不进字/词桶
  // = parse_dict 返回 false；有 import_tables 时不能在此返回，先解卷再判空）
  bool main_ok = parse_dict(dict_path, &d);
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
        if (!parse_dict(vol, &vd)) return false;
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

  // 带调拼音才启用基准投影过滤（组合的无调投影 ∈ Chime 基准读音集）；
  // 无调（luna）/形码组合不可投影，按权重 cap。
  const bool project_filter = d.alpha_codes && d.toned_frac >= 0.5;
  std::unordered_map<int, std::unordered_set<std::string>> base_set;
  // 编译期音节基集（推导音节相对它的未知占比 = 形码/异体系判据）。
  std::unordered_set<std::string> base_syls;
  if (project_filter) {
    for (size_t tid = 0; tid < base.size(); tid++) {
      for (const auto &reading : base[tid]) {
        std::string proj;
        for (const auto &syl : reading) {
          base_syls.insert(syl);
          if (!proj.empty()) proj.push_back(' ');
          proj += strip_tone(syl);
        }
        base_set[(int)tid].insert(std::move(proj));
      }
    }
  } else {
    for (size_t tid = 0; tid < base.size(); tid++)
      for (const auto &reading : base[tid])
        for (const auto &syl : reading) base_syls.insert(syl);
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
    // 读音切分成音节序列）。多音词 = 词典多码形——**全部码形都取**
    //（2026-12-05 用户定案：多音字词需要多个读音都取），同读音去重；
    // 条数保险 kTokenCap（词典多码形词罕见超过）。
    std::vector<std::vector<std::string>> readings;
    bool from_word = false;
    auto wit = d.words.find(t);
    if (wit != d.words.end()) {
      std::unordered_set<std::string> seen;
      for (const auto &r : wit->second) {
        if (readings.size() >= kTokenCap) break;
        std::string code_flat;
        code_flat.reserve(r.code.size());
        for (char c : r.code)
          if (c != ' ') code_flat.push_back(c);
        std::vector<std::string> seq;
        if (split_word_code(d, &memo, code_flat, chars, 0, 0, &seq)) {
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
        const std::vector<DictReading> *rs = char_read(d, ch, &memo);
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
      out->entries.push_back({tid, std::move(seq)});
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
  out->seconds = std::chrono::duration<double>(
                     std::chrono::steady_clock::now() - t0).count();
  return true;
}

// ── 缓存（纯二进制、逐字段序列化，无对齐歧义）──

namespace {

// v3 = import_tables 分卷（2026-12-05）：缓存头追加分卷路径/mtime/size，
// 推导源含卷内容——旧 v2 缓存 magic 失配自动全量重推导。
constexpr char kCacheMagic[12] = {'R', 'L', 'L', 'M', 'B', 'L',
                                  'E', 'X', 'v', '3', '\0', '\0'};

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
            wr_num<uint32_t>(f, res.n_vocab) &&
            wr_num<uint32_t>(f, (uint32_t)res.entries.size()) &&
            wr_num<uint32_t>(f, (uint32_t)res.covered) &&
            wr_num<uint32_t>(f, (uint32_t)res.cjk_tokens) &&
            wr_num<uint32_t>(f, (uint32_t)res.word_hits) &&
            wr_num<uint32_t>(f, (uint32_t)res.base_filtered) &&
            wr_num<uint8_t>(f, (uint8_t)(res.alpha_codes ? 1 : 0)) &&
            wr_num<uint8_t>(f, (uint8_t)0) &&
            wr_num<uint8_t>(f, (uint8_t)0) &&
            wr_num<uint8_t>(f, (uint8_t)0) &&
            wr_num<double>(f, res.seconds) &&
            wr_num<double>(f, res.toned_frac) &&
            wr_num<double>(f, res.unknown_syls_frac) &&
            wr_num<uint64_t>(f, res.dict_mtime) &&
            wr_num<uint64_t>(f, res.dict_size) &&
            wr_str(f, res.dict_path) &&
            wr_num<uint32_t>(f, (uint32_t)res.vols.size());
  for (const auto &v : res.vols) {
    if (!ok) break;
    ok = wr_str(f, v.path) && wr_num<uint64_t>(f, v.mtime) &&
         wr_num<uint64_t>(f, v.size);
  }
  for (const auto &e : res.entries) {
    if (!ok) break;
    ok = wr_num<int32_t>(f, (int32_t)e.tid) &&
         wr_num<uint8_t>(f, (uint8_t)e.syls.size());
    for (const auto &syl : e.syls)
      ok = ok && wr_str(f, syl);
  }
  fclose(f);
  if (!ok) remove(cache_path.c_str());
  return ok;
}

bool LoadCache(const std::string &cache_path,
               const std::string &dict_path_expect, unsigned n_vocab_expect,
               LexResult *out) {
  if (!out) return false;
  FILE *f = fopen(cache_path.c_str(), "rb");
  if (!f) return false;
  auto fail = [f]() {
    fclose(f);
    return false;
  };
  char magic[12];
  uint32_t n_vocab = 0, n_entries = 0;
  uint32_t covered = 0, cjk = 0, word_hits = 0, base_filtered = 0;
  uint8_t alpha = 0, pad0 = 0, pad1 = 0, pad2 = 0;
  double seconds = 0.0, toned_frac = 0.0, unknown_frac = 0.0;
  uint64_t mtime = 0, size = 0;
  std::string dict_path;
  LexResult r;
  if (!rd(f, magic, sizeof(magic)) ||
      memcmp(magic, kCacheMagic, sizeof(magic)) != 0 ||
      !rd_num<uint32_t>(f, &n_vocab) ||
      !rd_num<uint32_t>(f, &n_entries) ||
      !rd_num<uint32_t>(f, &covered) || !rd_num<uint32_t>(f, &cjk) ||
      !rd_num<uint32_t>(f, &word_hits) ||
      !rd_num<uint32_t>(f, &base_filtered) || !rd_num<uint8_t>(f, &alpha) ||
      !rd_num<uint8_t>(f, &pad0) || !rd_num<uint8_t>(f, &pad1) ||
      !rd_num<uint8_t>(f, &pad2) || !rd_num<double>(f, &seconds) ||
      !rd_num<double>(f, &toned_frac) || !rd_num<double>(f, &unknown_frac) ||
      !rd_num<uint64_t>(f, &mtime) || !rd_num<uint64_t>(f, &size) ||
      !rd_str(f, &dict_path))
    return fail();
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
  r.toned_frac = toned_frac;
  r.unknown_syls_frac = unknown_frac;
  r.seconds = seconds;
  r.dict_mtime = mtime;
  r.dict_size = size;
  r.dict_path = dict_path;
  r.entries.reserve(n_entries);
  for (uint32_t i = 0; i < n_entries; i++) {
    int32_t tid = 0;
    uint8_t ns = 0;
    if (!rd_num<int32_t>(f, &tid) || !rd_num<uint8_t>(f, &ns))
      return fail();
    rime_llm_beam::LexEntry e;
    e.tid = (int)tid;
    e.syls.resize(ns);
    for (uint8_t k = 0; k < ns; k++)
      if (!rd_str(f, &e.syls[k])) return fail();
    r.entries.push_back(std::move(e));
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
  *out = r;
  return true;
}

}  // namespace rime_llm_dict_lex
