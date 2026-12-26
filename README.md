# RIME LLM 候选重排（rime-llm-rerank）

> **2026-12-25 整句模式状态缓存扩展查表（与源码版 v2026.12.25-1 同构，仅改
> DLL 内部，lua 未改）**——逐键打整句时 beam 每键约 4.3 次 decode，相邻两键
> 约六成解码位置重复；现在窗口内的新假设也按 (位置, token 序列) 查上一键的
> 状态表，全部命中即跳过该位置的 decode。缺省开，`RIME_LLM_STATE_EXT=0`
> 恢复旧行为。
> - **效果**：每键 decode 调用 −47%、每键墙钟 p50 33 → 20ms（源码版 wx1000
>   沙箱实测）；整句打码总耗时 −19%。
> - **不是位级不变**：llama.cpp 的 CPU 核按批行数分发，缓存行与新解码行数值
>   不等价；源码版 wx1000 质量门 SER 7.5% → 7.8%（净 −3/1000，本底 ±2），
>   用户已接受。插件版未单独跑质量门。
> - DLL `2f1abe5a`（6,284,800 B）。冒烟：`smoke_cloud` 14/14、
>   `smoke_beam_filter` 28/28、`smoke_pkeys` 30/30、`smoke_sent_rank` 11/11；
>   逐键用例复用键 29/29 触发跳过。
>
> **2026-12-22 光标上文：COM 旁路扩到微软 Office + PowerPoint 门修复**——同日
> 调研的第二项（仅改插件版，DLL 内部增量，**lua 未改**）：
> - **修门**：PowerPoint 2016/365 主窗口类名是 `PPTFrameClass`（本机 Office
>   16.0.20625 实测），旧门只认 `PP12FrameClass` → 新版 PowerPoint 从未进过
>   Office 门（且 PowerPoint 不暴露 UIA TextPattern，此前只剩历史兜底）；两个
>   类名并存兼容 2010–2013。
> - **文字主路 = 窗口绑定附着**：焦点文档视图窗口（`_WwG`，输入法打字处）
>   经 `WM_GETOBJECT + OBJID_NATIVEOM` 取该视图自己的 `Window` 对象（Word 365 /
>   WPS 12.1 实测均支持；`SendMessageTimeout` 1.5s 封顶，读链 ~1.5ms）。不依赖
>   ROT——正常启动的 Word 失焦前不注册 ROT（KB238610；本机实测
>   `GetActiveObject(Word.Application)` = `MK_E_UNAVAILABLE`），「开文档即打」
>   的主场景只有这条路；对象绑定具体视图，统一标签页 / 跨进程标签切换的重附
>   启发式不再需要；视图句柄即字段级指纹（pick 时焦点换视图即拒旧）。
> - **ROT 家族兜底**：恢复 `Word.Application` / `PowerPoint.Application`
>   （演示只能走这条：PowerPoint 主窗不响应 NATIVEOM），与 `Kwps` / `KWPP`
>   并列。两家身份按前台进程映像名区分（WINWORD / POWERPNT vs wps），身份
>   明确只读本家（PowerPoint 与 WPS 演示「演示文稿1」同名串档由此根除）；微软
>   家族另以 `Application.Path == 前台进程目录` 严格确认（防 WPS 兼容模式把
>   Word CLSID 注册成自家服务器）；附着失败退避（僵尸 ROT 项本机实测 5s RPC
>   超时，不退避会拖死后台线程）。Word 上文由 UIA（~39ms）降到 COM ~1.5ms。
> - 验证（真实 DLL 链路 `smoke_office_ctx` 10/10）：Word 自动化实例 / 正常启动
>   实例、PowerPoint 365（文本编辑态）、WPS 文字 12.1、WPS 文档后台 + Word
>   前台（读到 Word 文档）、反向（读到 WPS 文档）、WPS 统一标签页双文档切换
>   （上文随活动标签走）；旧发布 DLL（`2ef10a2b`）同脚本 A/B：Word 走 `uia`、
>   PowerPoint `src=nil`；既有冒烟 17 项 + `smoke_cloud` 14/14 无回归；真实
>   librime 两底座正常。Excel / WPS 表格单元格编辑态仍是盲区（COM 调用被拒
>   `RPC_E_CALL_REJECTED`，焦点控件 `EXCEL6` 无 UIA TextPattern）。DLL
>   `c42e5f46`（6,282,752 B）。真实 `%APPDATA%\Rime\lua\` 未动，待用户自行安装
>   验证。
>
> **2026-12-22 光标上文：Edit/RichEdit 快通道 + 证据链一致性门**——调研结论
> （网页 + 两版代码梳理）：2025–2026 没有新的系统级上文获取 API，TSF 仍是
> 唯一标准通道，上游 weasel 0.18.0（2026-12-18）无上文相关功能；源码版 TSF
> 采集与微软最佳实践同向、无需重写。本轮只改插件版：
> - **快通道**：前台焦点控件为系统 Edit / RichEdit*（含 Win11 记事本
>   `RichEditD2DPT`）时，经系统封送的 `WM_GETTEXTLENGTH` / `EM_GETSEL` /
>   `WM_GETTEXT` 直读光标前 64 字（真机实测 0.1–1.6ms；UIA 读链 6 个跨进程
>   往返 8–13ms），命中即不再走 UIA。全部 `SendMessageTimeout`（60ms，宿主
>   卡死/提权只超时不阻塞）；密码框（`ES_PASSWORD`）永不读；>20 万字符的
>   大文档不整读、交 UIA 部分读取。消费端以**焦点控件句柄**做字段级指纹
>   （同窗 Tab 换字段即刻失效，pid/标题指纹做不到）。语料/调试 `src` 新值
>   `edit`。
> - **证据链一致性门**：`plan_commit` 登记本会话提交文本尾（编辑键/点击/
>   切窗与 `reset_history` 同步清空），COM / EDIT / UIA 任一快照采信前核对
>   「含提交尾部」——不含且采于提交后 600ms 内 = 宿主慢半拍 / 串档 → 拒用
>   落历史（历史里有刚提交的词，宁短不错）；不含但采于宽限外 = 外部改动
>   （Ctrl+A 覆盖、自动补全改写、Tab 到别的字段）→ 以快照为准并重定基。修掉
>   commit kick 后 ~50ms 读到旧文本却被 2.5s 新鲜窗采信的冒充（也是
>   prepare/score 不同源的根因之一）。
> - 实现：纯逻辑头 `cpp/llm_ctx_editread.h` / `llm_ctx_evidence.h`（探针/单测
>   直接包含）；**lua 未改**（DLL 内部增量，桥契约不变）。DLL `2ef10a2b`
>   （6,273,536 B），`llm_filter.lua` `385548e2` / `llm_processor.lua`
>   `e567031d` 未变。
> - 验证：`test_ctx_evidence` 全过；`smoke_edit_ctx` 9/9 ×3（测试宿主 Edit /
>   RichEdit50W、Win11 记事本 `RichEditD2DPT` 真实 DLL 链路）；冒烟 17 项断言
>   全过；真实 librime 两底座（官方 1.13.1 / 源码版 1.17.0）rime_ice 字词/整句、
>   pdsp_zj 整句正常，旧 DLL 同脚本 A/B 输出一致。
> - 真机实证两点：跨进程 `EM_GETSEL` 在 Win11 被系统封送（出参哨兵正确
>   回填、宿主无损坏，不属「指针参数控件消息不要跨进程」那一类）；Win11
>   记事本焦点控件线程 ≠ 顶层窗口线程（输入队列挂接）→ 快通道只校验进程
>   一致。真实 `%APPDATA%\Rime\lua\` 未动，待用户自行安装验证。
>
> **2026-12-19 异步精算 deadline 默认 700→1000ms（与源码 v2026.12.19-1 同步）**——
> 保持生产模型 Chime BI-12L 不变；`RIME_LLM_CLOUD_DEADLINE_MS` 缺省/非法回落
> 值由 700 改为 **1000**（合法值域仍 [50,5000]）；`smoke_cloud` 14/14 通过；
> DLL `da5968cb`（6,267,904 B），lua 未变（`llm_filter.lua` `385548e2` /
> `llm_processor.lua` `e567031d`）。
>
> **2026-12-19 沙箱全面检查（官方小狼毫 0.17.4 / librime 1.13.1 底座，4 方案 ×
> 字词/整句）——修 6 项缺陷 + 整句方案 algebra 音节编码投影 + 安装器 2 项**
> （过程与未决项见 `memory/sandbox-check-20261219.md`）：
> - **打字全死**：`llm_processor.lua` 的 `key:keycode()`（librime-lua 的
>   `keycode` 是属性 getter）每键抛错，官方 0.17.4 的 LuaProcessor 出错即吞键
>   （2026-11-20 引入，冒烟 mock 未覆盖）→ 改属性取值。
> - **宿主崩溃**：模型未就绪时 `tok_ids`/`tok_count` 仍调 `llama_tokenize`
>   （vocab 空指针）→ 未就绪回空表。
> - **整句模式空上文永不加载模型**（首句恒为引擎原生句）：processor 的
>   `prepare` 去重条件加「未就绪不去重」。
> - **`cpu_cores` 从不生效**（processor 首键 prepare 先于 filter 写线程数）：
>   processor 每键同步 `n_threads`。
> - **67890 长度键在无 `syll_chars.tsv` 的方案静默失效**（多字词切不开）：
>   同步源码 v2026.12.18-1，beam 结果新增逐音节码终点 `syl_ends`
>   （`Result.top_syl_ends`，音节格回溯切分），快照优先取它。
> - **键内提交码少末字母**（标点拆分 / 67890 / 精算键：`dozk`→`doz`，账本
>   记错码、C 行码错）：按本键入口码捕获。
> - **`enabled: false` 仍加载模型**（账本镜像回填 `llm_prep` 后触发
>   prepare）：`trigger_prepare` 读 `enabled`。
> - **整句方案 algebra 音节编码投影（通用，非单方案特调）**：pdsp_zj 等用
>   `speller/algebra` 转换音节编码的方案，插件 beam 的音节格此前靠码形串匹配
>   词典规范读音，拿不到 prism 的「输入码→规范读音」映射 → 整句无 LLM 句。
>   新增 `cpp/llm_algebra.{h,cc}`（读方案已解析的
>   `build/<id>.schema.yaml` 的 `speller/algebra`，复刻 librime
>   `Projection::Apply(Script*)`：xform/derive/erase/abbrev/fuzz/xlit、
>   捕获/交替/量词/前瞻后顾/`\L\U\E` 替换格式）；`llm_dict_lex` 产出
>   「输入拼写→规范读音+类型」投影边表（缓存 v7，键含 algebra 规则指纹）；
>   beam 自建音节格按投影边建边（trie 仍按规范读音，类型 0 正常 / 1 简拼 /
>   2 模糊）。拼读双拼 117 条 xform、小鹤双拼、带调 terra 均通用；rime_ice/
>   luna（纯 derive/abbrev，无 xform/xlit）不触发投影，保持编译期表零扰动。
> - 安装器：`schema-add` / 剥离 / 重建判据共用 `$SOURCE_COMP_RX`，剥净源码版
>   `- llm_filter` 与 `- llm_pkeys`（含行尾注释；此前漏剥 `llm_pkeys` → 每次
>   建引擎报 `error creating processor`）；`model_path` 注释默认名改
>   `chime12l-q4km.gguf`；`test_gui.ps1` 默认模型名与 bench 模型路径同步。
> - 验证：沙箱无头打字（word/sent × pdsp / pdsp_zj / rime_ice / luna_pinyin，
>   另以源码版 `rime.dll` 1.17.0 作第二底座复跑）全部 rc=0、无 SEH；algebra
>   投影实测 `pdsp_zj` 整句 `jntitiqjenblcm` → 今天天气真不错（100.0%）、
>   67890（`KEY 6` 前缀 6 字 + 剩码重组、`KEY 0` 钳整句）、反引号精算提交；
>   小鹤双拼 `jbtmtmqivfbuco`、带调 terra `jintiantianqizhenbucuo` 同过；
>   冒烟 17 项断言全过（`beam_filter` 28/28、`cloud` 14/14、`pkeys` 30/30、
>   `dict_lex` 13/13、`live_passthrough` 15/15、`sent_rank` 11/11 …）。
> - DLL `8a5c7df7`（6,267,904 B）；`llm_filter.lua` `385548e2`；
>   `llm_processor.lua` `e567031d`；`install_plugin.ps1` `b6ab8377`。
> - **已知边界**（未改，待定）：① algebra 正则支持常见子集（不支持的反向引用/
>   条件组/命名组等使整条投影加载失败 → 回退不投影，保持旧行为）；② pdsp 受
>   `max_code_length: 4` 顶屏限制，整句模式只能出 2 字词；③ 字词模式 CE 为逐
>   token 求和，多 token 词（如 `zhenbucuo`→真不错）天然输给单字（两版同构的
>   设计特性，单 token 词不受影响）；④ 模型缺失时每键重试加载、W 记
>   `not_ready`（契约的 `model_failed` + 5s 冷却插件版未实现）；⑤
>   `test_gui.ps1` 断言停在 12-10 前的参数行（`max_tokens`/`ce_budget`），G1
>   起崩溃，待重写；⑥ `lua_host.exe` 跑 beam 族冒烟时断言全过后在进程退出段
>   崩溃（HEAD 版 DLL 同样复现，非本轮回归）。
>
> **2026-12-16 修复提示条与候选窗未对齐（与源码 v2026.12.16-7 同步）**——
> - 候选窗窗口矩形四周含分层窗阴影/边框外边距（`offsetX/offsetY`），此前按
>   窗口矩形锚定导致提示条左偏、间距偏大；现按同一公式扣掉四周边距，与
>   可见候选框左对齐并紧贴。验证：`smoke_cloud` 14/14 通过；DLL `bad3f465`
>   （6,179,840 B）；lua 未变 `dac9c016`。
>
> **2026-12-16 修复异步提示条不可见（`UpdateLayeredWindow` 传 NULL 尺寸）
> （与源码 v2026.12.16-6 同步）**——
> - v2026.12.16-5 样式统一时 `UpdateLayeredWindow` 传了 `pptDst/psize = NULL`：
>   分层窗创建时表面 0x0，`SetWindowPos` 不改变分层表面 → ULW 返回 TRUE 但
>   不绘制（提示条消失，后台精算与选重键仍正常）。现显式传
>   `GetWindowRect` 的位置与 `(win_w, win_h)`，与候选窗 `_LayerUpdate` 口径一致。
> - 验证：最小 Win32 探针复现（NULL 尺寸无像素、显式尺寸正常）；`smoke_cloud`
>   14/14 通过；DLL `489f93b2`（6,179,840 B）；lua 未变 `dac9c016`。
>
> **2026-12-16 异步重算提示条样式与候选框统一（与源码 v2026.12.16-5 同步）**——
> - 插件版 `rime_llm.dll` 独立提示条改为分层窗 + GDI+，读取 Rime 用户目录
>   `build/weasel.yaml`（`RIME_LLM_WEASEL_STYLE_YAML` 可覆盖）的
>   `style/` 与配色方案（`color_scheme` 的 `back_color` / `border_color` /
>   `candidate_text_color` / `shadow_color`，布局 `border` / `margin_x/y` /
>   `round_corner` / `shadow_*` / `font_face` / `font_point`），与候选框同款
>   视觉；lua 新增 `llm.weasel_style_dir = llm_user_dir()`（旧 DLL 忽略）。
> - 验证：`smoke_cloud` 14/14 通过；DLL `a1953692`（6,179,840 B）、
>   `llm_filter.lua` `dac9c016`。
>
> **2026-12-16 纠错编辑边：合法窗口放开 + 先验惩罚（与源码 v2026.12.16-3 同步）**——
> - `RIME_LLM_CORR_VALIDWIN` 默认 0（放开合法窗口），新增
>   `RIME_LLM_CORR_VALID_PEN` 默认 1.0 nats（合法窗口纠错边额外先验惩罚，
>   避免无错解释被压过）。`cpp/llm_beam.cc` 同构。
> - 验证：源码沙箱合法窗口错码集（40 替换/40 插入/40 删除 + 60 干净）：
>   合法替换 0→19/40、合法插入 18→21/40、合法删除 3→18/40，干净集 52/60
>   与关闭态一致（100 句 86/100 不降）；`smoke_cloud` 14/14 通过；
>   `rime_llm.dll` `b635f903`（6,145,536 B）；lua 未变。
>
> **2026-12-16 纠错编辑边扩展：漏键 / 多键（与源码 v2026.12.16-2 同步）**——
> - `cpp/llm_beam.cc` 的自动全量精算纠错通道新增漏键（少打一字母）/ 多键
>   （多打一字母）编辑边：与替换/换位并列、只从非法窗口生成、独立每位置配额
>   `RIME_LLM_CORR_MAXE_DI`（默认 6）；概率 `RIME_LLM_CORR_PMISS`（默认
>   0.012）/ `RIME_LLM_CORR_PEXTRA`（默认 0.008），0 = 关闭；整窗可切分守卫
>   （仅 ≥2 字母音节）防止跨音节折叠误纠。不做模糊音。
> - 验证：`smoke_cloud` 14/14 通过；源码沙箱 A/B 漏键 9→23/42、多键
>   0→25/42、干净集无新增误纠；`rime_llm.dll` `9c9f071f`（6,144,512 B）；
>   lua 未变。
>
> **2026-12-15 控制台移除束宽配置项（与源码 v2026.12.15-9 同步）**——
> - 安装器 GUI 删掉「组句束宽」输入行（推理规模组只留 CPU 线程数）；配置键
>   `sent_beam` 仍合法，**默认 4**，仅方案 yaml 手改生效；安装器读取方案时
>   保留文件原值、保存时原样回写（不再钳 [4,8]）。无需重编 DLL/lua。
>
> **2026-12-15 异步计算条开关 `cloud_hint`（与源码 v2026.12.15-8 同步）**——
> - 方案键 `llm_rerank/cloud_hint`（缺键默认 true；仅整句模式显示/生效）：
>   false = 只隐藏独立精算提示条，后台自动精算与精算选重键照常；两版 GUI
>   触发条件组新增「异步计算条」复选框（仅整句模式显示）；`llm_filter.lua`
>   每键读取并经新桥 `llm.cloud_set_hint_enabled` 同步到 `rime_llm.dll`；
>   `RIME_LLM_CLOUD_HINT=0` 兼容旧 A/B 旋钮。
> - 验证：`smoke_cloud` **14/14**（含导出与开关、缺键默认不阻断调度）、
>   `smoke_pkeys` 30/30；安装器布局自检相交 0；DLL `fd1abe6a`（6,132,736 B）、
>   `llm_filter.lua` `25d960a3`、`llm_processor.lua` `9aebefef`。
>
> **2026-12-15 自动全量精算 + 隐藏槽位 + 独立提示条（与源码 v2026.12.15-7 同步）**——
> - 每键常规 beam 排序后，后台自动调度 beam10 全量精算（`Beam::RunFull` 冷搜
>   整码、不读/不写增量缓存、纠错并入）；结果只存隐藏槽位，**常规候选框
>   与首选不动**。桥导出 `llm.cloud_rebeam_submit/query/reset` + 后台 worker
>   （停顿合并 `RIME_LLM_CLOUD_QUIET_MS` 默认 100ms、取消/deadline 默认 1000ms）。
> - `rebeam_key` 改为额外选重键：**缺键默认反引号 `` ` ``**；显式空串关闭；
>   就绪按该键提交精算句（临时单候选菜单）；计算中吞键不等待；下一普通键
>   照常处理并取消旧任务。`RIME_LLM_REBEAM=0` 关闭。
> - 独立提示条：`rime_llm.dll` 内置无焦点/不可点击 GDI 小窗（不占常规候选框），
>   计算中 `⟳ 精算中…`，就绪且与首选不同显示 `` ` 精算：<句> ``；与首选相同
>   隐藏；`RIME_LLM_CLOUD_HINT=0` 可关。
> - 验证：`smoke_cloud` **11/11**、`smoke_pkeys` **30/30**、`smoke_sent_rank`
>   11/11、`smoke_beam_filter` 28/28、`smoke_ce_bias`/`smoke_lua_filter`/
>   `smoke_sentence_mode`/`smoke_async`/`smoke_live_passthrough`/`smoke_ce4` 通过；
>   `rime_llm.dll` `a10aeab3`（6,132,224 B）；`llm_filter.lua` `c344a56a`、
>   `llm_processor.lua` `9aebefef`。
>
> **2026-12-15 精确化单字 tier 三档：-1 无读音证据不再当整读层（与源码同步）**——
> - 根因：`single_char_exact_reading` 返回三态（1=整读 / 0=前缀 / -1=无证据）；
>   旧逻辑把 -1 当 tier0（整读层）。1 码输入时真实汉字全是前缀层 tier1，
>   表外/多音表未收字（如 `d` 的 屌/石/丼）返回 -1 → 全部插到最前。
> - 修复：`single_char_tier_class()` 返回 0=整读 / 1=前缀 / 2=无读音证据；
>   排序只把 0 提前为整读层，1/2 同层按引擎序混排；`p` 调试标签仅标 1；
>   表路径（syll_chars）保持原判定，仅 fallback 三档化。
> - `smoke_sent_rank.lua` 新增 E1/E2 回归（无 syll 表 fallback：-1 不顶前缀层前、
>   整读仍最先）；`smoke_sent_rank` 11/11、`smoke_beam_filter` 28/28、
>   `smoke_ce_bias`/`smoke_lua_filter` OK。
>
> **2026-12-15 修复整句模式 1 码 emoji 影子候选插到最前（与源码同步）**——
> - 根因：`simplifier@emoji` 产出 ShadowCandidate（显示文本为 emoji 单码点，
>   start/end 继承原词）。1 码输入真实汉字读音是 slice 前缀 → tier1；emoji
>   文本不在读音表 → `single_char_exact_reading` 返回 -1 → 误判 tier0 整读层
>   （排序链 tier 先于 CE）→ emoji 全部排到最前。
> - 修复：新增 `cand_evidence_text(c)`（`uniquified/shadow/simplified` 用
>   `c:get_genuines()` 剥真身文本），tier 判定、CE tokenize/读音支持/补算队列
>   与评分查表统一用证据文本；emoji 与真身同层同证据、稳定排序紧邻真身。
> - `smoke_sent_rank.lua` 新增 D1 回归（mock 影子 🈶→有，1 码 y，断言 emoji
>   不插到真身之前）；`smoke_sent_rank` 9/9、`smoke_beam_filter` 28/28 等全过。
>
> **2026-12-15 上文管理简化 + 恢复已确认段作临时上下文（已推送）**——
> - 删除恒假旧管线（ngram 组句 / 前缀软确认 / 句子 CE / native_sent /
>   prefix_dyn）与旧统一回退（`RIME_LLM_CTX_UNIFIED/CAP/ANCHOR`、`min_tokens`）；
>   统一规则只保留「≤1 字 →「。」锚，否则裸用」。
> - 已确认段（kSelected/kConfirmed）作临时上下文：字词 CE 通过 prefix 参数、
>   beam 通过上下文拼接（与源码同源）；异步指纹含前缀（`\x1c`）。
> - processor/filter 每键上下文快照缓存（消除 prepare/score 读取竞态）；
>   `get_ctx_used` 进程全局移除（改用 beam / score / snap 的 `ctx_used`）；
>   异步预解码改单例工作线程 + 最新请求槽；共享纯逻辑头 `cpp/llm_ctx_common.h`
>   （CMake 在本机校验与源码仓 SHA1 一致）。
> - 删除退役冒烟（smoke_ngram_group / smoke_prefix_* / dyn_cases）；
>   `smoke_beam_filter` 28/28、`smoke_sent_rank` 8/8、`smoke_async` ALL PASS、
>   `smoke_pkeys` 30/30、`smoke_ce_bias` / `smoke_sentence_mode` / `smoke_lua_filter`
>   OK；`rime_llm.dll` = `890d0ba0`（6,107,648 B）。
>
> **2026-12-15 整句模式不限输入编码 + 控制台布局调整（已推送）**——
> - 整句模式（音码/形码整句）**不再限制输入编码长度**：原锁定
>   `code_pattern='.{2,}'` 取消，整句模式忽略该键（1 码起也参与 LLM beam
>   推理）；插件 `llm_filter.lua` 移除 `#code >= 2` 门，源码 `llm_filter.cc`
>   门改为 `!g_sentence_mode`。
> - 控制台 GUI（两版同步）：**模式行移到触发条件组最前**；`编码匹配`
>   输入项改为**仅字词模式显示**（整句模式隐藏且不生效），切模式不再改写
>   其文本；整句模式显示全量重算键 + 第二句阈值。
> - 验证：`smoke_beam_filter` **28/28**（新增 A5：mock code_pattern='.{2,}'
>   下 1 码输入 `w` 仍触发推理）；源码 probe 单码 `w`/`n`/`wo` beam 实跑
>   （W 行/调试确认 sents=4）。
>
> **2026-12-15 第二句显示阈值配置化（`sent_c2_tau`）+ 两项仅整句显示（已推送）**——
> - 方案键 `llm_rerank/sent_c2_tau`（第二句自身概率 p2 ≥ 阈值才显示；默认
>   **0.01**，值域 **0-1**，缺键回落 env `RIME_LLM_SENT_C2_TAU`/`_G.llm_sent_c2_tau`
>   测试覆盖→0.01）；lua `llm_filter.lua` 每调用读配置（`get_double` 守卫）。
> - 安装器 GUI 触发条件组新增「第二句阈值(0-1)」输入框；「全量重算键」与
>   「第二句阈值」均改为**仅整句模式显示**（字词档整行隐藏，值保留）。
> - 同步更新 `smoke_beam_filter` 配置路径断言（共 27/27）。
>
> **2026-12-15 已同步源码 v2026.12.15-2：删除句末闭合项（wx1000 消融退化 0.1pp）**——
> - 源码版 wx1000 A/B（当前构建、beam4、逐句 32-token 上文、1000 句）：
>   开 927/1000（SER 7.30%）vs 关 926/1000（SER 7.40%），净 +1 句（0.1pp），
>   按用户令整项删除。插件镜像 `cpp/llm_beam.cc` 移除 `pos==n` 闭合项及
>   `closure_ids`/`cids`（含 `RIME_LLM_SENT_CLOSE1` 单 token 降权）。
> - `rime_llm.dll` = **`9eccf4c9`**（已同步 `user\`）；`smoke_beam_filter`
>   25/25（B1 首选随之为 `今天天气这么`）、`smoke_sent_rank` 8/8。
>
> **2026-12-15 同步源码 v2026.12.15-1（rebeam_key 配置键 + 调试协议 v11 + comment/文案对齐；提交 `a02dfe8` 已推送）**：
> - **全量重算键配置化**：方案 `llm_rerank/rebeam_key`（单键字符或 Rime
>   键名，支持 `Control+grave` 等修饰；**空/缺键 = 不开启全量重算**）。
>   `llm_processor.lua` 每键读配置并匹配键码/修饰；env 兼容
>   `RIME_LLM_REBEAM=1`（默认反引号 `` ` ``）/`0`（关）/其它值（键 spec）；
>   `_G.llm_rebeam=true` 保留为冒烟钩子。纠错编辑边仍并入全量重算；旧
>   `correction` 配置键退场（插件侧原本只保留 env `RIME_LLM_IDLE_CORR`）。
> - **实时调试协议 v11**（追加式，旧查看器兼容）：直通 C 行补齐实际排序键
>   （`ce/ce1..3/tailw` + `span/comp/cov`，f26-28）；B 行尾追第二句
>   `s2_text|s2_p|s2_shown`；L 行直通发实测耗时 + 实际推理上文尾；字词 C
>   行尾追 A5 惩罚 `qterm`（f29）；查看器解析并显示（词列 `L<span>[c]`、
>   B 事件候选2 行、总分 `(A5 …)` 尾注）。
> - **直通候选 comment 只留排序键**：`L<span>[c][p] CE..` / `CE-`
>   （不再写 `*` / `b/f/u`）。
> - **安装器 GUI**：触发条件组新增「全量重算键」输入框（读写 `rebeam_key`，
>   空写注释占位）；CPU 线程数钳 [1,本机逻辑核]（空/0→4）；`sent_beam`/
>   模式/CE/调试文案对齐源码（beam10 重算、2sn 第二句、CE 固定 32 行/步、
>   隐藏模型路径）。
> - 验证：`smoke_live_passthrough` 15/15、`smoke_pkeys` 30/30（含 rebeam_key
>   解析 8 项）、`smoke_beam_filter` 25/25、`smoke_sent_rank` 8/8、
>   `smoke_lua_filter` OK、CLI schema-add 保留 `rebeam_key`。
>
> **2026-12-14 晚 句/词排序收口第二轮（同步源码版 §7l；已提交推送）**：
> - **单字 tier 无表 fallback**：`syll_chars.tsv` 缺失（如 rime_ice）时
>   用 `Beam::SingleCharExactReading`（新桥 `llm.single_char_exact_reading`）
>   判：读音拼接 == slice → 整读；读音与 slice 互为前缀 → tier1；
>   表内无该字/读音对不上/未就绪 → 不判（保持引擎序）。表存在仍走
>   `syll_judge`；`RIME_LLM_TIER_FALLBACK=0` / `RIME_LLM_EXACT_TIER=0` 关。
> - **排序触发解耦 rank_words**：删除 `#rw > 0` 门，beam 成功即可走
>   span→comp→tier→cov→CE→引擎序（hit/rank 早已退出排序）。
> - **CESTEPS 默认 3→2**（树模型已删；45 词 contextual bench + 10 长句
>   fresh-process 对照 2 vs 3 菜单 0/55 差异、top1 全同，省一步 decode）。
> - **调试 comment 的 CE 偏置 b** 不再硬编码 0（debug 模式加载
>   `ce_bias_table/ce_share_table`；仅诊断，不参与默认直通排序）。
> - 插件的 CE 补算仍为同步 `llm.score` 批算（已知偏差），队列优先级
>   修正（注入词优先）在源码版落地；插件与源码版候选序非严格逐位一致。
> - 本批提交 `def1eca`（代码/lua/dll/冒烟）+ `909ce1e`（README），已推送
>   origin/master；`rime_llm.dll` = `94e08e9f`（lua 已同步）；冒烟
>   `smoke_sent_rank` 8/8、`smoke_beam_filter` 25/25、`smoke_pkeys` 22/22、
>   `smoke_live_passthrough` 13/13、`smoke_dict_lex` 13/13、
>   `smoke_prior_rewrite` 6/6，回归 beam/parity/uf/sentence_mode/ce_bias OK
>   （lua_host 收尾 rc=139 既有）。
>
> **2026-12-14 候选 2 显示门 + 组句 comment 概率 + 纠错并入全量重算 + cpp 池 768（同步源码；本地未提交）**：
> - **候选 2 显示门**（源码同构；用户令「不标定」，**同日修订：门改第二句
>   自身概率、取消首句判断**）：第二句概率 **<1% 不显示**（≥1% 才放）——
>   <1% 的第二句是束搜索边缘假设（首选句近满信时尤甚），正是「不合理第二
>   句」的主体。实现 = 既有 C2_TAU 门默认 0→**0.01**；
>   `_G.llm_sent_c2_tau` / env `RIME_LLM_SENT_C2_TAU` 覆盖（0 = 恒显示
>   旧行为）。源码侧 A/B 40 句触发 30%，被隐的正是「文物保护单为」类
>   不合理第二句。
> - **组句候选 comment 显示该句概率**（用户令）：候选 1/第二句/第三句
>   comment = "98.6%" 样式（sp 缺失→空；源码侧纠错替换句不带）。
> - **纠错并入反引号全量重算**（源码同构；12-09 编辑边通道完整移植到
>   cpp——typo 表/非法窗口编辑边/edits 记账/同分取少编辑）：`` ` `` 重算
>   时开编辑边（邻键替换/换位），Run 后 RAII 恢复——按键路径零编辑边。
>   `RIME_LLM_REBEAM_CORR=0` 关（形码恒不启用）；W flags 追加 `rbc`。
>   源码侧错码冒烟：corr 臂候选 1 = 正确句（extra_edges=50）vs nocorr 臂
>   未纠正，开销 ≈+3ms/整行。分配策略 p2/p3 与按键内预算纠错
>   （CorrectionRun）未移植（重算不需要）。
> - **cpp seq 池 768**：`kMaxSeqs_rt()`（env `RIME_LLM_SEQ_MAX`
>   [256,1024]）+ **ctx `cparams.n_seq_max` 同抬**——只抬 beam 池不抬
>   ctx n_seq_max 会 AllocSeq 越界崩（本批实测）。mirror `build/`（/MD）
>   已随 `LLAMA_MAX_SEQ 1024` 重编；**插件链 build-mt（/MT）必 LNK2038
>   运行时不匹配**，CMake 固定指 build/。
> - **单字排序修复（2026-12-14 用户报障「kuan 的宽翻页、单字不按词频」，
>   源码同构）**：根因 = **词表外字 tokenize 成 unk 单 token**（Chime unk
>   id=1 属性位没标），CE1(unk)=9.32 恒定 < 常用字（宽 11.23）→ 层内
>   「CE 升序」键把全部生僻/异体字顶到常用字前（luna 无上文 kuan 宽@23
>   埋两页；带上文 CE 正常宽@1）。修复 = **unk/byte 后备不算 CE 证据**：
>   源码 CE1/ce1_sum/补算批三处守卫；插件 = lua 补算批 tok_count 守卫 +
>   桥 `lua_score` unk 候选置 **-1e9 哨兵**（lua `v > -1e9` 自然跳过 →
>   cov=0 保持引擎原序）。**源码侧 kuan 复测被打断未验**。
> - `rime_llm.dll` = **`9BE62695`**（6,214,656 B）已同步 `user\`；lua 两件
>   语法过；冒烟：`smoke_beam_filter` **30/30**（A3 门语义 + A3z/A3d
>   comment 概率断言 + A3b 门关 `_G.llm_sent_c2_tau=0`）、`smoke_pkeys`
>   **22/22**、`smoke_sent_rank` 8/8、回归 14 件 OK（rc=139 teardown 既有
>   已知）。**sentence_p 口径修订**（dll 重编原因之一）：comment 实测发现
>   旧口径（终态快照纯 lm 权重）在简拼混拼下与排序倒挂（jttqzm 候选 1
>   5.7% < 候选 2 14.9% 而总分 top 胜）→ 改终态 active 集 total()（与排
>   序同口径）求质量占比，两版同构（修订后复测 48.5%/35.4% 自洽）。
>   跨音节换位调研结论（用户令先研究）：真实打字会出现——换位以异手为
>   主，真实文本异手对 P(跨音节) =27.9% → ≈换位错 28%/全部错误 ~2%；
>   换位边每音节边界一条、代价小，待立项（详见源码侧 memory §28c/§七）。
>
> **2026-12-14 排序机制收口（与源码 v2026.12.14-1/-2 同批，已提交）**：
> - **删树模型（LTR）全套**：`cpp/ltr_model.h`、`llm.ltr_score` 桥与注册、
>   lua 的 LTR 特征/排序分支、`smoke_ltr.lua`（H1–H5 断言退役）。
> - **排序最终链**：span 降序 → comp（精确/联想）→ tier（仅单字）→
>   cov（有无 CE 证据）→ 加权 CE 升序 → 引擎序。`hit/rank`（beam 词表
>   名次）与 `istop`（beam 首选句）退出排序（hit/rank 仍用于协议/诊断，
>   `*` 仍作调试标签）。
> - **无上文不吃 CE**：上文字符 ≤1（统一规则下 = 「。」锚）时词候选不算
>   CE（cov 全 0 → 单字层 = 引擎序）；beam 整句照常（需「。」锚）。依据：
>   t2s 显示形态下 luna 93 码无上文普查，引擎序 top1 86/mean 2.129 优于
>   CE+istop 82/2.215；雾凇 rime_ice 两臂逐码一致。A/B：
>   `RIME_LLM_SENT_NOC_CE=1` 恢复旧行为。
> - 调试 comment 仍可用（`L<span>[c][p][*] CE.. b.. f.. u..` / 句子
>   `P<概率> S sc.. CE..`），`RIME_LLM_SENT_CLOSE1` 单 token 闭合项 0.5
>   （2026-12-15 随闭合项整项删除）、
>   异手门 `RIME_LLM_CORR_TRANS_HAND`、音节对边（跨音节换位）同批落地。
> - 冒烟：beam_filter 25/25、sent_rank 8/8、pkeys/dict_lex/beam/beam_uf 全过。
>
> **2026-12-13 整句同步源码 12.13 系列（12.13-1/-4/-7；本地未提交）**：
> - **槽位 3sp→2sn**（源码 12.13-1 同构）：自信前缀槽/槽3/τ 规则退役，
>   默认 = 首句 + 第二句（缺失不回退前缀）；档位语法对齐
>   `1/2s/2sn/3ss/3sc`，旧前缀档 `2p/3sp/3ps` 语义并入；补
>   `RIME_LLM_SENT_C2_TAU`（0.0）/`C2_RATIO`（1e9）/`S3_TAU`（0.0）。
> - **手写层内排序链补 CE 键**（源码 12.10 方案 A + 12.13-4 生效链同构）：
>   span 降序 → comp → tier → **istop（beam 首选恒层内第一）→ cov 降序 →
>   加权 CE 升序** → hit → beam 名次。CE 证据 = 一次同步评分（≤32 行，
>   路径前缀走 C++ 免费行）；`RIME_LLM_SENT_FREECE`（默认开）、
>   `RIME_LLM_SENT_CESTEPS`（默认 3：2=只收 2-token、3/4=全部 2+ token）、
>   `RIME_LLM_SENT_CE_MAXQ`（32）。已知偏差：源码单 token CE1 取 ctx 根行
>   恒零成本，插件经批 decode（多数单 token 已是路径前缀免费行）。
> - **LTR 退役默认关**（源码 12.13-4 同构）：`_G.llm_sent_ltr=true` 或
>   `RIME_LLM_SENT_LTR=1` 重开；62 维模型与特征代码保留。
> - **默认束宽 6→4**（源码 12.13-7 同构）：lua 回落、`cfg.sent_beam or 6`
>   →4、C++ Init env 兜底 8→4；安装器 PARAM_DEFAULTS/slotBeam/tooltip。
> - **字词 CE 预算 20→32**（源码 12.13-4 同构；CE1-3 三步不变）。
> - **67890 长度键**（源码 12.13-1 同构）：llm_processor 数字 6/7/8/9/0 =
>   提交首句前 6-10 字（>句长钳整句）；filter beam 落地写快照（首选句 +
>   逐字码字节偏移——词终点精确、多字词内音节 DP 切分复用 syll_split）+
>   每调用 bump 代次；临时单候选菜单 = librime-lua `Translation` 协程翻译
>   器等价 FifoTranslation + `confirm_current_selection` 部分提交；菜单
>   过滤剔「恰为首句前 6-10 字」候选；`RIME_LLM_PKEYS=0` 关。
>   **差距项**：源码 `RimeGetCandidatePkeys` 蓝字高亮是 weasel TSF C API，
>   插件跑官方 weasel 无此通道——6-0 可用无高亮。
> - **反引号全量重算键**（源码 12.13-7 同构；**2026-12-14 用户令默认关**——
>   价值分析：错误句条件命中 wiki ~10% / wx1000 ~23%，同键位成本候选 2
>   选择 21% 必成、67890 前缀提交 0 额外键且剩余重算 >95%；代码保留为
>   低频兜底）：组合态 ∧ 整句 ∧ 模型就绪
>   时 `` ` `` = 末段打回 kVoid + set_input 强制重译，filter 消费
>   `_G.llm_rebeam_pending` → 新桥导出 `llm.reset_cache()`（ResetCache 弃
>   增量缓存）+ beam8 跑本键，下一键正常束宽自动冷跑一次；W flags 追加
>   `rb`；`RIME_LLM_REBEAM=1` / `_G.llm_rebeam=true` 显式开启。
> - **2026-12-14 追加**：schema 读入钳 [4,8]→[4,32]（与源码钳位修复同步——
>   源码读入层 [4,8] 残留曾把 b12/b16 扫描臂静默钳回 8，引擎自报实证；
>   GUI 参数行仍钳 [4,8]）。
> - `rime_llm.dll` = `570fa34a`（6,197,760 B）；冒烟全过：新增
>   smoke_pkeys 22/22、smoke_sent_rank 8/8（FREECE=0 / CESTEPS=0 两臂同），
>   smoke_beam_filter 27/27（2sn 断言更新），回归 beam/beam_parity/
>   beam_uf/beam_case/ltr/ce4/ce_bias/sentence_mode/lua_filter/
>   prefix_confirm/pair_key/async 全过。既有问题（非本批引入）：lua_host
>   进程收尾段访问违例 exit 139（HEAD 旧 dll 同样）；smoke_ngram_group
>   37 pass/10 fail（退役 ngram 档，HEAD 同样）。
>
> **上一版 2026-12-11 稀疏 head / CE_LSE 条件化 / beam 行扫描关闭（与源码版同步）**：
> - C++ beam 每步只请求 `edges[pos]` + 终态 `cids` 的 logits（镜像
>   `llama_set_logits_ids` gather 头），不再算满 36k 词表；CE/ctx 保持满 head。
>   `RIME_LLM_SPARSE_HEAD=0` 关。
> - beam/前缀 decode 关图内 CE_LSE（`RIME_LLM_CE_LSE_BEAM=0` 恢复）；
>   `kBeamRows` 默认关闭（`Result.paths` 恒空，宿主 36k 扫描纯废；
>   `RIME_LLM_BEAM_ROWS=1` 恢复）；CE2+CE3 自适应单批合并
>   （`RIME_LLM_MERGE23`）。
> - `rime_llm.dll` = `a0583fe7`（6,196,224 B）；smoke 全过：beam_filter 27/27、
>   live_passthrough 13/13、dict_lex 13/13、ltr、ce_bias、ce4、prior_rewrite 6/6、
>   beam_uf。
>
> **上一版 2026-12-10 llama.cpp 升级（与源码版同步）**：依赖镜像升到 `758aae5ae`
> （2026-12-10，1.1.1-dev / ggml 1.2.0）；`rime_llm.dll` 与 `bin/bench_threads.exe`
> 重链新库（CE_LSE 图内算子保留）。冒烟 `smoke_beam_filter` 27/27、
> `smoke_ltr` 逐位、`smoke_live_passthrough` 13/13、`smoke_dict_lex` 13/13。
>
> **上一版 2026-12-10 LTR 62 维模型 + 加宽参数化（与源码版同步）**：
> - `cpp/ltr_model.h` 换成 62 维模型（base36 + CE 分量 8 + 句子前缀质量族 16
>   + beam share 2；同终点 CE 分布 9 维按消融剔除），71 树；
>   `user/llm_filter.lua` 的 LTR 特征构造同步扩到 62 维（CE 分量走
>   `llm.get_ce3`，句子族用 `beam_dbg.sent_texts + sp`，share 用
>   `rank_words.share`）；`smoke_ltr` 改为新模型逐位对拍；
>   `smoke_beam_filter` 27/27。
> - 早段加宽参数化并默认 pos≤4（`RIME_LLM_BEAM_WIDEN_POS/SPREAD/MULT/
>   MARGIN`、`NOWIDEN`），与源码版同批。
>
> **上一版 2026-12-10 整句层内排序 + OOV 收窄（与源码版同步）**：
> - **层内重排扩到全窗口**：收集窗口内全部候选按 span 降序 → 精确在联想前
>   → 单字整读层 → beam 命中名次排序，层间顺序不变（12-09 只重排满覆盖）。
> - **OOV 生成收窄 + 不再恒尾**：C++ beam 的 OOV 池只收**完整全拼**词
>   （音节边全 type 0；零声母 a/e/o 需输入显式 `'`，`RIME_LLM_OOV_ZERO_APOS=0`
>   关；`rank_words` 不过滤——简拼照常提权）；Lua 侧 OOV 与同层候选一起排序
>   （直通与 FUSION 回退两路径都改）。
> - **调试协议 v10**（`user/llm_filter.lua` + `debug/llm_debug_view.ps1`）：
>   B 尾 `uf_on|uf_tick|uf_hits|uf_bonus|rank_n`、新 `U` 行、C 尾
>   `whit|wrank|wtier`、W flags `wr|uf`；查看器词列标签 `P1/B<n>/T1/◇`，
>   B/U 走合并流灰字事件。
> - **候选槽位 3sp（与源码版同步，2026-12-10 用户令）**：C++ beam 导出
>   `sentence_p`（每句置信），Lua 侧候选 = top 句 + **第二句** + **自信前缀**
>   （竖排候选框不再限制长句）；离线标定失败集 2p `steps198/actions203` →
>   3sp `129/135`，3ps 步数同但选第二句名次 +1。`_G.llm_sent_slots` 可覆盖
>   （1/2p/2s/3sp/3ps），`_G.llm_sent_c2_tau` 默认 0。OOV 默认开
>   （`RIME_LLM_OOV=0` 关）。
> - **方案 A / 免费 CE 扩面 / CE2 暂未移植（源码版先行）**：源码版 12-10
>   二轮把免费 CE 扩到**全部同起点候选**（单 token 取 ctx 根行 CE1、路径前缀
>   取每步绝对 CE），并默认对未覆盖的 2-token 候选批量补 CE2（≈6–20ms/键）；
>   wx1000 失败集步内名次 rank≥5 8→4、≥10 3→1（步数不变）。插件需要先把
>   beam `Result.paths`（token + 每步 CE）导出到 Lua，再实现层内 CE 比较与
>   2-token 补算；**当前插件仍保持「层内 beam 命中名次」口径**。源码版实测
>   结论：层间混排（非满覆盖排到满覆盖前）名次显著变差、步数不变，决定
>   **保持 span 降序分层**。
> - 冒烟：`smoke_beam_filter` **22/22**（A3/B2 改为 3sp 语义：全自信也显示
>   第二句、候选 3 = 前缀）、`smoke_live_passthrough` 13/13、
>   `smoke_beam_uf` 13/13。
>
> **2026-12-09 纠错研究（未发版，仅在源码 dev 树）**：错码容错实验（beam
> 编辑边/分配策略/Stage 1）只在源码版做，插件版**未移植**；定案（空闲时
> 单路径重打分）后再按「先插件后源码」同步。研究记录见
> `../llm-rerank-research/纠错研究-2026-12-09.md`。

