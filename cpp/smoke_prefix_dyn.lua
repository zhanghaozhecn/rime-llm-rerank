-- smoke_prefix_dyn.lua — 插件侧动态前缀（候选侧）对拍（2026-12-01）
--
-- 输入 = 源码版 filter 的 dump（RIME_LLM_PREFIX_DYN_DUMP）经
-- `eval/calib/gen_dyn_lua_cases.py` 转成的 dyn_cases.lua；
-- 本脚本用**插件 lua 的 pg_dyn_pick** 逐窗复算 59 维 + q，落到 stdout
-- （`DX<TAB>code<TAB>t<TAB>q<TAB>x1..x59`），研究库 `dyn_pfx_parity.py`
-- 的 lua 模式再与源码版 dump 对比。
--
-- 跑法（cwd = 插件 cpp\；RIME_LLM_PREFIX_DYN_MODEL_PATH 指向新模型）：
--   lua_host.exe smoke_prefix_dyn.lua > dyn_lua_out.tsv
package.cpath = [[build/Release/?.dll]]

local llm = require("rime_llm")
llm.live_write = function() end
_G.llm_context_get = function() return "", "" end

local CASES = os.getenv("DYN_CASES") or "dyn_cases.lua"
dofile("../user/llm_filter.lua")
local m = _G.llm_prefix_dyn_reload and _G.llm_prefix_dyn_reload()
if not m then error("动态前缀模型未加载（RIME_LLM_PREFIX_DYN_MODEL_PATH?）") end
print(string.format("[smoke] trees=%d tau=%.6f", #m.trees, tonumber(m.tau)))

local cases = dofile(CASES)
print(string.format("[smoke] cases=%d", #cases))
for ci, c in ipairs(cases) do
    local all = {}
    local ce3map = {}
    for k, e in ipairs(c.all) do
        all[k] = { text = e.t, start = e.s, _end = e.e, type = e.typ }
        if e.ce and e.ce[1] > -1e8 then
            ce3map[e.t] = { e.ce[1], e.ce[2], e.ce[3] }
        end
    end
    local ordered = {}
    for _, wi in ipairs(c.win) do
        if all[wi] then ordered[#ordered + 1] = all[wi] end
    end
    local gen = {}
    for _, g in ipairs(c.gen) do
        gen[#gen + 1] = { score = g.s, lead = g.lead, lead_end = g.le,
                          text = g.text }
    end
    _G.llm_prefix_dyn_dump = {}
    local pick = _G.llm_prefix_dyn_pick(
        gen, ce3map,
        { ordered = ordered, seg_start = c.seg_start, seg_end = c.seg_end,
          code = c.code },
        c.ctx, all, c.seg_start, c.seg_end)
    for _, r in ipairs(_G.llm_prefix_dyn_dump) do
        local parts = {}
        for k = 1, #r.x do parts[k] = string.format("%.9g", r.x[k]) end
        print(string.format("DX\t%s\t%s\t%.9g\t%s", c.code, r.t, r.q,
                            table.concat(parts, "\t")))
    end
    io.write("PICK\t", c.code, "\t", pick and pick.text or "-", "\t",
             pick and string.format("%.6f", pick.q) or "0", "\t",
             pick and tostring(pick.len) or "0", "\n")
    _G.llm_prefix_dyn_dump = nil
end
