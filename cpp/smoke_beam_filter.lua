-- smoke_beam_filter.lua — 插件版模式 1（整句 ∧ 非 ngram）LLM beam 接线冒烟
-- （2026-12-03）
--
-- 覆盖：候选 1 = beam 首选满句、候选 2 = 全自信第二句 / 不全自信最长自信
-- 前缀（span 截到前缀码位）、引擎原生 sentence 被替换、beam 文本不进 CE 窗。
-- 真实模型 + 真实 beam（C++ 侧），只桩引擎候选与环境。
package.cpath = [[build/Release/?.dll]]

local OUT = {}
function yield(c) table.insert(OUT, c) end
ShadowCandidate = function(c, t, txt, cm, inherit) return c end
local CTX = ""
_G.llm_context_get = function()
  return CTX, "com"
end

local llm = require("rime_llm")
llm.n_threads = 14
llm.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
llm.score("预热", { "x" })
local t0 = os.clock()
while not llm.is_ready() do
  if os.clock() - t0 > 180 then error("model load timeout") end
end

function Candidate(t, s, e, txt, cm)
  return { text = txt, comment = cm or "", type = t, start = s, _end = e }
end

local function simp_filters()
  return { size = 2,
    get_value_at = function(_, i)
      local names = { [0] = "simplifier", [1] = "llm_filter" }
      return { get_string = function() return names[i] end }
    end }
end
local function mkenv(input, seg, stale_ngram)
  return {
    engine = {
      schema = { schema_id = "luna_pinyin_simp", config = {
        get_bool = function(_, k)
          if k == "llm_rerank/enabled" then return true end
          if k == "llm_rerank/debug_fusion" then return true end
          if k == "llm_rerank/sentence_mode" then return true end
          if k == "llm_rerank/ngram_group" then return stale_ngram == true end
          return nil
        end,
        get_int = function(_, k)
          if k == "llm_rerank/ce_cands" then return 5 end
          return nil
        end,
        get_string = function(_, k)
          if k == "llm_rerank/code_pattern" then return ".{2,}" end
          if k == "llm_rerank/model_path" then return llm.model_path end
          if k == "speller/delimiter" then return " '" end
          if k == "simplifier/option_name" then return "zh_simp" end
          return nil
        end,
        get_list = function(_, k)
          if k == "engine/filters" then return simp_filters() end
          return nil
        end,
      } },
      context = {
        input = input,
        composition = { back = function() return { start = 0, _end = seg } end },
        get_option = function() return true end,
      },
    },
  }
end
local function mkc(t, s, e)
  return { text = t, comment = "", type = "table", start = s, _end = e }
end
local function mktrans(cands)
  return { iter = function(self)
    local i = 0
    return function() i = i + 1; return cands[i] end
  end }
end

local filter = dofile("../user/llm_filter.lua")
assert(type(filter) == "function", "filter not loaded")

local OK, FAIL = 0, 0
local function check(name, cond, detail)
  if cond then OK = OK + 1; print("[PASS] " .. name)
  else FAIL = FAIL + 1
    print("[FAIL] " .. name .. (detail and ("  " .. tostring(detail)) or ""))
  end
end
local function find_text(t)
  for i, c in ipairs(OUT) do if c.text == t then return i, c end end
  return nil
end

local function run(cands, input, seg, ctx, stale_ngram)
  OUT = {}
  CTX = ctx or ""
  filter(mktrans(cands), mkenv(input, seg, stale_ngram))
  return OUT
end

-- A：jintiantianqi 全自信 → 候选 1 = 今天天气；**只显示 1 条 beam 句**
-- （2026-12-03 用户定案：不再出第二句，避免两条满句撑宽候选框）。
-- 引擎**没有**满覆盖词（只有子词）→ LLM 句保持置顶。
run({ mkc("今天", 0, 7), mkc("天气", 7, 13), mkc("金田", 0, 7) },
    "jintiantianqi", 13)
check("A1 候选 1 = beam 首选句", OUT[1] and OUT[1].text == "今天天气",
      OUT[1] and OUT[1].text)
