-- llm_filter.lua — LLM candidate rerank filter
-- 由 schema llm_rerank.enabled 控制：true | false
-- false 时不加载 DLL，不推理，候选原样透传
--
-- 异步基建（2026-11-22，两版同构）：评分移出按键路径——DLL 持久评分线程
-- （覆盖式任务槽 + 代次中断），字词模式 submit+wait（等价既有同步评分）。
-- **2026-11-23 修**：整句模式也改为 submit + 短预算 wait（150ms）——此前
-- "投递即走"使当前键只能显示层 1 序、LLM 结果仅在同指纹重查时可见（真机
-- 连续整句打字实测从未上屏）；超时仍回退挂账 pending。快照缓存指纹 =
-- 上文\x1f候选\x1e子词清单拼接串。

local llm = nil
local llm_loaded_for = nil  -- enabled value when llm was loaded

-- 融合系数 β 为内置常数（2026-11-05 用户定案：标定产物退出用户配置面——用户没有
-- 标定能力；与 FREQ_TAU=400 同待遇。调整 = 改代码随下次发版生效）：
-- 前缀软确认（2026-11-24 定案：合并单一路线，取代窗口 A + 句级 B 两路）：
-- 唯一 pending 生产者 = 组句（ngram）给文本 + 窗口融合序投票：
--   ① 组句侧：top-20 组句按前导词(lead) 分组做 softmax，P(lead) ≥ 0.95
--      （研究库 §「组句『自信前缀』的更本质度量」：同精度下召回比"5 条
--      lead 全一致"高 51%；阈值 0.90 会掉进双峰低谷，0.95–0.97 才稳）；
--   ② 窗口侧：该 lead 文本必须是**窗口融合序第 1** 且 span 对齐（文本一致
--      铁律：同码同长同音字不得按区间捡）——位次即 CE 全序比较，再加 CE
--      margin 净收益反降（研究库 §「窗口侧只认第 1」）；
--   ③ 守卫（2026-11-24 真机定案，音节单位）：确认后**剩余 ≥2 音节**，
--      单字 lead 不再有"余 1 例外"（下载 xiazai 在 xia 确认「下」→ 剩 zai
--      只能出单字，2 字词被拆）。组句句子字数 = 音节数（中文一字一音节）；
--      不用码数——简拼/双拼/混拼下码数与音节数无固定关系。
-- 挂起后由 llm_processor 下一键执行 ctx:select → Segment::Close 截段 →
-- Forward + Compose 只重译剩余码（组合区内预确认，不上屏）。
-- 开关 = 方案节 `llm_rerank/ngram_group`（GUI「N-gram 组句候选」复选框）：
-- 前缀确认的唯一信号源是组句 lead，2026-11-24 用户定案并入同一开关
-- （独立键 `prefix_confirm` 退役、读取端忽略）；生效条件 = 整句模式 +
-- 组句开 + 方案输出简体。
-- θ 与单字倍数已退役（位次门不需要 θ）；组句返回空（码切在音节中间）的窗
-- 不再自动确认（研究库：该档窗口 A 精度仅 56.8%）。
local PREFIX_CONFIRM_P = 0.95
-- 冒烟/调参入口：_G.llm_prefix_confirm_p（0..1）覆盖阈值。
local function prefix_confirm_p()
    local v = tonumber(_G.llm_prefix_confirm_p)
    if v and v >= 0 and v <= 1 then return v end
    return PREFIX_CONFIRM_P
end
-- 前缀确认的绝对置信度门（2026-11-25 研究定案；2026-11-30 去掉 <4 字下限）：
--   窗口融合序第 1 候选的**首 token CE**（原始正 CE，小 = 模型认为该词很
--   可能）≤ 阈值才自动确认。现行门只看相对位次/概率质量，绝对置信度能挡
--   掉"整个窗都不靠谱"的同音错确认（研究库 2026-11-25：95.27→97.15%，
--   确认量 95.3%，K=2/5/12 净收益全部上升）。
--   **有效上文 <4 字的一律不确认已于 2026-11-30 删除**：它在 2026-11-25
--   「P≥0.95 无模型 + 99% 精度」下标定；τ=0.903（98.5% 目标）的行级混合域
--   上，该下限把 345 行（331 对/14 错）挡在门外、精度只多 0.04pp——去掉后
--   触发 85.6→86.9%、精度 98.54→98.50%。无 CE（空上文 freq_only）仍过不了
--   模型/ce1（CE 未就绪 → 不确认），排序行为不变。
-- 0 = 关闭 ce1 回退门（模型缺失时退回旧行为）；`_G` 钩子供真机 A/B。
local PREFIX_CE1_DEFAULT = 11.0
do
    local v = tonumber(os.getenv("RIME_LLM_PREFIX_CE1"))
    if v and v >= 0 then PREFIX_CE1_DEFAULT = v end
end
local function prefix_ce1_thr()
    local v = tonumber(_G.llm_prefix_ce1)
    if v and v >= 0 then return v end
    return PREFIX_CE1_DEFAULT
end
-- 整句模式同步等待预算（2026-11-23 修）：原先整句模式"投递即走"，当前键
-- 只能显示层 1 序，LLM 评分只在同指纹重查时才用上（真机实测连续打字从未
-- 上屏）。改为每键最多等这么久——真机 100ms/键实测 6 个长词候选的
-- 3-token 打分约 65ms，150ms 留余量；超时仍回退挂账 pending（层 1 序）。
local SENTENCE_WAIT_MS = 150
-- 冒烟/调参入口（同 theta 模式）：_G.llm_sentence_wait_ms 置 0 = 不等，
-- 强制走旧的挂账 pending 路径（超时回退分支的测试用）。
local function sentence_wait_ms()
    local v = tonumber(_G.llm_sentence_wait_ms)
    if v and v >= 0 then return v end
    return SENTENCE_WAIT_MS
end
local FREQ_BETA = 14 -- 对数词频融合系数（2026-11-14 默认模型改
                     -- Qwen2.5-0.5B 后重标定: 用户域 34k + wiki 池化
                     -- 180k 网格, kCeW (1.0,1.10,0.60)+β14 偶半选→奇半
                     -- 验四半区一致, 见研究库 calibrate_model_05b; 旧
                     -- v3 (1.05/0.45/β12) 为 0.8B 标定值）
                     -- fused = score + β·log(1+eff) + log(0.5·p1)
                     --   p1 = 用户累计 Unigram 平滑概率（llm_processor 维护,
                     --   _G.user_unigram_term 查询; 累计 Bigram 项已退役
                     --   2026-11-08, 见研究库 §三十七）
-- sentence_mode 整句模式（2026-11-22 用户定案，取代 two_code_sentence 两码整句）：
-- 候选覆盖整个活动段（cand.start/_end == 段边界 = 音节数一致的满覆盖候选，
-- 由引擎音节切分 lattice 决定，简拼/单韵母短码天然正确）进 LLM 评分窗，
-- 部分覆盖候选保持引擎序排后。两码一字方案下与旧「词长==⌊码长/2⌋」
-- 逐位等价（4 码 = 2 音节满覆盖 ⟺ 词长 2）。默认 false。

-- CE 偏置（2026-11-26 用户定案改名，原「词码对（扣分）修正」）：
-- 表放用户目录 `llm_rerank/<方案>/ce_bias.tsv`（属有状态资产；旧名
-- llm_pairfix.tsv 只读兜底一次），**一个文件装两种键**（同格式、方案级
-- 共用；一个方案要么整句要么字词，按候选文本长度分流）：
--   ① 词键 `词<TAB>码<TAB>分数`（无第三列 = 默认 -5）——码 = 该词完整
--      输入码；只作用于**多字**候选。
--   ② 字-音节键 `字<TAB>码<TAB>分数`——码 = 单字覆盖的那段码；只作用于
--      **单字**候选（见下方 ce_share_table：T1 = log P(读音|字)，λ=1）。
-- **两种键都只承载负分**（2026-11-26 用户定案：不支持正分；正分行读取端
-- 跳过）。字-音节行取 min(0, log share)——码不带声调时同一 (字,码) 会汇总
-- 两个音节（如 pdsp `的 da` = de 99% + dí 1%），总和 >1 不该变成加分。
-- fade：用户该 (词,码) 累计 >= CE_BIAS_FADE_UNI 次 -> 让位（实际行为优先）。
-- 旧 2026-11-13 pairfix 推导（wiki 拆半/用户域回放）保留在文件头历史注释：
-- 与@vkh 等污染对按字频抬分；负分只破 CE 险胜的近平局。
local CE_BIAS_PENALTY_DEFAULT = 5.0
local CE_BIAS_FADE_UNI = 3

-- ── LLM 记录子目录（2026-11-21 用户定案）────────────────────────────
-- 用户文件夹下建 llm_rerank 子目录收纳全部 LLM 数据/日志文件
-- （corpus/debug/账本/CE 偏置表）；固定候选 pin_candidates.tsv 属拼读双拼
-- 本机功能，仍留用户文件夹根。resolve 规则：
--   子目录已有 → 用之；根目录旧文件在 → 建目录后 os.rename 一次性迁移
--   （目录建不出/改名失败 → 暂读暂写根目录，下次再迁，绝不丢数据）；
--   全新写场景 → 建目录后用子目录；读场景两处皆无 → nil（机制休眠）。
-- 目录由 rime_llm.dll ensure_dir 建立（rime-lua 无 mkdir）。
local function llm_user_dir()
    local ok, ud = pcall(function() return rime_api.get_user_data_dir() end)
    if ok and type(ud) == "string" and ud ~= "" then return ud end
    return os.getenv("TEMP") or "C:\\Windows\\Temp"
end

local function llm_dir_ensure(dir)
    local ok, cpp = pcall(require, "rime_llm")
    if not ok or not cpp or not cpp.ensure_dir then return false end
    local ok2, made = pcall(cpp.ensure_dir, dir)
    return ok2 and made == true
end

-- ── 按方案分文件夹（2026-11-22 用户定案：四件全分）──────────────────
-- 目录 = <用户文件夹>\llm_rerank\<方案 ID>\，四个文件全部按方案隔离：
--   rime_llm_corpus.tsv / rime_llm_debug.txt / user_ledger.tsv / ce_bias.tsv
-- 迁移规则（"有状态资产"与"日志"区别对待）：
--   · 账本/CE 偏置表 = 有状态资产 → 该方案**首次读写时从旧位置复制一份**
--     （旧位置 = llm_rerank\<名> 或 用户文件夹根\<名>），旧文件保留不删；
--     每个方案各得一份快照，此后独立演进（键 = 词+码，与方案绑定、天然
--     不相交，历史条目跨方案共存无害）。
--   · corpus/debug = 日志 → 不复制（否则每方案各背一份全量历史、违背
--     分目录初衷）；该方案下从空文件开始写，旧混合日志留作历史。
-- 方案 ID 不可得 → "unknown"（部署期等边缘场景，同样隔离不污染根）。
local function schema_safe(sid)
    if type(sid) ~= "string" or sid == "" then return "" end
    sid = sid:gsub("[^%w_%.%-]", "_")
    if #sid > 64 then sid = sid:sub(1, 64) end
    return sid
end

local function rerank_root()
    local ud = llm_user_dir()
    if not ud or ud == "" then return nil end
    return ud .. "\\llm_rerank"
end

-- 当前方案记录目录（每键由 filter/processor 写入 _G.llm_schema_id）
-- 方案不可得（部署期/冒烟桩）→ nil，调用方退回 llm_rerank 根（旧行为）
local function rerank_dir()
    local root = rerank_root()
    if not root then return nil end
    local sid = schema_safe(_G.llm_schema_id)
    if sid == "" then return nil end
    return root .. "\\" .. sid
end

local function file_copy(src, dst)
    local fi = io.open(src, "rb")
    if not fi then return false end
    local fo = io.open(dst, "wb")
    if not fo then fi:close() return false end
    while true do
        local chunk = fi:read(65536)
        if not chunk then break end
        fo:write(chunk)
    end
    fi:close()
    fo:close()
    return true
end

local function dir_ensure2(dir)
    -- ensure_dir 只建单层：父目录 llm_rerank 先建，再建方案层
    local root = rerank_root()
    if root then llm_dir_ensure(root) end
    return llm_dir_ensure(dir)
end

