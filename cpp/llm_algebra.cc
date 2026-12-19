// llm_algebra.cc — 方案 speller/algebra 拼写投影实现（见 llm_algebra.h）。
//
// 结构：
//   1. UTF-8 编解码（码点级正则，支持非 ASCII 占位符如双拼 Ⓠ）；
//   2. 正则子集解析 → AST → 字节码 + 回溯 VM（前瞻/后顾/捕获）；
//   3. YAML speller/algebra 读取 + 规则解析（xform/erase/derive/abbrev/
//      fuzz/xlit）；
//   4. Projection::Apply：逐音节复刻 librime Projection::Apply(Script*)。
#include "llm_algebra.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <utility>
#include <vector>

namespace rime_llm_algebra {

namespace {

// ── 1. UTF-8 ─────────────────────────────────────────────────────────────
void utf8_decode(const std::string &s, std::vector<uint32_t> *out) {
  out->clear();
  out->reserve(s.size());
  size_t i = 0;
  while (i < s.size()) {
    unsigned char c = (unsigned char)s[i];
    uint32_t cp = c;
    size_t need = 0;
    if (c < 0x80) {
      need = 0;
      cp = c;
    } else if ((c & 0xE0) == 0xC0) {
      need = 1;
      cp = c & 0x1F;
    } else if ((c & 0xF0) == 0xE0) {
      need = 2;
      cp = c & 0x0F;
    } else if ((c & 0xF8) == 0xF0) {
      need = 3;
      cp = c & 0x07;
    } else {
      // 非法字节：按原字节值保留（Latin-1 语义）
      out->push_back(c);
      i++;
      continue;
    }
    if (i + need >= s.size()) {
      out->push_back(c);
      i++;
      continue;
    }
    bool ok = true;
    uint32_t v = cp;
    for (size_t k = 1; k <= need; k++) {
      unsigned char d = (unsigned char)s[i + k];
      if ((d & 0xC0) != 0x80) {
        ok = false;
        break;
      }
      v = (v << 6) | (d & 0x3F);
    }
    if (!ok) {
      out->push_back(c);
      i++;
      continue;
    }
    out->push_back(v);
    i += need + 1;
  }
}

void utf8_append(uint32_t cp, std::string *out) {
  if (cp < 0x80) {
    out->push_back((char)cp);
  } else if (cp < 0x800) {
    out->push_back((char)(0xC0 | (cp >> 6)));
    out->push_back((char)(0x80 | (cp & 0x3F)));
  } else if (cp < 0x10000) {
    out->push_back((char)(0xE0 | (cp >> 12)));
    out->push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back((char)(0x80 | (cp & 0x3F)));
  } else {
    out->push_back((char)(0xF0 | (cp >> 18)));
    out->push_back((char)(0x80 | ((cp >> 12) & 0x3F)));
    out->push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back((char)(0x80 | (cp & 0x3F)));
  }
}

void append_slice(const std::vector<uint32_t> &s, size_t a, size_t b,
                  std::string *out) {
  if (b > s.size()) b = s.size();
  for (size_t i = a; i < b; i++) utf8_append(s[i], out);
}

bool is_word_cp(uint32_t c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '_';
}
bool is_space_cp(uint32_t c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' ||
         c == '\v';
}

// ── 2. 正则 AST / 编译器 / VM ─────────────────────────────────────────────
struct Inst {
  enum Op : uint8_t {
    Char,
    Any,
    Cls,
    Start,
    End,
    WordB,
    Save,
    Split,
    Jmp,
    Look
  } op = Char;
  uint32_t ch = 0;
  int x = 0;
  int y = 0;
  bool neg = false;
  bool behind = false;
  std::vector<std::pair<uint32_t, uint32_t>> ranges;
};

struct Regex {
  std::vector<Inst> code;
  std::vector<std::vector<Inst>> looks;
  int ngroups = 0;
};

struct Node {
  enum K {
    Empty,
    Lit,
    Any,
    Cls,
    Start,
    End,
    WordB,
    Cap,
    Alt,
    Cat,
    Rep,
    Look
  } k = Empty;
  uint32_t lit = 0;
  bool neg = false;
  bool behind = false;
  bool lazy = false;
  int min = 1;
  int max = 1;
  int group = 0;
  std::vector<std::pair<uint32_t, uint32_t>> ranges;
  std::vector<Node> kids;
};

void add_range(std::vector<std::pair<uint32_t, uint32_t>> *v, uint32_t lo,
               uint32_t hi) {
  v->emplace_back(lo, hi);
}

// 简写字符类（\d \w \s 等）的正 ranges 填充。
void add_shorthand(uint32_t c, std::vector<std::pair<uint32_t, uint32_t>> *r) {
  if (c == 'd') {
    add_range(r, '0', '9');
  } else if (c == 'w') {
    add_range(r, '0', '9');
    add_range(r, 'A', 'Z');
    add_range(r, '_', '_');
    add_range(r, 'a', 'z');
  } else if (c == 's') {
    add_range(r, ' ', ' ');
    add_range(r, '\t', '\r');  // \t \n \v \f \r
  }
}

struct Parser {
  std::vector<uint32_t> p;
  size_t i = 0;
  int ngroups = 0;
  bool ok = true;

