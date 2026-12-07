-- smoke_ce4.lua — CE / tok_ids 冒烟（2026-12-03，插件版；2026-12-07
-- 字词 CE 回归 CE1-3 re-baseline：4-token 候选现走 CE1-3 + 尾锚 3，
-- 原 step4 路径已移除，断言为排名/打印类不受影响）
-- 只需模型；不依赖引擎。token id 序列 + 多 token 候选评分。
package.cpath = [[build/Release/?.dll]]
local SMK = os.getenv("TEMP") .. "\\ce4_smoke"
os.execute('mkdir "' .. SMK .. '" 2>nul')
rime_api = { get_user_data_dir = function() return SMK end }
local rl = require("rime_llm")
rl.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
rl.cpu_cores = 14
-- 懒加载：先调一次 score 触发 load_model_async，再轮询
rl.score("。", { "今天", "天气" })
local t0 = rl.now_ms()
while not rl.is_ready() and rl.now_ms() - t0 < 120000 do end
assert(rl.is_ready(), "model not ready")

local texts = { "今天天气", "我们是学生", "复旦大学", "今天", "天气", "天天",
                "今天天气很好", "复旦大学附属" }
local ids = rl.tok_ids(texts)
assert(type(ids) == "table", "tok_ids returned nil")
for _, t in ipairs(texts) do
    local a = ids[t]
    assert(type(a) == "table" and #a >= 1, "tok_ids missing " .. t)
    print(string.format("ids %s n=%d first=%d", t, #a, a[1]))
end

local r = rl.score("今天天气很好", texts)
assert(type(r) == "table", "score failed")
local sc = rl.get_scores()
assert(type(sc) == "table", "get_scores failed")
local sorted = {}
for t, v in pairs(sc) do sorted[#sorted + 1] = { t, v } end
table.sort(sorted, function(x, y) return x[2] > y[2] end)
for i, kv in ipairs(sorted) do
    print(string.format("score %d %s %.4f", i, kv[1], kv[2]))
end
print("OK")
