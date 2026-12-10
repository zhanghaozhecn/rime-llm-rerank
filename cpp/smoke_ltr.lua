-- smoke_ltr.lua — 插件版 LTR 树表推理冒烟（2026-12-10）
-- 验 llm.ltr_score：与源码版同模型（cpp/ltr_model.h，10k with-uf，65 树）；
-- 用训练集真实特征行对比 LightGBM raw_score（Python 复算值，容差 1e-6）。
-- 纯查表，不需要加载模型。
package.cpath = [[build/Release/?.dll]]
rime_api = { get_user_data_dir = function() return (os.getenv("TEMP") or ".") end }
local rl = require("rime_llm")
assert(type(rl.ltr_score) == "function", "ltr_score missing")

local rows = {
  -- ltr_10k.tsv 第 0/1/5 行（36 特征，顺序 = ltr_model.h）
  { 6,2,2,0,1,0,0,0,1,2,2,1,8.853,0,1,0,0,0,0,0,2,64,1,2.8916,0,0,0,0,0,
    0.720432,0.277898,0.720432,0,4,6,20 },
  { 6,2,1,0,1,0,0,0,1,3,3,1,9.4882,0,0,0,0,0,0,0,2,64,2,3.5268,0.6352,0,0,0,
    0,0.720432,0.277898,0.720432,0,4,6,20 },
  { 6,2,2,0,1,0,0,0,1,2,2,1,8.853,0,1,0,0,0,0,0,2,64,1,2.8916,0,0,0,0,0,
    0.720432,0.277898,0.720432,0,4,6,20 },
}
-- 第 2 行 = 第 0 行复制（同分验证）
local expect = { 2.036422030458942, 1.3226719804628044, 2.036422030458942 }
local sc = rl.ltr_score(rows)
assert(type(sc) == "table" and #sc == 3, "ltr_score result shape")
for i = 1, 3 do
  print(string.format("row%d score=%.12f expect=%.12f", i, sc[i], expect[i]))
  assert(math.abs(sc[i] - expect[i]) < 1e-6,
         string.format("row%d mismatch: %.12f vs %.12f", i, sc[i], expect[i]))
end
-- 空/短行容错：不足 36 特征按 0 补
local ok = rl.ltr_score({ {}, { 6 } })
assert(type(ok) == "table" and #ok == 2, "short row tolerance")
print("SMOKE OK")
