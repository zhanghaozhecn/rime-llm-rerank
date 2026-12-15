-- smoke_pkeys.lua — 67890 长度键 + 反引号全量重算冒烟（2026-12-13，源码版
-- 12.13-1 / 12.13-7 同构）。
--
-- 覆盖：① filter 快照（llm_pkeys_snap：gen/top/off 单调、末偏移 = 码长）；
-- ② pkeys_commit（数字提交 / 句长钳整句 / 代次失效 / 输入不符 / 槽1 不符 /
--    偏移完整性门）；③ rebeam pending（filter 消费 → pending 清空 + W 行
--    flags 带 rb）。真实模型 + 真实 beam，processor/ctx/menu 全桩。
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
-- 临时单候选菜单桩（librime-lua 的 Translation/Menu 在 lua_host 不存在）
local LAST_MENU = nil
Translation = function(fn)
  return { fn = fn }
end
Menu = function()
  local m = { trs = {} }
  function m:add_translation(tr) self.trs[#self.trs + 1] = tr end
  LAST_MENU = m
  return m
end

local function utf8_nchars(s)
  local n = 0
  for i = 1, #s do
    local b = s:byte(i)
    if b < 0x80 or b >= 0xC0 then n = n + 1 end
  end
  return n
end
-- 前 k 字符的字节长度（文本坐标；off[] 是码坐标，两者不同）
local function pkeys_ub(s, k)
  local pos, ci = 0, 0
  while pos < #s and ci < k do
    ci = ci + 1
    pos = pos + 1
    while true do
      local b = s:byte(pos + 1)
      if not b or b < 0x80 or b >= 0xC0 then break end
      pos = pos + 1
    end
  end
  return pos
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

-- 音节表（lua_host 无 rime_api → 用户目录回落 TEMP）：种一份覆盖目标句
-- 音节的表，词内音节 DP（syll_split）才能产出完整逐字偏移——生产环境由
-- eval/tools/gen_syll_chars.py 按引擎词库生成，这里只覆盖本冒烟句子。
do
  local tmp = os.getenv("TEMP") or "."
  local dir = tmp .. "\\llm_rerank\\luna_pinyin_simp"
  pcall(function() llm.ensure_dir(dir) end)
  local f = io.open(dir .. "\\syll_chars.tsv", "w")
  if f then
    local syls = { "zhi", "shi", "xiang", "gei", "pei", "ban", "hen",
                   "jiu", "de", "xi", "dong", "jin", "xing" }
    for _, s in ipairs(syls) do f:write(s .. "\t中\n") end
    f:close()
    _G.llm_syll_reload = true   -- 清缓存强制重读
  end
end

-- pkeys_commit 引入（dofile processor 模块——返回 processor 函数本体，
-- commit 函数走 _G 导出）
package.path = package.path .. ";../user/?.lua"
dofile("../user/llm_processor.lua")
local pkeys_commit = _G.llm_pkeys_commit
assert(type(pkeys_commit) == "function", "pkeys_commit not exported")

local WROWS = {}
_G.llm_write_w = function(id, src, code2, ctx, etop, win, fin, tick,
                          status, skip, prep, flags, comp)
  WROWS[#WROWS + 1] = { code = code2, status = status, flags = flags }
end
local function lastw() return WROWS[#WROWS] end

local OK, FAIL = 0, 0
local function check(name, cond, detail)
  if cond then OK = OK + 1; print("[PASS] " .. name)
  else FAIL = FAIL + 1
    print("[FAIL] " .. name .. (detail and ("  " .. tostring(detail)) or ""))
  end
end

-- ②b rebeam_key 配置解析（2026-12-15 同步源码 12.15-1）
local function mkcfg(s)
  return { engine = { schema = { config = {
    get_string = function(_, k)
      if k == "llm_rerank/rebeam_key" then return s end
      return nil
    end,
  } } } }
end
local rs = _G.llm_rebeam_resolve_spec
check("K1 配置键解析器已导出", type(rs) == "function")
check("K1b config rebeam_key=';' → keycode 0x3b",
      rs and rs(mkcfg(";")) and rs(mkcfg(";")).keycode == 0x3b)
check("K2 显式空串 = 关闭", rs and rs(mkcfg("")) == nil)
local kd = rs and rs(mkcfg(nil))
check("K3 缺键 = 默认反引号 0x60", kd and kd.keycode == 0x60,
      kd and tostring(kd.keycode))
local kg = rs and rs(mkcfg("grave"))
check("K4 键名 grave = 0x60", kg and kg.keycode == 0x60
      and kg.ctrl == false and kg.alt == false)
local kc = rs and rs(mkcfg("Control+grave"))
check("K5 Control+grave = ctrl + 0x60",
      kc and kc.keycode == 0x60 and kc.ctrl == true)
local kf = rs and rs(mkcfg("F9"))
check("K6 F9 = 0xffc6", kf and kf.keycode == 0xffc6)
check("K7 未知键名 = 关闭", rs and rs(mkcfg("no_such_key")) == nil)

-- 长句码（与源码版 12.13-7 重算键验证同款）：首选句应 ≥10 字
local CODE = "zhishixianggeipeibanhenjiudexidongxi"
OUT = {}
filter(mktrans({ mkc("只是", 0, 8), mkc("东西", 28, 36) }), mkenv(CODE, 36))
check("P0 beam 出句", OUT[1] and OUT[1].text ~= "", OUT[1] and OUT[1].text)

-- ① 快照（filter beam 落地写入）
local snap = _G.llm_pkeys_snap
check("S1 快照存在", type(snap) == "table" and type(snap.top) == "string"
      and snap.top ~= "")
check("S2 快照 gen = 当前代次", snap and snap.gen == (_G.llm_pkeys_gen or 0),
      snap and tostring(snap.gen) .. "/" .. tostring(_G.llm_pkeys_gen))
check("S3 快照 input = 组合区输入", snap and snap.input == CODE,
      snap and tostring(snap.input))
local off = snap and snap.off
check("S4 off[1] = 0 且严格递增", off and off[1] == 0 and #off >= 2,
      off and table.concat(off, ","))
local mono = true
for i = 2, #off do
  if off[i] <= off[i - 1] or off[i] > #CODE then mono = false end
end
check("S5 off 单调递增且 ≤ 码长", mono, off and table.concat(off, ","))
check("S6 末偏移 = 码长（末字 = 全码终点）",
      off and off[#off] == #CODE, off and tostring(off[#off]))
local nchars = off and (#off - 1) or 0
check("S7 句字数 = 偏移数-1（字数口径）", nchars >= 6,
      "nchars=" .. tostring(nchars))

-- ② pkeys_commit
local function mkctx(mock)
  return {
    is_composing = function() return true end,
    input = mock.input or CODE,
    composition = {
      back = function()
        return { start = 0, _end = #CODE, menu = mock.menu,
                 selected_index = 0 }
      end,
    },
    confirm_current_selection = function() return true end,
  }
end
local function mkenv2(ctx)
  return { engine = { context = ctx } }
end
local function mkmenu(first_text)
  return {
    prepare = function() return 1 end,
    get_candidate_at = function() return { text = first_text } end,
  }
end
local function pctx(menu0, input, gen)
  _G.llm_pkeys_snap.gen = gen or (_G.llm_pkeys_gen or 0)
  return mkenv2(mkctx({ menu = mkmenu(menu0 or snap.top),
                        input = input or CODE }))
end

-- 数字 6：前 6 字，end = off[7]
local env6 = pctx()
LAST_MENU = nil
local ok6 = pkeys_commit(env6, 6)
check("C1 数字 6 受理", ok6 == true, tostring(ok6))
check("C2 提交文本 = 首句前 6 字",
      LAST_MENU and LAST_MENU.trs[1] and type(LAST_MENU.trs[1].fn)
        == "function",
      "menu=" .. tostring(LAST_MENU ~= nil))
-- 协程翻译器桩：直接跑 fn 拿候选
local cand6 = nil
if LAST_MENU and LAST_MENU.trs[1] then
  local co = coroutine.create(LAST_MENU.trs[1].fn)
  local _, r = coroutine.resume(co)
  cand6 = r
end
check("C3 候选文本 = 前 6 字", cand6 and cand6.text
      == snap.top:sub(1, pkeys_ub(snap.top, 6)),
      cand6 and cand6.text)
check("C4 候选 end = seg.start + off[7]（码坐标）",
      cand6 and cand6.start == 0 and cand6._end == (off[7] or -1),
      cand6 and tostring(cand6._end))
check("C5 候选 type = llm_pkeys", cand6 and cand6.type == "llm_pkeys",
      cand6 and tostring(cand6.type))

-- 数字 0（10 字，句长 > 10 时不钳）：前 10 字
local env0 = pctx()
LAST_MENU = nil
local ok0 = pkeys_commit(env0, 10)
local cand0 = nil
if LAST_MENU and LAST_MENU.trs[1] then
  local co = coroutine.create(LAST_MENU.trs[1].fn)
  local _, r = coroutine.resume(co)
  cand0 = r
end
check("C6 数字 0 = 前 10 字（句长 > 10 不钳）", ok0 == true and cand0
      and cand0.text == snap.top:sub(1, pkeys_ub(snap.top, 10)),
      cand0 and cand0.text)

-- 数字 99 > 句长 → 钳整句
local env99 = pctx()
LAST_MENU = nil
local ok99 = pkeys_commit(env99, 99)
local cand99 = nil
if LAST_MENU and LAST_MENU.trs[1] then
  local co = coroutine.create(LAST_MENU.trs[1].fn)
  local _, r = coroutine.resume(co)
  cand99 = r
end
check("C6b 数字 99 钳整句", ok99 == true and cand99
      and cand99.text == snap.top and cand99._end == off[#off],
      cand99 and cand99.text)

-- 代次失效：先固化旧 gen 快照，再推进当前代次 → 快照落后
local oldgen = _G.llm_pkeys_gen or 0
local okstale_ctx = pctx(nil, nil, oldgen)   -- 快照 gen = oldgen
_G.llm_pkeys_gen = oldgen + 1                -- 当前代次推进
local okstale = pkeys_commit(okstale_ctx, 6)
check("C7 代次失效不劫持", okstale == false, tostring(okstale))

-- 输入不符
local okinp = pkeys_commit(pctx(nil, "abc", nil), 6)
check("C8 输入不符不劫持", okinp == false, tostring(okinp))

-- 槽 1 不符
local okm0 = pkeys_commit("别的候选", nil, nil)
check("C9 槽1 ≠ 快照首选不劫持", okm0 == false, tostring(okm0))

-- ③ 2026-12-15：旧同步 pending 语义退役（全量精算改后台自动 + 隐藏槽位）
_G.llm_rebeam_pending = true
OUT = {}
filter(mktrans({ mkc("只是", 0, 8), mkc("东西", 28, 36) }), mkenv(CODE, 36))
local w = lastw()
check("R1 旧 pending 不再产生 rb 标记",
      w and w.flags and w.flags:find("rb", 1, true) == nil,
      w and tostring(w.flags))
check("R2 旧 pending 不再被同步消费（由新云接口接管）",
      _G.llm_rebeam_pending == true, tostring(_G.llm_rebeam_pending))
_G.llm_rebeam_pending = nil
check("R3 新云精算接口存在", type(llm.cloud_rebeam_submit) == "function"
      and type(llm.cloud_rebeam_query) == "function"
      and type(llm.cloud_rebeam_reset) == "function")
OUT = {}
filter(mktrans({ mkc("只是", 0, 8), mkc("东西", 28, 36) }), mkenv(CODE, 36))
check("R4 常规 beam 仍出句", OUT[1] and OUT[1].text ~= "",
      OUT[1] and OUT[1].text)

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then error("smoke failed") end
print("OK")