> **2026-12-09 整句字词重排 + 用户词频进 beam（与源码版同步）**：
> - **满覆盖层 beam 排序**：类型分层（span / 精确-联想 / 单字整读）仍是
>   第一优先级；同层内 LLM beam 到的字词按 `rank_words`（每 span ≤8、
>   cap 64）名次前置，未命中保持引擎序；候选 1/2 仍置顶、OOV 恒尾
>   （12-10 起 OOV 改为与同层一起排序，见上）。
>   A/B `RIME_LLM_SENT_WORDRANK=0`。
> - **用户词频进 beam**：`llm.beam_uf_clear/put/erase/now` 把账本增量镜像
>   进 C++ beam，词级 token 边加 `β·log1p(eff(word,code))`（仅多字词、
>   单 token cap 6、β=2.0；空账本零扰动）。`_G.llm_beam_uf_ensure` 在 beam
>   前确保账本已载入、镜像代次对齐（整句模式不跑层1 查询，账本需显式 ensure）。
> - **整句提交恢复入账**（bump/tick；归因失败不整句入账）：只写账本，
>   层1 查询/CE/融合仍关，不会重现 fen/fei/fan 洪水。
> - 参数：`RIME_LLM_BEAM_USERFREQ`（1=开）/`_FREQ_BETA`（2.0）/
>   `_FREQ_CAP`（6）/`_FREQ_MINLEN`（2）。
> - 验证：smoke_beam_filter 20/20（E1/E2 改为 beam 词前置）、新增
>   smoke_beam_uf（空镜像基线 时间 → 注入 事件 → 清空回 时间）。

