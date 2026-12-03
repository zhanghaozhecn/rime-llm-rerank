-- smoke_beam_parity.lua — 插件 beam 增量 vs 冷对拍（2026-12-03）
-- 同一进程内逐键增量跑一串前缀；RIME_LLM_BEAM_NOREUSE=1 时同一脚本退化为
-- 全量。两跑输出 diff 即增量一致性。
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

local seqs = {
  "jintiantianqi", "zhonghuarenmingongheguo", "womenshixuesheng",
  "nihaoshiji", "women", "shuxue", "jttqzm", "bjdx",
  -- 2026-12-03 真机报障回归：增量重放曾把同一质量算两遍（logaddexp 膨胀）
  "shuiwudaochu",
}
for _, s in ipairs(seqs) do
  for i = 2, #s do
    local code = s:sub(1, i)
    local r = rl.beam_sentences(code, "")
    if type(r) == "table" and r.sentences[1] then
      print(string.format("%s\t%s\t%s\t%d\t%s",
        code, r.sentences[1].text, r.prefix or "", r.prefix_end or 0,
        r.sentences[2] and r.sentences[2].text or ""))
    else
      print(code .. "\tNIL\t\t0\t")
    end
  end
end
print("DONE")
