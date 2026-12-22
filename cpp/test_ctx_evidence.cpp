// test_ctx_evidence.cpp — 证据链一致性门单测（2026-12-22）
// 直接包含生产头 llm_ctx_evidence.h，断言三态判定、宽限窗、UTF-8 截尾
// 边界与重定基。编译/运行: build_test_ctx_evidence.bat && test_ctx_evidence.exe
#include "llm_ctx_evidence.h"

#include <cstdio>
#include <string>

static int g_fail = 0;
#define CHECK(cond)                                                       \
    do {                                                                  \
        if (!(cond)) {                                                    \
            printf("[FAIL] %s:%d %s\n", __FILE__, __LINE__, #cond);       \
            g_fail++;                                                     \
        }                                                                 \
    } while (0)

static std::string rep(const char * s, int n) {
    std::string r;
    for (int i = 0; i < n; i++) r += s;
    return r;
}

int main() {
    using ctxev::Evidence;
    // 1. 无证据（会话首词 / 编辑键后）→ 恒采信
    {
        Evidence e;
        CHECK(e.check("任意旧文", 100) == ctxev::CONSISTENT);
    }
    // 2. 快照含提交尾部 → 一致（允许尾部之后有宿主追加内容）
    {
        Evidence e;
        e.append("\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C", 1000);  // 你好世界
        CHECK(e.check("\xE8\xAF\xB7\xE9\x97\xAE\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C", 1050) ==
              ctxev::CONSISTENT);  // 请问你好世界
        CHECK(e.check("\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C", 1050) ==
              ctxev::CONSISTENT);  // 恰为尾部
        CHECK(e.tail == "\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C");  // 未重定基
    }
    // 3. 不含 + 提交后宽限窗内采集 → 慢半拍拒用
    {
        Evidence e;
        e.append("\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C", 1000);
        CHECK(e.check("\xE8\xAF\xB7\xE9\x97\xAE", 1050) == ctxev::STALE);           // 请问
        CHECK(e.check("\xE8\xAF\xB7\xE9\x97\xAE", 1000 + ctxev::kGraceMs) == ctxev::STALE);
        CHECK(e.check("", 900) == ctxev::STALE);   // 提交前采的更不可能含
        CHECK(e.check("\xE8\xAF\xB7\xE9\x97\xAE", 1001) == ctxev::STALE);  // 刚提交瞬间
    }
    // 4. 不含 + 宽限窗外采集 → 外部改动，采信并重定基
    {
        Evidence e;
        e.append("\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C", 1000);
        CHECK(e.check("\xE8\xAF\xB7\xE9\x97\xAE", 1000 + ctxev::kGraceMs + 1) ==
              ctxev::EXTERNAL);
        CHECK(e.tail == "\xE8\xAF\xB7\xE9\x97\xAE");
        // 重定基后继续提交：以快照真文为基续接
        e.append("\xE6\x96\xB0\xE8\xAF\x8D", 2000);  // 新词
        CHECK(e.check("\xE8\xAF\xB7\xE9\x97\xAE\xE6\x96\xB0\xE8\xAF\x8D", 2050) ==
              ctxev::CONSISTENT);  // 请问新词
    }
    // 5. UTF-8 截尾边界：64 个汉字尾部恰 64 字 192 字节、起点在字符边界
    {
        Evidence e;
        e.append(rep("\xE4\xBD\xA0", 100), 0);  // 100 个「你」
        CHECK(e.tail.size() == 64 * 3);
        CHECK(e.tail == rep("\xE4\xBD\xA0", 64));
        // 探针 = 末 32 字；快照只有末 32 字也算一致
        CHECK(e.check(rep("\xE4\xBD\xA0", 32), 10) == ctxev::CONSISTENT);
        // utf8_tail 不劈多字节
        std::string a = rep("\xE4\xBD\xA0", 5);
        CHECK(ctxev::utf8_tail(a, 2).size() == 6);
        CHECK(ctxev::utf8_tail(a, 9) == a);
        CHECK(ctxev::utf8_tail(a, 0).empty());
        CHECK(ctxev::utf8_tail("", 3).empty());
        // 重复字探针退化（任意 32 连「你」都命中）→ 用尾部标记区分：
        // 提交尾 = 100 个「你」+ "AB"，快照只含前 68 个「你」（缺末尾标记）→ 不一致
        Evidence e2;
        e2.append(rep("\xE4\xBD\xA0", 100) + "AB", 0);
        CHECK(e2.check(rep("\xE4\xBD\xA0", 68), 10) == ctxev::STALE);
        CHECK(e2.check(rep("\xE4\xBD\xA0", 40) + "AB", 10) == ctxev::CONSISTENT);
    }
    // 6. 代理对（emoji）不在中间截断
    {
        std::string emoji = "\xF0\x9F\x98\x80";  // 😀
        CHECK(ctxev::utf8_tail(emoji + emoji, 1) == emoji);
        Evidence e;
        e.append(emoji + "\xE4\xBD\xA0", 0);
        CHECK(e.check("\xF0\x9F\x98\x80\xE4\xBD\xA0", 1) == ctxev::CONSISTENT);
    }
    // 7. 多次提交累积后只比末 32 字；clear 后恒采信
    {
        Evidence e;
        e.append("\xE7\xAC\xAC\xE4\xB8\x80", 0);  // 第一
        e.append("\xE7\xAC\xAC\xE4\xBA\x8C", 1);  // 第二
        CHECK(e.check("\xE7\xAC\xAC\xE4\xB8\x80\xE7\xAC\xAC\xE4\xBA\x8C", 2) ==
              ctxev::CONSISTENT);
        e.clear();
        CHECK(!e.active());
        CHECK(e.check("\xE4\xBB\x80\xE4\xB9\x88\xE9\x83\xBD\xE7\x94\xA8", 3) ==
              ctxev::CONSISTENT);
    }
    // 8. 空白提交忽略；提交戳以最近一次为准
    {
        Evidence e;
        e.append("", 5);
        CHECK(!e.active());
        e.append("A", 100);
        e.append("B", 300);
        // 提交戳以最近一次（300）为准：快照 900 采集 = 宽限边界 → 仍拒；
        // 901 采集 → 超宽限 → EXTERNAL
        CHECK(e.check("Z", 900) == ctxev::STALE);
        CHECK(e.check("Z", 901) == ctxev::EXTERNAL);
    }

    if (g_fail == 0) printf("[evidence] ALL PASS\n");
    else printf("[evidence] FAILED=%d\n", g_fail);
    return g_fail ? 1 : 0;
}
