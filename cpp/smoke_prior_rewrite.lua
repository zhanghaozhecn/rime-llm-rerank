-- smoke_prior_rewrite.lua — 整句先验表 / 异形词改写冒烟（2026-12-08 插件版同步）
--
-- 覆盖：① llm.set_rewrites 装载 → beam 终态改写（自定义等长表）→ 清空恢复；
--       ② llm.dict_lex 第 4 参 sentence_bias.tsv → luna 类 kept + ApplyPriors
--          （status 带 prior=N）；缓存 v6 先验签名命中（同 N、显著更快）；
--       ③ xingma=true（形码，t2s=false）推导不崩。
-- 词典/先验路径默认取两仓相对位置，可用 env 覆盖：
--   SMOKE_DICT_LUNA / SMOKE_DICT_TERRA / SMOKE_BIAS
package.cpath = [[build/Release/?.dll]]
local SMK = os.getenv("TEMP") .. "\\prior_rw_smoke"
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
assert(type(rl.set_rewrites) == "function", "set_rewrites missing")

local OK, FAIL = 0, 0
local function check(name, cond, info)
    print(string.format("[%s] %s%s", cond and "PASS" or "FAIL", name,
                        cond and "" or ("  got=" .. tostring(info))))
    if cond then OK = OK + 1 else FAIL = FAIL + 1 end
end

-- ① 改写：自定义临时表（今天→今添，等长）
local rwf = SMK .. "\\rw.tsv"
local f = io.open(rwf, "wb")
f:write("# smoke\n今天\t今添\n")
f:close()
local s1 = rl.set_rewrites(rwf)
local top1 = (rl.beam_sentences("jintiantianqi", "") or {}).sentences or {}
top1 = top1[1] and top1[1].text
check("① set_rewrites 装载 rewrites=1",
      type(s1) == "string" and s1:match("rewrites=1") ~= nil, s1)
check("① 终态改写（今添天气）", top1 == "今添天气", top1)
rl.set_rewrites("")
local top2 = (rl.beam_sentences("jintiantianqi", "") or {}).sentences or {}
top2 = top2[1] and top2[1].text
check("① 清空改写恢复（今天天气）", top2 == "今天天气", top2)

-- ② 先验：luna（判据不过 kept）+ sentence_bias.tsv → builtin + priors
local D_LUNA = os.getenv("SMOKE_DICT_LUNA") or
    [[..\..\rime-llm-ime\bin\data\luna_pinyin.dict.yaml]]
local BIAS = os.getenv("SMOKE_BIAS") or
    [[..\..\rime-llm-ime\data\rime_llm\sentence_bias.tsv]]
local CACHE = SMK .. "\\lex_luna_bias.bin"
local r = rl.dict_lex(D_LUNA, CACHE, false, BIAS)
local prior_n = tonumber(tostring(r):match("prior=(%d+)")) or -1
check("② luna kept + priors（prior>0）",
      type(r) == "string" and r:match("kept") ~= nil and prior_n > 0, r)
local tA = rl.now_ms()
local r2 = rl.dict_lex(D_LUNA, CACHE, false, BIAS)
local ms = rl.now_ms() - tA
local prior_n2 = tonumber(tostring(r2):match("prior=(%d+)")) or -1
check("② 缓存 v6 先验签名命中（同 prior）", prior_n2 == prior_n, r2)
print(string.format("    cache reload %.0fms", ms))

-- ③ 形码（xingma=true）：**必须先验**（2026-12-09 修——形码码会与拼音字面
--    撞键，如 巧码 的=di 命中 `C 的 di -12`；即使传了偏置路径也必须 prior=0）
local D_TERRA = os.getenv("SMOKE_DICT_TERRA") or
    [[..\..\rime-llm-ime\bin\data\terra_pinyin.dict.yaml]]
local r3 = rl.dict_lex(D_TERRA, SMK .. "\\lex_terra_xm.bin", true, BIAS)
local p3 = tonumber(tostring(r3):match("prior=(%d+)"))
check("③ 形码 t2s=false 且忽略先验（prior=0）",
      type(r3) == "string" and p3 == 0, r3)
-- 还原 luna（避免影响后续冒烟）
rl.dict_lex(D_LUNA, CACHE, false, BIAS)

print(string.format("PASS=%d FAIL=%d", OK, FAIL))
if FAIL > 0 then os.exit(1) end