> **2026-12-06 整句引擎原生直通（与源码版同步）**：
> - **整句模式默认直通**：取消词频账本（层1 查询/整句提交入账）、CE 评分、
>   融合分排序、span 显示序重排——LLM 仅 **beam 组句（候选 1）+ 自信前缀
>   （候选 2）+ 短码满覆盖同台 + OOV 注入**，其余候选按**引擎原序原范围
>   整体透传**。真机「卡」主因（每键 CE + 150ms 预算等待 + 融合）一并去除；
>   层1 文本查账词频 boost（fen/fei/fan 单字洪水根因）结构性消失；候选框
>   首屏即终屏（CE 异步双段刷新根除）。W 行 `flags=nofreq`、调试窗
>   `S|engine_order`。
> - **回退开关**：`RIME_LLM_SENT_FUSION=1`（env）或 `_G.llm_sent_fusion=true`
>   → 旧融合管线（层1 词频 + CE + 融合序 + span 显示序）照常可用。
> - **账本**：2026-12-06 起整句模式不再查询层1/CE/融合；2026-12-09 起整句
>   提交**恢复 bump/tick**（用户词频作为 beam token 先验），查询路径仍关。
> - 验证：smoke_beam_filter 20/20（直通序 = 引擎序、beam 置顶/同台追加、
>   W ok+nofreq、FUSION 回退可用）+ smoke_beam / smoke_lua_filter /
>   smoke_sentence_mode / smoke_async / smoke_ce_bias / smoke_pair_key /
>   smoke_dict_lex（9/9）/ smoke_ce4 / smoke_beam_parity（输出与改前逐位
>   一致）。