  Node fail() {
    ok = false;
    return Node();
  }

  Node parse_alt() {
    Node first = parse_cat();
    if (!ok) return fail();
    if (i < p.size() && p[i] == '|') {
      Node alt;
      alt.k = Node::Alt;
      alt.kids.push_back(std::move(first));
      while (i < p.size() && p[i] == '|') {
        i++;
        alt.kids.push_back(parse_cat());
        if (!ok) return fail();
      }
      return alt;
    }
    return first;
  }

  Node parse_cat() {
    Node cat;
    cat.k = Node::Cat;
    while (i < p.size() && p[i] != ')' && p[i] != '|') {
      Node a = parse_atom();
      if (!ok) return fail();
      a = parse_quant(std::move(a));
      if (!ok) return fail();
      cat.kids.push_back(std::move(a));
    }
    if (cat.kids.empty()) {
      Node e;
      e.k = Node::Empty;
      return e;
    }
    if (cat.kids.size() == 1) return std::move(cat.kids[0]);
    return cat;
  }

  Node parse_class() {
    i++;  // '['
    Node cls;
    cls.k = Node::Cls;
    if (i < p.size() && p[i] == '^') {
      cls.neg = true;
      i++;
    }
    bool first = true;
    while (i < p.size()) {
      if (p[i] == ']' && !first) {
        i++;
        return cls;
      }
      first = false;
      uint32_t lo = 0;
      if (p[i] == '\\') {
        i++;
        if (i >= p.size()) return fail();
        uint32_t c = p[i++];
        if (c == 'd' || c == 'w' || c == 's') {
          add_shorthand(c, &cls.ranges);
          continue;
        }
        if (c == 'n') c = '\n';
        else if (c == 't') c = '\t';
        else if (c == 'r') c = '\r';
        else if (c == 'D' || c == 'W' || c == 'S' || c == 'b' || c == 'B')
          return fail();
        lo = c;
      } else {
        lo = p[i++];
      }
      if (i + 1 < p.size() && p[i] == '-' && p[i + 1] != ']') {
        i++;
        uint32_t hi = 0;
        if (p[i] == '\\') {
          i++;
          if (i >= p.size()) return fail();
          hi = p[i++];
          if (hi == 'n') hi = '\n';
          else if (hi == 't') hi = '\t';
          else if (hi == 'r') hi = '\r';
        } else {
          hi = p[i++];
        }
        if (lo > hi) return fail();
        add_range(&cls.ranges, lo, hi);
      } else {
        add_range(&cls.ranges, lo, lo);
      }
    }
    return fail();  // 缺 ']'
  }

  Node parse_atom() {
    if (i >= p.size()) return fail();
    uint32_t c = p[i];
    if (c == '(') {
      i++;
      if (i < p.size() && p[i] == '?') {
        i++;
        if (i >= p.size()) return fail();
        uint32_t t = p[i];
        if (t == ':') {
          i++;
          Node sub = parse_alt();
          if (!ok) return fail();
          if (i >= p.size() || p[i] != ')') return fail();
          i++;
          return sub;
        }
        bool behind = false, neg = false;
        if (t == '=') {
          neg = false;
          i++;
        } else if (t == '!') {
          neg = true;
          i++;
        } else if (t == '<') {
          i++;
          if (i >= p.size()) return fail();
          if (p[i] == '=') neg = false;
          else if (p[i] == '!') neg = true;
          else return fail();
          i++;
          behind = true;
        } else {
          return fail();  // 不支持的 (?...) 构造
        }
        Node sub = parse_alt();
        if (!ok) return fail();
        if (i >= p.size() || p[i] != ')') return fail();
        i++;
        Node lk;
        lk.k = Node::Look;
        lk.neg = neg;
        lk.behind = behind;
        lk.kids.push_back(std::move(sub));
        return lk;
      }
      int g = ++ngroups;
      if (g > 15) return fail();
      Node sub = parse_alt();
      if (!ok) return fail();
      if (i >= p.size() || p[i] != ')') return fail();
      i++;
      Node cap;
      cap.k = Node::Cap;
      cap.group = g;
      cap.kids.push_back(std::move(sub));
      return cap;
    }
    if (c == '[') return parse_class();
    if (c == '.') {
      i++;
      Node n;
      n.k = Node::Any;
      return n;
    }
    if (c == '^') {
      i++;
      Node n;
      n.k = Node::Start;
      return n;
    }
    if (c == '$') {
      i++;
      Node n;
      n.k = Node::End;
      return n;
    }
    if (c == '\\') {
      i++;
      if (i >= p.size()) return fail();
      uint32_t e = p[i++];
      if (e == 'd' || e == 'w' || e == 's') {
        Node n;
        n.k = Node::Cls;
        add_shorthand(e, &n.ranges);
        return n;
      }
      if (e == 'D' || e == 'W' || e == 'S') {
        Node n;
        n.k = Node::Cls;
        n.neg = true;
        add_shorthand((uint32_t)(e - 'A' + 'a'), &n.ranges);
        return n;
      }
      if (e == 'b') {
        Node n;
        n.k = Node::WordB;
        return n;
      }
      if (e >= '1' && e <= '9') return fail();  // 反向引用未支持
      if (e == 'n') e = '\n';
      else if (e == 't') e = '\t';
      else if (e == 'r') e = '\r';
      else if (e == 'B') return fail();
      Node n;
      n.k = Node::Lit;
      n.lit = e;
      return n;
    }
    if (c == ')' || c == '|' || c == '*' || c == '+' || c == '?') {
      return fail();
    }
    i++;
    Node n;
    n.k = Node::Lit;
    n.lit = c;
    return n;
  }

