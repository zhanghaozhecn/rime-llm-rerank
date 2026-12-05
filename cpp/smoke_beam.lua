-- smoke_beam.lua — 插件版 LLM beam 冒烟（2026-12-03）
-- 只需模型；不依赖引擎。验 beam_sentences：质量、自信前缀、增量延迟。
package.cpath = [[build/Release/?.dll]]
local SMK = os.getenv("TEMP") .. "\\beam_smoke"
os.execute('mkdir "' .. SMK .. '" 2>nul')
rime_api = { get_user_data_dir = function() return SMK end }
local rl = require("rime_llm")
rl.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
rl.n_threads = 14
-- 懒加载：先调一次 score 触发 load_model_async，再轮询
rl.score("。", { "今天", "天气" })
local t0 = rl.now_ms()
while not rl.is_ready() and rl.now_ms() - t0 < 120000 do end
assert(rl.is_ready(), "model not ready")
assert(type(rl.beam_sentences) == "function", "beam_sentences missing")

local function show(code, ctx, tag)
    -- CE step1 合批（2026-12-05）：第 3 参传候选文本表（超集预计划）——
    -- 模拟 lua 侧传入；C++ 侧 ctx 防御比对保证语义安全。
    local texts = { "今天", "天气", "我们", "中国", "人民" }
    local r = rl.beam_sentences(code, ctx or "", texts)
    if type(r) ~= "table" then
        print(string.format("[%s] %s -> nil", tag or "cold", code))
        return
    end
    local s = r.sentences[1]
    print(string.format(
        "[%s] %s -> '%s' sents=%d full=%s ntok=%d pfx='%s' end=%d %.1fms",
        tag or "cold", code, s and s.text or "?", #(r.sentences or {}),
        tostring(r.full_confident), r.n_tokens, r.prefix or "",
        r.prefix_end or 0, r.ms or -1))
    if s and s.words then
        local w = {}
        for _, x in ipairs(s.words) do
            w[#w + 1] = string.format("%s@%d", x.w, x.e)
        end
        print("    words=" .. table.concat(w, "/"))
    end
    if r.sentences and r.sentences[2] then
        print("    s2='" .. r.sentences[2].text .. "'")
    end
end

-- 冷启动质量
show("jintiantianqi", "")
show("womenshixuesheng", "")
show("jintiantianqi", "我们")
-- 增量：逐键前缀（同 ctx），观察延迟
local seq = "zhonghuarenmingongheguo"
for i = 2, #seq do
    show(seq:sub(1, i), "", "inc")
end
-- 简拼（自建缩写格）
show("jttqzm", "")
show("bjdx", "")
show("zgr", "")
-- 上下文
show("jintiantianqi", "今天下午的会议改到明天上午")
print("OK")
