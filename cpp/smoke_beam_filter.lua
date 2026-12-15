-- smoke_beam_filter.lua — 插件版模式 1（整句 ∧ 非 ngram）LLM beam 接线冒烟
-- （2026-12-03）
--
-- 覆盖：候选 1 = beam 首选满句、候选 2 = 第二句（2026-12-13 槽位 2sn，
-- 自信前缀槽退役）、引擎原生 sentence 被替换、beam 文本不进 CE 窗。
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
local CFG_TAU = nil   -- 2026-12-15：配置项 sent_c2_tau 测试桩（nil = 方案缺键）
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
        get_double = function(_, k)
          if k == "llm_rerank/sent_c2_tau" then return CFG_TAU end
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

-- 2026-12-13：LTR 树模型排序退役默认关（源码 12.13-4 同构）。下面 A–G 的
-- 「手写分层 exact order」断言在默认关下跑（= 生产主路径）；LTR 路径在 H
-- 段单独验（=true 重开：pin 不变、路径生效、确定性）。

-- W 行捕获（2026-12-06 直通冒烟）：桩掉真写入器（lua_host 无 rime 用户
-- 目录，真函数本就是 no-op），逐运行检查 status/flags/window。
local WROWS = {}
_G.llm_write_w = function(id, src, code2, ctx, etop, win, fin, tick,
                          status, skip, prep, flags, comp)
  WROWS[#WROWS + 1] = { code = code2, status = status, skip = skip,
                        flags = flags, win = win, fin = fin }
