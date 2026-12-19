// llm_algebra.h — 方案 speller/algebra 拼写投影（2026-12-19）。
//
// 目的：插件版 beam 的音节格靠「输入码形 vs 读音」串匹配。全拼方案
// 输入码 = 词典规范读音；但通过 speller/algebra 做音节编码转换的方案
// （pdsp_zj 2 码、双拼、带调 terra 等）输入码是规范读音经 algebra 变换
// 后的拼写，beam 拿不到 librime 编译期 prism 的映射。本组件读取方案已
// 解析的 schema（build/<id>.schema.yaml）里的 speller/algebra，逐音节
// 复刻 librime Projection::Apply(Script*) 语义，产出：
//   规范读音（如 jin1 / zhong1）→ 若干用户可输入拼写（如 jn / vs）
// 供 llm_dict_lex 把 beam 读音表换成「输入拼写」键（与 librime prism
// spelling → syllable 映射同源）。
//
// 支持 librime Calculus 全部运算：xform / derive / erase / abbrev /
// fuzz / xlit（含 derive 的 /correction /abbrev /fuzz 标签）；正则子集
// 覆盖 Rime 方案常见写法：^ $ . 字符类 [a-z] [^..] 分组 (...) (?:...)
// 交替 | 量词 * + ? {m,n} 转义 \d \w \s 及字面、前瞻 (?=) (?!)、
// 后顾 (?<=) (?<!)，替换串 $n/${n}/$0/$&/\L\U\E。不支持的正则构造
// 使整条投影加载失败（按 librime 口径：加载失败 = 不应用 algebra）。
#ifndef RIME_LLM_ALGEBRA_H_
#define RIME_LLM_ALGEBRA_H_

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace rime_llm_algebra {

// 单条拼写结果：str = 输入拼写；type 采用 librime SpellingType 数值
//（0 正常 / 1 模糊 / 2 简拼 / 3 补全）；credibility = 通道可信度累加。
struct Spelling {
  std::string str;
  unsigned char type = 0;
  double credibility = 0.0;
};

class Projection {
 public:
  Projection();
  ~Projection();
  Projection(const Projection &) = delete;
  Projection &operator=(const Projection &) = delete;

  // 读取已解析方案 schema 的 speller/algebra。成功返回 true；文件缺失/
  // 规则无法解析/不支持的构造返回 false（调用方按「无 algebra」处理，
  // 保持规范读音不变）。hash = 规则内容指纹（缓存键用，失败为 0）。
  bool LoadSchema(const std::string &schema_path);

  bool loaded() const;
  // 是否存在改写型规则（xform/xlit）——即 algebra 不是单纯「追加简拼/
  // 派生变体」，而是真正转换音节拼写。luna/rime_ice 这类纯 derive/
  // abbrev 方案不触发换表（保持编译期读音表零扰动）。
  bool has_conversion() const;
  // 规则内容 FNV-1a 32（规则文本逐行拼接）；未加载 = 0。
  uint32_t hash() const;

  // 对一个规范音节（如 "jin1"）应用完整规则序列，输出最终拼写清单
  //（按 credibility 降序、type 升序、长度升序、字典序稳定排序）。
  // 无输出 = 该音节被 erase 清除。
  void Apply(const std::string &syllable, std::vector<Spelling> *out) const;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace rime_llm_algebra

#endif  // RIME_LLM_ALGEBRA_H_
