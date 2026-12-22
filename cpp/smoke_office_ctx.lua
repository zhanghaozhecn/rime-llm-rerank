-- smoke_office_ctx.lua — Office COM 旁路（微软 Office + WPS）真机冒烟
-- （2026-12-22）。本脚本由外部驱动在 Office 宿主窗口处于前台、光标已定位
-- 期间派生运行（宿主：Word/PowerPoint/WPS 任一；驱动脚本自备——启动宿主、
-- 写入已知文本、定位光标、拉前台、派生本脚本、收尾关闭宿主窗口）：
--   cd cpp && lua_host.exe smoke_office_ctx.lua
-- 环境变量：
--   LLM_EXPECT_FILE  UTF-8 文本文件，内容 = 光标前应当出现的一段文字（必填）
--   LLM_EXPECT_SRC   期望来源，缺省 "com"（无 COM 通道的宿主可设 uia）
--   LLM_DLL_DIR      DLL 目录（A/B 对拍用），缺省 build/Release
-- 断言：kick 后 pick 命中 COM（文本含期望片段）；证据链三态（提交后旧快照
-- 拒用 / 宽限内新快照仍拒 / 宽限外外部改动采信并重定基）；edit_reset 后
-- 即刻 nil、重读恢复。
package.cpath = (os.getenv("LLM_DLL_DIR") or "build/Release") .. "/?.dll;"
                .. package.cpath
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

local expect_file = os.getenv("LLM_EXPECT_FILE")
local want_src = os.getenv("LLM_EXPECT_SRC") or "com"
if not expect_file then
    print("[FAIL] LLM_EXPECT_FILE not set")
    os.exit(2)
end
local f = io.open(expect_file, "rb")
local expect = f and f:read("*a") or ""
if f then f:close() end
expect = expect:gsub("[%c]+$", "")   -- 去行尾换行
check("expected fragment loaded", #expect > 0, "bytes=" .. #expect)

-- ① kick → 后台线程 ~50ms 后读 COM → pick 命中
--（ctxlink 线程由 llm_context 首调懒启动，kick 本身不启动线程）
ctx()
msleep(100)
local t1, s1
for _ = 1, 12 do          -- 首次附着 + 首次读可能跨一两个轮询周期
    m.kick_context()
    msleep(400)
    t1, s1 = ctx()
    if s1 == want_src then break end
end
check("office channel hit", s1 == want_src and type(t1) == "string" and #t1 > 0,
      "src=" .. tostring(s1) .. " text=[" .. vis(t1) .. "]")
check("text contains expected pre-caret fragment",
      type(t1) == "string" and t1:find(expect, 1, true) ~= nil,
      "expect=[" .. vis(expect) .. "]")
-- 同键复读稳定
local t1b = ctx()
check("pick stable within freshness", t1b == t1, "")

-- ② 证据链：登记一条文档里不存在的提交 → 旧快照（采于提交前）拒用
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
check("snapshot past grace accepted (external edit)", s4 == want_src and t4 == t1,
      "src=" .. tostring(s4) .. " text=[" .. vis(t4) .. "]")
-- ⑤ 重定基后：文档真文已是证据尾，新旧快照一致
m.kick_context()
msleep(400)
local t5, s5 = ctx()
check("consistent after rebase", s5 == want_src and t5 == t1, "")

-- ⑥ edit_reset：快照即刻失效（nil），kick 重读恢复
m.edit_reset_context()
local t6 = ctx()
check("edit_reset invalidates snapshot", t6 == nil, "")
m.kick_context()
msleep(400)
local t7, s7 = ctx()
check("edit_reset + kick re-reads", s7 == want_src and t7 == t1,
      "src=" .. tostring(s7))

print(string.format("smoke_office_ctx: %d pass, %d fail", pass, fail))
os.exit(fail == 0 and 0 or 1)
