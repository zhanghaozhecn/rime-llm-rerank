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
    -- freq_beta 不再从 schema 读取（2026-11-05 用户配置面移除，标定产物退出配置面）
    -- → 内置常数 FREQ_BETA；方案里残留旧行读取端忽略，保存/重建节时剥除
    -- 第二句显示阈值（2026-12-15 用户令 sent_c2_tau）：p2 ≥ 阈值才显示，
    -- 值域 [0,1]，默认 0.01（0 = 恒显示旧行为）。
    sent_c2_tau      = 0.01,
    -- 异步计算条开关（2026-12-15 用户令 cloud_hint，仅整句模式）：默认开；
    -- 关 = 只隐藏独立提示条，后台自动精算与精算选重键仍照常工作。
    cloud_hint       = true,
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
                       "ok", "", snap.prep and true or false, "async")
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

-- 已解析方案 schema（build/<id>.schema.yaml 优先——speller/algebra 的
-- __patch 预设已展开）：2026-12-19 插件 beam 读音表按方案 algebra 做音节
-- 拼写投影（输入码 → 规范读音，覆盖拼读双拼/双拼/带调等转换型方案）。
local function schema_yaml_file()
    local sid = schema_safe(_G.llm_schema_id)
    if sid == "" then return nil end
    local ud = llm_user_dir()
    local ok, sd = pcall(function() return rime_api.get_shared_data_dir() end)
    if not ok or type(sd) ~= "string" then sd = "" end
    local cands = {}
    if ud and ud ~= "" then
        cands[#cands + 1] = ud .. "\\build\\" .. sid .. ".schema.yaml"
    end
    if sd ~= "" then
        cands[#cands + 1] = sd .. "\\build\\" .. sid .. ".schema.yaml"
    end
    if ud and ud ~= "" then
        cands[#cands + 1] = ud .. "\\" .. sid .. ".schema.yaml"
    end
    if sd ~= "" then
        cands[#cands + 1] = sd .. "\\" .. sid .. ".schema.yaml"
    end
    for _, p in ipairs(cands) do
        local f = io.open(p, "rb")
        if f then f:close() return p end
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
    local schema_path = schema_yaml_file() or ""
    local ok, stat = pcall(llm.dict_lex, dict_path, cache_path,
                           cfg.xingma and true or false, bias_path,
                           schema_path)
    local msg = ok and tostring(stat) or "dict_lex error: " .. tostring(stat)
    if cfg.debug_fusion then
        live("X|scope=dict_lex|msg=" .. live_esc(msg:sub(1, 200)))
        live("X|scope=bias_src|msg=" .. live_esc((bias_path ~= "" and
             bias_path or "none"):sub(-80)))
        live("X|scope=schema_src|msg=" .. live_esc((schema_path ~= "" and
             schema_path or "none"):sub(-100)))
    end
    return true
end

-- 编码模式匹配（2026-09-30）：全串匹配，语义同 Rime speller/auto_select_pattern。
-- 优先 DLL 的 std::regex（ECMAScript，与源码版 boost::regex 同套语法）；
-- 老版本 DLL 无 match_code 时回退 Lua 模式（用 find 的全串匹配 + 首尾锚定）。
-- 空模式 = 总是匹配（与源码版一致）。
local function match_code_pattern(code)
    -- 2026-12-15 用户令：整句模式不限制输入编码（忽略 code_pattern，1 码起
    -- 也参与重排）；code_pattern 只作用于字词模式。
    if cfg.sentence_mode then return true end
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
        -- RIME 用户目录（weasel.yaml/build/weasel.yaml 所在）：异步提示条
        -- 读取候选窗同款样式（2026-12-16；旧 DLL 无此字段自动忽略）
        pcall(function() cpp.weasel_style_dir = llm_user_dir() end)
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
    -- 第二句显示阈值（2026-12-15 用户令 sent_c2_tau 配置项）：整句模式
    -- 第二句自身概率 p2 ≥ 阈值才显示（0 = 恒显示）；值域钳 [0,1]，默认
    -- 0.01。方案缺键回落 env RIME_LLM_SENT_C2_TAU（A/B 旋钮）→ 0.01。
    -- （lua_host 冒烟桩无 get_double 方法 → 守卫后回落默认/env）
    local c2t = sc.get_double and sc:get_double("llm_rerank/sent_c2_tau")
    if c2t ~= nil then
        if c2t < 0 then c2t = 0 elseif c2t > 1 then c2t = 1 end
        cfg.sent_c2_tau = c2t
    else
        local et = tonumber(os.getenv("RIME_LLM_SENT_C2_TAU") or "")
        if et then
            if et < 0 then et = 0 elseif et > 1 then et = 1 end
        end
        cfg.sent_c2_tau = et or 0.01
    end
    v = sc:get_int("llm_rerank/cpu_cores")
    if v then cfg.cpu_cores = v end
    -- min_tokens 不再从 schema 读取（2026-09-30 用户配置面移除；固定 C++ 默认 1）
    local dbg = sc:get_bool("llm_rerank/debug_fusion")
    if dbg ~= nil then cfg.debug_fusion = dbg end
    -- 异步计算条开关（2026-12-15 用户令 cloud_hint）：缺键默认开；
    -- env RIME_LLM_CLOUD_HINT=0 兼容旧 A/B 旋钮。
    local ch = sc:get_bool("llm_rerank/cloud_hint")
    if ch ~= nil then cfg.cloud_hint = ch else cfg.cloud_hint = true end
    if os.getenv("RIME_LLM_CLOUD_HINT") == "0" then cfg.cloud_hint = false end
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
    -- 2026-12-15 用户令：整句模式**不限制输入编码长度**（原锁定 '.{2,}' 改
    -- 为忽略 code_pattern——1 码起也参与推理；方案节该行仍原样保留/回写，
    -- 仅字词模式生效，见 match_code_pattern）。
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
    -- 方案词典名（2026-12-04 词典读音推导）：script_translator 的词典源，
    -- 缺（table_translator 形码方案无该键）→ dict-lex 自动跳过
    cfg.dict_name = sc:get_string("translator/dictionary") or ""
    _G.llm_simplifier_option = sc:get_string("simplifier/option_name") or ""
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

-- 排序证据文本（2026-12-15 同步源码版）：简化器（emoji/简繁）与唯一化器
-- 会给候选套 ShadowCandidate/UniquifiedCandidate（文本可能变成 emoji 单码点
-- 等），读音层/CE/读音支持判定须按真身文本判——否则 emoji 影子候选会被
-- 当成单字且读音表查无此字 → 误判 tier0 整读层（1 码输入时真实汉字全是
-- 前缀层 tier1 → emoji 全部被顶到最前）。真身缺失回退显示文本。
local function cand_evidence_text(c)
    local t = c.type
    if type(t) == "string"
            and (t == "uniquified" or t == "shadow" or t == "simplified") then
        local ok, gs = pcall(function() return c:get_genuines() end)
        if ok and type(gs) == "table" and gs[1]
                and type(gs[1].text) == "string" and gs[1].text ~= "" then
            return gs[1].text
        end
    end
    return c.text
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

-- 单字整读层判定（2026-12-15 精确化，同步源码版）：返回三档
-- 0 = 整读（表命中 / fallback r==1）、1 = 前缀简拼/纠错（fallback r==0）、
-- 2 = 无读音证据（fallback r==-1 或关闭）。排序只把 0 提前为整读层；
-- 1/2 同层按引擎序混排（-1 不再被当整读层顶到最前）。
local function single_char_tier_class(syl, t, slice)
    if syl then
        local _, key = syll_judge(syl, t, slice)
        return key and 0 or 1
    end
    if _G.llm_exact_tier == false or _G.llm_tier_fallback == false
            or os.getenv("RIME_LLM_EXACT_TIER") == "0"
            or os.getenv("RIME_LLM_TIER_FALLBACK") == "0" then
        return 2
    end
    local mod = llm or _G.llm
    if not (mod and mod.single_char_exact_reading) then return 2 end
    local okr, r = pcall(mod.single_char_exact_reading, t, slice)
    if not okr then return 2 end
    if r == 1 then return 0 end
    if r == 0 then return 1 end
    return 2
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


local GATE_LEN = 128
do
    local v = os.getenv("RIME_LLM_GATE_LEN")
    if v and v ~= "" then GATE_LEN = tonumber(v) or GATE_LEN end
end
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

-- 自动全量精算（2026-12-15，源码版同构）：选重键 spec / 调度助手。
-- 缺键 = 默认反引号；显式空串/环境 RIME_LLM_REBEAM=0 = 关闭自动精算与选重。
local function cloud_key_spec(sc)
    local spec = nil
    pcall(function()
        local v = sc:get_string("llm_rerank/rebeam_key")
        if type(v) == "string" then spec = v end
    end)
    if spec == nil then spec = "`" end
    local e = os.getenv("RIME_LLM_REBEAM")
    if e and e ~= "" then
        if e == "0" then return nil end
        if e == "1" then spec = "`" else spec = e end
    end
    spec = (spec or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if spec == "" then return nil end
    return spec
end
local function cloud_schedule(llm, sc, cfg, input, code, ctx, base_top)
    if type(llm) ~= "table"
            or type(llm.cloud_rebeam_submit) ~= "function" then
        return false
    end
    -- 异步计算条开关每键同步（方案 cloud_hint；缺键默认开）
    if llm.cloud_set_hint_enabled then
        pcall(llm.cloud_set_hint_enabled, cfg.cloud_hint ~= false)
    end
    if os.getenv("RIME_LLM_AUTO_REBEAM") == "0" then return false end
    local key = cloud_key_spec(sc)
    if not key then return false end
    local beam = tonumber(cfg.sent_beam) or 4
    local e = os.getenv("RIME_LLM_REBEAM_CORR")
    local corr = (not (e and e ~= "" and e == "0")) and not cfg.xingma
    local ok, r = pcall(llm.cloud_rebeam_submit, code, ctx or "", {
        input = input or code, base_top = base_top or "", key = key,
        beam = beam, corr = corr, xingma = cfg.xingma == true,
    })
    return ok and r == true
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
        ctx_text, ctx_src = _G.llm_context_get(env)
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
    -- 自动精算隐藏槽位/提示条：输入/活动段/方案变化即清旧状态并取消在途。
    do
        local ckey = tostring(_G.llm_schema_id or "") .. "\x1f" ..
            input .. "\x1f" .. tostring(seg_start) .. ":" ..
            tostring(seg_end) .. "\x1f" ..
            tostring(cfg.sentence_mode and 1 or 0)
        if _G.llm_cloud_input_key ~= ckey then
            _G.llm_cloud_input_key = ckey
            _G.llm_cloud_submitted_key = nil
            if llm and llm.cloud_rebeam_reset then
                pcall(llm.cloud_rebeam_reset)
            end
        end
    end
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
    -- 方案输出字形门（simplifier 显式开关方案按当前状态判定；空 = 恒转换）
    local simp_on = true
    if _G.llm_simplifier_option and _G.llm_simplifier_option ~= "" then
        simp_on = env.engine.context:get_option(_G.llm_simplifier_option)
    end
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
    local beam_mode = cfg.sentence_mode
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
    -- 协议 v11（2026-12-15 同步源码 12.15-1）：直通 L 行实际推理上文尾
    -- （来自 beam 结果 ctx_used；同步兜底来自 llm.score 返回表 ctx_used）。
    local pass_ctx_used = (beam_dbg and beam_dbg.ctx_used) or ""
    if beam_mode and simp_on and pattern_ok
            -- 2026-12-15 用户令：整句模式不限制输入编码（移除 #code>=2 门，
            -- 1 码起也做 beam 推理；code_pattern 在整句模式亦忽略）。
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
        -- 2026-12-15 用户令：常规键永远同步走 sent_beam（全量精算已改为
        -- 每键后台自动执行、结果进隐藏槽位；反引号只负责选取），本键不再
        -- 同步触发 beam10/ResetCache 替换候选 1/2。
        local beam_n = cfg.sent_beam or 4
        local beam_corr = false
        local okb, br = pcall(llm.beam_sentences, code,
                              (context or "") .. (prefix_text or ""),
                              cand_txts, { beam = beam_n, corr = beam_corr })
        if okb and type(br) == "table" and br.sentences and br.sentences[1]
                and ctor then
            beam_ok = true
            local top = br.sentences[1]
            -- 调试数据源（2026-12-07，直通分支 L/B 行用）：与源码版 B 行同构
            beam_dbg = { text = top.text or "", pfull = br.pfull,
                         ctx_used = br.ctx_used or "",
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
            -- 自动全量精算调度（2026-12-15）：常规候选/排序已落地，后台
            -- beam10 隐藏槽位（不占常规候选框）；同一输入只提交一次。
            do
                local ckey = _G.llm_cloud_input_key
                if ckey and _G.llm_cloud_submitted_key ~= ckey then
                    local base_top = top.text or ""
                    if has_full_word then
                        local fc = all[1]
                        if fc and type(fc.text) == "string"
                                and fc.text ~= "" then
                            base_top = fc.text
                        end
                    end
                    if cloud_schedule(llm, sc, cfg, input, code,
                                      (context or "") .. (prefix_text or ""),
                                      base_top) then
                        _G.llm_cloud_submitted_key = ckey
                    end
                end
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
                -- 优先 C++ 逐音节终点（2026-12-18，同步源码 v2026.12.18-1）：
                -- 多音节 token 的词内切分由 beam 在自己的音节格上回溯，不依赖
                -- 可选的 syll_chars.tsv——此前无表方案（rime_ice / 新装机各方案）
                -- 多字词切不开 → nchars≠字数 → 67890 数字键静默放行。
                if type(br.syl_ends) == "table"
                        and #br.syl_ends == pkeys_nchars(top.text) then
                    for _, e in ipairs(br.syl_ends) do
                        offs[#offs + 1] = e
                    end
                    prev = #code
                end
                if #offs <= 1 then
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
                        or tonumber(cfg.sent_c2_tau) or 0.01
                -- 候选 2 显示门（2026-12-14 用户令，源码版同构；同日修订取
                -- **第二句自身概率**；2026-12-15 用户令改为方案配置项
                -- sent_c2_tau，默认 0.01，值域 0-1）：第二句自身概率低于
                -- 阈值 = 束搜索的边缘假设（首选句近满信时尤甚），正是
                -- 「不合理第二句」的主体 → 不显示。_G.llm_sent_c2_tau 保留
                -- 为冒烟/A-B 覆盖（0 = 恒显示旧行为）。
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
        -- 2026-12-14 同步源码版：排序触发不再依赖 rank_words 非空（hit/rank
        -- 已退出排序键）；beam_ok 即可走结构分层 + CE。
        if wrank_on and beam_dbg then
            local rank = {}
            for i, w in ipairs(rw or {}) do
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
                    local ev = cand_evidence_text(c)
                    local nch = (utf8 and utf8.len and utf8.len(c.text)
                                 or #c.text)
                    local ench = (utf8 and utf8.len and utf8.len(ev)
                                  or #ev)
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
                    if ench == 1 then
                        tier = 2
                        if s and e2 then
                            local s0, e0 = s - seg_start, e2 - seg_start
                            if s0 >= 0 and e0 > s0 and e0 <= #code then
                                tier = single_char_tier_class(
                                    syl, ev, code:sub(s0 + 1, e0))
                            end
                        end
                    end
                    items[#items + 1] = {
                        i = i, c = c, ev = ev, nch = nch,
                        one = (ench == 1) and 1 or 0, span = span,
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
                    -- 2026-12-14 用户令（源码同构）：**无上文不算 CE**——上文
                    -- ≤1 字时统一规则退化成「。」锚 = 没有上文，此时 CE 算的是
                    -- P(字|。) 的句首分布；按方案真实显示形态（t2s 繁→简）实测
                    -- 引擎序更好（93 码 top1 82→86）。无上文 → cov 全 0 →
                    -- 单字层 = 引擎序；有上文才用 CE。
                    -- A/B：RIME_LLM_SENT_NOC_CE=1 恢复旧行为。
                    local ctx_len = (utf8 and utf8.len and utf8.len(context))
                        or #context
                    local ctx_useful = ctx_len > 1
                    local noc_ce = os.getenv("RIME_LLM_SENT_NOC_CE") == "1"
                    local ce_ok = ctx_useful or noc_ce
                    local freece_on = os.getenv("RIME_LLM_SENT_FREECE") ~= "0"
                    local ce_steps =
                        tonumber(os.getenv("RIME_LLM_SENT_CESTEPS") or "2") or 2
                    if ce_steps < 0 then ce_steps = 0
                    elseif ce_steps > 4 then ce_steps = 4 end
                    local ce_maxq =
                        tonumber(os.getenv("RIME_LLM_SENT_CE_MAXQ") or "32")
                        or 32
                    if ce_maxq < 0 then ce_maxq = 0 end
                    if freece_on and ce_ok and llm and llm.score and #items > 0 then
                        local texts, tset = {}, {}
                        for _, x in ipairs(items) do
                            local t = x.ev or x.c.text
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
                        local ntmap = nil
                        if ce_steps >= 2 and #texts > 0 and llm.tok_count then
                            local okn, nt = pcall(llm.tok_count, texts)
                            if okn and type(nt) == "table" then
                                local keep = {}
                                ntmap = {}
                                for ci, t in ipairs(texts) do
                                    local nk = tonumber(nt[ci]) or 1
                                    ntmap[t] = nk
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
                            local okc, rsc = pcall(llm.score, context, texts)
                            if okc and llm.get_scores then
                                local okg, scm = pcall(llm.get_scores)
                                if okg and type(scm) == "table" then
                                    local ce3m = nil
                                    if llm.get_ce3 then
                                        local ok3, m3 = pcall(llm.get_ce3)
                                        if ok3 and type(m3) == "table" then
                                            ce3m = m3
                                        end
                                    end
                                    for _, x in ipairs(items) do
                                        local key = x.ev or x.c.text
                                        local v = scm[key]
                                        if type(v) == "number"
                                                and v > -1e9 then
                                            x.cov = 1
                                            x.cev = -v   -- score = -加权 CE
                                            local c3 = ce3m and ce3m[key]
                                            if type(c3) == "table" then
                                                x.ce1 = tonumber(c3[1])
                                                x.ce2 = tonumber(c3[2])
                                                x.ce3 = tonumber(c3[3])
                                            end
                                            local ntx = ntmap and ntmap[key]
                                            if ntx and ce_steps > 0
                                                    and ntx > ce_steps then
                                                x.tailw = 0.20 * (ntx - ce_steps)
                                            end
                                        end
                                    end
                                    if type(rsc) == "table"
                                            and type(rsc.ctx_used) == "string" then
                                        pass_ctx_used = rsc.ctx_used
                                    end
                                end
                            end
                        end
                    end
                    table.sort(items, function(a, b)
                        if a.span ~= b.span then return a.span > b.span end
                        if a.comp ~= b.comp then return a.comp < b.comp end
                        if a.one == 1 and b.one == 1 then
                            local ea = (a.tier == 0) and 1 or 0
                            local eb = (b.tier == 0) and 1 or 0
                            if ea ~= eb then return ea > eb end
                        end
                        -- 2026-12-14 用户令（多字候选之间不再让 beam 首选句优先）：
                        -- istop 只是「窄束早期剪枝后的第一名」，真词可能在前段就
                        -- 被剪掉 → 多字候选一律按证据分（cov → 加权 CE → beam
                        -- 名次）比较。**单字之间保留**：单字输入时组句 = 该字，
                        -- istop 是 beam 首选句（字频代理），去掉会
                        -- 退回纯 CE1 的「句首字」偏置（fu 福→弗）。保留为调试
                        -- 标签 `*`。
                        -- istop（beam 首选句）已退出排序（2026-12-14 源码同批）：
                        -- 无上文不吃 CE 直接引擎序，有上文由带上文的 CE 决定。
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
                    -- 协议 v11（2026-12-15 同步源码 12.15-1）：排序证据挂到
                    -- C 行（span/comp/cov + CE 值/分量/尾项 + whit/wrank/wtier）。
                    for _, x in ipairs(items) do
                        wtags[x.c] = {
                            hit = x.hit, rank = x.rank, tier = x.tier,
                            span = x.span, comp = x.comp,
                            cov = x.cov or 0, cev = x.cev,
                            ce1 = x.ce1, ce2 = x.ce2, ce3 = x.ce3,
                            tailw = x.tailw,
                        }
                    end
                    -- 调试模式候选 comment（2026-12-14 用户令；直通排序口径，
                    -- 2026-12-15 同步源码 12.15-1）：内容 = 实际排序链：span 数
                    -- + c=联想/补全 + p=单字前缀简拼/纠错层 + CE 加权值/无证据
                    -- (-)。istop 已退出排序，CE 偏置/用户词频不在直通排序链，
                    -- 均不再写进 comment（避免把诊断项误当成排序依据）。只在
                    -- debug_fusion 开时写；librime-lua 的 Candidate comment 可
                    -- 写性由运行时 pcall 探测——不可写时静默跳过。
                    if cfg.debug_fusion then
                        for _, x in ipairs(items) do
                            local ltag = string.format("L%d%s%s", x.span,
                                (x.comp == 1) and "c" or "",
                                (x.tier == 1) and "p" or "")
                            local ce = (x.cov == 1)
                                and string.format("%.2f", x.cev) or "-"
                            local cm = ltag .. " CE" .. ce
                            pcall(function() x.c.comment = cm end)
                        end
                    end
                    local ord = {}
                    for _, x in ipairs(pinned) do ord[#ord + 1] = x end
                    for _, x in ipairs(items) do ord[#ord + 1] = x.c end
                    out = ord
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
        -- 调试可观测性（2026-12-07 用户报障修复；2026-12-15 同步源码
        -- 协议 v11）：直通分支在此 return，按直通语义补发 L 头（实测耗时 +
        -- 实际上下文尾）+ B 摘要（尾追候选2 第二句）+ C 候选行（补齐直通
        -- 排序键：ce/ce1..3/tailw + span/comp/cov；未计算项空串）。旧查看器
        -- 按字段数兼容。
        if cfg.debug_fusion then
            local eng_rank, seen_e = {}, {}
            for i, c in ipairs(all) do
                if not seen_e[c.text] then
                    seen_e[c.text] = true
                    eng_rank[c.text] = i
                end
            end
            local lms = (os.clock() - collect_start) * 1000
            if lms < 0 then lms = 0 end
            live(string.format("L|%s|%s|%s|%s|%s|%s|%.0f|%s|%d|%s|%s",
                os.date("%H:%M:%S"), live_esc(code), "-",
                live_esc(ctx_src), live_esc(context),
                tostring(_G.user_freq_tick or 0), lms, "1", #out, "",
                live_esc(pass_ctx_used)))
            if beam_dbg then
                -- 协议 v10/v11：B 尾追用户词频状态 + 第二句槽位
                -- uf_on|uf_tick|uf_hits|uf_bonus|rank_n|s2_text|s2_p|s2_shown
                local ufh = type(beam_dbg.uf_hits) == "table"
                            and beam_dbg.uf_hits or {}
                local ufb = 0
                for _, h in ipairs(ufh) do
                    ufb = ufb + (tonumber(h.bonus) or 0)
                end
                local rn = type(beam_dbg.rank_words) == "table"
                           and #beam_dbg.rank_words or 0
                local s2t, s2p, s2shown = "", "", "0"
                local sts = beam_dbg.sent_texts
                local spp = beam_dbg.sp
                if type(sts) == "table" and type(sts[2]) == "string"
                        and sts[2] ~= "" then
                    s2t = sts[2]
                    if type(spp) == "table" and type(spp[2]) == "number" then
                        s2p = string.format("%.4f", spp[2])
                    end
                    for _, c in ipairs(out) do
                        if c.text == s2t then s2shown = "1"; break end
                    end
                end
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
                    tostring(rn),
                    live_esc(s2t), s2p, s2shown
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
            local function ln(v)
                if type(v) ~= "number" or v ~= v
                        or v <= -1e307 or v >= 1e307 then
                    return ""
                end
                return string.format("%.3f", v)
            end
            for i, c in ipairs(out) do
                if emitted >= 20 then break end
                emitted = emitted + 1
                local s, e2 = cand_span(c)
                local full = (s == seg_start and e2 == seg_end
                              and not cand_is_sentence(c)) and "1" or "0"
                local tg = wtags[c]
                local ce_s, ce1_s, ce2_s, ce3_s, tail_s = "", "", "", "", ""
                if tg and tg.cov == 1 then
                    ce_s = ln(tg.cev and -tg.cev or nil)
                    ce1_s = ln(tg.ce1); ce2_s = ln(tg.ce2); ce3_s = ln(tg.ce3)
                    if tg.tailw and tg.tailw > 0 then tail_s = ln(tg.tailw) end
                end
                live(table.concat({
                    "C", tostring(eng_rank[c.text] or 0), live_esc(c.text),
                    "", ce_s, "", "", "", full, "0", tostring(i), "1",
                    ce1_s, ce2_s, ce3_s, "", "", "0", "0", "",
                    "", tail_s,
                    live_esc(c.type or ""),
                    tg and tostring(tg.hit) or "0",
                    tg and tostring(tg.rank) or "0",
                    tg and tostring(tg.tier) or "",
                    tg and tostring(tg.span) or "",
                    tg and tostring(tg.comp) or "",
                    tg and tostring(tg.cov or 0) or ""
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
        if sent_on then
            for _, e in ipairs(pool) do
                local t = e.c.text
                local ev = cand_evidence_text(e.c)
                if (utf8 and utf8.len and utf8.len(ev) or #ev) == 1 then
                    local s, en = cand_span(e.c)
                    if s and en and en > s then
                        local s0 = s - (seg_start or 0)
                        local e0 = en - (seg_start or 0)
                        if s0 >= 0 and e0 <= #code and e0 > s0 then
                            local tc = single_char_tier_class(
                                syl, ev, code:sub(s0 + 1, e0))
                            if tc ~= 0 then
                                if not tier_map then tier_map = {} end
                                tier_map[t] = tc   -- 1=前缀简拼 2=无读音证据
                            end
                        end
                    end
                end
            end
        end
        _G.llm_tier_map = tier_map   -- 冒烟/排障钩子：{ 非整读字 = 1/2 }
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
    if #cands >= 2 then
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
                                    true, {}, prefix_text)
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

    -- 失败原因（用于 W skip）；snap 成功时为空
    local skip_reason = nil
    if #cands >= 2 and not snap then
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
        if not snap then
            local okp, ph = pcall(function() return llm.prep_hit end)
            prep_flag = (okp and ph) and "1" or "0"
        end
        if skip_reason then
            live("S|" .. os.date("%H:%M:%S") .. "|" .. skip_reason .. "|" ..
                 live_esc(input) .. "|" .. live_esc(ctx_src))
        end
    end

    if snap or (ok and result) then
        if snap and not result then
            -- 快照路径（缓存命中 / 字词 wait）：cands = 提交序文本数组。
            -- 融合块对 ordered 全量重排，初序仅影响浮点精确同分的打破序
            --（旧 DLL = CE 降序，快照路径 = 层1 提交序——同分罕见，v1 接受）
            result = snap.cands
            scores = snap.scores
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
        if #ordered > 1 and scores then
            local freq_eff = _G.user_freq_eff
            -- CE 三分量（2026-11-11 协议 v2）：text → {c1,c2,c3} 原始分量
            --（未乘权重）。异步基建（2026-11-22）：快照路径从 snap 读（避免
            -- 与评分线程的"最近一次评分"竞争）；旧 DLL 同步路径走 getter
            ce3map = nil
            if snap then
                ce3map = snap.ce3
            elseif llm.get_ce3 then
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
        -- ═══ 最终序（2026-11-24 phrase-only 定案）═══
        -- 组句 ngram 序首选 1 条置顶（句子不再参与 CE 重排）→ 窗口融合序
        -- （等长词与子词统一概率序）→ 窗外层1 序。三块输出与"匹配在前、
        -- 部分在后"不变量早已退役。组句文本不进窗口/评分，故层1 尾块必须
        -- 显式排除 genset（否则未评分的组句会以尾部身份重复出现）。
        -- 2026-12-01 Phase 1：无自研满句注入时优先引擎原生 sentence，
        -- 由唯一显示槽置顶（满覆盖、非联想）。
        local best_gen = nil
        if cfg.sentence_mode then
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
                local ev = cand_evidence_text(x.c)
                x.span = (s and e2 and e2 > s) and (e2 - seg_start)
                          or (utf8.len(x.c.text) or #x.c.text)
                x.comp = cand_is_completion(x.c) and 1 or 0
                x.one = (utf8.len(ev) or #ev) == 1
                x.tier = (x.one and tier_map and tier_map[x.c.text]) or 0
            end
            table.sort(seq, function(a, b)
                if a.span ~= b.span then return a.span > b.span end
                if a.comp ~= b.comp then return a.comp < b.comp end
                if a.one and b.one then
                    local ea = (a.tier == 0) and 1 or 0
                    local eb = (b.tier == 0) and 1 or 0
                    if ea ~= eb then return ea > eb end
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
            -- 协议 v4：L 尾追加 ctx_used = 推理实际使用的上文尾部文本
            local cu = (snap and snap.ctx_used) or ""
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
                    segmap and segmap[c.text] or "",
                    -- v11（2026-12-15 同步源码 12.15-1）：f20 ce4 / f21 tailw
                    -- 空位；f22 type；f23..f28 直通专用位空；f29 = qterm
                    -- （A5 匹配可信度惩罚项，已进 fused 总分）。
                    "", "",
                    live_esc(c.type or ""),
                    "", "", "", "", "", "",
                    d and live_fmt3(d.q or 0) or "0.000"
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
        if wid and not w_written then
            local wflags = ""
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
            for _, e in ipairs(layer1) do
                if not (genset and genset[e.c.text]) then yield(e.c) end
            end
        else
            for _, e in ipairs(layer1) do yield(e.c) end
        end
    end
end
