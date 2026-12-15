-- smoke_cloud.lua — 自动全量精算隐藏槽位冒烟（2026-12-15，两版同构）
-- 覆盖：C++ 后台 cloud_rebeam_submit/query/reset（计算中→就绪、新一代取消
-- 旧任务）；llm_filter 每键自动调度（不改变常规候选）；_G.llm_cloud_commit
-- 临时菜单提交隐藏句；输入变化清旧结果。
-- 运行（需真实模型）：cd cpp && RIME_LLM_CLOUD_HINT=0 lua_host.exe smoke_cloud.lua
package.cpath = [[build/Release/?.dll]]

local OUT = {}
function yield(c) table.insert(OUT, c) end
ShadowCandidate = function(c, t, txt, cm, inherit) return c end
local CTX = ""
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

function Candidate(t, s, e, txt, cm)
  return { text = txt, comment = cm or "", type = t, start = s, _end = e }
end
local LAST_MENU = nil
Translation = function(fn) return { fn = fn } end
Menu = function()
  local m = { trs = {} }
  function m:add_translation(tr) self.trs[#self.trs + 1] = tr end
  LAST_MENU = m
  return m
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
local function simp_filters()
  return { size = 2,
    get_value_at = function(_, i)
      local names = { [0] = "simplifier", [1] = "llm_filter" }
      return { get_string = function() return names[i] end }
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

local WROWS = {}
_G.llm_write_w = function(id, src, code2, ctx, etop, win, fin, tick,
                          status, skip, prep, flags, comp)
  WROWS[#WROWS + 1] = { code = code2, status = status, flags = flags }
end
_G.llm_write_m = function() end
_G.llm_new_event = function() return "W-test" end
_G.llm_debug_flush = function() end
_G.llm_debug_p = function() end
_G.llm_debug_d = function() end
_G.llm_async_harvest = function() end
_G.llm_user_dir = nil

local OK, FAIL = 0, 0
local function check(name, cond, detail)
  if cond then OK = OK + 1; print("[PASS] " .. name)
  else FAIL = FAIL + 1
    print("[FAIL] " .. name .. (detail and ("  " .. tostring(detail)) or ""))
  end
end
local function msleep(ms)
  local t = os.clock()
  while (os.clock() - t) * 1000 < ms do end
end
local function wait_ready(input, code, timeout_ms)
  local t0 = llm.now_ms()
  local state, text = 0, ""
  while llm.now_ms() - t0 < (timeout_ms or 8000) do
    state, text = llm.cloud_rebeam_query(input, code)
    if state == 2 then return state, text end
    if state == 0 then return state, text end
    msleep(15)
  end
  return state, text
end

local filter = dofile("../user/llm_filter.lua")
assert(type(filter) == "function", "filter not loaded")
package.path = package.path .. ";../user/?.lua"
dofile("../user/llm_processor.lua")

-- ① C++ 后台提交/查询/重置（typo 码：全量精算纠错）
check("C0 cloud_set_hint_enabled 导出",
      type(llm.cloud_set_hint_enabled) == "function")
check("C0b hint 开关可关/可开",
      llm.cloud_set_hint_enabled(false) == true
      and llm.cloud_set_hint_enabled(true) == true)
local CODE = "jintiandetinaqi"
llm.cloud_rebeam_reset()
local ok_sub = llm.cloud_rebeam_submit(CODE, "", {
  input = CODE, base_top = "今天的题哪起", key = "`",
  beam = 4, corr = true, xingma = false,
})
check("C1 submit 受理", ok_sub == true, tostring(ok_sub))
local st1 = llm.cloud_rebeam_query(CODE, CODE)
check("C2 提交后状态=计算中(1)", st1 == 1, tostring(st1))
local st2, ctext = wait_ready(CODE, CODE, 12000)
check("C3 后台精算就绪(2)且出句", st2 == 2 and type(ctext) == "string"
      and ctext ~= "", tostring(st2) .. " text=" .. tostring(ctext))
llm.cloud_rebeam_reset()
local st3 = llm.cloud_rebeam_query(CODE, CODE)
check("C4 reset 后状态=0", st3 == 0, tostring(st3))

-- ② 新一代取消旧任务（旧输入查询立即失效）
local CODE_A = "jintiantianqi"
local CODE_B = "woshizhongguoren"
llm.cloud_rebeam_submit(CODE_A, "", { input = CODE_A, key = "`", corr = true })
llm.cloud_rebeam_submit(CODE_B, "", { input = CODE_B, key = "`", corr = true })
local st_a = llm.cloud_rebeam_query(CODE_A, CODE_A)
check("C5 新提交后旧输入查询=0", st_a == 0, tostring(st_a))
llm.cloud_rebeam_reset()

-- ③ filter 自动调度：常规候选照常输出，隐藏句可查；输入变化清旧句
OUT = {}
filter(mktrans({ mkc("今天的题哪起", 0, #CODE) }), mkenv(CODE, #CODE))
check("F1 常规候选仍由 filter 输出", OUT[1] and OUT[1].text ~= "",
      OUT[1] and OUT[1].text)
local stf, ftxt = wait_ready(CODE, CODE, 15000)
check("F2 filter 自动精算就绪", stf == 2 and ftxt ~= "",
      tostring(stf) .. " text=" .. tostring(ftxt))
-- 提交路径：临时单候选菜单覆盖活动段
local confirmed = false
local cenv = {
  engine = { context = {
    input = CODE,
    is_composing = function() return true end,
    composition = { back = function()
      return { start = 0, _end = #CODE, selected_index = 0 }
    end },
    confirm_current_selection = function() confirmed = true; return true end,
  } },
}
LAST_MENU = nil
local okc = _G.llm_cloud_commit(cenv, ftxt)
local cand = nil
if LAST_MENU and LAST_MENU.trs[1] then
  local co = coroutine.create(LAST_MENU.trs[1].fn)
  local _, r = coroutine.resume(co)
  cand = r
end
check("F3 提交隐藏句受理", okc == true and confirmed == true)
check("F4 候选=精算句 + 覆盖整段", cand and cand.text == ftxt
      and cand.start == 0 and cand._end == #CODE
      and cand.type == "llm_cloud", cand and cand.text)

-- 输入变化：旧隐藏句清除，新输入重新进入计算中
OUT = {}
local CODE2 = "jintiantianqi"
filter(mktrans({ mkc("今天天气", 0, #CODE2) }), mkenv(CODE2, #CODE2))
local st_old = llm.cloud_rebeam_query(CODE, CODE)
check("F5 输入变化后旧隐藏句失效", st_old == 0, tostring(st_old))
local st_new = llm.cloud_rebeam_query(CODE2, CODE2)
check("F6 新输入进入计算中(1)", st_new == 1, tostring(st_new))
llm.cloud_rebeam_reset()

-- 异步计算条关闭（cloud_hint=false）：后台精算仍照常调度
OUT = {}
local CODE3 = "woshizhongguoren"
filter(mktrans({ mkc("我是中国人", 0, #CODE3) }), mkenv(CODE3, #CODE3))
local st_h0 = llm.cloud_rebeam_query(CODE3, CODE3)
-- 注：mkenv 不提供 cloud_hint 键（缺键默认开）；此处仅验证缺键默认与调度
check("F7 缺键 cloud_hint 默认不阻断调度", st_h0 == 1 or st_h0 == 2,
      tostring(st_h0))
llm.cloud_rebeam_reset()

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then error("smoke_cloud failed") end
print("OK")