local function llm_resolve(name, for_write, migrate)
    local root = rerank_root()
    if not root then
        -- 用户目录不可得：退回 %TEMP%（与旧行为一致，不进方案目录）
        local tmp = os.getenv("TEMP") or "C:\\Windows\\Temp"
        return tmp .. "\\" .. name
    end
    local sid = schema_safe(_G.llm_schema_id)
    -- 方案不可得 → 直接用 llm_rerank 根（部署期/冒烟桩；旧行为）
    local dir = sid ~= "" and (root .. "\\" .. sid) or root
    local new = dir .. "\\" .. name
    local f = io.open(new, "rb")
    if f then f:close() return new end
    -- 旧位置 1 = llm_rerank 根（方案层还不存在时）；旧位置 2 = 用户文件夹根
    local legacy = {}
    if dir ~= root then legacy[#legacy + 1] = root .. "\\" .. name end
    legacy[#legacy + 1] = (llm_user_dir() or "") .. "\\" .. name
    if migrate then
        for _, old in ipairs(legacy) do
            local g = io.open(old, "rb")
            if g then
                g:close()
                if dir_ensure2(dir) and file_copy(old, new) then
                    return new
                end
                return old   -- 复制失败：暂读旧位置，下次再试
            end
        end
    end
    if for_write and dir_ensure2(dir) then return new end
    return nil
end

-- 读 CE 偏置表 → { ["词\t码"] = 负分 }; 无文件返回 nil（机制休眠）
-- **只承载负分**（2026-11-26 用户定案：字词两种键都不支持正分；正分行
-- 读取端跳过）。文件名 ce_bias.tsv；旧名 llm_pairfix.tsv 只读兜底一次。
local function ce_bias_table()
    local path = llm_resolve("ce_bias.tsv", false, true)
    if not path then
        path = llm_resolve("llm_pairfix.tsv", false, false)   -- 旧名兜底
    end
    if not path then return nil end
    local f = io.open(path, "r")
    if not f then return nil end
    local tbl = {}
    for line in f:lines() do
        line = line:gsub("\r$", "")
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local w, c, sv = line:match("^(.-)\t(.-)\t(.+)$")
            local delta
            if sv then
                sv = sv:match("^([%+%-]?[%d%.]+)$")
                if not sv then
                    w, c = nil, nil   -- 第三列非法：跳过，不并进码键
                else
                    delta = tonumber(sv)
                    if delta > 0 then
                        delta = nil   -- 正分行不生效（2026-11-26 用户定案）
                    end
                end
            else
                w, c = line:match("^(.-)\t(.-)$")
                delta = -CE_BIAS_PENALTY_DEFAULT  -- 旧两列格式 = 默认 -5
            end
            if w and w ~= "" and c and c ~= "" and delta then
                tbl[w .. "\t" .. c] = delta
            end
        end
    end
    f:close()
    return tbl
end

-- 命中返回负分；fade 让位（用户该 (词,码) 累计 ≥3 次 → 0）
local function ce_bias_delta(tbl, text, input)
    if not tbl then return 0 end
    -- 词键只作用于**多字**候选（2026-11-26 定案：单字走字-音节键；
    -- 否则 1 音节窗里「全码 == 音节码」会让同一行被两条路各加一次）
    local tl = utf8 and utf8.len and utf8.len(text) or #text
    if tl == 1 then return 0 end
    local key = text .. "\t" .. (input or "")
    local d = tbl[key]
    if not d or d >= 0 then return 0 end
    local uni = _G.user_uni_count
                    and _G.user_uni_count(text, input) or 0
    if uni >= CE_BIAS_FADE_UNI then return 0 end
    return d
end

local cfg = {
    -- 编码匹配模式（2026-09-30 取代 min_code_len/max_code_len）：
    -- 全串匹配输入编码串，语法同 Rime 自身 speller/auto_select_pattern。
    --   仅 4 码 = '.{4}'｜4 码以上 = '.{4,}'｜3-4 码 = '.{3,4}'｜
    --   指定首码的 4 码 = '[abcde]{4}'｜任意长度 = '.+'
    -- 引擎：DLL 的 std::regex（ECMAScript）；不可用时回退 Lua 模式
    -- （Lua 模式里 %d/%a 等转义与正则 \d/\w 不同，详见 README）。
    code_pattern     = '.{4}',
    -- min_code_len / max_code_len 已废弃（用户配置面移除，2026-09-30）：
    -- 等价写法 = code_pattern '.{4}'
    max_tokens       = 20,  -- 截取的上文 token 数（2026-11-19 随生产模型切 Qwen3-0.6B base 定案，旧 10 为 0.5B 时代值）
    -- 2026-12-03：CE 口径改「层1 序前 N 个候选算完整 CE1-3 + 尾长项」；
    -- 2026-12-07 用户令字词回归 CE1-3（尾锚 3，与整句同式），再补上所有
    -- CE 免费候选（1 token 或所需前缀行已算）。旧键
    -- ce_budget / max_candidates 只兼容读取、不再映射语义。
    -- 2026-12-10 用户令：字词固定行/步并退出配置面（CE1-3 三步，CE1 免费），
    -- ce_cands 退出配置面；方案残留旧行读取端忽略。
    -- 2026-12-13 用户令（源码 12.13-4）：预算 20→32（与整句补算队列帽同量；
    -- 每步批 decode 成本与行数弱相关，预算外全走免费行）。
    ce_cands         = 32,
    cpu_cores        = nil,  -- nil = 不设置，走 C++ 默认（固定 4，bench_threads 实测后可配）
    debug_fusion     = false, -- true = 逐候选融合明细写 rime_llm_debug.txt (诊断用)
    xingma           = false, -- 形码方案（2026-12-08）：关词典繁→简归一化（码由
                              -- 字形派生；程序无法自动区分方言/形码，
                              -- GUI 模式选「形码整句」）
    sentence_mode    = false, -- 整句模式：等长词+子词统一进评分窗、显示统一
                              -- 概率序（2026-11-24 统一准入取代 2026-11-22
                              -- 满覆盖优先；2026-11-22 取代 two_code_sentence
                              -- 两码整句；旧键读取端兜底一次，保存/重建节剥除）
    prefix_confirm   = true,  -- 前缀自动确认（2026-11-30 恢复独立键）：缺省
                              -- 跟随 ngram_group（旧方案不写 = 行为不变）；
                              -- 显式 false = 只组句/句子 CE、不自动确认。
                              -- 生效值 = ngram_group ∧ prefix_confirm
    prefix_dyn       = false, -- 2026-12-01 候选侧动态前缀：确认目标由窗口候选
                              -- 与组句前缀质量共同决定（59 特征门），
                              -- 决策 = q≥τ 里取最长。默认关（A/B）。
    ngram_group      = false, -- N-gram 组句候选（2026-11-23 整句模式第②段）：
                              -- 用万象 LTS `.gram` + 万象词库做词级 beam，生成
                              -- top-20 整句候选（显示 1 条、概率供前缀确认；
                              -- 2026-11-24 phrase-only，组句不参与 CE）。
                              -- **只在 sentence_mode 且方案输出简体时
                              -- 生效**；资产缺失（用户目录 llm_ngram\）自动关闭
    -- freq_beta 不再从 schema 读取（2026-11-05 用户配置面移除，标定产物退出配置面）
    -- → 内置常数 FREQ_BETA；方案里残留旧行读取端忽略，保存/重建节时剥除
}

-- ============================================================
-- 记录文件（2026-11-17 用户定案：只保留两个文件）
--   常开语料 rime_llm_corpus.tsv（TSV，不轮转，独立可分析）
--   按需 debug rime_llm_debug.txt（| 分隔，10MB 单轮转）
-- 事件 ID 串联两文件；debug 只写语料没有的字段（CE/eff/耗时/错误），
-- 不重复词/码/上下文/候选序/配置。llm_processor.lua 复用这些 _G 函数。
-- ============================================================
_G.llm_ev_seq = _G.llm_ev_seq or 0
_G.llm_debug_enabled = _G.llm_debug_enabled or false

local function rec_esc(s)
    s = tostring(s or "")
    s = s:gsub("\\", "\\\\"):gsub("\t", "\\t")
         :gsub("\r", "\\r"):gsub("\n", "\\n")
    return s
end

local function rec_cand_esc(s)
    s = tostring(s or "")
    s = s:gsub("\\", "\\\\"):gsub(",", "\\,")
         :gsub("\t", "\\t"):gsub("\r", "\\r"):gsub("\n", "\\n")
    return s
end

local function rec_join(v, maxn)
    local out = {}
    for i = 1, math.min(#(v or {}), maxn) do
        out[i] = rec_cand_esc(v[i])
    end
    return table.concat(out, ",")
end

local function rec_ctx_tail(s, n)
    s = s or ""
    if #s <= n then return s end
    local cut = #s - n + 1
    while cut <= #s and (s:byte(cut) or 0) >= 0x80
            and (s:byte(cut) or 0) < 0xC0 do
        cut = cut + 1
    end
    return s:sub(cut)
end

local function rec_stamp()
    return os.date("%Y-%m-%d %H:%M:%S")
end

function _G.llm_new_event(kind, tick)
    _G.llm_ev_seq = (_G.llm_ev_seq or 0) + 1
    return os.date("%Y%m%dT%H%M%S") .. "-" .. tostring(tick or 0)
        .. "-" .. string.format("%04d", _G.llm_ev_seq)
end

local function rec_header_ok(path, magic, header)
    local f = io.open(path, "rb")
    if f then
        local first = f:read("*l")
        f:close()
        if not first then
            f = io.open(path, "ab")
            if not f then return false end
            f:write(header .. "\n"); f:close(); return true
        end
        return first:sub(1, #magic) == magic
    end
    f = io.open(path, "ab")
    if not f then return false end
    f:write(header .. "\n"); f:close(); return true
end

local function rec_append(path, line)
    local f = io.open(path, "ab")
    if not f then return end
    f:write(line, "\n")
    f:close()
end

function _G.llm_corpus_write(line)
    local path = llm_resolve("rime_llm_corpus.tsv", true)
    if not path then return end
    if _G.llm_corpus_header_path ~= path then
        _G.llm_corpus_header_path = path
        _G.llm_corpus_ok = rec_header_ok(path, "#RIME_CORPUS\tv2\t",
            "#RIME_CORPUS\tv2\t" .. rec_stamp() .. "\tplugin")
    end
    if not _G.llm_corpus_ok then return end
    rec_append(path, line)
end

-- 每键批量合并（2026-11-27）：debug_fusion=true 的逐行写（整句 ~41 行 D/键）
-- 实测 +288ms/键——每行 轮转检查+追加 = 2 次文件开合，被文件系统过滤放大，
-- 曾伪装成「space 落刷新窗被吞」（源码版 fix-history 2026-11-27 破案）。
-- 改为事件内缓冲、事件边界一次落盘：flush 点 = write_w / write_c / write_m
-- / debug_e / debug_refund / async_harvest 尾 + 过滤入口；上限兜底
-- （缓冲 ≥256KB 或首行 >50ms 旧 → 先落盘再续，事件异常不丢行不无限迟到）。
function _G.llm_debug_flush()
    local buf = _G.__llm_dbg_buf
    if not buf or buf == "" then return end
    local path = _G.__llm_dbg_path
    _G.__llm_dbg_buf = nil
    _G.__llm_dbg_path = nil
    if not path then return end
    local f = io.open(path, "rb")
    if f then
        local sz = f:seek("end")
        f:close()
        if sz and sz > 10 * 1024 * 1024 then
            os.remove(path .. ".old")
            os.rename(path, path .. ".old")
        end
    end
    if _G.llm_debug_header_path ~= path then
        _G.llm_debug_header_path = path
        _G.llm_debug_ok = rec_header_ok(path, "#RIME_DEBUG|v2|",
            "#RIME_DEBUG|v2|" .. rec_stamp() .. "|plugin")
    end
    if not _G.llm_debug_ok then return end
    local fo = io.open(path, "ab")
    if not fo then return end
    fo:write(buf)
    fo:close()
end

function _G.llm_debug_write(line, force)
    if not force and not _G.llm_debug_enabled then return end
    local path = llm_resolve("rime_llm_debug.txt", true)
    if not path then return end
    -- 缓冲存在但目标路径变了（切方案）：先把旧缓冲落到旧路径
    if _G.__llm_dbg_buf and _G.__llm_dbg_path ~= path then
        _G.llm_debug_flush()
    end
    -- 上限兜底：≥256KB 或首行 >50ms 旧 → 先落盘再续
    local buf = _G.__llm_dbg_buf
    if buf and (#buf >= 262144 or os.clock() - (_G.__llm_dbg_t0 or 0) > 0.05) then
        _G.llm_debug_flush()
    end
    if not _G.__llm_dbg_buf then
        _G.__llm_dbg_buf = line .. "\n"
        _G.__llm_dbg_path = path
        _G.__llm_dbg_t0 = os.clock()
        return
    end
    _G.__llm_dbg_buf = _G.__llm_dbg_buf .. line .. "\n"
end

local function rec_rank(v, word)
    for i, x in ipairs(v or {}) do
        if x == word then return i end
    end
    return -1
end

function _G.llm_write_w(id, src, code, ctx, engine, window, final, tick,
                        status, skip, prep, flags, comp)
    local line = table.concat({
        "W", id, rec_stamp(), rec_esc(src), rec_esc(code),
        rec_esc(rec_ctx_tail(ctx, 120)), rec_join(engine, 10),
        rec_join(window, 20), rec_join(final, 20), tostring(tick or 0),
        status or "ok", rec_esc(skip or ""), prep and "1" or "0",
        rec_esc(flags or ""),
        -- v9（2026-11-27）：联想类标 =「窗内位次;最终序位次」（1 基、≤20、
        -- 逗号分隔；空 = 无联想候选）。离线统计联想词位置/选重率用。
        "comp=" .. (comp or "")
    }, "\t")
    _G.llm_corpus_write(line)
    _G.llm_last_event_id = id
    _G.llm_last_window = { id = id, code = code, engine = engine or {},
                           window = window or {}, final = final or {},
                           tick = tick or 0 }
    _G.llm_debug_flush()   -- 事件尾批量落盘（2026-11-27 每键合并）
    return id
end

function _G.llm_write_c(word, code, tick, cjk, path)
    local ref, re, rw, rf = "", -1, -1, -1
    local wl = _G.llm_last_window
    if wl and code and code ~= "" and wl.code and wl.code ~= "" then
        -- ref 匹配（2026-11-26 词级归因）：窗码是提交码的**后缀**也算命中
        -- （整句归因的 C 行码 = 各段码拼接，尾段窗码是其尾部；单段 == 全等）
        local same = wl.code == code
            or (#code >= #wl.code and code:sub(-#wl.code) == wl.code)
        if same then
            ref = wl.id or ""
            re = rec_rank(wl.engine, word)
            rw = rec_rank(wl.window, word)
            rf = rec_rank(wl.final, word)
        end
    end
    _G.llm_last_window = nil
    local id = _G.llm_new_event("C", tick)
    -- v8（2026-11-26 整句词频归因）：C 行尾可选第 12 字段 path =
    -- 「词:码/词:码/…」（词级归因路径；无归因的行保持旧 11 字段形状）
    local fields = {
        "C", id, rec_stamp(), ref, rec_esc(word), rec_esc(code or ""),
        tostring(re), tostring(rw), tostring(rf), tostring(tick or 0),
        cjk and "cjk=1" or ""
    }
    if path and path ~= "" then fields[#fields + 1] = rec_esc(path) end
    local line = table.concat(fields, "\t")
    _G.llm_corpus_write(line)
    _G.llm_last_event_id = id
    _G.llm_debug_flush()   -- 提交事件边界落盘（2026-11-27 每键合并）
    return id
end

function _G.llm_write_m(kind)
    local id = _G.llm_new_event("M", 0)
    local line = table.concat({
        "M", id, rec_stamp(), _G.llm_last_event_id or "", kind or "unknown",
        "", ""
    }, "\t")
    _G.llm_corpus_write(line)
    _G.llm_debug_write(id .. "|R|gen=" .. tostring(_G.llm_reset_gen or 0),
                       false)
    _G.llm_debug_flush()   -- reset 事件边界落盘（2026-11-27 每键合并）
    return id
end

local function rec_base(path)
    path = path or ""
    return (path:match("([^\\/]+)$") or path)
end

function _G.llm_write_h(schema, model)
    local id = _G.llm_new_event("H", _G.user_freq_tick or 0)
    local line = table.concat({
        "H", id, rec_stamp(), "plugin", rec_esc(schema or "unknown"),
        rec_esc(rec_base(model)), rec_esc(cfg.code_pattern or ""),
        tostring(cfg.ce_cands or 20),
        tostring(cfg.max_tokens or 10),
        cfg.sentence_mode and "1" or "0", "14.00", "400"
    }, "\t")
    _G.llm_corpus_write(line)
end

local function rec_num(v)
    if type(v) ~= "number" or v ~= v or v <= -1e307 or v >= 1e307 then
        return "-inf"
    end
    return string.format("%.3f", v)
end

function _G.llm_debug_p(id, total, prep)
    _G.llm_debug_write(string.format("%s|P|total=%.1f|prep=%d", id,
                                     total or 0, prep and 1 or 0), false)
end

function _G.llm_debug_d(id, rank, ce, ce1, ce2, ce3, eff, fb, u1, full,
                        key, sdelta, cerank, finrank, q)
    _G.llm_debug_write(string.format(
        "%s|D|%d|ce=%s|ce1=%s|ce2=%s|ce3=%s|eff=%.3f|fb=%.3f|u1=%.3f"
        .. "|full=%d|key=%s|sdelta=%g|cerank=%d|finrank=%d|q=%.2f",
        id, rank, rec_num(ce), rec_num(ce1), rec_num(ce2), rec_num(ce3),
        eff or 0, fb or 0, u1 or 0, full and 1 or 0, rec_num(key),
        sdelta or 0, cerank or 0, finrank or 0, q or 0), false)
end

function _G.llm_debug_e(id, before, after, dirty)
    _G.llm_debug_write(string.format(
        "%s|E|eff_before=%.3f|eff_after=%.3f|dirty=%d", id, before or 0,
        after or 0, dirty or 0), false)
    _G.llm_debug_flush()   -- 提交退款边界落盘（2026-11-27 每键合并）
end

-- [回撤退款]（2026-11-20）: 退款成功标记行（debug 开启才写）；词/码在
-- cid 关联的 C 行里，此处只记 id + tick，避免 | 分隔协议转义问题。
function _G.llm_debug_refund(cid, tick)
    _G.llm_debug_write(string.format("%s|RF|refund=1|tick=%d", cid,
        tick or 0), false)
    _G.llm_debug_flush()   -- 回撤事件边界落盘（2026-11-27 每键合并）
end

local lat_max   = 0
local lat_count = 0

local function is_finite_number(v)
    return type(v) == "number" and v == v
        and v > -math.huge and v < math.huge
end

local function is_valid_llm_score(v)
    return is_finite_number(v) and v > -1e9
end

-- 评分快照可用性（2026-12-05 半残窗守卫，与源码版同构）：全哨兵 = 模型
-- 加载交接期评分失败 → 视同无快照（透传），不进缓存。
local function scores_usable(scores)
    if type(scores) ~= "table" then return false end
    for _, v in pairs(scores) do
        if is_valid_llm_score(v) then return true end
    end
    return false
end

-- 挂账回填（2026-11-22 异步基建）：整句模式异步评分结果收割时补写语料。
-- final 序 = 窗内候选按融合分重排（文本域现算：eff/uni/CE 偏置 为微秒级
-- 内存查询；账本 tick 与提交时刻的漂移 ≤1 词提交，v1 接受——回填只写
-- W ok（flags=async）+ debug P 行，D/L/C 明细行省略）。
local function write_pending_result(pend, snap)
    local win = pend.l1win or {}
    local scores = snap.scores or {}
    local cbtbl = ce_bias_table()
    local min_valid = nil
    for _, t in ipairs(win) do
        local s = scores[t]
        if is_valid_llm_score(s) and (not min_valid or s < min_valid) then
            min_valid = s
        end
    end
    local arr = {}
    for i, t in ipairs(win) do
        local s = scores[t]
        -- eff/uni 键 = span 切片查询码（2026-11-27 与同步路径同构；缺 =
        -- 旧挂账 → 回落整段码，词级聚合回退兜底）
        local qc = (pend.qcodes and pend.qcodes[t]) or pend.code
        local n = _G.user_freq_eff and _G.user_freq_eff(t, qc) or 0
        local u1 = _G.user_unigram_term
                and _G.user_unigram_term(t, qc) or 0
        local delta = ce_bias_delta(cbtbl, t, pend.code)
        local sd = (pend.share_map and pend.share_map[t]) or 0
        local v
        if is_valid_llm_score(s) then
            v = s + FREQ_BETA * math.log(1 + n) + u1 + delta + sd
        else
            -- 无 CE 分（哨兵/缺失）：层1 分 + 窗内最低 LLM 分（压制窗底，
            -- 与同步版同语义）
            v = (FREQ_BETA * math.log(1 + n) + u1)
                    + (min_valid and min_valid or 0) + delta
        end
        arr[i] = { t = t, v = v, i = i }
    end
    table.sort(arr, function(a, b)
        if a.v ~= b.v then return a.v > b.v end
        return a.i < b.i    -- 同分稳定保提交序（层1 序）
    end)
    local final = {}
    for i, e in ipairs(arr) do final[i] = e.t end
    if pend.wid then
        if not min_valid then
            -- 半残窗守卫（2026-12-05，与源码版同构）：全哨兵 = 模型加载
            -- 交接期评分失败——融合会退化层1序，W 记 ok 污染评测口径；
            -- 整窗 skip 透传。
            _G.llm_write_w(pend.wid, pend.ctx_src, pend.code, pend.context,
                           pend.engine_top, pend.l1win, {}, pend.tick,
                           "skip", "score_failed", false, "")
            return
        end
        _G.llm_write_w(pend.wid, pend.ctx_src, pend.code, pend.context,
                       pend.engine_top, pend.l1win, final, pend.tick,
                       "ok", "", snap.prep and true or false,
                       snap.anchor and "async,anchor" or "async")
        _G.llm_debug_p(pend.wid, snap.ev_ms or 0, snap.prep and true or false)
    end
end

-- ═══ 异步基建（2026-11-22，两版同构）═══
-- 评分结果缓存（指纹 → 评分快照）：指纹 = 上文\x1f候选\x1e拼接串（与 DLL
-- 任务槽同构，上文/候选变化自然失效，无需失效链）。命中场景 = 同指纹重复
-- query（翻页/候选窗重建/收割回填）——同步路径零 LLM。快照结构
-- {cands, scores, ce3, segs, prep, ctx_used, ev_ms} 与 DLL async_wait/poll
-- 返回一致；融合分（eff/CE 偏置 叠加）每次命中现算，不缓存融合结果。
-- pending：指纹 → 语料挂账——整句模式异步投递时登记，评分结果收割时补写
-- W ok/P 行；任务被覆盖/取消则条目随容量清理丢弃（快速连打的中间键不落
-- 语料 = "只有完成的评分才落 W"的异步语义）。
local res_cache, pending = {}, {}
local function cache_trim()
    local n = 0
    for _ in pairs(res_cache) do n = n + 1 end
    if n > 16 then res_cache = {} end
    n = 0
    for _ in pairs(pending) do n = n + 1 end
    if n > 32 then pending = {} end
end
-- 指纹（2026-11-22）：上文 \x1f 候选 \x1e 拼接；2026-11-23 追加子词清单
-- （整句模式才有，\x1d 分隔）——子词复用分与候选集属同一快照，指纹必须
-- 绑定，否则同 FM 不同 PM 的 query 会错命中缓存（与 DLL async_fingerprint
-- 同构；字词模式 pm 为空 → 指纹格式保持不变）。
local function make_fp(context, cands, pm, prefix)
    local fp = context
    -- 已确认前缀（2026-11-23）：拼在上文后、候选前（\x1c 分隔），与 DLL
    -- async_fingerprint 同构——确认前后上文相同但前缀不同，必须区分
    if prefix and prefix ~= "" then
        fp = fp .. "\x1c" .. prefix
    end
    fp = fp .. "\x1f" .. table.concat(cands, "\x1e")
    if pm and #pm > 0 then
        fp = fp .. "\x1d" .. table.concat(pm, "\x1e")
    end
    return fp
end

-- 收割点（2026-11-22）：回收最近完成的评分成果——回填缓存 + 补写挂账。
-- 两个调用点：① filter 入口（每次 query，翻页/候选窗重建命中缓存即
-- 0 LLM）；② llm_async_cancel（上屏时本词评分多半已完成——先收割落账
-- 再取消在跑的，场景内最后一词也有 ok 行）。
function _G.llm_async_harvest()
    if not (llm and llm.async_poll) then return end
    local okp, old = pcall(function() return llm.async_poll() end)
    if okp and type(old) == "table" and old.fp and old.scores then
        if scores_usable(old.scores) then res_cache[old.fp] = old end
        local pend = pending[old.fp]
        if pend then
            write_pending_result(pend, old)
            pending[old.fp] = nil
        end
        cache_trim()
    end
    _G.llm_debug_flush()   -- 挂账回填行落盘（2026-11-27 每键合并）
end

-- 提交/上下文变化后由 llm_processor 的 commit 通知调用：先收割（上屏时
-- 本词评分多半已完成，立即落账），再中断在跑的评分（DLL 代次递增 + 清
-- 任务槽），挂账条目随代次废弃（下次容量清理丢弃）。
function _G.llm_async_cancel()
    _G.llm_async_harvest()
    if llm and llm.async_cancel then
        pcall(llm.async_cancel)
        pending = {}
    end
end

-- ═══ 实时调试行广播（2026-11-10）═══
-- debug_fusion 开时把行协议（V/L/C/S/E/R，| 分隔）经 DLL 的命名管道
-- \\.\pipe\rime_llm_live 推给外部查看器（本仓库 debug\llm_debug_view.ps1）。
-- 协议两端（lua/C++/查看器）以 DLL 注释与查看器头部注释为准。
-- 旧 DLL 无 live_write 时静默跳过（向后兼容）；查看器未连接时 DLL 侧
-- 一次空遍历即返回。自由文本字段（input/ctx/word/reason）先过 live_esc。
-- **必须定义在 dict_lex_apply（下方）之前**：该函数在 debug_fusion 开时用
-- 到它们（2026-12-08 修：此前定义在 dict_lex_apply 之后 → 解析成 nil 全局，
-- 一开诊断日志 + 整句词典推导就抛 attempt to call a nil value）。
local function live_esc(s)
    return (tostring(s or "")):gsub("|", "｜"):gsub("\n", " ")
end

local function live(line)
    if not (cfg.debug_fusion and llm and llm.live_write) then return end
    local ok = pcall(llm.live_write, line)
    if not ok then llm.live_write = nil end  -- 接口异常则本会话不再尝试
end

-- ── 方案词典自动读音推导（2026-12-04，与源码版 apply_dict_lex 同构）──
-- 带调拼音 / 方言拼音 / 固定码形码方案：整句模式首键从方案 script_translator
-- 词典（<dict>.dict.yaml）自动推导 beam 读音表换上，方案使用者零配置；
-- 无调拼音词典（luna 类）判据不过 → 保持编译期表（零扰动）。推导与缓存
-- 读写都在 C++（llm.dict_lex），Lua 只做词典/缓存路径定位与一次性门。
-- 换表状态（已换到某方案词典）记在 C++ 侧：切回无调方案时自动还原编译期表。
local function dict_lex_file(dict_name)
    if type(dict_name) ~= "string" or dict_name == "" then return nil end
    local ud = llm_user_dir()
    if ud and ud ~= "" then
        local f = io.open(ud .. "\\" .. dict_name .. ".dict.yaml", "rb")
        if f then f:close() return ud .. "\\" .. dict_name .. ".dict.yaml" end
    end
    -- 部署词典常驻共享目录（user → shared 兜底）
    local ok, sd = pcall(function() return rime_api.get_shared_data_dir() end)
    if ok and type(sd) == "string" and sd ~= "" then
        local f = io.open(sd .. "\\" .. dict_name .. ".dict.yaml", "rb")
        if f then f:close() return sd .. "\\" .. dict_name .. ".dict.yaml" end
    end
    return nil
end

-- 方案无关资源查找（2026-12-08，与源码版 llm_asset_path 同序）：
--   <user>/<方案>/ → <user>/rime_llm/ → <shared>/rime_llm/
-- 用于 sentence_bias.tsv（读音先验）与 sentence_rewrites.tsv（非规范形改写）。
local function asset_file(name)
    local d = rerank_dir()
    if d then
        local f = io.open(d .. "\\" .. name, "rb")
        if f then f:close() return d .. "\\" .. name end
    end
    local ud = llm_user_dir()
    if ud and ud ~= "" then
        local f = io.open(ud .. "\\rime_llm\\" .. name, "rb")
        if f then f:close() return ud .. "\\rime_llm\\" .. name end
    end
    local ok, sd = pcall(function() return rime_api.get_shared_data_dir() end)
    if ok and type(sd) == "string" and sd ~= "" then
        local f = io.open(sd .. "\\rime_llm\\" .. name, "rb")
        if f then f:close() return sd .. "\\rime_llm\\" .. name end
    end
    return nil
end

-- 返回 true = 已处理过（成功或明确跳过）；false = 本键跳过（路径不可得）
local function dict_lex_apply(cfg)
    if not (llm and llm.dict_lex) then return true end
    -- 模型未就绪（加载中）：不落 memo，下一键重试——否则 SetRewrites /
    -- 换表落在 Beam 未 Init 的进程态上会永久丢（2026-12-08）。
    if llm.is_ready and not llm.is_ready() then return true end
    local sig = schema_safe(_G.llm_schema_id) .. "\x1f" ..
                tostring(cfg.dict_name or "") ..
                (cfg.xingma and "|x" or "|p")
    if _G.llm_dict_lex_done == sig then return true end
    _G.llm_dict_lex_done = sig  -- 占位（成败都不重试，防每键风暴）
    -- 非规范形改写表（2026-12-08）：全拼/带调/方言共用；形码不装（码由
    -- 字形派生，繁简字形码不同，无普通话异形词问题）。与词典推导解耦——
    -- luna 类（保持编译期表）也生效。
    if llm.set_rewrites then
        local rw_path = cfg.xingma and nil or asset_file("sentence_rewrites.tsv")
        local okr, statr = pcall(llm.set_rewrites, rw_path or "")
        if cfg.debug_fusion then
            local m = okr and tostring(statr) or ("set_rewrites error: " ..
                                                  tostring(statr))
            live("X|scope=set_rewrites|msg=" .. live_esc(m:sub(1, 160)))
        end
    end
    local dict_path = dict_lex_file(cfg.dict_name)
    if not dict_path then return true end
    local dir = rerank_dir()
    if dir then dir_ensure2(dir) end
    local cache_path = (dir or rerank_root() or llm_user_dir()) ..
                       "\\beam_lex.bin"
    -- 读音先验（2026-12-08）：sentence_bias.tsv（C 字/读音、W 词/码）。
    -- **形码不装**（2026-12-09 修，源码版同款）：先验键 = 字 + 拼音读音，
    -- 形码码是字母串，会与拼音字面撞键（巧码 `的`=di 命中 `C 的 di -12` →
    -- beam 把 的 全判给同码的 图/帆/峰）。形码无多音，先验本就无意义。
    local bias_path = cfg.xingma and "" or
                      (asset_file("sentence_bias.tsv") or "")
    local ok, stat = pcall(llm.dict_lex, dict_path, cache_path,
                           cfg.xingma and true or false, bias_path)
    local msg = ok and tostring(stat) or "dict_lex error: " .. tostring(stat)
    if cfg.debug_fusion then
        live("X|scope=dict_lex|msg=" .. live_esc(msg:sub(1, 200)))
        live("X|scope=bias_src|msg=" .. live_esc((bias_path ~= "" and
             bias_path or "none"):sub(-80)))
    end
    return true
end

-- 编码模式匹配（2026-09-30）：全串匹配，语义同 Rime speller/auto_select_pattern。
-- 优先 DLL 的 std::regex（ECMAScript，与源码版 boost::regex 同套语法）；
-- 老版本 DLL 无 match_code 时回退 Lua 模式（用 find 的全串匹配 + 首尾锚定）。
-- 空模式 = 总是匹配（与源码版一致）。
local function match_code_pattern(code)
    local pat = cfg.code_pattern
    if not pat or pat == "" then return true end
    if llm and llm.match_code then
        local ok, r = pcall(llm.match_code, pat, code)
        if ok then return r and true or false end
        -- pcall 失败（模式非法）→ 落到下面的 Lua 模式回退
    end
    local ok, s, e = pcall(string.find, code, pat)
    if not ok or not s then return false end
    return s == 1 and e == #code   -- 全串匹配（Lua find 允许中段命中）
end

local function get_scores(cands)    if not llm or not llm.get_scores then return nil end
    local ok, scores = pcall(function() return llm.get_scores() end)
    if not ok or type(scores) ~= "table" then return nil end
    for _, text in ipairs(cands) do
        if not is_finite_number(scores[text]) then return nil end
    end
    return scores
end

-- ═══ 实时调试行广播（2026-11-10）═══
-- debug_fusion 开时把行协议（V/L/C/S/E/R，| 分隔）经 DLL 的命名管道
-- \\.\pipe\rime_llm_live 推给外部查看器（本仓库 debug\llm_debug_view.ps1）。
-- 协议两端（lua/C++/查看器）以 DLL 注释与查看器头部注释为准。
-- 旧 DLL 无 live_write 时静默跳过（向后兼容）；查看器未连接时 DLL 侧
-- 一次空遍历即返回。自由文本字段（input/ctx/word/reason）先过 live_esc。
-- 注：本块必须定义在 dict_lex_apply（上方）之前——否则该函数里的
-- live/live_esc 解析成 nil 全局（2026-12-08 修：debug_fusion 开即崩）。
-- 定义已上移到 dict_lex_apply 之前，见上。

local function live_fmt3(v)
    if v == nil or v ~= v then return "" end
    return string.format("%.3f", v)
end

local function load_llm(env)
    local ok, cpp = pcall(require, "rime_llm")
    if ok and cpp then
        local sc = env.engine.schema.config
        local mp = sc:get_string("llm_rerank/model_path")
        -- 未配置时留给 C++ 默认（RIME 用户目录根，2026-08-31）
        if mp and mp ~= "" then cpp.model_path = mp end
        cpp.max_ctx    = cfg.max_tokens
        -- min_tokens 不设置：固定用 C++ 默认 1（用户配置面已移除，2026-09-30）
        if cfg.cpu_cores then cpp.n_threads = cfg.cpu_cores end
        -- 日志目录: RIME 用户目录 llm_rerank\<方案> 子目录（2026-11-22 按
        -- 方案分文件夹；dll 设置端建目录，未设置时 C++ 回退 %TEMP%）。
        -- 方案不可得时退回 llm_rerank 根（旧行为）
        local sdir = rerank_dir() or rerank_root()
        if sdir then
            dir_ensure2(sdir)
            cpp.log_dir = sdir
            _G.llm_log_dir = sdir
        end
        llm = cpp
        llm_loaded_for = true
    end
end

local function init_config(env)
    local sc = env.engine.schema.config
    -- 当前方案 ID（2026-11-22 分目录）：每键刷新，供 llm_resolve 选子目录。
    -- 不可得 → nil，schema_safe 兜底 "unknown"（不污染根目录）
    local sid0 = env.engine.schema and env.engine.schema.schema_id
    if sid0 and sid0 ~= "" then _G.llm_schema_id = sid0 end
    -- 编码匹配模式（2026-09-30 取代 min/max_code_len）：get_string 未配置返回
    -- nil，配置了空串则视为"总是匹配"（与源码版一致）
    local pat = sc:get_string("llm_rerank/code_pattern")
    if pat ~= nil then cfg.code_pattern = pat end
    -- expected_length_weight 不再读取（2026-11-07 由布尔开关取代;
    -- 方案里残留旧行忽略, 保存时由安装器剥除）
    -- freq_beta 不再读取（2026-11-05 配置面移除; 方案里残留旧行忽略,
    -- 保存时由安装器剥除）
    local v = sc:get_int("llm_rerank/max_tokens")
    if v then cfg.max_tokens = v end
    -- 2026-12-10 用户令：评分候选数固定 20 行/步并退出配置面（旧键
    -- ce_cands 只读忽略；ce_budget / max_candidates 同旧语义废弃）。
    v = sc:get_int("llm_rerank/ce_cands")
    if v ~= nil then
        -- 旧键不生效（字词恒 20 行/步）
    end
    -- 组句束宽（2026-12-07 sent_beam 配置项，用户定案）：整句模式 beam
    -- 宽度，缺键回落 env RIME_LLM_SENT_BEAM → 4（2026-12-13 用户令默认 4；
    -- config 优先，env 留作 A/B 旋钮）。直通后整句唯一 LLM 成本 = beam。
    -- 2026-12-14：读入钳 [4,8]→[4,32]（与源码 schema 读入层钳位修复同步；
    -- 束宽扫描实证源码 [4,8] 残留曾把 b12/b16 静默钳回 8；GUI 参数行仍钳
    -- [4,8]，写盘值不会超）
    v = sc:get_int("llm_rerank/sent_beam")
    if v and v >= 4 and v <= 32 then
        cfg.sent_beam = v
    else
        local eb = tonumber(os.getenv("RIME_LLM_SENT_BEAM") or "")
        cfg.sent_beam = (eb and eb >= 1 and eb <= 32) and eb or 4
    end
    v = sc:get_int("llm_rerank/cpu_cores")
    if v then cfg.cpu_cores = v end
    -- min_tokens 不再从 schema 读取（2026-09-30 用户配置面移除；固定 C++ 默认 1）
    local dbg = sc:get_bool("llm_rerank/debug_fusion")
    if dbg ~= nil then cfg.debug_fusion = dbg end
    -- 整句模式开关（2026-11-22 取代 two_code_sentence）：新键优先；旧键只在
    -- 新键未配置时兜底一次（真机旧方案 two_code_sentence: true 直升整句模式，
    -- 保存后自然换新键——避免硬忽略造成已启用整句的机器静默退化）
    local xm = sc:get_bool("llm_rerank/xingma")
    if xm ~= nil then cfg.xingma = xm end
    local sm = sc:get_bool("llm_rerank/sentence_mode")
    if sm ~= nil then
        cfg.sentence_mode = sm
    else
        local tcs = sc:get_bool("llm_rerank/two_code_sentence")
        if tcs ~= nil then cfg.sentence_mode = tcs end
    end
    -- 整句模式锁定编码匹配（2026-11-22 用户定案）：sentence_mode on 时
    -- code_pattern 恒 '.{2,}'（2 码起参与重排），上方读取的方案节该行被
    -- 覆盖（手改 yaml 也不生效）；off 时方案节值生效
    if cfg.sentence_mode then cfg.code_pattern = '.{2,}' end
    -- 前缀自动确认（2026-11-30 恢复独立键）：缺省跟随 ngram_group（旧方案
    -- 不写该键 → 行为不变）；显式 false = 只组句/句子 CE，不自动确认。
    -- N-gram 组句候选（2026-11-23 整句模式第②段）：开关 + 只需在整句模式。
    -- 组句词表 = 万象（简体）词库——只在方案输出简体时注入。
    -- 输出字形门（2026-11-23 晚修，与源码版同构）：旧判据只认
    -- simplifier/option_name 非空，把朙月 luna_pinyin 这类**无 option_name
    -- 的恒转换** simplifier（缺节 → opencc 默认 t2s，候选恒简体）误判成
    -- 繁体方案 → 组句静默关闭、单字前缀确认永不触发（真机报障根因）。
    -- 新判据 = filters 里确有 simplifier（排除 s2t 反向）；option_name
    -- 存在时在注入点按开关当前状态再 gate。
    local ngg = sc:get_bool("llm_rerank/ngram_group")
    if ngg ~= nil then cfg.ngram_group = ngg end
    local pfc = sc:get_bool("llm_rerank/prefix_confirm")
    if pfc ~= nil then cfg.prefix_confirm = pfc end
    -- 2026-12-01：候选侧动态前缀（默认关；开 = 取代旧 lead 门）
    local pdy = sc:get_bool("llm_rerank/prefix_dyn")
    if pdy ~= nil then cfg.prefix_dyn = pdy end
    -- 方案词典名（2026-12-04 词典读音推导）：script_translator 的词典源，
    -- 缺（table_translator 形码方案无该键）→ dict-lex 自动跳过
    cfg.dict_name = sc:get_string("translator/dictionary") or ""
    _G.llm_simplifier_option = sc:get_string("simplifier/option_name") or ""
    _G.llm_simplified_scheme = false
    local flist = sc:get_list("engine/filters")
    if flist then
        for i = 0, flist.size - 1 do
            local fv = flist:get_value_at(i)
            local fname = fv and fv:get_string()
            if fname and (fname == "simplifier"
                          or fname:sub(1, 11) == "simplifier@") then
                _G.llm_simplified_scheme = true
                break
            end
        end
    end
    if _G.llm_simplified_scheme then
        local occ = sc:get_string("simplifier/opencc_config")
        if occ and occ:find("s2t", 1, true) then  -- 简→繁不算"输出简体"
            _G.llm_simplified_scheme = false
        end
    end
    -- 2026-12-03 用户定案：整句模式只保留 LLM beam 一种（ngram 两档退役）。
    -- 旧方案残留的 ngram_group / prefix_confirm 键**读取端忽略**——否则
    -- 12-01 时代写过 ngram_group: true 的机器会绕过 beam，而万象资产缺失
    -- 时组句返回空 → 整键跳过 LLM、候选退回引擎原序（真机
    -- `weishenru` 报障：为甚/韦神/委身…，LLM 句与 CE 都没跑）。
    _G.llm_ngram_group = false
    -- 前缀自动确认随 ngram 退役（恒 false）；保留变量供旧引用读取。
    _G.llm_prefix_confirm = false
    -- 2026-12-01：动态前缀开关（方案键或环境变量强制）
    _G.llm_prefix_dyn = cfg.prefix_dyn == true
            or os.getenv("RIME_LLM_PREFIX_DYN") == "1"
    _G.llm_debug_enabled = cfg.debug_fusion
    -- H 行（进程/方案配置起点）：按方案各写一次——分目录后每个方案的语料
    -- 文件需要自己的 H 行，切方案时不得跳过（旧 one-shot 只写首方案）
    local sid = (env.engine.schema and env.engine.schema.schema_id)
                or "unknown"
    if _G.llm_h_written ~= sid then
        _G.llm_h_written = sid
        local mp = sc:get_string("llm_rerank/model_path") or ""
        _G.llm_write_h(sid, mp)
    end
end

local function texts_of(list, maxn)
    local out = {}
    for i = 1, math.min(#list, maxn) do out[i] = list[i].text end
    return out
end

-- ═══ 整句模式（2026-11-22 定案）：活动段切片取码 + 满覆盖（FM）判定 ═══
-- 候选 start/_end 恰为活动段 [start,_end) = 覆盖全部音节（"音节数一致"）。
-- 引擎 lattice 已把全部合法解析（歧义、简拼、单韵母短码）编码进候选集，
-- filter 不复刻音节化。三级兜底（官方 weasel 内置 librime-lua 版本不可控）：
--   ① composition 可用 → 活动段 = composition:back()（多段续打正确；
--     librime 翻译只发生在未确认的最后一段）；
--   ② composition 不可用 → 单段启发 [0, #input)（连续输入的常见形态，
--     多段时该段满覆盖候选 start>0 不满足 → 视为 PM → 安全退化不重排）；
--   ③ 候选无 start/_end（librime-lua 过旧）→ 回退旧长度规则
--      词长==⌊码长/2⌋（两码方案保真；全拼下满覆盖组为空 → skip 透传）。
local function resolve_segment(env, input)
    local ok, seg = pcall(function()
        local comp = env.engine.context.composition
        if not comp or type(comp.back) ~= "function" then return nil end
        return comp:back()
    end)
    if ok and seg and type(seg.start) == "number"
            and type(seg._end) == "number"
            and seg.start >= 0 and seg._end <= #input
            and seg._end > seg.start then
        return seg.start, seg._end
    end
    return 0, #input
end

-- 候选覆盖区间（不可用返回 nil）——librime-lua 候选属性 start / _end
local function cand_span(c)
    local ok, s = pcall(function() return c.start end)
    if not ok or type(s) ~= "number" then return nil end
    local ok2, e = pcall(function() return c._end end)
    if not ok2 or type(e) ~= "number" then return nil end
    return s, e
end
-- OOV 注入（2026-12-04，仅整句模式）：beam 词边界候选（Chime 词级 piece，
-- 单 piece = 1 token）中挑引擎没有的 (text,span) 注入候选列表——词典缺词
-- 的低频词也能上候选。守卫 = beam 侧 share（路径质量占比）+ 文本健康 +
-- (text,span)/文本去重；宁缺毋滥，注入 ≤ RIME_LLM_OOV_MAX。
-- **默认关（2026-12-05 用户定案）**：OOV 更适合自带分词的字词模式——待办 =
-- 造词规则仿 rime encoder + 字词模式短 beam（重做后另开）；A/B 实验
-- RIME_LLM_OOV=1 强制开；RIME_LLM_OOV_MAX / _MIN_SHARE / _MAX_COV 同源码版。
local OOV = {
    -- 2026-12-10 用户令：默认开（与源码版 g_oov_on 同语义，RIME_LLM_OOV=0 关）
    on        = (os.getenv("RIME_LLM_OOV") ~= "0"),
    max       = tonumber(os.getenv("RIME_LLM_OOV_MAX") or "") or 3,
    min_share = tonumber(os.getenv("RIME_LLM_OOV_MIN_SHARE") or "") or 0.02,
    max_cov   = tonumber(os.getenv("RIME_LLM_OOV_MAX_COV") or "") or 12,
}
if OOV.max < 0 then OOV.max = 3 elseif OOV.max > 8 then OOV.max = 8 end
if OOV.min_share <= 0.0 or OOV.min_share >= 1.0 then OOV.min_share = 0.02 end
if OOV.max_cov < 0 then OOV.max_cov = 12 end

-- 统一上文规则门（2026-12-04，与 C++ g_ctx_unified 同一 env）：≤1 字垫
-- 「。」、≥1 token 裸用——空上文不再 ctx_empty/freq_only（见 filter 主体）
local CTX_UNIFIED = os.getenv("RIME_LLM_CTX_UNIFIED") ~= "0"

-- 纯 3 字节 UTF-8（BMP CJK/全角）：拒 ASCII 混入与奇异 piece
local function oov_text_ok(t)
    if type(t) ~= "string" or t == "" or #t % 3 ~= 0 then return false end
    for i = 1, #t do
        if t:byte(i) < 0x80 then return false end
    end
    return true
end

-- 仲裁 + 注入（在 beam 块之后调用；all = 引擎候选数组，追加注入词）。
-- 与源码版 llm_filter.cc 注入块同构：覆盖长度降序 → share 降序 → alpha 降序；
-- 只注 start==0 ∧ cov∈[4,max_cov] ∧ share≥门 ∧ 文本健康；多 piece 词是
-- top1 句文本前缀 → 拒注（主导句片段截断器）；同文本只注最强档、
-- 同 span ≤2、全局 ≤max。
local function oov_inject(br, all, seg_start, seg_end, ctor)
    if not (OOV.on and OOV.max > 0 and br and type(br.words) == "table"
            and #br.words > 0 and ctor) then return 0 end
    local pool = {}
    for _, w in ipairs(br.words) do pool[#pool + 1] = w end
    table.sort(pool, function(a, b)
        local ca = (a["end"] or 0) - (a.start or 0)
        local cb = (b["end"] or 0) - (b.start or 0)
        if ca ~= cb then return ca > cb end
        if (a.share or 0) ~= (b.share or 0) then
            return (a.share or 0) > (b.share or 0)
        end
        return (a.alpha or 0) > (b.alpha or 0)
    end)
    local have = {}
    for _, c in ipairs(all) do
        local s, e2 = cand_span(c)
        if s and e2 then
            have[c.text .. "\x1f" .. s .. "\x1f" .. e2] = true
        end
    end
    local top1 = (br.sentences and br.sentences[1] and
                  br.sentences[1].text) or ""
    local injected = 0
    local seen_text, span_inj = {}, {}
    for _, w in ipairs(pool) do
        if injected >= OOV.max then break end
        local st, en = w.start or -1, w["end"] or -1
        local cov = en - st
        if st ~= 0 or cov < 4 then
            -- 只注从段首出发的词：引擎候选恒为 [0,k) 前缀 span，中段 span
            -- 引擎没有候选、真实 UX 也不可选——放过只会注入单字噪声
        elseif OOV.max_cov > 0 and cov > OOV.max_cov then
            -- 真词极少超 4 音节；更长多 piece concat = 主导句短语片段
        elseif (w.share or 0) < OOV.min_share then
            -- share 门（beam 路径质量占比）
        elseif not oov_text_ok(w.text) then
            -- 文本健康门
        elseif (w.pieces or 1) >= 2 and #top1 >= #w.text
                and top1:sub(1, #w.text) == w.text then
            -- 多 piece 拒注门：主导句路径的短语前缀 concat（进行各种 ⊂
            -- 进行各种操作）非词；真 OOV 词与 top 句不同构，不受影响
        elseif seen_text[w.text] then
            -- 同文本只注最强档
        else
            local abs_s = seg_start + st
            local abs_e = seg_start + en
            local key = w.text .. "\x1f" .. abs_s .. "\x1f" .. abs_e
            local skey = st .. "\x1f" .. en
            if abs_e > seg_end or abs_e <= abs_s or have[key]
                    or (span_inj[skey] or 0) >= 2 then
                -- 越界 / 引擎已有同 (text,span) / 同 span 注入 ≤2
                --（LM 对同音词排不出真词，靠数量进菜单由用户选）
            else
                have[key] = true
                span_inj[skey] = (span_inj[skey] or 0) + 1
                seen_text[w.text] = true
                local c = ctor("llm_oov", abs_s, abs_e, w.text, "")
                if c then
                    all[#all + 1] = c
                    injected = injected + 1
                end
            end
        end
    end
    return injected
end


-- [span 切片查询码]（2026-11-27）: 词频键从整段码改为**候选自身覆盖段**
-- ——与账本存储键 (词, 词段码) 同构（commit 归因按词切片入账 :473-481）。
-- 整句模式整段码查询命中 0.2–1.4%（词级 7–12%）——单词候选切片 == 存储
-- 键，命中恢复；组句候选 span = 整段（:1143）→ 切片 no-op；span 缺失
-- （旧 librime-lua）回落整段；字词模式段 = 单词 → no-op。
local function cand_query_code(c, code, seg_start)
    local s, e = cand_span(c)
    if s and e and e > s and s >= seg_start and e <= seg_start + #code then
        return code:sub(s - seg_start + 1, e - seg_start)
    end
    return code
end

-- ── 音节 → 整读字串（syll_chars.tsv，2026-11-26 用户定案①）──
-- 表 = `音节<TAB>字字字…`（`eval/tools/gen_syll_chars.py` 按**引擎词库**生成，
-- 与引擎码空间严格一致）。两件事：
--   ① **整读判定**（显示序分层）：单字候选 span 那段码命中该音节且含该字 =
--      **整读**；否则 = 前缀简拼（全拼完成匹配 / 双拼简码 / 纠错）→ 显示序
--      沉到整读之后。全拼打 `s`/`sh` 这类非音节前缀时表里没有键 → 全部前缀
--      层 → **不重排**（缩简习惯不受影响）。
--   ② **双拼「2 码音 + 1~2 码形」偏置键解析**：沿 span 从长到短找「表里确实
--      含这个字」的前缀，命中即取该前缀（带成员校验；旧实现硬编码 `span
--      长度 == 3 取前 2`，4 码静默失效，且全拼/双拼不分）。
-- 表缺失 / `_G.llm_exact_tier == false` / `RIME_LLM_EXACT_TIER=0` → 退回旧
-- 行为（不分层；偏置按 `span` / 3 码取前 2）。按方案缓存（切方案自动重读）。
local syll_cache = nil       -- { sid = ..., tbl = { [码] = "字字字" } }
local function syll_chars_table()
    if _G.llm_syll_reload then    -- 冒烟/热更新钩子（读一次后自动清）
        syll_cache = nil
        _G.llm_syll_reload = nil
    end
    if _G.llm_exact_tier == false
            or os.getenv("RIME_LLM_EXACT_TIER") == "0" then
        return nil
    end
    local sid = _G.llm_schema_id or ""
    if syll_cache and syll_cache.sid == sid then
        return syll_cache.tbl
    end
    local tbl = nil
    local dir, root = rerank_dir(), rerank_root()
    local paths = {}
    if dir then paths[#paths + 1] = dir .. "\\syll_chars.tsv" end
    if root then paths[#paths + 1] = root .. "\\syll_chars.tsv" end
    for _, p in ipairs(paths) do
        local f = io.open(p, "r")
        if f then
            tbl = {}
            for line in f:lines() do
                line = line:gsub("\r$", "")
                if line ~= "" and line:sub(1, 1) ~= "#" then
                    local k, v = line:match("^(%a+)\t(.+)$")
                    if k and v then tbl[k] = v end
                end
            end
            f:close()
            break
        end
    end
    syll_cache = { sid = sid, tbl = tbl }
    return tbl
end

-- 单字整读判定 + 偏置键解析。syl = 音节表（nil = 无表，走旧规则）
-- 返回：exact（span 本身即整读）、key（偏置键；nil = 前缀简拼，不叠偏置）
local function syll_judge(syl, t, span)
    local seg = syl[span]
    if seg and seg:find(t, 1, true) then return true, span end
    local n = #span
    for k = n - 1, 2, -1 do          -- 双拼「音 + 形」：取命中的最长前缀
        local pre = span:sub(1, k)
        local s2 = syl[pre]
        if s2 and s2:find(t, 1, true) then return false, pre end
    end
    return false, nil                -- 完成匹配 / 纠错：不叠偏置
end

-- ── 组句候选 preedit（音节分隔，2026-11-28）──
-- 症状：开 Ngram 时显示首选的组合区没有音节分隔（jintiandetianqi 原样），
-- 关 Ngram 正常。根因：组句注入用裸 SimpleCandidate → preedit 恒空 →
-- Composition::GetPreedit 回落成无分隔原码切片。
-- 修法（插件版 = 只修显示）：优先复用**同 span 引擎候选**的 preedit——它由
-- ScriptSyllabifier::GetPreeditString 生成（分隔符 + translator/preedit_format
-- 全已应用），与引擎显示完全一致；没有同 span 候选时自建（仅分隔，不跑
-- preedit_format，lua 侧无 algebra 引擎）。
-- **Tab（音节跳）插件版仍不可用**：navigator 只认选中候选 As<Phrase> 的
-- spans()，lua 侧造不出 Phrase（官方 rime.dll）；源码版已用 Phrase 派生类
-- 修好（NgramGroupPhrase）。
-- 词内音节切分：sub = 该词输入片段，syl = 音节表，n = 期望音节数（= 词字数，
-- 消解 xian / xi+an 这类歧义）。返回各音节字节长度数组；nil = 切不开。
-- 音节切片类型：0 = 全拼（表内命中）、1 = 简拼边（首字母 / zh·ch·sh）、
-- nil = 非法。与源码版 llm_filter.cc 的 syll_slice_kind 同口径：简拼词
-- （我们=wm、具体=jt）必须能按音节切开，否则组合区声母黏在一起
--（2026-12-01 用户报障：其它设备上 `wm` 没按 `w m` 分隔）。
local function syll_kind(sub, syl)
    if syl[sub] then return 0 end
    local n = #sub
    if n == 1 then
        local c = sub:byte(1)
        if c >= 97 and c <= 122 then return 1 end
        return nil
    end
    if n == 2 then
        local a, b = sub:byte(1), sub:byte(2)
        if b == 104 and (a == 122 or a == 99 or a == 115) then return 1 end
    end
    return nil
end

local function syll_split(sub, syl, n)
    local m = #sub
    if m == 0 then return nil end
    local kmax = (n and n > 0) and n or m
    local INF = 1 << 20
    -- cost[i][k]：sub 从第 i 字节（1 基）起到末尾切成 k 个音节的简拼边数
    local cost = {}
    for i = 1, m + 1 do
        cost[i] = {}
        for k = 0, kmax do cost[i][k] = INF end
    end
    cost[m + 1][0] = 0
    for i = m, 1, -1 do
        local hi = math.min(m + 1, i + 5)
        for j = i + 1, hi do
            local kind = syll_kind(sub:sub(i, j - 1), syl)
            if kind then
                for k = 1, kmax do
                    local c = cost[j][k - 1]
                    if c < INF and cost[i][k] > c + kind then
                        cost[i][k] = c + kind
                    end
                end
            end
        end
    end
    local want, best = nil, INF
    if n and n > 0 then
        if cost[1][n] < INF then want, best = n, cost[1][n] end
    else
        for k = 1, kmax do
            if cost[1][k] < best then best, want = cost[1][k], k end
        end
    end
    if not want or best >= INF then return nil end
    -- 回溯：同代价下取最长可行音节（全拼优先，xian → xi+an）
    local lens, i, acc = {}, 1, best
    for k = want, 1, -1 do
        local pick = nil
        for j = m + 1, i + 1, -1 do
            local kind = (j - i <= 6) and syll_kind(sub:sub(i, j - 1), syl)
            if kind and cost[j][k - 1] < INF and cost[j][k - 1] + kind == acc then
                pick = j
                break
            end
        end
        if not pick then return nil end
        acc = acc - (syll_kind(sub:sub(i, pick - 1), syl) or 0)
        lens[#lens + 1] = pick - i
        i = pick
    end
    if i ~= m + 1 then return nil end
    return lens
end

-- 自建组句 preedit（兜底）：词边界（words[].e，字节偏移）+ 词内音节 DP。
local function gen_preedit(env, code, words)
    local syl = syll_chars_table()
    local verts = { 0 }
    local prev = 0
    for _, w in ipairs(words or {}) do
        local e = tonumber(w.e) or 0
        if e > prev and e <= #code then
            if syl then
                local t = w.w or ""
                local nch = utf8 and utf8.len(t) or #t
                local lens = syll_split(code:sub(prev + 1, e), syl, nch)
                if lens then
                    local p = prev
                    for _, l in ipairs(lens) do
                        p = p + l
                        if p > prev and p < e then verts[#verts + 1] = p end
                    end
                end
            end
            verts[#verts + 1] = e
            prev = e
        end
    end
    if #verts < 2 then return nil end
    local delim = ""
    if env and env.engine and env.engine.schema and env.engine.schema.config then
        local sc = env.engine.schema.config
        delim = sc:get_string("translator/delimiter")
                or sc:get_string("speller/delimiter") or ""
    end
    local dc = (delim ~= "") and delim:sub(1, 1) or ""
    local out = {}
    for i = 1, #verts - 1 do
        local piece = code:sub(verts[i] + 1, verts[i + 1])
        if i > 1 and dc ~= "" and out[#out] ~= dc then out[#out + 1] = dc end
        out[#out + 1] = piece
    end
    return table.concat(out)
end

-- 逐词复用引擎候选的 preedit（2026-11-30）：每个组句词找「同文本 + 同 span」
-- 的引擎候选，它的 preedit 由 ScriptSyllabifier::GetPreeditString 生成（音节
-- 分隔 + translator/preedit_format 全已应用），按分隔符拼接即整句 preedit。
-- 不再要求「整段同 span」——组句置顶句几乎不可能同时是引擎候选，旧实现长句
-- 恒 miss 只剩词间空格；也只有复用这条路不依赖 syll_chars.tsv（安装包不带）。
-- 任一词缺失 → nil，调用方回 gen_preedit。completion 候选的 preedit 只覆盖
-- matching_code（已输入部分）= 正好本词 span，可复用。
local function reuse_word_preedits(env, code, words, seg_start, all)
    if not (words and #words > 0 and all and #all > 0) then return nil end
    local idx = {}
    for _, c in ipairs(all) do
        local p, s, e = c.preedit, c.start, c._end
        if type(p) == "string" and p ~= ""
                and type(s) == "number" and type(e) == "number" then
            idx[s .. ":" .. e .. ":" .. tostring(c.text)] = p
        end
    end
    local delim = ""
    if env and env.engine and env.engine.schema and env.engine.schema.config then
        local sc = env.engine.schema.config
        delim = sc:get_string("translator/delimiter")
                or sc:get_string("speller/delimiter") or ""
    end
    local dc = (delim ~= "") and delim:sub(1, 1) or ""
    local out = {}
    local prev = 0
    for _, w in ipairs(words) do
        local we = tonumber(w.e) or 0
        if we > prev and we <= #code then
            local key = (seg_start + prev) .. ":" .. (seg_start + we)
                        .. ":" .. tostring(w.w or "")
            local p = idx[key]
            if not p then return nil end
            if #out > 0 and dc ~= "" and out[#out] ~= dc then
                out[#out + 1] = dc
            end
            out[#out + 1] = p
            prev = we
        end
    end
    if #out == 0 or prev < #code then return nil end
    return table.concat(out)
end

-- ── 联想/补全判定（2026-11-27 用户定案）──
-- 原生 script_translator 对**词级补全**候选设 `type = "completion"`（词条码比
-- 已输入长，如 fudandaxue → 复旦大学站）；精确匹配是 "phrase"/"user_phrase"/
-- "ledger"，组句是 "ngram_group"。librime-lua 暴露 `cand.type`（processor 已
-- 在用）。`uniquifier` 合并同文本候选项后 type 变 "uniquified"（ShadowCandidate）
-- → 取 genuines 还原原始 type。
-- **拿不到 type 时一律视为精确**（宁可漏判不可错判）：同 span 不同切分本来
-- 就是同级（yue → 月=1 音节 vs 余额=yu+e 两音节，共占 3 字符），用「字数 >
-- span 音节数」的启发式会把余额误判成联想并压到所有单字之后。
-- 用途：显示序「同 span 精确在前、联想在后」+ 前缀确认不把联想词当同 span 首选。
local function cand_is_completion(c)
    local t = c.type
    if type(t) ~= "string" then return false end
    if t == "completion" then return true end
    if t ~= "uniquified" and t ~= "shadow" and t ~= "simplified" then
        return false
    end
    local ok, gs = pcall(function() return c:get_genuines() end)
    if ok and type(gs) == "table" then
        -- 合并候选里**只要有一条是精确匹配**，这段文本就有精确路径可走
        -- （同文本可能来自 userdb 精确 + 词库联想）→ 按精确对待。
        local any, all_comp = false, true
        for _, g in ipairs(gs) do
            if type(g.type) == "string" then
                any = true
                if g.type ~= "completion" then all_comp = false end
            end
        end
        if any then return all_comp end
    end
    return false
end

-- 原生组句候选（type="sentence"；grammar 组件启用后 script_translator 自带）。
-- 唯一化/简化包装同样剥真身判（与 cand_is_completion 同口径）。
local function cand_is_sentence(c)
    local t = c.type
    if type(t) ~= "string" then return false end
    if t == "sentence" then return true end
    if t ~= "uniquified" and t ~= "shadow" and t ~= "simplified" then
        return false
    end
    local ok, gs = pcall(function() return c:get_genuines() end)
    if ok and type(gs) == "table" then
        for _, g in ipairs(gs) do
            if g.type == "sentence" then return true end
        end
    end
    return false
end

-- 联想候选在列表中的 1 基位次（≤20、逗号分隔；W 行 v9 类标用）
local function comp_positions(list, cmap)
    if not cmap then return "" end
    local idx = {}
    for i, t in ipairs(list) do
        if i > 20 then break end
        if cmap[t] then idx[#idx + 1] = i end
    end
    return table.concat(idx, ",")
end

-- ══ A5 匹配可信度进融合分（2026-11-27，两版同构）═══
-- 纠错/补全/简拼的 credibility 惩罚（librime calculus.cc kAbbreviationPenalty
-- /kCorrectionPenalty、syllabifier.cc kCompletionPenalty）只进引擎权重，融合
-- 不读候选 quality → 多字纠错候选可被 CE/词频顶到首位。这里用
-- <方案>.reverse.bin（文本→完整码，部署产物在用户目录 build\ 子目录）+
-- 候选 span 切片码重放引擎的匹配分类，把同类惩罚按 δ 补进融合分。
--   completion 类型 → −3.00（音节补全）
--   全部音节 = 整读或首字母简拼 → −0.693 × 简拼音节数（DP 最小代价对齐）
--   其余（纠错/模糊音/不可达）→ −4.605 × 纠错音节数
-- **只对多字候选生效**（utf8 长度 ≥2）：单字纠错已由 T1 字-音节偏置打折，
-- 叠加会双重惩罚。反查表缺失/反查 miss → 0（不猜）。δ 默认 1 = 与引擎同
-- 强度；A/B：RIME_LLM_CRED_DELTA=0 / _G.llm_cred_delta=false。与「整读分层」
-- 不重复——分层只做单字块显示档位，不进分。
local PEN_ABBREV     = -0.6931471805599453   -- log(0.5)  简拼（首字母）
local PEN_COMPLETION = -2.995732273553991   -- log(0.05) 音节补全
local PEN_CORRECTION = -4.605170185988091   -- log(0.01) 纠错/模糊音
local PEN_TYPES = { phrase = true, table = true, user_phrase = true,
                    ledger = true }

local cred_rev_cache = { sid = nil, db = nil, miss = false }

local function cred_rev_db(sid)
    if cred_rev_cache.sid ~= sid then
        cred_rev_cache.sid = sid
        cred_rev_cache.db = nil
        cred_rev_cache.miss = false
        -- lua 绑定按 user_data_dir/file 解析（缺则 shared_data_dir 兜底）；
        -- 部署产物在 build\ 子目录，根目录一份作布局差异兜底
        local ok, db = pcall(ReverseDb, "build/" .. sid .. ".reverse.bin")
        if not ok or not db then
            ok, db = pcall(ReverseDb, sid .. ".reverse.bin")
        end
        if ok and db then
            cred_rev_cache.db = db
        else
            cred_rev_cache.miss = true
        end
    end
    return (not cred_rev_cache.miss) and cred_rev_cache.db or nil
end

-- span 码 vs 反查码逐音节 DP 对齐：每音节消费 ≥1 码，代价 = 整读 0 /
-- 首字母简拼 −0.693 / 其余 −4.605，取最小代价对齐；不可达 = 全纠错近似。
local function cred_align_penalty(span_code, reading)
    local syls = {}
    for syl in reading:gmatch("%S+") do syls[#syls + 1] = syl end
    local n, m = #syls, #span_code
    if n == 0 or m == 0 then return 0 end
    local INF = math.huge
    local dp = {}
    for k = 0, n do
        dp[k] = {}
        for p = 0, m do dp[k][p] = INF end
    end
    dp[0][0] = 0
    for k = 0, n - 1 do
        local syl = syls[k + 1]
        for p = 0, m do
            local cur = dp[k][p]
            if cur ~= INF then
                for l = 1, m - p do
                    local seg = span_code:sub(p + 1, p + l)
                    local cost
                    if seg == syl then
                        cost = 0
                    elseif l == 1 and syl:sub(1, 1) == seg then
                        cost = PEN_ABBREV
                    else
                        cost = PEN_CORRECTION
                    end
                    local nxt = cur + cost
                    if nxt < dp[k + 1][p + l] then dp[k + 1][p + l] = nxt end
                end
            end
        end
    end
    local fin = dp[n][m]
    if fin == INF then return PEN_CORRECTION * n end
    return fin
end

-- 候选匹配可信度惩罚（≤0，δ 由调用方乘）。span_code = 候选 span 切片码。
local function cred_penalty(c, span_code, sid)
    if not span_code or span_code == "" then return 0 end
    if cand_is_completion(c) then return PEN_COMPLETION end
    local t = c.type
    if type(t) ~= "string" or not PEN_TYPES[t] then return 0 end
    local tlen = utf8 and utf8.len and utf8.len(c.text) or #c.text
    if type(tlen) ~= "number" or tlen < 2 then return 0 end   -- 单字 = T1 管辖
    local db = cred_rev_db(sid)
    if not db then return 0 end
    local ok, reading = pcall(function() return db:lookup(c.text) end)
    if not ok or type(reading) ~= "string" or reading == "" then return 0 end
    return cred_align_penalty(span_code, reading)
end

-- ── 字-音节 CE 偏置行（T1 = log P(读音|字)，λ=1，2026-11-26 用户定案）──
-- **与 (词,码) 行写在同一张表**：`llm_rerank/<方案>/ce_bias.tsv`
-- （见上方 ce_bias_table；两种键按候选文本长度分流，互不干扰）。
-- 码 = 该字的**读音码**（不是输入片段）：有 syll_chars 表时按上节解析——span
-- 本身即整读 → 用 span；双拼「音 + 形」→ 取命中的最长前缀（2 码）；前缀简拼
-- / 纠错（span 只是读音的前缀）→ **不叠**（读音不确定，且整读分层已把它压到
-- 后面，2026-11-26 用户定案②）。无表 = 旧规则（span；3 码取前 2）。
-- 只对**单字候选 + 已算 CE** 生效。
-- **只打折不加分**：取 min(0, log share)——码不带声调时同一 (字,码) 会汇总
-- 两个音节（如 pdsp `的 da` = de 99% + dí 1% = 1.0），总和 >1 不该变成
-- 加分；生成器同样下钳，读端再钳一次（表里写了正数也不生效）。
-- 关：`_G.llm_ce_share = false`（A/B 用）。表按方案缓存（切方案自动重读）。
local ce_share_cache = nil       -- { sid = ..., tbl = { [字\t码] = delta } }
local function ce_share_table()
    if _G.llm_ce_share_reload then   -- 冒烟/热更新钩子（读一次后自动清）
        ce_share_cache = nil
        _G.llm_ce_share_reload = nil
    end
    local sid = _G.llm_schema_id or ""
    if ce_share_cache and ce_share_cache.sid == sid then
        return ce_share_cache.tbl
    end
    -- 统一表：与 (词,码) 行同文件（ce_bias.tsv；旧名 llm_pairfix.tsv 兜底）
    local root = rerank_root()
    local paths = {}
    local dir = rerank_dir()
    if dir then paths[#paths + 1] = dir .. "\\ce_bias.tsv" end
    if root then paths[#paths + 1] = root .. "\\ce_bias.tsv" end
    if dir then paths[#paths + 1] = dir .. "\\llm_pairfix.tsv" end
    if root then paths[#paths + 1] = root .. "\\llm_pairfix.tsv" end
    local tbl = nil
    for _, p in ipairs(paths) do
        local f = io.open(p, "r")
        if f then
            tbl = {}
            for line in f:lines() do
                line = line:gsub("\r$", "")
                if line ~= "" and line:sub(1, 1) ~= "#" then
                    local w, c, sv = line:match("^(.-)\t(.-)\t([%+%-]?[%d%.]+)$")
                    if w and c and sv then
                        tbl[w .. "\t" .. c] = tonumber(sv)
                    end
                end
            end
            f:close()
            break
        end
    end
    ce_share_cache = { sid = sid, tbl = tbl }
    return tbl
end

-- 单字候选的读音先验修正（无表/非单字/简码/未命中 → 0）
local function ce_share_delta(tbl, c, code, seg_start)
    if not tbl or _G.llm_ce_share == false then return 0 end
    local t = c and c.text
    if not t or (utf8 and utf8.len and utf8.len(t) or #t) ~= 1 then return 0 end
    local s, e = cand_span(c)
    if not s or not e or e - s < 1 then return 0 end   -- 空 span 跳过
    -- （全拼 1 字母音节 a/e/o 是完整读音，表里有键；双拼 1 码简码表里
    --   没有 1 字母键，查不到 → 天然不生效）
    -- 候选 span 是整个 input 的绝对偏移；code 是活动段切片 → 先减段起点
    local s0 = s - (seg_start or 0)
    local e0 = e - (seg_start or 0)
    if s0 < 0 or e0 > #code or e0 <= s0 then return 0 end
    local span = code:sub(s0 + 1, e0)
    if span == "" then return 0 end
    local key
    local syl = syll_chars_table()
    if syl then
        -- 读音码解析（2026-11-26 用户定案②）：整读 → span；双拼音+形 → 前缀；
        -- 前缀简拼/纠错 → nil（不叠偏置）
        local _, k = syll_judge(syl, t, span)
        key = k
    else
        key = span                                   -- 无表：旧规则
        if not tbl[t .. "\t" .. key] and #span == 3 then
            key = span:sub(1, 2)                     -- 双拼 3 码 = 2 码 + 形码
        end
    end
    if not key then return 0 end
    local d = tbl[t .. "\t" .. key]
    if not d or d > 0 then return 0 end              -- 只打折不加分（见表头注）
    return d
end


-- ═══ N-gram 组句候选（2026-11-23 整句模式第②段）═══
-- 组句器在 rime_llm.dll（万象 LTS `.gram` + 万象词库词级 beam，算法与
-- 研究库 eval/tools/sentence_gen_gram.py 同构；生产参数 beam=32 /
-- max_edges=8 实测 15ms 每句、hit@5 73%/61%，见研究库 §11.10）。
-- 本文件只负责：资产路径解析、进程内一次加载、候选构造、前置注入。
-- 资产在用户目录 llm_ngram\（安装器可选下载），缺失时整块功能自动关闭，
-- 每 60 秒最多重试一次（避免每键反复打开大文件）。
local NGRAM_FILES = { "zi", "jichu", "duoyin", "diming", "mingren", "yiren" }
-- topk 20（2026-11-24 定案）：前缀确认的组句侧自信度 = 按 lead 分组的
-- top-20 softmax 概率质量；beam 本来就探索 32，只是输出截断不同（实测
-- 4.0 → 4.1ms/窗，零额外成本）。显示端仍只置顶 1 条（ngram 序首选）。
local NGRAM_PARAMS = {
    topk = 20, beam = 32, min_weight = 10, max_edges = 8,
    max_edges_abbrev = 20, min_syllables = 5, ctx_tail = 10,
}
-- 输入闸阈值（2026-11-25 设 30；2026-11-27 放宽 128）：增量组句后逐键成本
-- 不再随码长超线性（31–88 字母实测 1.3–3ms/键），限量收集/CE 预算窗也与
-- 码长无关；128 = 真机被闸码长 max 54 的 2.4 倍、与组句检查点上限对齐。
-- 环境变量 RIME_LLM_GATE_LEN 进程内读一次（A/B：=30 回旧行为）；
-- _G.llm_gate_len 每键可覆盖（测试钩子）。
local GATE_LEN = 128
do
    local v = os.getenv("RIME_LLM_GATE_LEN")
    if v and v ~= "" then GATE_LEN = tonumber(v) or GATE_LEN end
end
local ngram_ready = false
local ngram_retry_at = 0

local function ngram_ensure(env)
    if ngram_ready then return true end
    if not (llm and llm.ngram_load) then return false end
    local now = os.time()
    if now < ngram_retry_at then return false end
    local user = llm_user_dir()
    if not user or user == "" then return false end
    local function envp(name, def)
        local v = os.getenv(name)
        if v and v ~= "" then return v end
        return def
    end
    local gram = envp("RIME_LLM_NGRAM_PATH",
                      user .. "\\llm_ngram\\wanxiang-lts-zh-hans.gram")
    local dict = envp("RIME_LLM_NGRAM_DICT", user .. "\\llm_ngram\\dicts")
    local sid = schema_safe((env.engine.schema and env.engine.schema.schema_id)
                            or "unknown")
    local cache_dir = user .. "\\llm_rerank\\ngram_lex"
    dir_ensure2(cache_dir)
    local cache = cache_dir .. "\\" .. sid .. ".bin"
    local okc, r1, r2 = pcall(llm.ngram_load, gram, dict, NGRAM_FILES, "", cache)
    if okc and r1 then
        ngram_ready = true
        return true
    end
    ngram_retry_at = now + 60
    if llm.live_write then
        pcall(llm.live_write, "G|ngram_load_failed|" ..
              live_esc(tostring(okc and r2 or r1)))
    end
    return false
end

-- 生成并把候选构造好（text/lead/lead_end 供前缀判定）；ctx = 上文 + 已确认前缀
-- 默认走增量入口 ngram_sentences_cached（跨键复用逐码位 beam，结果与全量
-- 逐位一致；有效性不满足自动回落全量）。A/B：`_G.llm_ngram_incr = false`
-- 或环境变量 RIME_LLM_NGRAM_INCR=0 回旧全量入口；旧 dll 无缓存入口时也回落。
local function ngram_make(env, code, context, prefix_text, seg_start, seg_end)
    if not ngram_ensure(env) then return nil end
    local ctor = _G.Candidate
    if not ctor then return nil end
    local ctx = context or ""
    if prefix_text and prefix_text ~= "" then ctx = ctx .. prefix_text end
    local entry = llm.ngram_sentences_cached
    if _G.llm_ngram_incr == false or not entry then entry = llm.ngram_sentences end
    local ok, items = pcall(entry, code, ctx, NGRAM_PARAMS)
    if not ok or type(items) ~= "table" then return nil end
    local out = {}
    for _, it in ipairs(items) do
        local text = it.text
        if type(text) == "string" and text ~= "" then
            out[#out + 1] = {
                text = text,
                lead = it.lead,
                lead_end = it.lead_end,
                score = it.score,
                -- 组句词路径 {w=词, e=段码内字节偏移 end}（2026-11-26 整句
                -- 词频归因用：commit 时按段码切片逐词入账）
                words = it.words,
                cand = ctor("ngram_group", seg_start, seg_end, text, ""),
            }
        end
    end
    return (#out > 0) and out or nil
end

-- 2026-12-01 Phase 2：原生 sentence 作组句/概率源（RIME_LLM_NATIVE_SENT=1
-- 或 llm_rerank/native_sent: true）。cand.weight/lead/lead_end 由 rime.dll
-- 的 lua Candidate 绑定提供（GetGenuineCandidate 剥 shadow/uniquified）。
local function native_gen(all, seg_start, seg_end)
    local out = {}
    for _, c in ipairs(all) do
        if cand_is_sentence(c) then
            local w = c.weight
            local lead = c.lead
            local le = c.lead_end
            if type(w) == "number" and type(lead) == "string" and lead ~= "" then
                out[#out + 1] = {
                    text = c.text, lead = lead, lead_end = le,
                    score = w, words = nil, cand = c,
                }
            end
        end
    end
    return (#out > 0) and out or nil
end

-- 合并前缀门（2026-11-24 定案；纯计算，供 filter 与冒烟/排障直测）：
--   gen = 组句结果（top-20，含 lead / lead_end / score / text）
--   b1  = 窗口融合序第 1 候选（含 start / _end / text）
--   ce3map = text → {ce1,ce2,ce3} 原始正 CE（快照 / llm.get_ce3）
--   ctx_chars = 有效上文（上文 + 已确认前缀）字数；nil = 旧 5 参数直测调用
-- 返回 lead, prob, endp；不满足 = nil。
-- 判据：top-20 按 lead 分组 softmax → argmax lead 的概率质量 ≥ p_thr；
-- b1 文本 == lead、span 对齐；**音节守卫**（2026-11-24 真机定案）：
--   组句句子的字符数 = 该句覆盖的音节数（中文一字一音节），lead 字数 =
--   已覆盖音节；**确认后剩余 ≥2 音节，单字 lead 无例外**（`xiazai` 在
--   `xia` 确认「下」会把 2 字词拆成单字+单字；旧「单字余 1 例外」退役）。
-- **绝对置信度门（2026-11-25 研究定案）**：有效上文 0 字（新文档句首）→
--   ngram 句分差 d（该 lead 最高分句 − 最佳不同 lead 句）≥ prefix_d 阈值；
--   有效上文 ≤1 字 → 不确认（1 字上下文精度仅 82%）；≥2 字 → 窗口第 1 的
--   首 token CE ≤ prefix_ce1 阈值；CE 未就绪（ce3map 缺）→ 不确认。
--   阈值 = 内置 11 / 10，环境变量 / `_G` 钩子可覆盖（0 = 关闭新门）。
-- 不用码数：全拼 1 音节 2–6 码、简拼 1 码、双拼固定 2 码/音节，混拼后
-- 码数与音节数无固定关系（旧「≥6 码 / 余 ≥4 码」是拍的，已退役）。
local function nchars(s)
    if utf8 and utf8.len then
        local n = utf8.len(s)
        if n then return n end
    end
    return #s
end
-- 前向声明：模型门的四个入口（定义在 prefix_gate 之后）
local pg_score, pg_tau, pg_tablock_on, pg_model, PG_TA
local function prefix_gate(gen, b1, seg_start, seg_end, p_thr, ce3map,
                           ctx_chars, win)
    if not gen or #gen == 0 or not b1 then return nil end
    local n = seg_end - seg_start
    if n < 1 then return nil end
    local mx = -math.huge
    for _, it in ipairs(gen) do
        if is_finite_number(it.score) and it.score > mx then mx = it.score end
    end
    if mx == -math.huge then return nil end
    local mass, le_of, txt_of, tot = {}, {}, {}, 0
    for _, it in ipairs(gen) do
        local s = it.score
        if is_finite_number(s) and it.lead and it.lead_end then
            local w = math.exp(s - mx)
            tot = tot + w
            mass[it.lead] = (mass[it.lead] or 0) + w
            -- gen 按分数降序（ngram 序）→ 首见即该 lead 的最高分句
            le_of[it.lead] = le_of[it.lead] or it.lead_end
            txt_of[it.lead] = txt_of[it.lead] or (it.text or "")
        end
    end
    local lead, best = nil, -1
    for t, m in pairs(mass) do
        -- 同质量时按文本序取定（避免 pairs 顺序导致非确定性）
        if m > best or (m == best and lead and t < lead) then
            lead, best = t, m
        end
    end
    if not lead or tot <= 0 then return nil end
    local p = best / tot
    -- 模型门可用（且本调用带窗口信息 win）时取代 P≥0.95 硬门——P 只作特征
    -- 之一；这里只留训练域下界 p≥0.5（cohort 只在该区间标定，p<0.5 属外推）。
    -- 旧 5 参数直测路径（无 win）照旧走 P 阈值，冒烟用例语义不变。
    local use_model = win ~= nil and pg_model() ~= nil
    if use_model then
        if p < 0.5 then return nil end
    elseif p < (p_thr or prefix_confirm_p()) then
        return nil
    end
    local le = le_of[lead]
    if le < 0 or le >= n then return nil end     -- 必须是严格前缀
    -- 音节守卫（2026-11-24 真机定案）：**剩余必须 ≥2 音节**——单字 lead 的
    -- "余 1 例外"退役：`xiazai` 想在 xia 就确认「下」，剩 zai 只能出单字，
    -- 「下载」这个 2 字词被拆开（标定：该例外仅 +112 触发，去掉后精度
    -- 95.48% / 召回 40.23% / K=5 1935，几乎无损）。
    local st = nchars(txt_of[lead])
    local sr = st - nchars(lead)
    if st < 1 or sr < 2 then return nil end
    -- 2026-11-26 用户定案：整句显示序恢复「先长后短」后，结构证据不再要求
    -- 融合序第 1，改为「lead 的**同 span 首选**」（2026-11-26 用户定案③，
    -- 取代「同字数档首选」）：确认只对 lead 覆盖的那段码负责，所以按
    -- span == [seg_start, seg_start+le) 取第一个候选。
    --   ・旧「同字数」会跨切分比较（明朝 0..8 vs 明察 0..7），lead 输给同长
    --     度不同切分的词就判失败——那是在判「切分谁更好」，不是「lead 是不是
    --     这一格的首选」；
    --   ・同 span 上 1 字/多字可以并存（西安 = xi+an vs 县 = xian，都占 0..4）
    --     → 一并比（切分竞赛），这正是要判的。
    -- 融合序本身不变（win.ordered 仍是融合序），树模型照旧吃完整窗口特征。
    -- 2026-11-26 用户定案②：**音节不完整的单字不参与**——打 `shen` 时 `生`
    -- （sheng 的前缀）即使 CE 更好也不能成为被确认的那一格；整档都不完整 →
    -- 不确认（win.tier 无表/关 = nil → 行为同旧版）。
    -- A/B：`_G.llm_gate_span=false` / `RIME_LLM_GATE_SPAN=0` → 回同字数档。
    local pick = b1
    if win and win.ordered then
        local span_pick = _G.llm_gate_span ~= false
                and os.getenv("RIME_LLM_GATE_SPAN") ~= "0"
        local lead_single = (nchars(lead) == 1)
        pick = nil
        for _, c in ipairs(win.ordered) do
            local hit
            if span_pick then
                local s0, e0 = cand_span(c)
                hit = (s0 == seg_start and e0 == seg_start + le)
            else
                hit = ((nchars(c.text) == 1) == lead_single)
            end
            if hit and not (lead_single and win.tier and win.tier[c.text])
                    and not cand_is_completion(c) then
                pick = c
                break
            end
        end
        if not pick then return nil end
    end
    local s1pos, b1e = cand_span(pick)
    if pick.text ~= lead or s1pos ~= seg_start or b1e ~= seg_start + le then
        return nil
    end
    -- ta 族黑名单（2026-11-25 用户定案）：他/它/她/他们/它们/她们 属结构性
    -- 同音歧义（CE 方向反了：同窗内 ce1(他们) < ce1(它们)），阈值救不了，
    -- 一律不自动确认（用户手动选）。
    if pg_tablock_on() and PG_TA[lead] then return nil end
    -- 绝对置信度门（2026-11-25）：只在新调用（带 ctx_chars）时生效，旧直测
    -- 5 参数调用保持 2026-11-24 行为。
    local ce1_thr = prefix_ce1_thr()
    if ce1_thr > 0 and ctx_chars ~= nil then
        -- 2026-11-30 用户定案：**去掉「有效上文 <4 字不确认」下限**。
        -- 该下限出自 2026-11-25 的无模型 99% 口径；τ=0.903（98.5% 目标）
        -- 下它是净损失（行级混合域：挡掉 345 行 = 331 对/14 错，精度仅
        -- +0.04pp；漏斗 +73 触发/+69 正确、K=5 净键 +49）。
        -- 空上文（0 字）走 freq_only 无 CE：模型门/ce1 门在 CE 未就绪时
        -- 自然返回 nil，排序行为照旧（只关确认）。
        -- 模型门（2026-11-25）：可用则取代 ce1 门（分数 ≥ τ 才确认）；
        -- 模型缺失/无 CE → 回退 ce1 门。
        local sc = win and pg_score(gen, lead, p, le, ce3map, n,
                                    ctx_chars, win)
        if sc then
            if sc < pg_tau() then return nil end
        else
            local c1 = ce3map and ce3map[lead]
                       and tonumber(ce3map[lead][1])
            if not c1 or c1 > ce1_thr then return nil end
        end
    end
    return lead, p, b1e
end
_G.llm_prefix_gate = prefix_gate

-- ═══ 前缀确认门：LightGBM 模型（2026-11-25 用户定案落地）═══
-- 41 个**可部署**特征（顺序见研究库 eval/calib/export_prefix_gate.py）→
-- LightGBM 300 树 / 15 叶 → p̂ ≥ τ 才确认。τ 默认取模型文件里的值
-- （OOF 90% 量 / 98.56% 精度）。
--
-- 与 ce1 门的关系：模型可用时**取代** `P(lead)≥0.95 ∧ ce1≤11` 两道手调门
-- （P 仍是特征之一）；模型文件缺失/加载失败 → 自动回退 ce1 门。空上文
-- （无 CE）与 1 字上文两个分支不变。
--
-- A/B：RIME_LLM_PREFIX_MODEL=0（禁用模型→回退 ce1）、
-- RIME_LLM_PREFIX_TAU（覆盖 τ）、RIME_LLM_PREFIX_TABLOCK=0（关 ta 族黑名单）；
-- 冒烟钩子 _G.llm_prefix_model / _G.llm_prefix_tau / _G.llm_prefix_tablock。
-- 模型文件缺 tau 时的兜底（2026-11-29 精度 99.0% 操作点；正常情况读 m.tau）
local PREFIX_TAU_DEFAULT = 0.903
-- ta 族：先验可论证的结构性同音歧义（他/它/她 只能靠语义定）。研究库
-- 2026-11-25：40 触发 13 错（32.5%），真实用户域 8/10 = 80%；禁用后整体
-- +0.07~0.08pp、user 域 +0.55pp，与模型叠加仍 +0.02~0.10pp。
PG_TA = { ["他"] = true, ["它"] = true, ["她"] = true,
                ["他们"] = true, ["它们"] = true, ["她们"] = true }
local PG_MODEL = false          -- false = 未尝试；nil = 不可用；table = 已载
-- 加载模型文件：优先 env 显式路径 → Rime 用户目录 lua\ → 相对路径（冒烟用）。
-- 用 load(src) 而不是 require：librime-lua 按路径 dofile 组件，package.path
-- 不保证含用户 lua 目录。
local function pg_load_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local src = f:read("*a")
    f:close()
    if not src or #src < 100 then return nil end
    local chunk = load(src, "@" .. path)
    if not chunk then return nil end
    local ok, m = pcall(chunk)
    if ok and type(m) == "table" and m.trees and m.trees[1] then return m end
    return nil
end
function pg_model()
    if PG_MODEL == false then
        if tonumber(os.getenv("RIME_LLM_PREFIX_MODEL")) == 0 then
            PG_MODEL = nil
            return nil
        end
        local cands = {}
        local env = os.getenv("RIME_LLM_PREFIX_MODEL_PATH")
        if env then cands[#cands + 1] = env end
        local ok, dir = pcall(function()
            return rime_api.get_user_data_dir()
        end)
        if ok and dir then cands[#cands + 1] = dir .. "/lua/prefix_gate_model.lua" end
        cands[#cands + 1] = "./prefix_gate_model.lua"
        cands[#cands + 1] = "../user/prefix_gate_model.lua"
        for _, p in ipairs(cands) do
            local m = pg_load_file(p)
            if m then
                PG_MODEL = m
                break
            end
        end
        if PG_MODEL == false then PG_MODEL = nil end
    end
    return PG_MODEL
end
_G.llm_prefix_model_reload = function()
    PG_MODEL = false
    return pg_model()
end
function pg_tau()
    local v = tonumber(_G.llm_prefix_tau)
    if v then return v end
    v = tonumber(os.getenv("RIME_LLM_PREFIX_TAU"))
    if v then return v end
    local m = pg_model()
    return (m and tonumber(m.tau)) or PREFIX_TAU_DEFAULT
end
function pg_tablock_on()
    local v = _G.llm_prefix_tablock
    if v == 0 or v == false then return false end
    if tonumber(os.getenv("RIME_LLM_PREFIX_TABLOCK")) == 0 then return false end
    return true
end
-- 推理：300 棵树 × 深度 ~4（实测 69µs/次，Lua 5.4）
local function pg_predict(m, x)
    local s = 0.0
    local trees = m.trees
    for i = 1, #trees do
        local tr = trees[i]
        local f, t, l, r, v = tr.f, tr.t, tr.l, tr.r, tr.v
        local node = 1
        while f[node] ~= 0 do
            if x[f[node]] <= t[node] then node = l[node] else node = r[node] end
        end
        s = s + v[node]
    end
    if s > 35 then return 1.0 end
    if s < -35 then return 0.0 end
    return 1.0 / (1.0 + math.exp(-s))
end
-- 一窗 → 41 维特征 + 分数。口径逐项对齐训练侧
-- （prefix_confirm_model.featurize）：CE-only 序（升 ce 为好）、缺失 CE 分量
-- 不参与加权、rank2 = lead 之外 CE 加权和最小的候选。
-- win = { ordered = 候选全表, code = 活动段码, seg_start = 段起点, gshow }
function pg_score(gen, lead, p, le, ce3map, n, ctx_chars, win)
    local m = pg_model()
    if not m or not win or not win.ordered then return nil end
    local KCE = { 1.0, 1.10, 0.60 }
    local gshow = win.gshow
    local function ce_of(t)
        local e = ce3map and ce3map[t]
        if not e then return nil end
        local s, nt = 0.0, 0
        for k = 1, 3 do
            local x = e[k]
            if is_finite_number(x) and x > -1e8 then
                s = s + KCE[k] * x
                nt = nt + 1
            end
        end
        if nt == 0 then return nil end
        return s, nt
    end
    -- 评分窗 = ordered 全量（只排除组句显示的那 1 条文本）。**不得截断 6 条**
    -- （2026-11-26）：CE 预算准入后窗口不再固定 6；同档首选可能在融合序 6 名
    -- 之外，截断会让 lead 不在 cand 里 → 特征（wm/r2/ss/档内计数）与源码版
    -- 和训练口径全部错位。源码版用 candidates_ 全窗，此处对齐。
    local cand = {}
    for _, c in ipairs(win.ordered) do
        if c.text ~= gshow then cand[#cand + 1] = c end
    end
    local lead_ce, lead_nt = ce_of(lead)
    if not lead_ce then return nil end       -- 无 CE（未就绪/失败）→ 不判
    -- CE-only 序（升 ce；同分按原始序 = 研究侧稳定排序）
    local ord = {}
    for i, c in ipairs(cand) do
        local s, nt = ce_of(c.text)
        if s then ord[#ord + 1] = { t = c.text, ce = s, nt = nt, i = i } end
    end
    table.sort(ord, function(a, b)
        if a.ce ~= b.ce then return a.ce < b.ce end
        return a.i < b.i
    end)
    local r2
    for _, e in ipairs(ord) do
        if e.t ~= lead then r2 = e break end
    end
    -- 组句侧
    local top = gen[1]
    local top_lead = top and top.lead
    local other = -math.huge
    local n_leads, cnt_lead = 0, 0
    local seen = {}
    for _, it in ipairs(gen) do
        if is_finite_number(it.score) and it.lead then
            if not seen[it.lead] then
                seen[it.lead] = true
                n_leads = n_leads + 1
            end
            if it.lead == lead then cnt_lead = cnt_lead + 1 end
            if top_lead and it.lead ~= top_lead and it.score > other then
                other = it.score
            end
        end
    end
    local d = (top and other > -math.huge) and (top.score - other) or 30.0
    if d > 40 then d = 40 end
    local mtxt = ""
    for _, it in ipairs(gen) do
        if it.lead == lead and it.text then mtxt = it.text break end
    end
    local sent_len = nchars(mtxt)
    local lead_len = nchars(lead)
    -- 歧义结构（n_single / n_same_span 按池内候选算）
    local n_single, n_same_span = 0, 0
    for _, c in ipairs(win.ordered) do
        if nchars(c.text) == 1 then n_single = n_single + 1 end
        local _, ce = cand_span(c)
        if ce ~= nil and win.seg_start and ce == win.seg_start + le then
            n_same_span = n_same_span + 1
        end
    end
    -- CE 分量
    local e1 = (ce3map and ce3map[lead]) or {}
    local ce1v = is_finite_number(e1[1]) and e1[1] or -1.0
    local ce2v = is_finite_number(e1[2]) and e1[2] or -1.0
    local ce3v = is_finite_number(e1[3]) and e1[3] or -1.0
    local ntok = lead_nt
    local r2t = r2 and r2.t or nil
    local r2e = r2t and ce3map and ce3map[r2t] or nil
    local r2_ce1 = (r2e and is_finite_number(r2e[1])) and r2e[1] or -1.0
    local r2_nt = r2 and r2.nt or 0
    local r2_chars = r2t and nchars(r2t) or 0
    -- wm = CE-only 融合 margin（训练口径：融合 = −ce 加权和，冷账本）
    local wm = r2 and (r2.ce - lead_ce) or 0.0
    -- 字频（模型文件自带表；缺字默认 −13 = 研究侧同一默认）
    local cf_min, cf_sum = nil, 0.0
    for ch in string.gmatch(lead, "[%z\1-\127\194-\244][\128-\191]*") do
        local v = (m.freq and m.freq[ch]) or -13.0
        cf_sum = cf_sum + v
        if not cf_min or v < cf_min then cf_min = v end
    end
    local x = {
        p,                                          -- 1
        -- logit_p = log(max(p,1e-6)/max(1-p,1e-6))：分子**不**钳上界
        -- （研究侧同式；曾误钳成 min(max(p,1e-6),1-1e-6)，p→1 时差 1e-6，
        --  足以让树在 threshold 上翻分支 → 分数差 0.02）
        math.log(math.max(p, 1e-6) / math.max(1 - p, 1e-6)),
        d,                                          -- 3
        math.min(-((top and top.score) or 0), 60.0), -- 4 top_score
        n_leads,                                    -- 5
        cnt_lead,                                   -- 6
        #gen,                                       -- 7
        sent_len,                                   -- 8
        lead_len,                                   -- 9
        sent_len - lead_len,                        -- 10 srem
        le,                                         -- 11 lead_end
        lead_len / math.max(le, 1),                 -- 12 lead_chars_cov
        wm,                                         -- 13
        #ord,                                       -- 14 n_window（有 CE 的）
        #win.ordered,                               -- 15 n_pool
        n,                                          -- 16 code_len
        ctx_chars or 0,                             -- 17
        ce1v, ce2v, ce3v,                           -- 18-20
        lead_ce,                                    -- 21 ce_w
        ntok,                                       -- 22
        lead_len / math.max(ntok, 1),               -- 23 chars_per_tok
        lead_ce / math.max(ntok, 1),                -- 24 ce_per_tok
        lead_ce / math.max(lead_len, 1),            -- 25 ce_per_char
        ntok > 1 and 1.0 or 0.0,                    -- 26 multi_tok
        r2_ce1,                                     -- 27
        (r2 and r2.ce) or 0.0,                      -- 28 ce_w_r2
        r2_nt,                                      -- 29
        ((r2 and r2.ce) or 0.0) / math.max(r2_nt, 1), -- 30 ce_per_tok_r2
        r2_nt - ntok,                               -- 31 ntok_gap
        ce1v / math.max(lead_len, 1),                -- 32 ce1_per_char
        r2_chars,                                   -- 33
        r2_chars == 1 and 1.0 or 0.0,               -- 34 r2_single
        r2 and (r2_ce1 - ce1v) or 0.0,              -- 35 ce1_gap
        n_single,                                   -- 36
        n_same_span,                                -- 37
        lead_len == 1 and 1.0 or 0.0,               -- 38 lead_single
        n_single / math.max(#win.ordered, 1),       -- 39 single_ratio
        cf_min or -13.0,                            -- 40 char_freq
        cf_sum / math.max(lead_len, 1),             -- 41 char_freq_mean
    }
    -- ── CE 分布特征 ss12（2026-11-25 落地）──────────────────────────
    -- 「lead 覆盖的那段码」= end 相同的候选簇：歧义到什么程度、lead 排第几、
    -- 与最佳同音差多少、质量是否集中。研究侧定义见 dist_feats()：
    --   S = 评分窗内有 CE ∧ end == seg_start+le 的候选（lead 必收）
    --   「簇内次优」按 CE 升序取第 2 个；质量 = softmax(−CE)（同减常数不
    --   改变概率）；熵用自然对数（nats），与 Python 侧一致
    local S = {}
    local lead_end_abs = (win.seg_start or 0) + le
    for _, c in ipairs(cand) do
        local ce = ce_of(c.text)
        if ce then
            local _, se = cand_span(c)
            if se ~= nil and se == lead_end_abs then
                local ee = ce3map and ce3map[c.text]
                local c1 = nil
                if ee and is_finite_number(ee[1]) and ee[1] >= 0 then
                    c1 = ee[1]
                end
                S[#S + 1] = { ce = ce, ce1 = c1, t = c.text,
                              is_lead = (c.text == lead) }
            end
        end
    end
    local lead_seen = false
    for i = 1, #S do
        if S[i].is_lead then lead_seen = true break end
    end
    if not lead_seen then
        S[#S + 1] = { ce = lead_ce, t = lead,
                      ce1 = (ce1v >= 0 and ce1v or nil), is_lead = true }
    end
    -- 并列按文本打破（与 Python/源码同一规则，勿用迭代顺序）
    table.sort(S, function(a, b)
        if a.ce ~= b.ce then return a.ce < b.ce end
        return a.t < b.t
    end)
    local ss = { 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0 }
    if #ord >= 2 then
        local nS = #S
        local rw, rc, lead_pos, lead_c = 0, -1, 1, nil
        local mn, mx = math.huge, -math.huge
        for i = 1, nS do
            local s = S[i]
            if s.is_lead then lead_pos = i end
            if s.ce < mn then mn = s.ce end
            if s.ce > mx then mx = s.ce end
        end
        local sum_w, lead_w, near = 0.0, 0.0, 0
        for i = 1, nS do
            local s = S[i]
            local w = math.exp(-(s.ce - mn))
            sum_w = sum_w + w
            if s.is_lead then lead_w = w end
            if s.ce <= lead_ce + 1.0 then near = near + 1 end
        end
        rw = lead_pos - 1
        local cs = {}
        for i = 1, nS do
            if S[i].ce1 then cs[#cs + 1] = S[i] end
        end
        table.sort(cs, function(a, b)
            if a.ce1 ~= b.ce1 then return a.ce1 < b.ce1 end
            return a.t < b.t
        end)
        for i = 1, #cs do
            if cs[i].is_lead then rc, lead_c = i - 1, i break end
        end
        local wgap = (nS > 1) and (S[2].ce - lead_ce) or 0.0
        -- ss_1gap = 簇内「第 2 名 ce1 − lead 的 ce1」（lead 自己就是第 2 名 → 0）
        local gap1 = 0.0
        if lead_c and #cs > 1 then
            gap1 = cs[2].ce1 - cs[lead_c].ce1
        end
        local top2 = (nS > 1) and (S[2].ce - S[1].ce) or 0.0
        local ent = 0.0
        for i = 1, nS do
            local pv = math.exp(-(S[i].ce - mn)) / math.max(sum_w, 1e-300)
            if pv > 0 then ent = ent - pv * math.log(pv) end
        end
        ss = {
            nS,                                   -- ss_n
            rw,                                   -- ss_lead_rank_w
            rc,                                   -- ss_lead_rank_1
            wgap,                                 -- ss_wgap
            gap1,                                 -- ss_1gap
            ent,                                  -- ss_ent
            lead_w / math.max(sum_w, 1e-300),     -- ss_pmass
            mx - mn,                              -- ss_range
            top2,                                 -- ss_top2gap
            (rw == 0) and 1.0 or 0.0,             -- ss_best_is_lead
            near,                                 -- ss_near
            wgap / (mx - mn + 1e-6),              -- ss_gap_ratio
        }
    else
        ss[1] = #ord          -- 研究侧 len(win) < 2 分支：ss_n = 窗内有效候选数
    end
    for k = 1, 12 do x[41 + k] = ss[k] end
    return pg_predict(m, x), x
end
_G.llm_prefix_score = pg_score
_G.llm_prefix_model_ready = function() return pg_model() ~= nil end

-- ═══ 候选侧动态前缀（2026-12-01）═══════════════════════════════════
-- 与源码版 llm_filter.cc 的 prefix_dyn 同构：59 特征 LightGBM（300×15），
-- q = P(真值以候选 t 开头)；决策 = **q ≥ τ 的候选里取最长**（同长取 q 大）。
-- **不用 CE 序挑目标**（CE 求和天然偏短词）；CE 序只作特征。
-- 研究/训练口径：eval/calib/prefix_dyn_gate.py（big 单域、原生 sentence、
-- MNN CE；τ=0.94 → 窗级精度 98.4%、K=5 净键 9841）。
-- A/B：`_G.llm_prefix_dyn` / `RIME_LLM_PREFIX_DYN=1` 打开；
-- `_G.llm_prefix_dyn_tau` / `RIME_LLM_PREFIX_DYN_TAU` 覆盖 τ；
-- `RIME_LLM_PREFIX_DYN_MODEL_PATH` 指定模型文件。
local PG_DYN_MODEL = false
local PG_DYN_TAU_DEFAULT = 0.94
local function pg_dyn_model()
    if PG_DYN_MODEL == false then
        local cands = {}
        local env = os.getenv("RIME_LLM_PREFIX_DYN_MODEL_PATH")
        if env then cands[#cands + 1] = env end
        local ok, dir = pcall(function()
            return rime_api.get_user_data_dir()
        end)
        if ok and dir then
            cands[#cands + 1] = dir .. "/lua/prefix_dyn_gate_model.lua"
        end
        cands[#cands + 1] = "./prefix_dyn_gate_model.lua"
        cands[#cands + 1] = "../user/prefix_dyn_gate_model.lua"
        for _, p in ipairs(cands) do
            local m = pg_load_file(p)
            if m then
                PG_DYN_MODEL = m
                break
            end
        end
        if PG_DYN_MODEL == false then PG_DYN_MODEL = nil end
    end
    return PG_DYN_MODEL
end
_G.llm_prefix_dyn_reload = function()
    PG_DYN_MODEL = false
    return pg_dyn_model()
end
local function pg_dyn_tau()
    local v = tonumber(_G.llm_prefix_dyn_tau)
    if v then return v end
    v = tonumber(os.getenv("RIME_LLM_PREFIX_DYN_TAU"))
    if v then return v end
    local m = pg_dyn_model()
    return (m and tonumber(m.tau)) or PG_DYN_TAU_DEFAULT
end
-- 前 k 个 UTF-8 字符（k ≥ 字符数 → 原串）
local function pg_prefix(s, k)
    local n = nchars(s)
    if k >= n then return s end
    if utf8 and utf8.offset then
        local p = utf8.offset(s, k + 1)
        if p then return s:sub(1, p - 1) end
    end
    return s
end
-- FNV-1a 32 位（与研究库 fnv1a32 / C++ DynPrefixHash32 逐字节一致）
local function pg_fnv32(s)
    local h = 2166136261
    for i = 1, #s do
        h = h ~ s:byte(i)
        h = (h * 16777619) & 0xFFFFFFFF
    end
    return h
end
-- 去掉最后一个 UTF-8 字符
local function pg_drop_last(s)
    local n = nchars(s)
    if n <= 1 then return "" end
    if utf8 and utf8.offset then
        local p = utf8.offset(s, n)
        if p then return s:sub(1, p - 1) end
    end
    return ""
end
-- 一窗 → 候选前缀打分 → 最长优先决策。
-- 返回 {text=, endp=, q=, len=} 或 nil。win 需带 ordered/gshow/seg_start/
-- seg_end/code；all = 收集池（n_pool / n_single 口径，缺省用窗）。
function pg_dyn_pick(gen, ce3map, win, ctx_chars, all, seg_start, seg_end)
    local m = pg_dyn_model()
    if not m or not win or not win.ordered or not gen or #gen == 0 then
        return nil
    end
    seg_start = seg_start or win.seg_start or 0
    seg_end = seg_end or win.seg_end or (seg_start + #(win.code or ""))
    if seg_end - seg_start < 4 then return nil end
    local gshow = win.gshow
    local KCE = { 1.0, 1.10, 0.60 }
    -- CE 窗（去显示置顶句）
    local ordered = {}
    for _, c in ipairs(win.ordered) do
        if not (gshow and c.text == gshow) then ordered[#ordered + 1] = c end
    end
    local ced, ord = {}, {}
    for i, c in ipairs(ordered) do
        local e = ce3map and ce3map[c.text]
        if e then
            local s, nt = 0.0, 0
            for k = 1, 3 do
                local x = e[k]
                if is_finite_number(x) and x > -1e8 then
                    s = s + KCE[k] * x
                    nt = nt + 1
                end
            end
            if nt > 0 then
                ced[c.text] = { ce = s, nt = nt, e = e }
                ord[#ord + 1] = { t = c.text, ce = s, nt = nt, i = i,
                                  c = c, raw = e }
            end
        end
    end
    table.sort(ord, function(a, b)
        if a.ce ~= b.ce then return a.ce < b.ce end
        return a.i < b.i
    end)
    -- 组句前缀质量表（≤20 条句子）
    local mx = -math.huge
    for _, it in ipairs(gen) do
        if is_finite_number(it.score) and it.score > mx then
            mx = it.score
        end
    end
    if mx == -math.huge then return nil end
    local tot, max_sent, n_leads = 0.0, 0, 0
    local pmass, pcnt, pbest, leadset = {}, {}, {}, {}
    for _, it in ipairs(gen) do
        local s = it.score
        if is_finite_number(s) then
            local w = math.exp(s - mx)
            tot = tot + w
            local txt = it.text or ""
            local n = nchars(txt)
            if n > max_sent then max_sent = n end
            for k = 1, n do
                local p = pg_prefix(txt, k)
                pmass[p] = (pmass[p] or 0) + w
                pcnt[p] = (pcnt[p] or 0) + 1
                if not pbest[p] then pbest[p] = { score = s, len = n } end
            end
            if it.lead and not leadset[it.lead] then
                leadset[it.lead] = true
                n_leads = n_leads + 1
            end
        end
    end
    -- 资格：段内前缀精确候选（非 sentence/completion）、L≥2、剩余≥2
    local pool = all or win.ordered
    local n_pool = #pool
    local n_single = 0
    for _, c in ipairs(pool) do
        if nchars(c.text) == 1 then n_single = n_single + 1 end
    end
    local elig = {}
    for _, e in ipairs(ord) do
        local c = e.c
        local s0, e0 = cand_span(c)
        if s0 == seg_start and e0 > seg_start and e0 < seg_end
                and not cand_is_completion(c) and not cand_is_sentence(c) then
            local tl = nchars(c.text)
            if tl >= 2 then
                local bt = pbest[c.text]
                local st = bt and bt.len or max_sent
                if st - tl >= 2 then
                    elig[#elig + 1] = { e = e, c = c, tl = tl, st = st,
                                        e0 = e0 }
                end
            end
        end
    end
    if #elig == 0 then return nil end
    local max_l = 0
    for _, q in ipairs(elig) do
        if q.tl > max_l then max_l = q.tl end
    end
    -- 窗口级聚合（2026-12-01 新特征）：pv = 逐候选 P(t)，ptot = Σp
    local pv, psum, p_max, p_long = {}, 0.0, 0.0, 0.0
    for i, q in ipairs(elig) do
        local pm = pmass[q.c.text] or 0.0
        local v = (tot > 0) and (pm / tot) or 0.0
        pv[i] = v
        psum = psum + v
        if v > p_max then p_max = v end
        if q.tl == max_l and v > p_long then p_long = v end
    end
    local p_tot = (psum > 0) and psum or 1.0
    local p_ent = 0.0
    for i = 1, #elig do
        local qq = pv[i] / p_tot
        if qq > 0 then p_ent = p_ent - qq * math.log(qq) end
    end
    local n_win = #ord
    local ctx_n = ctx_chars or 0
    local code_len = seg_end - seg_start
    local best = nil
    for qi, q in ipairs(elig) do
        local c, t, tl, e0 = q.c, q.c.text, q.tl, q.e0
        local t_end = e0 - seg_start
        local ce_t, nt = q.e.ce, q.e.nt
        local e3 = q.e.raw
        local function comp(k)
            local v = e3 and e3[k]
            if is_finite_number(v) and v > -1e8 then return v end
            return -1.0
        end
        local ce1v, ce2v, ce3v = comp(1), comp(2), comp(3)
        -- 次优（不同文本）+ CE 名次
        local r2, rank_ce = nil, 0
        for k, o in ipairs(ord) do
            if o.t == t then rank_ce = k - 1 end
            if not r2 and o.t ~= t then r2 = o end
        end
        local r2_ce, r2_ce1, r2_nt, r2_chars, wm = 0.0, -1.0, 0, 0, 0.0
        if r2 then
            r2_ce = r2.ce
            r2_nt = r2.nt
            r2_chars = nchars(r2.t)
            local v = r2.raw and r2.raw[1]
            if is_finite_number(v) and v > -1e8 then r2_ce1 = v end
            wm = r2_ce - ce_t
        end
        -- 组句侧
        local pm = pmass[t] or 0.0
        local p = tot > 0 and (pm / tot) or 0.0
        local cnt_t = pcnt[t] or 0
        local best_other = -math.huge
        for _, it in ipairs(gen) do
            if is_finite_number(it.score) then
                local txt = it.text or ""
                local k = nchars(t)
                if pg_prefix(txt, k) ~= t and it.score > best_other then
                    best_other = it.score
                end
            end
        end
        local d = (best_other > -math.huge) and (mx - best_other) or 30.0
        if d > 40 then d = 40 end
        local top_score = math.min(-mx, 60.0)
        local st, srem = q.st, q.st - tl
        -- 同 end 簇
        local n_same_span = 0
        local S = {}
        for _, o in ipairs(ord) do
            local _, oe = cand_span(o.c)
            if oe == e0 then
                n_same_span = n_same_span + 1
                local v1 = o.raw and o.raw[1]
                local h1 = is_finite_number(v1) and v1 >= 0
                S[#S + 1] = { ce = o.ce, ce1 = h1 and v1 or 0.0,
                              is_lead = (o.t == t), has1 = h1, txt = o.t }
            end
        end
        local lead_in = false
        for _, x in ipairs(S) do
            if x.is_lead then lead_in = true break end
        end
        if not lead_in then
            S[#S + 1] = { ce = ce_t, ce1 = ce1v >= 0 and ce1v or 0.0,
                          is_lead = true, has1 = ce1v >= 0, txt = t }
        end
        table.sort(S, function(a, b)
            if a.ce ~= b.ce then return a.ce < b.ce end
            return a.txt < b.txt
        end)
        local ss = { #S, 0.0, -1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0,
                     0.0 }
        if n_win >= 2 and #S > 0 then
            local lead_pos, mn, mxx, near = 1, S[1].ce, S[1].ce, 0.0
            for k, x in ipairs(S) do
                if x.is_lead then lead_pos = k end
                if x.ce < mn then mn = x.ce end
                if x.ce > mxx then mxx = x.ce end
                if x.ce <= ce_t + 1.0 then near = near + 1 end
            end
            local sumw, leadw = 0.0, 0.0
            local ent = 0.0
            for _, x in ipairs(S) do
                local w = math.exp(-(x.ce - mn))
                sumw = sumw + w
                if x.is_lead then leadw = w end
            end
            for _, x in ipairs(S) do
                local pv = math.exp(-(x.ce - mn)) / math.max(sumw, 1e-300)
                if pv > 0 then ent = ent - pv * math.log(pv) end
            end
            local cs = {}
            for _, x in ipairs(S) do
                if x.has1 then cs[#cs + 1] = x end
            end
            table.sort(cs, function(a, b)
                if a.ce1 ~= b.ce1 then return a.ce1 < b.ce1 end
                return a.txt < b.txt
            end)
            local lead_c
            for k, x in ipairs(cs) do
                if x.is_lead then lead_c = k break end
            end
            local wgap = (#S > 1) and (S[2].ce - ce_t) or 0.0
            local gap1 = 0.0
            if lead_c and #cs > 1 then
                gap1 = cs[2].ce1 - cs[lead_c].ce1
            end
            ss = { #S, lead_pos - 1, (lead_c or 0) - 1, wgap, gap1, ent,
                   leadw / math.max(sumw, 1e-300), mxx - mn,
                   (#S > 1) and (S[2].ce - S[1].ce) or 0.0,
                   (lead_pos == 1) and 1.0 or 0.0, near,
                   wgap / (mxx - mn + 1e-6) }
            if not lead_c then ss[3] = 0.0 end
        end
        -- 字频
        local cf_min, cf_sum, cf_n = nil, 0.0, 0
        for ch in string.gmatch(t, "[%z\1-\127\194-\244][\128-\191]*") do
            local v = (m.freq and m.freq[ch]) or -13.0
            cf_sum = cf_sum + v
            cf_n = cf_n + 1
            if not cf_min or v < cf_min then cf_min = v end
        end
        local par = pg_drop_last(t)
        local p_ratio = 0.0
        if par ~= "" then
            local pmom = pmass[par] or 0.0
            if pmom > 0 then p_ratio = pm / pmom end
        end
        local x = {
            p,
            math.log(math.max(p, 1e-6) / math.max(1 - p, 1e-6)),
            d, top_score, n_leads, cnt_t, #gen, st, tl, srem, t_end,
            tl / math.max(t_end, 1), wm, n_win, n_pool, code_len, ctx_n,
            ce1v, ce2v, ce3v, ce_t, nt, tl / math.max(nt, 1),
            ce_t / math.max(nt, 1), ce_t / math.max(tl, 1),
            (nt > 1) and 1.0 or 0.0,
            r2_ce1, r2_ce, r2_nt,
            r2_ce / math.max(r2_nt, 1), r2_nt - nt,
            (ce1v >= 0) and (ce1v / math.max(tl, 1)) or -1.0,
            r2_chars, (r2_chars == 1) and 1.0 or 0.0,
            (r2 and ce1v >= 0 and r2_ce1 >= 0) and (r2_ce1 - ce1v) or 0.0,
            n_single, n_same_span, n_single / math.max(n_pool, 1),
            cf_min or -13.0, cf_n > 0 and (cf_sum / cf_n) or -13.0,
            tl, rank_ce, #elig, (tl == max_l) and 1.0 or 0.0,
            cnt_t / math.max(#gen, 1), p_ratio, srem,
        }
        for k = 1, 12 do x[47 + k] = ss[k] end
        -- ── 17 维新特征（2026-12-01；顺序 = 研究侧 FEATS_NEW / C++ 同构）──
        local prank, nlong, pmaxlong = 0.0, 0.0, 0.0
        for j, o in ipairs(elig) do
            if pv[j] > pv[qi] then prank = prank + 1.0 end
            if o.tl > tl then
                nlong = nlong + 1.0
                if pv[j] > pmaxlong then pmaxlong = pv[j] end
            end
        end
        -- 句首词边界（原生句 lead / lead_end；绝对码偏移 → 相减抵消段起点）
        local le_ge, le_lt, n_ge = 0.0, 0.0, 0
        local b_le, b_lead = nil, nil
        local best_sc = -math.huge
        for _, it in ipairs(gen) do
            if is_finite_number(it.score) then
                local gtxt = it.text or ""
                if nchars(gtxt) >= tl and pg_prefix(gtxt, tl) == t then
                    local w = math.exp(it.score - mx)
                    local le = it.lead_end or -1
                    if le >= e0 then
                        le_ge = le_ge + w
                        n_ge = n_ge + 1
                    else
                        le_lt = le_lt + w
                    end
                    if it.score > best_sc then
                        best_sc, b_le, b_lead = it.score, le, it.lead
                    end
                end
            end
        end
        x[60] = (tot > 0) and (le_ge / tot) or 0.0            -- le_ge_p
        x[61] = (tot > 0) and (le_lt / tot) or 0.0            -- le_lt_p
        x[62] = n_ge / math.max(#gen, 1)                      -- le_ge_n
        x[63] = b_le and (e0 - b_le) or 0.0                   -- sw_gap
        x[64] = (b_le and b_lead == t) and 1.0 or 0.0         -- is_best_lead
        x[65] = prank                                         -- p_rank
        x[66] = nlong                                         -- n_longer
        x[67] = pmaxlong                                      -- p_max_longer
        x[68] = p_long - p                                    -- p_gap_long
        x[69] = (p >= p_max - 1e-15) and 1.0 or 0.0           -- p_argmax
        x[70] = prank - rank_ce                               -- p_ce_gap
        x[71] = p / p_tot                                     -- p_share
        x[72] = p_ent                                         -- p_ent
        x[73] = (p > 0) and (p ^ (1.0 / math.max(tl, 1))) or 0.0
        x[74] = tl / math.max(max_l, 1)                       -- tl_ratio
        local dlf = m.words and m.words[pg_fnv32(t)]
        x[75] = dlf and 1.0 or 0.0                            -- in_dict
        x[76] = dlf or 0.0                                    -- dict_lf
        local qv = pg_predict(m, x)
        if _G.llm_prefix_dyn_dump then
            _G.llm_prefix_dyn_dump[#_G.llm_prefix_dyn_dump + 1] =
                { t = t, endp = e0, q = qv, x = x }
        end
        if qv >= pg_dyn_tau() then
            if not best or tl > best.len
                    or (tl == best.len and qv > best.q) then
                best = { text = t, endp = e0, q = qv, len = tl }
            end
        end
    end
    return best
end
_G.llm_prefix_dyn_pick = pg_dyn_pick

-- UTF-8 助手（2026-12-13 67890 长度键）：字符数 / 前 k 字符的字节长度。
-- 续字节（0x80..0xBF）不计；与源码版 utf8_len / byte_offset_of_char 同口径。
local function pkeys_nchars(s)
    local n = 0
    for i = 1, #s do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then n = n + 1 end
    end
    return n
end
local function pkeys_bytes_of(s, k)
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

-- === Filter ===
return function(translation, env)
    _G.llm_debug_flush()   -- 上一事件残留缓冲落盘（2026-11-27 每键合并兜底）
    -- 67890 快照代次（2026-12-13，源码版 g_pkeys_gen 同构）：每次过滤调用
    -- bump，beam 落地时快照带回本代次——数字键只认代次相符的快照，
    -- 任何重翻译都使旧快照失效，直到下一次 beam 重新落地。
    _G.llm_pkeys_gen = (_G.llm_pkeys_gen or 0) + 1
    -- 每次调用都从 schema 读取 enabled，确保重新部署后立即生效
    local sc = env.engine.schema.config
    local enabled = sc:get_bool("llm_rerank/enabled") or false

    -- 每次调用重读方案配置（2026-11-21 A3）：原模块级 cfg._inited 守卫每进程只
    -- 读一次，而 Lua state 进程级单例 → code_pattern/max_tokens/max_candidates/
    -- cpu_cores/debug_fusion/two_code_sentence 重部署后冻结到重启，"保存并生效"
    -- 改参数不生效（enabled 每键读、model_path processor 每键同步所以正常）。
    -- 改每调用重读后与 enabled 同模式；配置树查询微秒级，无性能顾虑
    init_config(env)

    -- DLL 日志目录跟随当前方案（2026-11-22 分目录）：g_log_dir 是进程级，
    -- load_llm 只在首次加载时设一次 → 切方案后 X 行会继续写旧方案目录。
    -- 这里按方案变化刷新（字符串比较级开销）
    if llm then
        local sdir = rerank_dir()
        if sdir and _G.llm_log_dir ~= sdir then
            dir_ensure2(sdir)
            llm.log_dir = sdir
            _G.llm_log_dir = sdir
        end
    end

    local input = env.engine.context.input or ""
    -- 整句模式取码（2026-11-22）：活动段切片。多段续打（前段已选定）时
    -- code_pattern 匹配/词频键/语料 W.code 都随切片；单段组合 = 全串
    -- （双拼与既有行为逐位一致）。input 本身保留给 composition 兜底路径。
    local seg_start, seg_end = resolve_segment(env, input)
    local code = input:sub(seg_start + 1, seg_end)
    local all = {}
    -- 输入闸（2026-11-25 学万象 limit_repeated；2026-11-27 放宽 128，见
    -- GATE_LEN 处注释）：单段码超阈值或连续重复 ≥8 一律不重排，超限直接
    -- 按引擎原序透传（不收集到 64、不推理）。
    local gate_len = GATE_LEN
    if _G.llm_gate_len then gate_len = tonumber(_G.llm_gate_len) or gate_len end
    local gate_skip = nil
    if #code > gate_len then
        gate_skip = "code_too_long"
    else
        local run = 1
        for i = 2, #code do
            if code:sub(i, i) == code:sub(i - 1, i - 1) then
                run = run + 1
                if run >= 8 then gate_skip = "code_repeat"; break end
            else
                run = 1
            end
        end
    end
    -- 限量收集（2026-11-22 卡死修复）：旧 while 全量收集强制引擎一次性
    -- 完整翻译所有候选——朙月大词库的候选爆炸主要来自连续声母简拼
    -- （全拼串的 completion 有限，简拼串海量），单码秒级 CPU
    -- （enabled=false 对照实测 40 倍差）→ 每键卡死。截断后引擎惰性
    -- 停在当前位置。break 即不再拉取，exhausted 不触发。
    -- 双重限制（源码版同构）：上限 + 30ms 时间预算（个数闸管收多少、
    -- 预算闸管贵不贵）。2026-11-25 上限 16 → 64（覆盖档位配额需要更深的
    -- 候选池；实测同一码拉 1 条与 64 条耗时相同——开销在译文构造，不在
    -- 逐个取候选）。闸门命中的码只收 16 条（反正不重排）。
    local kmax = gate_skip and 16 or 64
    local collect_start = os.clock()
    -- 垃圾候选文本守卫（2026-12-05，源码版同款）：字面 "<unk>"（SPM unk
    -- 词面）与 U+FFFD 替换符永不是合法候选——占评分窗免费席、显脏菜单。
    -- iter 自带游标前进，直接跳过即可。
    local function cand_text_garbage(t)
        if not t or t == "" then return false end
        if t:find("<unk>", 1, true) then return true end
        if t:find("\xEF\xBF\xBD") then return true end
        return false
    end
    for cand in translation:iter() do
        if not cand_text_garbage(cand.text) then
            table.insert(all, cand)
            if #all >= kmax then break end
            if (os.clock() - collect_start) > 0.03 then break end
        end
    end
    local ctx_text, ctx_src = "", "rime"
    if _G.llm_context_get then
        ctx_text, ctx_src = _G.llm_context_get()
    end
    -- 去空白: 上文中允许字母存在 (英文/数字是合法上文)。
    -- 不需过滤尾部 ASCII: Rime 编码显示在候选窗, 不写入编辑器,
    -- 外挂读到的光标前文本不会包含编码字母 (微软拼音式 inline composition 才会)
    local context = (ctx_text or ""):gsub('%s+', '')
    -- 组合区已确认前缀（2026-11-23）：前缀软确认后这些词是确定 token，
    -- LLM 的 ctx 必须包含它们（§11.8 协同：CE(整句) = CE(P|C) + CE(R|C+P)）
    local prefix_text = ""
    if _G.llm_confirmed_prefix then
        local okp, pt = pcall(_G.llm_confirmed_prefix, env)
        if okp and type(pt) == "string" then prefix_text = pt end
    end
    local tick = _G.user_freq_tick or 0
    -- DLL 需先加载：match_code 用 std::regex；Lua 回退不支持 .{4} 量词。
    if enabled and not llm_loaded_for then
        load_llm(env)
    end
    -- 异步基建收割点（2026-11-22）：query 开头先收割最近完成的异步评分
    --（回填缓存 + 挂账补写）——同指纹重复 query（翻页/候选窗重建）即命中
    -- 0 LLM。收割与当前 query 的指纹无关（收割的是历史任务成果）。
    _G.llm_async_harvest()
    local pattern_ok = enabled and match_code_pattern(code) or false
    -- 常开语料 W：只在 enabled + pattern 匹配时尝试（部分输入码不落行）。
    local rec = enabled and pattern_ok
    local wid = rec and _G.llm_new_event("W", tick) or nil
    local engine_top = texts_of(all, 10)
    -- 输入闸命中：不组句、不评分、不确认，按引擎原序透传（只留 skip 记录）。
    if gate_skip then
        if wid then
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, {}, {},
                           tick, "skip", gate_skip, false, "")
        end
        live("S|" .. os.date("%H:%M:%S") .. "|" .. gate_skip .. "|" ..
             live_esc(code) .. "|" .. live_esc(ctx_src))
        for _, c in ipairs(all) do yield(c) end
        return
    end
    -- ═══ N-gram 组句候选前置注入（2026-11-23 第②段；2026-11-24 phrase-only）═══
    -- 生成 top-20 整句候选放在候选流最前（同文本去重），后面层1/准入/评分/
    -- 前缀判定沿用既有逻辑：它们 span == 活动段 → FM。组句**不参与 CE**
    -- （显示只置顶 ngram 序第 1，其余 19 条不上屏；top-20 分数供 lead 概率）。
    -- 只对 ≥4 码（≈2 音节）、纯小写字母、方案输出简体时启用；engine_top
    -- 保持引擎原序。
    -- 注入点开关态 gate：option_name 存在时按当前开关判定（显式开关方案）；
    -- 空 = simplifier 恒转换，恒可注入。
    local simp_on = true
    if _G.llm_simplifier_option and _G.llm_simplifier_option ~= "" then
        simp_on = env.engine.context:get_option(_G.llm_simplifier_option)
    end
    local gen = nil
    local genset = nil   -- 只放"显示置顶"的那 1 条组句文本（2026-11-24 定案）
    -- ═══ 统一整句模式：LLM beam（2026-12-03 用户定案，与源码版同构）═══
    -- 候选 1 = beam 首选满句；候选 2 = 不全自信时的最长自信前缀（可跨多个
    -- token/词；选中只上屏前缀、余码继续组合）。**全自信时只显示候选 1**
    -- （2026-12-03 用户定案：两条满句会把长句候选框撑得过长）。
    -- 两者固定置顶、不参与 CE 窗口/tail；引擎原生 sentence 在有 beam 句时
    -- 不显示。仅模式 1（整句 ∧ 非 ngram 组句档）；beam 不可用（模型未就绪/
    -- 非 12L 词表/码不可达）→ 回退既有原生句路径。
    local beam_cands = nil
    local beam_texts = nil
    local beam_mode = cfg.sentence_mode and not _G.llm_ngram_group
    -- 2026-12-03 用户定案（短码）：存在**满覆盖词**（覆盖整个活动段、非引擎
    -- 组句/联想）时，LLM 句只作为普通满覆盖候选与它们同台比较融合分，不置顶、
    -- 不出自信前缀——短码本就是词级选择，CE/词频更有发言权。
    local has_full_word = false
    if beam_mode then
        for _, c in ipairs(all) do
            if not cand_is_sentence(c) and not cand_is_completion(c) then
                local s, e2 = cand_span(c)
                if s == seg_start and e2 == seg_end then
                    has_full_word = true
                    break
                end
            end
        end
    end
    local beam_ok = false  -- 本键 beam 出了句（含不置顶的短码满覆盖词台）
    local rebeam_used = false  -- 本键消费了反引号全量重算（W flags rb）
    local rebeam_corr = false  -- 本次重算启用了纠错编辑边（W flags rbc）
    -- 直通分支的调试数据源（2026-12-07）：beam 结果 br 在上面的 pcall 块里
    -- 是局部的，engine_order 直通分支拿不到 → 提到这一层供 L/B 行发射。
    local beam_dbg = nil
    if beam_mode and simp_on and pattern_ok and #code >= 2
            -- 2026-12-04 词典读音推导：门放宽到字母 + 声调数字（1-5）+
            -- 调键别名（- / < \ ; , >）——带调方案（terra 类）的原始码含
            -- 非字母字符，旧 ^[a-z]+$ 把整方案挡在 beam 外（源码版无此门，
            -- 靠 RimeLattice 兜底；插件版自建格逐音节串匹配，调键「- / < \」
            -- 打法需 speller 改数字调才可达——已知边界，非本轮范围）。
            and code:match("^[a-z0-9;/,<>\\%-]+$")
            and llm and llm.beam_sentences then
        -- 先取消上一键遗留的 CE 任务，避免与 beam 抢 CPU（async 任务槽
        -- 覆盖式；本键 CE 在 beam 之后投递）——与源码版 async_cancel 同构。
        pcall(function() llm.async_cancel() end)
        -- 词典读音表（2026-12-04）：带调/方言/形码方案首键自动换表（每方案
        -- 进程内至多一次；luna 类无调词典判据不过 → 保持/还原，零扰动）。
        dict_lex_apply(cfg)
        local ctor = _G.Candidate
        -- CE step1 合批（2026-12-05，源码版同构）：收集池文本交 C++ 预计划
        --（C++ 侧 tokenize + 首token去重 + seq_cp，搭 beam 首位置 decode）。
        local cand_txts = {}
        for _, cc in ipairs(all) do
            if cc.text and cc.text ~= "" then
                cand_txts[#cand_txts + 1] = cc.text
            end
        end
        -- 用户词频 token 先验（2026-12-09）：确保账本已载入且 C++ 镜像对应当前
        -- 代次（整句模式不跑层1 查询，账本原先只在 commit 时懒加载）；空账本/
        -- 模型未就绪时 C++ 侧零改动。随后推进查询式衰减时钟。
        if _G.llm_beam_uf_ensure then
            pcall(_G.llm_beam_uf_ensure)
        end
        if llm.beam_uf_now then
            pcall(llm.beam_uf_now, _G.user_freq_tick or 0)
        end
        -- 全量重算消费（2026-12-13，源码版同构；2026-12-14 用户令束宽
        -- 8→**10**）：处理器反引号分支置 _G.llm_rebeam_pending → 本键
        -- beam10 + ResetCache（弃增量缓存与 seq 池，全量重搜），下一键
        -- 正常传默认束宽自动冷跑一次。需大池（cpp 池已同步默认 768，
        -- env RIME_LLM_SEQ_MAX [256,1024] 覆盖）。
        -- 纠错并入全量重算（2026-12-14 用户令，源码版同构）：一次性重算
        -- 开编辑边（邻键替换/换位，12-09 通道），Run 后 C++ RAII 恢复——
        -- 按键路径零编辑边。RIME_LLM_REBEAM_CORR=0 关；形码不启用。
        local beam_n = cfg.sent_beam or 4
        local beam_corr = false
        if _G.llm_rebeam_pending then
            _G.llm_rebeam_pending = nil
            rebeam_used = true
            beam_n = 10
            local e = os.getenv("RIME_LLM_REBEAM_CORR")
            beam_corr = (not (e and e ~= "" and e == "0")) and not cfg.xingma
            rebeam_corr = beam_corr
            if llm.reset_cache then pcall(llm.reset_cache) end
        end
        local okb, br = pcall(llm.beam_sentences, code, context, cand_txts,
                              { beam = beam_n, corr = beam_corr })
        if okb and type(br) == "table" and br.sentences and br.sentences[1]
                and ctor then
            beam_ok = true
            local top = br.sentences[1]
            -- 调试数据源（2026-12-07，直通分支 L/B 行用）：与源码版 B 行同构
            beam_dbg = { text = top.text or "", pfull = br.pfull,
                         fc = br.full_confident,
                         prefix = br.prefix, pend = br.prefix_end,
                         rank_words = br.rank_words,
                         sp = br.sp,   -- 每句置信（LTR 特征 p1/p2）
                         -- 协议 v10（2026-12-09）：用户词频先验状态 + 首选
                         -- 路径命中词（B/U 行数据源，与源码版同构）
                         uf_on = br.uf_on, uf_tick = br.uf_tick,
                         uf_entries = br.uf_entries, uf_hits = br.uf_hits }
            -- 句子文本列表（2026-12-10 LTR 句子前缀质量族用；br 是本 block
            -- 的局部变量，后面 wrank/LTR 块不可见 → 提前摊平到 beam_dbg）
            beam_dbg.sent_texts = {}
            for si = 1, #(br.sentences or {}) do
                beam_dbg.sent_texts[si] = br.sentences[si].text or ""
            end
            -- 67890 快照（2026-12-13，源码版 g_pkeys_input/top/off 同构）：
            -- 首选句 + 逐字码字节偏移——词终点精确（beam 词路径），多字词
            -- 内部用音节 DP 切分（syll_split 字数约束，与源码 ngram_syll_dp
            -- 字数约束同口径；DP 失败只有词终点可用，切进该词的数字钳到词
            -- 起点）。代次 = 本键 Apply 代次，任何重翻译自动失效。
            if pkeys_nchars and top.text and top.text ~= "" then
                local offs = { 0 }
                local prev = 0
                local sylt = syll_chars_table()
                for _, w in ipairs(top.words or {}) do
                    local we = tonumber(w.e)
                    if we and we > prev and we <= #code then
                        local nch = pkeys_nchars(w.w or "")
                        if nch > 1 and sylt then
                            local lens = syll_split(code:sub(prev + 1, we),
                                                    sylt, nch)
                            if lens and #lens == nch then
                                local p2 = prev
                                for _, l in ipairs(lens) do
                                    p2 = p2 + l
                                    if p2 > prev and p2 < we then
                                        offs[#offs + 1] = p2
                                    end
                                end
                            end
                        end
                        offs[#offs + 1] = we
                        prev = we
                    end
                end
                local inp = ""
                pcall(function()
                    inp = env.engine.context.input or ""
                end)
                _G.llm_pkeys_snap = { input = inp, top = top.text,
                                      gen = _G.llm_pkeys_gen, off = offs }
            end
            -- 组句候选 comment = 该句概率（2026-12-14 用户令，源码版同构）——
            -- "98.6%" 样式；sp 缺失/越界 = 空串不显示。
            local function fmt_pct(p)
                if type(p) ~= "number" or p < 0 or p > 1.0001 then
                    return ""
                end
                return string.format("%.1f%%", p * 100)
            end
            local function mk(end_off, text, words, pct)
                if type(text) ~= "string" or text == "" or end_off <= 0
                        or end_off > #code then return nil end
                local c = ctor("ngram_group", seg_start, seg_start + end_off,
                               text, pct or "")
                if not c then return nil end
                return { cand = c, text = text, words = words or {} }
            end
            local b1 = mk(#code, top.text, top.words,
                          fmt_pct(type(br.sp) == "table" and br.sp[1] or nil))
            if b1 and has_full_word then
                -- 满覆盖词存在：不置顶、不出前缀。同文本（非 sentence）候选
                -- 已在引擎列表 → 不重复注入；否则补一条，照常进准入/CE/融合/
                -- 显示序（引擎 sentence 仍让位）。
                local dup = false
                for _, c in ipairs(all) do
                    if not cand_is_sentence(c) and c.text == b1.text then
                        dup = true
                        break
                    end
                end
                local merged = {}
                for _, c in ipairs(all) do
                    if not cand_is_sentence(c) then
                        merged[#merged + 1] = c
                    end
                end
                if not dup then merged[#merged + 1] = b1.cand end
                all = merged
            elseif b1 then
                -- 候选槽位（2026-12-13 用户定案，源码版 12.13-1 同构）：
                -- **放弃自信前缀槽**——槽3 在防冗余条件下 215 步仅出场 1 次；
                -- 6-10 字提交由 67890 长度键接管 → 槽3/τ 规则退役，默认档 =
                -- 2sn（首句 + 第二句；第二句缺失不回退前缀）。旧前缀档
                -- （2p/3ps/3sp）语义并入 2s/2sn；实验档 1/2s/3ss/3sc 保留。
                -- RIME_LLM_SENT_SLOTS / _G.llm_sent_slots 可覆盖。
                local mode = _G.llm_sent_slots
                        or os.getenv("RIME_LLM_SENT_SLOTS") or "2sn"
                local tau = tonumber(_G.llm_sent_c2_tau)
                        or tonumber(os.getenv("RIME_LLM_SENT_C2_TAU")) or 0.01
                -- 候选 2 显示门（2026-12-14 用户令，源码版同构；同日修订取
                -- **第二句自身概率**）：第二句概率 < 1% = 束搜索的边缘假设
                --（首选句近满信时尤甚），正是「不合理第二句」的主体 → 不
                -- 显示；≥ 1% 才放。env `RIME_LLM_SENT_C2_TAU` / _G 同名覆盖
                --（0 = 恒显示旧行为）。
                local c2_ratio = tonumber(os.getenv("RIME_LLM_SENT_C2_RATIO"))
                        or 1e9   -- 默认关（p2/p1 ≤ 1）
                local s2 = br.sentences and br.sentences[2]
                local p2n = type(br.sp) == "table" and br.sp[2] or nil
                local p1 = (type(br.sp) == "table" and br.sp[1]) or 0.0
                local p2 = p2n or 0.0
                local sec_ok = type(s2) == "table" and type(s2.text) == "string"
                        and s2.text ~= "" and s2.text ~= b1.text
                        and (p2 >= tau or (p1 > 0.0 and p2 >= c2_ratio * p1))
                local s3 = br.sentences and br.sentences[3]
                local s3_ok = type(s3) == "table" and type(s3.text) == "string"
                        and s3.text ~= "" and s3.text ~= b1.text
                local s3_tau = tonumber(os.getenv("RIME_LLM_SENT_S3_TAU")) or 0.0
                local p3n = type(br.sp) == "table" and br.sp[3] or nil
                local p3 = p3n or 0.0
                local slots = {}
                local function push_second()
                    if not sec_ok then return end
                    local sc = mk(#code, s2.text, s2.words, fmt_pct(p2n))
                    if sc then slots[#slots + 1] = sc end
                end
                local function push_third()
                    if not s3_ok then return end
                    local sc = mk(#code, s3.text, s3.words, fmt_pct(p3n))
                    if sc then slots[#slots + 1] = sc end
                end
                if mode == "1" then
                    ;   -- 只放首句
                elseif mode == "3ss" then
                    push_second()
                    push_third()
                elseif mode == "3sc" then
                    push_second()
                    if s3_ok and p3 >= s3_tau then push_third() end
                else
                    -- 2sn（默认）/ 2s / 旧前缀档 2p/3sp/3ps（已并入）：
                    -- top + 第二句（前缀档退役，缺失不回退）
                    push_second()
                end
                beam_cands = { b1 }
                beam_texts = { [b1.text] = true }
                for _, sc in ipairs(slots) do
                    if sc.text ~= b1.text and not beam_texts[sc.text] then
                        beam_cands[#beam_cands + 1] = sc
                        beam_texts[sc.text] = true
                    end
                end
                -- [整句词频归因]：显示句/前缀的组句词路径登记进环形表
                local ring = _G.llm_gen_paths
                if ring == nil then ring = {}; _G.llm_gen_paths = ring end
                for _, bc in ipairs(beam_cands) do
                    ring[#ring + 1] = { text = bc.text, code = code,
                                        words = bc.words }
                end
                while #ring > 16 do table.remove(ring, 1) end
                -- 组合区 preedit：只给满覆盖候选（前缀候选的 preedit 会截断
                -- 组合区显示，交给引擎默认）
                if _G.llm_gen_preedit ~= false
                        and os.getenv("RIME_LLM_GEN_PREEDIT") ~= "0" then
                    local pre = reuse_word_preedits(env, code, b1.words,
                                                    seg_start, all)
                    if not pre then pre = gen_preedit(env, code, b1.words) end
                    if pre and pre ~= "" then
                        pcall(function() b1.cand.preedit = pre end)
                    end
                end
                -- 置顶候选不参与 CE 窗口/tail（与生成式组句的 genset 同义）
                genset = beam_texts
                local merged = {}
                for _, bc in ipairs(beam_cands) do
                    merged[#merged + 1] = bc.cand
                end
                for _, c in ipairs(all) do
                    if not cand_is_sentence(c)
                            and not beam_texts[c.text] then
                        merged[#merged + 1] = c
                    end
                end
                all = merged
            end
        end
        -- OOV 注入（2026-12-04，仅整句模式）：beam 词边界候选挑引擎没有的
        -- (text,span) 注入——词典缺词的低频词也能上候选。单 token 天然免费
        --（CE1 来自 ctx 行，零额外 decode），照常进准入/CE/融合；显示序
        -- 恒置菜单尾（见下方显示序块）。宁缺毋滥，注入 ≤ OOV.max。
        if beam_ok then
            local n_inj = oov_inject(br, all, seg_start, seg_end, ctor)
            if n_inj > 0 and cfg.debug_fusion then
                live("X|scope=oov|msg=inject " .. n_inj .. " code=" ..
                     live_esc(code))
            end
        end
    end
    -- 句子 CE（2026-11-30 用户定案）：开关**隐含在「LLM 重排组句」档**——
    -- 句子 CE 的唯一用途就是重排组句。当前四模式里：
    --   模式 3（组句 ∧ prefix_confirm=false）= 计算句子 CE 并选优置顶；
    --   模式 4（组句 ∧ 前缀自动选择）= **不计算句子 CE**（显示仍 ngram 序首选）。
    -- 合并功能验证通过前两档保持分开。显式覆盖：_G.llm_sent_ce（布尔）/
    -- RIME_LLM_SENT_CE=1|0。
    local sent_ce_on
    if type(_G.llm_sent_ce) == "boolean" then
        sent_ce_on = _G.llm_sent_ce
    else
        local _sce = os.getenv("RIME_LLM_SENT_CE")
        if _sce == "1" then sent_ce_on = true
        elseif _sce == "0" then sent_ce_on = false
        else sent_ce_on = _G.llm_ngram_group and cfg.prefix_confirm == false end
    end
    local sel_gen = nil   -- 实际置顶显示的组句项（满覆盖；CE 重排后可能变）
    local gen_fulls = nil -- 满覆盖句列表（ngram 序，供 CE 选优）
    -- 2026-12-01 Phase 2：原生句作为组句源（环境变量或方案键）
    local native_on = os.getenv("RIME_LLM_NATIVE_SENT") == "1"
            or (cfg and cfg.native_sent == true)
    -- 2026-11-24 用户定案：无上文也要组句——前缀确认此时按"剩余项融合"
    -- 判定（见下方 freq_only），组句侧证据照常需要。
    if cfg.sentence_mode and _G.llm_ngram_group and simp_on and pattern_ok
            and #code >= 3 and code:match("^[a-z]+$") then
        if native_on then
            gen = native_gen(all, seg_start, seg_end)
        else
            gen = ngram_make(env, code, context, prefix_text, seg_start, seg_end)
        end
        if gen then
            -- 2026-11-29 裁剪：只把**满覆盖**的那条置顶显示；裁剪后的
            -- partial 句只供前缀概率（lead / 句末音节数），不冒充满覆盖。
            -- 2026-11-24 真机报障（象/向/想 等整字从候选里消失）：只注入
            -- 显示的那 1 条，其余只供前缀概率。
            local disp = nil
            local fulls = {}
            for _, it in ipairs(gen) do
                local ws = it.words
                local cov, prev = false, 0
                if type(ws) == "table" and #ws > 0 then
                    cov, prev = true, 0
                    for _, w in ipairs(ws) do
                        if type(w.e) ~= "number" or w.e <= prev then
                            cov = false; break
                        end
                        prev = w.e
                    end
                elseif it.cand then
                    -- 原生句：满覆盖看候选 span（words 由 components 略去）
                    local s, e2 = cand_span(it.cand)
                    if s == seg_start and e2 == seg_end then
                        cov, prev = true, #code
                    end
                end
                if cov and prev == #code then
                    fulls[#fulls + 1] = it
                    if not disp then disp = it end
                end
            end
            gen_fulls = fulls
            if disp then
                -- [整句词频归因]（2026-11-26）：显示句的组句词路径登记进
                -- 环形表（text+code 双键；words[].e 为该段码内的字节偏移）。
                local ring = _G.llm_gen_paths
                if ring == nil then ring = {}; _G.llm_gen_paths = ring end
                ring[#ring + 1] = { text = disp.text, code = code,
                                    words = disp.words or {} }
                if #ring > 16 then table.remove(ring, 1) end
                local merged, seen_t = {}, {}
                genset = { [disp.text] = true }
                -- 句子 CE 开启时**保留**同文本引擎候选（CE 可能换选另一句，
                -- 换选后旧句的引擎候选不能跟着消失）——最终按文本去重。
                if not sent_ce_on then seen_t[disp.text] = true end
                merged[1] = disp.cand
                sel_gen = disp
                -- 组句候选 preedit（2026-11-28，只修显示）：组合区音节分隔。
                -- _G.llm_gen_preedit = false / RIME_LLM_GEN_PREEDIT=0 关闭。
                if not native_on and _G.llm_gen_preedit ~= false
                        and os.getenv("RIME_LLM_GEN_PREEDIT") ~= "0"
                        and disp.cand then
                    local pre = reuse_word_preedits(env, code, disp.words,
                                                    seg_start, all)
                    if not pre then pre = gen_preedit(env, code, disp.words) end
                    if pre and pre ~= "" then
                        pcall(function() disp.cand.preedit = pre end)
                    end
                end
                for _, c in ipairs(all) do
                    -- 2026-12-01 Phase 1：已有自研满句注入时丢弃引擎原生
                    -- sentence（grammar 组件启用后 script_translator 会出
                    -- 一条），避免同窗两条满句竞争/重复；模式 2 无注入时保留。
                    if not cand_is_sentence(c) and not seen_t[c.text] then
                        merged[#merged + 1] = c
                    end
                end
                all = merged
            end
        end
    end
    -- 清掉上一轮快照，避免未重排/失败路径的陈旧窗口被 C 误引用。
    _G.llm_last_window = nil
    _G.llm_tier_map = nil        -- 冒烟/排障钩子：本窗前缀简拼层（见下）

    if #all < 2 then
        live("S|" .. os.date("%H:%M:%S") .. "|few_candidates|" ..
             live_esc(code) .. "|-")
        if wid then
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, {}, {},
                           tick, "skip", "few_candidates", false, "")
        end
        for _, c in ipairs(all) do yield(c) end
        return
    end

    -- enabled false → 原样透传，不推理（常开语料也不写 W）
    if not enabled then
        for _, c in ipairs(all) do yield(c) end; return
    end

    if not llm then
        if wid then
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, {}, {},
                           tick, "skip", "model_loading", false, "")
        end
        live("S|" .. os.date("%H:%M:%S") .. "|model_loading|" ..
             live_esc(code) .. "|-")
        for _, c in ipairs(all) do yield(c) end; return
    end

    -- 触发条件：编码串是否匹配 code_pattern（2026-09-30 取代 min/max_code_len 区间）
    -- 全串匹配（同 Rime auto_select_pattern 语义）。优先用 DLL 的 std::regex
    -- （与源码版 boost::regex 同一套 ECMAScript 语法）；DLL 不提供该函数时
    -- 回退 Lua 模式——两种写法对 .{4} / .{4,} / .{3,4} / [abcde]{4} 等价。
    if not pattern_ok then
        live("S|" .. os.date("%H:%M:%S") .. "|pattern|" .. live_esc(code)
             .. "|-")
        for _, c in ipairs(all) do yield(c) end; return
    end

    -- 无上文（2026-11-24 用户定案）：CE 不可算，但**前缀确认照常**——融合分
    -- 按剩余项（β·log1p(eff) + log(uni+1) + CE 偏置）计算，组句 lead 与
    -- 窗口融合序第 1 比较。只在整句模式 + 前缀确认 + 组句都开且组句有结果时
    -- 走这条（其余保持旧行为：跳过，W 记 ctx_empty）。
    -- 组合区已确认前缀 prefix_text 非空 = 已有临时上文 → 不进 freq_only，
    -- 下一键自动回到完整 CE 融合（"选一次 phrase 就有了上文"）。
    -- 2026-12-04 统一上文规则（与源码版同门，A/B RIME_LLM_CTX_UNIFIED=0 回
    -- 旧口径）：空上文/1 字 → C++ ctx_ids_with_prefix 垫「。」锚后照常算 CE
    --（n0 锚定 CE 对不开 CE 净 +19 修21:坏2）——不再 ctx_empty 跳过、不再
    -- freq_only 无 CE 融合，整窗走完整 CE 路径。
    local freq_only = false
    if CTX_UNIFIED then
        -- unified：空上文照常进 CE 路径（恒有「。」锚 ids）
    else
        freq_only = (context == "" and prefix_text == "" and gen ~= nil
                and _G.llm_prefix_confirm)
                -- 统一整句 beam：自带「。，」锚/上文前缀，空上文照常出句；
                -- 其余引擎候选走 freq_only 融合（无 CE）
                or (beam_mode and context == "" and prefix_text == "")
        if context == "" and prefix_text == "" and not freq_only then
            if wid then
                _G.llm_write_w(wid, ctx_src, code, context, engine_top, {}, {},
                               tick, "skip", "ctx_empty", false, "")
            end
            live("S|" .. os.date("%H:%M:%S") .. "|ctx_empty|" ..
                 live_esc(code) .. "|" .. live_esc(ctx_src))
            for _, c in ipairs(all) do yield(c) end; return
        end
    end
    if freq_only then
        live("S|" .. os.date("%H:%M:%S") .. "|freq_only|" ..
             live_esc(code) .. "|" .. live_esc(ctx_src))
    end
    -- ═══ 整句引擎原生直通（2026-12-06 用户定案，与源码版同构）═══
    -- 整句模式取消词频账本（层1 查询）、CE 评分、融合分排序、span 显示序
    -- 重排——LLM 仅 beam 组句 + 自信前缀（上方 beam merge 已完成置顶/短码
    -- 同台合并），其余候选按引擎原序原范围整体透传。真机「卡」主因 = 每键
    -- CE 评分 + 150ms 预算等待 + 融合，一并去除；层1 文本查账词频 boost
    -- （fen/fei/fan 洪水根因）结构性消失。
    -- 回退开关：RIME_LLM_SENT_FUSION=1（或 _G.llm_sent_fusion=true）走旧
    -- 融合管线。字词模式与本分支无关（beam_mode=false 不进此分支）。
    local sent_engine_order = true
    if _G.llm_sent_fusion == true then
        sent_engine_order = false
    else
        local sf = os.getenv("RIME_LLM_SENT_FUSION")
        if sf == "1" then sent_engine_order = false end
    end
    if cfg.sentence_mode and beam_mode and sent_engine_order then
        live("S|" .. os.date("%H:%M:%S") .. "|engine_order|" ..
             live_esc(code) .. "|" .. live_esc(ctx_src))
        -- W 尾字段 v9 类标需要的 comp 集（层1 块里才建，直通分支自建）
        local comp_of = {}
        for _, c in ipairs(all) do
            if cand_is_completion(c) then comp_of[c.text] = true end
        end
        local win20 = {}
        for i, c in ipairs(all) do
            if i > 20 then break end
            win20[i] = c.text
        end
        -- 透传序 = 合并后的 all（置顶形态 = beam 候选在前 + 引擎原序；
        -- 短码同台形态 = 引擎原序 + beam 追加），最终按文本去重保首现。
        local u, out = {}, {}
        for _, c in ipairs(all) do
            if not u[c.text] then
                u[c.text] = true
                out[#out + 1] = c
            end
        end
        -- 层内 beam 排序（2026-12-09 用户令；2026-12-10 扩到全窗口）：
        -- **类型分层仍是第一优先级**——span 降序 → 同 span 精确在联想/补全
        -- 前 → 单字整读在前缀简拼/纠错前；**层间顺序不变**，只在层内把 LLM
        -- beam 到的字词按 rank_words 名次前置，未命中保持引擎原序。收集窗口
        -- 内所有候选（不只满覆盖）都参与；OOV 恒尾、候选 1/2 恒置顶。
        -- 零额外推理：只用 beam 已有的 rank_words 池。
        -- A/B：RIME_LLM_SENT_WORDRANK=0 关（回到纯引擎序）。
        local rw = beam_dbg and beam_dbg.rank_words
        local wrank_on = os.getenv("RIME_LLM_SENT_WORDRANK") ~= "0"
        -- 协议 v10（2026-12-09）：C 行尾 whit/wrank/wtier 证据表（键 = 候选
        -- 对象）与 W flags 用的 wr 标记。
        local w_wordrank = false
        local wtags = {}
        if wrank_on and rw and #rw > 0 then
            local rank = {}
            for i, w in ipairs(rw) do
                rank[w.text .. "\t" .. w.start .. "\t" .. w["end"]] = i
            end
            local pinned, seq = {}, {}
            for _, c in ipairs(out) do
                if beam_texts and beam_texts[c.text] then
                    pinned[#pinned + 1] = c
                else
                    -- OOV 注入词与同层一起排序（2026-12-10：生成侧只留
                    -- 完整全拼词，不再是缩写片段/同音洪水，无需恒尾）
                    seq[#seq + 1] = c
                end
            end
            if #seq > 0 then
                w_wordrank = true
                local syl = syll_chars_table()
                local items = {}
                for i, c in ipairs(seq) do
                    local s, e2 = cand_span(c)
                    local nch = (utf8 and utf8.len and utf8.len(c.text)
                                 or #c.text)
                    -- span（层键）：end - seg_start；无 start/end → 字数
                    local span = nch
                    if s and e2 and s >= seg_start and e2 > s
                            and e2 <= #code + seg_start then
                        span = e2 - seg_start
                    end
                    local r
                    if s and e2 then
                        r = rank[c.text .. "\t" .. (s - seg_start)
                                 .. "\t" .. (e2 - seg_start)]
                    end
                    local tier = 0
                    if syl and nch == 1 and s and e2 then
                        local s0, e0 = s - seg_start, e2 - seg_start
                        if s0 >= 0 and e0 > s0 and e0 <= #code then
                            local _, key = syll_judge(syl, c.text,
                                                      code:sub(s0 + 1, e0))
                            if not key then tier = 1 end
                        end
                    end
                    items[#items + 1] = {
                        i = i, c = c, nch = nch, span = span,
                        comp = cand_is_completion(c) and 1 or 0,
                        tier = tier,
                        hit = r and 1 or 0,
                        rank = r or 0,
                        start = s or 0,
                        s_abs = s,   -- nil 感知绝对起点（FREECE 同起点门）
                        ["end"] = e2 or 0,
                    }
                    wtags[c] = { hit = r and 1 or 0, rank = r or 0,
                                 tier = tier }
                end
                -- LTR 树模型排序（2026-12-13 用户令退役，源码 12.13-4 同构）：
                -- 逐词选择大样本树 vs 手写规则打平（96.54% vs 96.45%）→
                -- 默认关，退回手写分层；62 维模型与特征代码保留。
                -- A/B 重开：_G.llm_sent_ltr=true 或 env RIME_LLM_SENT_LTR=1。
                local ltr_on = (_G.llm_sent_ltr == true)
                    or os.getenv("RIME_LLM_SENT_LTR") == "1"
                local ltr_sc = nil
                _G.llm_ltr_used = false
                if ltr_on and llm and llm.ltr_score then
                    local CE_MAXQ = 32
                    local texts, ce_of = {}, {}
                    for k = 1, #items do
                        if k > CE_MAXQ then break end
                        texts[#texts + 1] = items[k].c.text
                    end
                    if #texts >= 2 then
                        local okc = pcall(llm.score, context, texts)
                        if okc and llm.get_scores then
                            local scm = llm.get_scores()
                            if type(scm) == "table" then
                                for _, t in ipairs(texts) do
                                    local v = scm[t]
                                    if type(v) == "number" and v > -1e9 then
                                        ce_of[t] = -v   -- score = -加权 CE
                                    end
                                end
                            end
                        end
                    end
                    -- CE 分量（2026-12-10，62 维模型）：与上一次 score 的
                    -- 候选对齐；缺分量（NaN/哨兵）→ nil，按 0 处理。
                    local ce3_of = {}
                    if llm.get_ce3 then
                        local ok3, parts = pcall(llm.get_ce3)
                        if ok3 and type(parts) == "table" then ce3_of = parts end
                    end
                    local nt_of, ctxk = {}, 0
                    if llm.tok_count then
                        local okn, nt = pcall(llm.tok_count, texts)
                        if okn and type(nt) == "table" then nt_of = nt end
                        local okc2, ct = pcall(llm.tok_count, { context })
                        if okc2 and type(ct) == "table" then
                            ctxk = ct[context] or 0
                        end
                    end
                    local spans, ces = {}, {}
                    for k, x in ipairs(items) do spans[k] = x.span end
                    local maxspan = 0
                    for _, sv in ipairs(spans) do
                        if sv > maxspan then maxspan = sv end
                    end
                    local n = #items
                    for k, x in ipairs(items) do
                        local t = x.c.text
                        x.cov = ce_of[t] and 1 or 0
                        x.ce = x.cov == 1 and ce_of[t] or 0
                        if x.cov == 1 then ces[#ces + 1] = x.ce end
                    end
                    table.sort(ces)
                    local ce_min = ces[1] or 0
                    local ce_sec = ces[2] or ce_min
                    -- 用户词频（词级聚合口径，源码 uf_eff/uf_uni 同式）
                    local uf_eff, uf_uni, uf_hit = {}, {}, {}
                    for k, x in ipairs(items) do
                        local t = x.c.text
                        local eff, uni = 0, 0
                        if _G.user_freq_eff then
                            local oke, v = pcall(_G.user_freq_eff, t, "")
                            if oke and type(v) == "number" then eff = v end
                        end
                        if _G.user_unigram_term then
                            local oku, v = pcall(_G.user_unigram_term, t, "")
                            if oku and type(v) == "number" then uni = v end
                        end
                        uf_eff[k] = math.log(1 + eff)
                        uf_uni[k] = uni   -- 已是 log(1+cum)
                        uf_hit[k] = (eff > 0 or uni > 0) and 1 or 0
                    end
                    local ufmax, uf2 = 0, 0
                    for k = 1, n do
                        if uf_eff[k] > ufmax then ufmax = uf_eff[k] end
                    end
                    for k = 1, n do
                        if uf_eff[k] < ufmax and uf_eff[k] > uf2 then
                            uf2 = uf_eff[k]
                        end
                    end
                    local ceord = {}
                    for k = 1, n do ceord[k] = k end
                    table.sort(ceord, function(a, b)
                        if items[a].cov ~= items[b].cov then
                            return items[a].cov > items[b].cov
                        end
                        if items[a].cov == 1 and items[a].ce ~= items[b].ce then
                            return items[a].ce < items[b].ce
                        end
                        return a < b
                    end)
                    local ce_rank = {}
                    for r, k in ipairs(ceord) do ce_rank[k] = r - 1 end
                    local TYPE_ID = { phrase = 0, completion = 1, sentence = 2,
                                      simplified = 3, uniquified = 4,
                                      llm_oov = 5 }
                    local f_sp = beam_dbg and beam_dbg.sp
                    local f_p1 = (type(f_sp) == "table" and f_sp[1])
                                 or (beam_dbg and beam_dbg.pfull) or 0
                    local f_p2 = (type(f_sp) == "table" and f_sp[2]) or 0
                    local f_pfull = (beam_dbg and beam_dbg.pfull) or 0
                    local f_fc = (beam_dbg and beam_dbg.fc) and 1 or 0
                    local f_pend = (beam_dbg and beam_dbg.pend) or 0
                    local f_top = (beam_dbg and beam_dbg.text) or ""
                    -- 句子前缀质量族（2026-12-10，源码 p_t/cnt_t/... 同口径）
                    local sents = (beam_dbg
                                   and type(beam_dbg.sent_texts) == "table")
                                  and beam_dbg.sent_texts or {}
                    local n_gen = #sents
                    local ulen = (utf8 and utf8.len) or
                                 function(s) return #s end
                    local f_top_len = ulen(f_top)
                    local p_t, cnt_t, best_len = {}, {}, {}
                    for k, x in ipairs(items) do
                        local t = x.c.text
                        local pt, ct, bl = 0, 0, 0
                        for si = 1, n_gen do
                            local st = sents[si] or ""
                            if #st >= #t and st:sub(1, #t) == t then
                                pt = pt + (tonumber(f_sp and f_sp[si]) or 0)
                                ct = ct + 1
                                local sl = ulen(st)
                                if sl > bl then bl = sl end
                            end
                        end
                        p_t[k], cnt_t[k], best_len[k] = pt, ct, bl
                    end
                    local max_sent_len = 0
                    for si = 1, n_gen do
                        local sl = ulen(sents[si] or "")
                        if sl > max_sent_len then max_sent_len = sl end
                    end
                    local p_tot, p_max, max_tlen = 0, 0, 0
                    for k = 1, n do
                        p_tot = p_tot + p_t[k]
                        if p_t[k] > p_max then p_max = p_t[k] end
                        if items[k].nch > max_tlen then
                            max_tlen = items[k].nch
                        end
                    end
                    local p_ent = 0
                    if p_tot > 0 then
                        for k = 1, n do
                            local q = p_t[k] / p_tot
                            if q > 0 then p_ent = p_ent - q * math.log(q) end
                        end
                    end
                    -- beam share（rank_words 的 share；绝对 start/end 键）
                    local share_of, wsp_max, wsp_sec = {}, 0, 0
                    if beam_dbg and type(beam_dbg.rank_words) == "table" then
                        for _, w in ipairs(beam_dbg.rank_words) do
                            if w.text then
                                share_of[w.text .. "\t" .. w.start .. "\t"
                                          .. w["end"]] =
                                    tonumber(w.share) or 0
                            end
                        end
                    end
                    for k = 1, n do
                        local x = items[k]
                        local v = share_of[x.c.text .. "\t" .. (x.start or 0)
                                           .. "\t" .. (x["end"] or 0)] or 0
                        if v > wsp_max then
                            wsp_sec, wsp_max = wsp_max, v
                        elseif v > wsp_sec then
                            wsp_sec = v
                        end
                    end
                    local rows = {}
                    for k, x in ipairs(items) do
                        local t = x.c.text
                        local tlen = x.nch
                        local ntok = nt_of[t] or 0
                        local brank = (x.rank and x.rank > 0) and (x.rank - 1) or 0
                        local sgt, seqn = 0, 0
                        for _, sv in ipairs(spans) do
                            if sv > x.span then sgt = sgt + 1 end
                            if sv == x.span then seqn = seqn + 1 end
                        end
                        local ugap
                        if uf_eff[k] == ufmax then
                            ugap = uf_eff[k] - uf2
                        else
                            ugap = uf_eff[k] - ufmax
                        end
                        -- 扩展 26 维（2026-12-10 62 维模型）：CE 分量 /
                        -- 句子前缀质量族 / beam share（列序与源码 xe 一致）
                        local parts = ce3_of[t]
                        local ce1v = (parts and tonumber(parts[1])) or 0
                        local ce2v = (parts and tonumber(parts[2])) or 0
                        local ce3v = (parts and tonumber(parts[3])) or 0
                        local ce_tail = math.max(0, ntok - 3)
                        local ce_per_tok = (x.cov == 1 and ntok > 0)
                            and (x.ce / ntok) or 0
                        local ce_per_char = (x.cov == 1 and tlen > 0)
                            and (x.ce / tlen) or 0
                        local chars_per_tok = (ntok > 0) and (tlen / ntok) or 0
                        local ce_src = (x.cov == 1) and 1 or 0
                        local cnt_ratio = (n_gen > 0) and (cnt_t[k] / n_gen) or 0
                        local p_rank, n_longer, p_max_longer = 0, 0, 0
                        for j = 1, n do
                            if p_t[j] > p_t[k] then p_rank = p_rank + 1 end
                            if items[j].nch > tlen then
                                n_longer = n_longer + 1
                                if p_t[j] > p_max_longer then
                                    p_max_longer = p_t[j]
                                end
                            end
                        end
                        local p_share = (p_tot > 0) and (p_t[k] / p_tot) or 0
                        local p_norm = (p_t[k] > 0)
                            and (p_t[k] ^ (1 / math.max(tlen, 1))) or 0
                        local p_argmax =
                            (p_max > 0 and p_t[k] >= p_max - 1e-15) and 1 or 0
                        local bl = (best_len[k] > 0) and best_len[k]
                                   or max_sent_len
                        local srem = math.max(0, bl - tlen)
                        local tl_ratio = (max_tlen > 0)
                            and (tlen / max_tlen) or 0
                        local t_chars_cov = tlen / math.max(x.span, 1)
                        local is_prefix_top = (f_top ~= "" and #t < #f_top
                            and f_top:sub(1, #t) == t) and 1 or 0
                        local pcover = (f_top_len > 0)
                            and (tlen / f_top_len) or 0
                        local wshare = share_of[t .. "\t" .. (x.start or 0)
                                               .. "\t"
                                               .. (x["end"] or 0)] or 0
                        local wshare_gap = wshare -
                            ((wshare == wsp_max) and wsp_sec or wsp_max)
                        rows[k] = {
                            x.span, tlen, ntok,
                            (tlen == 1) and 1 or 0, (tlen >= 2) and 1 or 0,
                            TYPE_ID[x.c.type] or 6,
                            x.comp, x.tier, x.hit, brank,
                            math.min(brank, 32),
                            x.cov, x.ce, (x.cov == 1) and 0 or 1,
                            (t == f_top) and 1 or 0,
                            x.start or 0, seg_start, sgt, maxspan - x.span,
                            sgt, seqn, n, ce_rank[k],
                            (x.cov == 1) and (x.ce - ce_min) or 0,
                            (x.cov == 1) and math.abs(x.ce - ce_sec) or 0,
                            uf_eff[k], uf_uni[k], uf_hit[k], ugap,
                            f_p1, f_p2, f_pfull, f_fc, f_pend, seg_start, ctxk,
                            -- 扩展 26 维（CE 8 + SENT 16 + SHARE 2）
                            ce1v, ce2v, ce3v, ce_tail, ce_per_tok,
                            ce_per_char, chars_per_tok, ce_src,
                            p_t[k], cnt_ratio, n_gen, p_rank, p_share, p_ent,
                            p_norm, n_longer, p_max_longer,
                            p_max_longer - p_t[k],
                            p_argmax, srem, tl_ratio, t_chars_cov,
                            is_prefix_top, pcover, wshare, wshare_gap
                        }
                    end
                    local oks, scv = pcall(llm.ltr_score, rows)
                    if oks and type(scv) == "table" and #scv == #items then
                        ltr_sc = scv
                    end
                end
                if ltr_sc then
                    _G.llm_ltr_used = true
                    -- 模型分数降序（同分保原输入序）；置顶候选仍在最前
                    local idx = {}
                    for k = 1, #items do idx[k] = k end
                    table.sort(idx, function(a, b)
                        if ltr_sc[a] ~= ltr_sc[b] then
                            return ltr_sc[a] > ltr_sc[b]
                        end
                        return a < b
                    end)
                    local ord = {}
                    for _, x in ipairs(pinned) do ord[#ord + 1] = x end
                    for _, k in ipairs(idx) do ord[#ord + 1] = items[k].c end
                    out = ord
                else
                    -- 层间顺序不变：span 降序 → 精确在联想前 → 单字整读层在前。
                    -- 层内（2026-12-10 方案 A，源码 12.13-4 生效链同构）：
                    -- istop（beam 首选恒层内第一）→ cov（CE 证据）降序 →
                    -- 加权 CE 升序 → beam 命中名次（未覆盖者无证据不前移）。
                    -- CE 证据 = 一次同步评分（≤CE_MAXQ=32 行）：beam 路径
                    -- 前缀候选 C++ 走免费行（g_last_beam_paths），其余批
                    -- decode。CESTEPS 门（源码同构）：2=只收 2-token；
                    -- 3/4=收全部 2+ token；单 token CE1 不设门。
                    -- 已知偏差：源码单 token CE1 取 ctx 根行恒零成本，
                    -- 插件经批 decode（多数单 token 已是路径前缀走免费行）。
                    local top_text = (beam_dbg and beam_dbg.text) or ""
                    local freece_on = os.getenv("RIME_LLM_SENT_FREECE") ~= "0"
                    local ce_steps =
                        tonumber(os.getenv("RIME_LLM_SENT_CESTEPS") or "3") or 3
                    if ce_steps < 0 then ce_steps = 0
                    elseif ce_steps > 4 then ce_steps = 4 end
                    local ce_maxq =
                        tonumber(os.getenv("RIME_LLM_SENT_CE_MAXQ") or "32")
                        or 32
                    if ce_maxq < 0 then ce_maxq = 0 end
                    if freece_on and llm and llm.score and #items > 0 then
                        local texts, tset = {}, {}
                        for _, x in ipairs(items) do
                            local t = x.c.text
                            if t and t ~= "" and x.s_abs == seg_start
                                    and not tset[t] and #texts < ce_maxq then
                                -- 读音支持门（2026-12-14 用户令，源码同构）：
                                -- beam 读音表读不出这个音 → 不发 CE 证据。
                                -- 引擎 dict 的 0% 权重多余读音（luna 还 xuan）
                                -- 在 beam 表里没有边，CE1 只反映字频 → 层内
                                -- CE 升序会把 还 顶到 xuan 第 2（实测）。
                                -- 桥缺失 / 表里无该文本 → 放行（旧行为）。
                                local lex_ok = true
                                if llm.supports_reading and x["end"]
                                        and x["end"] > x.s_abs then
                                    local sl = code:sub(x.s_abs - seg_start + 1,
                                                        x["end"] - seg_start)
                                    local okr, sr =
                                        pcall(llm.supports_reading, t, sl)
                                    if okr and sr == false then lex_ok = false end
                                end
                                if lex_ok then
                                    tset[t] = true
                                    texts[#texts + 1] = t
                                end
                            end
                        end
                        if ce_steps >= 2 and #texts > 0 and llm.tok_count then
                            local okn, nt = pcall(llm.tok_count, texts)
                            if okn and type(nt) == "table" then
                                local keep = {}
                                for ci, t in ipairs(texts) do
                                    local nk = tonumber(nt[ci]) or 1
                                    -- byte 后备不算 CE 证据（2026-12-14 用户
                                    -- 令，源码同构）：token 数 > 字数 = 候选
                                    -- 含词表外字（逐字节 3 token），字节续加
                                    -- 权 CE 系统性偏低（实测 luna kuan：髖寛
                                    -- 窾梡 9.32 < 宽 11.23）→ CE 升序键会把
                                    -- 生僻字顶到常用字前。词表外字无证据。
                                    local nch = utf8 and utf8.len(t) or nil
                                    if nch and nk <= nch
                                            and (nk == 1
                                                 or (ce_steps >= 3 and nk >= 2)
                                                 or (ce_steps == 2 and nk == 2)) then
                                        keep[#keep + 1] = t
                                    end
                                end
                                texts = keep
                            end
                        end
                        if #texts > 0 then
                            local okc = pcall(llm.score, context, texts)
                            if okc and llm.get_scores then
                                local okg, scm = pcall(llm.get_scores)
                                if okg and type(scm) == "table" then
                                    for _, x in ipairs(items) do
                                        local v = scm[x.c.text]
                                        if type(v) == "number"
                                                and v > -1e9 then
                                            x.cov = 1
                                            x.cev = -v   -- score = -加权 CE
                                        end
                                    end
                                end
                            end
                        end
                    end
                    table.sort(items, function(a, b)
                        if a.span ~= b.span then return a.span > b.span end
                        if a.comp ~= b.comp then return a.comp < b.comp end
                        if a.nch == 1 and b.nch == 1 and a.tier ~= b.tier then
                            return a.tier < b.tier
                        end
                        -- 2026-12-14 用户令（多字候选之间不再让 beam 首选句优先）：
                        -- istop 只是「窄束早期剪枝后的第一名」，真词可能在前段就
                        -- 被剪掉 → 多字候选一律按证据分（cov → 加权 CE → beam
                        -- 名次）比较。**单字之间保留**：单字输入时组句 = 该字，
                        -- istop 等价于 beam 侧闭合标点先验（字频代理），去掉会
                        -- 退回纯 CE1 的「句首字」偏置（fu 福→弗）。保留为调试
                        -- 标签 `*`。
                        if a.nch == 1 and b.nch == 1 then
                            local ai = (top_text ~= "" and a.c.text == top_text)
                                       and 1 or 0
                            local bi = (top_text ~= "" and b.c.text == top_text)
                                       and 1 or 0
                            if ai ~= bi then return ai > bi end
                        end
                        local ac = (a.cov == 1) and 1 or 0
                        local bc = (b.cov == 1) and 1 or 0
                        if ac ~= bc then return ac > bc end
                        if ac == 1 and bc == 1 and a.cev ~= b.cev then
                            return a.cev < b.cev
                        end
                        -- 2026-12-14 用户令（第三批）：去掉 beam 词表名次键
                        -- （hit/rank）——都是 cov=0 = 没有证据，此时排序不重
                        -- 要，引擎原序本身合理；用窄束剪枝幸存者的名次去排
                        -- 等于把「beam 没走到」误读成「差」。hit/rank 仍照常
                        -- 计算（协议 C 行尾 / 诊断），只是不参与排序。
                        return a.i < b.i
                    end)
                    -- 调试模式候选 comment（2026-12-14 用户令，源码 ③ 同构）：
                    -- 类型（层 = 排序第一优先级键）+ 分数分解（CE / CE 偏置 /
                    -- 衰减词频 / 累计词频）。只在 debug_fusion 开时写；
                    -- librime-lua 的 Candidate comment 是否可写由运行时 pcall
                    -- 探测——不可写时静默跳过（诊断仍可走控制台 D 行）。
                    if cfg.debug_fusion then
                        local fe2, bt2 = _G.user_freq_eff, _G.user_unigram_term
                        for _, x in ipairs(items) do
                            local t = x.c.text
                            local ltag = string.format("L%d%s%s%s", x.span,
                                (x.comp == 1) and "c" or "",
                                (x.tier == 1) and "p" or "",
                                (t == top_text and top_text ~= "") and "*" or "")
                            local qcode = cand_query_code(x.c, code, seg_start)
                            local f = FREQ_BETA * math.log(
                                1 + ((fe2 and fe2(t, qcode)) or 0))
                            local u = (bt2 and bt2(t, qcode)) or 0
                            local ce = (x.cov == 1)
                                and string.format("%.2f", x.cev) or "-"
                            local cm = string.format(
                                "%s CE%s b%+.2f f%+.2f u%+.2f", ltag, ce, 0.0,
                                f, u)
                            pcall(function() x.c.comment = cm end)
                        end
                    end
                    local ord = {}
                    for _, x in ipairs(pinned) do ord[#ord + 1] = x end
                    for _, x in ipairs(items) do ord[#ord + 1] = x.c end
                    out = ord
                end
            end
        end
        -- 67890 菜单过滤（2026-12-13 用户定案，源码版同构，RIME_LLM_PKEYS=0
        -- 可关）：文本恰为首选句前 6-10 字的候选从菜单剔除——数字键可达，
        -- 省一个候选位、后续名次前移、培养 6-0 习惯。首句自身（文本 == top）
        -- 不动；全码句子候选不受影响（6-10 字文本不可能同时覆盖全码）。
        do
            local t0 = (beam_ok and beam_dbg and beam_dbg.text) or ""
            if #t0 > 0 and os.getenv("RIME_LLM_PKEYS") ~= "0" then
                local keep = {}
                for _, c in ipairs(out) do
                    local drop = false
                    local t = c.text or ""
                    if t ~= "" and t ~= t0 and #t < #t0
                            and t0:sub(1, #t) == t then
                        local nch = pkeys_nchars(t)
                        drop = nch >= 6 and nch <= 10
                    end
                    if not drop then keep[#keep + 1] = c end
                end
                out = keep
            end
        end
        -- 常开语料 W ok：window/final = 透传序前 20；flags=nofreq（研究侧
        -- 剔 CE 算术，与源码版同款）；协议 v10 追加 wr（层内 beam 排序跑
        -- 了）/ uf（beam 用户词频在首选路径有命中）/ rb（本键反引号全量
        -- 重算 beam8，2026-12-13）。
        local wflags = "nofreq"
        if w_wordrank then wflags = wflags .. ",wr" end
        if beam_dbg and type(beam_dbg.uf_hits) == "table"
                and #beam_dbg.uf_hits > 0 then
            wflags = wflags .. ",uf"
        end
        if rebeam_used then wflags = wflags .. ",rb" end
        if rebeam_corr then wflags = wflags .. ",rbc" end
        if wid then
            local fin20 = texts_of(out, 20)
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, win20,
                           fin20, tick, "ok", "", false, wflags,
                           comp_positions(win20, comp_of) .. ";" ..
                           comp_positions(fin20, comp_of))
        end
        -- 调试可观测性（2026-12-07 用户报障修复）：直通分支在此 return，
        -- 而 L/C 发送全在下面的层1 块里 → 整句模式调试窗口此前永远空白
        -- （只剩 S|engine_order 行）。这里按直通语义补发同构 L 头 + B 摘要
        -- + C 候选行：未计算的项一律空串（查看器显示「—」，不显
        -- 「0.0 = 14·log1p(0)」这种没算过的公式假象）。B 行与源码版同构，
        -- 旧查看器 switch 无 B 分支 → 天然忽略。
        if cfg.debug_fusion then
            local eng_rank, seen_e = {}, {}
            for i, c in ipairs(all) do
                if not seen_e[c.text] then
                    seen_e[c.text] = true
                    eng_rank[c.text] = i
                end
            end
            live(string.format("L|%s|%s|%s|%s|%s|%s|%.0f|%s|%d|%s|%s",
                os.date("%H:%M:%S"), live_esc(code), "-",
                live_esc(ctx_src), live_esc(context),
                tostring(_G.user_freq_tick or 0), 0, "1", #out, "0", ""))
            if beam_dbg then
                -- 协议 v10（2026-12-09）：B 尾追用户词频状态（与源码版同构）
                -- uf_on|uf_tick|uf_hits|uf_bonus|rank_n
                local ufh = type(beam_dbg.uf_hits) == "table"
                            and beam_dbg.uf_hits or {}
                local ufb = 0
                for _, h in ipairs(ufh) do
                    ufb = ufb + (tonumber(h.bonus) or 0)
                end
                local rn = type(beam_dbg.rank_words) == "table"
                           and #beam_dbg.rank_words or 0
                live(table.concat({
                    "B", os.date("%H:%M:%S"), live_esc(code),
                    live_esc(beam_dbg.text or ""),
                    (type(beam_dbg.pfull) == "number")
                        and string.format("%.4f", beam_dbg.pfull) or "",
                    beam_dbg.fc and "1" or "0",
                    live_esc(type(beam_dbg.prefix) == "string"
                             and beam_dbg.prefix or ""),
                    tostring(beam_dbg.pend or 0),
                    beam_dbg.uf_on and "1" or "0",
                    tostring(beam_dbg.uf_tick or 0),
                    tostring(#ufh),
                    string.format("%.2f", ufb),
                    tostring(rn)
                }, "|"))
                -- U 行：首选路径用户词频命中词（i|word|slice|eff|bonus）
                for i, h in ipairs(ufh) do
                    if i > 8 then break end
                    local hs = tonumber(h.start) or 0
                    local he = tonumber(h["end"]) or 0
                    live(table.concat({
                        "U", os.date("%H:%M:%S"), live_esc(code), tostring(i),
                        live_esc(h.text or ""),
                        live_esc(code:sub(hs + 1, he)),
                        string.format("%.1f", tonumber(h.eff) or 0),
                        string.format("%.2f", tonumber(h.bonus) or 0)
                    }, "|"))
                end
            end
            local emitted = 0
            for i, c in ipairs(out) do
                if emitted >= 20 then break end
                emitted = emitted + 1
                local s, e2 = cand_span(c)
                local full = (s == seg_start and e2 == seg_end
                              and not cand_is_sentence(c)) and "1" or "0"
                local tg = wtags[c]
                live(table.concat({
                    "C", tostring(eng_rank[c.text] or 0), live_esc(c.text),
                    "", "", "", "", "", full, "0", tostring(i), "1",
                    "", "", "", "", "", "0", "0", "",
                    "", "",
                    live_esc(c.type or ""),
                    tg and tostring(tg.hit) or "0",
                    tg and tostring(tg.rank) or "0",
                    tg and tostring(tg.tier) or ""
                }, "|"))
            end
        end
        for _, c in ipairs(out) do yield(c) end
        return
    end
    -- ═══ 层1: 全体候选 用户词频打分重排（v3 两层重排, 2026-11-07 定案）═══
    -- 全体候选 S1 = FREQ_BETA·log1p(eff) + 累计 Unigram 项, 稳定降序（同分保引擎序）,
    -- 按 CE 预算选评分集（层2 三项融合重排）, 其余按层1 序透传。
    -- 目标在层1 前 k 外 → 必然不在首位（评测 sweep_2layer 同语义, 全窗参评）。
    -- 文件序无关性: 引擎调频与否仅影响冷词同分打破（目标卷入 ≤0.05pp 窗,
    -- 实测见研究库 §三十三·附 6）。
    local layer1 = {}
    local s1_of = {}
    local comp_of = {}   -- [text] = true 联想候选（W 行 v9 类标，2026-11-27）
    do
        -- 词码对记账（2026-11-13 用户定案）: eff/uni 查询键 = (候选, 当前
        -- 窗码)——多音词属不同词条, 每个码对只看自己的历史（wiki 59,681
        -- 窗: 分键全面更优 −0.34~−0.73pp 随龄扩大）。2026-11-22 整句模式:
        -- 窗码 = 活动段切片 code（多段续打正确；单段 == 全串不变）。
        -- 2026-11-27: 窗码进一步切片到**候选自身覆盖段**（cand_query_code）
        -- ——与账本存储键 (词, 词段码) 同构，整句模式命中恢复（0.2–1.4%
        -- → 7–12% 量级）；miss 再走词级聚合回退（llm_processor word_agg）。
        local fe, bt = _G.user_freq_eff, _G.user_unigram_term
        for i, c in ipairs(all) do
            local qcode = cand_query_code(c, code, seg_start)
            local n = fe and fe(c.text, qcode) or 0
            local s = FREQ_BETA * math.log(1 + n)
            if bt then s = s + bt(c.text, qcode) end
            layer1[i] = { c = c, s = s, idx = i }
            s1_of[c.text] = s
            if cand_is_completion(c) then comp_of[c.text] = true end
        end
        table.sort(layer1, function(a, b)
            if a.s ~= b.s then return a.s > b.s end
            return a.idx < b.idx   -- 稳定: 同分保引擎序
        end)
    end
    -- CE 偏置表（有符号；2026-11-26 起正负都照加）：不参与窗口
    -- 准入，仅融合时叠加（评分窗内生效）。分数表在窗口准入前读一次，
    -- 本窗融合复用同一份。
    local cbtbl = ce_bias_table()
    local cands = {}
    local l1win = {}
    local qcodes = {}   -- [text] = span 切片查询码（挂账回填 eff/uni 键，2026-11-27）
    local win_seen = {}
    -- 整句模式准入（2026-11-22 定案取代 two_code_sentence 满长规则）：候选
    -- 覆盖整个活动段（FM）才进窗——"音节数一致"由引擎 lattice 保证；部分
    -- 覆盖候选不进窗、不算 CE。FM 判定三级兜底（见 cand_span 注释）：候选
    -- 无 start/_end 时回退旧长度规则 词长==⌊码长/2⌋（两码方案保真）。
    local sent_on = cfg.sentence_mode
    local fm_set = nil     -- 候选对象 → FM 布尔（sent_on 时有效）
    if sent_on then
        local span_ok = true
        fm_set = {}
        for _, c in ipairs(all) do
            local s, e = cand_span(c)
            if not s then span_ok = false; break end
            fm_set[c] = (s == seg_start and e == seg_end)
        end
        if not span_ok then
            local elen = math.floor(#code / 2)
            fm_set = nil    -- span 不可用：回退旧长度规则（码 <2 = 不重排）
            if elen >= 1 then
                fm_set = {}
                for _, c in ipairs(all) do
                    fm_set[c] = (utf8.len(c.text or "") or 0) == elen
                end
            end
        end
    end
    local function is_fm(c)
        if not sent_on then return true end   -- 关闭态：不区分（混合语义）
        if fm_set then return fm_set[c] == true end
        return false
    end
    -- 2026-12-03 用户定案：准入 = 层1 序前 ce_cands **+ 所有「CE 免费」候选**：
    --   * 1 token → CE1 来自 ctx 行；
    --   * 多 token → 所需前缀行（长度 1..min(3,ntok−1)）全部落在前 N 候选
    --     已 decode 的行集合里；
    --   免费候选同样进窗参与 CE/融合/排序，不多 decode 一行。与源码版同构。
    -- 2026-12-10 用户令：字词固定 20 行/步（CE2+CE3 两步），退出配置面。
    local ncands = 20
    local pool = {}
    for _, e in ipairs(layer1) do
        if not (genset and genset[e.c.text]) then
            pool[#pool + 1] = e
        end
    end
    local tids = nil
    if llm and llm.tok_ids then
        local texts = {}
        for i, e in ipairs(pool) do texts[i] = e.c.text end
        local ok, r = pcall(llm.tok_ids, texts)
        if ok and type(r) == "table" then tids = r end
    end
    local function prefkey(ids, d)
        local k = {}
        for i = 1, d do k[i] = tostring(ids[i]) end
        return table.concat(k, ",")
    end
    local rows = {}
    local win_sel = {}
    local nsel = 0
    for _, e in ipairs(pool) do
        if nsel >= ncands then break end
        local t = e.c.text
        if not win_seen[t] then
            win_sel[t] = true
            nsel = nsel + 1
            local ids = tids and tids[t]
            if ids and #ids > 1 then
                for d = 1, math.min(3, #ids - 1) do
                    rows[prefkey(ids, d)] = true
                end
            end
        end
    end
    for _, e in ipairs(pool) do
        local t = e.c.text
        if not win_seen[t] and not win_sel[t] then
            local ids = tids and tids[t]
            local free = false
            if ids then
                if #ids <= 1 then
                    free = true
                else
                    free = true
                    for d = 1, math.min(3, #ids - 1) do
                        if not rows[prefkey(ids, d)] then
                            free = false
                            break
                        end
                    end
                end
            elseif not (llm and llm.tok_ids) then
                -- 旧 DLL（无 tok_ids）：只把单字当免费，保守回退
                free = ((utf8.len(t) or #t) <= 1)
            end
            if free then win_sel[t] = true end
        end
    end
    -- 引擎序保底（2026-12-05 层1 衰减实证后加，源码版同款）：引擎首位非
    -- sentence/completion 候选必进评分窗。层1 eff 400s 时间常数 35 分钟衰到
    -- ≈0（真机实测 我 eff1.9@11:51 → ≈0@16:12），s1 序会让新提交的错词把
    -- 久未打的高频词挤出前 N——免费通道只救 1-token 候选，多 token 首选
    -- 仍会沉尾。排序交给 CE（保底只保证 CE 看得到它）。
    do
        local top0 = engine_top and engine_top[1]
        if top0 and top0 ~= "" then
            for _, e in ipairs(pool) do
                local t = e.c.text
                if t == top0 then
                    local ty = e.c.type
                    if not cand_is_sentence(e.c)
                        and not cand_is_completion(e.c)
                        and not win_sel[t] then
                        win_sel[t] = true
                    end
                    break
                end
            end
        end
    end
    for _, e in ipairs(pool) do
        local t = e.c.text
        if win_sel[t] and not win_seen[t] then
            win_seen[t] = true
            cands[#cands + 1] = t
            l1win[#l1win + 1] = t
            qcodes[t] = cand_query_code(e.c, code, seg_start)
        end
    end
    -- 字-音节 CE 偏置（T1 = log P(读音|字)）：本窗准入候选一次算好，融合与
    -- 挂账回填共用（挂账时已丢候选对象，只剩文本 → 必须在此预存）。
    local share_map = nil
    do
        local stbl = ce_share_table()
        if stbl then
            for _, e in ipairs(pool) do
                local d = ce_share_delta(stbl, e.c, code, seg_start)
                if d ~= 0 then
                    if not share_map then share_map = {} end
                    share_map[e.c.text] = d
                end
            end
        end
    end
    -- 整读层（2026-11-26 用户定案①）：单字候选 span 不是该字的完整读音
    -- （全拼完成匹配 / 双拼简码 / 纠错）→ tier 1，显示序沉到整读之后。
    -- **只影响显示序**：融合分、CE 准入、预算、前缀判定一律不动。
    -- 只在整句模式建（字词模式没有「先长后短」单字块；pdsp 单字是音+形，
    -- tier 恒 0，建了也是白算）。无 syll_chars 表 / A/B 关 → nil = 不分层。
    local tier_map = nil
    do
        local syl = sent_on and syll_chars_table() or nil
        if syl then
            for _, e in ipairs(pool) do
                local t = e.c.text
                if (utf8 and utf8.len and utf8.len(t) or #t) == 1 then
                    local s, en = cand_span(e.c)
                    if s and en and en > s then
                        local s0 = s - (seg_start or 0)
                        local e0 = en - (seg_start or 0)
                        if s0 >= 0 and e0 <= #code and e0 > s0 then
                            -- tier 1 ⟺ 表里查不到键：span 只是某读音的**严格
                            -- 前缀**（完成匹配）或干脆无读音关系（纠错）——
                            -- 双拼「音+形」拿到前缀键 = 音完整 = tier 0。
                            local _, key = syll_judge(syl, t,
                                                      code:sub(s0 + 1, e0))
                            if not key then
                                if not tier_map then tier_map = {} end
                                tier_map[t] = 1
                            end
                        end
                    end
                end
            end
        end
        _G.llm_tier_map = tier_map   -- 冒烟/排障钩子：{ 前缀简拼字 = 1 }
    end
    local w_written = false
    -- 评分结果缓存已删除（2026-11-11 用户定案）：同 (上文+编码) 的复用在
    -- 生产里命中率极低（每个新词的上文都变），却要维护一整套失效逻辑（编辑键清
    -- 缓存/候选集变化重放），删掉以简化。每次触发都是真实推理。
    -- 满覆盖准入后窗不足 2 个（不足即空着的极端形态）：无重排意义、整窗跳过
    -- 评分（与源码版一致显式发 S 事件，避免静默零输出）——ok 保持 nil，
    -- 下游走层1 序展示。skip 名沿用 full_len_lt2（语料解析兼容）。
    if sent_on and #cands < 2 then
        live("S|" .. os.date("%H:%M:%S") .. "|full_len_lt2|" ..
             live_esc(code) .. "|" .. live_esc(ctx_src))
        if wid then
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, l1win,
                           {}, tick, "skip", "full_len_lt2", false, "")
            w_written = true
        end
        cands = {}
    end
    -- ═══ 评分（2026-11-22 异步基建重构：snap 快照中心）═══
    -- snap = 评分快照 {cands, scores, ce3, segs, prep, ctx_used, ev_ms}，四路
    -- 来源：①缓存命中（同指纹重复 query，0 LLM）②整句模式异步投递（不等待
    -- → 层1 序 + 挂账，评分结果由后续 query 收割回填）③字词模式 submit+wait
    -- （immediate 跳过去抖 + 250ms 上限——与既有同步评分等价的延迟面，当前
    -- 词重排零回归）④旧 DLL 回退（无 async_* 接口时同步 llm.score 原路径）。
    -- 融合块统一从 snap 读 CE 三分量/段显/ctx_used/prep。
    local ok, result, scores
    local snap = nil
    local ev_ms = 0   -- 本轮评分耗时（实时调试 L 行用；异步路径 = 纯评分耗时）
    local sent_pending = false   -- 整句模式已投递挂账（本轮层1 序输出）
    local prep_flag = "0"
    if #cands >= 2 and not freq_only then
        -- 提交清单 = 评分窗（≤max_candidates）。组句候选**不进评分**（2026-11-24
        -- 定案：phrase-only——组句只提供文本与"自信前缀"概率，位次证据来自
        -- 窗口融合序；句子本身不再参与 CE，显示 = ngram 序首选 1 条）。
        local submit = {}
        for _, t in ipairs(cands) do submit[#submit + 1] = t end
        local fp = make_fp(context, submit, nil, prefix_text)
        snap = res_cache[fp]
        if snap and not scores_usable(snap.scores) then snap = nil end
        if not snap and llm.async_submit then
            -- 评测立即开跑（两模式都不走去抖）：短预算等待后再决定
            -- 是否挂账——整句模式此前"投递即走"，当前键只能显示层1 序，
            -- 快照只在同指纹重查时才用上；真机实测连续整句打字 LLM 结果
            -- 从未上屏（2026-11-23 修）。
            local okp, fp_r = pcall(llm.async_submit, context, submit,
                                    true, {}, prefix_text,
                                    (sent_ce_on and gen_fulls
                                     and #gen_fulls >= 2) and
                                    (function()
                                        local t = {}
                                        -- 固定 3 句（2026-12-01 用户定案）：4 音节
                                        -- 以下不启动 ngram 组句，旧「短码 5 句」
                                        -- 窗口极短；3 句也可能 ~80ms，统一 3 句。
                                        local cap = 3
                                        for i = 1, math.min(#gen_fulls, cap) do
                                            t[i] = gen_fulls[i].text
                                        end
                                        return t
                                    end)() or nil)
            if okp and fp_r then
                if sent_on then
                    -- 整句模式：短预算同步等待（SENTENCE_WAIT_MS）。正常
                    -- 打分在预算内完成 → 当前键就用 LLM 序（子词复用分同时
                    -- 就位，前缀自动确认才可能触发）；超时 → 回退挂账
                    -- pending（本轮层1 序，后续收割点补写语料/缓存）。
                    local okw, res = pcall(llm.async_wait, fp_r,
                                           sentence_wait_ms())
                    if okw and type(res) == "table" and res.scores then
                        res_cache[fp_r] = res
                        snap = res
                        cache_trim()
                    else
                        pending[fp_r] = { wid = wid, code = code,
                                          ctx_src = ctx_src, context = context,
                                          engine_top = engine_top,
                                          l1win = l1win, tick = tick,
                                          share_map = share_map,
                                          qcodes = qcodes }
                        cache_trim()
                        sent_pending = true
                    end
                else
                    -- 字词模式：同步等待评分完成（等价既有同步评分——当前
                    -- 词重排零回归；wait 超时 = skip，评分线程继续跑完，
                    -- 后续 query 可收割）
                    local okw, res = pcall(llm.async_wait, fp_r, 250)
                    if okw and type(res) == "table" and res.scores then
                        res_cache[fp_r] = res
                        snap = res
                        cache_trim()
                    end
                end
            end
        end
        if not snap and not sent_pending and not llm.async_submit then
            -- 旧 DLL 回退：同步评分（既有路径原样）
            do
            local t0 = os.clock()
            ok, result = pcall(function()
                return llm.score(context, cands, prefix_text)
            end)
            local elapsed_ms = (os.clock() - t0) * 1000
            ev_ms = elapsed_ms
            if ok and type(result) == "table" then
                scores = get_scores(cands)
            end

            lat_count = lat_count + 1
            if elapsed_ms > lat_max then lat_max = elapsed_ms end
            end   -- if #cands >= 2（满长准入窗 <2 跳过评分）
        end
    end

    if snap then
        ev_ms = snap.ev_ms or 0
        prep_flag = snap.prep and "1" or "0"
    end

    -- ═══ 句子 CE 显示重排（2026-11-30，分支 B）═══
    -- 只在满覆盖组句里取 sum_ce 最小的一条置顶；确认链（prefix_gate /
    -- pending confirm）一行不动。无 snap / 未算（超时、旧 DLL、非 sentence
    -- 模式）→ 保持 ngram 序首选。A/B：_G.llm_sent_ce=false / RIME_LLM_SENT_CE=0。
    if sent_ce_on and not native_on and snap and snap.sent_ce and sel_gen
            and gen_fulls and #gen_fulls >= 2 then
        local sce = snap.sent_ce
        local best, bv = nil, nil
        for _, it in ipairs(gen_fulls) do
            local v = sce[it.text]
            if type(v) == "number" and v > 0 and (not bv or v < bv) then
                best, bv = it, v
            end
        end
        if best and best.text ~= sel_gen.text then
            local old_text = sel_gen.text
            local nc = _G.Candidate and
                _G.Candidate("ngram_group", seg_start, seg_end, best.text, "")
            if nc then
                if _G.llm_gen_preedit ~= false
                        and os.getenv("RIME_LLM_GEN_PREEDIT") ~= "0" then
                    local pre = reuse_word_preedits(env, code, best.words,
                                                    seg_start, all)
                    if not pre then pre = gen_preedit(env, code, best.words) end
                    if pre and pre ~= "" then
                        pcall(function() nc.preedit = pre end)
                    end
                end
                best.cand = nc          -- 显示用这条（带 preedit）
                if all[1] and genset and genset[sel_gen.text] then
                    all[1] = nc
                end
                genset = { [best.text] = true }
                local ring = _G.llm_gen_paths
                if ring and #ring > 0 then
                    ring[#ring] = { text = best.text, code = code,
                                    words = best.words }
                end
                sel_gen = best
                if dbg then
                    dbg._sent_ce = { from = old_text, to = best.text,
                                     sum = bv }
                    live("G|" .. os.date("%H:%M:%S") .. "|sent_ce|" ..
                         live_esc(code) .. "|" .. live_esc(old_text) ..
                         ">" .. live_esc(best.text) .. "|" ..
                         string.format("%.3f", bv))
                end
            end
        end
    end

    -- 失败原因（用于 W skip）；snap 成功或 freq_only（无上文）时为空
    local skip_reason = nil
    if #cands >= 2 and not snap and not freq_only then
        if sent_pending then
            skip_reason = "async_pending"    -- 已投递待收割（本轮层1 序）
        elseif llm.async_submit then
            -- 异步路径未拿到结果（wait 超时 / 任务不成立）
            local okr, ready = pcall(function() return llm.is_ready() end)
            skip_reason = (okr and ready) and "async_timeout" or "not_ready"
        elseif not ok then
            skip_reason = "score_failed"
        elseif type(result) ~= "table" then
            local okr, ready = pcall(function() return llm.is_ready() end)
            skip_reason = (okr and ready) and "ctx_short" or "not_ready"
        elseif not scores then
            skip_reason = "scores_nil"
        end
    end

    local live_ready = "n/a"
    local dbg = cfg.debug_fusion and {} or nil
    if dbg then
        local okr, r = pcall(function() return llm.is_ready() end)
        if okr then live_ready = r and "1" or "0" end
        if not snap and not freq_only then
            local okp, ph = pcall(function() return llm.prep_hit end)
            prep_flag = (okp and ph) and "1" or "0"
        end
        if skip_reason then
            live("S|" .. os.date("%H:%M:%S") .. "|" .. skip_reason .. "|" ..
                 live_esc(input) .. "|" .. live_esc(ctx_src))
        end
    end

    if freq_only or snap or (ok and result) then
        if snap and not result then
            -- 快照路径（缓存命中 / 字词 wait）：cands = 提交序文本数组。
            -- 融合块对 ordered 全量重排，初序仅影响浮点精确同分的打破序
            --（旧 DLL = CE 降序，快照路径 = 层1 提交序——同分罕见，v1 接受）
            result = snap.cands
            scores = snap.scores
        end
        if freq_only and not result then
            -- 无上文：无评分，窗口初序 = 层1 序（cands 已是准入序）
            result = cands
        end
        local seen = {}
        local ordered_all = {}
        for i = 1, #result do
            for _, c in ipairs(all) do
                if c.text == result[i] and not seen[c.text] then
                    seen[c.text] = true
                    table.insert(ordered_all, c)
                    break
                end
            end
        end
        -- 组句候选不进评分、也不在窗口序里（2026-11-24 phrase-only 定案）：
        -- ordered = 窗口融合序；组句仅以 ngram 序首选置顶。
        local ordered = ordered_all
        -- 统一结合公式 (2026-09-03 冷启动标定; 2026-11-02 连续文章语料重标定;
        -- 2026-11-05 β 退出配置面 → FREQ_BETA 内置常数;
        -- 2026-11-06 v3: 六维联合标定 + 用户 bigram 项上线;
        -- **2026-11-08: 累计 Bigram 项退役**（cohort 生产量级评测实证真实用户龄
        -- fired ~2%、剔除零损失, 见研究库 §三十七——保留历史结论, 公式去掉 p2）):
        --   fused(w) = score(w) + FREQ_BETA·log(1+eff(w))
        --              + log(0.5·p1)     ← 用户累计 Unigram 项
        -- score = 原始 LLM 分 (−CE, 对数概率域); eff = librime algo::formula_d
        -- 指数衰减计数 (**τ=400** tick 内置常数, tick=每词提交+1, 引擎调频同源;
        -- llm_processor 维护, _G.user_freq_eff 查询)。对数域加法:
        --   ① 词频无上限: 强个人高频词可翻盘 CE 分差 (FREQ_BETA=12, v3 六维
        --      联合标定用户域标定→wiki 平台就近);
        --   ② 用户累计 Unigram 项: p1 = (uni+1)/(n_seen+2万) (原始计数不衰减),
        --      项值 log(0.5·p1)——与原标定语义的未 fired 形态逐字一致;
        --      冷启动全等值自动无害退化; llm_processor 维护 _G.user_unigram_term;
        --   ③ expected_length_weight (elw) 已退役 (2026-11-07): 整句偏好改由
        --      布尔开关直接实现（2026-11-22 起为 sentence_mode 整句模式——
        --      满覆盖候选在窗口准入时结构性占满评分窗）。
        --   ④ 冷启动 eff≡0 且 uni 无计数时自动退化为 score 序, 成熟期三项叠加。
        --   ⑤ CE 偏置（有符号表；2026-11-26 起正负都照加、fade 一视同仁）：
        --      负分 = 降噪（原 pairfix 语义），正分 = 抬分（原固定候选的
        --      「加正分」能力保留，与 pin_candidates 解耦）。**只对已算 CE 的
        --      候选生效**（2026-11-24 用户定案：CE 偏置修的是 CE 系统性偏差，
        --      无 CE 分支/无上文 freq_only 不叠）；debug 行尾 修正%+g，C 行尾追加
        --      sdelta（有符号；旧 pf 字段仍为负分幅度，兼容旧查看器）。
        -- 失败哨兵分 (≤-1e9) 排尾部不参与; 同分稳定保序 (融合序)。
        local fused_scores = nil
        local ce3map = nil
        -- freq_only（无上文）：scores 为 nil，融合只剩词频项（CE 偏置不叠）——
        -- 下方 else 分支按 s1_of 计算，min_valid 为 nil（加 0）。
        if #ordered > 1 and (scores or freq_only) then
            local freq_eff = _G.user_freq_eff
            -- CE 三分量（2026-11-11 协议 v2）：text → {c1,c2,c3} 原始分量
            --（未乘权重）。异步基建（2026-11-22）：快照路径从 snap 读（避免
            -- 与评分线程的"最近一次评分"竞争）；旧 DLL 同步路径走 getter
            ce3map = nil
            if snap then
                ce3map = snap.ce3
            elseif not freq_only and llm.get_ce3 then
                -- 2026-11-30 修：freq_only（空上文）不取 get_ce3——它是进程内
                -- 「最近一次评分」的表，可能来自别的窗/别的上文，不是本窗 CE。
                -- 旧 <4 字下限恰好把这类窗挡在门外，下限删除后必须显式排除，
                -- 否则空上文窗口会拿陈旧 CE 过模型门（冒烟 N 暴露）。
                local okc, m = pcall(llm.get_ce3)
                if okc and type(m) == "table" then ce3map = m end
            end
            -- token 边界段显（2026-11-21 协议 v7）：text → "cm/ak"——段只落
            -- 在 token 边界 ∩ 字符边界（单 token 多字不劈，字内多 token
            -- 合并不劈字）；旧 DLL 无此函数时静默缺省（"词"列显示原词）
            local segmap = nil
            if snap then
                segmap = snap.segs
            elseif llm.get_seg then
                local oks, ms = pcall(llm.get_seg)
                if oks and type(ms) == "table" then segmap = ms end
            end
            -- 无 CE 分候选的融合（2026-11-13 用户定案，取代 2026-11-07
            -- "回退后两项和"）: CE 取窗内已算 CE 的**最低分**（score =
            -- −CE 负值域，最低分 = 最差证据 → 该候选排到窗底但保留与
            -- 层1 的正常耦合）。旧语义（融合=层1 分）会让无 CE 候选以
            -- S1=0 压过全部负分候选跳首选——aki 实况窗两例实证。
            -- 触发器随时代更替：当年 = tokenizer 打不出「𬤊」（2026-11-15
            -- llama 升级后已可表示——2026-11-21 全词典 8133 单字核查，
            -- 99.7% 单 token、余 24 字 2 token，无一不可表示）；现在 =
            -- 评分批次 decode 失败的逐候选哨兵分（score_batch step2/3
            -- 失败路径 + 失败自愈）。全窗无有效 CE 时 min_valid 为 nil、
            -- 加 0 = 自然回退层1 序。
            local min_valid = nil
            for _, c in ipairs(ordered) do
                local s = scores and scores[c.text]
                if is_valid_llm_score(s)
                        and (not min_valid or s < min_valid) then
                    min_valid = s
                end
            end
            fused_scores = {}
            -- 本窗已在窗口准入前读过同一份表（正分占位用），这里复用。
            local arr = {}
            -- A5 δ（2026-11-27）：可信度惩罚强度，false/0 = 关（A/B 钩子）
            local cred_dlt = 1.0
            if _G.llm_cred_delta == false then
                cred_dlt = 0
            elseif type(_G.llm_cred_delta) == "number" then
                cred_dlt = _G.llm_cred_delta
            else
                local ev = os.getenv("RIME_LLM_CRED_DELTA")
                if ev then cred_dlt = tonumber(ev) or 1.0 end
            end
            local cred_sid = (env.engine.schema and env.engine.schema.schema_id)
                    or _G.llm_schema_id or ""
            for i, c in ipairs(ordered) do
                local s = scores and scores[c.text]
                if is_valid_llm_score(s) then
                    local qcode = cand_query_code(c, code, seg_start)
                    local n = freq_eff and freq_eff(c.text, qcode) or 0
                    local u1_term = _G.user_unigram_term
                            and _G.user_unigram_term(c.text, qcode) or 0
                    local delta = ce_bias_delta(cbtbl, c.text, code)
                    local sd = (share_map and share_map[c.text]) or 0
                    -- A5 匹配可信度惩罚（≤0，多字、有 CE 时生效；单字 = T1
                    -- 管辖不双罚，无 CE 分支不叠——与 CE 偏置同门）
                    local q = cred_dlt ~= 0
                            and cred_penalty(c, qcode, cred_sid) * cred_dlt
                            or 0
                    local t = s + FREQ_BETA * math.log(1 + n) + u1_term
                            + delta + sd + q
                    fused_scores[c.text] = t
                    arr[i] = { c = c, t = t, idx = i }
                    if dbg then
                        dbg[c.text] = { ce = s, eff = n,
                                        fb = FREQ_BETA * math.log(1 + n),
                                        u1 = u1_term,
                                        pf = (delta + sd) < 0 and -(delta + sd)
                                             or nil,
                                        sdelta = (delta + sd) ~= 0
                                                 and (delta + sd) or nil,
                                        q = q,
                                        uni = _G.user_uni_count
                                              and _G.user_uni_count(c.text,
                                                                    qcode) or 0,
                                        ce3 = ce3map and ce3map[c.text] or nil,
                                        fused = t, cerank = i }
                    end
                else
                    -- 无 CE 分（评分失败/无法表示/无上文 freq_only）→ 层1 分
                    -- + 窗内最低 LLM 分（压制到窗底, 保留层1 耦合; 见上注）。
                    -- 无上文时 min_valid=nil → 融合 = β·log1p(eff) +
                    -- log(uni+1)（2026-11-24 用户定案）。
                    -- **不叠 CE 偏置**：CE 偏置修的是 CE 的系统性偏差，
                    -- 没有 CE 就无从修（2026-11-24 用户定案）。
                    local s1 = s1_of[c.text]
                    local t = (s1 or -math.huge)
                            + (min_valid and min_valid or 0)
                    fused_scores[c.text] = t
                    arr[i] = { c = c, t = t, idx = i }
                    if dbg then
                        local qcode = cand_query_code(c, code, seg_start)
                        local n = freq_eff and freq_eff(c.text, qcode) or 0
                        local u1_term = _G.user_unigram_term
                                and _G.user_unigram_term(c.text, qcode) or 0
                        dbg[c.text] = { ce = s, eff = n,
                                        fb = FREQ_BETA * math.log(1 + n),
                                        u1 = u1_term,
                                        uni = _G.user_uni_count
                                              and _G.user_uni_count(c.text,
                                                                    qcode) or 0,
                                        ce3 = ce3map and ce3map[c.text] or nil,
                                        fused = t, cerank = i,
                                        invalid = true }
                    end
                end
            end
            table.sort(arr, function(a, b)
                if a.t ~= b.t then return a.t > b.t end
                return a.idx < b.idx  -- 同分保持 LLM 评分序
            end)
            for i = 1, #arr do ordered[i] = arr[i].c end
        end
        -- ═══ 前缀软确认：合并单一路线（2026-11-24 定案）═══
        -- 组句给文本（top-20 按 lead 分组的 softmax 概率 ≥ 0.95）∧ 该文本是
        -- 窗口融合序第 1（span 对齐、文本一致）→ 挂起。窗口路径 A（margin）
        -- 与句级 CE 序分支已退役：融合序位次本身就是 CE(+词频) 的全序比较，
        -- 再叠 margin 净收益反降（研究库）；θ 与单字倍数整条退役。组句返回
        -- 空（码切在音节中间，占 39.5%）的窗不再自动确认。守卫在
        -- prefix_gate 内（音节单位：剩余 ≥2；单音节 lead 例外 ≥1）——
        -- 链式确认同样逐次重新判门（每次确认后下一键的 filter 会在更短的码
        -- 上重算，不沿用旧 pending）。
        if sent_on and _G.llm_prefix_confirm and gen and fused_scores
                and #ordered >= 1 then
            if _G.llm_prefix_dyn == true then
                -- 2026-12-01 候选侧动态前缀：q≥τ 里取最长（同长取 q 大），
                -- 与源码版 prefix_dyn 同口径；旧 lead 门整条不跑。
                local pick = pg_dyn_pick(
                    gen, ce3map,
                    { ordered = ordered, seg_start = seg_start,
                      seg_end = seg_end, code = input,
                      gshow = gen[1] and gen[1].text },
                    nchars((context or "") .. (prefix_text or "")),
                    all, seg_start, seg_end)
                if pick then
                    _G.llm_pending_confirm = {
                        input = input, text = pick.text, endp = pick.endp,
                    }
                    if dbg then
                        live("G|" .. os.date("%H:%M:%S") .. "|" ..
                             live_esc(code) .. "|" .. live_esc(pick.text) ..
                             "|q=" .. string.format("%.3f", pick.q))
                    end
                end
            else
                local lead, prob, endp =
                    prefix_gate(gen, ordered[1], seg_start, seg_end, nil,
                                ce3map,
                                nchars((context or "") ..
                                       (prefix_text or "")),
                                { ordered = ordered, code = input,
                                  seg_start = seg_start,
                                  tier = tier_map,
                                  gshow = gen[1] and gen[1].text })
                if lead then
                    _G.llm_pending_confirm = {
                        input = input, text = lead, endp = endp,
                    }
                    if dbg then
                        live("G|" .. os.date("%H:%M:%S") .. "|"..
                             live_esc(code) .. "|" .. live_esc(lead) ..
                             "|p=" .. string.format("%.3f", prob))
                    end
                end
            end
        end
        -- ═══ 最终序（2026-11-24 phrase-only 定案）═══
        -- 组句 ngram 序首选 1 条置顶（句子不再参与 CE 重排）→ 窗口融合序
        -- （等长词与子词统一概率序）→ 窗外层1 序。三块输出与"匹配在前、
        -- 部分在后"不变量早已退役。组句文本不进窗口/评分，故层1 尾块必须
        -- 显式排除 genset（否则未评分的组句会以尾部身份重复出现）。
        -- 2026-11-30：sent_ce 开启时置顶 = CE 选优后的满覆盖句（sel_gen）；
        -- 关闭时只置顶**满覆盖**的 ngram 首条（gen_fulls[1]）——旧版用
        -- gen[1] 会把裁剪后的半句抬到首位（jintiantq → 今天 cover 7/9），
        -- 压掉引擎满句。没有满覆盖句时由下方显示序按融合序决定首选。
        local best_gen = sent_ce_on and sel_gen
                or (gen_fulls and gen_fulls[1] or nil)
        -- 2026-12-01 Phase 1：模式 2（无组句注入）优先引擎原生 sentence，
        -- 由唯一显示槽置顶（满覆盖、非联想）；模式 3/4 仍用自己的组句。
        if not best_gen and cfg.sentence_mode and not _G.llm_ngram_group then
            for _, c in ipairs(all) do
                if cand_is_sentence(c) and not cand_is_completion(c) then
                    local s, e2 = cand_span(c)
                    if s == seg_start and e2 == seg_end then
                        best_gen = { cand = c }
                        break
                    end
                end
            end
        end
        local out = {}
        if beam_cands then
            -- 统一整句：候选 1（LLM 句）/ 候选 2（自信前缀 / 第二句）固定置顶
            for _, bc in ipairs(beam_cands) do out[#out + 1] = bc.cand end
        elseif best_gen then
            out[#out + 1] = best_gen.cand
        end
        -- 显示序（2026-11-27 用户定案）：按**原生类型优先级**分层——
        --   ① span（候选覆盖到的输入字符数 = cand._end - seg_start）降序 = 前长后短；
        --   ② 同 span 内**精确在前、联想/补全在后**（原生 userdb predictive
        --      rotate 同款语义：长词联想之前须先出严格匹配）；
        --   ③ 同层内保持既有次序：窗内 = 融合序、窗外 = 层1 序；1 字再分整读层。
        -- 旧版用「字数」代理 span：联想词字数 = 覆盖音节数 + 1 → 被字数序顶到
        -- 窗口首位（fudandaxue 出「复旦大学站」压「复旦大学」，语料 27.5% vs
        -- 原生引擎 4.5%）；尾块原为纯层1 序（无长度序，51% 的联想词掉到 #3 后）。
        -- 现在窗口与尾块用同一个键排序（窗内在前 = 同层内 CE 优先），尾块也有
        -- 先长后短。字词模式（非整句）不走此块，行为不变。
        if sent_on then
            local seq = {}
            for i, c in ipairs(ordered) do
                seq[#seq + 1] = { c = c, i = i }
            end
            for _, e in ipairs(layer1) do
                if not seen[e.c.text] and not (genset and genset[e.c.text]) then
                    seq[#seq + 1] = { c = e.c, i = #seq + 1 }
                end
            end
            for _, x in ipairs(seq) do
                local s, e2 = cand_span(x.c)
                x.span = (s and e2 and e2 > s) and (e2 - seg_start)
                          or (utf8.len(x.c.text) or #x.c.text)
                x.comp = cand_is_completion(x.c) and 1 or 0
                x.one = (utf8.len(x.c.text) or #x.c.text) == 1
                x.tier = (x.one and tier_map and tier_map[x.c.text]) and 1 or 0
            end
            table.sort(seq, function(a, b)
                if a.span ~= b.span then return a.span > b.span end
                if a.comp ~= b.comp then return a.comp < b.comp end
                if a.one and b.one and a.tier ~= b.tier then
                    return a.tier < b.tier
                end
                return a.i < b.i
            end)
            -- 2026-12-10 用户令：OOV 注入词与同层候选一起排序（生成侧已
            -- 收窄到完整全拼词，不再是 share 顶格的缩写片段/同音变体）。
            for _, x in ipairs(seq) do out[#out + 1] = x.c end
        else
            for _, c in ipairs(ordered) do out[#out + 1] = c end
            for _, e in ipairs(layer1) do
                if not seen[e.c.text] and not (genset and genset[e.c.text]) then
                    out[#out + 1] = e.c
                end
            end
        end
        -- 组句首选可能与窗口候选同文本（注入时组句版已替换引擎版）——按
        -- 文本去重、保首现（首选在前），避免同一词出现两次。
        do
            local u, ded = {}, {}
            for _, c in ipairs(out) do
                if not u[c.text] then
                    u[c.text] = true
                    ded[#ded + 1] = c
                end
            end
            out = ded
        end
        -- 调试行 full 标志（协议字段，win 行 = FM=1）按整句模式 FM 判定补：
        if sent_on and dbg then
            for _, c in ipairs(out) do
                if dbg[c.text] then
                    dbg[c.text].full = is_fm(c)
                end
            end
        end

        -- 诊断输出: 逐候选明细 + 名次变化汇总
        if dbg then
            local final_rank = {}
            for i, c in ipairs(ordered) do final_rank[c.text] = i end
            local all_rank = {}
            for i, c in ipairs(all) do all_rank[c.text] = i end

            -- 实时调试（2026-11-10；2026-11-11 协议 v2：频两项改发原始值
            -- eff/uni——"显示未乘系数的数字"，尾接 CE 三分量 ce1/ce2/ce3
            -- （未乘 kCeW 权重，查看器点击 CE 单元格展开）；L 尾加 prep=预解码命中）：
            -- L 头行（完整上文，不截断）+ 逐候选 C 行（含层1 透传尾窗，上限
            -- 20 行；win=1 层2窗内/0 尾窗透传，ce 空串=无 CE 分，fin=最终
            -- 输出位置）。与 debug.txt 人类格式互补，供查看器渲染。
            local prep = prep_flag
            -- 协议 v4（2026-11-12）：L 尾追加 ctx_used = 推理实际使用的
            -- 上文尾部文本（去空白上文中末 ≤max_ctx token 的原文段，
            -- get_ctx_used 容错旧 DLL；查看器据此灰显未用前缀）
            local cu = freq_only and "" or (snap and snap.ctx_used)
            if cu == nil then
                local okcu, cu2 = pcall(function() return llm.get_ctx_used() end)
                cu = (okcu and type(cu2) == "string") and cu2 or ""
            end
            local ctxused = live_esc(cu)
            -- L 第 3 字段原为评分缓存 HIT/MISS——缓存已删（2026-11-11），
            -- 保留位置发 "-"（旧查看器显示"评缓 -"，字段数不变免错位）
            -- 尾两字段: prep=预解码命中, ctx_used=推理用尾部。
            -- n_seen 字段已删（2026-11-17 用户定案：不参与打分, 连记录
            -- 一并取消）——查看器按字段数兼容旧行（>12 取第 13 字段，
            -- 否则第 12 字段）。
            live(string.format("L|%s|%s|%s|%s|%s|%s|%.0f|%s|%d|%s|%s",
                os.date("%H:%M:%S"), live_esc(code), "-",
                live_esc(ctx_src), live_esc(context),
                tostring(_G.user_freq_tick), ev_ms, live_ready, #cands, prep,
                ctxused))
            -- 协议 v8（2026-11-30）：句子 CE 表（查看器独立区域三列：组句 /
            -- 总 CE / CE 求和式）。行序 = 满覆盖组句 ngram 序；sel=1 = 当前
            -- 显示置顶的组句。组句列 = token 段显（'/' 分隔，同词列口径）。
            if sent_ce_on and snap and snap.sent_ce and gen_fulls then
                local seen_s = {}
                for _, it in ipairs(gen_fulls) do
                    local v = snap.sent_ce[it.text]
                    if type(v) == "number" and v > 0 and not seen_s[it.text] then
                        seen_s[it.text] = true
                        local segt = (snap.sent_seg and snap.sent_seg[it.text])
                                or it.text
                        local cs = snap.sent_tokce and snap.sent_tokce[it.text]
                        local csv = ""
                        if type(cs) == "table" then
                            local parts = {}
                            for _, x in ipairs(cs) do
                                parts[#parts + 1] = string.format("%.3f", x)
                            end
                            csv = table.concat(parts, ",")
                        end
                        live(table.concat({
                            "T", os.date("%H:%M:%S"), live_esc(code),
                            live_esc(segt), string.format("%.3f", v), csv,
                            (sel_gen and sel_gen.text == it.text) and "1" or "0"
                        }, "|"))
                    end
                end
            end
            local winset = {}
            for _, w in ipairs(l1win) do winset[w] = true end
            local emitted = 0
            local function live_c(c, fin)
                if emitted >= 20 then return end
                emitted = emitted + 1
                local d = dbg[c.text]
                local d3 = d and d.ce3
                live(table.concat({
                    "C", tostring(all_rank[c.text] or 0), live_esc(c.text),
                    live_fmt3(s1_of[c.text]),
                    (d and d.ce and d.ce > -1e9) and live_fmt3(d.ce) or "",
                    d and live_fmt3(d.eff) or "",
                    tostring(d and d.uni or 0),
                    d and live_fmt3(d.fused) or "",
                    (d and d.full) and "1" or "0",
                    tostring(d and d.cerank or 0),
                    tostring(fin), winset[c.text] and "1" or "0",
                    d3 and live_fmt3(d3[1]) or "",
                    d3 and live_fmt3(d3[2]) or "",
                    d3 and live_fmt3(d3[3]) or "",
                    d and live_fmt3(d.fb) or "",   -- 词频得分 β·log1p(eff)
                    d and live_fmt3(d.u1) or "",   -- 累计得分 log(p1)
                    -- v5: 旧 pf = 负分幅度（仅扣分，0=未命中），保留给旧查看器
                    d and live_fmt3(d.pf or 0) or "0",
                    -- v6 (2026-11-17): 有符号 CE 偏置（+200/+100/−5/0）
                    d and live_fmt3(d.sdelta or 0) or "0",
                    -- v7 (2026-11-21): token 边界段显（"词"列：单 token 词原样、
                    -- 真实多 token 词段间 '/'；尾窗透传无 d → 空串，查看器显示原词）
                    segmap and segmap[c.text] or ""
                }, "|"))
            end
            for i, c in ipairs(out) do live_c(c, i) end
            -- debug P/D：只写语料没有的字段；词/候选序在语料 W，
            -- 靠 wid 关联；不写 debug 文件的人类可读块。
            _G.llm_debug_p(wid, ev_ms, prep_flag == "1")
            for i, c in ipairs(out) do
                local d = dbg[c.text]
                if d then
                    local d3 = d.ce3 or {}
                    _G.llm_debug_d(wid, i, d.ce, d3[1], d3[2], d3[3],
                                   d.eff, d.fb, d.u1, d.full, d.fused,
                                   d.sdelta, d.cerank, i, d.q)
                end
            end
        end
        -- 常开语料 W ok（最终序 + 引擎前 10 + 层1 窗）
        -- flags（2026-11-28 加锚标记）：nofreq（2026-11-24：本窗无 CE、
        -- 融合只含词频剩余项）/ anchor（本窗 CE 评分上文恰 1 token 被垫
        -- 「。」锚）；多值逗号分隔（挂账回填路径为 "async,anchor"）——
        -- 研究侧按 flags 直接判口径，不再靠 ts 分界推断
        if wid and not w_written then
            local wflags = freq_only and "nofreq"
                or (snap and snap.anchor and "anchor" or "")
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, l1win,
                           texts_of(out, 20), tick, "ok", "",
                           prep_flag == "1", wflags,
                           comp_positions(l1win, comp_of) .. ";" ..
                           comp_positions(texts_of(out, 20), comp_of))
            w_written = true
        end
        -- 来源徽章已删（2026-11-10 用户定案：实时调试窗口上线——上文来源/
        -- 内容与逐候选分数都在调试窗口看，候选窗保持干净、不再动 comment；
        -- 固定候选提示亦归拼读双拼 pin_filter.lua，2026-11-21 解耦）
        -- 输出 = 组句首选 1 条 + 窗口融合序 + 窗外层1 序（2026-11-24 定案）。
        for _, c in ipairs(out) do yield(c) end
    else
        -- 评分未就绪/失败: 按层1 序展示（2026-11-24 统一口径：组句首选 1 条
        -- 置顶 = ngram 序首选，其余全部层1 序；不再分 FM/子词两块）。
        if wid and not w_written then
            _G.llm_write_w(wid, ctx_src, code, context, engine_top, l1win,
                           {}, tick, "skip", skip_reason or "score_failed",
                           prep_flag == "1", "")
            w_written = true
        end
        if sent_on then
            if beam_cands then
                for _, bc in ipairs(beam_cands) do yield(bc.cand) end
            end
            local fg = (not beam_cands)
                    and (sent_ce_on and sel_gen or (gen and gen[1]))
            if fg then yield(fg.cand) end
            for _, e in ipairs(layer1) do
                if not (genset and genset[e.c.text]) then yield(e.c) end
            end
        else
            for _, e in ipairs(layer1) do yield(e.c) end
        end
    end
end
