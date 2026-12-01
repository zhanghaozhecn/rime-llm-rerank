// ngram.cpp — N-gram 组句器实现（研究库 sentence_gen_gram.py 的 C++ 移植）
//
// 三块：
//   ① Gram：万象 LTS `.gram`（Rime::Grammar/1.0 单 trie / DartsGrammar/3
//      分区）mmap 读取 + `Octagram::Query` 复刻（与 eval/lib/wxgram.py 逐行同构）。
//   ② Lexicon：词典（码 + 词频）。支持两种来源：
//        · 现成词典 yaml（万象 zi/jichu/... 带词频列；方案词典无词频列则
//          回退 essay.txt 预设词频）
//        · 预构建缓存 `ngram_lex.bin`（本文件自定义布局，mmap 直读；安装器
//          或首次加载时生成——1.7M 词条解析要 ~6s，mmap 只需 ~50ms）
//   ③ Beam：码串格 + 逐码位 beam（文本去重、截断），末位取 top-k。
#include "ngram.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace rime_llm {
namespace ngram {
namespace {

constexpr double kLogScale = 18.420680743952367;  // log(1e8)，librime 词典权重归一
constexpr size_t kMaxResults = 8;                 // Octagram lookup 上限
constexpr double kValueScale = 10000.0;
constexpr char kCacheMagic[8] = {'R', 'L', 'N', 'X', '1', '\0', '\0', '\0'};
// 缓存 v2（2026-11-30）：词条键从「全拼码串」改为「音节 ID 序列」，保留音节
// 边界，供音节格（全拼/简拼混合）按音节路径查词。v1 缓存自动失效重建。
constexpr uint32_t kCacheVersion = 2;
// 音节边类型罚分（对齐 librime syllabifier：簡拼 log(0.1)、補全 log(0.05)；
// 一期只做全拼 + 简拼，补全边暂不生成）。
constexpr double kAbbrevPenalty = -2.302585092994046;   // log(0.1)
constexpr double kCompletionPenalty = -2.995732273553991;  // log(0.05)
constexpr size_t kMaxWordSyllables = 8;  // 单条词读音音节数上限（对齐青简 span）

// ── UTF-8 ──────────────────────────────────────────────────────────────
std::vector<uint32_t> Utf8ToCodepoints(const std::string& s) {
  std::vector<uint32_t> out;
  size_t i = 0;
  while (i < s.size()) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    uint32_t cp = 0;
    size_t len = 0;
    if (c < 0x80) {
      cp = c;
      len = 1;
    } else if ((c & 0xE0) == 0xC0) {
      cp = c & 0x1F;
      len = 2;
    } else if ((c & 0xF0) == 0xE0) {
      cp = c & 0x0F;
      len = 3;
    } else if ((c & 0xF8) == 0xF0) {
      cp = c & 0x07;
      len = 4;
    } else {
      ++i;
      continue;
    }
    if (i + len > s.size()) break;
    bool ok = true;
    for (size_t k = 1; k < len; ++k) {
      unsigned char cc = static_cast<unsigned char>(s[i + k]);
      if ((cc & 0xC0) != 0x80) {
        ok = false;
        break;
      }
      cp = (cp << 6) | (cc & 0x3F);
    }
    if (!ok) {
      ++i;
      continue;
    }
    out.push_back(cp);
    i += len;
  }
  return out;
}

std::string CodepointsToUtf8(const std::vector<uint32_t>& cps, size_t begin,
                             size_t end) {
  std::string out;
  if (begin >= end || begin >= cps.size()) return out;
  end = std::min(end, cps.size());
  out.reserve((end - begin) * 3);
  for (size_t i = begin; i < end; ++i) {
    uint32_t cp = cps[i];
    if (cp < 0x80) {
      out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
      out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
      out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
      out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
  }
  return out;
}

// gram_encoding：UTF-8 → librime 压缩编码（wxgram.py encode 的逐行复刻）
void EncodeAppend(uint32_t u, std::vector<uint8_t>* out) {
  if (u < 0x80) {
    out->push_back(static_cast<uint8_t>(u == 0 ? 0xE0 : u));
    return;
  }
  if (u >= 0x4000 && u < 0xA000) {
    uint32_t hi = u >> 8;
    uint32_t lo = u & 0xFF;
    if (lo == 0) {
      out->push_back(0xE1);
      out->push_back(static_cast<uint8_t>(hi + 0x40));
    } else {
      out->push_back(static_cast<uint8_t>(hi + 0x40));
      out->push_back(static_cast<uint8_t>(lo));
    }
    return;
  }
  int bits = 32;
  uint32_t v = u;
  while (bits > 0 && (v & 0xFE000000) == 0) {
    bits -= 7;
    v = (v << 7) & 0xFFFFFFFF;
  }
  int n = (bits + 6) / 7;
  out->push_back(static_cast<uint8_t>(0xE0 | n));
  while (n > 0) {
    --n;
    out->push_back(static_cast<uint8_t>(((v >> 25) & 0x7F) | 0x80));
    v = (v << 7) & 0xFFFFFFFF;
  }
}

std::vector<uint8_t> EncodeCodepoints(const std::vector<uint32_t>& cps,
                                      size_t begin, size_t end) {
  std::vector<uint8_t> out;
  if (begin >= end || begin >= cps.size()) return out;
  end = std::min(end, cps.size());
  out.reserve((end - begin) * 2);
  for (size_t i = begin; i < end; ++i) EncodeAppend(cps[i], &out);
  return out;
}

size_t Advance(const std::vector<uint8_t>& enc, size_t pos) {
  if (pos >= enc.size()) return pos + 1;
  uint8_t b = enc[pos];
  if (!(b & 0x80)) return pos + 1;
  if ((b & 0xF0) == 0xE0) return pos + (b & 0x0F) + 1;
  return pos + 2;
}

size_t UnicodeLength(const std::vector<uint8_t>& enc, size_t length) {
  size_t n = 0;
  size_t p = 0;
  length = std::min(length, enc.size());
  while (p < length) {
    p = Advance(enc, p);
    ++n;
  }
  return n;
}

// ── 只读 mmap ──────────────────────────────────────────────────────────
class MappedFile {
 public:
  MappedFile() = default;
  ~MappedFile() { Close(); }
  MappedFile(const MappedFile&) = delete;
  MappedFile& operator=(const MappedFile&) = delete;

  bool Open(const std::string& path) {
    Close();
    HANDLE f = CreateFileA(
        path.c_str(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (f == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER sz;
    if (!GetFileSizeEx(f, &sz) || sz.QuadPart <= 0) {
      CloseHandle(f);
      return false;
    }
    HANDLE m = CreateFileMappingA(f, nullptr, PAGE_READONLY, 0, 0, nullptr);
    if (!m) {
      CloseHandle(f);
      return false;
    }
    void* p = MapViewOfFile(m, FILE_MAP_READ, 0, 0, 0);
    if (!p) {
      CloseHandle(m);
      CloseHandle(f);
      return false;
    }
    file_ = f;
    map_ = m;
    data_ = static_cast<const uint8_t*>(p);
    size_ = static_cast<size_t>(sz.QuadPart);
    return true;
  }

  void Close() {
    if (data_) {
      UnmapViewOfFile(data_);
      data_ = nullptr;
    }
    if (map_) {
      CloseHandle(map_);
      map_ = nullptr;
    }
    if (file_ != INVALID_HANDLE_VALUE) {
      CloseHandle(file_);
      file_ = INVALID_HANDLE_VALUE;
    }
    size_ = 0;
  }

  const uint8_t* data() const { return data_; }
  size_t size() const { return size_; }

 private:
  HANDLE file_ = INVALID_HANDLE_VALUE;
  HANDLE map_ = nullptr;
  const uint8_t* data_ = nullptr;
  size_t size_ = 0;
};

uint32_t LoadU32(const uint8_t* p) {
  uint32_t v = 0;
  std::memcpy(&v, p, sizeof(v));  // 小端 x64
  return v;
}

// ── Gram（`.gram` 读取 + Octagram::Query）──────────────────────────────
class Gram {
 public:
  struct Section {
    std::string name;
    size_t image = 0;
    int64_t const_value = -1;
    size_t units = 0;
  };

  bool Open(const std::string& path, std::string* err) {
    if (!file_.Open(path)) {
      if (err) *err = "open gram failed: " + path;
      return false;
    }
    if (file_.size() < 44) {
      if (err) *err = "gram too small";
      return false;
    }
    const uint8_t* d = file_.data();
    std::string fmt(reinterpret_cast<const char*>(d), 32);
    fmt = fmt.c_str();  // 截到首个 NUL
    if (fmt.compare(0, 16, "Rime::DartsGramm") == 0) return LoadV3(err);
    if (fmt.compare(0, 13, "Rime::Grammar") == 0) return LoadV1(err);
    if (err) *err = "unknown gram format: " + fmt;
    return false;
  }

  bool ready() const { return !sections_.empty(); }
  const std::string& version() const { return version_; }
  size_t units() const { return sections_.empty() ? 0 : sections_.back().units; }

  // Octagram::Query（已编码版）：上下文 suffix × 词前缀，取最大（log 频次 + 罚分）
  double Query(const std::vector<uint8_t>& ctx_enc, size_t ctx_len,
               const std::vector<uint8_t>& word_enc, size_t word_cps,
               bool is_rear, const Params& p) const {
    if (ctx_len == 0 || ctx_enc.empty()) return p.non_collocation_penalty;
    double result = p.non_collocation_penalty;
    size_t pos = 0;
    size_t context_len = ctx_len;
    while (context_len > 0) {
      std::vector<std::pair<size_t, int64_t>> matches;
      Lookup(ctx_enc, pos, word_enc, &matches);
      for (size_t k = 0; k < matches.size(); ++k) {
        size_t enc_len = matches[k].first;
        double val = static_cast<double>(matches[k].second);
        size_t match_len = UnicodeLength(word_enc, enc_len);
        size_t colloc_len = context_len + match_len;
        bool whole = (pos == 0 && enc_len == word_enc.size());
        double score =
            val / kValueScale +
            ((colloc_len >= static_cast<size_t>(p.min_len) || whole)
                 ? p.collocation_penalty
                 : p.weak_collocation_penalty);
        if (score > result) result = score;
      }
      pos = Advance(ctx_enc, pos);
      --context_len;
    }
    size_t n = static_cast<size_t>(std::max(0, std::min(8, p.max_len - 1)));
    if (is_rear && word_cps <= n) {
      std::vector<uint32_t> dollar = {'$'};
      std::vector<uint8_t> dollar_enc = EncodeCodepoints(dollar, 0, 1);
      std::vector<std::pair<size_t, int64_t>> m;
      Lookup(word_enc, 0, dollar_enc, &m);
      if (!m.empty()) {
        double score =
            static_cast<double>(m[0].second) / kValueScale + p.rear_penalty;
        if (score > result) result = score;
      }
    }
    return result;
  }

 private:
  bool LoadV3(std::string* err) {
    const uint8_t* d = file_.data();
    uint64_t count = 0;
    uint64_t names_bytes = 0;
    std::memcpy(&count, d + 32, 8);
    std::memcpy(&names_bytes, d + 40, 8);
    if (count == 0 || count > 4096) {
      if (err) *err = "v3 section count invalid";
      return false;
    }
    size_t table_end = 48 + static_cast<size_t>(count) * 24;
    size_t padded =
        (static_cast<size_t>(names_bytes) + 3) & ~static_cast<size_t>(3);
    if (table_end + padded > file_.size()) {
      if (err) *err = "v3 truncated";
      return false;
    }
    const uint8_t* names = d + table_end;
    size_t off = table_end + padded;
    size_t pos = 0;
    for (uint64_t i = 0; i < count; ++i) {
      const uint8_t* sec = d + 48 + i * 24;
      uint64_t array_bytes = 0;
      int64_t const_val = 0;
      uint64_t name_bytes = 0;
      std::memcpy(&array_bytes, sec, 8);
      std::memcpy(&const_val, sec + 8, 8);
      std::memcpy(&name_bytes, sec + 16, 8);
      if (pos + name_bytes > names_bytes) {
        if (err) *err = "v3 section name overflow";
        return false;
      }
      Section s;
      s.name.assign(reinterpret_cast<const char*>(names + pos),
                    static_cast<size_t>(name_bytes));
      pos += static_cast<size_t>(name_bytes);
      if (off + array_bytes > file_.size()) {
        if (err) *err = "v3 section image truncated: " + s.name;
        return false;
      }
      s.image = off;
      s.const_value = const_val;
      s.units = static_cast<size_t>(array_bytes / 4);
      off += static_cast<size_t>(array_bytes);
      sections_.push_back(s);
    }
    version_ = "v3";
    return true;
  }

  bool LoadV1(std::string* err) {
    const uint8_t* d = file_.data();
    uint32_t units = 0;
    int32_t rel = 0;
    std::memcpy(&units, d + 36, 4);
    std::memcpy(&rel, d + 40, 4);
    size_t image = 40 + static_cast<size_t>(rel);  // OffsetPtr 相对自身字段
    if (image >= file_.size()) {
      if (err) *err = "v1 image offset out of range";
      return false;
    }
    size_t avail = (file_.size() - image) / 4;
    Section s;
    s.name = "default";
    s.image = image;
    s.const_value = -1;
    s.units = std::min<size_t>(units, avail);  // ShrinkToFit 截尾容错
    sections_.push_back(s);
    version_ = "v1";
    return true;
  }

  uint32_t Unit(size_t image, size_t pos) const {
    return LoadU32(file_.data() + image + pos * 4);
  }

  static size_t OffsetOf(uint32_t u) {
    return static_cast<size_t>(u >> 10) << ((u & 0x200) >> 6);
  }

  static uint32_t LabelOf(uint32_t u) {
    return (u & 0x80000000u) | (u & 0xFFu);
  }

  long Traverse(size_t image, const std::vector<uint8_t>& key) const {
    size_t node = 0;
    uint32_t unit = Unit(image, node);
    for (size_t i = 0; i < key.size(); ++i) {
      node ^= OffsetOf(unit) ^ key[i];
      if (image + node * 4 + 4 > file_.size()) return -1;
      unit = Unit(image, node);
      if (LabelOf(unit) != key[i]) return -1;
    }
    return static_cast<long>(node);
  }

  void CommonPrefix(size_t image, const std::vector<uint8_t>& key, size_t node,
                    std::vector<std::pair<size_t, int64_t>>* out) const {
    uint32_t unit = Unit(image, node);
    node ^= OffsetOf(unit);
    for (size_t i = 0; i < key.size(); ++i) {
      node ^= key[i];
      if (image + node * 4 + 4 > file_.size()) break;
      unit = Unit(image, node);
      if (LabelOf(unit) != key[i]) break;
      node ^= OffsetOf(unit);
      if ((unit >> 8) & 1) {
        // 取值前必须再验边界（OffsetOf 跳转后）；Python mmap 越界会抛错，
        // C++ 不检查就是读到相邻内存 → 结果被污染甚至崩溃。
        if (image + node * 4 + 4 > file_.size()) break;
        out->push_back(std::make_pair(
            i + 1, static_cast<int64_t>(Unit(image, node) & 0x7FFFFFFFu)));
        if (out->size() >= kMaxResults) break;
      }
    }
  }

  void LookupSection(const Section& s, const std::vector<uint8_t>& ctx_enc,
                     size_t ctx_pos, const std::vector<uint8_t>& word_enc,
                     std::vector<std::pair<size_t, int64_t>>* out) const {
    if (ctx_pos > ctx_enc.size()) return;
    std::vector<uint8_t> suffix(ctx_enc.begin() + ctx_pos, ctx_enc.end());
    long node = Traverse(s.image, suffix);
    if (node < 0) return;
    std::vector<std::pair<size_t, int64_t>> matches;
    CommonPrefix(s.image, word_enc, static_cast<size_t>(node), &matches);
    if (s.const_value >= 0) {
      for (size_t i = 0; i < matches.size(); ++i)
        out->push_back(std::make_pair(matches[i].first, s.const_value));
    } else {
      out->insert(out->end(), matches.begin(), matches.end());
    }
  }

  // 全部分区合并（同匹配长度时后面的分区覆盖），最多 kMaxResults 条
  void Lookup(const std::vector<uint8_t>& ctx_enc, size_t ctx_pos,
              const std::vector<uint8_t>& word_enc,
              std::vector<std::pair<size_t, int64_t>>* out) const {
    out->clear();
    if (word_enc.empty()) return;
    std::vector<std::pair<size_t, int64_t>> merged;
    for (size_t i = 0; i < sections_.size(); ++i) {
      std::vector<std::pair<size_t, int64_t>> sec;
      LookupSection(sections_[i], ctx_enc, ctx_pos, word_enc, &sec);
      for (size_t k = 0; k < sec.size(); ++k) {
        size_t ln = sec[k].first;
        size_t pos = 0;
        while (pos < merged.size() && merged[pos].first < ln) ++pos;
        if (pos < merged.size() && merged[pos].first == ln) {
          merged[pos] = sec[k];
        } else if (merged.size() < kMaxResults) {
          merged.insert(merged.begin() + pos, sec[k]);
        }
      }
    }
    out->swap(merged);
  }

  MappedFile file_;
  std::vector<Section> sections_;
  std::string version_;
};

// ── 词表：二进制布局（内存构建与 mmap 缓存共用同一份结构）──────────────
struct CacheHeader {
  char magic[8];
  uint32_t version;
  uint32_t reserved;
  uint64_t code_count;
  uint64_t rec_count;
  uint64_t codes_off;
  uint64_t recs_off;
  uint64_t code_pool_off;
  uint64_t code_pool_size;
  uint64_t word_pool_off;
  uint64_t word_pool_size;
  // v2：音节拼写表（ID 1..N，换行分隔；0 号为空占位）——forms 表在加载后
  // 由它重建，避免为了简拼再解析 1.7M 词条。
  uint64_t syl_names_off;
  uint64_t syl_names_size;
  uint64_t syl_count;
};

struct CodeMeta {   // 16B
  uint32_t off;     // code_pool 偏移
  uint32_t len;
  uint32_t first;   // recs 索引
  uint32_t count;
};

struct LexRec {     // 16B
  uint32_t word_off;
  uint32_t word_len;
  float weight;
  uint32_t reserved;
};

bool ParseDouble(const std::string& s, double* out) {
  if (s.empty()) return false;
  char* end = nullptr;
  double v = std::strtod(s.c_str(), &end);
  if (end == s.c_str() || *end != '\0') return false;
  *out = v;
  return true;
}

std::string Trim(const std::string& s) {
  size_t b = s.find_first_not_of(" \t\r\n");
  if (b == std::string::npos) return std::string();
  size_t e = s.find_last_not_of(" \t\r\n");
  return s.substr(b, e - b + 1);
}

std::unordered_map<std::string, double> LoadEssay(const std::string& path) {
  std::unordered_map<std::string, double> out;
  FILE* f = nullptr;
  if (fopen_s(&f, path.c_str(), "rb") != 0 || !f) return out;
  char buf[4096];
  while (fgets(buf, sizeof(buf), f)) {
    std::string line(buf);
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r'))
      line.pop_back();
    if (line.empty() || line[0] == '#') continue;
    size_t tab = line.find('\t');
    if (tab == std::string::npos) continue;
    std::string word = line.substr(0, tab);
    double freq = 0.0;
    if (!ParseDouble(Trim(line.substr(tab + 1)), &freq)) continue;
    if (word.empty()) continue;
    auto it = out.find(word);
    if (it == out.end() || freq > it->second) out[word] = freq;
  }
  fclose(f);
  return out;
}

std::string JoinPath(const std::string& dir, const std::string& name) {
  if (dir.empty()) return name;
  char last = dir.back();
  if (last == '\\' || last == '/') return dir + name;
  return dir + "\\" + name;
}

bool EndsWithDictYaml(const std::string& name) {
  static const char* kSuffix = ".dict.yaml";
  const size_t n = std::strlen(kSuffix);
  return name.size() >= n && name.compare(name.size() - n, n, kSuffix) == 0;
}

std::vector<std::string> HeaderImports(const std::vector<std::string>& header) {
  std::vector<std::string> out;
  bool in_list = false;
  for (size_t i = 0; i < header.size(); ++i) {
    std::string t = Trim(header[i]);
    if (!in_list) {
      if (t.compare(0, 12, "import_tables") == 0) in_list = true;
      continue;
    }
    if (!t.empty() && t[0] == '-') {
      std::string name = Trim(t.substr(1));
      if (!name.empty()) out.push_back(name);
    } else if (!t.empty()) {
      in_list = false;
    }
  }
  return out;
}

std::string NormalizePathKey(const std::string& path) {
  std::string key = path;
  for (size_t i = 0; i < key.size(); ++i) {
    if (key[i] == '/') {
      key[i] = '\\';
    } else if (key[i] >= 'A' && key[i] <= 'Z') {
      key[i] = static_cast<char>(key[i] - 'A' + 'a');
    }
  }
  return key;
}

// 声调 → 无调字母、ü → v（万象 algebra xlit）。读音与单音节共用。
std::string StripTones(const std::string& code) {
  static const struct {
    const char* from;
    const char* to;
  } kMap[] = {
      {"ā", "a"}, {"á", "a"}, {"ǎ", "a"}, {"à", "a"}, {"ē", "e"}, {"é", "e"},
      {"ě", "e"}, {"è", "e"}, {"ī", "i"}, {"í", "i"}, {"ǐ", "i"}, {"ì", "i"},
      {"ō", "o"}, {"ó", "o"}, {"ǒ", "o"}, {"ò", "o"}, {"ū", "u"}, {"ú", "u"},
      {"ǔ", "u"}, {"ù", "u"}, {"ü", "v"}, {"ǖ", "v"}, {"ǘ", "v"}, {"ǚ", "v"},
      {"ǜ", "v"}, {"ń", "n"}, {"ň", "n"}, {"ǹ", "n"}, {"ḿ", "m"},
  };
  std::string s = code;
  for (size_t i = 0; i < sizeof(kMap) / sizeof(kMap[0]); ++i) {
    const std::string from = kMap[i].from;
    const std::string to = kMap[i].to;
    size_t pos = 0;
    while ((pos = s.find(from, pos)) != std::string::npos) {
      s.replace(pos, from.size(), to);
      pos += to.size();
    }
  }
  return s;
}

// 单个音节：去声调、小写、只允许 a-z，长度 1..6。
bool NormalizeSyllableToken(const std::string& raw, std::string* out) {
  std::string s = StripTones(raw);
  std::string t;
  t.reserve(s.size());
  for (size_t i = 0; i < s.size(); ++i) {
    char c = s[i];
    if (c == ' ' || c == '\'' || c == '\t' || c == '\r' || c == '\n')
      continue;
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    if (c < 'a' || c > 'z') return false;
    t.push_back(c);
  }
  if (t.empty() || t.size() > 6) return false;
  *out = t;
  return true;
}

// 词典读音列 → 音节 token 列表（空格/撇号分隔，保留音节边界）。
bool SplitReading(const std::string& reading, std::vector<std::string>* out) {
  out->clear();
  size_t i = 0;
  while (i < reading.size()) {
    while (i < reading.size() &&
           (reading[i] == ' ' || reading[i] == '\'' || reading[i] == '\t'))
      ++i;
    size_t j = i;
    while (j < reading.size() && reading[j] != ' ' && reading[j] != '\'' &&
           reading[j] != '\t')
      ++j;
    if (j > i) {
      std::string s;
      if (!NormalizeSyllableToken(reading.substr(i, j - i), &s)) return false;
      out->push_back(std::move(s));
    }
    i = j;
  }
  return !out->empty();
}

struct RawEntry {
  std::vector<uint16_t> ids;   // 读音音节 ID 序列（保留音节边界）
  std::string word;
  double weight = 1.0;
};

// 音节 spelling 形式（输入侧）：同一拼写可对应多个音节（简拼首字母歧义）。
struct SylForm {
  uint16_t syl = 0;
  uint8_t type = 0;   // 0 = 全拼（罚 0），1 = 简拼（kAbbrevPenalty）
};

// 音节格的一条边：消费 code[start, end)，落到音节 syl。
struct SylEdge {
  uint16_t end = 0;
  uint16_t syl = 0;
  uint8_t type = 0;
};

// 首字母索引项：词读音各音节首字母串（如 今天 → "jt"）+ 词条下标。
struct InitRec {
  std::string key;
  uint32_t rec = 0;
};

// 输入码的音节格（BuildGraph 产出）。normal_only = 整码存在全拼路径时只保留
// 全拼边（镜像 librime 的 abbreviation 剪枝），保证全拼行为与旧版逐位一致。
struct SylGraph {
  std::vector<std::vector<SylEdge>> edges;   // 按起点
  bool normal_only = false;
  bool has_multi_normal = false;  // 存在消费 ≥2 字母的全拼边（混合/全拼）
  int nsyl_max = 0;      // 到最远可达位置的路径最大音节数（诊断）
  int nsyl_min = 0;      // 到最远可达位置的路径最小音节数（min_syllables 门用）
  int farthest = 0;      // 最远可达码位（无满覆盖时裁剪用）
};

// ── 增量组句会话（跨键 beam 复用）──────────────────────────────────────
// 逐键续打时上一键的逐码位剪枝 beam 完全可复用：位置 i 的剪枝结果只依赖
// code[0..i)、上文尾部 prev_tail 与参数（beam 主循环内无任何后文依赖）。
// 恢复 = 复用旧位 0..m-1 的剪枝 beam、只重算它们的尾部边（j ≥ m——旧句尾
// 边带 is_rear 分不可复用），再从 m 起跑原循环；按 i 升序展开使逐 j 插入
// 序与全量重搜完全一致 → 去重/稳定排序结果逐位一致。parent 恒指向剪枝条
// 目或根（展开只遍历剪枝后列表），故检查点 = 各位剪枝 beam 的并集，无孤儿。
struct SessionCNode {
  double score = 0.0;
  int parent = -1;             // arena 全局下标；-1 = 根
  std::string text;
  std::string word;
  int code_j = 0;
  std::string ctx_key;         // gram 查询键上文段（已派生，恢复直用）
  std::vector<uint8_t> ctx_enc;
  size_t ctx_len = 0;
};

struct Session {
  bool valid = false;          // 检查点可用（有效性指纹见 GenerateCached）
  bool normal_only = false;    // 上次音节格模式（全拼路径存在 → 仅全拼边）
  std::string prev_code;       // 上次 code（新码须为其纯前缀延伸）
  std::string prev_tail;       // 上次 context 尾（ctx_tail 字）
  Params params{};             // 上次参数（须逐字段一致）
  std::vector<SessionCNode> nodes;  // arena：nodes[0] = 根，其后按码位分段
  std::vector<int> pos_begin;  // 位 i beam = nodes[pos_begin[i] .. +pos_count[i])
  std::vector<int> pos_count;  // （已按分降序 = 剪枝后顺序）
  std::vector<Sentence> last_out;   // 同输入 memo（filter 重绘零成本）
  std::string last_code;
  std::string last_tail;
  Params last_params{};
  bool have_last = false;
};

}  // namespace

std::string NormalizeReading(const std::string& code) {
  // 声调 → 无调字母、ü → v（万象 algebra xlit），去空格/撇号、转小写
  static const struct {
    const char* from;
    const char* to;
  } kMap[] = {
      {"ā", "a"}, {"á", "a"}, {"ǎ", "a"}, {"à", "a"}, {"ē", "e"}, {"é", "e"},
      {"ě", "e"}, {"è", "e"}, {"ī", "i"}, {"í", "i"}, {"ǐ", "i"}, {"ì", "i"},
      {"ō", "o"}, {"ó", "o"}, {"ǒ", "o"}, {"ò", "o"}, {"ū", "u"}, {"ú", "u"},
      {"ǔ", "u"}, {"ù", "u"}, {"ü", "v"}, {"ǖ", "v"}, {"ǘ", "v"}, {"ǚ", "v"},
      {"ǜ", "v"}, {"ń", "n"}, {"ň", "n"}, {"ǹ", "n"}, {"ḿ", "m"},
  };
  std::string s = code;
  for (size_t i = 0; i < sizeof(kMap) / sizeof(kMap[0]); ++i) {
    const std::string from = kMap[i].from;
    const std::string to = kMap[i].to;
    size_t pos = 0;
    while ((pos = s.find(from, pos)) != std::string::npos) {
      s.replace(pos, from.size(), to);
      pos += to.size();
    }
  }
  std::string out;
  out.reserve(s.size());
  for (size_t i = 0; i < s.size(); ++i) {
    char c = s[i];
    if (c == ' ' || c == '\'' || c == '\t') continue;
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    out.push_back(c);
  }
  return out;
}

struct Engine::Impl {
  Gram gram;
  bool have_gram = false;
  std::string error;
  std::string status;
  std::string gram_path;
  std::string dict_dir;
  std::vector<std::string> dict_files;
  std::string essay_path;
  std::string cache_path;
  std::mutex mu;

  // 词表：内存向量（构建态）或 mmap 缓存（只读态），访问一律走下面的
  // 访问器——两种来源共用同一份二进制布局。code_pool = 音节 ID 序列池
  // （uint16），CodeMeta.len = 音节数。
  std::vector<CodeMeta> codes;
  std::vector<LexRec> recs;
  std::vector<uint16_t> code_pool;
  std::vector<char> word_pool;
  std::unordered_map<std::string, double> essay_cache;
  MappedFile cache;
  bool from_cache = false; 

  size_t code_count() const {
    return from_cache ? cache_code_count_ : codes.size();
  }
  size_t rec_count() const {
    return from_cache ? cache_rec_count_ : recs.size();
  }
  const CodeMeta* codes_data() const {
    return from_cache ? cache_codes_ : codes.data();
  }
  const LexRec* recs_data() const {
    return from_cache ? cache_recs_ : recs.data();
  }
  const uint16_t* code_pool_data() const {
    return from_cache ? cache_code_pool_ : code_pool.data();
  }
  const char* word_pool_data() const {
    return from_cache ? cache_word_pool_ : word_pool.data();
  }

  size_t cache_code_count_ = 0;
  size_t cache_rec_count_ = 0;
  const CodeMeta* cache_codes_ = nullptr;
  const LexRec* cache_recs_ = nullptr;
  const uint16_t* cache_code_pool_ = nullptr;
  const char* cache_word_pool_ = nullptr;

  // 增量组句（GenerateCached 专用；Generate 冷路径不碰）。
  Session session;
  // 诊断计数：全量/恢复/memo 次数 + 最近一次耗时与码长/复用位数
  // （reuse=-2 表示 memo 命中）。
  unsigned long long incr_fresh = 0;
  unsigned long long incr_resume = 0;
  unsigned long long incr_memo = 0;
  double incr_ms_last = 0.0;
  int incr_n_last = 0;
  int incr_m_last = -1;

  bool LoadCache();
  bool BuildFromDicts();
  bool WriteCache() const;
  // 按音节 ID 序列查词（二分；ids 长度 = 音节数）。
  bool FindSeq(const uint16_t* ids, size_t len, uint32_t* first,
               uint32_t* count) const;
  // 音节序列前缀 [lo, hi) 范围（用于格上 DFS 剪枝：范围空 = 该前缀无词）。
  bool SeqRange(const uint16_t* ids, size_t len, size_t* lo,
                size_t* hi) const;
  // 音节 spelling 形式表（全拼 + 简拼首字母 + zh/ch/sh 两字母缩写）。
  void BuildForms();
  // 输入码 → 音节格（整码全拼可达时只留全拼边）。
  SylGraph BuildGraph(const std::string& code) const;
  std::vector<std::string> TrimPrefixes(const std::string& code,
                                        const SylGraph& graph) const;
  // 音节 ID → 拼写（0 号占位）。forms 由它派生。
  std::vector<std::string> syl_names;
  std::unordered_map<std::string, uint16_t> syl_ids;  // 构建期拼写 → ID
  std::unordered_map<std::string, std::vector<SylForm>> forms;
  // 首字母索引（按首字母懒构建）：纯简拼 span 直接按首字母串查词，避免音节
  // 前缀 DFS 在大词表上爆炸。每个首字母首次使用时建一次（1.7M/26 词），
  // 纯简拼长码首用时不再付全量 0.5s。
  std::vector<InitRec> init_index[26];
  bool init_ready[26] = {};
  void BuildInitIndex(int first);
  bool InitRange(const std::string& key, size_t* lo, size_t* hi);
  // 组句 beam 核（冷路径与增量恢复共用；见下方定义处注释）
  std::vector<Sentence> GenerateCore(const std::string& code,
                                     const SylGraph& graph,
                                     const std::string& prev_tail,
                                     const Params& p, Session* sess,
                                     int* m_used);

 private:
  bool ParseDictFile(const std::string& filename,
                     std::unordered_map<std::string, int>* visited,
                     std::vector<RawEntry>* out);
};

bool Engine::Impl::LoadCache() {
  if (cache_path.empty() || !cache.Open(cache_path)) return false;
  const uint8_t* d = cache.data();
  if (cache.size() < sizeof(CacheHeader)) return false;
  CacheHeader h;
  std::memcpy(&h, d, sizeof(h));
  if (std::memcmp(h.magic, kCacheMagic, 8) != 0 ||
      h.version != kCacheVersion) {
    cache.Close();
    return false;
  }
  const uint64_t need = std::max<uint64_t>(
      std::max(h.codes_off + h.code_count * sizeof(CodeMeta),
               h.recs_off + h.rec_count * sizeof(LexRec)),
      std::max(h.code_pool_off + h.code_pool_size,
               h.word_pool_off + h.word_pool_size));
  if (need > cache.size()) {
    cache.Close();
    return false;
  }
  cache_code_count_ = static_cast<size_t>(h.code_count);
  cache_rec_count_ = static_cast<size_t>(h.rec_count);
  cache_codes_ = reinterpret_cast<const CodeMeta*>(d + h.codes_off);
  cache_recs_ = reinterpret_cast<const LexRec*>(d + h.recs_off);
  cache_code_pool_ =
      reinterpret_cast<const uint16_t*>(d + h.code_pool_off);
  cache_word_pool_ = reinterpret_cast<const char*>(d + h.word_pool_off);
  // 音节拼写表（v2）：换行分隔，0 号空占位。forms 表由它重建。
  if (h.syl_count == 0 || h.syl_names_off + h.syl_names_size > cache.size()) {
    cache.Close();
    return false;
  }
  syl_names.clear();
  syl_names.reserve(static_cast<size_t>(h.syl_count));
  {
    const char* p = reinterpret_cast<const char*>(d + h.syl_names_off);
    const size_t n = static_cast<size_t>(h.syl_names_size);
    size_t start = 0;
    for (size_t i = 0; i <= n; ++i) {
      if (i == n || p[i] == '\n') {
        syl_names.emplace_back(p + start, i - start);
        start = i + 1;
      }
    }
  }
  if (syl_names.size() != static_cast<size_t>(h.syl_count))
    syl_names.resize(static_cast<size_t>(h.syl_count));
  BuildForms();
  from_cache = true;
  return true;
}

bool Engine::Impl::ParseDictFile(
    const std::string& filename,
    std::unordered_map<std::string, int>* visited,
    std::vector<RawEntry>* out) {
  const std::string path = JoinPath(dict_dir, filename);
  const std::string key = NormalizePathKey(path);
  if (visited->count(key)) return true;
  (*visited)[key] = 1;

  char buf[8192];
  std::vector<std::string> header;
  bool header_done = false;
  FILE* f = nullptr;
  if (fopen_s(&f, path.c_str(), "rb") != 0 || !f) {
    error = "open dict failed: " + path;
    return false;
  }
  while (fgets(buf, sizeof(buf), f)) {
    std::string line(buf);
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r'))
      line.pop_back();
    if (Trim(line) == "...") {
      header_done = true;
      break;
    }
    header.push_back(line);
  }
  fclose(f);
  if (!header_done) {
    error = "dict header not terminated: " + path;
    return false;
  }

  // 导入表先加载（Rime 语义：先 import 再自身）
  const std::vector<std::string> imports = HeaderImports(header);
  for (size_t i = 0; i < imports.size(); ++i) {
    std::string name = imports[i];
    if (!EndsWithDictYaml(name)) name += ".dict.yaml";
    if (!ParseDictFile(name, visited, out)) return false;
  }

  if (fopen_s(&f, path.c_str(), "rb") != 0 || !f) {
    error = "reopen dict failed: " + path;
    return false;
  }
  bool in_body = false;
  while (fgets(buf, sizeof(buf), f)) {
    std::string line(buf);
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r'))
      line.pop_back();
    if (!in_body) {
      if (Trim(line) == "...") in_body = true;
      continue;
    }
    if (line.empty() || line[0] == '#') continue;
    const size_t t1 = line.find('\t');
    if (t1 == std::string::npos) continue;
    const size_t t2 = line.find('\t', t1 + 1);
    const std::string word = line.substr(0, t1);
    const std::string reading =
        line.substr(t1 + 1, t2 == std::string::npos ? std::string::npos
                                                    : t2 - t1 - 1);
    std::vector<std::string> syl;
    if (word.empty() || !SplitReading(reading, &syl)) continue;
    if (syl.size() > kMaxWordSyllables) continue;
    std::vector<uint16_t> ids;
    ids.reserve(syl.size());
    for (size_t si = 0; si < syl.size(); ++si) {
      auto it = syl_ids.find(syl[si]);
      uint16_t id = 0;
      if (it == syl_ids.end()) {
        id = static_cast<uint16_t>(syl_names.size());
        syl_names.push_back(syl[si]);
        syl_ids.emplace(syl[si], id);
      } else {
        id = it->second;
      }
      ids.push_back(id);
    }
    if (ids.empty()) continue;
    double wt = 1.0;
    bool have_wt = false;
    if (t2 != std::string::npos) {
      const size_t t3 = line.find('\t', t2 + 1);
      const std::string third =
          line.substr(t2 + 1, t3 == std::string::npos ? std::string::npos
                                                     : t3 - t2 - 1);
      have_wt = ParseDouble(Trim(third), &wt);
    }
    if (!have_wt) {
      // 方案词典无频次列：用 essay.txt 预设词频（引擎编译词典同源）
      auto it = essay_cache.find(word);
      wt = (it == essay_cache.end()) ? 1.0 : std::max(1.0, it->second);
    }
    if (wt <= 0.0) wt = 1.0;
    RawEntry e;
    e.ids = std::move(ids);
    e.word = word;
    e.weight = wt;
    out->push_back(std::move(e));
  }
  fclose(f);
  return true;
}

bool Engine::Impl::BuildFromDicts() {
  std::vector<RawEntry> raw;
  std::unordered_map<std::string, int> visited;
  syl_names.clear();
  syl_names.push_back(std::string());   // 0 号占位
  syl_ids.clear();
  for (size_t i = 0; i < dict_files.size(); ++i) {
    std::string name = dict_files[i];
    if (!EndsWithDictYaml(name)) name += ".dict.yaml";
    if (!ParseDictFile(name, &visited, &raw)) return false;
  }
  // 按音节 ID 序列排序（stable：同序列内保持文件顺序 = 研究脚本的插入序）
  std::stable_sort(raw.begin(), raw.end(), [](const RawEntry& a,
                                              const RawEntry& b) {
    return a.ids < b.ids;
  });

  codes.clear();
  recs.clear();
  code_pool.clear();
  word_pool.clear();
  codes.reserve(raw.size() / 4 + 1);
  recs.reserve(raw.size());
  code_pool.reserve(raw.size() * 5);
  word_pool.reserve(raw.size() * 4);

  size_t i = 0;
  std::vector<std::pair<size_t, double>> group;  // (raw 索引, 权重)
  std::unordered_map<std::string, size_t> seen;  // 词 → group 位置
  while (i < raw.size()) {
    const std::vector<uint16_t>& ids = raw[i].ids;
    size_t j = i;
    group.clear();
    seen.clear();
    while (j < raw.size() && raw[j].ids == ids) {
      auto it = seen.find(raw[j].word);
      if (it == seen.end()) {
        seen.emplace(raw[j].word, group.size());
        group.push_back(std::make_pair(j, raw[j].weight));
      } else if (raw[j].weight > group[it->second].second) {
        group[it->second] = std::make_pair(j, raw[j].weight);
      }
      ++j;
    }
    CodeMeta m;
    m.off = static_cast<uint32_t>(code_pool.size() * sizeof(uint16_t));
    m.len = static_cast<uint32_t>(ids.size());
    m.first = static_cast<uint32_t>(recs.size());
    m.count = static_cast<uint32_t>(group.size());
    code_pool.insert(code_pool.end(), ids.begin(), ids.end());
    for (size_t g = 0; g < group.size(); ++g) {
      const RawEntry& e = raw[group[g].first];
      LexRec r;
      r.word_off = static_cast<uint32_t>(word_pool.size());
      r.word_len = static_cast<uint32_t>(e.word.size());
      r.weight = static_cast<float>(e.weight);
      r.reserved = 0;
      word_pool.insert(word_pool.end(), e.word.begin(), e.word.end());
      recs.push_back(r);
    }
    codes.push_back(m);
    i = j;
  }
  BuildForms();
  return true;
}

// 音节 spelling 形式：全拼 + 简拼（首字母；zh/ch/sh 两字母）。同一拼写可
// 对应多个音节（b → ba/bai/ban/…），查词时以音节 ID 序列为准。
void Engine::Impl::BuildForms() {
  forms.clear();
  for (size_t id = 1; id < syl_names.size(); ++id) {
    const std::string& s = syl_names[id];
    if (s.empty()) continue;
    forms[s].push_back(SylForm{static_cast<uint16_t>(id), 0});
    if (s.size() >= 2) {
      forms[s.substr(0, 1)].push_back(SylForm{static_cast<uint16_t>(id), 1});
      if (s.size() >= 3 && (s[0] == 'z' || s[0] == 'c' || s[0] == 's') &&
          s[1] == 'h')
        forms[s.substr(0, 2)].push_back(SylForm{static_cast<uint16_t>(id), 1});
    }
  }
}

// 首字母索引：词读音各音节首字母串 → 词条（纯简拼 span 直接查）。
// 懒构建（首次 ngram 生成时），1.7M 词约 0.3–0.5s / 60MB；纯简拼长码因此
// 不再走音节前缀 DFS（实测 jttqzm DFS 159ms）。
void Engine::Impl::BuildInitIndex(int first) {
  if (first < 0 || first >= 26 || init_ready[first]) return;
  const size_t nc = code_count();
  const size_t nr = rec_count();
  const CodeMeta* cs = codes_data();
  const LexRec* rs = recs_data();
  const uint16_t* cp = code_pool_data();
  std::vector<InitRec>& v = init_index[first];
  v.clear();
  v.reserve(nr / 16 + 1);
  const char fc = static_cast<char>('a' + first);
  for (size_t c = 0; c < nc; ++c) {
    const CodeMeta& m = cs[c];
    if (m.len == 0 || m.len > kMaxWordSyllables) continue;
    const uint16_t* ids = cp + m.off / 2;
    const uint16_t id0 = ids[0];
    if (id0 == 0 || id0 >= syl_names.size() || syl_names[id0].empty() ||
        syl_names[id0][0] != fc)
      continue;
    std::string key;
    key.reserve(m.len);
    bool ok = true;
    for (uint32_t k = 0; k < m.len; ++k) {
      const uint16_t id = ids[k];
      if (id == 0 || id >= syl_names.size() || syl_names[id].empty()) {
        ok = false;
        break;
      }
      key.push_back(syl_names[id][0]);
    }
    if (!ok) continue;
    const size_t cnt = std::min<size_t>(m.count, nr - m.first);
    for (size_t k = 0; k < cnt; ++k) {
      const LexRec& rec = rs[m.first + k];
      if (static_cast<double>(rec.weight) < 10.0) continue;
      InitRec ir;
      ir.key = key;
      ir.rec = m.first + static_cast<uint32_t>(k);
      v.push_back(std::move(ir));
    }
  }
  std::stable_sort(v.begin(), v.end(),
                   [](const InitRec& a, const InitRec& b) {
                     return a.key < b.key;
                   });
  init_ready[first] = true;
}

bool Engine::Impl::InitRange(const std::string& key, size_t* lo_out,
                             size_t* hi_out) {
  if (key.empty()) return false;
  const int first = static_cast<int>(key[0]) - 'a';
  if (first < 0 || first >= 26) return false;
  if (!init_ready[first]) BuildInitIndex(first);
  const std::vector<InitRec>& v = init_index[first];
  auto lo = std::lower_bound(
      v.begin(), v.end(), key,
      [](const InitRec& a, const std::string& k) { return a.key < k; });
  auto hi = std::upper_bound(
      lo, v.end(), key,
      [](const std::string& k, const InitRec& a) { return k < a.key; });
  *lo_out = static_cast<size_t>(lo - v.begin());
  *hi_out = static_cast<size_t>(hi - v.begin());
  return lo != hi;
}

// 裁剪 = 音节格里可达的最长码前缀（降序，含整码）。全拼/简拼边都算可达；
// 尾部不是任何音节形式（如 `vx`）时裁到最后一个可达边界。显示端仍只注入
// 满覆盖句，partial 句用于前缀确认的概率表。
std::vector<std::string> Engine::Impl::TrimPrefixes(
    const std::string& code, const SylGraph& graph) const {
  std::vector<std::string> out;
  if (code.empty()) return out;
  const size_t n = code.size();
  std::vector<char> reach(n + 1, 0);
  reach[0] = 1;
  for (size_t i = 0; i < n; ++i) {
    if (!reach[i]) continue;
    const std::vector<SylEdge>& es = graph.edges[i];
    for (size_t k = 0; k < es.size(); ++k)
      if (es[k].end <= n) reach[es[k].end] = 1;
  }
  for (size_t i = n; i > 0; --i)
    if (reach[i]) out.push_back(code.substr(0, i));
  if (out.empty()) out.push_back(code);   // 无任何音节边：原码
  return out;
}

bool Engine::Impl::WriteCache() const {
  if (cache_path.empty()) return false;
  std::string syl_blob;
  for (size_t i = 0; i < syl_names.size(); ++i) {
    if (i) syl_blob.push_back('\n');
    syl_blob += syl_names[i];
  }
  CacheHeader h;
  std::memset(&h, 0, sizeof(h));
  std::memcpy(h.magic, kCacheMagic, 8);
  h.version = kCacheVersion;
  h.code_count = codes.size();
  h.rec_count = recs.size();
  h.codes_off = sizeof(CacheHeader);
  h.recs_off = (h.codes_off + codes.size() * sizeof(CodeMeta) + 7) & ~7ull;
  h.code_pool_off = (h.recs_off + recs.size() * sizeof(LexRec) + 7) & ~7ull;
  h.code_pool_size = code_pool.size() * sizeof(uint16_t);
  h.word_pool_off = (h.code_pool_off + h.code_pool_size + 7) & ~7ull;
  h.word_pool_size = word_pool.size();
  h.syl_names_off = (h.word_pool_off + word_pool.size() + 7) & ~7ull;
  h.syl_names_size = syl_blob.size();
  h.syl_count = syl_names.size();

  FILE* f = nullptr;
  if (fopen_s(&f, cache_path.c_str(), "wb") != 0 || !f) return false;
  bool ok = fwrite(&h, sizeof(h), 1, f) == 1;
  if (ok) ok = fwrite(codes.data(), sizeof(CodeMeta), codes.size(), f) ==
              codes.size();
  if (ok) {
    const long pos = ftell(f);
    if (pos >= 0 && static_cast<uint64_t>(pos) < h.recs_off) {
      std::vector<char> pad(static_cast<size_t>(h.recs_off - pos), 0);
      ok = fwrite(pad.data(), 1, pad.size(), f) == pad.size();
    }
  }
  if (ok) ok = fwrite(recs.data(), sizeof(LexRec), recs.size(), f) ==
              recs.size();
  if (ok) {
    const long pos = ftell(f);
    if (pos >= 0 && static_cast<uint64_t>(pos) < h.code_pool_off) {
      std::vector<char> pad(static_cast<size_t>(h.code_pool_off - pos), 0);
      ok = fwrite(pad.data(), 1, pad.size(), f) == pad.size();
    }
  }
  if (ok && !code_pool.empty())
    ok = fwrite(code_pool.data(), sizeof(uint16_t), code_pool.size(), f) ==
         code_pool.size();
  if (ok) {
    const long pos = ftell(f);
    if (pos >= 0 && static_cast<uint64_t>(pos) < h.word_pool_off) {
      std::vector<char> pad(static_cast<size_t>(h.word_pool_off - pos), 0);
      ok = fwrite(pad.data(), 1, pad.size(), f) == pad.size();
    }
  }
  if (ok && !word_pool.empty())
    ok = fwrite(word_pool.data(), 1, word_pool.size(), f) == word_pool.size();
  if (ok) {
    const long pos = ftell(f);
    if (pos >= 0 && static_cast<uint64_t>(pos) < h.syl_names_off) {
      std::vector<char> pad(static_cast<size_t>(h.syl_names_off - pos), 0);
      ok = fwrite(pad.data(), 1, pad.size(), f) == pad.size();
    }
  }
  if (ok && !syl_blob.empty())
    ok = fwrite(syl_blob.data(), 1, syl_blob.size(), f) == syl_blob.size();
  fclose(f);
  return ok;
}

namespace {
// 音节 ID 序列比较：字典序，短序列 < 其扩展（前缀区间二分用）。
int CompareSeq(const CodeMeta& m, const uint16_t* pool, const uint16_t* ids,
               size_t len) {
  const uint16_t* p = pool + m.off / 2;
  const size_t n = std::min<size_t>(m.len, len);
  for (size_t i = 0; i < n; ++i) {
    if (p[i] != ids[i]) return p[i] < ids[i] ? -1 : 1;
  }
  if (m.len < len) return -1;
  if (m.len > len) return 1;
  return 0;
}
}  // namespace

bool Engine::Impl::FindSeq(const uint16_t* ids, size_t len, uint32_t* first,
                           uint32_t* count) const {
  const CodeMeta* cs = codes_data();
  const uint16_t* pool = code_pool_data();
  const size_t total = code_count();
  size_t lo = 0;
  size_t hi = total;
  while (lo < hi) {
    const size_t mid = (lo + hi) / 2;
    if (CompareSeq(cs[mid], pool, ids, len) < 0)
      lo = mid + 1;
    else
      hi = mid;
  }
  if (lo < total && CompareSeq(cs[lo], pool, ids, len) == 0) {
    *first = cs[lo].first;
    *count = cs[lo].count;
    return true;
  }
  return false;
}

bool Engine::Impl::SeqRange(const uint16_t* ids, size_t len, size_t* lo_out,
                            size_t* hi_out) const {
  const CodeMeta* cs = codes_data();
  const uint16_t* pool = code_pool_data();
  const size_t total = code_count();
  size_t lo = 0;
  size_t hi = total;
  while (lo < hi) {
    const size_t mid = (lo + hi) / 2;
    if (CompareSeq(cs[mid], pool, ids, len) < 0)
      lo = mid + 1;
    else
      hi = mid;
  }
  size_t u = lo;
  size_t uhi = total;
  while (u < uhi) {
    const size_t mid = (u + uhi) / 2;
    if (CompareSeq(cs[mid], pool, ids, len) <= 0)
      u = mid + 1;
    else
      uhi = mid;
  }
  *lo_out = lo;
  *hi_out = u;
  return lo < u;
}

SylGraph Engine::Impl::BuildGraph(const std::string& code) const {
  SylGraph g;
  const int n = static_cast<int>(code.size());
  g.edges.resize(static_cast<size_t>(n) + 1);
  if (n <= 0 || forms.empty()) return g;

  // 全拼/简拼边：每个位置按 spelling 形式表枚举（全拼 + 首字母 + zh/ch/sh）。
  for (int i = 0; i < n; ++i) {
    for (int l = 1; l <= 6 && i + l <= n; ++l) {
      auto it = forms.find(code.substr(static_cast<size_t>(i),
                                       static_cast<size_t>(l)));
      if (it == forms.end()) continue;
      for (size_t k = 0; k < it->second.size(); ++k) {
        const SylForm& f = it->second[k];
        SylEdge e;
        e.end = static_cast<uint16_t>(i + l);
        e.syl = f.syl;
        e.type = f.type;
        g.edges[static_cast<size_t>(i)].push_back(e);
      }
    }
  }

  // 镜像 librime：整码存在全拼路径时只保留全拼边（简拼/补全路径被剪掉），
  // 保证「完全打全拼」的输入与旧版逐位一致；混合/纯简拼才启用缩写边。
  std::vector<char> reach(n + 1, 0);
  reach[0] = 1;
  for (int i = 0; i < n; ++i) {
    if (!reach[static_cast<size_t>(i)]) continue;
    for (size_t k = 0; k < g.edges[static_cast<size_t>(i)].size(); ++k) {
      const SylEdge& e = g.edges[static_cast<size_t>(i)][k];
      if (e.type == 0) reach[e.end] = 1;
    }
  }
  if (reach[static_cast<size_t>(n)]) {
    g.normal_only = true;
    for (size_t i = 0; i <= static_cast<size_t>(n); ++i) {
      std::vector<SylEdge>& es = g.edges[i];
      es.erase(std::remove_if(es.begin(), es.end(),
                              [](const SylEdge& e) { return e.type != 0; }),
               es.end());
    }
  }

  // 是否存在「消费 ≥2 字母的全拼边」：没有 = 整码只能是简拼/单字母音节，
  // 词边可全由首字母索引给出，跳过音节前缀 DFS（纯简拼长码的关键提速）。
  g.has_multi_normal = false;
  for (size_t i = 0; i <= static_cast<size_t>(n); ++i) {
    const std::vector<SylEdge>& es = g.edges[i];
    for (size_t k = 0; k < es.size(); ++k) {
      if (es[k].type == 0 && es[k].end > i + 1) {
        g.has_multi_normal = true;
        break;
      }
    }
    if (g.has_multi_normal) break;
  }

  // 最远可达位置 + 最大/最小音节数（min_syllables 门 / 裁剪用）。
  // 门用**最小**音节数：同一码可能有退化的多音节切分（jintiantq 可切 4 或
  // 6 音节），取最小 = 最贴近用户意图的切分，避免简拼短句被误判成「长句」。
  std::vector<char> ok(n + 1, 0);
  std::vector<int> smax(n + 1, -1);
  std::vector<int> smin(n + 1, 1 << 28);
  ok[0] = 1;
  smax[0] = 0;
  smin[0] = 0;
  int farthest = 0;
  for (int i = 0; i < n; ++i) {
    if (!ok[static_cast<size_t>(i)]) continue;
    for (size_t k = 0; k < g.edges[static_cast<size_t>(i)].size(); ++k) {
      const SylEdge& e = g.edges[static_cast<size_t>(i)][k];
      ok[e.end] = 1;
      if (smax[static_cast<size_t>(i)] >= 0 &&
          smax[static_cast<size_t>(i)] + 1 > smax[e.end])
        smax[e.end] = smax[static_cast<size_t>(i)] + 1;
      if (smin[static_cast<size_t>(i)] + 1 < smin[e.end])
        smin[e.end] = smin[static_cast<size_t>(i)] + 1;
      if (e.end > farthest) farthest = e.end;
    }
  }
  g.farthest = farthest;
  g.nsyl_max = smax[static_cast<size_t>(farthest)];
  g.nsyl_min = smin[static_cast<size_t>(farthest)] < (1 << 28)
                   ? smin[static_cast<size_t>(farthest)]
                   : 0;
  return g;
}

Engine::Engine() : impl_(new Impl) {}
Engine::~Engine() { delete impl_; }

bool Engine::Load(const std::string& gram_path,
                  const std::string& dict_dir,
                  const std::vector<std::string>& dict_files,
                  const std::string& essay_path,
                  const std::string& cache_path) {
  std::lock_guard<std::mutex> lock(impl_->mu);
  impl_->error.clear();
  impl_->status.clear();
  impl_->gram_path = gram_path;
  impl_->dict_dir = dict_dir;
  impl_->dict_files = dict_files;
  impl_->essay_path = essay_path;
  impl_->cache_path = cache_path;
  impl_->from_cache = false;
  impl_->codes.clear();
  impl_->recs.clear();
  impl_->code_pool.clear();
  impl_->word_pool.clear();
  impl_->syl_names.clear();
  impl_->syl_ids.clear();
  impl_->forms.clear();
  for (int i = 0; i < 26; ++i) {
    impl_->init_index[i].clear();
    impl_->init_ready[i] = false;
  }
  impl_->cache.Close();
  if (!gram_path.empty()) {
    std::string err;
    if (!impl_->gram.Open(gram_path, &err)) {
      impl_->error = err;
      return false;
    }
    impl_->have_gram = true;
  } else {
    impl_->have_gram = false;
  }

  bool cache_ok = impl_->LoadCache();
  if (!cache_ok) {
    impl_->essay_cache.clear();
    if (!essay_path.empty()) impl_->essay_cache = LoadEssay(essay_path);
    if (!impl_->BuildFromDicts()) return false;
    // 首次构建后落缓存（安装器若已预构建则不会走到这里）
    impl_->WriteCache();
  }
  char buf[768];
  _snprintf_s(buf, sizeof(buf), _TRUNCATE,
              "gram=%s(%s units=%zu) lex=%s entries=%zu codes=%zu essay=%zu",
              gram_path.empty() ? "-" : gram_path.c_str(),
              impl_->gram.version().c_str(), impl_->gram.units(),
              cache_ok ? "cache" : "yaml", impl_->rec_count(),
              impl_->code_count(), impl_->essay_cache.size());
  impl_->status = buf;
  return true;
}

bool Engine::ready() const { return impl_->rec_count() > 0; }

const std::string& Engine::error() const { return impl_->error; }

std::string Engine::status() const {
  std::lock_guard<std::mutex> lock(impl_->mu);
  char buf[224];
  _snprintf_s(buf, sizeof(buf), _TRUNCATE,
              "%s; incr: fresh=%llu resume=%llu memo=%llu last=%.2fms "
              "code=%d reuse=%d",
              impl_->status.c_str(), impl_->incr_fresh, impl_->incr_resume,
              impl_->incr_memo, impl_->incr_ms_last, impl_->incr_n_last,
              impl_->incr_m_last);
  return buf;
}

namespace {

// 检查点保留上限（2026-11-27 与输入闸 128 对齐；旧 48）：超长码不建检查
// 点（增量退化为全量，结果不变）；恢复侧不受限——旧检查点 ≤128 位仍可续
// 打到更长码。128 位检查点 ≈ 4k 条目 / 1–2MB。
constexpr int kSessionMaxCode = 128;

bool ParamsEqual(const Params& a, const Params& b) {
  return a.beam == b.beam && a.topk == b.topk && a.ctx_tail == b.ctx_tail &&
         a.max_len == b.max_len && a.min_len == b.min_len &&
         a.collocation_penalty == b.collocation_penalty &&
         a.non_collocation_penalty == b.non_collocation_penalty &&
         a.weak_collocation_penalty == b.weak_collocation_penalty &&
         a.rear_penalty == b.rear_penalty && a.min_weight == b.min_weight &&
         a.max_edges == b.max_edges &&
         a.max_edges_abbrev == b.max_edges_abbrev &&
         a.min_syllables == b.min_syllables;
}

std::string ContextTail(const std::string& context, int ctx_tail) {
  const std::vector<uint32_t> cps = Utf8ToCodepoints(context);
  const size_t tail_n = static_cast<size_t>(std::max(0, ctx_tail));
  const size_t begin = cps.size() > tail_n ? cps.size() - tail_n : 0;
  return CodepointsToUtf8(cps, begin, cps.size());
}

}  // namespace

// 组句 beam 核：冷路径与增量恢复共用（sess=null = 纯冷路径，行为与旧
// Generate 逐位一致）。恢复时复用旧位 0..m-1 剪枝 beam（Phase A 只补尾部
// 边），再从 m 起跑原循环（Phase B）；*m_used = 复用位数。检查点回写与
// 同输入 memo 也在本函数收尾。
std::vector<Sentence> Engine::Impl::GenerateCore(
    const std::string& code, const SylGraph& graph,
    const std::string& prev_tail, const Params& p, Session* sess,
    int* m_used) {
  std::vector<Sentence> out;
  const int n = static_cast<int>(code.size());
  *m_used = 0;
  if (n <= 0 || rec_count() == 0) return out;
  // 启动条件（2026-11-30 用户定案）：音节数太少时「句子就是词」，ngram
  // 不参与——交给引擎候选 + CE/用户词频融合。min_syllables=0 关闭该门
  //（研究/对拍用）。音节数按音节格上最远可达路径计。
  if (p.min_syllables > 0 && graph.nsyl_min < p.min_syllables) return out;

  const LexRec* recs = recs_data();
  const char* word_pool = word_pool_data();

  struct Node {
    double score = 0.0;
    int parent = -1;
    std::string text;
    std::string word;
    int code_j = 0;
  };
  std::vector<Node> nodes;
  std::vector<std::vector<int>> states(static_cast<size_t>(n) + 1);

  // ── 增量恢复：旧位剪枝 beam 原样搬入工作 arena（下标 1:1 对应检查点）──
  int m = 0;
  if (sess && sess->valid &&
      sess->normal_only == graph.normal_only &&
      sess->prev_code.size() <= static_cast<size_t>(n) &&
      sess->prev_code.size() <= static_cast<size_t>(kSessionMaxCode) &&
      std::memcmp(sess->prev_code.data(), code.data(),
                  sess->prev_code.size()) == 0 &&
      sess->prev_tail == prev_tail && ParamsEqual(sess->params, p)) {
    m = static_cast<int>(sess->prev_code.size());
    nodes.reserve(sess->nodes.size() + 64);
    for (const SessionCNode& cn : sess->nodes) {
      Node nd;
      nd.score = cn.score;
      nd.parent = cn.parent;
      nd.text = cn.text;
      nd.word = cn.word;
      nd.code_j = cn.code_j;
      nodes.push_back(std::move(nd));
    }
    for (int i = 0; i < m; ++i) {
      std::vector<int>& st = states[static_cast<size_t>(i)];
      st.reserve(static_cast<size_t>(sess->pos_count[static_cast<size_t>(i)]));
      for (int k = 0; k < sess->pos_count[static_cast<size_t>(i)]; ++k)
        st.push_back(sess->pos_begin[static_cast<size_t>(i)] + k);
    }
    *m_used = m;
  }
  if (m == 0) {
    nodes.reserve(4096);
    nodes.push_back(Node());
    states[0].push_back(0);
  }

  std::unordered_map<std::string, double> query_cache;
  std::unordered_map<std::string, std::vector<uint32_t>> word_cps_cache;
  const size_t gram_n =
      static_cast<size_t>(std::max(0, std::min(8, p.max_len - 1)));
  bool valve = false;

  // 音节格 → 词边（2026-11-30 标准组句）：从起点 i 做「音节前缀 DFS」，
  // 用 SeqRange 按音节 ID 序列前缀剪枝，命中词条即产出一条边（end = 码位，
  // penalty = 简拼路径累计罚分）。边按先验 log(wt)-log(1e8)+penalty 去重/
  // 排序/限边；含简拼的 span 用 max_edges_abbrev（默认 20，青简口径），
  // 全拼 span 用 max_edges（生产 8）。
  struct Edge {
    uint32_t rec = 0;      // recs 下标
    double penalty = 0.0;  // 简拼路径累计罚分（≤0）
  };
  std::vector<std::vector<Edge>> edges_end(static_cast<size_t>(n) + 1);
  auto edge_prior = [&](const LexRec& r, double pen) {
    return std::log(std::max(static_cast<double>(r.weight), 1e-6)) -
           kLogScale + pen;
  };
  auto build_edges = [&](int i) {
#ifdef NGRAM_DBG
    const int i0 = i;
#endif
    for (size_t k = 0; k < edges_end.size(); ++k) edges_end[k].clear();
    const CodeMeta* cs = codes_data();
    const uint16_t* pool = code_pool_data();
    auto push_edge = [&](int end, uint32_t rec, double pen) {
      const LexRec& lr = recs[rec];
      if (static_cast<double>(lr.weight) < p.min_weight) return;
      std::vector<Edge>& bucket = edges_end[static_cast<size_t>(end)];
      bucket.push_back(Edge{rec, pen});
      if (bucket.size() > 512) {   // 大词族 span：先粗剪，防爆内存
        std::stable_sort(bucket.begin(), bucket.end(),
                         [&](const Edge& a, const Edge& b) {
                           return edge_prior(recs[a.rec], a.penalty) >
                                  edge_prior(recs[b.rec], b.penalty);
                         });
        bucket.resize(256);
      }
    };
    // 纯简拼 span：首字母串直接查（每个字母 = 一个音节）。无全拼路径可走
    //（!has_multi_normal）时完全跳过下面的音节前缀 DFS。
    if (!graph.normal_only) {
      for (int j = i + 1;
           j <= n && (j - i) <= static_cast<int>(kMaxWordSyllables); ++j) {
        const std::string key =
            code.substr(static_cast<size_t>(i), static_cast<size_t>(j - i));
        size_t lo = 0, hi = 0;
        if (!InitRange(key, &lo, &hi)) continue;
        const double pen = kAbbrevPenalty * (j - i);
        const std::vector<InitRec>& iv =
            init_index[static_cast<size_t>(key[0] - 'a')];
        for (size_t k = lo; k < hi; ++k) push_edge(j, iv[k].rec, pen);
      }
    }
    // 当前码位的「音节 ID → (码位 end, 边类型)」表（同一音节可由全拼/简拼
    // 多种拼写键入）。
    std::vector<std::unordered_map<uint16_t, std::vector<std::pair<uint16_t,
                                                                   uint8_t>>>>
        by_syl(static_cast<size_t>(n) + 1);
    auto ensure_syl = [&](int pos) {
      if (!by_syl[static_cast<size_t>(pos)].empty() ||
          graph.edges[static_cast<size_t>(pos)].empty())
        return;
      const std::vector<SylEdge>& es = graph.edges[static_cast<size_t>(pos)];
      for (size_t k = 0; k < es.size(); ++k) {
        by_syl[static_cast<size_t>(pos)][es[k].syl].push_back(
            std::make_pair(es[k].end, es[k].type));
      }
    };
    struct NextBlock {
      uint16_t syl;
      size_t lo;
      size_t hi;
    };
    std::vector<NextBlock> blocks;
    int visits = 0;
    // 在已排序的音节序列数组上按「下一个音节 ID」分块遍历（等价于音节 trie，
    // 不需要真的建 trie）。块 [lo,hi) 内：len==depth 的精确前缀排在块首，
    // 其后是各 next-ID 的扩展序列。只沿「码位上有对应拼写形式」的音节走。
    std::function<void(size_t, size_t, size_t, int, double)> dfs =
        [&](size_t lo, size_t hi, size_t depth, int pos, double pen) {
          if (depth >= kMaxWordSyllables || visits > 200000) return;
          ensure_syl(pos);
          if (by_syl[static_cast<size_t>(pos)].empty()) return;
          std::vector<NextBlock> my_blocks;   // 递归各层独立，勿共享
#ifdef NGRAM_DBG
          if (depth == 0) {
            for (auto& kv : by_syl[static_cast<size_t>(pos)])
              fprintf(stderr, "[bysyl] id=%u edges=%zu\n",
                      (unsigned)kv.first, kv.second.size());
          }
#endif
          size_t q0 = lo;
          while (q0 < hi) {
            const CodeMeta& m = cs[q0];
            if (m.len <= depth) {   // 精确前缀（长度 == depth）排在块首
              ++q0;
              continue;
            }
            const uint16_t id =
                pool[m.off / 2 + static_cast<size_t>(depth)];
            size_t a = q0;
            size_t b = hi;
            while (a < b) {
              const size_t mid = (a + b) / 2;
              const CodeMeta& mm = cs[mid];
              const uint32_t v =
                  (mm.len > depth) ? pool[mm.off / 2 + depth] : 0;
              if (v <= id)
                a = mid + 1;
              else
                b = mid;
            }
            my_blocks.push_back(NextBlock{id, q0, a});
            q0 = a;
          }
          for (size_t bi = 0; bi < my_blocks.size(); ++bi) {
            const NextBlock& bl = my_blocks[bi];
#ifdef NGRAM_DBG
            if (depth == 0) {
              fprintf(stderr,
                      "[root] block=%zu syl=%u lo=%zu hi=%zu len=%u\n",
                      bi, (unsigned)bl.syl, bl.lo, bl.hi, cs[bl.lo].len);
            }
#endif
#ifdef NGRAM_DBG
            if (depth == 0 && i0 == 0 &&
                (bl.syl >= 140 && bl.syl <= 144))
              fprintf(stderr, "[blk] i=%d syl=%u lo=%zu hi=%zu len=%u\n",
                      i0, (unsigned)bl.syl, bl.lo, bl.hi, cs[bl.lo].len);
#endif
            auto it = by_syl[static_cast<size_t>(pos)].find(bl.syl);
            if (it == by_syl[static_cast<size_t>(pos)].end()) continue;
#ifdef NGRAM_DBG
            if (depth == 0 && i0 == 0)
              fprintf(stderr, "[hit] i=%d syl=%u end0=%u len=%u\n", i0,
                      (unsigned)bl.syl, (unsigned)it->second[0].first,
                      cs[bl.lo].len);
#endif
            for (size_t ei = 0; ei < it->second.size(); ++ei) {
              const uint16_t end = it->second[ei].first;
              const uint8_t type = it->second[ei].second;
              ++visits;
              const double np = pen + (type ? kAbbrevPenalty : 0.0);
              // 精确词序列 = 块首 len == depth+1 的条目（每序列一个 CodeMeta）。
              if (cs[bl.lo].len == depth + 1) {
                const CodeMeta& m = cs[bl.lo];
                const size_t cnt = std::min<size_t>(m.count, rec_count());
                for (size_t r = 0; r < cnt; ++r)
                  push_edge(end, m.first + static_cast<uint32_t>(r), np);
              }
              if (end < n) dfs(bl.lo, bl.hi, depth + 1, end, np);
            }
          }
        };
    if (graph.has_multi_normal) dfs(0, code_count(), 0, i, 0.0);
#ifdef NGRAM_DBG
    if (i == 0) {
      fprintf(stderr, "[edge] normal_only=%d n=%d nsyl_max=%d nsyl_min=%d\n",
              (int)graph.normal_only, n, graph.nsyl_max, graph.nsyl_min);
      for (int j = 1; j <= n; ++j) {
        const std::vector<Edge>& v = edges_end[static_cast<size_t>(j)];
        if (v.empty()) continue;
        fprintf(stderr, "[edge] end=%d cnt=%zu top:", j, v.size());
        for (size_t k = 0; k < v.size() && k < 30; ++k) {
          const LexRec& rec = recs[v[k].rec];
          fprintf(stderr, " %.*s(%.1f,pen=%.2f)",
                  (int)rec.word_len, word_pool + rec.word_off,
                  (double)rec.weight, v[k].penalty);
        }
        fprintf(stderr, "\n");
      }
    }
#endif
    // 每 end：同词多路径取最优先验 → 按先验降序 → 限边。
    for (int j = i + 1; j <= n; ++j) {
      std::vector<Edge>& v = edges_end[static_cast<size_t>(j)];
      if (v.empty()) continue;
      bool has_abbrev = false;
      for (size_t k = 0; k < v.size(); ++k)
        if (v[k].penalty < -1e-9) {
          has_abbrev = true;
          break;
        }
      std::unordered_map<std::string, size_t> seen;
      std::vector<Edge> ded;
      std::vector<double> prior;
      ded.reserve(v.size());
      prior.reserve(v.size());
      for (size_t k = 0; k < v.size(); ++k) {
        const Edge& e = v[k];
        const LexRec& rec = recs[e.rec];
        const std::string w(word_pool + rec.word_off, rec.word_len);
        const double pr = edge_prior(rec, e.penalty);
        auto it = seen.find(w);
        if (it == seen.end()) {
          seen.emplace(w, ded.size());
          ded.push_back(e);
          prior.push_back(pr);
        } else if (pr > prior[it->second]) {
          ded[it->second] = e;
          prior[it->second] = pr;
        }
      }
      std::vector<size_t> ord(ded.size());
      for (size_t k = 0; k < ord.size(); ++k) ord[k] = k;
      std::stable_sort(ord.begin(), ord.end(), [&](size_t a, size_t b) {
        return prior[a] > prior[b];
      });
      int limit = p.max_edges;
      if (has_abbrev && p.max_edges_abbrev > limit)
        limit = p.max_edges_abbrev;
      size_t keep = ord.size();
      if (limit > 0 && keep > static_cast<size_t>(limit))
        keep = static_cast<size_t>(limit);
      std::vector<Edge> trimmed;
      trimmed.reserve(keep);
      for (size_t k = 0; k < keep; ++k) trimmed.push_back(ded[ord[k]]);
      v.swap(trimmed);
    }
  };

  // 单个已剪枝状态的展开：j ∈ [j_lo, n]。cn 非空 = 恢复路径（ctx 派生量
  // 取检查点，免重导）；is_rear = (j == n) 计入查询键与 gram 查询。
  auto expand_state = [&](int i, size_t s, int j_lo, const SessionCNode* cn) {
    const int cur_idx = states[static_cast<size_t>(i)][s];
    // 注意：nodes.push_back 会让引用失效——当前节点必须按值取用
    const double cur_score = nodes[cur_idx].score;
    const std::string cur_text = nodes[cur_idx].text;
    std::string ctx_key;
    std::vector<uint8_t> ctx_enc;
    size_t ctx_len = 0;
    if (cn) {
      ctx_key = cn->ctx_key;
      ctx_enc = cn->ctx_enc;
      ctx_len = cn->ctx_len;
    } else {
      const std::vector<uint32_t> full_cps =
          Utf8ToCodepoints(prev_tail + cur_text);
      const size_t keep =
          full_cps.size() > gram_n ? full_cps.size() - gram_n : 0;
      ctx_enc = EncodeCodepoints(full_cps, keep, full_cps.size());
      ctx_len = full_cps.size() - keep;
      ctx_key = CodepointsToUtf8(full_cps, keep, full_cps.size());
    }

    for (int j = j_lo; j <= n; ++j) {
      const std::vector<Edge>& es = edges_end[static_cast<size_t>(j)];
      for (size_t ei = 0; ei < es.size(); ++ei) {
        const Edge& ed = es[ei];
        const LexRec& rec = recs[ed.rec];
        const std::string word(word_pool + rec.word_off, rec.word_len);
        std::string qkey = ctx_key;
        qkey.push_back('\x1f');
        qkey += word;
        qkey.push_back(j == n ? '1' : '0');
        double qv = 0.0;
        auto qit = query_cache.find(qkey);
        if (qit != query_cache.end()) {
          qv = qit->second;
        } else {
          if (have_gram) {
            auto wit = word_cps_cache.find(word);
            if (wit == word_cps_cache.end()) {
              wit = word_cps_cache.emplace(word, Utf8ToCodepoints(word)).first;
            }
            const std::vector<uint32_t>& wcps = wit->second;
            const size_t wend = std::min(wcps.size(), gram_n);
            const std::vector<uint8_t> wenc =
                EncodeCodepoints(wcps, 0, wend);
            qv = gram.Query(ctx_enc, ctx_len, wenc, wend, j == n, p);
          }
          query_cache.emplace(qkey, qv);
        }
        Node child;
        child.score = cur_score + edge_prior(rec, ed.penalty) + qv;
        child.parent = cur_idx;
        child.text = cur_text + word;
        child.word = word;
        child.code_j = j;
        nodes.push_back(child);
        states[static_cast<size_t>(j)].push_back(
            static_cast<int>(nodes.size() - 1));
      }
    }
  };

  // ── Phase A：旧位 0..m-1 只补尾部边（j ≥ m；j > i 的旧边已在检查点里）──
  for (int i = 0; i < m && !valve; ++i) {
    if (states[static_cast<size_t>(i)].empty()) continue;
    build_edges(i);
    const int j_lo = std::max(m, i + 1);
    for (size_t s = 0; s < states[static_cast<size_t>(i)].size(); ++s) {
      expand_state(i, s, j_lo, &sess->nodes[states[static_cast<size_t>(i)][s]]);
    }
    if (nodes.size() > 4000000) valve = true;  // 安全阀（异常输入）
  }

  // ── Phase B：从 m 起跑原循环（冷路径 m=0 = 全量）──
  for (int i = m; i < n && !valve; ++i) {
    if (states[static_cast<size_t>(i)].empty()) continue;
    // 位内去重（同文本保最高分）+ 截断 beam（稳定排序，同分保插入序）
    // 插入序与 Python dict 一致：同文本首次出现的位置不变、只更新为更高分项。
    std::unordered_map<std::string, size_t> pos;
    std::vector<int> kept;
    pos.reserve(states[static_cast<size_t>(i)].size() * 2);
    kept.reserve(states[static_cast<size_t>(i)].size());
    for (size_t k = 0; k < states[static_cast<size_t>(i)].size(); ++k) {
      const int idx = states[static_cast<size_t>(i)][k];
      auto it = pos.find(nodes[idx].text);
      if (it == pos.end()) {
        pos.emplace(nodes[idx].text, kept.size());
        kept.push_back(idx);
      } else if (nodes[idx].score > nodes[kept[it->second]].score) {
        kept[it->second] = idx;
      }
    }
    std::stable_sort(kept.begin(), kept.end(), [&](int a, int b) {
      return nodes[a].score > nodes[b].score;
    });
    if (static_cast<int>(kept.size()) > p.beam) kept.resize(p.beam);
    states[static_cast<size_t>(i)].swap(kept);

    build_edges(i);
    for (size_t s = 0; s < states[static_cast<size_t>(i)].size(); ++s) {
      expand_state(i, s, i + 1, nullptr);
    }
    if (nodes.size() > 4000000) valve = true;
  }

  std::vector<int>& finals = states[static_cast<size_t>(n)];
  if (!finals.empty()) {
    // 末位去重：同文本保最高分，插入序 = 首次出现在 finals 的顺序（同 Python）
    std::unordered_map<std::string, size_t> pos;
    std::vector<int> ranked;
    pos.reserve(finals.size() * 2);
    ranked.reserve(finals.size());
    for (size_t k = 0; k < finals.size(); ++k) {
      const int idx = finals[k];
      auto it = pos.find(nodes[idx].text);
      if (it == pos.end()) {
        pos.emplace(nodes[idx].text, ranked.size());
        ranked.push_back(idx);
      } else if (nodes[idx].score > nodes[ranked[it->second]].score) {
        ranked[it->second] = idx;
      }
    }
    std::stable_sort(ranked.begin(), ranked.end(), [&](int a, int b) {
      return nodes[a].score > nodes[b].score;
    });
    if (static_cast<int>(ranked.size()) > p.topk) ranked.resize(p.topk);
    for (size_t r = 0; r < ranked.size(); ++r) {
      Sentence s;
      s.score = nodes[ranked[r]].score;
      s.text = nodes[ranked[r]].text;
      for (int idx = ranked[r]; idx > 0; idx = nodes[idx].parent) {
        Sentence::Word w;
        w.word = nodes[idx].word;
        w.code_end = nodes[idx].code_j;
        s.words.push_back(w);
      }
      std::reverse(s.words.begin(), s.words.end());
      out.push_back(s);
    }
  }

  // ── 检查点回写 + 同输入 memo（阀值触发/超长码不建）──
  if (sess) {
    if (!valve && n <= kSessionMaxCode) {
      std::vector<int> remap(nodes.size(), -1);
      sess->nodes.clear();
      sess->pos_begin.clear();
      sess->pos_count.clear();
      // 只收各位剪枝 beam（≤ n×beam + 根）；工作 arena 的未存活子节点不收
      sess->nodes.reserve(1 + static_cast<size_t>(n) *
                                    static_cast<size_t>(std::max(0, p.beam)));
      bool cap_ok = true;
      for (int i = 0; i < n && cap_ok; ++i) {
        sess->pos_begin.push_back(static_cast<int>(sess->nodes.size()));
        int cnt = 0;
        for (size_t k = 0; k < states[static_cast<size_t>(i)].size(); ++k) {
          const int idx = states[static_cast<size_t>(i)][k];
          const Node& nd = nodes[idx];
          SessionCNode cn;
          cn.score = nd.score;
          cn.text = nd.text;
          cn.word = nd.word;
          cn.code_j = nd.code_j;
          if (nd.parent >= 0) {
            cn.parent = remap[static_cast<size_t>(nd.parent)];
            if (cn.parent < 0) {  // 防御：parent 恒为已存剪枝条目或根
              cap_ok = false;
              break;
            }
          }
          const std::vector<uint32_t> full_cps =
              Utf8ToCodepoints(prev_tail + nd.text);
          const size_t keep =
              full_cps.size() > gram_n ? full_cps.size() - gram_n : 0;
          cn.ctx_enc = EncodeCodepoints(full_cps, keep, full_cps.size());
          cn.ctx_len = full_cps.size() - keep;
          cn.ctx_key = CodepointsToUtf8(full_cps, keep, full_cps.size());
          remap[static_cast<size_t>(idx)] =
              static_cast<int>(sess->nodes.size());
          sess->nodes.push_back(std::move(cn));
          ++cnt;
        }
        sess->pos_count.push_back(cnt);
      }
      if (cap_ok) {
        sess->prev_code = code;
        sess->normal_only = graph.normal_only;
        sess->prev_tail = prev_tail;
        sess->params = p;
        sess->valid = true;
      } else {
        sess->valid = false;
      }
    } else {
      sess->valid = false;
    }
    if (!valve) {
      sess->last_out = out;
      sess->last_code = code;
      sess->last_tail = prev_tail;
      sess->last_params = p;
      sess->have_last = true;
    }
  }
  return out;
}

// 组句空键裁剪开关（2026-11-29）：码尾不完整音节裁到最后一个完整音节。
// A/B：RIME_LLM_NGRAM_TRIM=0 关闭（回旧「整码必须满覆盖」行为）。
static bool NgramTrimOn() {
  static const bool on = [] {
    char buf[8];
    size_t needed = 0;
    if (getenv_s(&needed, buf, sizeof(buf), "RIME_LLM_NGRAM_TRIM") == 0 &&
        needed > 0 && buf[0] == '0')
      return false;
    return true;
  }();
  return on;
}

#ifdef NGRAM_DBG
std::vector<uint16_t> Engine::DebugWordIds(const std::string& word) const {
  std::lock_guard<std::mutex> lock(impl_->mu);
  const size_t nc = impl_->code_count();
  const size_t nr = impl_->rec_count();
  const CodeMeta* cs = impl_->codes_data();
  const LexRec* rs = impl_->recs_data();
  const uint16_t* cp = impl_->code_pool_data();
  const char* wp = impl_->word_pool_data();
  std::vector<uint16_t> out;
  for (size_t c = 0; c < nc; ++c) {
    const CodeMeta& m = cs[c];
    const size_t cnt = std::min<size_t>(m.count, nr - m.first);
    for (size_t k = 0; k < cnt; ++k) {
      const LexRec& r = rs[m.first + k];
      if (r.word_len != word.size() ||
          std::memcmp(wp + r.word_off, word.data(), word.size()) != 0)
        continue;
      const uint16_t* ids = cp + m.off / 2;
      out.assign(ids, ids + m.len);
      return out;
    }
  }
  return out;
}
#endif

std::vector<Sentence> Engine::Generate(const std::string& code,
                                       const std::string& context,
                                       const Params& p) {
  std::lock_guard<std::mutex> lock(impl_->mu);
  const std::string prev_tail = ContextTail(context, p.ctx_tail);
  const SylGraph graph = impl_->BuildGraph(code);
  if (p.min_syllables > 0 && graph.nsyl_min < p.min_syllables)
    return std::vector<Sentence>();
  int m_used = 0;
  if (!NgramTrimOn())
    return impl_->GenerateCore(code, graph, prev_tail, p, nullptr, &m_used);
  std::vector<Sentence> out;
  for (const std::string& c : impl_->TrimPrefixes(code, graph)) {
    const SylGraph g = (c == code) ? graph : impl_->BuildGraph(c);
    out = impl_->GenerateCore(c, g, prev_tail, p, nullptr, &m_used);
    if (!out.empty()) return out;
  }
  return out;
}

std::vector<Sentence> Engine::GenerateCached(const std::string& code,
                                             const std::string& context,
                                             const Params& params) {
  // A/B 开关：RIME_LLM_NGRAM_INCR=0 恒走全量（进程内只读一次）。
  static const bool k_incr_on = [] {
    char buf[8];
    size_t needed = 0;
    if (getenv_s(&needed, buf, sizeof(buf), "RIME_LLM_NGRAM_INCR") == 0 &&
        needed > 0 && buf[0] == '0')
      return false;
    return true;
  }();

  std::lock_guard<std::mutex> lock(impl_->mu);
  const auto t0 = std::chrono::steady_clock::now();
  const std::string prev_tail = ContextTail(context, params.ctx_tail);
  Session* sess = k_incr_on ? &impl_->session : nullptr;
  if (sess) {
    // 同输入 memo：filter 重绘 / 同键多次刷新零成本返回（键 = 原始码）。
    if (sess->have_last && code == sess->last_code &&
        prev_tail == sess->last_tail &&
        ParamsEqual(sess->last_params, params)) {
      ++impl_->incr_memo;
      impl_->incr_ms_last = 0.0;
      impl_->incr_n_last = static_cast<int>(code.size());
      impl_->incr_m_last = -2;
      return sess->last_out;
    }
  }

  const bool trim = NgramTrimOn();
  const SylGraph graph = impl_->BuildGraph(code);
  const bool gate = params.min_syllables > 0 &&
                    graph.nsyl_min < params.min_syllables;
  std::vector<std::string> prefixes =
      trim ? impl_->TrimPrefixes(code, graph) : std::vector<std::string>{code};
  const std::string eff = prefixes.front();

  int m_used = 0;
  std::vector<Sentence> out;
  if (!gate) {
    const SylGraph geff = (eff == code) ? graph : impl_->BuildGraph(eff);
    out = impl_->GenerateCore(eff, geff, prev_tail, params, sess, &m_used);
    // 裁剪回退：最长前缀无句（尾字母恰为单字母音节/低频音节）→ 依次试更短
    // 的完整音节前缀（冷路径，不改检查点）。
    if (out.empty() && prefixes.size() > 1) {
      for (size_t k = 1; k < prefixes.size(); ++k) {
        int m2 = 0;
        const SylGraph g2 = impl_->BuildGraph(prefixes[k]);
        out = impl_->GenerateCore(prefixes[k], g2, prev_tail, params, nullptr,
                                  &m2);
        if (!out.empty()) {
          m_used = 0;
          break;
        }
      }
    }
  }

  if (sess) {
    if (m_used > 0) {
      ++impl_->incr_resume;
    } else {
      ++impl_->incr_fresh;
    }
    // memo 键 = 原始码（同一原始码 → 同一输出；裁剪/回退已确定性）
    sess->last_out = out;
    sess->last_code = code;
    sess->last_tail = prev_tail;
    sess->last_params = params;
    sess->have_last = true;
  } else {
    ++impl_->incr_fresh;
  }
  const auto t1 = std::chrono::steady_clock::now();
  impl_->incr_ms_last =
      std::chrono::duration<double, std::milli>(t1 - t0).count();
  impl_->incr_n_last = static_cast<int>(eff.size());
  impl_->incr_m_last = m_used;
  return out;
}

}  // namespace ngram
}  // namespace rime_llm