check("A2 候选 1 满覆盖", OUT[1] and OUT[1].start == 0 and OUT[1]._end == 13)
local nbeam = 0
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then nbeam = nbeam + 1 end
end
check("A3 全自信只显示 1 条 beam 句", nbeam == 1, "nbeam=" .. nbeam)
local win = (_G.llm_last_window and _G.llm_last_window.window) or {}
local inwin = false
for _, t in ipairs(win) do
  if t == "今天天气" then inwin = true end   -- beam 候选 1 不进 CE 窗
end
check("A4 beam 文本不进 CE 窗", not inwin, table.concat(win, ","))

-- B：jttqzm 不全自信 → 候选 2 = 最长自信前缀（span 截断）
-- 2026-12-04 统一上文规则：空上文垫「。」锚（原裸 BOS），jttqzm 首选
-- 随锚定分布变化（怎么 → 真美）；候选 2 仍是其最长自信前缀。
run({ mkc("今天天气", 0, 4), mkc("具体", 0, 4), mkc("今天", 0, 2) },
    "jttqzm", 6)
check("B1 候选 1 = 今天天气真美", OUT[1] and OUT[1].text == "今天天气真美",
      OUT[1] and OUT[1].text)
check("B2 候选 2 = 自信前缀 今天天气@4",
      OUT[2] and OUT[2].text == "今天天气" and OUT[2]._end == 4,
      OUT[2] and (OUT[2].text .. "@" .. tostring(OUT[2]._end)))

-- C：有上文（非空 ctx）同链路；引擎仍无满覆盖词 → 保持置顶
run({ mkc("今天", 0, 7), mkc("天气", 7, 13) },
    "jintiantianqi", 13, "我们上午讨论了会议安排")
check("C1 有上文候选择 1 仍为 beam 句", OUT[1] and OUT[1].text == "今天天气",
      OUT[1] and OUT[1].text)

-- E：短码存在满覆盖词（非引擎组句）→ LLM 句同台融合、不置顶、不出前缀。
-- E1 引擎无同文本 → beam 句补进候选并进 CE 窗
run({ mkc("水务", 0, 6), mkc("水雾", 0, 6) }, "shuiwu", 6)
win = (_G.llm_last_window and _G.llm_last_window.window) or {}
local taxwin, shortbeam = false, false
for _, t in ipairs(win) do
  if t == "税务" then taxwin = true end
end
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" and c._end < 6 then shortbeam = true end
end
check("E1 满覆盖词存在时 LLM 句进 CE 窗（同台融合）", taxwin,
      table.concat(win, ","))
check("E2 此时不出自信前缀", not shortbeam)

-- E2 引擎已有同文本（税务）→ 不重复注入
run({ mkc("税务", 0, 6), mkc("水务", 0, 6) }, "shuiwu", 6)
local ngrp = 0
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then ngrp = ngrp + 1 end
end
check("E3 同文本满覆盖词不重复注入", ngrp == 0, "ngroup=" .. ngrp)

-- D：码不可达（z 开头无音节）→ beam nil，不崩、按引擎序输出
run({ mkc("在", 0, 1), mkc("贼", 0, 1) }, "zz", 2)
check("D1 beam 失败不崩且输出非空", #OUT >= 1, #OUT)

-- F：旧方案残留 ngram_group: true → 读取端忽略，整句仍走 beam
-- （2026-12-03 真机 weishenru 报障根因：ngram 档 + 无万象资产 → 整键跳过 LLM）
run({ mkc("今天", 0, 7), mkc("天气", 7, 13) }, "jintiantianqi", 13, "", true)
check("F1 残留 ngram_group 被忽略，beam 仍出候选 1",
      OUT[1] and OUT[1].text == "今天天气", OUT[1] and OUT[1].text)
check("F2 _G.llm_ngram_group 恒 false", _G.llm_ngram_group == false,
      tostring(_G.llm_ngram_group))

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then error("smoke failed") end
print("OK")
