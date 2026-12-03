-- smoke_beam_case.lua — 复现 shuiwudaochu（无上文）beam 排名与 token 分解
package.cpath = [[build/Release/?.dll]]
local SMK = os.getenv("TEMP") .. "\\beam_smoke"
os.execute('mkdir "' .. SMK .. '" 2>nul')
rime_api = { get_user_data_dir = function() return SMK end }
local rl = require("rime_llm")
rl.n_threads = 14
rl.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
rl.score("。", { "x" })
local t0 = rl.now_ms()
while not rl.is_ready() and rl.now_ms() - t0 < 180000 do end
assert(rl.is_ready(), "model not ready")

local function show(code, ctx)
  local r = rl.beam_sentences(code, ctx or "")
  print(string.format("== code=%s ctx='%s' full=%s pfx='%s' ntok=%d %.1fms",
    code, ctx or "", tostring(r and r.full_confident), r and r.prefix or "",
    r and r.n_tokens or 0, r and r.ms or -1))
  if type(r) ~= "table" then print("  NIL"); return end
  for i, s in ipairs(r.sentences) do
    local w = {}
    for _, x in ipairs(s.words or {}) do w[#w + 1] = x.w end
    print(string.format("  %d. %-10s score=%.4f  [%s]", i, s.text, s.score,
      table.concat(w, " | ")))
  end
end

show("shuiwudaochu", "")

-- token 分解（贪心分词，与 beam 同源）
local texts = { "水无道处", "税务导出", "水无", "道处", "水", "无", "道", "处",
                "税务", "导出", "水务", "水雾" }
local ids = rl.tok_ids(texts)
for _, t in ipairs(texts) do
  local a = ids[t]
  local s = {}
  if a then for _, id in ipairs(a) do s[#s + 1] = tostring(id) end end
  print(string.format("tok %-8s n=%d [%s]", t, a and #a or -1,
    table.concat(s, ",")))
end
print("OK")
