-- smoke_live_passthrough.lua — 整句直通分支调试行发射冒烟（2026-12-07）
--
-- 背景（真机报障）：直通分支（engine_order）此前只发 S 行就 return，而
-- L 头 / B 摘要 / C 候选行全在层1 块里 → 整句模式调试窗口永远空白。
-- 本冒烟接管 llm.live_write 收集协议行，断言直通路径下三类行都发出，
-- 且未计算项为空串（查看器显示「—」，不显「0.0 = 14·log1p(0)」假公式）。
package.cpath = [[build/Release/?.dll]]

local OUT = {}
function yield(c) table.insert(OUT, c) end
ShadowCandidate = function(c, t, txt, cm, inherit) return c end
CTX = ""
_G.llm_context_get = function() return CTX, "com" end

local llm = require("rime_llm")
llm.n_threads = 14
llm.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
llm.score("预热", { "x" })
local t0 = os.clock()
while not llm.is_ready() do
  if os.clock() - t0 > 180 then error("model load timeout") end
end

-- 接管管道写入（live() 走 pcall(llm.live_write, line)）
local LIVE = {}
llm.live_write = function(line) table.insert(LIVE, line); return true end

local filter = dofile("../user/llm_filter.lua")
assert(type(filter) == "function", "filter not loaded")

-- beam 候选注入需要全局 Candidate 构造器（同 smoke_beam_filter）
function Candidate(t, s, e, txt, cm)
  return { text = txt, comment = cm or "", type = t, start = s, _end = e }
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
local function mkenv(input, seg)
  return {
    engine = {
      schema = { schema_id = "luna_pinyin_simp", config = {
        get_bool = function(_, k)
          if k == "llm_rerank/enabled" then return true end
          if k == "llm_rerank/debug_fusion" then return true end
          if k == "llm_rerank/sentence_mode" then return true end
          return nil
        end,
        get_int = function(_, k)
          if k == "llm_rerank/ce_cands" then return 5 end
          if k == "llm_rerank/sent_beam" then return 6 end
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
          if k == "engine/filters" then
            return { size = 2, get_value_at = function(_, i)
              local n = { [0] = "simplifier", [1] = "llm_filter" }
              return { get_string = function() return n[i] end }
            end }
          end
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

local OK, FAIL = 0, 0
local function check(name, cond, detail)
  if cond then OK = OK + 1; print("[PASS] " .. name)
  else FAIL = FAIL + 1
    print("[FAIL] " .. name .. (detail and ("  " .. tostring(detail)) or ""))
  end
end

local function run(code, cands, seg, ctx)
  OUT, LIVE = {}, {}
  CTX = ctx or ""
  filter(mktrans(cands), mkenv(code, seg))
  local by = {}
  for _, l in ipairs(LIVE) do
    local tag = l:sub(1, 1)
    by[tag] = by[tag] or {}
    table.insert(by[tag], l)
  end
  return by
end

-- 用例 1：满覆盖词同台（直通主路径，水务/水雾 都在引擎里）
local R1 = run("shuiwu", { mkc("水务", 0, 2), mkc("水雾", 0, 2) }, 2)
check("1.1 S 行存在（engine_order 直通标记）", R1.S and #R1.S >= 1,
      R1.S and R1.S[1])
check("1.2 L 头行已补发（直通分支）", R1.L and #R1.L == 1)
check("1.3 C 候选行已补发（引擎原序）", R1.C and #R1.C >= 2,
      R1.C and #R1.C)
check("1.4 B 摘要行（beam 出句时）", R1.B and #R1.B == 1)
if R1.C and R1.C[1] then
  local f = {}
  for p in (R1.C[1] .. "|"):gmatch("([^|]*)|") do f[#f + 1] = p end
  check("1.5 C 行字段数 = 29（协议 v11）", #f == 29, #f)
  check("1.6 未计算项为空串（s1/ce/eff/uni/fused/fb/u1）",
        f[4] == "" and f[5] == "" and f[6] == "" and f[7] == ""
        and f[8] == "" and f[16] == "" and f[17] == "",
        table.concat(f, "~", 4, 8))
  check("1.7 win=1（直通全量透传）", f[12] == "1", f[12])
  -- 层内 beam 排序（v10，2026-12-10）后首位不一定是引擎第 1 个候选：
  -- 只要求 eng 字段有效（引擎序/追加候选位次）。
  check("1.8 首位 eng >= 1", (tonumber(f[2]) or 0) >= 1, f[2])
end
if R1.L and R1.L[1] then
  local n = select(2, R1.L[1]:gsub("|", ""))
  check("1.9 L 行字段数 = 12（含候选数）", n + 1 == 12, n + 1)
end

-- 用例 2：新码（引擎无满覆盖词，beam 置顶）
local R2 = run("jintiantianqi",
               { mkc("今天", 0, 7), mkc("天气", 7, 13), mkc("金田", 0, 7) }, 13)
check("2.1 直通下仍有 L/C", R2.L and R2.C and #R2.C >= 2)
check("2.2 候选序首位 = beam 句（置顶形态透传）",
      OUT[1] and OUT[1].text == "今天天气", OUT[1] and OUT[1].text)
check("2.3 B 行首选句 = beam 句",
      R2.B and R2.B[1] and R2.B[1]:find("今天天气", 1, true) ~= nil)

-- 用例 2b（协议 v11）：直通 C 行排序键 span/comp/cov + B 行尾第二句
if R2.C then
  local found_span = false
  for _, ln in ipairs(R2.C) do
    local ff = {}
    for p in (ln .. "|"):gmatch("([^|]*)|") do ff[#ff + 1] = p end
    if #ff == 29 and ff[27] ~= "" and ff[28] ~= "" and ff[29] ~= "" then
      found_span = true
      break
    end
  end
  check("2.4 C 行 span/comp/cov 字段（f26-28）已填", found_span)
end
if R2.B and R2.B[1] then
  local n = select(2, R2.B[1]:gsub("|", "")) + 1
  check("2.5 B 行字段数 = 16（v11 含 s2 三字段）", n == 16, n)
end

-- 用例 3：C 行上限 20
local many = {}
for i = 1, 40 do many[i] = mkc("词" .. i, 0, 2) end
local R3 = run("ci", many, 2)
check("3.1 C 行封顶 20", R3.C and #R3.C == 20, R3.C and #R3.C)

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then os.exit(1) end
print("OK")