> **2026-12-04 两版进度（与源码版同步）**：
> - **单 context 统一解码**：CE 与 beam 合并一个 llama 池
>   （n_ctx 4096 / n_seq_max 256，KV 192MiB；CE 分区 seq [0..63]、beam
>   分区 [64..255]，清池一律分区 scoped）——两池合一省 ~98MB，beam 不再
>   自建 context。
> - **统一上文规则**：上文字符 ≤1（含空）→ 垫「。」锚、≥1 token 裸用
>   （删 n==1 锚）——空上文窗口照常算 CE（不再 ctx_empty/freq_only）。
>   beam 与词 CE 共用同一上文序列（Step B 前缀交接：beam 根假设 seq_cp
>   自共享池 seq 0，不再自行 prefill）。
> - **OOV 注入候选列表（仅整句）**：beam 词边界候选（单/多 piece 回看拼
>   词，share 门 0.02、start==0、覆盖 4–12 字母、每 span ≤2、全局 ≤3、
>   多 piece 是首选句前缀拒注）注入 `llm_oov` 类型候选——词典缺词的低频
>   词也能上候选；显示序恒置菜单尾、词典候选永不位移。
> - **方案词典自动读音推导（方案使用者零配置）**：整句模式首键从方案
>   `script_translator` 词典（dict.yaml）自动推导 beam 读音表换上
>   （`llm.dict_lex`）。带调拼音（地球拼音）/ 方言拼音（吴语 wugniu）/ 
>   形码方案全自动；无调全拼（luna 类）判据不过自动保持编译期表，
>   **零扰动**；切方案自动还原（F4 互切共享一个 Beam 单例）。缓存
>   `llm_rerank/<方案>/beam_lex.bin`（dict 路径+mtime+size+词表键）。
>   简繁处理（2026-12-08）：词典侧**繁→简归一化**（OpenCC TSCharacters
>   构建期资产）后再推导，token 侧同样归一化——繁体词典的**词级**读音也
>   能直接命中（wugniu word 命中 6.7%→14.2%）；同形多源码全保留，由输入码
>   + LM 消歧。缓存 `beam_lex.bin` 头含 T2S 表指纹（表变自动失效）。
>   候选类型判定（2026-12-08）：`cand_is_sentence/completion` 的类型剥壳
>   加 `"simplified"`——繁体词典 + simplifier 方案（吴语）否则满覆盖
>   `Sentence` 被当成满覆盖词，LLM 句不置顶（源码版同款修复）。
>   带调词表判据同轮加「普通话形」门：剥调后音节 ∈ 编译期音节集 ≥90%
>   才做投影过滤——粤拼等带调异体系不套普通话读音集。
>   已知边界：插件版无 RimeLattice，带调方案的**调键打法**（`- / < \`）需
>   speller 改数字调（`1-5`）才可达 beam；吴拼等纯字母码方案无此限制。
> - **整句先验两张用户可编辑表（2026-12-08 同步移植）**：`sentence_bias.tsv`
>   读音/词级偏置（`LexEntry.prior` → trie 边 chan；全拼类走 `ApplyPriors`
>   只覆盖先验不换表）+ `sentence_rewrites.tsv` 异形词终态改写
>   （`llm.set_rewrites`；形码不加载）。资源随仓库 `data/rime_llm/` 分发，
>   安装器播种到 `%APPDATA%\Rime\rime_llm\`（缺失才写）。缓存 **v6** 带先验
>   表签名；详见下文「源码版先验表在插件版的实现」。
> - beam walk 状态记忆化 + seq 池耗尽优雅降级（长码冷键不再断言崩溃）。
> - 验证：smoke_beam / smoke_beam_filter（13/13）/ smoke_beam_parity
>   （增量 vs 全量逐位一致）/ smoke_dict_lex（13/13：luna kept、terra
>   applied + 带调码出句、缓存命中、luna 还原、wugniu applied +
>   `meqchij→默契`、合成繁体词典 `時間/時間` → 简体 token 词级命中 +
>   `zyci→时间`、还原）/ smoke_prior_rewrite（6/6：自定义改写生效与清空恢复、
>   luna kept + priors、缓存 v6 先验签名命中、形码 t2s=false 且传偏置路径
>   仍 prior=0）。

> **2026-12-03 两版进度**：
> - **CE 口径已同步**：插件版与源码版一致 = **CE1–3 + 尾长项**
>   （`L = c1 + 1.10·c2 + 0.60·c3 + 0.20·max(0, ntok−3)`；**2026-12-07
>   用户令去 CE4**，省 1/3 CE decode），准入 =
>   层 1 序前 **20 个候选（固定，2026-12-10 退出配置面；CE2+CE3 两步、
>   每步 20 行）** + 所有 CE 免费候选
>   （1 token 或所需前缀行已算）。旧键 `ce_cands` / `ce_budget` /
>   `max_candidates` 只兼容读取、不再生效；KV `n_ctx 2048` / `n_seq_max 64`。
> - **整句模式只有一种（2026-12-03 晚定案）**：`sentence_mode` 开 = **LLM
>   Route A beam**——候选 1 = 首选句，候选 2 = 不全自信时的最长自信前缀
>   （全自信只显示候选 1）。**ngram 两档（旧模式 2/3）已退役**：旧方案残留的
>   `ngram_group` / `prefix_confirm` 读取端忽略，安装器 GUI 只剩
>   「字词 / 整句（LLM Beam 组句）」两档。插件版无 RimeLattice，音节格自建
>   （全拼 + 简拼）。退役原因之一：旧机器上 `ngram_group: true` + 万象资产
>   缺失 → 整键跳过 LLM、候选退回引擎原序（真机 `weishenru` 报障）。
> - 配置键：两版都写 `sent_beam`（2026-12-07）；`ce_cands` / `max_tokens` 已退出两版 GUI
>   （字词 CE 固定 20 行/步，2026-12-10）。

> **2026-12-05/06 CPU 优化轮（插件版移植）**：
> - **beam+CE step1 合批已移植（默认关）**：`llm.beam_sentences(code, ctx,
>   cand_texts)` 新增可选第 3 参（lua 收集池文本）——C++ 预计划评分窗
>   step1 行（去重首 token、seq_cp worker seq、cap 16）搭 beam 首位置
>   decode，抓取 (max,lse,logits) 经 `g_last_handed` → AsyncTask 交
>   worker；score_batch Step2 对命中行零 decode、缺行补 decode 兜底、
>   ctx 防御比对（不匹配整组弃用）。**A/B 判负默认关**：免费行扩容后
>   CE decode 行已近零（r2=0-4、多数键 r2=0 全 beam-hit、r3=0），合批
>   净增 +3ms/键——`RIME_LLM_CE_MERGE=1` 才启用（源码版同款开关，结论
>   与 PHASE 数据见源码仓 `memory/ce-merge-20261205.md`）。
> - 插件 dll 构建于非 VNNI llama.cpp 镜像（VNNI 已放弃，结论存档见源
>   码仓 memory；发版构建无按 CPU 定制问题）。验证：smoke_beam_filter
>   13/13（无回归）+ smoke_beam.lua 补第 3 参（合批路径冒烟，句子质量
>   不变）。**构建注意**：`cmake --build build --config Release --target
>   rime_llm`——不带 `--target` 会碰 `rime_llm_cuda` 残留目标（GPU 版
>   退役后未清，LNK1181）。

## 快速开始（以朙月拼音为例，约 5 分钟）

> 目标：让 **朙月拼音 `luna_pinyin`**（Rime 自带默认方案）用上 LLM 候选重排。换别的方案同理：第 5 步的「编码匹配」按该方案的码长改。

1. **装官方小狼毫** —— 本插件默认跑在官方 `rime.dll` 上：<https://rime.im/download/>（装完确认能打字）。**2026-12-01 起原生 sentence 路径**需把 `rime.dll` 换成同源 librime 构建（含 octagram + lua 绑定；只换 librime、不重装 Weasel）；旧自研引擎路径仍可用官方 DLL。
2. **双击 `installer\install_plugin.bat`** —— 下载/克隆本仓库后跑它（会自动请求管理员）。
3. **方案接入**：`方案文件` 选 **`luna_pinyin.schema.yaml（程序）`**（带「（程序）」= 小狼毫自带的预装方案；保存时会先复制到用户文件夹再改，原件不动）。
4. **下模型**：`总控` → 模型路径留默认 → 点 **『下载模型』**（约 144.5 MB，`chime12l-q4km.gguf`，GitHub Release 断点续传；中断了再点一次接着下；**下完路径框自动填好**）。
5. **改一个参数**：
   - `触发条件` → `编码匹配` 填 **`.+`** —— 朙月拼音码长 1~6 不等，默认的 `.{4}`（恰 4 码）不会触发。
6. **点『复制文件』**（部署 `rime_llm.dll` + 三个 lua，其中 `prefix_gate_model.lua` 是前缀确认门模型，缺它自动回退旧 ce1 门）→ 再点 **『保存并生效』**（写进方案并自动重新部署）。
7. **验证**：**连打两个词**——先打 `nihao` 选「你好」上屏，再打 `shijie`，第二个词起重排生效（候选顺序按上文语义变化）。**光标前没有文字时不重排**：重排至少要 1 个上文 token，刚装好（或空文档、刚切窗口）打第一个词时上文为空，引擎直接按原顺序放行，属预期。想确凿看到"上文来源/内容 + 每个候选的分数"：开 [实时调试窗口](#实时调试窗口)（`debug\open_debug_window.bat`，方案里把 `debug_fusion` 勾上再保存生效）。没生效：托盘小狼毫 → **重新部署**。

后续微调都在同一页：`触发条件`（**模式** 3 互斥单选在最前：字词 / 音码整句 / 形码整句；`编码匹配` 正则仅字词档显示，整句模式不限制编码；旧 ngram 两档已退役）与 `推理规模`（上文 token / 候选数 / **CPU 线程——点右边『实测线程数』让本机实测给推荐值**）→ **保存并生效**；模型换位置用 **『浏览…』** 选 `.gguf`（**必须是绝对路径**）。不想要了：点 **『剥离』**（组件行与配置节一起删，自动重新部署），再删安装目录里的 `rime_llm.dll` 与 `%APPDATA%\Rime\lua\` 下三个 lua（`llm_filter.lua` / `llm_processor.lua` / `prefix_gate_model.lua`）即为完全卸载。

---

使用本地部署的小型 LLM 为任意 RIME **四码定长**输入方案（五笔、郑码、仓颉、拼读双拼等）提供打字时的智能候选排序。LLM 与编码方案无关——它只看到最终的中文候选词列表，利用上文的语义把正确词排到候选第一位，减少手动选重。

| 关键指标 | 值 |
|------|------|
| 首选率（10 tok / 5 候选） | **93.4%**（单字 96.8%） |
| 感知延迟 | **~43 ms**（CPU，预解码后） |
| 常驻内存 | ~0.3 GB（模型加载后实测；模型权重 144.5 MB + 推理缓存） |
| 模型 | Chime BI-12L **Q4_K_M**（144.5 MB，GGUF，2026-12-02 起默认；词级 36,864 词表 + 贪心分词，生产 CPU 整窗 ~55.8ms；上一代 MNN-Pocket-0.3B Q8 387MB/144.6ms） |
| 选重率 | 可降至原方案（字典序）的 **1/3** |
| 依赖 | 零（纯本地 CPU 推理） |

核心手段：**跨熵（CE）评分**而非文本生成——候选 token 全部并行解码，最多 3 次 `llama_decode`，与候选数无关；**预解码**利用 commit 到编码打完的时间差，把上下文解码从按键延迟中消掉。

---

# 一、用户说明

## 插件版还是源码版？

两版功能等效（同引擎同模型），**二选一**；切换 = 重装小狼毫 + 运行另一版安装器（方案配置自动转换，无需手动还原）。

| | 插件版（本仓库） | [源码版](https://github.com/zhanghaozhecn/rime-llm-ime) |
|------|------|------|
| 形态 | lua + DLL，跑在**官方小狼毫**上 | 源码级集成的整包（weasel + librime 改建） |
| 安装 | 需先装官方小狼毫，再跑安装器四按钮 | 单个 setup.exe，全新机器一键 |
| 光标上文 | Edit/RichEdit 直读 + COM（Word / WPS 文字、PowerPoint / WPS 演示）+ UIA + 历史（轮询快照 + 证据链一致性门） | TSF 光标采集 + COM（事件驱动，含导航键重采） |
| 适合 | 想保留官方小狼毫、动手最少 | 想要 TSF 级上文 / 全新机器最简安装 |

## 前置条件

- Windows 10 或更高（更早版本未验证）
- 小狼毫（Weasel）0.17.x 已安装，且 `rime.dll` 为官方原版（含 Lua 支持）；原生 sentence 路径需换同源 librime 构建（只换 `rime.dll`，不重装 Weasel）
- 使用定长或不定长方案均可——哪些编码触发由 `编码匹配` 正则决定（默认恰 4 码 `.{4}`，四码定长方案如拼读双拼、五笔、郑码、仓颉开箱即用；不定长方案要改成 `.+` 等）；全拼/简拼等整句方案开启 `整句模式` 后不限制输入编码（编码匹配配置项隐藏且不生效，1 码起参与重排）
- 磁盘约 200 MB：模型 `chime12l-q4km.gguf`（144.5 MB，默认放 `%APPDATA%\Rime\`，RIME 用户文件夹；自定义位置用 `model_path` 指定，安装器可代下载）+ 插件数 MB

## 一键部署（推荐）

**插件版安装器**（本仓库 `installer\` 目录；源码版 2026-08-27 起改用 [rime-llm-ime](https://github.com/zhanghaozhecn/rime-llm-ime) 的 setup.exe 安装包，不再带 PS 安装器）。**单页界面**（2026-09-30 起与源码版设置界面同构），自上而下：**方案接入**（方案文件下拉）、**总控**（启用开关 + 模型路径下拉/浏览 + **下载模型** + 模型状态行）、**触发条件**（**模式** 3 互斥单选在最前：字词 / 音码整句 / 形码整句，形码整句 = 关词典繁简转换与异形词表；`编码匹配` 仅字词模式显示，整句模式不限制输入编码且隐藏该项；**精算选重键**（默认反引号；后台自动精算 + 独立提示条）、**第二句阈值(0-1)** 与**异步计算条**复选框 仅整句模式显示）、**推理规模**（CPU 线程数钳 1~本机逻辑核；束宽 `sent_beam` 已退出 GUI，默认 4，仅方案 yaml 手改）、**诊断日志**、**安装**（**复制文件** = 停算法服务 + 清理上次残留 → 二进制一律改名腾位 `*.llm_old` 替换 → 启服务），底部 **保存并生效 / 剥离 / 关闭**（**剥离** 就在保存右侧，是它的破坏性补充）。**下载模型**在模型路径那一行（ModelScope 直连断点续传，落点 = 该路径框，留空 = 默认 `%APPDATA%\Rime\MNN-Pocket-0.3B-Base-Q8_0.gguf`；**下载完成后路径框自动填入实际落点**）。每个配置项一行、行末「?」悬停看说明；**界面不留日志框**——正常只看状态行，出错才写 `installer\install_error.log` 并弹框给出路径。**保存并生效是自适应的**：方案还没接入（缺配置节 / 缺组件行 / 残留另一版组件行）时会先剥净再补齐组件行 + 写入配置节（原「接入 LLM」按钮已并入这里），已接入则只重写配置节；无配置节的方案默认勾选「启用」，点一次保存即完成接入。参数读写选中方案的 `llm_rerank:` 节（与源码版同一套键），保存后自动重新部署。不碰注册表。

**方案下拉列出两处** `*.schema.yaml`：**用户文件夹** `%APPDATA%\Rime`（可写、Rime 优先）与**程序文件夹** `<小狼毫安装目录>\data`（预装方案 luna_pinyin / cangjie5 / bopomofo …，带「（程序）」后缀）；**打开下拉即重扫两处**（外部新增/删除方案后无需手动刷新），界面没有未保存改动时还会重读当前文件。预装方案**写入前会自动复制到用户文件夹**（写程序文件夹既要管理员、又会被下次升级覆盖；用户文件夹优先也正是 Rime 自己的解析顺序），程序文件夹里的原件不受影响。若方案文件在界面读入后被外部改过，保存前会弹一次确认，避免用陈旧界面值覆盖。

**前提**：已安装官方小狼毫。方案组件行**无需预先准备**——第 6 步「保存并生效」会自动幂等插入（`processors` 最前 `lua_processor@*llm_processor`、`filters` 的 `uniquifier` 后 `lua_filter@*llm_filter`、顶层 `llm_rerank:` 节）；手动添加参照"手动安装"第三步。

1. `git clone` 本仓库到目标电脑（或下载仓库 zip 解压——插件版文件在 `user\`，已入库）
2. **双击 `installer\install_plugin.bat`**（自动请求管理员权限；SmartScreen 弹"Windows 已保护你的电脑"时选"更多信息 → 仍要运行"——安装器未做代码签名）
3. 选择方案文件（下拉列出**两处**：用户文件夹 `%APPDATA%\Rime\*.schema.yaml` 与程序文件夹 `<小狼毫目录>\data` 的预装方案，后者带「（程序）」后缀——选预装方案时写入前会自动复制到用户文件夹）；模型路径留空 = 默认
4. 缺模型时点**总控**里的 **下载模型**：从 ModelScope 下载到模型路径（约 397 MB，断点续传——中断/失败后重新点击自动续传；完成后路径框自动填入实际落点）
5. 点击 **复制文件**：停算法服务 → `rime_llm.dll` 等 → 小狼毫安装目录；`llm_filter.lua` / `llm_processor.lua` / `prefix_gate_model.lua` → `%APPDATA%\Rime\lua\` → 启服务
6. 点 **保存并生效**：方案还没接入时它会自动补齐（幂等插入组件行：`processors` 最前 `lua_processor@*llm_processor`、`filters` 的 `uniquifier` 后 `lua_filter@*llm_filter`、顶层 `llm_rerank:` 节全键生效行）→ 自动重新部署（**剥离** 就在它右侧 = 逆操作；重复保存保留方案里已有参数与 `model_path`，不会被重置回默认）
7. 在**同一页**改 β / 词长权重 / 编码匹配等 → **保存并生效**（自动重新部署）；状态行有校验提示，非法输入不落盘
8. 验证：**先上屏一个词**（光标前无文字时不重排——刚装好打的第一个词必然保持原序），再打满 4 码观察候选顺序按上下文变化；记录 `%APPDATA%\Rime\llm_rerank\<方案>\rime_llm_corpus.tsv`（常开语料：上文/引擎序/最终序/提交词，事件 ID 可关联同目录 `rime_llm_debug.txt`；**LLM 数据/日志按方案分文件夹**（2026-11-22），语料/日志/账本/CE 偏置表都在 `llm_rerank\<方案 ID>\`）；逐候选分数用 [实时调试窗口](#实时调试窗口) 看（未生效时托盘小狼毫 → 右键 → 重新部署）

**切换版本**（插件版 ↔ 源码版）：重装官方小狼毫（恢复官方二进制）→ 源码版跑 [rime-llm-ime](https://github.com/zhanghaozhecn/rime-llm-ime) 的安装包 / 插件版跑本仓库安装器（其**保存并生效**会先剥离另一版组件行再插入，跨版自动转换，无需恢复原始方案配置）。

**输入法图标消失时**：运行源码版安装目录下的 `repair_tsf.ps1`（随 [rime-llm-ime](https://github.com/zhanghaozhecn/rime-llm-ime) 安装包装入，右键"使用 PowerShell 运行"自动提权重注册 TSF——插件版安装不碰注册表，此症状只源于源码版操作或系统问题）。

命令行模式：`install_plugin.ps1 -CliAction install|copy-files|schema-add|schema-remove|download-model|status -SchemaName pdsp.schema.yaml -ModelPath <模型路径>`（源码版同；`install` = 复制文件 + 配置加 LLM 全流程）。

## 手动安装

### 第一步：下载模型

打开 https://www.modelscope.cn/models/zhanghaozhecn/MNN-Pocket-0.3B-GGUF ，下载 `MNN-Pocket-0.3B-Base-Q8_0.gguf`（约 387 MB；本机自建量化），放到 `%APPDATA%\Rime\`（默认路径 = RIME 用户文件夹根；放其他位置需在方案中设置 `llm_rerank.model_path`）。安装器『下载模型』自动落盘为默认名。

> 放其他路径需在 schema 中设置 `llm_rerank.model_path`；**必须是绝对路径**（`D:\gguf_models\...` 或 UNC），
> 相对路径会被 GUI 拒绝保存（运行期把值原样交给 llama，相对值按服务进程的当前目录解析，必然加载失败）。

**模型路径的几条用户规则**（GUI 侧，两版一致）：

| 情形 | 行为 |
|------|------|
| 方案节里没写 `model_path` | 界面上直接显示**默认全路径** = Rime 用户目录（`RIME_LLM_USER_DIR` → 注册表 `RimeUserDir` → `%APPDATA%\Rime`）下的 `MNN-Pocket-0.3B-Base-Q8_0.gguf`；保存时写注释占位（换机/便携部署自动跟新目录）|
| 指到的文件 >100MB | 状态行"模型已就绪：N MB" |
| 指到的文件 <100MB | 状态行"模型可疑：仅 N MB"（半截模型会让重排静默失效，不再谎报已就绪）；此时点『下载模型』会先确认再删除重下 |
| 手输相对路径 | 保存被拒绝，状态行提示"必须是绝对路径…"（文件不动）|
| 下载中断/关窗 | 分片 `<目标>.download` 保留，重开再点『下载模型』即续传；每次下载记 `<分片>.pid`，新下载会先结束上次遗留的 curl 进程 |

### 第二步：复制插件

**CPU（所有机器可用，零依赖）：** 将 `user\rime_llm.dll` 复制到小狼毫安装目录（需管理员）：

```
user\rime_llm.dll  →  C:\Program Files\Rime\weasel-0.17.4\
```

> GPU 版（rime_llm_cuda）因实用性问题仅本地留存，不发布。

### 第三步：配置 RIME

1. 将 `user\` 下两个 `.lua` 文件复制到方案 `lua\` 目录（即 `%APPDATA%\Rime\lua\`）
2. 在 `schema.yaml` 中添加：

```yaml
engine:
  processors:
    - lua_processor@*llm_processor
  filters:
    - lua_filter@*llm_filter
