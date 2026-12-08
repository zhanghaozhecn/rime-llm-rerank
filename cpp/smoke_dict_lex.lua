-- smoke_dict_lex.lua — 方案词典自动读音推导冒烟（2026-12-04 插件版同步）
--
-- 覆盖：luna 判据不过 kept → terra applied + 带调数字码出句 → 缓存命中 →
-- 切回 luna builtin restored → wugniu applied + 吴拼出句 →
-- 合成繁体词典 → 简体 token 词级命中（T2S 归一化，2026-12-08）。
-- 词典路径默认取两仓相对位置，可用 env 覆盖：
--   SMOKE_DICT_LUNA / SMOKE_DICT_TERRA / SMOKE_DICT_WUGNIU
package.cpath = [[build/Release/?.dll]]
local SMK = os.getenv("TEMP") .. "\\dict_lex_smoke"
os.execute('mkdir "' .. SMK .. '" 2>nul')
rime_api = { get_user_data_dir = function() return SMK end }
local rl = require("rime_llm")
rl.n_threads = 14
rl.model_path = os.getenv("SMOKE_MODEL") or
    ((os.getenv("APPDATA") or ".") .. "/Rime/chime12l-q4km.gguf")
rl.score("。", { "今天", "天气" })
local t0 = rl.now_ms()
while not rl.is_ready() and rl.now_ms() - t0 < 120000 do end
assert(rl.is_ready(), "model not ready")
assert(type(rl.dict_lex) == "function", "dict_lex missing")

local OK, FAIL = 0, 0
local function check(name, cond, info)
    print(string.format("[%s] %s%s", cond and "PASS" or "FAIL", name,
                        cond and "" or ("  got=" .. tostring(info))))
    if cond then OK = OK + 1 else FAIL = FAIL + 1 end
end

local D_LUNA = os.getenv("SMOKE_DICT_LUNA") or
    [[..\..\rime-llm-ime\bin\data\luna_pinyin.dict.yaml]]
local D_TERRA = os.getenv("SMOKE_DICT_TERRA") or
    [[..\..\rime-llm-ime\bin\data\terra_pinyin.dict.yaml]]
local D_WG = os.getenv("SMOKE_DICT_WUGNIU") or
    [[..\..\probe-scratch\wugniu\wugniu_lopha.dict.yaml]]
local function fexists(p)
    local f = io.open(p, "rb")
    if f then f:close() return true end
    return false
end

-- ① luna：无调全拼 → 判据不过 kept（编译期表保持）
local r1 = rl.dict_lex(D_LUNA, SMK .. "\\lex_luna.bin")
check("① luna kept", type(r1) == "string" and r1:match("kept") ~= nil, r1)

-- ② terra：带调词典 → applied；带调数字码出句
local r2 = rl.dict_lex(D_TERRA, SMK .. "\\lex_terra.bin")
check("② terra applied", type(r2) == "string" and r2:match("applied") ~= nil,
      r2)
local b2 = rl.beam_sentences("jin1tian1tian1qi4", "")
check("② terra 带调码出句", type(b2) == "table" and b2.sentences[1] ~= nil
          and b2.sentences[1].text == "今天天气",
      b2 and (b2.sentences and b2.sentences[1] and b2.sentences[1].text or
              "nil"))
if type(b2) == "table" and b2.sentences[1] then
    print("    jin1tian1tian1qi4 -> " .. b2.sentences[1].text)
end

-- ③ 缓存：再调一次（LoadCache 命中）仍 applied 且显著更快
local t3 = rl.now_ms()
local r3 = rl.dict_lex(D_TERRA, SMK .. "\\lex_terra.bin")
local dt3 = rl.now_ms() - t3
check("③ terra 缓存命中 applied", type(r3) == "string"
          and r3:match("applied") ~= nil, r3)
print(string.format("    cache reload %.0fms", dt3))

-- ④ 切回 luna：builtin restored；luna 码恢复出句
local r4 = rl.dict_lex(D_LUNA, SMK .. "\\lex_luna.bin")
check("④ luna restored", type(r4) == "string"
          and (r4:match("restored") ~= nil or r4:match("kept") ~= nil), r4)
local b4 = rl.beam_sentences("jintiantianqi", "")
check("④ luna 无调码出句", type(b4) == "table" and b4.sentences[1] ~= nil
          and b4.sentences[1].text == "今天天气",
      b4 and b4.sentences and b4.sentences[1] and b4.sentences[1].text or "nil")

-- ⑤ wugniu：吴拼无调字母码 → applied（unknown_syls 路径）；吴拼码出句
if fexists(D_WG) then
    local r5 = rl.dict_lex(D_WG, SMK .. "\\lex_wg.bin")
    check("⑤ wugniu applied", type(r5) == "string"
              and r5:match("applied") ~= nil, r5)
    if type(r5) == "string" then print("    " .. r5) end
    local b5 = rl.beam_sentences("meqchij", "")
    check("⑤ wugniu 码出句", type(b5) == "table" and b5.sentences[1] ~= nil,
          b5 and b5.sentences and b5.sentences[1] and b5.sentences[1].text or
              "nil")
    if type(b5) == "table" and b5.sentences[1] then
        print("    meqchij -> " .. b5.sentences[1].text)
    end
    -- ⑥ 还原：切回 luna（覆盖 wugniu 已换表的还原路径）
    local r6 = rl.dict_lex(D_LUNA, SMK .. "\\lex_luna.bin")
    check("⑥ luna restored（wugniu 后）", type(r6) == "string"
              and r6:match("restored") ~= nil, r6)
else
    print("[SKIP] wugniu dict not found: " .. D_WG)
end

-- ⑦ 合成繁体词典：繁体词条 → 简体 token 词级命中（T2S 归一化）。
-- 词典只有一条 `時間\tzy ci`，Chime token 是简体「时间」：旧 S2T 路径
-- 词级键对不上（只做逐字变体），归一化后词典键变「时间」→ 词级直接命中；
-- 且换表后只有这一条词元路径，zyci 必出 时间。
local synth = SMK .. "\\synth_trad.dict.yaml"
local sf = assert(io.open(synth, "wb"))
sf:write("---\nname: synth_trad\nversion: \"1\"\nsort: by_weight\n...\n",
         "時\tzy\n間\tci\n時間\tzy ci\n")
sf:close()
local r7 = rl.dict_lex(synth, SMK .. "\\lex_synth.bin")
check("⑦ 合成繁体词典 applied", type(r7) == "string"
          and r7:match("applied") ~= nil, r7)
check("⑦ 词级命中（T2S）", type(r7) == "string"
          and r7:match("word=[1-9]") ~= nil, r7)
local b7 = rl.beam_sentences("zyci", "")
check("⑦ zyci -> 时间", type(b7) == "table" and b7.sentences[1] ~= nil
          and b7.sentences[1].text == "时间",
      b7 and b7.sentences and b7.sentences[1] and b7.sentences[1].text or "nil")
local r8 = rl.dict_lex(D_LUNA, SMK .. "\\lex_luna.bin")
check("⑧ luna restored（合成词典后）", type(r8) == "string"
          and r8:match("restored") ~= nil, r8)

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then error("smoke failed") end
print("OK")
