-- smoke_beam_uf.lua — 插件版「用户词频进 beam」冒烟（2026-12-09）
-- 验 llm.beam_uf_* 增量镜像 + beam token 先验：注入高频词后 top1 翻转；
-- 清空镜像后逐位回到基线（空账本零扰动）。
package.cpath = [[build/Release/?.dll]]
local SMK = os.getenv("TEMP") .. "\\beam_uf_smoke"
os.execute('mkdir "' .. SMK .. '" 2>nul')
rime_api = { get_user_data_dir = function() return SMK end }
local rl = require("rime_llm")
rl.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
rl.n_threads = 14
rl.score("。", { "今天" })
local t0 = rl.now_ms()
while not rl.is_ready() and rl.now_ms() - t0 < 180000 do end
assert(rl.is_ready(), "model not ready")
assert(type(rl.beam_uf_now) == "function", "beam_uf_now missing")
assert(type(rl.beam_uf_put) == "function", "beam_uf_put missing")
assert(type(rl.beam_uf_clear) == "function", "beam_uf_clear missing")

local function top(code)
  local r = rl.beam_sentences(code, "", {})
  return r and r.sentences and r.sentences[1] and r.sentences[1].text or nil,
         r
end

local base = top("shijian")
print("base=" .. tostring(base))
rl.beam_uf_now(100)
rl.beam_uf_put("事件", "shijian", 500, 100)
local hit, hres = top("shijian")
print("freq=" .. tostring(hit))
rl.beam_uf_put("事件", "shijian", 0, 100)  -- dee=0 应被忽略
rl.beam_uf_clear()
local back, bres = top("shijian")
print("back=" .. tostring(back))

assert(base == "时间", "baseline expected 时间, got " .. tostring(base))
assert(hit == "事件", "freq expected 事件, got " .. tostring(hit))
assert(back == base, "clear expected " .. tostring(base) .. ", got " ..
       tostring(back))
-- 协议 v10 调试字段（2026-12-09）：beam_dbg 的 uf_on/uf_tick/uf_entries/
-- uf_hits 与 C++ Result 同源——B/U 行数据源。
assert(hres and hres.uf_on == true, "uf_on expected true")
assert(hres and hres.uf_tick == 100, "uf_tick expected 100, got " ..
       tostring(hres and hres.uf_tick))
assert(hres and (hres.uf_entries or 0) >= 1, "uf_entries expected >=1")
assert(hres and type(hres.uf_hits) == "table" and #hres.uf_hits == 1,
       "uf_hits expected 1 hit")
local uh = hres and hres.uf_hits and hres.uf_hits[1]
assert(uh and uh.text == "事件" and uh.start == 0 and uh["end"] == 7,
       "uf_hit span expected 事件@0-7")
assert(uh and uh.bonus > 5.9 and uh.bonus <= 6.01,
       "uf_hit bonus expected cap 6, got " .. tostring(uh and uh.bonus))
assert(bres and type(bres.uf_hits) == "table" and #bres.uf_hits == 0,
       "uf_hits empty after clear")
print("SMOKE OK")
