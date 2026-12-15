-- smoke_sent_rank.lua — 手写层内排序链（2026-12-13 源码 12.13-4 生效链
-- 同构）冒烟：span 降序 → comp → tier → istop → cov（免费 CE）→ 加权 CE
-- → hit → rank；FREECE / CESTEPS 门不破坏候选集与确定性。
-- 真实模型 + 真实 beam，只桩引擎候选与环境。
-- 用法：cd cpp && lua_host.exe smoke_sent_rank.lua
--       另跑 RIME_LLM_SENT_FREECE=0 / RIME_LLM_SENT_CESTEPS=0 两臂（回归）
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
local function mkenv(input, seg, sid)
  return {
    engine = {
      schema = { schema_id = sid or "luna_pinyin_simp", config = {
        get_bool = function(_, k)
          if k == "llm_rerank/enabled" then return true end
          if k == "llm_rerank/debug_fusion" then return true end
          if k == "llm_rerank/sentence_mode" then return true end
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
_G.llm_sent_ltr = false   -- 手写链 = 生产主路径

local WROWS = {}
_G.llm_write_w = function(id, src, code2, ctx, etop, win, fin, tick,
                          status, skip, prep, flags, comp)
  WROWS[#WROWS + 1] = { code = code2, status = status, flags = flags,
                        win = win, fin = fin }
end
local function lastw() return WROWS[#WROWS] end

local OK, FAIL = 0, 0
local function check(name, cond, detail)
  if cond then OK = OK + 1; print("[PASS] " .. name)
  else FAIL = FAIL + 1
    print("[FAIL] " .. name .. (detail and ("  " .. tostring(detail)) or ""))
  end
end
local function run(cands, input, seg, ctx, sid)
  OUT = {}
  CTX = ctx or ""
  filter(mktrans(cands), mkenv(input, seg, sid))
  return OUT
end
local function order()
  local t = {}
  for _, c in ipairs(OUT) do t[#t + 1] = c.text end
  return table.concat(t, ",")
end

-- A：短码满覆盖层（水务/水雾引擎词，beam 首选 税务）——istop 恒层内第一，
-- FREECE 默认开（CE 证据批 ≤32 行，路径前缀走免费行）。
run({ mkc("水务", 0, 6), mkc("水雾", 0, 6) }, "shuiwu", 6)
-- 2026-12-14 规则变更（源码同批）：无上文不吃 CE + istop 退出排序 →
-- 短码满覆盖同台时同层 = 引擎序（水务/水雾 在前），注入词税务落层末尾。
local a1_has_tax = false
for _, c in ipairs(OUT) do
  if c.text == "税务" then a1_has_tax = true end
end
check("A1 无上文同层=引擎序（水务在前，税务在菜单内）",
      OUT[1] and OUT[1].text == "水务" and a1_has_tax, OUT[1] and OUT[1].text)
local o1 = order()
local has = {}
for _, c in ipairs(OUT) do has[c.text] = true end
check("A2 候选集完整（税务/水务/水雾）",
      has["税务"] and has["水务"] and has["水雾"], o1)
check("A3 W 行 ok 且 flags 含 wr", lastw() and lastw().status == "ok"
      and lastw().flags and lastw().flags:find("wr", 1, true) ~= nil,
      lastw() and tostring(lastw().flags))
-- 确定性：两次同序
run({ mkc("水务", 0, 6), mkc("水雾", 0, 6) }, "shuiwu", 6)
check("A4 排序确定（两次同序）", order() == o1, order() .. " vs " .. o1)

-- B：层内 CE 排序生效证据——引擎池加「同 span 引擎词」，beam rank_words
-- 未命中者按 cov/CE 排；至少不回退引擎序（水务 仍在 水雾 前或等序，
-- 且无候选丢失）。这里只验链路不崩 + 成员不丢 + 置顶不变。
run({ mkc("水务", 0, 6), mkc("水雾", 0, 6), mkc("水味", 0, 6) }, "shuiwu", 6)
local hb = {}
for _, c in ipairs(OUT) do hb[c.text] = true end
check("B1 三引擎词全保留", hb["水务"] and hb["水雾"] and hb["水味"], order())
local b2_has_tax = false
for _, c in ipairs(OUT) do
  if c.text == "税务" then b2_has_tax = true end
end
check("B2 短码同台：引擎序在前、注入词在菜单内（同 A1 新语义）",
      OUT[1] and OUT[1].text == "水务" and b2_has_tax, OUT[1] and OUT[1].text)

-- D：emoji/简繁 ShadowCandidate 排序证据按真身文本（2026-12-15）：
-- 1 码输入下真实汉字读音是 slice 前缀（tier1），emoji 影子文本「🈶」若
-- 直接查读音表会 miss → 误判 tier0 插到最前；须剥真身「有」同层。
local function mkshadow(orig_txt, shown)
  return { text = shown, comment = "", type = "simplified",
           start = 0, _end = 1,
           get_genuines = function()
             return { { text = orig_txt, type = "phrase" } }
           end }
end
run({ mkc("有", 0, 1), mkc("要", 0, 1), mkshadow("有", "🈶") }, "y", 1)
local pd = {}
for i, c in ipairs(OUT) do pd[c.text] = i end
check("D1 emoji 影子不插到真身之前（🈶 在 有/要 之后）",
      pd["🈶"] and pd["有"] and pd["要"]
          and pd["🈶"] > pd["有"] and pd["🈶"] > pd["要"],
      order())

-- E：1 码单字 tier 三档（2026-12-15 精确化）：-1 无读音证据不再当整读层，
-- 与前缀层同层按引擎序混排；整读 r==1 仍最先。
local orig_exact = llm.single_char_exact_reading
llm.single_char_exact_reading = function(t, slice)
  if t == "的" or t == "到" or t == "生" then return 0 end
  if t == "神" then return 1 end
  if t == "屌" or t == "石" then return -1 end
  return orig_exact and orig_exact(t, slice) or -1
end
local function pos_of(seqout, t)
  for i, c in ipairs(seqout) do if c.text == t then return i end end
  return nil
end
local NOSYL = "tier_smoke_no_syll"   -- 无 syll_chars 表 → 走读音表 fallback
run({ mkc("的", 0, 1), mkc("屌", 0, 1), mkc("到", 0, 1), mkc("石", 0, 1) },
    "d", 1, nil, NOSYL)
local p1, p2, p3, p4 = pos_of(OUT, "的"), pos_of(OUT, "屌"),
                       pos_of(OUT, "到"), pos_of(OUT, "石")
check("E1 -1 无读音证据不顶到前缀层前（引擎序 的,屌,到,石）",
      p1 and p2 and p3 and p4 and p1 < p2 and p2 < p3 and p3 < p4,
      order())
run({ mkc("生", 0, 4), mkc("石", 0, 4), mkc("神", 0, 4) }, "shen", 4,
    nil, NOSYL)
local q1, q2, q3 = pos_of(OUT, "神"), pos_of(OUT, "生"), pos_of(OUT, "石")
check("E2 整读(1)仍最先，前缀(0)/无证据(-1)同层引擎序",
      q1 and q2 and q3 and q1 < q2 and q2 < q3, order())
llm.single_char_exact_reading = orig_exact

-- C：长句槽位 2sn + FREECE 同跑（全句路径前缀候选多）
run({ mkc("今天", 0, 7), mkc("天气", 7, 13) }, "jintiantianqi", 13)
local nbg = 0
for _, c in ipairs(OUT) do
  if c.type == "ngram_group" then nbg = nbg + 1 end
end
check("C1 2sn：beam 句 ≤ 2 条（top+第二句）", nbg >= 1 and nbg <= 2,
      "n=" .. tostring(nbg))
check("C2 候选 1 = beam 句", OUT[1] and OUT[1].type == "ngram_group",
      OUT[1] and (OUT[1].text .. "/" .. tostring(OUT[1].type)))

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then error("smoke failed") end
print("OK")