```

3. 右键小狼毫 → **重新部署**

上文来源四层自动判定（跨应用/跨窗口切换自动重置，无需配置）：`EDIT`（前台焦点控件是系统 Edit / RichEdit 时经系统封送消息直读光标前 64 字——经典 Win32 编辑框、Win11 记事本等，~1ms，2026-12-22 起）、`COM`（微软 Word / WPS 文字的文档真文——焦点文档视图窗口绑定读取，2026-12-22 起；PowerPoint / WPS 演示——COM 文档模型；均含打开旧文档的既有内容）、`UIA`（浏览器/VSCode 等现代应用的 UIA TextPattern 光标前文）、`历史`（本会话上屏记录兜底）——当前来源与完整上文内容在[实时调试窗口](#实时调试窗口)实时可见（2026-11-10 起首选候选不再附加 `AI·` 来源徽章，候选窗保持干净）。**上文为空时不重排**（刚切到某应用/新开文档、还没上屏任何词）——此时候选保持原顺序，上屏第一个词后即恢复。**鼠标点击即视为光标可能移动**——任何点击自动重置兜底历史上文（不做例外排除，上下文宁短不错）；编辑键（退格/导航/回车/撤销/重做/粘贴/剪切）与点击同时使快照失效并触发 ~50ms 延迟重读——快照制的编辑事件盲区修复，旧快照不再在 2.5s 新鲜窗内冒充真文，打首词（人手 >300ms）时新快照已就绪。**快照采信须过证据链一致性门（2026-12-22）**：快照里找不到刚提交的文本 = 冒充——提交后 600ms 内采到的判「宿主慢半拍/串档」拒用落历史（宁短不错），宽限外采到的判「外部改动」以快照为准；EDIT 快照另以焦点控件句柄做字段级指纹（同窗 Tab 换字段即刻失效）。常开语料（W 行：`编码/上文/引擎原序/评分窗/最终序/状态`，C 行提交、M 行 reset；debug 明细另文件按事件 ID 关联）。**2026-11-22 起四个记录文件按方案分文件夹**：`llm_rerank\<方案 ID>\` 下各自一份（语料/日志/词频账本/CE 偏置表），不同方案互不混合；账本/CE 偏置表该方案首次使用时自动从旧位置复制快照（旧文件保留），切换方案后各方案独立演进。

```powershell
# 按方案查看（把 <方案> 换成当前方案 ID，如 pdsp / luna_pinyin）
Get-Content "$env:APPDATA\Rime\llm_rerank\<方案>\rime_llm_corpus.tsv" -Tail 5
```

> WPS 表格 / Excel 单元格编辑态为 COM 盲区（Office 系通病：编辑态对象模型不可见、COM 调用被拒），落 UIA/历史兜底——已知边界。完整实验记录见源码版仓库研究文档（wps-context-investigation.md 十一~二十节，含统一标签页防串档四轮定案）。

## 配置参数

在方案的 `schema.yaml` 中配置（全部可选；也可在安装器**「方案接入」+ 参数区**（单页）图形化修改——写回选中方案的这一节，保存后自动重新部署）：

> 「最少上文 token」（`min_tokens`）自 2026-09-30 起**不再是用户配置项**：前期研究与长期实机使用确认它恒为 1（有上文即参与重排），
> 代码内默认值保留，方案里若残留旧行在保存 / 重跑重建节时自动剥除。
>
> 编码触发条件自 2026-09-30 起由「最小编码长度 / 最大编码长度」改为**单个正则** `code_pattern`（全串匹配），
> 旧键同样是残留即剥除。二者语义等价写法：`min_code_len: 4` + `max_code_len: 0` ⇒ `code_pattern: '.{4}'`。
>
> 正则风格提示：模式按 **Rime 自身 `auto_select_pattern`** 的写法（boost/std::regex ECMAScript 子集）。
> `\d`、`\w`、`\s` 等转义可用；含 `\` 的模式请写成**单引号**（`'\d{4}'`），双引号在 YAML 里会触发非法转义报错。

```yaml
llm_rerank:
  code_pattern: '.{4}'  # 编码匹配（正则，全串）；仅 4 码。4 码以上 .{4,}｜3-4 码 .{3,4}｜指定字母 [abcde]{4}｜留空 = 不限。仅字词模式生效；整句模式不限制输入编码（忽略本项）
  max_tokens: 20       # 截取的上文 token 数（2026-11-19 随生产模型切 Qwen3-0.6B base 定案）
  ce_cands: 10         # 旧键（2026-12-10 起无效）：字词 CE 固定 20 行/步、CE2+CE3 两步，CE 免费候选另计
  # sentence_mode: false # 整句模式：等长词与子词统一进评分窗（层1 取前 k、全部真算 CE），显示统一概率序；组句不参与评分、只置顶 ngram 序首选 1 条。不限制输入编码（忽略 code_pattern）
  # ngram_group: false # N-gram 组句候选（整句模式第②段）：万象 LTS `.gram` + 万象词库词级 beam 生成 top-20 整句候选（显示 1 条）；**prefix_confirm 独立键（2026-11-30 恢复；缺键 = 跟随本开关）**：P(lead) ≥0.95 ∧ 该词是其同 span（`[seg_start, seg_start+lead_end)`）的融合序首选 → 自动选入组合区；只在 sentence_mode 开启且方案输出简体（有 simplifier）时生效；资产放用户文件夹 `llm_ngram\`
  # cpu_cores: 4      # 可选。CPU 线程数，默认 4（=GGML 默认）。安装器点『实测线程数』自动实测并推荐
  # sent_c2_tau: 0.01 # 第二句显示阈值（0-1；仅整句模式；p2 ≥ 阈值才显示第二句；缺键回落 env RIME_LLM_SENT_C2_TAU）
  # rebeam_key: '`'   # 可选。精算选重键（单键字符或 Rime 键名 grave / F9 / Control+grave）；缺键默认反引号，显式空串 = 关闭
  # cloud_hint: true  # 可选。异步计算条开关（仅整句模式；默认开；false = 只隐藏提示条，后台精算照常）
  # model_path: ""     # 可选。模型路径，默认内置 Qwen3-0.6B-Base Q4_K_M。换模型只需改此处
  enabled: true        # true=启用 LLM 重排 | false=关闭（不加载 DLL 不推理）
  # 词频权重 β=14 / 词长衰减 τ=400 为内置常数（2026-11-05 起退出配置面——标定产物
  # 不暴露给用户；旧方案的 freq_beta / two_code_sentence 行在保存/重跑接入时自动剥除）
```

| 参数 | 默认 | 说明 |
|------|:---:|------|
| `enabled` | false | `true` 启用 LLM 重排 / `false` 关闭（不加载 DLL，候选原样透传） |
| `code_pattern` | `.{4}` | **编码匹配（正则，全串匹配）**——决定哪些编码触发重排。语法与语义同 Rime 自身 `speller/auto_select_pattern`（boost::regex_match）。例：仅 4 码 `.{4}`；4 码以上 `.{4,}`；3-4 码 `.{3,4}`；指定首码的 4 码 `[abcde]{4}`；任意长度 `.+`；**留空 = 不限制**。模式非法时回退默认 `.{4}` 并在日志留痕。**仅字词模式显示/生效；整句模式不限制输入编码（本项隐藏、运行期忽略方案节该行）**。取代旧的 `min_code_len`/`max_code_len`（旧行在保存 / 重跑「接入 LLM」时自动剥除） |
| `sentence_mode` | false | **整句模式**（2026-12-03 两版统一；**2026-12-06 起默认引擎原生直通**）：开 = **LLM beam 直接出句**——候选 1 = 首选满句，候选 2 = 第二句（2sn 槽位；自身概率 ≥ `sent_c2_tau`（默认 0.01）才显示；缺失不回退自信前缀）；6–10 字提交可按数字键 6–0 直接上屏首句前 N 字；**引擎存在满覆盖词（非 sentence/联想）时 LLM 句不置顶**（直通下 = 引擎序保持、beam 词去重追加）；**直通 = 取消层1 词频/CE 评分/融合序/span 显示序**，其余候选按引擎原序原范围透传（W flags=nofreq；回退 env `RIME_LLM_SENT_FUSION=1` / `_G.llm_sent_fusion=true` 走旧融合管线：显示序 = 置顶项（若有）+ 其余按 **span 降序 → 同 span 精确在前、联想/补全在后 → 融合序（窗内）/层1 序（窗外）**）；引擎 `type=sentence` 让位。旧键 `ngram_group` / `prefix_confirm` 已退役（读取端忽略，GUI 不再写出）。**整句模式不限制输入编码（编码匹配配置项隐藏且不生效）**。 |
| `ngram_group` | false | **N-gram 组句候选（含前缀自动确认）**（整句模式第②段；**只在 `sentence_mode` 开启且方案输出简体时生效**——组句词表为万象简体，纯繁体方案自动关闭）：用万象 LTS `.gram` + 万象词库做词级 beam，生成 **top-20 整句候选**（2026-11-24：topk 5→20 供 lead 概率，实测 4.0→4.1ms/窗）。**2026-11-30 起组句器升级为标准音节格**：全拼 + 简拼（首字母含 `zh/ch/sh`）+ 混合输入统一走「音节格 → 音节 ID 序列词表 → beam」；索引 v2（缓存约 80MB）；`min_syllables=5`（3–4 音节视为词，交引擎候选 + CE/用户词频融合）；纯简拼长码走首字母索引。**界面只显示 1 条满句候选**（满覆盖 ngram 首条；短码无组句时按融合序取满段精确候选）；其余 19 条只参与概率计算，**不抑制同名引擎候选**（2026-11-24 修：象/向/想 等整字曾被组句 top-20 连带吞掉）。**前缀自动确认**（2026-11-24 曾并入本开关；**2026-11-30 恢复独立键 `prefix_confirm`**——缺键跟随 ngram_group，四模式下模式 2/3 据此分开）：组句 **top-20 按前导词分组 softmax，P(lead) ≥0.95** ∧ 该文本是**其同 span（`[seg_start, seg_start+lead_end)`）的融合序首选**（2026-11-26 定案③：取代同字数档，A/B `RIME_LLM_GATE_SPAN=0` 回旧口径）∧ 文本一致（**音节不完整的单字不参与**——`win.tier` 命中即不参与占位，整档都不完整则不确认，2026-11-26）→ 下一次按键/刷新自动选入组合区（2026-11-26 起不再要求全局第 1，配合显示先长后短）（截段后只重译剩余码，不上屏）；误确认按退格回退。**确认目标必须与证据词文本一致**（2026-11-24 修「的→得」）。**防误确认门槛（音节单位）**：确认后**剩余 ≥2 音节**（单字 lead 无例外——2026-11-24 真机定案：`xiazai` 会在 `xia` 确认「下」，2 字词被拆）。链式确认逐次重新判门。**无上文**（CE 不可算）时**不跳过**：融合分只算剩余项（β·log1p(eff) + log(uni+1)，**不含 CE 偏置**），组句 lead 仍与同 span 首选比较、照常确认（W 记 `flags=nofreq`）；选入过 1 个 phrase 后组合区已有临时上文，下一键自动回到完整 CE 融合。**插件版**用 3-token 窗口融合序 + 合并前缀确认（官方 rime.dll/TSF 无推送通道）；**无按键刷新是源码版专有**（插件版在 processor 下一键执行确认）。**勾选时检测万象资产，缺失则询问是否现在下载安装**（官方 release：万象 LTS 语法模型 + nightly 词库包；**外加引擎词典 `wanxiang.dict.yaml`（约 69 MB，Release `wanxiang-dict-20261130`）**——词库与 ngram 必须配套，装好后自动 patch `luna_pinyin.custom.yaml` 为 `translator/dictionary: wanxiang`；`RIME_LLM_NGRAM_URL` / `RIME_LLM_NGRAM_DICTS_URL` / `RIME_LLM_WANXIANG_URL` 可换镜像或测试源）——**开关先回关，下载/解压/词典/补丁全部成功后才显示为开**；保存时再拦一次缺资产（同模型未就绪口径），提示文案与源码版逐字一致。资产放用户文件夹 `llm_ngram\`（`wanxiang-lts-zh-hans.gram` + `dicts\`，引擎词典放用户文件夹根），也可手动放置；环境变量 `RIME_LLM_NGRAM_PATH` / `RIME_LLM_NGRAM_DICT` / `RIME_LLM_WANXIANG_PATH` 覆盖运行期路径。词表索引首次构建约 5–8 秒、之后 mmap 缓存（`llm_rerank\ngram_lex\<方案>.bin`，v2 = 音节 ID 序列 + 音节拼写表，约 80MB；v1 自动失效重建）近 0 秒。**2026-11-25 绝对置信度门（已落地，现为模型缺失时的回退）**：P/位次/音节守卫之后再加 **窗口融合序第 1 候选的首 token CE ≤ 11**（原始正 CE；空上文无 CE → ngram 句分差 d≥10；CE 未就绪不确认；**「有效上文 <4 字不确认」已于 2026-11-30 删除**（空上文仍因无 CE 不确认））；研究 95.27→97.15%，K=2/5/12 +36/+195/+566。阈值内置，`RIME_LLM_PREFIX_CE1` / `RIME_LLM_PREFIX_D` 环境变量 A/B（0=关，回到 2026-11-24 行为）。**模型门（现役；2026-11-26 晚按新规则重训）**：53 特征（41 可部署 + 12 项 `ss_*` CE 分布）→ LightGBM 300 树/15 叶，p̂ ≥ **τ=0.903** 才确认（**2026-11-30 部署 98.5% 操作点**：混合域 OOF 26,071 行触发 86.88%/精度 98.503%；此前 0.922 / 0.984372）（**2026-11-27 64 池 span 域重训**，训练集 = cohort64 预算窗 span 域 25,152 行；诚实 OOF 19,038 确认 99.42% / AUC 0.9624，与生产结构域一致；模型 `prefix_gate_model.lua`，缺失自动回退上面的 ce1 门）；ta 族黑名单不变。**2026-11-26 同档比较大样本复核**（22,877 个 class-first 窗；新增触发结构精度 78.7% vs 旧规则 96.2%）：**经模型门后新增触发确认精度 98.5–99.6%**，同精度下确认量 +20%（budget）/ +34%（top6） → **保留同档比较**；重训前旧树固定 τ：整体 99.42% / 71.29%（旧规则 99.62%/76.80%、新增 98.55%/54.69%）；**重训后 τ=0.977630192：整体 99.46% / 75.80%，新增 99.05%**；另测的 16 项档位/跨档 CE 差特征无增益（未加入），特征窗用**全窗**（`pg_score` 不再截断 6 条——CE 预算准入后窗口大于 6，截断会让同档首选落在特征窗外）。**组句首选的组合区显示按音节分隔**（2026-11-28：优先复用同 span 引擎候选的 preedit；无则按词边界 + 词内音节 DP 自建；A/B `RIME_LLM_GEN_PREEDIT=0`）；**Tab 在音节间跳仅源码版可用**（插件版受官方 rime.dll 限制，`navigator` 只认 C++ 侧 Phrase 的 spans） |
| `max_tokens` | 20 | 截取的上文 token 数（2026-11-19 随生产模型切 Qwen3-0.6B base 定案，旧 10 为 0.5B 时代值） |
| `ce_cands` | 20（固定） | **已退出配置面**（2026-12-10 用户令）：字词模式层1 序前 **20 个候选**算 **CE1–3 + 尾长项**（`−(c1 + 1.10·c2 + 0.60·c3 + 0.20·max(0,ntok−3))`，CE2+CE3 两步、每步最多 20 行 decode）；这 20 个之外，所有 **CE 免费**候选（1 token，或所需前缀行全在前 20 已 decode 的行集合里）也进窗参与融合排序、不多 decode。方案残留旧行读取端忽略、保存不再写出 |
| `sent_beam` | 4 | **组句束宽**（2026-12-07，两版同构；仅整句模式消费）：LLM beam 组句每码位保留状态数；2026-12-13-7 起默认 **4**（增量逐键口径；全量重算路径另行处理）。**2026-12-15 起退出两版控制台 GUI**——束搜索对多数用户偏卡，不再让用户手调；配置键仍合法，仅方案 yaml 手改生效，控制台读取保留原值、保存原样回写；引擎读取钳 [4,32]。缺键回落 env `RIME_LLM_SENT_BEAM` → 4；增量缓存键 cache.beam 使改宽自动冷跑。 |
| `cpu_cores` | 4 | CPU 线程数（固定，无运行时动态调整；GUI 保存钳 [1,本机逻辑核]，空/0→4）。**设备实测**：安装器「推理规模」→『实测线程数』一键实测本机延迟并给推荐值——扫描 4~8 线程逐档 **+ 10 起步进 2 到逻辑核数**（两段扫描，2026-11-28 起；采用后点『保存并生效』）；本机不足 5 线程时不做实测，直接取最大线程数 |
| `sent_c2_tau` | 0.01 | **第二句显示阈值**（2026-12-15，两版同构）：仅整句模式显示/生效；第二句自身概率 **p2 ≥ 阈值**才显示为候选 2（否则只保留首选句）；值域 **0-1**（GUI 超出自动钳制），默认 0.01（1%），0 = 恒显示旧行为。缺键回落 env `RIME_LLM_SENT_C2_TAU`，冒烟可 `_G.llm_sent_c2_tau` 覆盖。 |
| `rebeam_key` | `` ` ``（反引号） | **精算选重键**（2026-12-15 同步源码 v2026.12.15-7；仅整句模式显示/生效）：每键常规排序后后台**自动** beam10 全量精算（`Beam::RunFull` 冷搜整码、不读/不写增量缓存、纠错并入；隐藏槽位 + 独立提示条，**不改常规候选框**）；就绪按该键提交精算句；计算中吞键不等待，下一普通键照常输入并取消旧任务。单个字符或 Rime 键名（如 `grave` / `F9`，支持 `Control+grave`）；**缺键默认反引号，显式空串 = 关闭自动精算与选重**；`RIME_LLM_REBEAM=0` 亦关（`1`=默认反引号、其它非空值=键 spec）。`RIME_LLM_CLOUD_QUIET_MS`（100）/`RIME_LLM_CLOUD_DEADLINE_MS`（1000）；`RIME_LLM_AUTO_REBEAM=0` 只关后台精算；`RIME_LLM_CLOUD_HINT=0` 关提示条。 |
| `cloud_hint` | true | **异步计算条开关**（2026-12-15，两版同构）：仅整句模式显示/生效；开 = 显示独立精算提示条（计算中 `⟳ 精算中…` / 就绪且与首选不同 `` ` 精算：<句> ``）；false = 只隐藏提示条，后台自动精算与精算选重键仍照常工作。缺键默认 true；`RIME_LLM_CLOUD_HINT=0` 兼容旧 A/B 旋钮；插件桥 `llm.cloud_set_hint_enabled(on)`。 |
| `debug_fusion` | false | 诊断模式（2026-11-17 起只写语料没有的字段）：逐候选 CE/eff/词频分/累计分/满长/key/修正分、W 耗时、commit eff 前后、reset 代次，写入 `rime_llm_debug.txt`；词/码/上下文/候选序在常开 `rime_llm_corpus.tsv`，**用事件 ID 关联**（配合 `Get-Content -Wait` 实时观测）；**同一开关同时驱动[实时调试窗口](#实时调试窗口)的实时数据流**。仅排障时开启，10MB 轮转 |
| `model_path` | (内置默认 = 用户文件夹根) | 模型路径。换模型只需设置此项，改后下一次按键自动卸载旧模型并重载新路径 |

> **整句候选排序 = 手写分层（LTR 树模型已于 2026-12-14 删除）**：
> 直通模式下，除候选 1/2（beam 置顶）外的全部候选按 LightGBM LambdaMART 分数降序
> （v12.10-5 起 **62 维** = 36 基 + CE 分量 8 + 句子前缀族 16 + beam share 2；
> 本段下文的 36 维为 v12.10-3 历史）。CE 证据 = 每键一次同步评分
> （CE2+CE3 两步、≤32 行，与生产字词同预算）。用户词频有效性已公平复核
> （同 65 轮：with-uf valid top1 81.3% vs no-uf 77.3%）→ 只保留 with-uf 模型。
> A/B：`_G.llm_sent_ltr=false` 或 env `RIME_LLM_SENT_LTR=0` 回手写分层。

> **重排分两层（2026-11-07 起生产语义）**：层1 全体候选先按 用户词频打分重排（同分保引擎序），按 `ce_budget` 预算选评分集进 LLM 评分；无 CE 分的候选 CE 取窗内已算 CE 的最低分（排窗底、保留层1 耦合；2026-11-13 起取代「回退后两项和」——旧语义会让无法表示的字以层1 分压过全部负分候选跳首选）；其余候选按层1 序透传 → 层2 对前 k 名做下述三项融合（命中的候选再加 CE 偏置 delta（**只承载负分**，见「词频与词长融合公式」））。选重率（用户真实语料）由 3.73% 降至 1.96%（k=5）。
> **内置常数（2026-11-05 起不提供配置；2026-11-06 v3 六维联合标定）**：词频权重 `β=12`、词频衰减 `τ=400`（半衰期 ≈277 次上屏）。
> 标定产物不暴露给用户——旧方案的 `freq_beta` 行在保存 / 重跑「接入 LLM」时自动剥除。

### 词频与词长融合公式

内置常数 `β=14`（词频权重；2026-11-14 随默认模型 0.5B 重标定，旧 β=12 为 0.8B v3 值）按统一结合公式在**对数域三项相加**，命中 CE 偏置的再加一个 delta（**只承载负分**，正分行不生效；公式与参数语义见源码版 README「词频与词长融合公式」节，两版逐字一致；用户 bigram 项已于 2026-11-08 退役——cohort 生产量级评测实证其在真实用户龄几乎无贡献，历史结论见研究资料库）：

```
fused(w) = score(w) + β · log(1 + eff(w)) + log( uni(w) + 1 ) + delta(w)
```

（2026-11-11 起累计项简化为 `log1p(uni)`——原 `log p1` 的分母/δ 均为窗内常数、排序不变量，位级等价去除。）

- `score(w)` = 原始 LLM 分，即候选词在上文条件下的负交叉熵（−CE，对数概率域，越大越好）
- `eff(w)` = Rime 同源的时间衰减计数（librime `algo::formula_d`，与引擎调频 userdb 同一公式）：

```
提交（每次含中文上屏，全局 tick ← tick + 1）:   dee ← 1 + dee · exp((t_w − t) / τ)
查询（打分时刻）:                               eff = dee · exp((t_w − t) / τ)
τ = 400 tick，半衰期 ≈ 277 次提交（v3 2026-11-06 六维联合标定：用户域标定 → wiki 平台内就近点；旧值 800 出自 2026-11-02）
```

- `dee` = 该词的衰减计数，`t_w` = 该词最后提交的 tick，`t` = 当前全局 tick。近期常打的词 eff 高，久未使用自动消退
- `uni(w)` = 用户累计 unigram 原始计数（与衰减计数同存 `user_ledger.tsv` 的 `cum` 列，见下条；只计含中文的词、原始计数不衰减；曾配套的用户 bigram 项已于 2026-11-08 退役）
- **CE 偏置（2026-11-26 改名，原「词码对扣分修正」；两版一致）**：表在用户目录 `llm_rerank/<方案>/ce_bias.tsv`（属有状态资产；旧名 `llm_pairfix.tsv` 只读兜底），行 `词<TAB>码<TAB>分数`（无第三列 = 默认 -5；词键只作用于**多字**候选）——对 CE 分数系统性偏差做修正，**只在重排评分窗内生效**；**只承载负分**（正分行读取端跳过；旧 +200/+100 固定候选语义已解耦到拼读双拼 pin_candidates.tsv + pin_filter.lua），fade 让位（该 (词,码) 累计 ≥3 次）。**字-音节偏置同属 CE 偏置（2026-11-26 已落地 T1，λ=1）**：单字候选按 `min(0, log P(读音|字))` 修正（**只打折不加分**——声调不携带时同一 (字,码) 会汇总两个音节，占比可能 >1）——字-音节键与 (词,码) 键**同一张表** `llm_rerank/<方案>/ce_bias.tsv`（`字<TAB>码<TAB>log 占比（≤0）`，按候选文本长度分流），只对单字+span≥1+已算 CE 生效（双拼 3 码取前 2；双拼 1 码简码查不到键 = 不生效），总和并入 debug `sdelta`；A/B `_G.llm_ce_share=false` / `RIME_LLM_CE_SHARE=0`；生成器 `eval/tools/gen_ce_bias_share.py`。**整读分层（2026-11-26 用户定案①②）**：新表 `llm_rerank/<方案>/syll_chars.tsv`（派生只读资产、不迁移；`eval/tools/gen_syll_chars.py` 按**引擎词库**生成，419 音节/约 170KB）——整句模式**单字块内按整读层分两段**（整读在前、前缀简拼/纠错在后；tier 只是排序键，不进融合分）；字-音节偏置键改由该表解析（整读 = span；双拼「2 码音 + 形」沿 span 取命中前缀，**4 码自动生效**；前缀简拼/纠错**不叠偏置**）。根因：librime 完成匹配惩罚 `log(0.05)=−3.0` 只进引擎序，融合不读 quality → 被 CE/词频压掉（实测单音节窗首位被劫持 1.3%、前 5 位混入 13%）。A/B `_G.llm_exact_tier=false` / `RIME_LLM_EXACT_TIER=0`，无表 = 旧行为。`#` 注释；无文件 = 休眠。`debug_fusion` 开启时 debug 的 D 行 `sdelta=-5/0`（v6 C 行尾追加 `sdelta`，旧 `pf` 字段保留兼容）；调试窗**无修正分专属列**（2026-11-21 v7：命中修正折进 CE 格数值并在公式右侧追修正项，未命中不显示）。**固定候选已解耦为拼读双拼本机功能**：`pin_candidates.tsv`（编码首列 + 位次列）+ `pin_filter.lua` 全局重排（LLM 开关无关、固定优先于重排、固定词 comment 追加 📌），0/9/8/7/6 键写入/解除——与 LLM 重排零耦合。
- **整句模式**（`sentence_mode`，默认关闭）：**默认 = 引擎原生直通**（2026-12-06 用户定案，与源码版同步）——LLM 仅 beam 组句 + 自信前缀，其余候选按引擎原序原范围整体透传，无层1 词频/CE/融合序/span 显示序（W flags=nofreq；`RIME_LLM_SENT_FUSION=1` 回退）。**旧融合管线**（回退后）：**层1 词频在等长词+子词里统一取前 k 进评分窗、全部真算 CE**（2026-11-24 用户定案）；显示统一概率序（[组句首选 1 条] + 窗口融合序 + 窗外层1 序）；**组句不参与评分**（phrase-only）。**开启后编码匹配锁定 `.{2,}`**（运行期忽略方案节 code_pattern）。整句提交不入账本（bump/tick 停，C 行 path 归因照写；与源码版同门）。
- 词频由上屏自动统计（RIME 用户目录 `llm_rerank` 子目录的 `user_ledger.tsv`，两版共用，每 20 词落盘；**2026-11-21 起 LLM 数据/日志收进该子目录**；**2026-11-17 起衰减账 + 累计账合并单文件**：首行 `#tick=N`，随后 `#` 列含义注释行（落盘自带），数据行 `词\t码\tdee\ttick\tcum`（码可空；**2026-11-20 去掉行类型列 s**，读取端兼容旧 6 列 s 行）；`dee/tick` 记含中文上屏的衰减计数，`cum` 只对含中文词条累计。旧 `user_eff.tsv`（回退 `user_freq.tsv`）与 `user_unigram.tsv`（回退 `user_bigram.tsv`）由读取端一次性合并迁移、旧文件保留不删；`n_seen` 不再记录）
- **拆分提交与回撤退款（2026-11-20）**：4 码词后直接按标点（如打完 `muak` 按 `,`）时，词与标点**分两次提交**——词按干净提交码单独计入词频账（重排首选不变、屏幕文本与手感不变），删标点不会把词连坐回撤；上屏后被退格回撤的词会从词频账**退款**（衰减计数与累计计数按提交前快照精确回滚并立即落盘）——打错的词不再永久占频。退款栈不跨重启保留：重启前的回撤按旧行为不退款
- **账本去 s 列 + 标点不入账 + 简码码补录（2026-11-21）**：数据行去掉行类型列 `s`（每行省 2 字节），`#tick` 后自带列含义注释；**纯标点提交不入账不推 tick**（标点永不进重排窗，常用标点持续 bump 永不达修剪线；语料 C 行记录不受影响）；**简码/顶屏提交的输入码由提交通知链在 composition 清空前捕获补录**（此前码只挂重排路径，简码提交码为空）——简码词的码现在完整入账，便于后续分析
- 标定与设计取舍的完整记录见本地研究资料库 `freq-fusion-research.md`

