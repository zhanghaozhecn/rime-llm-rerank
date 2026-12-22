-- smoke_edit_ctx.lua — Edit/RichEdit 快通道 + 证据链一致性门真窗口冒烟
-- （2026-12-22）。必须由 test_edit_host.exe 在前台期间派生运行（它提供
-- 焦点 Edit/RichEdit 与固定文本）：
--   cd cpp && test_edit_host.exe edit 24 0 "lua_host.exe smoke_edit_ctx.lua"
--   cd cpp && test_edit_host.exe rich 26 0 "lua_host.exe smoke_edit_ctx.lua"
-- 断言：kick 后 pick 命中快通道（src=edit、文本 = 光标前真文）；证据链三态
-- （提交后旧快照拒用 / 宽限内新快照仍拒 / 宽限外外部改动采信并重定基）；
-- edit_reset 后即刻 nil、重读恢复。
package.cpath = "build/Release/?.dll;" .. package.cpath
local m = require("rime_llm")

local function msleep(ms)
    local t = os.clock()
    while os.clock() - t < ms / 1000 do end
end
local function vis(s)
    if type(s) ~= "string" then return tostring(s) end
    return (s:gsub("[%c]", function(c) return string.format("\\x%02X", c:byte()) end))
end
local pass, fail = 0, 0
local function check(name, ok, detail)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[%s] %s %s", ok and "PASS" or "FAIL", name,
                        detail or ""))
end
local function ctx()
    local t, s = m.llm_context()
    return t, s
end

-- ① kick → 后台线程 ~50ms 后直读焦点控件 → pick 命中快通道
--（ctxlink 线程由 llm_context 首调懒启动，kick 本身不启动线程——生产里
-- 每键 get_context 先行；冒烟先调一次）
ctx()
msleep(100)
m.kick_context()
msleep(400)
local t1, s1 = ctx()
check("fast-channel hit", s1 == "edit" and type(t1) == "string" and #t1 > 0,
      "src=" .. tostring(s1) .. " text=[" .. vis(t1) .. "]")
check("fast-channel text is pre-caret (contains CJK bytes)",
      type(t1) == "string" and t1:find("[\128-\255]") ~= nil,
      "bytes=" .. tostring(type(t1) == "string" and #t1 or 0))
-- 同键复读稳定
local t1b = ctx()
check("pick stable within freshness", t1b == t1, "")

-- ② 证据链：登记一条控件里不存在的提交 → 旧快照（采于提交前）拒用
local probe = "\228\189\160\229\165\189\228\184\150\231\149\140"  -- 你好世界
m.plan_commit(probe)
local t2, s2 = ctx()
check("stale snapshot rejected after commit", t2 == nil,
      "src=" .. tostring(s2) .. " text=[" .. vis(t2) .. "]")
-- ③ kick → 宽限内（提交后 ~50ms）新快照仍不含提交尾 → 判慢半拍，拒用
m.kick_context()
msleep(400)
local t3, s3 = ctx()
check("snapshot within grace still rejected", t3 == nil,
      "src=" .. tostring(s3) .. " text=[" .. vis(t3) .. "]")
-- ④ 宽限窗外再采 → 外部改动，采信并重定基
msleep(800)
m.kick_context()
msleep(400)
local t4, s4 = ctx()
check("snapshot past grace accepted (external edit)", s4 == "edit" and t4 == t1,
      "src=" .. tostring(s4) .. " text=[" .. vis(t4) .. "]")
-- ⑤ 重定基后：控件真文已是证据尾，旧快照/新快照都一致
m.kick_context()
msleep(400)
local t5, s5 = ctx()
check("consistent after rebase", s5 == "edit" and t5 == t1, "")

-- ⑥ edit_reset：快照即刻失效（nil），kick 重读恢复
m.edit_reset_context()
local t6 = ctx()
check("edit_reset invalidates snapshot", t6 == nil, "")
m.kick_context()
msleep(400)
local t7, s7 = ctx()
check("edit_reset + kick re-reads", s7 == "edit" and t7 == t1,
      "src=" .. tostring(s7))

print(string.format("smoke_edit_ctx: %d pass, %d fail", pass, fail))
os.exit(fail == 0 and 0 or 1)