  Node parse_quant(Node a) {
    if (i >= p.size()) return a;
    int mn = -1, mx = -1;
    bool has = false;
    uint32_t c = p[i];
    if (c == '*') {
      mn = 0;
      mx = -1;
      i++;
      has = true;
    } else if (c == '+') {
      mn = 1;
      mx = -1;
      i++;
      has = true;
    } else if (c == '?') {
      mn = 0;
      mx = 1;
      i++;
      has = true;
    } else if (c == '{') {
      size_t save = i;
      i++;
      int v1 = 0;
      bool d1 = false;
      while (i < p.size() && p[i] >= '0' && p[i] <= '9') {
        v1 = v1 * 10 + (int)(p[i] - '0');
        if (v1 > 1000) break;
        i++;
        d1 = true;
      }
      if (d1) {
        bool good = false;
        int v2 = -1;
        if (i < p.size() && p[i] == '}') {
          v2 = v1;
          i++;
          good = true;
        } else if (i < p.size() && p[i] == ',') {
          i++;
          int v = 0;
          bool d2 = false;
          while (i < p.size() && p[i] >= '0' && p[i] <= '9') {
            v = v * 10 + (int)(p[i] - '0');
            if (v > 1000) break;
            i++;
            d2 = true;
          }
          if (i < p.size() && p[i] == '}') {
            i++;
            v2 = d2 ? v : -1;
            good = true;
          }
        }
        if (good) {
          mn = v1;
          mx = v2;
          has = true;
        } else {
          i = save;
        }
      } else {
        i = save;
      }
    }
    if (!has) return a;
    if (mx >= 0 && mx < mn) return fail();
    bool lazy = false;
    if (i < p.size() && p[i] == '?') {
      lazy = true;
      i++;
    } else if (i < p.size() && p[i] == '+') {
      i++;  // 占有量词：按贪婪处理（语义差异极罕见）
    }
    Node r;
    r.k = Node::Rep;
    r.min = mn;
    r.max = mx;
    r.lazy = lazy;
    r.kids.push_back(std::move(a));
    return r;
  }
};

struct Compiler {
  Regex *re = nullptr;