**调试窗口的列名对照**（2026-11-11 起每格 = `得分=计算过程`，公式直接体现在数据里；见 [实时调试窗口](#实时调试窗口)）：

| 公式里的量 | 窗口列 | 格内样式（等号左 = 分数，右 = 计算过程）|
|---|---|---|
| `score(w)` | `CE` | `-29.7 = -(14.0 + 1.1·10.1 + 0.6·7.6)`（CE 分值 = 负的加权连加，分量是原始交叉熵；首项权重恒 1 不显示）|
| `β·log1p(eff(w))` | `衰减词频分` | `15.8 = 14·log1p(2.1)`（2.1 = 衰减计数）|
| `log1p(uni(w))` | `累计词频分` | `2.2 = log1p(8)`（8 = 累计次数；2026-11-11 起公式不含分母——原 log p1 的分母是窗内常数、排序不变量）|
| `fused(w)` | `总分` | `-38.1`（纯分值，置前三列之前——三项已各自带过程）|

命名规则：**原始证据叫「计数」，进公式的叫「得分」**——一个名字不会同时指两者。
层1 预排分不再单独展示——它 = 衰减词频分+累计词频。
**CE 偏置不设列**（2026-11-21 v7）：命中时把修正值折进 CE 格数值本身并在公式右侧追修正项（如 `-19.5 = -(14.5) - 5.0`），未命中什么都不显示；验算式 = `总分 = CE格(含修正) + 衰减词频分 + 累计词频分`。
**词列按 token 边界段显**（2026-11-21 v7）：多 token 词字间带 `/`（如 错事 → `错/事`，正好对齐 CE 分量的 token 粒度）；单 token 词原样显示（标志/测试等），一个字由 2 token 拼成时合并整字不劈。

命名规则：**原始证据叫「计数」，进公式的叫「得分」**——一个名字不会同时指两者。
层1 预排分不再单独展示——它 = 衰减词频分+累计词频。


## 实时调试窗口

打字时实时看到：**上文来源**（EDIT / COM / UIA / 历史）、**完整上文内容**、每个候选的
**候选总分置前（纯分值），三个分量各自带具体计算过程**（2026-11-11 定案：等宽字体逐位对齐——
同一次调用内每个数值组向最宽者看齐右对齐，整数位数不同不错位；公式不用背、直接在数据里验算），
以及"**为什么没触发**"（编码不匹配 / 上文为空 / 模型未就绪 / 候选不足）、上屏落账（衰减计数前后值）、
编辑键/切窗重置等事件时间线。2026-11-10 起**首选候选不再附加 `AI·` 来源徽章**——来源与分数都在本窗口看，候选窗保持干净。

**候选表 6 列**（命名规则：**原始证据叫「计数」，进公式的叫「得分」**）：

| 列 | 格内样式 |
|---|---|
| `总分` | `-38.1`——融合分纯分值（三项已各自带过程，不重复连加式）|
| `CE` | `-29.7 = -(14.0 + 1.1·10.1 + 0.6·7.6)`——加权 CE = **负的**三分量加权连加（分量是原始交叉熵、正值；负号 = CE 越小分越高）；公式排版 = **'='、'+' 两边各留一空格**（2026-11-21 定案）；1.10/0.60 = 前三 token 位置权重（标定常数，显示 1.1/0.6——第二位小数不显示），首项 CE1 权重恒 1、前缀不显示；命中 CE 偏置时数值含修正并在公式右侧追修正项（2026-11-21 v7，见下）|
| `衰减词频分` | `15.8 = 14·log1p(2.1)`——2.1 = **衰减计数**（eff 原始值）|
| `累计词频分` | `2.2 = log1p(8)`——8 = **累计次数**（uni 原始计数）；2026-11-11 起公式不含分母（原 `(uni+1)/(全词数+2万)` 的分母为窗内常数、对排序零影响，位级等价去除）|
| `#` / `词` | 最终输出序位次与候选词——词按 token 边界段显（2026-11-21 v7：多 token 词带 `/` 如 错/事，单 token 词原样；分段数与 CE 分量数一致）|

**CE 偏置无专属列**（2026-11-21 v7，取代旧「修正分」列）：命中时折进 CE 格数值并在公式右侧追修正项（如 `-19.5 = -(14.5) - 5.0`），未命中不显示；验算 `总分 = CE格(含修正) + 衰减词频分 + 累计词频分`。

（`窗`、`匹配词长`、`修正分` 列已删：前两者 2026-11-16 定案——尾窗透传行仍以**灰字**区分（未进 LLM 评分）、满长准入优先下**有无 CE 分即满长标志**；修正分 2026-11-21 定案——恒 0 的独立列无观察价值，折进 CE 格。）

信息行显示 `输入 / 来源 / 预解 / 耗时 / tick / 就绪`。

使用步骤：

1. 方案里开启 `llm_rerank/debug_fusion: true`（安装器「诊断日志」勾选）→ **保存并生效**（自动重新部署）
2. 双击仓库 `debug\open_debug_window.bat` 打开窗口（自动选 pwsh 7 / 回退 PowerShell 5.1，需 `-STA`）；点过『复制文件』的机器也装在了用户文件夹 `llm_rerankiewer\open_debug_window.bat`——删掉仓库后仍可用那里
3. 打字即出数据：顶部 = 当前调用的来源/上文/耗时/预解，中间 = 候选分数表
   （**上文灰显**：推理实际只用末 ≤10 token 的尾部——黑字 = 推理用文本、灰字 = 未用前缀；
   2026-11-12 起）
   （灰字行 = 尾窗透传、未进 LLM 评分）；
   窗口底部的**句子 CE 区**（2026-11-30 起，替换原打字测试框）：
   固定两列 `组句 / CE`——组句 = ngram 满覆盖句的 token 段显
   （`/` 分隔）；CE = `总 CE = 逐 token CE 连加`（等号左总 CE、右求和式，
   1 位小数）；`▶`/绿字 = 当前显示置顶的组句；仅「整句（组句、无前缀确认）」
   模式有行（句子 CE 只在模式 3 计算，候选固定 3 句，2026-12-01）。打字测试框已取消（2026-11-30 用户定案）；
   **下方 = 合并流**（2026-11-17 起，原「历史」与「事件」两块合一）：
   **◆ 黑字行 = 推理项**（最近 50 次调用，点一条即回看那次的上文/候选）、
   **灰字行 = 日志事件**（跳过原因/上屏落账/上文重置——**点不开**，点击后高亮弹回当前那条）；
   高亮始终停在详情区正在展示的那次调用上。**暂停**冻结画面、**置顶**方便边打字边看

数据链路：lua → `rime_llm.dll` 内的命名管道服务 `\\.\\pipe\\rime_llm_live` → 查看器实时渲染（窗口没开时数据直接丢弃、零开销；广播带 50ms 超时——查看器卡死绝不拖慢打字）。
`debug\llm_debug_view.ps1 -Raw` 可在控制台直打行流（自动化验证用）。行协议与源码版一致（V/L/C/S/E/R 六类行：V 版本握手、L 调用头、C 逐候选、
S 跳过原因、E 上屏落账、R 上文重置；字段定义见查看器源码头注释）。协议 **v11**
（2026-12-15 同步源码 12.15-1，追加式）：直通 C 行 f4=ce、f12-14=ce1..3、f21=tailw、
f26-28=span/comp/cov，字词 C 行 f29=qterm（A5 惩罚项）；B 行 f13-15 =
`s2_text|s2_p|s2_shown`；直通 L 行 ms = 实测耗时、ctx_used = 实际推理上文尾。
词列排序层标签：`P1` 首选句、`L<span>[c]` 覆盖码长/联想、`T1` 单字前缀简拼/纠错层；
`B<n>` 仅是词池名次（诊断，已不参与排序）。直通候选 comment 只显示排序键
（`L<span>[c][p] CE..` / `CE-`）。

**整句模式（LLM beam 直通）的调试显示（2026-12-07 修复；2026-12-15 协议 v11）**：
整句模式自 2026-12-06 起为「引擎原生直通」——LLM 只做 beam 组句，其余候选按
排序链透传（span→comp→tier→cov→加权 CE→引擎序），**不做层1 词频/融合排序**。
候选表按最终序输出；直通 C 行现已带实际排序键（ce/ce1..3/tailw + span/comp/cov），
未计算项仍为空串显示 `—`。此前直通分支只发 `S|engine_order` 就 return，L/C 全被
跳过 → **整句模式调试窗口永远空白**；v2026.12.07-5 同批修复（补发 L 头 + C 候选行 +
源版格式的 B 摘要行，旧查看器无 B 分支天然忽略）；2026-12-15 补齐 v11 字段。

> **评分结果缓存已删除（2026-11-11）**：原先同 (上文+编码) 的评分结果会被缓存复用，实测生产里
> 几乎不命中（每个新词的上文都不同）却要维护一整条失效链，已整体移除——**每次触发都是真实推理**。
> 留下的 **预解**（上文 KV 预解码）是另一回事：上屏后异步把上文 decode 好，下一键直接复用。

## 线程数实测

CPU 线程数随机器而变（默认 4 只是 GGML 默认），测一次能拿到本机最优值：**安装器 →「推理规模」→ CPU 线程数右边的『实测线程数』**，加载本机模型实测 **4~8 线程（步进 1）+ 10 起步进 2 到本机逻辑核数**（2026-11-28 起，两段扫描；超物理核的档位照测但不推荐，数据供参考）的 **t_cand**（候选段延迟：**生产字词口径 = 20 个 3-token 候选 × CE2+CE3 两步**，ctx=0、预填充不计），约 1~2 分钟后弹框给出逐档延迟表 + 推荐值，点「是」把推荐值填进输入框，再点『保存并生效』应用（自动重新部署）。

- **延迟口径 = t_cand**：候选段两次 decode（**固定 20 个 3-token 候选**、首 token 互不相同 = 前缀去重失效的最坏情况），ctx 固定 0、预填充不计（2026-12-10 用户令：上文长度不影响每行边际与步地板；CE 走 prep 命中）；与界面参数解耦，保证不同配置下的延迟可比
- **12L 模型**：该 GGUF 的 `llama_tokenize` 不可用（占位分词器），bench 与生产一样走贪心分词；2026-12-03 前旧版 bench 会在此模型上崩溃（GUI 实测失效的根因）
- **推荐口径**：取最优延迟 × 1.05 以内**最快**（线程数最小）的档位，且不超过本机物理核——超出物理核的线程是 SMT 兄弟线程，对这个负载几乎不涨分
- **本机不足 5 逻辑核不做实测**，直接取最大线程数（省得在低核机上白等 30 秒）
- **建议系统空闲时实测**（有编译/下载/游戏在跑会压平曲线、延迟失真），实测期间也请勿打字
- 关掉界面会一并结束实测进程；异常退出（强杀）留下的进程，下次点『实测线程数』会自动接管

也可以在命令行单独跑同一个工具（`bin/bench_threads.exe`）：

```
bin/bench_threads.exe [模型路径] [--cands K] [--out 结果文件] [--trials 每档次数] [--no-wait]
```

- `--cands` 候选数（默认 20，钳位 1~20；= 生产字词每步行数）
- `--trials` 默认 99（两段扫描下约 3~4 分钟，更稳）；GUI 用 41（约 1~2 分钟）
- 末行 `[RESULT] ... rec=N rec_ms=... best=... cands=K reason=ok|low_cores` 是机器可读的推荐结果（两个设置界面都读它，所以推荐规则只有一份）
- 结果/进度写入 `--out` 指定文件（留空 = exe 同目录，不可写则 `%TEMP%`），逐行 flush 供界面轮询

不跑实测也可用默认值 4。自行编译源码：`cpp/build_bench_threads.bat`（需本机 llama.cpp 构建）。

## 关闭与卸载

- **临时关闭**：schema 中 `enabled: false`（不加载 DLL 不推理，改后下一次按键生效）；或把安装目录 `rime_llm.dll` 改后缀（如 `.dll.bak`）后重新部署，恢复字典序。LLM 常驻内存 ~1 GB，对现代电脑影响不大，建议常开。
- **完全卸载**：GUI 安装器点"剥离"（自动剥离 schema 组件与配置节 + 重新部署），再手动删除安装目录 `rime_llm.dll` 与 `%APPDATA%\Rime\lua\` 下两个 lua（llm_filter.lua / llm_processor.lua）。

## 常见问题

- **Q: 装了没效果？** 确认 ① schema 组件位置正确（filter 在 uniquifier 后、固顶 filter 前）② `enabled: true` ③ 重新部署过 ④ 模型路径存在 ⑤ **光标前有文字**（重排至少需 1 个上文 token——刚装好/空文档里打的第一个词必然保持原序，先上屏一个词再看）。确凿验证开 [实时调试窗口](#实时调试窗口)：能看到逐候选分数即已生效，看到"跳过"行则是没触发的具体原因。
- **Q: 候选变乱序/被顶掉？** 检查固顶词 filter（pin_fix_filter 等）是否在 `lua_filter@*llm_filter` **之后**——先固顶后重排，固顶词会被 LLM 顶掉。
- **Q: 每击键延迟明显？** 在安装器「推理规模」点『实测线程数』按推荐值设 `cpu_cores`（或跑 `bin/bench_threads.exe`）；确认 `max_tokens`/`ce_budget` 未调高；确认预解码生效（事件日志延迟应 ~36 ms 而非 ~80 ms）。
- **Q: 编辑器里插入的英文/数字算上文吗？** 算。上文中允许字母存在，仅去空白；外挂无法感知光标前完整文本，英文数字是合法上文（见代码注释）。
- **Q: 日志在哪？** `%APPDATA%\Rime\llm_rerank\rime_llm_corpus.tsv`（常开语料：W 推理窗/C 提交/M 重置，含上文与来源）；同目录 `rime_llm_debug.txt`（仅 `debug_fusion` 开启时写 CE/eff/耗时等明细，按事件 ID 与语料关联；错误行始终保留）。

---

# 二、研究主要结论

**方法**：对同码候选做 `argmax P(wᵢ | ctx)` 的交叉熵评分（只排序、不生成、编码无关、本地 CPU）。三项核心技术：

1. **分层并行解码**——所有候选共享同一段上文，上文只解码一次、首 token 同帧出分，N 候选 ≤ 3 次 `llama_decode`（朴素逐候选 274ms → 生产 43ms）。约束：每序列增量 1 token（Qwen3.5 的 SSM 跨序列干扰）。
2. **预解码 + KV 代次机制**——commit 后异步预解码上文，按键时只算候选部分（感知延迟减半）；代次计数保证复用的 KV 与 logits 一致（杜绝编辑流中旧预解码状态误用）。
3. **CE 位置权重**——前 3 token CE 按 (1.0, 1.10, 0.60) 加权求和（2026-11-14 随默认模型 0.5B 重标定；旧值 (1.0, 1.05, 0.45) 为 0.8B v3 值、(1.0, 1.13, 0.61) 出自 2026-09-16 前缀标定）；4+ 字候选只算前三项（尾部外推经 20k 样本端到端扫描证伪后删除：λ=0 全曲线最优）。

**实验结论**：

- 首选率 93.4%（历史口径，10 tok / 5 cand，20000 样本）；单字 96.8%；模型上限 ~94.3%。
- **延迟分两段计（2026-11-18 定案）**：**上文预填充** ≈3.8–6.2 ms/token（0.5B/0.6B/0.8B；
  2B 13.4），**候选段最坏情况**（全候选 3 token、首 token 互不相同）≈14–41 ms/候选。
  两段是独立预算：ctx 决定预填充量，候选数决定按键等待。实测 0.5B：prefill(ctx10)=76ms、
  候选段 k=2/5/9 = 44/102/172ms；**2B 两段都超预算**（prefill ctx14 已 228ms、
  候选段 k=2 已 140ms）→ 出局。**研究推荐（2026-11-19，尚未改生产默认）：ctx=20、
  Qwen3-0.6B base Q4_K_M + k=6（100ms / 3.28%）**；0.5B base k=6（102ms / 3.56%）
  为回退档，0.8B base k=4（91ms / 3.55%）仅作规模对照。三个 0.6B/0.8B/0.5B 均为
  official **base** 权重自建 Q4_K_M（旧“0.6B 出局”是对话微调版权重的结论，回 base 后
  0.6B 反而全线最优）；量化与版本比较见研究库 README「附录 A」。
- 模型规模（2026-11-14 两域同窗对照，历史）：**默认 0.6B base**（2026-11-19 定案，见上）；0.5B base 保留为回退档、0.8B 精度拐点可自选（`model_path` 指向即可，全兼容）；2B +0.33pp 但延迟 1.78× 不采纳。
- 词频对数融合 `β=14`（2026-11-14 随默认模型改 0.5B 重标定，kCeW (1.0,1.10,0.60)；旧 β=12/kCeW(1.05,0.45) 为 0.8B v3 值）内部常数（fused = LLM分 + β·log1p(eff) + log1p(uni)，eff 为 Rime 时间衰减计数；2026-11-02 连续文章语料重标定，5.9 万窗全程累计口径较纯 LLM +1.9pp；旧 β=1.5 出自独立窗口径仅 +1.0pp；2026-11-05 起退出配置面；2026-11-11 起公式简化为 log1p(uni)——原 log p1 的分母/δ 均为窗内常数、排序不变量，位级等价去除）。词频无上限可翻盘（凸组合时代词频结构性封顶 0.25）。
- GPU 版放弃（CUDA graph 重编译/省电波动/特定输入卡死）；模型能力上限 ~94.3%。

完整研究文档（方法细节、tok×cand 全量扫参表、词频融合研究）在本地研究资料库 `llm-rerank-research\`（与本仓库同级目录；评测工具链与语料同在其中）。

---

# 三、开发者说明

## 架构总览

```
打字按键 → llm_processor.lua (processors 最前)
              ├─ 上屏历史收集 (commit_history, commit_base 基座)
              ├─ 编辑键判定 → 重置上文 + 重新预解码
              └─ 上下文变化 → llm.prepare() 异步预解码 (后台线程)
                    ↓
候选生成 → llm_filter.lua (filters: uniquifier 后)
              ├─ 候选窗快照 (训练语料)
              └─ llm.score() → C++ 分层并行解码 → 重排 + AI 标记
                    ↓
C++ rime_llm.dll: llama.cpp C API, Lua 5.4 嵌入 (luaopen_rime_llm)
```

数据流：lua（filter/processor）↔ C++ DLL（评分）通过 Lua C API 交互；记录只走两个文件——常开语料 `rime_llm_corpus.tsv`（filter 写 W、processor 写 C/M）与按需 `rime_llm_debug.txt`（P/D/E/R/X，事件 ID 关联）。

## 代码布局

```
rime-llm-rerank\
├── user\                      # 发布安装文件（共 3 个；llama/ggml 已静态链接进 DLL）
│   ├── llm_filter.lua          #   候选重排 filter（打分/缓存/日志/AI 标记）
│   ├── llm_processor.lua       #   上屏历史收集 + 预解码 processor
│   └── rime_llm.dll           #   预编译插件（单文件，无运行时依赖 DLL）
├── cpp\                       # 源码（CMakeLists.txt 构建；本地构建树 build\，gitignore）
│   ├── rime_llm.cpp           #   生产插件（评分核心，坑见注释）
│   ├── ngram.h / ngram.cpp    #   N-gram 组句器（万象 .gram + 词表索引 + 词级 beam）
│   ├── ngram_parity.lua       #   组句器对拍（lua_host 驱动，环境变量传参）
│   ├── bench_threads.cpp      #   CPU 线程数测定（bin\ 预编译版源码）
│   ├── test_ctx_host.c        #   lua 桥冒烟（相对路径自定位，cl 直编见 build_test_ctx_host.bat）
│   └── lua/                   #   Lua 5.4 嵌入源码
├── bin\bench_threads.exe      # 预编译线程测定工具
└── installer\                 # 插件版安装器（单文件逻辑 + 提权入口）
                                # install_plugin.bat（ASCII 提权垫片，走 5.1 免依赖）
                                # + install_plugin.ps1（全部逻辑；原 common.ps1
                                #   已并入——源码版 2026-08-27 起 setup.exe 分发，
                                #   双版共用设计废弃）
```

> **研究工具链与语料不在本仓库**：评测 python 工具、样本语料、研究评测器（sim_rerank /
> test_core / bench_sweep2 / bench_single_char 等）在本地研究资料库 `llm-rerank-research\`
> （与本仓库同级目录；完整研究文档同在该处，评测器随工具链在研究库 `cpp\` 自行构建）。

## 核心算法要点

分层并行解码、预解码、KV 代次、CE 位置权重的完整原理见研究资料库 README「方法」节；实现层的坑（索引语义、代次连锁失配、`llama_memory_clear` 参数、`llama_tokenize` 负返回、lua 缓存误命中、编辑键重置根因、候选窗快照动机等）已写入代码注释，改代码前先读 `cpp/rime_llm.cpp` 的 `score_batch`/`prepare` 与两个 lua 文件顶部的注释。

### 异步评分（2026-11-22 起，字词/整句两模式统一）

评分移出按键路径：filter 每键投递异步任务（指纹 = 上文+候选文本）。**字词模式** submit+wait（≤250ms）；**整句模式** 窗口 3-token submit + **短预算 wait（150ms）**，预算内完成即用融合序上屏，超时回填 `async_pending`（filter 入口 / commit 收割点）。**组句不进评分**（2026-11-24 phrase-only）：窗口候选按 CE 预算选取（1-token 免费），组句只贡献 ngram 序首选与 lead 概率。同指纹重复 query 命中快照缓存。语料 W 行两种形态：正常 `ok`；超时挂账 `skip|async_pending` + 回填 `ok`（flags=`async`）。设计全文见研究库《全拼简拼整句重排-调研与设计》§七/§11.13。

**大词库方案（朙月拼音等）的候选收集限量**（2026-11-22 卡死修复；2026-11-25
扩到 64 + 覆盖档位配额）：候选收集 = **64 上限 + 30ms 时间预算**（个数闸管
收多少、预算闸管贵不贵）——候选爆炸主因 = **连续声母简拼**（全拼串
completion 有限、简拼串海量），全量收集曾致单码 0.5-2.25 秒 CPU
（enabled=false 对照实测 40 倍差）→ server 消息线程占死 → TSF 管道重连风暴
→ 输入法与宿主应用全卡。上限 16→64 的依据：**同一码拉 1 条与 64 条耗时
相同**（中位 1.0ms；开销在译文构造，不在逐个取候选），而配额需要更深的池。

**CE 预算准入（2026-11-26，取代 2026-11-25 的覆盖档位配额）**：层1 序扫描，
`1-token` 候选免费全收（CE1 即完整分），多 token 候选花 `min(ntok,3)−1`
预算，预算不足的进 tail（不评分、不竞争首位）。`ce_budget` 默认 12 =
旧「6 候选」的等价成本。依据：wiki 字词重放 8k 窗，B=4/6/8/9/12 的选重率
3.42/3.15/3.02/**2.96**/2.96%，B≥9 即贴全池上限；混合窗里免费 1-token 候选
占 45%、单独即可覆盖 83% 的真值前缀。

**输入闸（2026-11-25 设 30，2026-11-27 放宽 128，学万象 limit_repeated）**：
单段码 **>128 字母**或**连续重复 ≥8** → 不组句、不评分、不确认，按引擎原序
透传（语料 `skip=code_too_long` / `code_repeat`）。放宽依据：增量组句后逐键
成本不再随码长超线性（31–88 字母实测 1.3–3ms/键），限量收集/CE 预算窗也与
码长无关；旧 30 闸在真机高频误伤长句（luna 语料 8.8% 的 W 行被闸，被闸码长
p50=39/p90=47/max=54），被闸段只剩引擎原序。128 = 真机被闸 max 54 的 2.4 倍、
与组句检查点上限对齐（≈1–2MB）。`code_repeat` 独立保留。A/B：
`RIME_LLM_GATE_LEN=30`（进程内读一次）或 `_G.llm_gate_len`（每键）。

**层1 词频键两级回退（2026-11-27）**：eff/uni 查询键原为 (词, 当前整段码)，
与账本存储键 (词, 词自己的段码) 不同构——整句模式实测命中仅 0.2–1.4%
（词级键 7–12%，40× 缺口），层1 词频项在整句长码下基本失活。修订两步：
① **span 切片**——查询码改为候选自身覆盖段（与存储键同构，字词模式不变，
组句候选 span=整段为 no-op）；② **词级聚合回退**——精确键 miss 时
Σ各码形 eff/cum（跨码形继承：简拼/全拼/长短码共享词频；多音词消歧靠精确
键优先）。A/B：`RIME_LLM_FREQ_AGG=0` 或 `_G.llm_freq_agg=false` 回纯精确键。
字词模式无此问题（pdsp 精确键 14.7%≈词级 14.8%），行为不变。**与源码版的分工**：
插件版层1 只能给**已收集池**里的候选打分（池 = 64 上限 + 30ms 预算，再按 CE 预算
准入），词频项生效范围受收集深限制约；源码版把账本做成 script_translator 的
**第三有序源**（引擎级、无收集池上限、简拼免费继承全拼词频），引擎原序本身就带上
用户调频（见 `..\rime-llm-ime\README.md` 账本有序源一节）。2026-11-27 起源码版
层1 也同步了这两级回退（`RIME_LLM_FREQ_AGG=0` 同 A/B），所以两版词频口径一致；
区别只在"引擎序是否带用户调频"。**W 行（两版同构，v9）**新增尾字段
`comp=窗内位次;最终序位次`（联想候选的 1 基位次），供离线统计联想词位次/选重率。

### 统一整句 LLM beam（2026-12-03，插件版唯一整句模式）

`sentence_mode` 开（安装器「整句（LLM Beam 组句）」）时，`llm_filter.lua`
在候选收集后调 `llm.beam_sentences(code, ctx)`，由
`cpp/llm_beam.cc`（与源码版 `librime/src/rime/gear/llm_beam.cc` 同构）跑
Route A 词级 SNLM beam。2026-12-03 晚起 **ngram 两档退役**：旧方案里的
`ngram_group` / `prefix_confirm` 键读取端忽略（`_G.llm_ngram_group` 恒
false），所以 12-01 时代写过 `ngram_group: true` 的机器也会自动走 beam——
这正是真机 `weishenru`「无上文、无满覆盖词却不组句、候选退回引擎原序」的
根因（ngram 档 + 万象资产缺失 → 整键跳过 LLM；候选序其实是引擎原序）。

- **候选 1 = beam 首选满句**；**候选 2 = 不全自信时的最长自信前缀**（前缀候选
  span 截到前缀码位，选中只上屏前缀、余码继续组合）；**全自信时只显示候选 1**
  （2026-12-03 真机反馈：两条满句会把长句候选框撑得过长）。
  引擎原生 `type=sentence` 候选在有 beam 句时不显示。
- **短码例外（2026-12-03）**：引擎里存在**满覆盖词**（覆盖整个活动段、
  非 `type=sentence`、非 completion）时，LLM 句**不置顶、不出自信前缀**，
  只作为普通满覆盖候选参与准入/CE/融合/显示序（同文本已有引擎候选则不重复
  注入）——短码是词级选择，融合分（CE+词频）比纯 LM 更有发言权。
- **置信**：沿首选路径逐 token 前缀，在该 token 结束位置的 beam 活性假设里算
  「以该前缀开头的概率质量 / 全部质量」p_j；整句自信 = p_末 ≥ τ（默认 **0.99**，
  `RIME_LLM_SENT_CONF_TAU`），否则取**连续自信**（p_0..p_j 全部 ≥ τ，遇第一个
  不达标即停）的最长严格前缀。2026-12-03 wiki176 逐键模拟打字标定：旧「取最后
  一个 ≥ τ 的 j」在 τ=0.8 前缀精度仅 **78.26%**（如「这种造福」vs 期望「这种
  造富」）；连续口径 τ=0.95 为 96.88%，τ=**0.99** 为 **100%（31/31）**、满句
  81/82=98.78%（见 memory §13）。
- **音节格**：插件版无 RimeLattice，自建 = 全拼边 + 简拼边（首字母 /
  `zh/ch/sh`），整码存在全拼路径时只留全拼边（与源码版口径一致）；读音来自
  `cpp/llm_pinyin_table.h`（Chime 36,864 词级 piece，纯 ASCII）。
- **增量**：与源码版同款「复用窗口 = common − back + 每位置 KV/logits 状态
  缓存 + root 重做」；**只重放父位置在冻结区（src < reuse_until）的转移**
  （src ≥ reuse_until 的转移本键会重新生成，同时重放会把同一质量经
  logaddexp 计两遍——2026-12-03 真机 `shuiwudaochu` 首选翻转的根因）。
  2026-12-03 晚四项增量修正（两版同构）：
  1. **缓存全部入边路径**（不再只存同文本合并后的胜出路径）：冻结区父位置的
     次优路径会在窗口推进后永久丢失，导致后续位置合并质量偏低（实测
     `zhonghuarenming` 增量前缀 p=0.777 vs 冷算 0.815，跨 τ=0.8 分叉）。
     现每位置把各文本的全部入边写进 cache，重放时再做一次 logaddexp 合并。
  2. **状态缓存键含 token 序列**（`pos + tseq`）：同一表面文本可能有多种分词
     （中+华 vs 中华），按文本复用会把别的分词的 KV/logits 塞给当前路径。
  3. **0 起点长词边不再扩大复用窗口**：`back` 从 `st=1` 起算——root 展开每键
     都用缓存 prefix logits 重做，0→14 这类「追加字符后才完整」的长词边会从
     root 重新生成，无需把窗口吃满（`zhonghuarenm` ~250ms → ~136ms）。
     冻结区位置的 `pos_hyps` 快照也按位置复用，自信前缀不再比冷算短一档。
  4. **长码 seq 预算**：缓存全量入边后 parent seq 会随码长累积（每位置 ≤ beam
     个），35+ 码的 wiki 长句超过 llama 的 `LLAMA_MAX_SEQ=256` 会在 `seq_cp`
     断言崩溃。`PruneSeqs` 改为按 `src` 从新到旧保留（预算 192 = 256−64），
     超出的旧父路径 `parent_seq=-1`（下次从 prefix+tseq 重 decode，正确但慢）。
  独立 beam context（4096 / 256 / kv_unified，仅整句模式懒创建，模型卸载时
  释放）。beam 调用前先 `llm.async_cancel()` 取消上一键遗留 CE，避免抢 CPU。
- beam 文本不进 CE 窗口/tail（与生成式组句 `genset` 同义），词频/词级归因
  照常登记 `_G.llm_gen_paths`。beam 不可用（模型未就绪/非 12L 词表/码不可达）
  → 回退既有原生句路径。
- 冒烟：`cpp/smoke_beam.lua`（C++ 质量/延迟）、`cpp/smoke_beam_filter.lua`
  （Lua 接线：候选 1/2、前缀 span、CE 窗排除）。

> **2026-12-08 同步移植：整句先验两张用户可编辑表**（源码版 12.08-1/-3 功能）
> - `sentence_bias.tsv`（多音词偏置 C/W/B，与编码相关）→ `llm_dict_lex` 逐条目
>   查得 `LexEntry.prior`：全拼类（判据不过、保持编译期表）走 `Beam::ApplyPriors`
>   **只覆盖先验、不重建表**；换表类随 `ApplyLex` 进 trie（`TrieNode.priors` 与
>   tids 平行，walk 时并入边 chan）。缓存 **v6** 带先验表签名（路径 + mtime/size）
>   与每条目 prior（表改动自动重推导）。**形码（xingma）不装先验**（2026-12-09
>   修，与源码版同规则）：先验键 = 字 + 拼音读音，形码字母码会与拼音字面撞键
>   （巧码 `的`=di 命中 `C 的 di -12` → 的 全被判给同码的 图/帆）；形码无多音，
>   先验本就无意义。lua 不传偏置路径 + C++ `lua_dict_lex` 再兜一层。
> - `sentence_rewrites.tsv`（异形词转换，非规范形→规范形，等长替换）→ 新增
>   `llm.set_rewrites(path)`；beam 终态文本改写（sentences / 自信前缀 / OOV
>   词候选），不动搜索与 token 分数。全拼/带调/方言共用；**形码（xingma）
>   不加载**（码由字形派生，繁简字形码不同）。
> - 资源查找顺序与源码版一致：`<user>/<方案>/` → `<user>/rime_llm/` →
>   `<shared>/rime_llm/`。安装器「复制文件」把两张表**播种**到
>   `%APPDATA%\Rime\rime_llm\`（仅缺失时写，升级不覆盖用户编辑）。
> - 得/地消歧走方案层拼写分工（轻声 de 拼 `de-`，裸 `de` = 得/德），属方案数据，
>   插件版换同目录 dict/schema 即可用。
> - 验证：`smoke_dict_lex` 13/13、`smoke_beam_filter` 20/20；先验
>   `kept +priors prior=664`（luna）+ 缓存 v6 命中；改写自定义 `今天→今添`
>   与真实 11 对表均生效。另修 lua `live_esc/live` 定义晚于 `dict_lex_apply`
>   的既有 bug（debug_fusion 开 + 词典推导即 `attempt to call a nil value`）。

> **2026-12-09 源码版修复：地球拼音编码区音节分隔/Tab（v2026.12.09-3）**
> - 源码版：组句候选音节顶点改用**引擎音节格**（`live_lattice` 的
>   SyllableGraph 边 + 按词段「音节数==字数」DP）。旧实现用引擎 syllabary
>   （带调规范拼写 `jin1`）+ DP，terra 无调输入（`jin`）全 miss → 只剩词边界，
>   `preedit` 只有词间空格、Tab 不能按音节走。
> - 插件版本批**无代码改动**：其组句 preedit 走 `reuse_word_preedits`（复用同
>   span **引擎候选**的 preedit，本身就是引擎切分），terra 正常情况下不需要
>   自建 DP；仅当某词在引擎候选里缺失时才回落 `gen_preedit`（`syll_chars.tsv`
>   DP，安装包不带该表 → 无表时只有词间空格）。**Tab 逐音节跳仅源码版**
>   （官方 rime.dll 的 navigator 只认 C++ Phrase 的 spans）。若插件版在真机
>   复现同类现象，再按源码版思路移植。

### N-gram 组句候选（2026-11-23 第②段，插件版能力子集）

> **2026-12-03 晚已退役**：插件整句模式只保留 LLM beam；安装器不再提供
> ngram 两档，`_G.llm_ngram_group` 恒 false，`ngram_group` /
> `prefix_confirm` 读取端忽略，资产检查/下载入口与 CLI 动作已删。以下内容
> 仅作历史方案与回滚参考；`llm.ngram_*` 绑定仍留在 DLL 里但不再被调用。

#### 原生 sentence 路径（2026-12-01 Phase 2，code only，未部署）

- `llm_filter.lua` 已加 `native_gen`：`RIME_LLM_NATIVE_SENT=1` /
  `llm_rerank.native_sent` 时从引擎原生 `sentence` 候选取
  `text/weight/lead/lead_end` 作组句/概率源，不再调 `llm.ngram_sentences`；
  非显示原生句跳过；模式 3 的句子 CE 换选在原生下暂不重排（显示保持原生首选）。
- lua Candidate 绑定（我们构建的 rime.dll）：`weight/lead/lead_end`
  （`librime/plugins/lua/src/types.cc`，GetGenuineCandidate 剥 shadow；`plugins/*/`
  被 gitignore，绑定属本地 vendor 补丁，构建/分发须保留或落 patch）；首次因
  lua 插件目标无 `/utf-8`、中文注释被 GBK 误读编译失败，已改 ASCII 注释。
- **运行前提**：插件版要走该路径，需把官方 rime.dll 换成本仓库同源的 librime
  构建（含 octagram + lua 绑定；只换 librime、不重装 Weasel）；installer 写
  `grammar:` + 根目录 `wanxiang-lts-zh-hans.gram` 链接仍待做。
- **候选侧动态前缀（2026-12-01，`llm_rerank.prefix_dyn`，默认关）**：
  `pg_dyn_pick` 对窗口候选逐一发 **76 特征**门（`prefix_dyn_gate_model.lua`，
  与源码版同模型），`q ≥ τ` 的候选里取**最长**（同长取 q 大）；CE 求和只作
  特征、不作跨长度选择键。τ=0.94。76 维 = 47 基础 + ss12 + 17 新增（句首词
  边界 / 候选间相对量 / 长度归一化 / 词典词性）；词典词性用模型文件里的
  `words={[fnv1a32]=logf}` 表（万象 top20k，lua 侧 `pg_fnv32` 与 C++ 一致）。
  零头文件分发：`user\` 下多一个 `prefix_dyn_gate_model.lua`（缺文件 = 关闭，
  回退旧 `prefix_gate_model.lua` 的 lead 门）。研究库 `cpp/smoke_prefix_dyn.lua`
  + `eval/calib/dyn_pfx_lua_check.py` 为对拍冒烟（184 窗/498 行 76 维 + q 全等）。
- **门模型**：旧 lead 门继续用 `prefix_gate_model.lua`；动态前缀门是独立模型
  文件，默认关（A/B）。

- **简拼声母黏连修复（2026-12-01）**：`gen_preedit` 的 `syll_split` 与源码版
  `ngram_syll_dp` 同步改成代价 DP（合法切片 = 全拼 ∨ 简拼边〔首字母 / zh·ch·sh〕，
  代价 = 简拼边数、全拼优先）——旧实现只认全拼拼写，简拼词（我们=`wm`）在组合区
  会显示成 `wm` 而不是 `w m`。

`llm_rerank/ngram_group: true` 打开后，过滤器用**词级 N-gram beam** 生成
**top-20 整句候选**（2026-11-24：topk 5→20，供 lead 概率质量；显示仍只
1 条 = ngram 序第 1）。组句器在 `rime_llm.dll` 内（`cpp/ngram.cpp`）：万象
LTS `.gram`（Rime octagram 格式，44B 头 + Darts 双数组）+ 万象词库
（词→码→词频）做码串格 beam；`Octagram::Query` 逐项复刻。

- 生产参数：beam 32 / 每码位最多 8 条边 / 词频下限 10 / 上文尾部 10 字。
  实测 **14.6–15.5ms 每句**（14–30 码串），wiki A/B **hit@5 73% / 61%**
  （研究脚本 71% / 62%）；topk 20 实测 4.0→4.1ms/窗（beam 本就探索 32，
  只是输出截断不同）。与 `eval/tools/sentence_gen_gram.py` 留档
  **100/100 逐句一致**（文本+分数，误差 <1e-6）。对拍工具：
  `cpp/ngram_parity.lua` + 研究库 `eval/tools/ngram_parity_check.py`。
- **增量组句（2026-11-27）**：逐键续打跨键**复用逐码位剪枝 beam**——位置 i
  的剪枝结果只依赖码前缀 + 上文尾 + 参数（纯函数），恢复时只补旧位尾部边
  （旧句尾边带 is_rear 分不可复用）、再从旧码长续跑原循环。结果与全量
  **逐位一致**（200 句 × 6,741 前缀步 + 200 次 memo 对拍 fail=0，对拍脚本
  `NGRAM_MODE=incr` 自带逐键模拟）。逐键开销 4–15ms → **~1.2–2ms 且不随
  码长超线性涨**（30 码 5.7×、48 码 8.5×）；同输入重复调用（filter 重绘）
  走 memo 零成本。有效性 = 纯前缀延伸 + 同上文尾 + 同参数，不满足自动回落
  全量；检查点 ≤48 位（超长不建）。A/B：环境变量 `RIME_LLM_NGRAM_INCR=0`
  或 `_G.llm_ngram_incr=false`；`llm.ngram_status()` 带 fresh/resume/memo
  计数与最近耗时。冷路径另获 −23%（限边索引每码位只建一次，原每状态重复
  构建排序 32 次）。
- 词表索引：首次解析万象 dicts → 二进制 mmap 缓存（约 86MB/方案），
  二次加载近 0 秒；缓存路径 `llm_rerank\ngram_lex\<方案>.bin`。
- **插件版边界**：官方 rime.dll / TSF 没有推送通道、异步指纹随输入变化。
  整句模式**模式 1** = LLM beam（候选 1/2 直接出句，2026-12-03）；**模式 2/3**
  仍是「组句 top-20 + 3-token 窗口融合序 + 合并前缀确认」；
  **无按键刷新是源码版专有**（插件版在 processor 下一键执行确认，见源码版
  README）。
- **合并前缀确认（2026-11-24 定案，取代 5 条 lead 投票 + θ）**：组句侧
  `P(lead) = Σ exp(score−max) / Σ exp(score−max)`（按 lead 分组）≥ 0.95，
  且该文本必须是其同 span（`[seg_start, seg_start+lead_end)`）的融合序首选且 span 对齐 → 挂起。同精度下召回比
  「5 条 lead 全一致」高 51%（95.56% 精度 / 34.43% 召回 / K=5 +2,001）；
  阈值 0.90 落进双峰低谷（P∈[0.90,0.97) 精度仅 81.9%）。误确认只发生在
  组合区内（不上屏），可见可退格撤销。
- **联想不占「同 span 首选」（2026-11-27）**：门会跳过 `type=completion`
  候选再取同 span 首选（否则联想占位时精确词永远等不到确认）；`uniquified`
  合并项取 genuines、任一为精确即按精确。这是**单向放宽**。影响量级：显示序/
  尾块排序**不进确认门**（门与 `pg_score` 都读融合序），只有这一条相关；语料
  5,127 个 ok 窗里"联想落在窗内第 1 位"共 76 个（**1.5%**）为增益上界，真正
  新增还要过严格前缀 ∧ 上文≥4 字 ∧ P≥0.5 ∧ 模型 τ，预估 ≈ 窗数 1% 量级；
  精度待真机（W 行 `comp_window` 已记录）。

### 整句词频归因（2026-11-26）

整句模式一次 commit 上屏的是整个句子，把整句记成词条 = 键永不复现（实测
luna_pinyin 账本 8.4% 条目 ≥6 字，多段提交键还错配为「整句文本⊕尾段码」）。
现在 commit 时按「组合区已确认段」逐词归因（两版同构）：

- **普通段 / 前缀确认词** = 单词条 `(词, 段码)`——与字词模式键空间一致；
- **组句段** = 组句词路径（`Sentence.words` 的 `code_end` 偏移）按段码切片
  每词一条（如 `jintiandetianqi` → `今天:jintian / 的:de / 天气:tianqi`）；
- **N 词共享提交级 tick**（一次 commit 事件 +1，不是每词 +1——tick 是衰减
  年龄基准，每词 +1 会把一次长句变成全体历史词条加速衰老）；
- **整句键不再入账**；四重校验不过（Σ段文本≠提交文本 / 段码非纯小写 /
  full_code 与 live 码无后缀关系 / 词路径覆盖断裂）→ 回退旧行为整句入账；
- **C 行 v8 尾字段** `path` = `词:码/词:码/…`（归因 C 行码 = 各段码拼接 =
  完整提交码，修掉旧错配；ref 匹配放宽为窗码是提交码**后缀**即命中）；
  研究链 `corpus_std.iter_word_stream(expand=True)` 按 path 展开词流；
- **退款**：提交栈组记录，一条 M 整组退款（debug RF 行带 `n=词数`）；
- A/B：`RIME_LLM_SENTENCE_ATTR=0` / `_G.llm_sentence_attr=false`（回退
  旧行为）；无 composition 的边缘提交（简码补录路径）照旧。

条带来源：插件版 = commit_notifier（Clear 前触发）快照 `_G.llm_attr_strips`
（与捕获码队列 1:1 对齐消费）；源码版 = OnCommit 直读 composition（同一
窗口，与简码补录同语义）。

## 编译

需要 Visual Studio 2022（含 Build Tools）+ CMake + llama.cpp 源码（本机镜像 `D:\llama.cpp-mirror\`）。

编译前确认 `CMakeLists.txt` 中的 `LLAMA_ROOT`。**CPU 版**（2026-09-30 实测口径，构建树 = `cpp\build\`）：

```powershell
cd cpp
cmake -S . -B build -G "Visual Studio 17 2022" -A x64
cmake --build build --config Release --target rime_llm
```

post-build 自动复制 DLL 到 `user\`，产物同时留在 `build\Release\rime_llm.dll`。部署前需先**退出小狼毫**
（右键托盘 → 退出），复制 DLL 及其依赖，再重新启动、重新部署。

> lua 桥冒烟：`cpp\build_test_ctx_host.bat` 编出 `test_ctx_host.exe`（在 `cpp\` 直接运行，内部按相对路径
> 取 `build\Release\rime_llm.dll` 与 `..\user\*.lua`，无需任何绝对路径）。
> 线程数测定工具用 `cpp\build_bench_threads.bat`（cl 直编，输出 `bench_threads.exe`；预编译版在 `bin\`）。

> GPU 版（`rime_llm_cuda.cpp`）源码与构建仅本地留存，不发布。
> **cl 直编含中文源码必须加 `/utf-8`**（GBK 误读会把换行吞进注释，曾致 JSON 输出缺逗号）。

## 调试接口

- **常开语料**：`rime_llm_corpus.tsv`——`W`（每次满码尝试：编码/上文/引擎原序/评分窗/最终序/状态）、`C`（提交词/码/名次）、`M`（reset 场景边界）；`H` 为进程配置。**debug**：`rime_llm_debug.txt` 只写 P（耗时）/D（逐候选 CE/eff/频+/u1+/key/修正）/E（commit eff 前后）/R（reset 代次）/X（错误），用 W/C/M 事件 ID 关联；错误 X 始终写。
- **`get_scores()`**：C++ 插件在 `score()` 后保存原始分数，`llm.get_scores()` 返回 `{[候选词]=分数}` 的 Lua 表，仅用于调试分析（lua filter 层不消费）。

```lua
local ranked = llm.score(ctx, cands)     -- 排序表（正常使用）
local scores = llm.get_scores()          -- 数值分数（调试用）
```

- **`test_core.exe`**：CE 正确性（分层 vs gold 对比）+ 准确率/延迟回归基线（`test_baseline.json`），改评分逻辑后必跑。

## 安装器原理

`installer\install_plugin.ps1`（**单文件全部逻辑**；`install_plugin.bat` 为 ASCII 提权垫片——**优先 pwsh 7、回退系统自带 PowerShell 5.1**（.ps1 带 UTF-8 BOM，5.1 也能正确解析中文；无 BOM 时 5.1 按 ANSI 解码会在解析期就报错 = 双击闪退，2026-09-30 修）。2026-09-04 起原入口壳 + common.ps1 双文件合并：源码版 2026-08-27 改 setup.exe 分发后"两仓共用"已名存实亡，源码版动作与双版分支一并删除）。GUI 为**单页**（2026-09-30 起；与源码版 WeaselLLMSetup 同构）：方案接入（方案下拉）+ 总控（启用 / 模型路径 / 下载模型 / 模型状态）+ 触发条件（编码匹配 + 模式三档互斥单选：字词 / 音码整句 / 形码整句）+ 推理规模 + 诊断日志 + 安装（`复制文件`）+ 保存并生效 / 剥离 / 关闭（下载模型在总控的模型路径行）；**无日志框**，出错写 `installer\install_error.log`。`复制文件` / `下载模型` / `剥离` 各起一个 CLI 子进程——`copy-files`（停服务 + 清残留 → 二进制一律改名腾位 `*.llm_old`，复制失败回滚 → 启服务；顺带把 `data\rime_llm\` 的 `sentence_bias.tsv` / `sentence_rewrites.tsv` **播种**到 `%APPDATA%\Rime\rime_llm\`，缺失才写）、`download-model`（curl.exe 断点续传 ModelScope → `.download` 分片 → 完成转正；子进程输出轮询取末行做进度反馈）、`schema-add`（**先剥离后插入**——方案原状无论无 LLM / 本版 / 另一版组件均先剥净再全新插入，跨版自动转换；`model_path` 与已有参数逐键保留——`Read-LlmParams` 先读后剥、`Get-LlmCfgLines` 重建节时回填，重跑不重置用户自定义）、`schema-remove`（剥离两版组件行与 `llm_rerank` 节）；配置类动作完成后自动重新部署（15 秒有界等待，超时留后台）。参数读写为进程内轻量操作，不走子进程：`Read-LlmParams` 解析选中方案 `llm_rerank:` 节（缺键回 lua 默认）→ 控件回填；`Update-LlmSection` 原位重写节（组件行不动），保存后 `Invoke-Redeploy`。不碰注册表、不调 WeaselSetup。所有 schema 读写为 UTF-8 无 BOM。GUI/CLI 自动化测试：`installer\test_gui.ps1`（APPDATA 沙箱隔离 + `LLM_INSTALLER_NO_REDEPLOY` 钩子，pwsh 7 运行；复选框断言走 BM_CLICK + 落盘——WinForms 主题复选框的 BM_GETCHECK 跨进程读不到内部态；G9 断言"正常不写、出错才写 install_error.log"）。

---

# 许可证

本项目采用[署名许可协议](./LICENSE)：可自由使用（含商业用途），**无需作者同意**；用于商业用途时须注明作者来源（zhanghaozhecn，仓库：https://github.com/zhanghaozhecn/rime-llm-rerank）。