end
local function lastw() return WROWS[#WROWS] end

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
-- 2026-12-13 槽位 2sn：top + 第二句。2026-12-14 候选 2 显示门（用户令，
-- 源码版同构；同日修订）：**第二句自身概率 < 1% 不显示**（≥1% 才放），
-- 取消首句判断——全自信 jintiantianqi 的 p1≈1 → p2<1% → 默认只见 top；
-- _G.llm_sent_c2_tau=0 恢复旧行为（恒显示第二句）。
check("A3 候选2门：第二句概率<1% 隐（nbeam==1）", nbeam == 1, "nbeam=" .. nbeam)
-- 2026-12-14 组句 comment = 句子概率（用户令）：候选 1 comment 形如 "98.6%"
check("A3z 组句 comment 显示概率",
      OUT[1] and type(OUT[1].comment) == "string"
          and OUT[1].comment:match("^%d+%.%d%%$") ~= nil,
      OUT[1] and tostring(OUT[1].comment))
-- 2026-12-06 直通：无 CE 窗（层1/准入/评分全跳过）——W 行 flags=nofreq、
-- window = 透传序（beam 置顶在前）；旧「beam 不进 CE 窗」语义在 G 段回退
-- 路径复验。
do
  local w = lastw()
  check("A4 直通 W 行 flags 含 nofreq（v10 可带 ,wr/,uf）",
        w and w.flags and w.flags:find("nofreq", 1, true) ~= nil,
        w and tostring(w.flags))
  check("A4b 直通 window 前 20 = 透传序（beam 在前）",
        w and w.win and w.win[1] == "今天天气", w and table.concat(w.win or {}, ","))
end
-- A3b：门关（_G.llm_sent_c2_tau=0）→ 恢复恒显示第二句（2sn 旧行为）
_G.llm_sent_c2_tau = 0
run({ mkc("今天", 0, 7), mkc("天气", 7, 13), mkc("金田", 0, 7) },
    "jintiantianqi", 13)
do
  local nb2 = 0
  for _, c in ipairs(OUT) do
    if c.type == "ngram_group" then nb2 = nb2 + 1 end
  end
  check("A3b 门关（tau=0）：显示 top + 第二句（nbeam>=2）", nb2 >= 2,
        "nbeam=" .. nb2)
  check("A3c 候选 2 为第二句（满覆盖）",
        OUT[2] and OUT[2].text ~= "今天天气" and OUT[2]._end == 13,
        OUT[2] and (OUT[2].text .. "@" .. tostring(OUT[2]._end)))
  check("A3d 候选 2 comment 显示概率",
        OUT[2] and type(OUT[2].comment) == "string"
            and OUT[2].comment:match("^%d+%.%d%%$") ~= nil,
        OUT[2] and tostring(OUT[2].comment))
end
_G.llm_sent_c2_tau = nil
-- 2026-12-15 用户令：整句模式不限制输入编码——mock code_pattern='.{2,}' 下
-- 1 码输入也应触发 LLM 推理（整句模式忽略 code_pattern；字词模式仍受约束）。
run({ mkc("无", 0, 1), mkc("未", 0, 1) }, "w", 1)
do
  local nwb = 0
  for _, c in ipairs(OUT) do
    if c.type == "ngram_group" then nwb = nwb + 1 end
  end
  local w = lastw()
  check("A5 整句模式 1 码也推理（忽略 code_pattern）",
        nwb >= 1 and w and w.status == "ok",
        "nbeam=" .. nwb .. " status=" .. tostring(w and w.status))
end
-- 2026-12-15 配置项 sent_c2_tau：方案值 0 → 恒显示第二句；方案值 1 → 隐藏
-- 低概率第二句（jintiantianqi p2<1）；缺键回落默认 0.01（A3 已验隐藏）。
CFG_TAU = 0
run({ mkc("今天", 0, 7), mkc("天气", 7, 13), mkc("金田", 0, 7) },
    "jintiantianqi", 13)
do
  local nb = 0
  for _, c in ipairs(OUT) do
    if c.type == "ngram_group" then nb = nb + 1 end
  end
  check("A3e 配置 sent_c2_tau=0：显示第二句（nbeam>=2）", nb >= 2,
        "nbeam=" .. nb)
end
CFG_TAU = 1
run({ mkc("今天", 0, 7), mkc("天气", 7, 13), mkc("金田", 0, 7) },
    "jintiantianqi", 13)
do
  local nb = 0
  for _, c in ipairs(OUT) do
    if c.type == "ngram_group" then nb = nb + 1 end
  end
  check("A3f 配置 sent_c2_tau=1：隐藏低概率第二句（nbeam==1）", nb == 1,
        "nbeam=" .. nb)
end
CFG_TAU = nil

-- B：jttqzm 不全自信 → 候选 2 = 最长自信前缀（span 截断）
-- 2026-12-04 统一上文规则：空上文垫「。」锚（原裸 BOS），jttqzm 首选
-- 随锚定分布变化（怎么 → 真美）；候选 2 仍是其最长自信前缀。
-- 2026-12-15 删除句末闭合项后首选回「今天天气这么」（wx1000 A/B：闭合项
-- 仅 +1 句 / 1000，已按用户令整项删除）。
run({ mkc("今天天气", 0, 4), mkc("具体", 0, 4), mkc("今天", 0, 2) },
    "jttqzm", 6)
check("B1 候选 1 = 今天天气这么", OUT[1] and OUT[1].text == "今天天气这么",
      OUT[1] and OUT[1].text)
-- 2026-12-10 3sp：候选 2 = 第二句（满覆盖），候选 3 = 自信前缀 今天天气@4
check("B2 候选 2 = 第二句（满覆盖）",
      OUT[2] and OUT[2].text ~= (OUT[1] and OUT[1].text) and OUT[2]._end == 6,
      OUT[2] and (OUT[2].text .. "@" .. tostring(OUT[2]._end)))
-- 2026-12-13 槽位 2sn（源码版同构）：自信前缀槽退役——beam 句恰 2 条
--（top + 第二句）且全部满覆盖（_end == 6），无前缀槽。
local nbg_b, b_allfull = 0, true
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then
    nbg_b = nbg_b + 1
    if c._end ~= 6 then b_allfull = false end
  end
end
check("B2b 2sn：beam 句恰 2 条且无前缀槽", nbg_b == 2 and b_allfull,
      "n=" .. tostring(nbg_b))

-- C：有上文（非空 ctx）同链路；引擎仍无满覆盖词 → 保持置顶
run({ mkc("今天", 0, 7), mkc("天气", 7, 13) },
    "jintiantianqi", 13, "我们上午讨论了会议安排")
check("C1 有上文候选择 1 仍为 beam 句", OUT[1] and OUT[1].text == "今天天气",
      OUT[1] and OUT[1].text)

-- E：短码存在满覆盖词 → 直通 + **满覆盖层 beam 排序**（2026-12-09 用户令）：
-- 类型分层仍是第一优先级（满覆盖精确 > 联想/补全、单字整读 > 前缀简拼）；
-- 同层内 LLM beam 到的字词按 share 名次前置，未命中保持引擎序；OOV 恒尾。
-- 本用例 beam 首选 = 税务（引擎池没有）→ 前置，引擎序 水务/水雾 随后。
run({ mkc("水务", 0, 6), mkc("水雾", 0, 6) }, "shuiwu", 6)
-- 2026-12-14 规则变更：无上文不吃 CE、hit/rank 也已删除 → 同层顺序 =
-- 引擎序，beam 注入词（引擎没有）落该 span 层末尾。旧断言「beam 命中前置」
-- 已不成立（记录新语义）。
local e1_ord = table.concat((function() local t = {}
  for _, c in ipairs(OUT) do t[#t + 1] = c.text end
  return t end)(), ",")
check("E1 无上文：同层=引擎序（水务,水雾 在前，注入词税务在其层末尾）",
      string.find(e1_ord, "水务,水雾") == 1 and string.find(e1_ord, "税务") ~= nil,
      e1_ord)
-- 2026-12-14：无上文不吃 CE + istop 退出排序 → 注入词不再置顶，只验在菜单内
local e2_found = false
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then e2_found = true end
end
check("E2 beam 词（ngram_group）在菜单内（不置顶，见 E1 新语义）", e2_found,
      tostring(e2_found))
local e3_cnt = 0
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then e3_cnt = e3_cnt + 1 end
end
check("E3 ngram_group 恒 1 条（不重复注入）", e3_cnt == 1,
      "ngroup=" .. tostring(e3_cnt))
local wr = WROWS[#WROWS]
check("E4 W 行 ok + flags 含 nofreq（直通标记；v10 可带 ,wr/,uf）",
      wr and wr.status == "ok" and wr.flags
        and wr.flags:find("nofreq", 1, true) ~= nil,
      wr and (tostring(wr.status) .. "/" .. tostring(wr.flags)))
check("E5 W window = 透传序（引擎序 + beam 追加）",
      wr and wr.win and wr.win[1] == "水务" and wr.win[2] == "水雾"
        and wr.win[3] == "税务",
      wr and table.concat(wr.win or {}, ","))

-- E4 引擎已有同文本（税务）→ 不重复注入，直通序 = 纯引擎序
run({ mkc("税务", 0, 6), mkc("水务", 0, 6) }, "shuiwu", 6)
local ngrp = 0
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then ngrp = ngrp + 1 end
end
check("E6 同文本满覆盖词不重复注入", ngrp == 0, "ngroup=" .. ngrp)
check("E7 直通序 = 引擎原序（税务,水务）",
      OUT[1] and OUT[1].text == "税务" and OUT[2] and OUT[2].text == "水务",
      table.concat((function() local t = {}
        for _, c in ipairs(OUT) do t[#t + 1] = c.text end
        return t end)(), ","))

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

-- G：直通回退开关（2026-12-06）：_G.llm_sent_fusion=true（或 env
-- RIME_LLM_SENT_FUSION=1）→ 旧融合管线照常——层1 词频 + CE 评分 + 融合
-- 序 + span 显示序，beam 句回 CE 窗同台比较。
_G.llm_sent_fusion = true
run({ mkc("水务", 0, 6), mkc("水雾", 0, 6) }, "shuiwu", 6)
local wr2 = lastw()
local taxwin2 = false
for _, t in ipairs(wr2 and wr2.win or {}) do
  if t == "税务" then taxwin2 = true end
end
check("G1 FUSION 回退：beam 句回 CE 窗同台融合（旧管线可用）", taxwin2,
      wr2 and table.concat(wr2.win or {}, ","))
check("G2 FUSION 回退：W 行无 nofreq 标记",
      wr2 and (wr2.flags or "") ~= "nofreq",
      wr2 and tostring(wr2.flags))
_G.llm_sent_fusion = nil

-- H：树模型（LTR）已于 2026-12-14 删除（源码同批），本节断言退役。
-- 手写分层链的行为由 A–G 段覆盖。

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then error("smoke failed") end
print("OK")