  void emit(std::vector<Inst> &code, const Node &n) {
    switch (n.k) {
      case Node::Empty:
        break;
      case Node::Lit: {
        Inst in;
        in.op = Inst::Char;
        in.ch = n.lit;
        code.push_back(in);
        break;
      }
      case Node::Any: {
        Inst in;
        in.op = Inst::Any;
        code.push_back(in);
        break;
      }
      case Node::Cls: {
        Inst in;
        in.op = Inst::Cls;
        in.ranges = n.ranges;
        in.neg = n.neg;
        code.push_back(std::move(in));
        break;
      }
      case Node::Start: {
        Inst in;
        in.op = Inst::Start;
        code.push_back(in);
        break;
      }
      case Node::End: {
        Inst in;
        in.op = Inst::End;
        code.push_back(in);
        break;
      }
      case Node::WordB: {
        Inst in;
        in.op = Inst::WordB;
        code.push_back(in);
        break;
      }
      case Node::Cap: {
        Inst s1;
        s1.op = Inst::Save;
        s1.x = 2 * n.group;
        code.push_back(s1);
        if (!n.kids.empty()) emit(code, n.kids[0]);
        Inst s2;
        s2.op = Inst::Save;
        s2.x = 2 * n.group + 1;
        code.push_back(s2);
        break;
      }
      case Node::Alt: {
        size_t nk = n.kids.size();
        std::vector<size_t> jmps;
        for (size_t k = 0; k < nk; k++) {
          if (k + 1 < nk) {
            size_t sp = code.size();
            Inst si;
            si.op = Inst::Split;
            si.x = (int)sp + 1;
            si.y = 0;
            code.push_back(si);
            emit(code, n.kids[k]);
            size_t jp = code.size();
            Inst ji;
            ji.op = Inst::Jmp;
            ji.x = 0;
            code.push_back(ji);
            jmps.push_back(jp);
            code[sp].y = (int)code.size();
          } else {
            emit(code, n.kids[k]);
          }
        }
        for (size_t jp : jmps) code[jp].x = (int)code.size();
        break;
      }
      case Node::Cat: {
        for (const auto &k : n.kids) emit(code, k);
        break;
      }
      case Node::Rep: {
        int mn = n.min;
        int mx = n.max;
        for (int k = 0; k < mn; k++)
          if (!n.kids.empty()) emit(code, n.kids[0]);
        if (mx < 0) {
          size_t sp = code.size();
          Inst si;
          si.op = Inst::Split;
          si.x = (int)sp + 1;
          si.y = 0;
          code.push_back(si);
          if (!n.kids.empty()) emit(code, n.kids[0]);
          Inst ji;
          ji.op = Inst::Jmp;
          ji.x = (int)sp;
          code.push_back(ji);
          code[sp].y = (int)code.size();
          if (n.lazy) std::swap(code[sp].x, code[sp].y);
        } else {
          for (int k = 0; k < mx - mn; k++) {
            size_t sp = code.size();
            Inst si;
            si.op = Inst::Split;
            si.x = (int)sp + 1;
            si.y = 0;
            code.push_back(si);
            if (!n.kids.empty()) emit(code, n.kids[0]);
            code[sp].y = (int)code.size();
            if (n.lazy) std::swap(code[sp].x, code[sp].y);
          }
        }
        break;
      }
      case Node::Look: {
        int idx = (int)re->looks.size();
        re->looks.emplace_back();
        Compiler sub;
        sub.re = re;
        if (!n.kids.empty()) sub.emit(re->looks[(size_t)idx], n.kids[0]);
        Inst li;
        li.op = Inst::Look;
        li.x = idx;
        li.neg = n.neg;
        li.behind = n.behind;
        code.push_back(li);
        break;
      }
    }
  }
};

bool compile_regex(const std::string &pat, Regex *out) {
  Regex r;
  Parser ps;
  utf8_decode(pat, &ps.p);
  Node root = ps.parse_alt();
  if (!ps.ok || ps.i != ps.p.size()) return false;
  r.ngroups = ps.ngroups;
  Compiler c;
  c.re = &r;
  c.emit(r.code, root);
  *out = std::move(r);
  return true;
}

struct MatchCtx {
  const Regex *re = nullptr;
  const std::vector<uint32_t> *s = nullptr;
};

bool in_class(const Inst &in, uint32_t c) {
  bool hit = false;
  for (const auto &rg : in.ranges)
    if (c >= rg.first && c <= rg.second) {
      hit = true;
      break;
    }
  return in.neg ? !hit : hit;
}

bool run_prog(const MatchCtx &mc, const std::vector<Inst> &code, int pc,
              size_t pos, int *caps, size_t *endpos, int &budget) {
  const std::vector<uint32_t> &s = *mc.s;
  while (true) {
    if (--budget < 0) return false;
    if (pc >= (int)code.size()) {
      *endpos = pos;
      return true;
    }
    const Inst &in = code[(size_t)pc];
    switch (in.op) {
      case Inst::Char:
        if (pos < s.size() && s[pos] == in.ch) {
          pos++;
          pc++;
          continue;
        }
        return false;
      case Inst::Any:
        if (pos < s.size()) {
          pos++;
          pc++;
          continue;
        }
        return false;
      case Inst::Cls:
        if (pos < s.size() && in_class(in, s[pos])) {
          pos++;
          pc++;
          continue;
        }
        return false;
      case Inst::Start:
        if (pos == 0) {
          pc++;
          continue;
        }
        return false;
      case Inst::End:
        if (pos == s.size()) {
          pc++;
          continue;
        }
        return false;
      case Inst::WordB: {
        bool a = pos > 0 && is_word_cp(s[pos - 1]);
        bool b = pos < s.size() && is_word_cp(s[pos]);
        if (a != b) {
          pc++;
          continue;
        }
        return false;
      }
      case Inst::Jmp:
        pc = in.x;
        continue;
      case Inst::Save:
        if (in.x >= 0 && in.x < 32) caps[in.x] = (int)pos;
        pc++;
        continue;
      case Inst::Split: {
        int saved[32];
        memcpy(saved, caps, sizeof(saved));
        if (run_prog(mc, code, in.x, pos, caps, endpos, budget)) return true;
        memcpy(caps, saved, sizeof(saved));
        pc = in.y;
        continue;
      }
      case Inst::Look: {
        if (in.x < 0 || in.x >= (int)mc.re->looks.size()) return false;
        const std::vector<Inst> &sub = mc.re->looks[(size_t)in.x];
        bool found = false;
        if (!in.behind) {
          int lc[32];
          for (int k = 0; k < 32; k++) lc[k] = -1;
          size_t ep = 0;
          if (run_prog(mc, sub, 0, pos, lc, &ep, budget)) found = true;
        } else {
          for (size_t st = 0; st <= pos && !found; st++) {
            int lc[32];
            for (int k = 0; k < 32; k++) lc[k] = -1;
            size_t ep = 0;
            if (run_prog(mc, sub, 0, st, lc, &ep, budget) && ep == pos)
              found = true;
          }
        }
        if (found == in.neg) return false;
        pc++;
        continue;
      }
    }
  }
}

bool match_at(const Regex &re, const std::vector<uint32_t> &s, size_t start,
              size_t *endpos, int *caps) {
  for (int k = 0; k < 32; k++) caps[k] = -1;
  int budget = 200000;
  MatchCtx mc;
  mc.re = &re;
  mc.s = &s;
  if (!run_prog(mc, re.code, 0, start, caps, endpos, budget)) return false;
  caps[0] = (int)start;
  caps[1] = (int)*endpos;
  return true;
}

bool regex_full_match(const Regex &re, const std::string &in) {
  std::vector<uint32_t> s;
  utf8_decode(in, &s);
  size_t me = 0;
  int caps[32];
  if (!match_at(re, s, 0, &me, caps)) return false;
  return me == s.size();
}

void append_cased(const std::string &t, int case_mode, std::string *out) {
  for (char ch : t) {
    if (case_mode == 'L' && ch >= 'A' && ch <= 'Z')
      out->push_back((char)(ch - 'A' + 'a'));
    else if (case_mode == 'U' && ch >= 'a' && ch <= 'z')
      out->push_back((char)(ch - 'a' + 'A'));
    else
      out->push_back(ch);
  }
}

int next_cp_bytes(const std::string &s, size_t i) {
  unsigned char c = (unsigned char)s[i];
  if (c < 0x80) return 1;
  if ((c & 0xE0) == 0xC0) return 2;
  if ((c & 0xF0) == 0xE0) return 3;
  if ((c & 0xF8) == 0xF0) return 4;
  return 1;
}

void append_format(const std::string &rep, const std::vector<uint32_t> &s,
                   const int *caps, std::string *out) {
  int case_mode = 0;
  int next_case = 0;
  auto emit = [&](const std::string &t) {
    if (next_case) {
      if (!t.empty()) {
        std::string one(1, t[0]);
        append_cased(one, next_case, out);
        if (t.size() > 1) append_cased(t.substr(1), case_mode, out);
      }
      next_case = 0;
    } else {
      append_cased(t, case_mode, out);
    }
  };
  auto emit_group = [&](int g) {
    if (g < 0 || g >= 16) return;
    int a = caps[2 * g];
    int b = caps[2 * g + 1];
    if (a < 0 || b < 0 || b < a) return;
    std::string t;
    append_slice(s, (size_t)a, (size_t)b, &t);
    emit(t);
  };
  size_t i = 0;
  while (i < rep.size()) {
    char c = rep[i];
    if (c == '\\' && i + 1 < rep.size()) {
      char n = rep[i + 1];
      if (n == 'L') {
        case_mode = 'L';
        i += 2;
        continue;
      }
      if (n == 'U') {
        case_mode = 'U';
        i += 2;
        continue;
      }
      if (n == 'E') {
        case_mode = 0;
        i += 2;
        continue;
      }
      if (n == 'l' || n == 'u') {
        next_case = (n == 'l') ? 'L' : 'U';
        i += 2;
        continue;
      }
      if (n >= '0' && n <= '9') {
        emit_group(n - '0');
        i += 2;
        continue;
      }
      if (n == 'n') {
        emit(std::string(1, '\n'));
        i += 2;
        continue;
      }
      if (n == 't') {
        emit(std::string(1, '\t'));
        i += 2;
        continue;
      }
      if (n == 'r') {
        emit(std::string(1, '\r'));
        i += 2;
        continue;
      }
      emit(std::string(1, n));
      i += 2;
      continue;
    }
    if (c == '$' && i + 1 < rep.size()) {
      char n = rep[i + 1];
      if (n == '$') {
        emit("$");
        i += 2;
        continue;
      }
      if (n == '&') {
        emit_group(0);
        i += 2;
        continue;
      }
      if (n == '{') {
        size_t k = rep.find('}', i + 2);
        if (k != std::string::npos) {
          int g = 0;
          bool ok = k > i + 2;
          for (size_t p = i + 2; p < k; p++) {
            if (rep[p] < '0' || rep[p] > '9') {
              ok = false;
              break;
            }
            g = g * 10 + (rep[p] - '0');
          }
          if (ok) {
            emit_group(g);
            i = k + 1;
            continue;
          }
        }
      }
      if (n >= '0' && n <= '9') {
        int g = n - '0';
        size_t adv = 2;
        if (i + 2 < rep.size() && rep[i + 2] >= '0' && rep[i + 2] <= '9') {
          int g2 = g * 10 + (rep[i + 2] - '0');
          if (g2 < 16) {
            g = g2;
            adv = 3;
          }
        }
        emit_group(g);
        i += adv;
        continue;
      }
      emit("$");
      i++;
      continue;
    }
    int nb = next_cp_bytes(rep, i);
    if (i + (size_t)nb > rep.size()) nb = 1;
    emit(rep.substr(i, (size_t)nb));
    i += (size_t)nb;
  }
}

// 全局替换（boost::regex_replace 默认语义：最左匹配、逐次替换、零长匹配
// 前进一字符）。返回值：是否发生替换；out = 结果串。
bool regex_replace_all(const Regex &re, const std::string &in,
                       const std::string &rep, std::string *out) {
  std::vector<uint32_t> s;
  utf8_decode(in, &s);
  std::string res;
  size_t pos = 0;
  bool changed = false;
  bool tail_done = false;
  while (pos <= s.size()) {
    size_t ms = 0, me = 0;
    int caps[32];
    bool found = false;
    for (size_t st = pos; st <= s.size(); st++) {
      if (match_at(re, s, st, &me, caps)) {
        ms = st;
        found = true;
        break;
      }
    }
    if (!found) break;
    changed = true;
    append_slice(s, pos, ms, &res);
    append_format(rep, s, caps, &res);
    if (me == ms) {
      if (ms < s.size()) {
        append_slice(s, ms, ms + 1, &res);
        pos = ms + 1;
      } else {
        pos = s.size() + 1;
        tail_done = true;
      }
    } else {
      pos = me;
    }
  }
  if (!changed) {
    *out = in;
    return false;
  }
  if (!tail_done && pos <= s.size()) append_slice(s, pos, s.size(), &res);
  *out = std::move(res);
  return true;
}

std::string translit(const std::string &in,
                     const std::vector<std::pair<uint32_t, uint32_t>> &xmap) {
  std::vector<uint32_t> s;
  utf8_decode(in, &s);
  bool changed = false;
  for (auto &cp : s) {
    for (const auto &kv : xmap) {
      if (cp == kv.first) {
        cp = kv.second;
        changed = true;
        break;
      }
    }
  }
  if (!changed) return in;
  std::string out;
  for (uint32_t cp : s) utf8_append(cp, &out);
  return out;
}

// ── 3. YAML 读取 ─────────────────────────────────────────────────────────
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

std::string parse_scalar(const std::string &raw) {
  std::string s = raw;
  size_t b = s.find_first_not_of(" \t");
  if (b == std::string::npos) return std::string();
  size_t e = s.find_last_not_of(" \t\r");
  s = s.substr(b, e - b + 1);
  if (!s.empty() && s[0] == '"') {
    std::string out;
    size_t i = 1;
    while (i < s.size()) {
      char c = s[i];
      if (c == '\\' && i + 1 < s.size()) {
        char n = s[i + 1];
        if (n == 'n') out.push_back('\n');
        else if (n == 't') out.push_back('\t');
        else if (n == 'r') out.push_back('\r');
        else out.push_back(n);
        i += 2;
        continue;
      }
      if (c == '"') break;
      out.push_back(c);
      i++;
    }
    return out;
  }
  if (!s.empty() && s[0] == '\'') {
    std::string out;
    size_t i = 1;
    while (i < s.size()) {
      if (s[i] == '\'') {
        if (i + 1 < s.size() && s[i + 1] == '\'') {
          out.push_back('\'');
          i += 2;
          continue;
        }
        break;
      }
      out.push_back(s[i]);
      i++;
    }
    return out;
  }
  // 纯量：剥行内注释（空白后 #）
  size_t cut = s.size();
  for (size_t i = 0; i < s.size(); i++) {
    if (s[i] == '#' && (i == 0 || s[i - 1] == ' ' || s[i - 1] == '\t')) {
      cut = i;
      break;
    }
  }
  std::string out = s.substr(0, cut);
  size_t e2 = out.find_last_not_of(" \t\r");
  return e2 == std::string::npos ? std::string() : out.substr(0, e2 + 1);
}

void split_flow_items(const std::string &s, std::vector<std::string> *out) {
  std::string cur;
  char quote = 0;
  for (size_t i = 0; i < s.size(); i++) {
    char c = s[i];
    if (quote) {
      cur.push_back(c);
      if (c == '\\' && quote == '"' && i + 1 < s.size()) {
        cur.push_back(s[++i]);
        continue;
      }
      if (c == quote) quote = 0;
      continue;
    }
    if (c == '"' || c == '\'') {
      quote = c;
      cur.push_back(c);
      continue;
    }
    if (c == ',') {
      std::string t = parse_scalar(cur);
      if (!t.empty()) out->push_back(t);
      cur.clear();
      continue;
    }
    cur.push_back(c);
  }
  std::string t = parse_scalar(cur);
  if (!t.empty()) out->push_back(t);
}

// 读 speller/algebra 规则列表。支持块列表与单行/多行 flow 列表；遇到
// __patch 或其它非列表节点 → 失败（未解析 schema，不猜）。
bool load_algebra_rules(const std::string &schema_path,
                        std::vector<std::string> *rules) {
  std::string data;
  if (!read_file(schema_path, &data)) return false;
  if (data.compare(0, 3, "\xEF\xBB\xBF") == 0) data.erase(0, 3);
  // 归一化 CRLF → LF
  std::string norm;
  norm.reserve(data.size());
  for (char c : data)
    if (c != '\r') norm.push_back(c);
  size_t pos = 0;
  int state = 0;  // 0 找 speller 块；1 块内找 algebra；2 收列表
  int base_ind = -1;
  bool flow = false;
  std::string flow_buf;
  while (pos <= norm.size()) {
    size_t eol = norm.find('\n', pos);
    if (eol == std::string::npos) eol = norm.size();
    std::string ln = norm.substr(pos, eol - pos);
    pos = eol + 1;
    if (state == 0) {
      if (ln == "speller:") state = 1;
      continue;
    }
    if (state == 1) {
      if (!ln.empty() && ln[0] != ' ' && ln[0] != '\t') {
        if (ln.compare(0, 1, "#") != 0) break;
        continue;
      }
      size_t b = ln.find_first_not_of(" \t");
      if (b == std::string::npos) continue;
      if (ln[b] == '#') continue;
      if (ln.compare(b, 8, "algebra:") == 0 &&
          (ln.size() == b + 8 || ln[b + 8] == ' ' || ln[b + 8] == '\t' ||
           ln[b + 8] == '#')) {
        base_ind = (int)b;
        std::string rest = ln.substr(b + 8);
        // 去尾部注释（flow 里也可能有，简单处理：只剥空白后 #）
        size_t b2 = rest.find_first_not_of(" \t");
        if (b2 != std::string::npos && rest[b2] != '#') {
          std::string rr = rest.substr(b2);
          if (!rr.empty() && rr[0] == '[') flow = true;
          flow_buf = rr;
        }
        state = 2;
        if (flow) {
          // 直到找到 ']'
          std::string acc = flow_buf;
          while (acc.find(']') == std::string::npos && pos <= norm.size()) {
            size_t e2 = norm.find('\n', pos);
            if (e2 == std::string::npos) e2 = norm.size();
            std::string l2 = norm.substr(pos, e2 - pos);
            pos = e2 + 1;
            acc += " " + l2;
          }
          size_t lb = acc.find('[');
          size_t rb = acc.find(']');
          if (lb == std::string::npos || rb == std::string::npos ||
              rb < lb)
            return false;
          split_flow_items(acc.substr(lb + 1, rb - lb - 1), rules);
          return !rules->empty();
        }
      }
      continue;
    }
    // state == 2: 块列表
    if (ln.empty()) continue;
    size_t b = ln.find_first_not_of(" \t");
    if (b == std::string::npos) continue;
    if (ln[b] == '#') continue;
    int ind = (int)b;
    std::string t = ln.substr(b);
    if (t.compare(0, 8, "__patch:") == 0) return false;
    if (t[0] == '-') {
      if (ind < base_ind) break;
      std::string val = parse_scalar(t.substr(1));
      if (!val.empty()) rules->push_back(val);
      continue;
    }
    if (ind <= base_ind) break;
    // 其它缩进内容（不应出现）→ 当作列表结束
    break;
  }
  return !rules->empty();
}

// ── 4. 规则与 Projection ─────────────────────────────────────────────────
struct Rule {
  enum Kind { Xform, Erase, Derive, Xlit } kind = Xform;
  Regex re;
  std::string rep;
  unsigned char type = 0;  // librime SpellingType：1 fuzzy / 2 abbrev
  double cred = 0.0;
  std::vector<std::pair<uint32_t, uint32_t>> xmap;
};

bool parse_rule(const std::string &def, Rule *out) {
  size_t sep = 0;
  while (sep < def.size() && def[sep] >= 'a' && def[sep] <= 'z') sep++;
  if (sep == 0 || sep >= def.size()) return false;
  std::string op = def.substr(0, sep);
  char sc = def[sep];
  std::vector<std::string> args;
  size_t start = 0;
  while (true) {
    size_t p = def.find(sc, start);
    if (p == std::string::npos) {
      args.push_back(def.substr(start));
      break;
    }
    args.push_back(def.substr(start, p - start));
    start = p + 1;
  }
  Rule r;
  if (op == "xform") {
    if (args.size() < 3 || args[1].empty()) return false;
    r.kind = Rule::Xform;
    r.rep = args[2];
    if (!compile_regex(args[1], &r.re)) return false;
    *out = std::move(r);
    return true;
  }
  if (op == "erase") {
    if (args.size() < 2 || args[1].empty()) return false;
    r.kind = Rule::Erase;
    if (!compile_regex(args[1], &r.re)) return false;
    *out = std::move(r);
    return true;
  }
  if (op == "derive" || op == "abbrev" || op == "fuzz") {
    if (args.size() < 3 || args[1].empty()) return false;
    r.kind = Rule::Derive;
    r.rep = args[2];
    std::string tag = args.size() > 3 ? args[3] : "";
    bool abbrev = (op == "abbrev" || tag == "abbrev");
    bool fuzzy = (op == "fuzz" || tag == "fuzz");
    if (abbrev) {
      r.type = 2;
      r.cred = -0.6931471805599453;
    } else if (fuzzy) {
      r.type = 1;
      r.cred = -0.6931471805599453;
    } else if (tag == "correction") {
      r.type = 0;
      r.cred = -4.605170185988091;
    }
    if (!compile_regex(args[1], &r.re)) return false;
    *out = std::move(r);
    return true;
  }
  if (op == "xlit") {
    if (args.size() < 3) return false;
    r.kind = Rule::Xlit;
    std::vector<uint32_t> l, rr;
    utf8_decode(args[1], &l);
    utf8_decode(args[2], &rr);
    if (l.empty() || l.size() != rr.size()) return false;
    for (size_t i = 0; i < l.size(); i++) r.xmap.emplace_back(l[i], rr[i]);
    *out = std::move(r);
    return true;
  }
  return false;
}

}  // namespace

struct Projection::Impl {
  std::vector<Rule> rules;
  bool loaded = false;
  bool conversion = false;
  uint32_t hash = 0;

  void ApplyOne(const std::string &syllable,
                std::vector<Spelling> *out) const {
    struct State {
      unsigned char type;
      double cred;
    };
    std::map<std::string, State> cur;
    cur.emplace(syllable, State{0, 0.0});
    auto put = [](std::map<std::string, State> *m, const std::string &s,
                  unsigned char type, double cred) {
      if (s.empty()) return;
      auto it = m->find(s);
      if (it == m->end()) {
        m->emplace(s, State{type, cred});
      } else {
        if (type < it->second.type) it->second.type = type;
        if (cred > it->second.cred) it->second.cred = cred;
      }
    };
    for (const Rule &r : rules) {
      if (cur.empty()) break;
      std::map<std::string, State> nxt;
      for (const auto &kv : cur) {
        const std::string &s = kv.first;
        unsigned char ty = kv.second.type;
        double cr = kv.second.cred;
        if (r.kind == Rule::Xform) {
          std::string ns;
          if (regex_replace_all(r.re, s, r.rep, &ns))
            put(&nxt, ns, ty, cr);
          else
            put(&nxt, s, ty, cr);
        } else if (r.kind == Rule::Erase) {
          if (!regex_full_match(r.re, s)) put(&nxt, s, ty, cr);
        } else if (r.kind == Rule::Derive) {
          std::string ns;
          if (regex_replace_all(r.re, s, r.rep, &ns)) {
            put(&nxt, s, ty, cr);
            unsigned char nt = std::max(ty, r.type);
            put(&nxt, ns, nt, cr + r.cred);
          } else {
            put(&nxt, s, ty, cr);
          }
        } else {  // Xlit
          std::string ns = translit(s, r.xmap);
          if (ns != s)
            put(&nxt, ns, ty, cr);
          else
            put(&nxt, s, ty, cr);
        }
      }
      cur.swap(nxt);
    }
    out->clear();
    out->reserve(cur.size());
    for (const auto &kv : cur)
      out->push_back(Spelling{kv.first, kv.second.type, kv.second.cred});
    std::sort(out->begin(), out->end(), [](const Spelling &a,
                                           const Spelling &b) {
      if (a.credibility != b.credibility)
        return a.credibility > b.credibility;
      if (a.type != b.type) return a.type < b.type;
      if (a.str.size() != b.str.size()) return a.str.size() < b.str.size();
      return a.str < b.str;
    });
  }
};

Projection::Projection() : impl_(new Impl()) {}
Projection::~Projection() = default;

bool Projection::LoadSchema(const std::string &schema_path) {
  impl_.reset(new Impl());
  if (schema_path.empty()) return false;
  std::vector<std::string> rules;
  if (!load_algebra_rules(schema_path, &rules)) return false;
  Impl imp;
  uint32_t h = 2166136261u;
  for (const auto &def : rules) {
    Rule r;
    if (!parse_rule(def, &r)) return false;  // 任一条失败 = 整体不应用
    if (r.kind == Rule::Xform || r.kind == Rule::Xlit) imp.conversion = true;
    for (char c : def) h = (h ^ (uint32_t)(unsigned char)c) * 16777619u;
    h = (h ^ 0x0A) * 16777619u;
    imp.rules.push_back(std::move(r));
  }
  imp.loaded = true;
  imp.hash = h;
  *impl_ = std::move(imp);
  return true;
}

bool Projection::loaded() const { return impl_ && impl_->loaded; }
bool Projection::has_conversion() const {
  return impl_ && impl_->loaded && impl_->conversion;
}
uint32_t Projection::hash() const {
  return impl_ && impl_->loaded ? impl_->hash : 0;
}

void Projection::Apply(const std::string &syllable,
                       std::vector<Spelling> *out) const {
  out->clear();
  if (!impl_ || !impl_->loaded) return;
  impl_->ApplyOne(syllable, out);
}

}  // namespace rime_llm_algebra
