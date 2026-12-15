# install_plugin.ps1 — 插件版安装器（单文件；GUI / CLI）
# 历史：原拆分 install_plugin.ps1（入口壳）+ common.ps1（两版共用逻辑）是为
# 跨仓同步——2026-08-27 源码版改用 setup.exe 安装包后共用已名存实亡，
# 2026-09-04 按用户定案合并为本仓库单文件，源码版动作与双版分支随之删除。
# GUI：双击 install_plugin.bat（提权）→ **单页**（2026-09-30 用户定案：与源码版
#   WeaselLLMSetup 尽量一致、并去掉"加/去 LLM 在另一页"的割裂）：
#     方案接入（方案下拉）→ 总控（启用 + 模型路径 + 下载模型 + 模型状态）→ 触发条件
#     （编码匹配 + 整句模式）→ 推理规模（CPU 线程数行含『实测线程数』）→ 诊断日志 →
#     安装（复制文件）→ 保存并生效 / 剥离 / 关闭。
# 底色：表单 BackColor = White（2026-10-01 用户定案：**两版底色统一为白**；
#   WinForms 的 BackColor 是环境属性，GroupBox/Label/CheckBox 未显式设色时会跟着继承）。
#   界面**不留日志框**：正常只更新状态行；出错写 installer\install_error.log
#   （GUI 程序所在目录）并弹一次框给出日志路径。
#   参数读写选中方案的 llm_rerank 配置节，保存后自动重新部署（两版配置节相同）。
# CLI：-CliAction status|install|copy-files|schema-add|schema-remove|download-model|bench
#      -SchemaName pdsp.schema.yaml -ModelPath d:\gguf_models\xxx.gguf（可选，写入配置）
#      bench = 线程数实测（起点 4 / 终点 8；t_cand = 20 个 3-token 候选
#              × CE2+CE3 两步、ctx=0 的生产字词口径；本机不足 5 线程不实测，
#              直接取最大线程数）
# 设计（2026-08-25 定稿）：安装器只做 文件操作 + schema 加/去 LLM 组件行（幂等）。
# 不碰注册表、不调 WeaselSetup、不做还原（切换 = 重装小狼毫 + 换原始方案配置）。

param(
  [string]$CliAction = "",
  [string]$SchemaName = "",
  [string]$ModelPath = "",
  [int]$BenchTrials = 41,       # 线程数实测：每档计时次数（GUI/CLI 默认 41 ≈ 30 秒）
  [int]$BenchCands = 0          # 兼容旧参数；生产字词固定 20 行/步（2026-12-10）
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ── 路径探测（载荷 = 本仓库 user\）─────────────────
$PluginSrc = Join-Path (Split-Path $PSScriptRoot -Parent) "user"   # 插件版仓库 user\
$PluginReady = Test-Path (Join-Path $PluginSrc "rime_llm.dll")
# Rime 用户文件夹，优先级：环境变量 RIME_LLM_USER_DIR（便携/测试显式指定）
# → 注册表 HKCU\Software\Rime\Weasel\RimeUserDir（便携模式小狼毫写的就是它）
# → %APPDATA%\Rime。2026-10-01：此前硬编码 APPDATA，便携部署下会指错目录。
function Get-RimeUserDir {
  if ($env:RIME_LLM_USER_DIR -and (Test-Path $env:RIME_LLM_USER_DIR)) { return $env:RIME_LLM_USER_DIR }
  try {
    $v = (Get-ItemProperty -Path 'HKCU:\Software\Rime\Weasel' -Name RimeUserDir -ErrorAction Stop).RimeUserDir
    if ($v -and (Test-Path $v)) { return $v }
  } catch { }
  return (Join-Path $env:APPDATA "Rime")
}
$RIME_USER = Get-RimeUserDir
$LUA_DIR = Join-Path $RIME_USER "lua"

# 2026-12-02 换装默认模型 = Chime BI-12L Q8_0（质量与 0.3B 打平、延迟更低）。
# 模型路径配置项已从 GUI 移除（仍可在方案 llm_rerank.model_path 手改）。
$DEFAULT_MODEL = Join-Path $RIME_USER "chime12l-q4km.gguf"
# 完整模型的体量下限（任意 .gguf 通用）：小于它 = 疑似半截/损坏
$MODEL_MIN_BYTES = 100MB
# A4（2026-11-21）：默认模型**精确体量**——下载转正与"已存在跳过"判据从
# ≥100MB 收紧为精确值，半截下载不再溜进生产；精确判据只约束默认模型名
# （自定义模型仍走 100MB 下限）。
# 2026-12-02 换装 Chime BI-12L Q8_0 → 241,563,712 B
$MODEL_EXPECTED_BYTES = 144537664
$DEFAULT_MODEL_NAME = "chime12l-q4km.gguf"
# 模型完整性判定：missing / suspect / ok（判据见上；GUI 状态行 / 保存拦截 /
# 下载确认 / 下载动作共用这一个口径，两版一致）
function Get-ModelState([string]$path) {
  $fi = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
  if (-not $fi) { return "missing" }
  if ([IO.Path]::GetFileName($path) -ieq $DEFAULT_MODEL_NAME -and $fi.Length -lt $MODEL_EXPECTED_BYTES) { return "suspect" }
  if ($fi.Length -lt $MODEL_MIN_BYTES) { return "suspect" }
  return "ok"
}
# 下载源（2026-12-02）：12L GGUF 以 **GitHub release asset 只上传一次**分发，
# 发版时把 URL 填到这里（示例：.../releases/download/models-20261202/chime12l-q4km.gguf）；
# 留空 = 下载按钮提示手动放置。
$MODEL_URL = "https://github.com/zhanghaozhecn/rime-llm-ime/releases/download/v2026.12.02-models/chime12l-q4km.gguf"

# ── N-gram 组句资产（2026-11-24 用户定案：打开开关时检测、可确认后自动下载）──
# 来源 = 万象 RIME-LMDG 官方 release：LTS 语法模型 + nightly 词库包（dicts.zip）。
# env 覆盖镜像/测试：RIME_LLM_NGRAM_URL / RIME_LLM_NGRAM_DICTS_URL。
$NGRAM_GRAM_NAME = "wanxiang-lts-zh-hans.gram"
$NGRAM_GRAM_URL = "https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/wanxiang-lts-zh-hans.gram"
$NGRAM_DICTS_URL = "https://github.com/amzxyz/RIME-LMDG/releases/download/dict-nightly/dicts.zip"
$NGRAM_GRAM_EXPECTED_BYTES = 390786092   # LTS 资产精确体量（转正判据）
$NGRAM_DICTS_MIN_BYTES = 10MB            # nightly 词库包体量浮动，只设下限
$NGRAM_DICT_NAMES = @("zi", "jichu", "duoyin", "diming", "mingren", "yiren")
# 万象引擎词典（2026-11-30 用户定案：万象词库与万象 ngram 必须配套）：
# 无声调合并词库（69 MB）；装到用户文件夹根并把 luna_pinyin patch 到 wanxiang。
$WXDICT_NAME = "wanxiang.dict.yaml"
$WXDICT_URL = "https://github.com/zhanghaozhecn/rime-llm-ime/releases/download/wanxiang-dict-20261130/wanxiang.dict.yaml"
$WXDICT_EXPECTED_BYTES = 69480838
function Get-WxDictPath {
  if ($env:RIME_LLM_WANXIANG_PATH) { return $env:RIME_LLM_WANXIANG_PATH }
  return (Join-Path $RIME_USER $WXDICT_NAME)
}
function Get-WxDictMinBytes {
  if ($env:RIME_LLM_WANXIANG_MIN_BYTES) { return [long]$env:RIME_LLM_WANXIANG_MIN_BYTES }
  return $WXDICT_EXPECTED_BYTES
}
# 下载完成后给 luna_pinyin 打 patch: translator/dictionary: wanxiang
# （与本机手工补丁同法；保留原文件内容，幂等）。
function Set-WanxiangEngineDict {
  $path = Join-Path $RIME_USER "luna_pinyin.custom.yaml"
  $lines = New-Object System.Collections.Generic.List[string]
  if (Test-Path -LiteralPath $path) {
    foreach ($ln in @(Get-Content -LiteralPath $path -Encoding UTF8)) { $lines.Add($ln) }
  }
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^(\s*)translator/dictionary:\s*(.*)$') {
      if ($Matches[2].Trim(' ', "`t", '"', "'") -eq "wanxiang") { return $true }
      $lines[$i] = $Matches[1] + "translator/dictionary: wanxiang"
      Set-Content -LiteralPath $path -Value $lines -Encoding utf8
      return $true
    }
  }
  $p = -1
  for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^patch:') { $p = $i } }
  if ($p -ge 0) {
    $end = $lines.Count
    for ($i = $p + 1; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -match '^\S') { $end = $i; break }
    }
    $lines.Insert($end, "  translator/dictionary: wanxiang")
  } else {
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne "") { $lines.Add("") }
    $lines.Add("patch:")
    $lines.Add("  translator/dictionary: wanxiang")
  }
  Set-Content -LiteralPath $path -Value $lines -Encoding utf8
  return $true
}
# 返回 @{ ok = $bool; why = "缺失原因（含路径，多行）" }
# -Real：绕过测试钩子走真实检测（下载完成后的校验必须看真文件）
function Get-NgramAssets {
  param([switch]$Real)
  # 测试钩子（2026-11-24）：LLM_INSTALLER_FAKE_NGRAM_FILE 指向的文件内容即
  # 判定结果（"ok" = 资产齐；其它非空内容 = 缺失原因原文）——沙箱测试准备
  # 不了 391MB 真资产，提示分支需要确定性。生产不设该变量 = 走真实检测。
  $ff = $env:LLM_INSTALLER_FAKE_NGRAM_FILE
  if (-not $Real -and $ff -and (Test-Path -LiteralPath $ff)) {
    $fake = (Get-Content -LiteralPath $ff -Raw -ErrorAction SilentlyContinue)
    if ($null -ne $fake) { $fake = $fake.Trim() }
    if ($fake -eq "ok") { return @{ ok = $true; why = "" } }
    if ($fake) { return @{ ok = $false; why = $fake } }
  }
  $gram = if ($env:RIME_LLM_NGRAM_PATH) { $env:RIME_LLM_NGRAM_PATH }
          else { Join-Path (Join-Path $RIME_USER "llm_ngram") $NGRAM_GRAM_NAME }
  $ddir = if ($env:RIME_LLM_NGRAM_DICT) { $env:RIME_LLM_NGRAM_DICT }
          else { Join-Path (Join-Path $RIME_USER "llm_ngram") "dicts" }
  $fi = Get-Item -LiteralPath $gram -ErrorAction SilentlyContinue
  if (-not $fi) {
    return @{ ok = $false; why = "缺少组句模型：$gram（约 391 MB）" }
  }
  if ($fi.Length -lt 300000000) {
    return @{ ok = $false; why = ("组句模型不完整（{0} MB，应为约 391 MB）：{1}" -f
              [Math]::Round($fi.Length / 1e6), $gram) }
  }
  $miss = @()
  foreach ($n in $NGRAM_DICT_NAMES) {
    if (-not (Test-Path -LiteralPath (Join-Path $ddir "$n.dict.yaml"))) {
      $miss += "$n.dict.yaml"
    }
  }
  if ($miss.Count -gt 0) {
    return @{ ok = $false; why = ("缺少词库（{0}/{1}）：{2}" -f
              ($NGRAM_DICT_NAMES.Count - $miss.Count), $NGRAM_DICT_NAMES.Count,
              (Join-Path $ddir ($miss -join ", "))) }
  }
  $wx = Get-WxDictPath
  $wfi = Get-Item -LiteralPath $wx -ErrorAction SilentlyContinue
  if (-not $wfi -or $wfi.Length -lt (Get-WxDictMinBytes)) {
    return @{ ok = $false; why = "缺少万象引擎词典：$wx（约 69 MB）" }
  }
  return @{ ok = $true; why = "" }
}
# N-gram 资产未就绪的统一提示文案（两版逐字一致；tail = 结尾问句）
function Format-NgramPrompt([string]$why, [string]$tail) {
  return ($why + "`n`n缺失时 N-gram 组句会自动关闭（60 秒后重试），不影响其它功能。`n可自动下载安装（万象 LTS 语言模型 + 词库 + 万象引擎词典，并把 luna_pinyin 的词典 patch 成 wanxiang），或把上面各项手动放到对应目录。`n`n" + $tail)
}

function Find-WeaselDir {
  # ① 注册表 WeaselRoot（安装器写入；最可靠）
  foreach ($k in @("HKLM:\SOFTWARE\Rime\Weasel", "HKLM:\SOFTWARE\WOW6432Node\Rime\Weasel")) {
    $root = (Get-ItemProperty $k -Name WeaselRoot -ErrorAction SilentlyContinue).WeaselRoot
    if ($root -and (Test-Path (Join-Path $root "rime.dll"))) { return $root }
  }
  # ② 常见安装位置（含 weasel-* 任意版本）
  foreach ($base in @("C:\Program Files\Rime", "C:\Program Files (x86)\Rime")) {
    $hit = Get-ChildItem $base -Directory -Filter "weasel-*" -ErrorAction SilentlyContinue |
           Where-Object { Test-Path (Join-Path $_.FullName "rime.dll") } |
           Sort-Object Name -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
  }
  foreach ($p in @("C:\Program Files\Rime\weasel-0.17.4",
                   "C:\Program Files (x86)\Rime\weasel-0.17.4",
                   "C:\Program Files\Rime\weasel-0.18.0",
                   "C:\Program Files (x86)\Rime\weasel-0.18.0")) {
    if (Test-Path (Join-Path $p "rime.dll")) { return $p }
  }
  $k = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" -ErrorAction SilentlyContinue |
       Where-Object { $_.DisplayName -like "*小狼毫*" -or $_.DisplayName -like "*Weasel*" } |
       Select-Object -First 1
  if ($k -and $k.InstallLocation -and (Test-Path (Join-Path $k.InstallLocation "rime.dll"))) {
    return $k.InstallLocation
  }
  return $null
}

# ── 程序文件夹（预装数据）里的方案 ──────────────────────────────
# Rime 的配置分两处：**用户文件夹** %APPDATA%\Rime（可写、优先）与**程序文件夹**
# <小狼毫安装目录>\data（预装方案 luna_pinyin / cangjie5 / bopomofo …，随安装包一起更新）。
# 两处的 *.schema.yaml 都要能选；但**只有用户文件夹里的才算"用户的方案"**：
# 写程序文件夹既需要管理员、又会被下次升级覆盖 → 对预装方案一律先复制到用户文件夹
# 再改（Rime 解析顺序本就是用户文件夹优先，这也是 Rime 官方的手改做法）。
function Get-SharedDataDir {
  $d = Find-WeaselDir
  if ($d) {
    $s = Join-Path $d "data"
    if (Test-Path $s) { return $s }
  }
  return ""
}

# 解析方案路径：用户文件夹命中即返回；只在程序文件夹（预装）时按需复制到用户文件夹。
# $copyToUser = $true（任何写入前）→ 返回用户文件夹里的路径（并可选日志说明复制动作）
function Resolve-SchemaPath([string]$name, [bool]$copyToUser, $Log) {
  $up = Join-Path $RIME_USER $name
  if (Test-Path $up) { return $up }
  $shared = Get-SharedDataDir
  if ($shared) {
    $sp = Join-Path $shared $name
    if (Test-Path $sp) {
      if (-not $copyToUser) { return $sp }
      if (-not (Test-Path $RIME_USER)) { New-Item -ItemType Directory -Path $RIME_USER -Force | Out-Null }
      Copy-Item $sp $up -Force
      if ($Log) { & $Log ("  程序文件夹预装方案 → 已复制到用户文件夹: " + $name) }
      return $up
    }
  }
  throw "方案文件不存在: $name（用户文件夹与程序文件夹均未找到；点『刷新』重扫）"
}

# 5.1 陷阱: EAP=Stop 下原生命令写 stderr 会抛终止错误（2>$null 不豁免）
function Invoke-Native([string]$exe, [string[]]$argList) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try { & $exe @argList 2>$null } catch { }
  finally { $ErrorActionPreference = $prev }
}

function Stop-WeaselService {
  Invoke-Native taskkill @("/f", "/im", "WeaselServer.exe") | Out-Null
  Invoke-Native taskkill @("/f", "/im", "WeaselDeployer.exe") | Out-Null
  Start-Sleep -Seconds 2
}
function Start-WeaselService([string]$installDir, $Log) {
  $exe = Join-Path $installDir "WeaselServer.exe"
  if (Test-Path $exe) {
    # 降权启动（2026-09-10 真机踩坑）：本安装器经 bat 提权垫片以管理员运行，
    # 直接 Start-Process 会让 WeaselServer 继承管理员令牌——提权进程读非提权
    # 应用（WPS/Word）的 ROT 对象被 DCOM 安全边界拒绝，COM 光标上文旁路
    # 整层失效（UIA 不受影响——辅助功能框架允许跨权限读取）。经 explorer.exe
    # 代启回落普通用户令牌（explorer 恒为非提权，其子进程继承之）。
    Start-Process -FilePath "explorer.exe" -ArgumentList "`"$exe`""
    & $Log "  算法服务已启动（explorer 代启·普通权限）"
  }
}

# 替换二进制：一律改名腾位（2026-08-26 简化——只此一条路径，不再直接复制 /
# MoveFileEx 延迟替换）。Windows 允许改名加载中的镜像：目标先改名 *.llm_old
# （旧镜像留给运行中的进程继续用），再复制新文件；复制失败则回滚改名，避免
# 目标缺失。*.llm_old 由下次安装开始时的 Clean-OldBinaries 清理。
function Copy-Binary([string]$s, [string]$d, $Log) {
  $bak = $null
  if (Test-Path $d) {
    $bak = $d + ".llm_old"
    Move-Item $d $bak -Force -ErrorAction Stop
    & $Log ("  " + [IO.Path]::GetFileName($d) + " → .llm_old（旧镜像留给运行中的进程，下次安装时清理）")
  }
  try { Copy-Item $s $d -Force -ErrorAction Stop }
  catch {
    if ($bak -and (Test-Path $bak)) { Move-Item $bak $d -Force -ErrorAction SilentlyContinue }
    throw
  }
}
function Clean-OldBinaries([string]$dir, $Log) {
  $old = Get-ChildItem $dir -Filter "*.llm_old" -ErrorAction SilentlyContinue
  if ($old) { $old | Remove-Item -Force -ErrorAction SilentlyContinue; & $Log ("  清理 " + $old.Count + " 个改名残留") }
}

# A2（2026-11-21）：部署结果结构化——返回 ok / background / manual / failed / skipped，
# 并打 [REDEPLOY=…] 机器可读行（GUI 子进程动作按输出扫描，直接调用按返回值）。
# 此前保存流程的失败判定靠"提示|失败|错误"关键词匹配日志行，"请手动重新部署"
# 这类消息不含关键词 → 被误报成成功，用户以为生效了实际没部署。
function Invoke-Redeploy([string]$installDir, $Log) {
  # 测试钩子：沙箱 GUI/CLI 自动化静默跳过（机制同源码版
  # WEASEL_LLM_SETUP_NO_REDEPLOY；测试子进程继承环境变量一并生效）
  if ($env:LLM_INSTALLER_NO_REDEPLOY) {
    & $Log "  （测试模式：跳过重新部署）"
    & $Log "  [REDEPLOY=skipped]"
    return "skipped"
  }
  $deployer = Join-Path $installDir "WeaselDeployer.exe"
  if (Test-Path $deployer) {
    & $Log "  触发重新部署（WeaselDeployer /deploy）…"
    try {
      $p = Start-Process -FilePath $deployer -ArgumentList "/deploy" -PassThru -ErrorAction Stop
      # 只等 15 秒拿快速退出码（成功 / 互斥冲突）。真机曾遇 deployer 在
      # EndMaintenance 的管道应答 ReadFile（无超时）中挂死——部署本身已完成，
      # 不能无限 -Wait 卡死安装器；超时则留后台继续，不杀进程
      if ($p.WaitForExit(15000)) {
        & $Log ("  重新部署退出码: " + $p.ExitCode)
        & $Log "  [REDEPLOY=ok]"
        return "ok"
      } else {
        & $Log "  重新部署仍在后台进行（已不再等待）；完成后输入法自动生效，若候选异常请托盘手动重新部署"
        & $Log "  [REDEPLOY=background]"
        return "background"
      }
    } catch {
      & $Log "  [警告] 自动重新部署失败，请手动：托盘小狼毫 → 重新部署"
      & $Log "  [REDEPLOY=failed]"
      return "failed"
    }
  } else {
    & $Log "  请手动重新部署：托盘小狼毫 → 重新部署"
    & $Log "  [REDEPLOY=manual]"
    return "manual"
  }
}

# ── schema 加 LLM 组件行（幂等，位置校验）────────
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Read-Schema([string]$path) { [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8) }
function Write-Schema([string]$path, $lines) { [IO.File]::WriteAllLines($path, $lines, $Utf8NoBom) }

# ── 参数编辑（『参数配置』页 + schema-add 参数保留共用）──────────
# 键集与默认值 = user\llm_filter.lua / llm_processor.lua 的 cfg；
# model_path 不在参数表（安装页模型路径框 / 加 LLM 写入），更新节时原样保留。
# com_context 已删（2026-09-29 定案：旁路无常关配置，排障改 llm_processor.lua
# 头部 com_ctx_enabled）——方案里残留的旧行在 GUI 保存/重跑加 LLM 重建节时剥除。
# min_tokens 已删（2026-09-30 定案：最少上文 token 恒为 1，代码默认保留、不给用户改）
# ——同样只在重建节时剥除，不做专门清理。
# min_code_len / max_code_len 已废弃（2026-09-30 定案：改为 code_pattern 正则匹配，
# 语义同 Rime speller/auto_select_pattern 的全串匹配）——旧行同样在重建节时剥除。
# freq_beta 已删（2026-11-05 定案：标定产物退出用户配置面——用户没有标定能力；
# FREQ_BETA=12 为 llm_filter.lua 内置常数，与 τ=400 同待遇（v3 六维联合标定 2026-11-06））——方案里残留的旧行读取端
# 忽略，保存/重跑加 LLM 重建节时剥除。
# expected_length_weight 已删（2026-11-07 用户定案：整句偏好改由布尔键
# 直接实现——满长/满覆盖候选一组直接优先，不再需要 elw·span 间接量）。
# two_code_sentence 已删（2026-11-22 用户定案：泛化为 sentence_mode 整句
# 模式——候选覆盖整个活动段（音节数一致）才进 LLM 评分窗，span 判定，
# 简拼/单韵母短码天然正确；两码方案下与旧"词长==⌊码长/2⌋"逐位等价。
# 旧键读取端兜底一次，保存/重建节时剥除。
# prefix_confirm（2026-11-23 用户定案、2026-11-24 并入 ngram_group）：前缀
# 自动确认的唯一信号源是组句 lead，故与「N-gram 组句候选」共用同一个开关；
# 独立键退役（旧行读取端忽略，保存/重建节时剥除）。
$PARAM_DEFAULTS = [ordered]@{
  enabled = $false
  code_pattern = '.{4}'   # 仅 4 码；4 码以上 .{4,} / 3-4 码 .{3,4} / 指定字母 [abcde]{4}
  cpu_cores = 4
  # ↑ 2026-12-10 用户令：字词模式 CE 固定行/步并退出配置面（CE1-3 三步，
  #   CE1 免费；旧键读取端忽略、保存不再写出）。max_tokens（上文 token 上限）
  #   亦退出配置面。整句直通不消费 ce_cands——GUI 整句档该行只显示
  #   sent_beam（组句束宽 4-8，默认 4；2026-12-13 用户令 6→4）。
  sent_beam = 4
  # 2026-12-15：第二句显示阈值 sent_c2_tau（p2 ≥ 阈值才显示；0-1 默认 0.01）。
  sent_c2_tau = 0.01
  sentence_mode = $false; debug_fusion = $false
  # 2026-12-08：形码方案（关词典繁简转换 + 异形词表；GUI 模式选「形码整句」，
  # 与 sentence_mode 组合成三档单选）
  xingma = $false
  # 2026-12-03 用户定案：整句模式只保留 LLM beam 一种，ngram 两档退役。
  # 两键保留在读取/写回面（旧方案兼容），落盘恒 false。
  ngram_group = $false
  prefix_confirm = $false
  # 2026-12-15：额外选重键（原全量重算键；单键字符或 Rime 键名）——
  # 全量精算每键后台自动执行、隐藏槽位 + 独立提示条；本键选取精算句。
  # 缺键/默认 = 反引号；显式空串 = 关闭自动精算与选重。
  rebeam_key = '`'
  # 2026-12-15：异步计算条开关 cloud_hint（仅整句模式显示/生效；默认开；
  # 关 = 只隐藏独立提示条，后台自动精算与精算选重键仍照常工作）。
  cloud_hint = $true
}
$PARAM_INT_KEYS  = @("cpu_cores","sent_beam")
$PARAM_DBL_KEYS  = @("sent_c2_tau")
$PARAM_BOOL_KEYS = @("sentence_mode","xingma","debug_fusion","ngram_group","prefix_confirm","cloud_hint")
# 字符串型参数（不做数值解析，原样写回；空串合法）
$PARAM_STR_KEYS  = @("code_pattern","rebeam_key")

function Format-F2([double]$x) {
  [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, "{0:F2}", $x)
}
# 阈值类小数（0-1）写 yaml 用：最多 6 位小数、去尾零，InvariantCulture
function Format-Tau([double]$x) {
  [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, "{0:0.######}", $x)
}
function Convert-ParamDouble([string]$s, [ref]$out) {
  [double]::TryParse($s, [System.Globalization.NumberStyles]::Float,
                     [System.Globalization.CultureInfo]::InvariantCulture, $out)
}

# 读方案 llm_rerank 节的裸 key:value（注释行/行尾注释剔除、引号去壳；
# 无节返回 $null）。值一律字符串，类型解析由调用方按键做。
# 注意：键必须在行匹配后立刻取局部变量——后面的引号判断 -match 会覆盖
# $Matches（且该正则无捕获组，$Matches[1] 变 null → 哈希索引抛错，
# 2026-09-29 沙箱测试 trace 抓出：带引号 model_path 一行即炸整节读取）
function Read-LlmParams([string]$schemaPath) {
  $inCfg = $false; $p = $null
  foreach ($ln in (Read-Schema $schemaPath)) {
    if (-not $inCfg) {
      if ($ln -match '^llm_rerank:') { $inCfg = $true; $p = @{} }
      continue
    }
    if ($ln -match '^\S') { break }
    if ($ln -match '^\s+([A-Za-z_][A-Za-z0-9_]*):(.*)$') {
      $key = $Matches[1]
      $v = $Matches[2].Trim()
      $v = $v -replace '\s+#.*$', ''
      # 引号去壳：双引号（历史 model_path 风格）与单引号（code_pattern 正则风格，
      # 2026-09-30）都要剥——只剥双引号会让正则值带壳，读回界面/逐键保留全错
      if ($v -match '^".*"$' -or $v -match "^'.*'$") { $v = $v.Substring(1, $v.Length - 2) }
      # rebeam_key 显式空串 '' 有意义（= 关闭自动精算与选重），不能再被空值
      # 过滤吞掉；其余键保持旧口径（空值 = 缺省用默认）。
      if ($v -ne '' -or $key -eq 'rebeam_key') { $p[$key] = $v }
    }
  }
  return $p
}

# 用参数表重写 llm_rerank 节（原位替换，组件行不动；节必须已存在）。
# modelPath 非空写生效行，空写注释占位（与 Get-LlmCfgLines 同款）。
function Update-LlmSection([string]$schemaPath, [hashtable]$p, [string]$modelPath) {
  $lines = Read-Schema $schemaPath
  $start = -1
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^llm_rerank:') { $start = $i; break }
  }
  if ($start -lt 0) { throw "方案内没有 llm_rerank 配置节——请先点『接入 LLM』" }
  $end = $start + 1
  while ($end -lt $lines.Count -and $lines[$end] -notmatch '^\S') { $end++ }
  # 注意：@() 数组元素里 "str" + $(if ...) 会被拆成两个元素（实测，2026-09-29
  # 沙箱测试抓出：enabled: 与 false 分家两行）——拼接一律用字符串内插 $()
  $sec = @(
    "llm_rerank:",
    "  enabled: $(if ($p.enabled) { 'true' } else { 'false' })",
    "  code_pattern: $(Convert-ToYamlScalar $p.code_pattern)",
    "  sent_beam: $($p.sent_beam)",
    "  sent_c2_tau: $(Format-Tau ([double]$p.sent_c2_tau))",
    "  cpu_cores: $($p.cpu_cores)",
    "  sentence_mode: $(if ($p.sentence_mode) { 'true' } else { 'false' })",
    "  xingma: $(if ($p.xingma) { 'true' } else { 'false' })",
    "  ngram_group: false",
    "  prefix_confirm: false",
    "  debug_fusion: $(if ($p.debug_fusion) { 'true' } else { 'false' })"
  )
  $rk = [string]$p.rebeam_key
  if ($rk) { $sec += "  rebeam_key: " + (Convert-ToYamlScalar $rk) }
  else { $sec += "  rebeam_key: ''" }
  if ($p.cloud_hint -eq $false) { $sec += "  cloud_hint: false" }
  else { $sec += "  cloud_hint: true" }
  if ($modelPath) { $sec += "  model_path: " + (Convert-ToYamlPath $modelPath) }
  else { $sec += "  # model_path: <绝对路径；默认 = ${env:APPDATA}\Rime\MNN-Pocket-0.3B-Base-Q8_0.gguf>" }
  $out = @()
  if ($start -gt 0) { $out += $lines[0..($start - 1)] }
  $out += $sec
  if ($end -lt $lines.Count) { $out += $lines[$end..($lines.Count - 1)] }
  Write-Schema $schemaPath $out
}

# prior（Read-LlmParams 结果）按类型并入默认表；enabled 不并入——
# 加 LLM 视为重新启用意图，节内恒写 true（关闭用参数页/去 LLM）
function Merge-LlmParams($prior) {
  $d = @{}
  foreach ($k in $PARAM_DEFAULTS.Keys) { $d[$k] = $PARAM_DEFAULTS[$k] }
  if ($prior) {
    foreach ($k in $PARAM_INT_KEYS) {
      if ($prior.ContainsKey($k)) {
        $n = 0
        if ([int]::TryParse($prior[$k], [ref]$n)) { $d[$k] = $n }
      }
    }
    foreach ($k in $PARAM_DBL_KEYS) {
      if ($prior.ContainsKey($k)) {
        $x = 0.0
        if (Convert-ParamDouble $prior[$k] ([ref]$x)) { $d[$k] = $x }
      }
    }
    foreach ($k in $PARAM_BOOL_KEYS) {
      if ($prior.ContainsKey($k)) { $d[$k] = ($prior[$k] -ieq "true") }
    }
    # 整句模式迁移兜底（2026-11-22）：旧键 two_code_sentence 只在
    # 新键缺席时生效——重跑加 LLM/重建节时值不丢，落盘即换新键
    if ((-not $prior.ContainsKey("sentence_mode")) -and
        $prior.ContainsKey("two_code_sentence")) {
      $d.sentence_mode = ($prior["two_code_sentence"] -ieq "true")
    }
    foreach ($k in $PARAM_STR_KEYS) {
      if ($prior.ContainsKey($k)) { $d[$k] = [string]$prior[$k] }
    }
  }
  return $d
}

# llm_rerank 配置节；modelPath 非空时写为生效行（反斜杠→正斜杠，含空格则加引号），
# 留空则保持注释示例（运行时默认 %APPDATA%\Rime\MNN-Pocket-0.3B-Base-Q8_0.gguf）。
# prior = 重跑加 LLM 时方案里已有的参数（Read-LlmParams 结果）——先剥后插
# 重建节时逐键保留，防止重跑把用户自定义参数重置回默认（model_path 同思路）。
function Get-LlmCfgLines([string]$modelPath, $prior, [bool]$enabled = $true) {
  $d = Merge-LlmParams $prior
  $l = @(
    "", "llm_rerank:",
    "  enabled: $(if ($enabled) { 'true' } else { 'false' })",
    "  code_pattern: $(Convert-ToYamlScalar $d.code_pattern)",
    "  sent_beam: $($d.sent_beam)",
    "  sent_c2_tau: $(Format-Tau ([double]$d.sent_c2_tau))",
    "  cpu_cores: $($d.cpu_cores)",
    "  sentence_mode: $(if ($d.sentence_mode) { 'true' } else { 'false' })",
    "  xingma: $(if ($d.xingma) { 'true' } else { 'false' })",
    "  ngram_group: false",
    "  prefix_confirm: false",
    "  debug_fusion: $(if ($d.debug_fusion) { 'true' } else { 'false' })"
  )
  $rk = [string]$d.rebeam_key
  if ($rk) { $l += "  rebeam_key: " + (Convert-ToYamlScalar $rk) }
  else { $l += "  rebeam_key: ''" }
  $l += "  cloud_hint: $(if ($d.cloud_hint) { 'true' } else { 'false' })"
  if ($modelPath) { $l += "  model_path: " + (Convert-ToYamlPath $modelPath) }
  else { $l += "  # model_path: <绝对路径；默认 = ${env:APPDATA}\Rime\MNN-Pocket-0.3B-Base-Q8_0.gguf>" }
  return $l
}
function Convert-ToYamlPath([string]$p) {
  $q = $p -replace '\\', '/'
  if ($q -match '\s') { $q = '"' + $q + '"' }
  return $q
}
# 任意标量（非路径）：含 YAML 特殊首字符/空格/注释符/反斜杠时加引号。
# code_pattern 常含 { } [ ] . \ 等——其中 {[ 是 YAML 流式集合起始符，
# 且**双引号标量里 \d 这类非法转义会直接报错**，故一律用单引号
# （内部单引号写两遍转义），正则原样保留。
function Convert-ToYamlScalar([string]$s) {
  if ($null -eq $s) { return "''" }
  if ($s -eq '' -or $s -match '^\s|\s$' -or $s -match '[\\\{\[\]\}:,\#&*!\|>%@`"'']') {
    return "'" + ($s -replace "'", "''") + "'"
  }
  return $s
}
# 方案已有 llm_rerank 节时补写 model_path（节内已有生效行则不动）
function Add-ModelPathToExisting([System.Collections.Generic.List[string]]$out, [string]$modelPath, $Log) {
  $idx = -1
  for ($i = 0; $i -lt $out.Count; $i++) { if ($out[$i] -match '^llm_rerank:') { $idx = $i; break } }
  if ($idx -lt 0) { return $false }
  for ($i = $idx + 1; $i -lt $out.Count; $i++) {
    if ($out[$i] -match '^\S') { break }
    if ($out[$i] -match '^\s+model_path:\s*\S') { & $Log "  llm_rerank 已有生效 model_path，未改动"; return $false }
  }
  $out.Insert($idx + 1, "  model_path: " + (Convert-ToYamlPath $modelPath))
  & $Log ("  + model_path: " + (Convert-ToYamlPath $modelPath))
  return $true
}

# 插件版组件行：processors 最前 lua_processor + uniquifier 后 lua_filter + llm_rerank 节
# prior = 参数来源（Read-LlmParams 结果 或 界面参数表），重建配置节时逐键保留
# enabled = 写进节的 enabled（GUI 保存 = 复选框状态；CLI 接入 = true）
function Edit-SchemaPlugin([string]$schemaPath, [string]$modelPath, $Log, $prior, [bool]$enabled = $true) {
  $lines = Read-Schema $schemaPath
  if (($lines | Where-Object { $_ -match '^\s*-\s+llm_filter\s*$' }).Count -gt 0) {
    throw "方案里已有源码版组件（- llm_filter）——插件版与源码版二选一，请先重装小狼毫并恢复原始方案配置"
  }
  $changed = $false
  $hasProc = ($lines | Where-Object { $_ -match 'lua_processor@\*llm_processor' }).Count -gt 0
  $hasFilt = ($lines | Where-Object { $_ -match 'lua_filter@\*llm_filter' }).Count -gt 0
  $hasCfg  = ($lines | Where-Object { $_ -match '^llm_rerank:' }).Count -gt 0
  # $out 必须无条件填充（原实现只在插 processor 时填充——幂等重跑时为空表，
  # 导致后续 filter/cfg 分支在空表上操作）
  $out = New-Object System.Collections.Generic.List[string]
  if (-not $hasProc) {
    $inEngine = $false; $inProc = $false; $inserted = $false
    foreach ($ln in $lines) {
      if ($ln -match '^engine:') { $inEngine = $true }
      elseif ($inEngine -and $ln -match '^\S') { $inEngine = $false; $inProc = $false }
      if ($inEngine -and $ln -match '^\s+processors:') { $inProc = $true; [void]$out.Add($ln); continue }
      if ($inProc -and $ln -match '^\s+-\s') {
        [void]$out.Add("    - lua_processor@*llm_processor"); $inProc = $false; $inserted = $true
      }
      [void]$out.Add($ln)
    }
    if ($inserted) { & $Log "  + processors: lua_processor@*llm_processor（最前）"; $changed = $true }
    else { throw "未找到 processors 块，无法插入组件" }
  } else {
    foreach ($l in $lines) { [void]$out.Add($l) }
  }
  if (-not $hasFilt) {
    $inFilt = $false; $inserted = $false
    for ($i = 0; $i -lt $out.Count; $i++) {
      if ($out[$i] -match '^\s+filters:') { $inFilt = $true; continue }
      if ($inFilt -and $out[$i] -match '^\s+- uniquifier') {
        $out.Insert($i + 1, "    - lua_filter@*llm_filter")
        $inserted = $true; break
      }
    }
    if ($inserted) { & $Log "  + filters: lua_filter@*llm_filter（uniquifier 之后）"; $changed = $true }
    else { throw "未找到 filters 块或 uniquifier，无法插入组件" }
  }
  if (-not $hasCfg) {
    Get-LlmCfgLines $modelPath $prior $enabled | ForEach-Object { [void]$out.Add($_) }
    & $Log ("  + llm_rerank: 配置节（enabled: " + $(if ($enabled) { 'true' } else { 'false' }) + "）"); $changed = $true
  } elseif ($modelPath) {
    if (Add-ModelPathToExisting $out $modelPath $Log) { $changed = $true }
  }
  if ($changed) { Write-Schema $schemaPath $out; & $Log "  schema 已更新（幂等，重复运行不重复插入）" }
  else { & $Log "  schema 组件已存在，无需修改" }
}

# 方案是否需要"重建接入"（缺节 / 缺本版组件行 / 残留另一版组件行）
# 返回 @{ Rebuild=$true/$false; Why="..." }
function Test-SchemaNeedsRebuild([string]$schemaPath) {
  $lines = Read-Schema $schemaPath
  $hasProc = ($lines | Where-Object { $_ -match 'lua_processor@\*llm_processor' }).Count -gt 0
  $hasFilt = ($lines | Where-Object { $_ -match 'lua_filter@\*llm_filter' }).Count -gt 0
  $hasCfg  = ($lines | Where-Object { $_ -match '^llm_rerank:' }).Count -gt 0
  $hasOther = ($lines | Where-Object { $_ -match '^\s*-\s+llm_filter\s*$' }).Count -gt 0
  $why = @()
  if (-not $hasCfg) { $why += "无配置节" }
  if (-not $hasProc) { $why += "缺 lua_processor" }
  if (-not $hasFilt) { $why += "缺 lua_filter" }
  if ($hasOther) { $why += "残留源码版组件行" }
  return [pscustomobject]@{ Rebuild = ($why.Count -gt 0); Why = ($why -join "、") }
}

# 用**界面参数**重建接入（剥净两版组件行 → 插入本版组件行 → 按界面值写节）
function Edit-SchemaRebuild([string]$schemaPath, [hashtable]$p, [string]$modelPath, $Log, $quiet = $null) {
  $sink = if ($quiet) { $quiet } else { $Log }
  Edit-SchemaRemove $schemaPath $sink      # 剥净两版组件行 + 旧节
  Edit-SchemaPlugin $schemaPath $modelPath $sink $p $p.enabled
}

# 读方案 llm_rerank 节内已生效的 model_path（先剥离后添加时保留用户已设路径）
function Get-ActiveModelPath([string]$schemaPath) {
  $lines = Read-Schema $schemaPath
  $inCfg = $false
  foreach ($ln in $lines) {
    if ($ln -match '^llm_rerank:') { $inCfg = $true; continue }
    if ($inCfg) {
      if ($ln -match '^\S') { return $null }
      if ($ln -match '^\s+model_path:\s*(.+?)\s*$') { return $Matches[1].Trim('"') }
    }
  }
  return $null
}

# 去除 LLM 组件：processor/filter 组件行 + llm_rerank 整节（含前置空行）。
# 同时剥另一版组件行（- llm_filter）——从源码版切换过来的方案直接收敛
function Edit-SchemaRemove([string]$schemaPath, $Log) {
  $lines = Read-Schema $schemaPath
  $out = New-Object System.Collections.Generic.List[string]
  $inCfg = $false; $removed = 0
  foreach ($ln in $lines) {
    if ($inCfg) {
      if ($ln -match '^\S') { $inCfg = $false } else { $removed++; continue }
    }
    if ($ln -match '^\s*-\s+lua_processor@\*llm_processor\s*$' -or
        $ln -match '^\s*-\s+lua_filter@\*llm_filter\s*$' -or
        $ln -match '^\s*-\s+llm_filter\s*$') { $removed++; continue }
    if ($ln -match '^llm_rerank:') {
      $removed++
      if ($out.Count -gt 0 -and $out[$out.Count - 1] -match '^\s*$') {
        [void]$out.RemoveAt($out.Count - 1); $removed++
      }
      $inCfg = $true; continue
    }
    [void]$out.Add($ln)
  }
  if ($removed -eq 0) { & $Log "  未发现 LLM 组件，文件未改动"; return }
  Write-Schema $schemaPath $out
  & $Log ("  已移除 LLM 组件（含配置节）共 " + $removed + " 行")
}

function Get-SchemaPath([string]$schemaName) {
  # 写入动作一律落到用户文件夹（预装方案会先被复制过来）
  return (Resolve-SchemaPath $schemaName $true $null)
}

# ── 安装动作（GUI 的 CLI 子进程执行）──────────────
function Copy-FilesPluginAction($Log) {
  & $Log "── 复制插件版文件 ──"
  $installDir = Find-WeaselDir
  if (-not $installDir) { throw "未找到小狼毫安装目录。请先安装官方小狼毫 0.17.x" }
  & $Log "  安装目录: $installDir"
  foreach ($f in @("rime_llm.dll", "llm_filter.lua", "llm_processor.lua", "prefix_gate_model.lua", "prefix_dyn_gate_model.lua")) {
    if (-not (Test-Path (Join-Path $PluginSrc $f))) { throw "插件版文件不完整: 缺 $f" }
  }

  & $Log "[1/3] 停止算法服务 + 清理上次安装的旧二进制"
  Stop-WeaselService
  Clean-OldBinaries $installDir $Log
  & $Log "[2/3] 复制插件文件"
  foreach ($d in @("rime_llm.dll", "llama.dll", "ggml.dll", "ggml-base.dll", "ggml-cpu.dll")) {
    $s = Join-Path $PluginSrc $d
    if (Test-Path $s) {
      Copy-Binary $s (Join-Path $installDir $d) $Log
      & $Log ("  + " + $d)
    }
  }
  if (-not (Test-Path $LUA_DIR)) { New-Item -ItemType Directory -Path $LUA_DIR -Force | Out-Null }
  foreach ($l in @("llm_filter.lua", "llm_processor.lua", "prefix_gate_model.lua", "prefix_dyn_gate_model.lua")) {
    Copy-Item (Join-Path $PluginSrc $l) (Join-Path $LUA_DIR $l) -Force
    & $Log ("  + lua\" + $l)
  }
  # B1（2026-11-21）：实时调试查看器随安装部署——此前只随仓库分发（debug\），
  # 启动又依赖仓库路径，用户删了仓库就永久失去排障入口。落 Rime 用户目录
  # llm_rerank\viewer\（与本 dll/lua 同一"用户文件夹"口径）
  $dbgSrc = Join-Path (Split-Path $PSScriptRoot -Parent) "debug"
  if (Test-Path (Join-Path $dbgSrc "llm_debug_view.ps1")) {
    $dbgDir = Join-Path $RIME_USER "llm_rerank\viewer"
    if (-not (Test-Path $dbgDir)) { New-Item -ItemType Directory -Path $dbgDir -Force | Out-Null }
    foreach ($f in @("llm_debug_view.ps1", "open_debug_window.bat")) {
      Copy-Item (Join-Path $dbgSrc $f) (Join-Path $dbgDir $f) -Force
      & $Log ("  + viewer\" + $f)
    }
  }
  # 方案无关资源（2026-12-08）：整句读音先验 + 异形词改写表。落 Rime 用户
  # 目录 rime_llm\（与源码版 llm_asset_path 的 user/rime_llm 同序）。**只在
  # 缺失时播种**——这两张表用户可直接编辑，升级不得覆盖用户改动。
  $dataSrc = Join-Path (Split-Path $PSScriptRoot -Parent) "data\rime_llm"
  if (Test-Path $dataSrc) {
    $dataDir = Join-Path $RIME_USER "rime_llm"
    if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
    foreach ($f in @("sentence_bias.tsv", "sentence_rewrites.tsv")) {
      $s = Join-Path $dataSrc $f
      $d = Join-Path $dataDir $f
      if ((Test-Path $s) -and -not (Test-Path $d)) {
        Copy-Item $s $d -Force
        & $Log ("  + rime_llm\" + $f + "（播种）")
      }
    }
  }
  & $Log "[3/3] 启动服务"
  Start-WeaselService $installDir $Log
  & $Log "完成。"
}

function Schema-AddAction([string]$schemaName, [string]$modelPath, $Log) {
  & $Log "── 方案配置加入 LLM 组件 ──"
  $schemaPath = Get-SchemaPath $schemaName
  & $Log ("  方案: " + $schemaPath)
  # 先剥离再添加（2026-08-26 定案）：无论原状是无 LLM / 本版 / 另一版配置，
  # 先统一剥净再全新插入（另一版组件行被 Edit-SchemaRemove 一并剥掉，无冲突）。
  # 模型路径本次未填时，保留方案中原有的生效 model_path（剥离会删整个节）；
  # 参数同理——先读后剥，重建节时逐键保留（2026-09-29 参数页上线，防重跑重置）
  $keepModel = Get-ActiveModelPath $schemaPath
  $prior = Read-LlmParams $schemaPath   # 无节方案 = $null
  # 2026-12-15 用户令：整句模式不限制编码（不再强制改写 code_pattern 为
  # '.{2,}'；重建节时逐键保留方案原值即可，整句模式运行期忽略该键）。
  Edit-SchemaRemove $schemaPath $Log
  $useModel = if ($modelPath) { $modelPath } else { $keepModel }
  if ($useModel) { & $Log ("  模型: " + $useModel) }
  Edit-SchemaPlugin $schemaPath $useModel $Log $prior
  $installDir = Find-WeaselDir
  if ($installDir) { Invoke-Redeploy $installDir $Log }
  else { & $Log "  [警告] 未找到小狼毫目录，跳过自动重新部署（请托盘手动重新部署）" }
  & $Log "完成。"
}

function Schema-RemoveAction([string]$schemaName, $Log) {
  & $Log "── 方案配置去除 LLM 组件 ──"
  $schemaPath = Get-SchemaPath $schemaName
  & $Log ("  方案: " + $schemaPath)
  Edit-SchemaRemove $schemaPath $Log
  $installDir = Find-WeaselDir
  if ($installDir) { Invoke-Redeploy $installDir $Log }
  else { & $Log "  [警告] 未找到小狼毫目录，跳过自动重新部署" }
  & $Log "完成。"
}

# 同目标残留的 curl 写入者（2026-10-01：关窗后子进程可能仍在后台跑，重开再点会
# 变成"同一分片两个写入者"）。动作 = 结束旧进程后由本次 -C - 接管（分片不丢）。
function Stop-StaleDownloader([string]$tmp, $Log) {
  try {
    $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'curl.exe'" -ErrorAction Stop)
  } catch { return 0 }
  $n = 0
  foreach ($pr in $procs) {
    if ($pr.CommandLine -and ($pr.CommandLine -like ("*" + $tmp + "*"))) {
      try {
        Stop-Process -Id $pr.ProcessId -Force -ErrorAction Stop
        $n++
        if ($Log) { & $Log ("  已结束上次遗留的下载进程（PID {0}），由本次续传接管" -f $pr.ProcessId) }
      } catch { }
    }
  }
  return $n
}

# 下载模型（v1/v2 实测实现移植：curl 断点续传 + 分片转正；子进程轮询分片
# 大小打进度行 → GUI 日志滚动显示。失败保留分片，重试 curl -C - 续传）
function Download-ModelAction([string]$modelPath, $Log) {
  & $Log "── 下载模型 ──"
  if (-not $modelPath) { $modelPath = $DEFAULT_MODEL }
  & $Log ("  目标: " + $modelPath)
  if (Test-Path $modelPath) {
    $sz = (Get-Item $modelPath).Length
    if ((Get-ModelState $modelPath) -eq "ok") {
      & $Log ("  模型已存在（{0} MB），无需下载" -f [Math]::Round($sz / 1e6))
      & $Log "完成。"
      return
    }
    # ① 不完整文件不再被当成"已存在"（GUI 侧已确认过）：默认名体量不符 / 小于下限
    #    → 清掉重下（A4 2026-11-21：此前 ≥100MB 即跳过，半截模型直接溜进生产）
    & $Log ("  已存在文件不完整（{0} MB，完整应为 397 MB）→ 删除后重新下载" -f [Math]::Round($sz / 1e6))
    Remove-Item -LiteralPath $modelPath -Force -ErrorAction SilentlyContinue
  }
  $dir = Split-Path $modelPath -Parent
  if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $tmp = $modelPath + ".download"
  [void](Stop-StaleDownloader $tmp $Log)
  if ((Test-Path $tmp) -and ((Get-Item $tmp).Length -gt 0)) {
    & $Log ("  发现未完成分片 {0} MB — 断点续传" -f [Math]::Round((Get-Item $tmp).Length / 1e6))
  }
  $p = Start-Process -FilePath "curl.exe" `
    -ArgumentList @("-L", "-C", "-", "-s", "-S", "-o", "`"$tmp`"", "`"$MODEL_URL`"") `
    -PassThru -WindowStyle Hidden
  # 记 PID：GUI 关窗时据此结束 curl（否则孙进程会脱离本进程继续写分片）
  try { Set-Content -LiteralPath ($tmp + ".pid") -Value $p.Id -Encoding ascii -Force } catch { }
  while (-not $p.HasExited) {
    Start-Sleep -Seconds 5
    if (Test-Path $tmp) {
      $len = (Get-Item $tmp).Length
      $pct = [Math]::Min(99, [int][Math]::Floor(($len * 100) / $MODEL_EXPECTED_BYTES))
      & $Log ("  进度: {0} MB / 397 MB（{1}%）" -f [Math]::Round($len / 1e6), $pct)
    }
  }
  $code = $p.ExitCode
  $tlen = if (Test-Path $tmp) { (Get-Item $tmp).Length } else { 0 }
  # A4：转正判据 = 精确字节。curl 成功但体量不符（截断/服务端变更）→ 不转正，
  # 保留分片提示续传
  if ($code -eq 0 -and $tlen -eq $MODEL_EXPECTED_BYTES) {
    Move-Item $tmp $modelPath -Force
    Remove-Item -LiteralPath ($tmp + ".pid") -Force -ErrorAction SilentlyContinue
    & $Log ("  下载完成: {0} MB → {1}" -f [Math]::Round($tlen / 1e6), $modelPath)
    & $Log "完成。"
  } elseif ($code -eq 0) {
    & $Log ("  [ERROR] 下载体量不符（{0} MB，应为 397 MB）——分片已保留，重试可续传；或手动下载: $MODEL_URL" -f [Math]::Round($tlen / 1e6))
    throw ("模型下载体量不符（{0} MB，应为 397 MB）——重试可断点续传" -f [Math]::Round($tlen / 1e6))
  } else {
    & $Log ("  [ERROR] 下载失败（curl 退出码 $code）；分片已保留，重试可续传；或手动下载: $MODEL_URL")
    throw ("模型下载失败（curl 退出码 $code）——重试可断点续传")
  }
}

# 万象 N-gram 组句资产下载（2026-11-24 用户定案：开关里确认后直接装）：
# curl 断点续传语法模型（精确体量转正）→ curl 词库包 → tar 解压到 dicts\ →
# 校验六库 → 完成。失败保留分片，重试可续传。
function Download-NgramAction($Log) {
  & $Log "── 下载万象 N-gram 组句资产 ──"
  $base = if ($env:RIME_LLM_NGRAM_PATH) {
            Split-Path $env:RIME_LLM_NGRAM_PATH -Parent
          } else { Join-Path $RIME_USER "llm_ngram" }
  $gram = if ($env:RIME_LLM_NGRAM_PATH) { $env:RIME_LLM_NGRAM_PATH }
          else { Join-Path $base $NGRAM_GRAM_NAME }
  $ddir = if ($env:RIME_LLM_NGRAM_DICT) { $env:RIME_LLM_NGRAM_DICT }
          else { Join-Path $base "dicts" }
  New-Item -ItemType Directory -Path $base -Force | Out-Null
  New-Item -ItemType Directory -Path $ddir -Force | Out-Null
  $gurl = if ($env:RIME_LLM_NGRAM_URL) { $env:RIME_LLM_NGRAM_URL } else { $NGRAM_GRAM_URL }
  $durl = if ($env:RIME_LLM_NGRAM_DICTS_URL) { $env:RIME_LLM_NGRAM_DICTS_URL } else { $NGRAM_DICTS_URL }
  # 词库包下限可被测试/镜像覆盖（生产 10MB；沙箱测试用的小 zip 需要放低）
  $minDicts = if ($env:RIME_LLM_NGRAM_DICTS_MIN_BYTES) {
                [long]$env:RIME_LLM_NGRAM_DICTS_MIN_BYTES
              } else { $NGRAM_DICTS_MIN_BYTES }

  function Invoke-CurlResume([string]$url, [string]$tmp, [long]$expected, [string]$label) {
    & $Log "  $label → $tmp"
    & $Log "  来源: $url"
    if (Test-Path $tmp) {
      $have = (Get-Item $tmp).Length
      if ($have -gt 0) { & $Log ("  发现未完成分片 {0} MB — 断点续传" -f [Math]::Round($have / 1e6)) }
    }
    $p = Start-Process -FilePath "curl.exe" `
      -ArgumentList @("-L", "-C", "-", "-s", "-S", "--retry", "3", "--retry-delay", "2",
                      "-o", "`"$tmp`"", "`"$url`"") -PassThru -WindowStyle Hidden
    try { Set-Content -LiteralPath ($tmp + ".pid") -Value $p.Id -Encoding ascii -Force } catch { }
    while (-not $p.HasExited) {
      Start-Sleep -Seconds 3
      if (Test-Path $tmp) {
        $len = (Get-Item $tmp).Length
        if ($expected -gt 0) {
          $pct = [Math]::Min(99, [int][Math]::Floor(($len * 100) / $expected))
          & $Log ("  进度: {0} MB / {1} MB（{2}%）" -f [Math]::Round($len / 1e6),
                  [Math]::Round($expected / 1e6), $pct)
        } else {
          & $Log ("  进度: {0} MB" -f [Math]::Round($len / 1e6))
        }
      }
    }
    Remove-Item -LiteralPath ($tmp + ".pid") -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0) {
      throw ("$label 下载失败（curl 退出码 $($p.ExitCode)）——分片已保留，重试可续传")
    }
    if (Test-Path $tmp) { return (Get-Item $tmp).Length }
    return 0
  }

  # ① 语法模型（LTS 资产精确体量为转正判据）
  $gtmp = $gram + ".download"
  if ((Test-Path $gram) -and (Get-Item $gram).Length -eq $NGRAM_GRAM_EXPECTED_BYTES) {
    & $Log "  语法模型已就绪，跳过"
  } else {
    $len = Invoke-CurlResume $gurl $gtmp $NGRAM_GRAM_EXPECTED_BYTES "语法模型（约 391 MB）"
    if ($len -ne $NGRAM_GRAM_EXPECTED_BYTES) {
      throw ("语法模型体量不符（{0} MB，应为 {1} MB）——分片已保留，重试可续传" -f
             [Math]::Round($len / 1e6), [Math]::Round($NGRAM_GRAM_EXPECTED_BYTES / 1e6))
    }
    Move-Item $gtmp $gram -Force
    & $Log ("  语法模型完成: {0} MB" -f [Math]::Round($len / 1e6))
  }

  # ② 词库包（nightly 体量浮动 → 只设下限）
  $zip = Join-Path $base "dicts.zip"
  $ztmp = $zip + ".download"
  if ((Test-Path $zip) -and (Get-Item $zip).Length -ge $minDicts) {
    & $Log "  词库包已就绪，跳过"
  } else {
    $len = Invoke-CurlResume $durl $ztmp 0 "词库包"
    if ($len -lt $minDicts) {
      throw ("词库包体量异常（{0} MB）——分片已保留，重试可续传" -f [Math]::Round($len / 1e6))
    }
    Move-Item $ztmp $zip -Force
    & $Log ("  词库包完成: {0} MB" -f [Math]::Round($len / 1e6))
  }

  # ③ 解压（Win10 1803+ 自带 tar/bsdtar 可解 zip；缺失回退 Expand-Archive）
  $tar = Join-Path $env:SystemRoot "System32\tar.exe"
  if (Test-Path $tar) {
    & $tar -xf $zip -C $ddir
    $code = $LASTEXITCODE
  } else {
    try {
      Expand-Archive -LiteralPath $zip -DestinationPath $ddir -Force
      $code = 0
    } catch {
      $code = -1
      & $Log ("  [ERROR] 解压失败：" + $_.Exception.Message)
    }
  }
  if ($code -ne 0) { throw "词库包解压失败（退出码 $code）" }
  # 部分打包把文件放在子目录 → 平移到 dicts 根（运行期只认根下的六个）
  foreach ($n in $NGRAM_DICT_NAMES) {
    if (Test-Path (Join-Path $ddir "$n.dict.yaml")) { continue }
    $hit = Get-ChildItem -LiteralPath $ddir -Recurse -Filter "$n.dict.yaml" -File -ErrorAction SilentlyContinue |
           Select-Object -First 1
    if ($hit -and $hit.DirectoryName -ne $ddir) {
      Get-ChildItem -LiteralPath $hit.DirectoryName -File -ErrorAction SilentlyContinue |
        Move-Item -Destination $ddir -Force -ErrorAction SilentlyContinue
    }
  }
  $miss = @($NGRAM_DICT_NAMES | Where-Object { -not (Test-Path (Join-Path $ddir "$_.dict.yaml")) })
  if ($miss.Count -gt 0) {
    throw ("词库解压后仍缺 " + ($miss -join ", ") + "（$ddir）——可手动放置")
  }
  Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
  & $Log ("  词库就位: {0}（6/6，已删除 zip）" -f $ddir)

  # ④ 万象引擎词典（2026-11-30 用户定案：词库与 ngram 必须配套）→ 转正 →
  #    给 luna_pinyin 打 translator/dictionary: wanxiang 补丁（与本机手工同法）
  $wx = Get-WxDictPath
  $wxmin = Get-WxDictMinBytes
  $wfi = Get-Item -LiteralPath $wx -ErrorAction SilentlyContinue
  if (-not $wfi -or $wfi.Length -lt $wxmin) {
    $wurl = if ($env:RIME_LLM_WANXIANG_URL) { $env:RIME_LLM_WANXIANG_URL } else { $WXDICT_URL }
    $wtmp = $wx + ".download"
    $wlen = Invoke-CurlResume $wurl $wtmp $WXDICT_EXPECTED_BYTES "万象引擎词典（约 69 MB）"
    if ($wlen -lt $wxmin) {
      throw ("万象引擎词典体量异常（{0} MB，应为约 69 MB）——分片已保留，重试可续传" -f
             [Math]::Round($wlen / 1e6))
    }
    if (Test-Path -LiteralPath $wx) { Remove-Item -LiteralPath $wx -Force -ErrorAction SilentlyContinue }
    Move-Item $wtmp $wx -Force
    & $Log ("  万象引擎词典完成: {0} MB → {1}" -f [Math]::Round($wlen / 1e6), $wx)
  } else {
    & $Log "  万象引擎词典已就绪，跳过"
  }
  if (-not (Set-WanxiangEngineDict)) { throw "写 luna_pinyin 方案补丁失败" }
  & $Log "  已写 luna_pinyin.custom.yaml: translator/dictionary: wanxiang（重新部署后生效）"

  $st = Get-NgramAssets -Real   # 校验必须看真文件（不走测试钩子）
  if (-not $st.ok) { throw ("安装后校验未通过：" + $st.why) }
  & $Log "完成。"
}

# ── 线程数实测（2026-10-01 用户定案；2026-12-10 口径 = 20×3token、CE2+CE3
# 两步、ctx=0 = 生产字词口径）──────────────────────────────────────────
# 起点 4 线程、终点 8 线程；本机不足 5 逻辑核**不实测**，直接取最大线程数。
# 指标 = t_cand：候选段两次 decode（**20 个 3-token 候选（CE2+CE3），首 token
# 互异，预填充不计、ctx 固定 0**）——2026-12-10 用户令，与界面参数解耦；
# `--cands` 仍可手工覆盖 bench_threads.exe。
# 推荐规则本体在 bench_threads.exe 内（它打 `[RESULT]` 机器可读行），本脚本与
# 两版 GUI 都只做「起进程 → 读结果文件 → 显示/回填」，避免两版各写一套规则。
$BenchMinCores = 5        # 逻辑核 < 5 → 不实测，直接取最大线程数
$BenchTrialsDef = 41      # 每档计时次数（41 × 5 档 ≈ 30 秒）
$BenchCandsDef = 20       # 生产字词：20 行/步（2026-12-10 用户令）
$BENCH_TMP = Join-Path $env:TEMP "rime_llm_bench_result.txt"
$BENCH_PID = Join-Path $env:TEMP "rime_llm_bench.pid"
$BENCH_LOG = Join-Path $env:TEMP "rime_llm_bench_stdout.txt"
if ($BenchTrials -le 0) { $BenchTrials = $BenchTrialsDef }   # GUI / CLI 共用的每档次数

# 标准测试候选数固定 10（2026-12-03 用户定案）；参数保留用于打印/兼容。
function Get-BenchCands([string]$raw) {
  return $BenchCandsDef
}

function Get-LogicalCores {
  # 测试钩子（正常部署不设，bench_threads.exe 读同一个变量）：
  # 本机没法真的变成 4 核，「不足 5 线程不实测」那条分支只能靠它验证
  $fake = $env:RIME_LLM_FAKE_CORES
  if ($fake) {
    $n = 0
    if ([int]::TryParse("$fake".Trim(), [ref]$n) -and $n -gt 0) { return $n }
  }
  return [Environment]::ProcessorCount
}

function Resolve-BenchExe {
  $root = Split-Path $PSScriptRoot -Parent
  foreach ($p in @((Join-Path $root "bin\bench_threads.exe"),
                   (Join-Path $root "cpp\bench_threads.exe"))) {
    if (Test-Path $p) { return $p }
  }
  return $null
}

# 解析 bench_threads 的输出：表格行（进度显示）+ [RESULT] 机器可读行（推荐值）
function Get-BenchResult([string]$text) {
  $m = [regex]::Match($text, '\[RESULT\][^\r\n]*')
  if (-not $m.Success) { return $null }
  $kv = @{}
  foreach ($mm in [regex]::Matches($m.Value, '(\w+)=([^\s]+)')) {
    $kv[$mm.Groups[1].Value] = $mm.Groups[2].Value
  }
  return @{
    Line   = $m.Value.Trim()
    Table  = ((($text -split "`r?`n") | Where-Object { $_ -match '^\s*thr=' }) -join "`n")
    Rec    = [int]$kv['rec']
    Reason = $kv['reason']
    RecMs  = $kv['rec_ms']
    Best   = $kv['best']
    BestMs = $kv['best_ms']
    Phys   = $kv['phys_cores']
    Cands  = $kv['cands']
  }
}

# 读结果文件：写入端是 bench_threads（_SH_DENYNO 共享打开），这里也用共享模式
# 读并重试——轮询正好撞上写入时不会抛 "used by another process"
function Read-TextShared([string]$path, [int]$retry = 3) {
  for ($i = 0; $i -lt $retry; $i++) {
    try {
      if (-not (Test-Path $path)) { return "" }
      $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
      try {
        $buf = New-Object byte[] ([int]$fs.Length)
        $n = $fs.Read($buf, 0, $buf.Length)
        return [Text.Encoding]::UTF8.GetString($buf, 0, $n)
      } finally { $fs.Close() }
    } catch {
      if ($i -eq $retry - 1) { return "" }
      Start-Sleep -Milliseconds 150
    }
  }
  return ""
}

# 遗留接管（同 curl 的 ④ 规则）：上次实测异常退出（关窗没杀干净）→ 先结束它，
# 否则两份实测互相抢 CPU，延迟全测歪
function Stop-StaleBench {
  if (-not (Test-Path $BENCH_PID)) { return $false }
  $txt = (Get-Content $BENCH_PID -Raw -ErrorAction SilentlyContinue)
  Remove-Item $BENCH_PID -Force -ErrorAction SilentlyContinue
  $old = 0
  if (-not [int]::TryParse(("$txt").Trim(), [ref]$old)) { return $false }
  try {
    $p = Get-Process -Id $old -ErrorAction Stop
    if ($p.ProcessName -ieq "bench_threads") { $p.Kill(); return $true }
  } catch { }
  return $false
}

# 线程数实测（CLI = -CliAction bench；GUI 走同一套探测/规则，只是把推荐值回填输入框）
function Bench-Action([string]$modelPath, [int]$trials, [int]$cands, $Log) {
  & $Log "── 线程数实测（4~8 线程；t_cand = 20 个 3-token 候选 × CE2+CE3 两步；本机不足 $BenchMinCores 线程不实测）──"
  $cores = Get-LogicalCores
  if ($cores -lt $BenchMinCores) {
    & $Log "本机逻辑核 $cores（不足 $BenchMinCores）→ 不做实测，直接推荐最大线程数 $cores"
    & $Log "请在方案 llm_rerank 里设 cpu_cores: $cores，然后重新部署"
    return $cores
  }
  $exe = Resolve-BenchExe
  if (-not $exe) { throw "未找到 bench_threads.exe（应在 bin\bench_threads.exe）——见 README 的线程数实测一节" }
  if (-not $modelPath) { throw "需要 -ModelPath 指定模型文件（实测必须加载模型）" }
  if (-not (Test-Path $modelPath)) { throw "模型文件不存在：$modelPath" }
  if (Stop-StaleBench) { & $Log "已结束上次遗留的实测进程，由本次接管" }
  Remove-Item $BENCH_TMP -Force -ErrorAction SilentlyContinue
  $argList = @("--out", "`"$BENCH_TMP`"", "--trials", "$trials", "--cands", "$cands", "--no-wait", "`"$modelPath`"")
  $proc = Start-Process -FilePath $exe -ArgumentList $argList -WindowStyle Hidden `
    -RedirectStandardOutput $BENCH_LOG -PassThru
  Set-Content -Path $BENCH_PID -Value $proc.Id -Encoding ASCII
  $off = 0
  try {
    while (-not $proc.HasExited) {
      Start-Sleep -Milliseconds 400
      if (Test-Path $BENCH_TMP) {   # 逐档出结果 → 实时转写到调用方的日志
        $txt = Read-TextShared $BENCH_TMP
        $lines = @($txt -split "`r?`n" | Where-Object { $_ -match '^\s*thr=' })
        while ($off -lt $lines.Count) { & $Log ("  " + $lines[$off].Trim()); $off++ }
      }
    }
  } finally {
    Remove-Item $BENCH_PID -Force -ErrorAction SilentlyContinue
  }
  $text = ""
  if (Test-Path $BENCH_TMP) { $text = Read-TextShared $BENCH_TMP }
  $r = Get-BenchResult $text
  if ($proc.ExitCode -ne 0 -or -not $r) {
    throw "实测失败（退出码 $($proc.ExitCode)）——模型能否加载 / bench_threads.exe 是否匹配"
  }
  # 表格：轮询里已实时转过一部分，这里只补剩余（避免整表重复打印）
  $lines = @($text -split "`r?`n" | Where-Object { $_ -match '^\s*thr=' })
  while ($off -lt $lines.Count) { & $Log ("  " + $lines[$off].Trim()); $off++ }
  & $Log $r.Line
  & $Log "推荐 CPU 线程数 = $($r.Rec)（t_cand $($r.RecMs) ms = 20 个 3-token 候选 × CE2+CE3；最优 $($r.BestMs) ms @ $($r.Best) 线程，物理核 $($r.Phys)）"
  & $Log "在方案 llm_rerank 里设 cpu_cores: $($r.Rec)，然后重新部署（GUI 点『实测线程数』可直接采用）"
  return $r.Rec
}

# 完整安装 = 复制文件 + 方案配置（CLI -CliAction install，自动化旧路径）
function Install-PluginAction([string]$schemaName, $Log) {
  Copy-FilesPluginAction $Log
  Schema-AddAction $schemaName "" $Log
}

# ── CLI / GUI 入口 ────────────────────────────────
function Invoke-Installer([string]$cliAction, [string]$schemaName, [string]$modelPath) {
  if ($cliAction) {
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
    # 5.1 坑：stdout 重定向到文件时 Write-Host 行尾只有裸 LF（0A），WinForms
    # TextBox 不认孤立 \n → GUI 日志区全部挤成一行（含 ^\[ERROR\] 行首锚定
    # 失效）。显式 CRLF + 逐条 Flush（GUI 250ms 轮询要实时增量）
    $Log = { param($t) [Console]::Out.Write($t + "`r`n"); [Console]::Out.Flush() }
    try {
      switch ($cliAction) {
        "status" {
          & $Log ("安装文件: " + $(if ($PluginReady) { "就绪 ($PluginSrc)" } else { "缺失" }))
          $dir = Find-WeaselDir
          & $Log ("小狼毫目录: " + $(if ($dir) { $dir } else { "未找到" }))
        }
        "install" {
          if (-not $schemaName) { throw "需要 -SchemaName 指定方案文件" }
          Install-PluginAction $schemaName $Log
        }
        "copy-files" { Copy-FilesPluginAction $Log }
        "schema-add" {
          if (-not $schemaName) { throw "需要 -SchemaName 指定方案文件" }
          Schema-AddAction $schemaName $modelPath $Log
        }
        "schema-remove" {
          if (-not $schemaName) { throw "需要 -SchemaName 指定方案文件" }
          Schema-RemoveAction $schemaName $Log
        }
        "download-model" { Download-ModelAction $modelPath $Log }
        # 2026-12-03：download-ngram 动作已随 ngram 档退役（整句只用 LLM beam）
        "bench" { [void](Bench-Action $modelPath $BenchTrials (Get-BenchCands $BenchCands) $Log) }
        default { & $Log "未知动作: $cliAction（status | install | copy-files | schema-add | schema-remove | download-model | bench）"; exit 1 }
      }
    } catch {
      & $Log ("[ERROR] " + $_.Exception.Message)
      exit 1
    }
    exit 0
  }
  Run-InstallerGui
}

# ── GUI 框架（含全部历史修复：防弹窗重入/多信号判定/管理员警告）──
# 2026-09-29 改版（源码版 WeaselLLMSetup 界面同步）：TabControl 两页，
# 方案文件下拉为两页共用。布局铁律（源码版叠字事故同款）：任何两控件
# 矩形不得相交；Label 一律 AutoSize=false 固定宽度。
function Run-InstallerGui {
  $form = New-Object System.Windows.Forms.Form
  $form.Text = "LLM 重排安装器 — 插件版"
  $form.ClientSize = New-Object System.Drawing.Size(700, 686)
  $form.StartPosition = "CenterScreen"
  $form.FormBorderStyle = "FixedDialog"
  $form.MaximizeBox = $false
  # 底色 = 白（2026-10-01 用户定案：两版底色统一）。WinForms 的 BackColor 是**环境属性**，
  # 未显式设色的子控件（GroupBox / Label / CheckBox）会继承 → 一处置白即可全白。
  $form.BackColor = [System.Drawing.Color]::White
  # 字体/缩放（2026-10-09 用户真机反馈修正）：纯代码建的 WinForms 窗体**不会**自动
  # 按 DPI 缩放——AutoScaleDimensions 在构造时就固定成当时的字体尺寸，与
  # CurrentAutoScaleDimensions 同源 → 比值恒为 1（实测 AutoScaleMode 的 Font/Dpi
  # 各配置在本机都不缩放）→ 200% 屏上"系统字体 2×、写死的坐标与尺寸仍 1×"，
  # 表现为输入框很大/文字溢出、比例全乱（3120×2080@200% 实测截图）。
  # 修法与源码版 ts() 同口径：布局一律按 **96 DPI 设计值**写死，最后统一缩放一次
  # （见布局末尾的 $form.Scale 调用）：字体要自己按 k 设（实测 Scale 不动字体）。
  # 钩子 RIME_LLM_FAKE_DPI=192：本机 100% 也能按 200% 排版核对（截图/几何断言）。
  $script:DpiK = 1.0
  try {
    if ($env:RIME_LLM_FAKE_DPI) {
      $script:DpiK = [double]$env:RIME_LLM_FAKE_DPI / 96.0
    } else {
      $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)   # 屏幕 DC → 主显示器 DPI
      $script:DpiK = [double]$g.DpiX / 96.0
      $g.Dispose()
    }
  } catch { $script:DpiK = 1.0 }
  if ($script:DpiK -le 0) { $script:DpiK = 1.0 }
  $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
  # 状态色（原 DarkBlue/Firebrick 偏刺眼，改柔和且语义清晰）
  $colInfo = [System.Drawing.Color]::FromArgb(0, 90, 158)
  $colOk = [System.Drawing.Color]::FromArgb(0, 120, 60)
  $colErr = [System.Drawing.Color]::FromArgb(178, 34, 34)

  # ── 悬停提示（2026-09-30 用户定案）──
  # 配置说明**不再直出界面**：改为"一个配置项一行 + 行末『?』徽标"，
  # 鼠标悬停才显示该项说明。界面因此只剩参数本身，密度高且自解释。
  $script:tip = New-Object System.Windows.Forms.ToolTip
  $script:tip.InitialDelay = 300
  $script:tip.ReshowDelay = 100
  $script:tip.AutoPopDelay = 30000
  $script:tip.ShowAlways = $true
  # 说明文案（与源码版 WeaselLLMSetup **逐字对齐**，两版界面保持一致）。
  # 长文案**手工断行**：WinForms ToolTip 不设最大宽度，单行会长到出屏
  # （2026-09-30 实测 code_pattern 单行 1366px 顶到屏幕边缘）。
  $tipEnabled = "总开关：开 = 加载模型参与候选重排；关 = 卸载模型释放内存。`n保存后自动重新部署生效。"
  $tipModel = "GGUF 模型文件路径（留空 = 用户文件夹里的默认名）。`n下拉列出用户文件夹与本机 gguf_models 下的模型；`n换模型保存后会自动卸载并重载。"
  $tipCodePat = "触发条件：编码串全串正则匹配，只有匹配上的编码才交给 LLM 重排`n（写法与 Rime speller/auto_select_pattern 一致）。`n默认 .{4} = 恰 4 码。例：`n　.{4,} 4 码以上　　.{3,4} 3~4 码`n　[abcde]{4} 指定首码　　空 = 不限制`n含 \ 的写法要用单引号，如 '\d{4}'。`n仅字词模式显示/生效；整句模式不限制输入编码（本项隐藏、不生效）。"
  $tipMaxCand = "整句档参数（2026-12-15）：`n· 组句束宽 sent_beam（4-8，默认 4）：LLM beam 组句的每码位保留状态数——直通后整句唯一 LLM 成本。每键常规排序后还会后台自动做一次 beam10 全量精算（隐藏槽位、独立提示条，不改常规候选框）。`n字词模式无配置项：CE 固定 32 行/步、CE1-3 三步（CE1 免费），该项已退出配置面。"
  $tipRebeam = "精算选重键（仅整句模式显示/生效；方案 llm_rerank/rebeam_key）：每键常规排序后后台自动 beam10 全量精算（纠错并入；独立提示条显示「计算中/精算句」，不占常规候选框）。`n就绪后按此键提交精算句；计算中按键不等待、下一键照常输入并取消旧任务。`n填单个字符（如反引号、分号）或 Rime 键名（如 grave / F9，支持 Control+grave）；默认反引号。`n显式清空 = 关闭自动精算与选重（环境变量 RIME_LLM_REBEAM=0 亦可关闭）。"
  $tipC2Tau = "第二句显示阈值（仅整句模式显示/生效；方案 sent_c2_tau）：`n第二句自身概率 p2 ≥ 阈值才显示为候选 2（否则只保留首选句）。`n范围 0-1，默认 0.01（1%）；0 = 恒显示第二句。`n低概率第二句多为束搜索边缘假设（首选句近满信时尤甚）。"
  $tipCloudHint = "异步计算条（仅整句模式显示/生效；方案 cloud_hint）：`n开启 = 每键后台自动精算时，在候选框外显示独立小提示条`n（计算中显示「精算中…」；就绪且与首选不同显示「选重键 精算：句子」）。`n关闭 = 只隐藏该提示条；后台自动精算与精算选重键仍照常工作。`n默认开启（环境变量 RIME_LLM_CLOUD_HINT=0 亦可关闭）。"
  $tipCores = "推理用的 CPU 线程数（默认 4）。范围 1~本机逻辑核（超出自动钳到逻辑核；建议不超过物理核）；`n点右边的『实测线程数』可实测本机 4~8 线程的最优值。"
  $tipBench = "线程数实测：加载本机模型实测 4~8 线程的推理延迟，给出推荐值`n（t_cand = 生产字词口径：20 个 3-token 候选 × CE2+CE3 两步，预填充不计、ctx 固定 0——上文长度不影响每行边际与步地板）`n取最优 × 1.05 以内最快的线程数，且不超过物理核）。`n本机不足 5 线程时不做实测，直接取最大线程数。`n约 30 秒；实测期间请勿打字（后台负载会让延迟失真）。"
  $tipTcs = "整句模式 sentence_mode（默认关闭）。`n开启后：只有覆盖整个活动段（音节数与编码一致）的候选进`nLLM 评分窗——全拼/简拼整句的满覆盖候选优先，部分编码对应的`n候选保持引擎序排后；两码一字方案（双拼/五笔/郑码）下与旧`n「词长==⌊码长/2⌋」效果一致。`n整句模式不限制输入编码（编码匹配配置项隐藏且不生效）。`n取代 two_code_sentence 两码整句（2026-11-22）。"
  $tipNgram = "N-gram 组句候选 ngram_group（默认关闭；只在整句模式开启、方案输出简体时生效）。`n用万象 LTS 语言模型 + 词库生成整句候选（top-20），候选窗只显示首选 1 条。`n**本开关同时包含「前缀自动确认」**（2026-11-24 合并：确认信号只有组句前导词一条来源）：`n组句前导词概率 ≥0.95、且该词就是窗口融合序第 1 名（span/文本一致；确认后剩余 ≥2 音节，`n单字前导词例外 ≥1）时，下一次按键/刷新自动把它选入组合区（截段重译剩余码，不上屏）；`n误确认按退格即可回退。无上文时按词频序判同一条规则。`n需要资产：用户文件夹\llm_ngram\wanxiang-lts-zh-hans.gram（约 391 MB）`n+ llm_ngram\dicts\（六个词库）；缺失时自动关闭（60 秒后重试），不影响其它功能。"
  $tipMode = "模式（三互斥单选；2026-12-03 定案，2026-12-08 摊平为三档）：`n· 字词：只对单个词做 LLM CE 重排（默认）；可使用编码匹配正则。`n· 音码整句：全拼/带调全拼/方言等音码方案。LLM beam 直接出句——候选 1 = 首选满句，`n  候选 2 = 第二句（自身概率 ≥ 第二句阈值才显示，默认 1%；2sn 槽位，不回退自信前缀）；`n  6–10 字提交可按数字键 6–0 直接上屏首句前 N 字。`n  短码存在满覆盖词时不置顶，与满覆盖词同台比较融合分。`n  方案词典做繁→简归一化，套异形词改写表（方言繁体词典同样适用）。`n· 形码整句：五笔/虎码等码由字形派生的方案——形码无繁简归一化、`n  无异形词问题（繁简字形编码不同，如 开 fl / 開 af）。`n整句两档不限制输入编码（编码匹配配置项隐藏且不生效），不使用 ngram / 句子 CE / 前缀自动确认，也无需万象资产。`nngram 两档（旧模式 2/3）已退役：旧方案里的 ngram_group / prefix_confirm`n键读取端忽略，保存时改写 false。"
  $tipDebug = "诊断日志：开启后每次重排都往用户文件夹的 llm_rerank\<方案> 子目录写`nrime_llm_debug.txt（逐候选 CE / 词频 / 名次变化；语料/账本/词码对同目录，按方案隔离）。排障用，平时关闭。`n实时调试窗口：插件版随『复制文件』装到 Rime 用户文件夹`nllm_rerank\viewer\open_debug_window.bat；源码版走托盘「LLM 设置+调试」。"
  $tipSave = "把上面的参数写进选中方案的 llm_rerank 配置节（键名与 yaml 里相同），`n随后自动重新部署生效。`n方案还没接入（缺配置节 / 缺组件行 / 残留另一版组件行）时，`n本按钮会先剥净再补齐组件行 + 写入配置节（原「接入 LLM」已并入这里）。"
  $tipScheme = "配置就写在选中的方案文件里。下拉列出**用户文件夹** %APPDATA%\Rime 与`n**程序文件夹** <小狼毫目录>\data（预装方案，带「（程序）」后缀）两处的 *.schema.yaml；`n**打开下拉即重扫两处**（外部新增/删除方案后无需手动刷新），界面无改动时还会重读当前文件。`n预装方案在写入前会自动复制到用户文件夹（Rime 解析顺序：用户文件夹优先）。"
  $tipStrip = "剥离：把选中方案里的 LLM 组件行与 llm_rerank 配置节整个删掉`n（方案回到『未接入』状态），并自动重新部署。`n日常只想改参数请用『保存并生效』。"
  $tipFiles = "复制文件：停服务 → 清理旧二进制 → 替换 rime_llm.dll 与 lua → 启服务。"
  $tipDownload = "下载默认模型（Chime BI-12L Q4_K_M，约 145 MB，curl 断点续传），落点 = 用户文件夹\chime12l-q4km.gguf。`n模型路径不再在界面配置；需要自定义时改方案 llm_rerank.model_path。`n失败会保留 .download 分片，再点一次即续传。"

  # 控件工厂：AutoSize=false —— Label 默认宽度会被缩到文字宽，
  # 破坏公式行"+"右对齐列与编辑框同列对齐（固定宽度才可核对不相交）
  function Add-Ctl([string]$type, [string]$text, $parent, $x, $y, $w, $h) {
    $c = New-Object ("System.Windows.Forms." + $type)
    $c.Text = $text
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.AutoSize = $false
    $c.Size = New-Object System.Drawing.Size($w, $h)
    $parent.Controls.Add($c)
    return $c
  }
  # 原生分组框：把参数按用途装进去（替代"加粗裸文字"标题）
  function Add-Group($parent, [string]$title, $x, $y, $w, $h) {
    $g = New-Object System.Windows.Forms.GroupBox
    $g.Text = $title
    $g.Location = New-Object System.Drawing.Point($x, $y)
    $g.Size = New-Object System.Drawing.Size($w, $h)
    $g.AutoSize = $false
    $parent.Controls.Add($g)
    return $g
  }
  # 「?」徽标：18×18 自绘小圆 + 问号。说明只在悬停时弹出（ToolTip）。
  # 自绘走 Add_Paint 脚本块（沿用页签自绘的老办法，不用 Add-Type——
  # pwsh 7 里 Add-Type System.Drawing 会连环 CS0012，2026-09-30 踩过）。
  # 坑：Label 自己的文字在 Paint 事件**之前**画 → 圆底会把文字盖掉，
  # 故徽标文字由本函数自己 DrawString（Label.Text 仍留 "?"，供自动化/读屏识别）。
  # x 一律取分组框 ClientSize 右端，避免不同主题的边框宽度把徽标挤出可视区。
  $script:helpFont = New-Object System.Drawing.Font("Segoe UI", [float](8 * $script:DpiK), [System.Drawing.FontStyle]::Bold)
  $script:helpBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(45, 78, 120))
  function Add-Help($parent, [string]$tip, $x, $y) {
    $c = Add-Ctl "Label" "?" $parent $x $y 18 18
    $c.BackColor = [System.Drawing.Color]::Transparent
    $c.ForeColor = [System.Drawing.Color]::FromArgb(45, 78, 120)
    $c.Font = $script:helpFont
    $c.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $c.Cursor = [System.Windows.Forms.Cursors]::Help
    $c.Add_Paint({
      param($s, $e)
      $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
      $fill = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(228, 235, 244))
      $edge = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(150, 172, 200))
      $e.Graphics.FillEllipse($fill, 0.5, 0.5, ($s.Width - 1.5), ($s.Height - 1.5))
      $e.Graphics.DrawEllipse($edge, 0.5, 0.5, ($s.Width - 1.5), ($s.Height - 1.5))
      $fmt = New-Object System.Drawing.StringFormat
      $fmt.Alignment = [System.Drawing.StringAlignment]::Center
      $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
      $rect = New-Object System.Drawing.RectangleF(0, 0, $s.Width, $s.Height)
      $e.Graphics.DrawString("?", $script:helpFont, $script:helpBrush, $rect, $fmt)
      $fmt.Dispose(); $edge.Dispose(); $fill.Dispose()
    })
    $script:tip.SetToolTip($c, $tip)
    return $c
  }
  # 行内「?」徽标 x：分组框客户区右端再退 24（18 宽徽标 + 6 余量）
  function Help-X($g) { $g.ClientSize.Width - 24 }

  # ── 按钮配色（2026-10-01 用户定案：按钮换背景色、更显眼）──────────────
  # WinForms 主题按钮**忽略** BackColor（UseVisualStyleBackColor=true 时不生效）
  # → 一律 FlatStyle=Flat + UseVisualStyleBackColor=false 才能上色。
  # 主按钮（保存并生效）= 深蓝白字；其余按钮 = 浅蓝深字；
  # 三态（常态/悬停/按下）各一套色。色值与源码版 WeaselLLMSetup.cpp
  # 的 kBtnAccent* / kBtnSoft* **逐值一致**，两版界面保持同款。
  $colBtnBg     = [System.Drawing.Color]::FromArgb(232, 240, 250)
  $colBtnBgHot  = [System.Drawing.Color]::FromArgb(214, 229, 246)
  $colBtnBgDown = [System.Drawing.Color]::FromArgb(196, 216, 240)
  $colBtnEdge   = [System.Drawing.Color]::FromArgb(157, 187, 220)
  $colBtnFg     = [System.Drawing.Color]::FromArgb(31, 78, 121)
  $colPriBg     = [System.Drawing.Color]::FromArgb(45, 108, 192)
  $colPriBgHot  = [System.Drawing.Color]::FromArgb(62, 128, 214)
  $colPriBgDown = [System.Drawing.Color]::FromArgb(30, 84, 156)
  $colPriEdge   = [System.Drawing.Color]::FromArgb(24, 70, 130)
  function Style-Btn($b, [bool]$primary) {
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.UseVisualStyleBackColor = $false
    $b.FlatAppearance.BorderSize = 1
    if ($primary) {
      $b.BackColor = $colPriBg
      $b.ForeColor = [System.Drawing.Color]::White
      $b.FlatAppearance.BorderColor = $colPriEdge
      $b.FlatAppearance.MouseOverBackColor = $colPriBgHot
      $b.FlatAppearance.MouseDownBackColor = $colPriBgDown
    } else {
      $b.BackColor = $colBtnBg
      $b.ForeColor = $colBtnFg
      $b.FlatAppearance.BorderColor = $colBtnEdge
      $b.FlatAppearance.MouseOverBackColor = $colBtnBgHot
      $b.FlatAppearance.MouseDownBackColor = $colBtnBgDown
    }
  }

  # 错误日志（2026-09-30 用户定案：界面不留日志框，**只在出错时**写文件到
  # GUI 程序所在目录 = installer\，便于用户回传；正常流程只更新状态行）
  $script:ErrLog = Join-Path $PSScriptRoot "install_error.log"
  function Write-ErrLog([string]$context, [string]$detail) {
    try {
      $head = "===== {0}  {1} =====" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $context
      Add-Content -Path $script:ErrLog -Value ($head + "`r`n" + $detail) -Encoding UTF8
      return $script:ErrLog
    } catch { return "(错误日志写入失败: $($_.Exception.Message))" }
  }

  # ══════════════════════════════════════════════════════════════════
  # 单页布局（2026-09-30 用户定案：与源码版 WeaselLLMSetup 尽量一致；
  # 2026-11-05 用户定案：删「用户词频权重」行——freq_beta 为标定产物退出配置面
  # → 内置常数；2026-11-22 用户定案：取消「候选排序融合」组，整句模式移入
  # 「触发条件」组，整句模式/诊断日志复选框不带英文键名）
  #   —— 方案接入 / 总控 / 触发条件（编码匹配 + 整句模式） / 推理规模 / 诊断日志
  #   五块与源码版同序同标题同措辞；插件版多一块「安装」（复制文件 + 下载模型）。
  #   界面**不留日志框**：正常只更新状态行，出错才写 install_error.log。
  # ══════════════════════════════════════════════════════════════════
  $GX = 12; $GW = 676

  # ── 方案接入（配置写在方案里 → 先选方案再改参数）──
  $g0 = Add-Group $form "方案接入" $GX 8 $GW 84
  [void](Add-Ctl "Label" "方案文件:" $g0 14 24 70 20)
  $cmbSchema = Add-Ctl "ComboBox" "" $g0 88 21 528 21
  $cmbSchema.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
  $script:tip.SetToolTip($cmbSchema, $tipScheme)
  Add-Help $g0 $tipScheme (Help-X $g0) 23 | Out-Null
  $lblScheStatus = Add-Ctl "Label" "" $g0 14 56 630 18
  $lblScheStatus.ForeColor = $colInfo

  # ── 总控：开关 + 模型路径 + 模型状态 ──
  $g1 = Add-Group $form "总控" $GX 100 $GW 114
  $chkEnabled = Add-Ctl "CheckBox" "启用 LLM 重排" $g1 14 22 200 24
  $script:tip.SetToolTip($chkEnabled, $tipEnabled)
  Add-Help $g1 $tipEnabled (Help-X $g1) 25 | Out-Null
  # 2026-12-02 用户定案：模型路径配置项从 GUI 移除（仍可在方案 yaml 手改）。
  # 控件保留（隐藏）：内部仍承载方案里已有的 model_path 值，保存时原样回写，
  # 保证手改配置不被 GUI 覆盖；下载按钮固定落默认路径。
  $lblModelPath = Add-Ctl "Label" "模型路径:" $g1 14 54 70 20
  $cmbModel = Add-Ctl "ComboBox" "" $g1 88 51 300 21
  $cmbModel.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDown
  $btnModelBrowse = Add-Ctl "Button" "浏览…" $g1 392 50 74 24
  $btnDownload = Add-Ctl "Button" "下载模型" $g1 88 50 128 24
  Style-Btn $btnModelBrowse $false
  Style-Btn $btnDownload $false
  $lblModelPath.Visible = $false
  $cmbModel.Visible = $false
  $btnModelBrowse.Visible = $false
  $script:tip.SetToolTip($cmbModel, $tipModel)
  $script:tip.SetToolTip($btnModelBrowse, "选择已有的 .gguf 模型文件。")
  $script:tip.SetToolTip($btnDownload, $tipDownload)
  Add-Help $g1 $tipModel (Help-X $g1) 53 | Out-Null
  $lblModelStatus = Add-Ctl "Label" "" $g1 14 84 140 18
  $lblModelHint = Add-Ctl "Label" "" $g1 158 84 480 18
  $lblModelHint.ForeColor = [System.Drawing.Color]::DimGray

  # ── 触发条件（两行：编码匹配 + 整句模式）──
  # 整句模式归入触发条件组（2026-11-22 用户定案：取消「候选排序融合」组——
  # 满覆盖准入本质是触发/准入条件；复选框不再带英文键名）
  # 触发条件组（2026-11-24）：前缀自动确认 与 N-gram 组句候选**同行并排**
  # （两者都只在整句模式勾选时显示；并排避免新增一行把下面各组的坐标整体
  # 下移、页面超高）。各自的「?」徽标紧跟在复选框右侧。
  $g2 = Add-Group $form "触发条件" $GX 222 $GW 128
  # 模式行放到最前（2026-12-15 用户令：调整配置项位置）；模式三档互斥：
  # 字词 / 音码整句 / 形码整句。ngram 两档已退役（旧键读取端忽略）。
  $rbWord    = Add-Ctl "RadioButton" "字词" $g2 14 21 70 22
  $rbSent    = Add-Ctl "RadioButton" "音码整句" $g2 88 21 100 22
  $rbXmSent  = Add-Ctl "RadioButton" "形码整句" $g2 192 21 100 22
  foreach ($rb in @($rbWord, $rbSent, $rbXmSent)) {
    $script:tip.SetToolTip($rb, $tipMode)
  }
  $helpMode = Add-Help $g2 $tipMode (Help-X $g2) 22
  # 第二行：编码匹配（2026-12-15 用户令：仅字词模式显示；整句模式不限制编码）
  $lblCodePat = Add-Ctl "Label" "编码匹配:" $g2 14 57 76 20
  $txtCodePat = Add-Ctl "TextBox" "" $g2 92 54 240 22
  $script:tip.SetToolTip($txtCodePat, $tipCodePat)
  $helpCodePat = Add-Help $g2 $tipCodePat (Help-X $g2) 56
  # 第三行：全量重算键 + 第二句显示阈值（仅整句模式显示；字词档整行隐藏）
  $lblRebeam = Add-Ctl "Label" "精算选重键:" $g2 14 88 84 20
  $txtRebeam = Add-Ctl "TextBox" "" $g2 100 85 126 22
  $script:tip.SetToolTip($txtRebeam, $tipRebeam)
  $helpRebeam = Add-Help $g2 $tipRebeam 230 87
  $lblC2Tau = Add-Ctl "Label" "第二句阈值(0-1):" $g2 262 88 110 20
  $txtC2Tau = Add-Ctl "TextBox" "" $g2 376 85 56 22
  $script:tip.SetToolTip($txtC2Tau, $tipC2Tau)
  $helpC2Tau = Add-Help $g2 $tipC2Tau 436 87
  # 异步计算条开关（2026-12-15 用户令 cloud_hint；仅整句模式显示/生效）
  $chkCloudHint = Add-Ctl "CheckBox" "异步计算条" $g2 470 87 96 22
  $script:tip.SetToolTip($chkCloudHint, $tipCloudHint)
  $helpCloudHint = Add-Help $g2 $tipCloudHint 570 89
  $script:modeSuppress = $false
  $script:prevMode = 0   # 0 字词 / 1 音码整句 / 2 形码整句（2026-12-08 三档）
  $rbWord.Checked = $true

  # ── 推理规模 + 候选排序融合（一行）：标签列用同一个实测宽度 ──
  $lwP = 0
  foreach ($t in @("组句束宽(4-8):", "CPU 线程数:")) {
    $w = ([System.Windows.Forms.TextRenderer]::MeasureText($t, $form.Font)).Width + 8
    if ($w -gt $lwP) { $lwP = $w }
  }
  $g3 = Add-Group $form "推理规模" $GX 358 $GW 122
  $rowY = 22
  $lblMaxCand = Add-Ctl "Label" "组句束宽(4-8):" $g3 14 $rowY ($lwP + 4) 20
  $txtMaxCand = Add-Ctl "TextBox" "" $g3 (14 + $lwP + 10) ($rowY - 3) 64 22
  $script:tip.SetToolTip($txtMaxCand, $tipMaxCand)
  $script:helpMaxCand = Add-Help $g3 $tipMaxCand (Help-X $g3) ($rowY - 1)
  # 参数行（2026-12-10 用户令）：字词 CE 固定 20 行/步、退出配置面 → 字词档
  # 整行隐藏；整句档只留「组句束宽 sent_beam」（4-8）。2026-12-08 三档：只在
  # 跨「字词/整句」边界时切换（音码整句 ↔ 形码整句同档）。
  $script:slotBeam = "6"
  $script:showMaxCandRow = {
    param([bool]$on)
    $lblMaxCand.Visible = $on
    $txtMaxCand.Visible = $on
    $script:helpMaxCand.Visible = $on
  }
  $script:showCodePatRow = {
    param([bool]$on)
    $lblCodePat.Visible = $on
    $txtCodePat.Visible = $on
    $helpCodePat.Visible = $on
  }
  $script:showSentRows = {
    param([bool]$on)
    $lblRebeam.Visible = $on
    $txtRebeam.Visible = $on
    $helpRebeam.Visible = $on
    $lblC2Tau.Visible = $on
    $txtC2Tau.Visible = $on
    $helpC2Tau.Visible = $on
    $chkCloudHint.Visible = $on
    $helpCloudHint.Visible = $on
  }
  $script:onModeRowChanged = {
    if ($script:modeSuppress) { return }
    $m = if ($rbWord.Checked) { 0 } elseif ($rbXmSent.Checked) { 2 }
         elseif ($rbSent.Checked) { 1 } else { $script:prevMode }
    $wasSent = ($script:prevMode -ge 1)
    if ((($m -ge 1) -ne $wasSent)) {
      if ($m -ge 1) {
        $txtMaxCand.Text = if ($script:slotBeam) { $script:slotBeam } else { "6" }
        $lblMaxCand.Text = "组句束宽(4-8):"
      } else {
        $script:slotBeam = $txtMaxCand.Text.Trim()
      }
      & $script:showMaxCandRow ($m -ge 1)
      & $script:showSentRows ($m -ge 1)
      & $script:showCodePatRow ($m -lt 1)
      $script:tip.SetToolTip($txtMaxCand, $tipMaxCand)
    }
    $script:prevMode = $m
  }
  foreach ($rb in @($rbWord, $rbSent, $rbXmSent)) {
    $rb.add_CheckedChanged($script:onModeRowChanged)
  }
  $rowY += 32
  [void](Add-Ctl "Label" "CPU 线程数:" $g3 14 $rowY ($lwP + 4) 20)
  $txtCores = Add-Ctl "TextBox" "" $g3 (14 + $lwP + 10) ($rowY - 3) 64 22
  $script:tip.SetToolTip($txtCores, $tipCores)
  Add-Help $g3 $tipCores (Help-X $g3) ($rowY - 1) | Out-Null
  # 线程数实测（2026-10-01 用户定案）：本行右起按钮，弹框给表 + 采用回填
  $btnBench = Add-Ctl "Button" "实测线程数" $g3 (14 + $lwP + 10 + 64 + 8) ($rowY - 3) 92 24
  Style-Btn $btnBench $false
  $script:tip.SetToolTip($btnBench, $tipBench)

  # ── 诊断日志（与源码版同位置：参数组之后、按钮之前；不带英文键名）──
  $chkDebug = Add-Ctl "CheckBox" "诊断日志" $form 16 488 260 22
  $script:tip.SetToolTip($chkDebug, $tipDebug)
  Add-Help $form $tipDebug 664 490 | Out-Null

  # ── 安装（插件版特有：二进制；源码版由 setup.exe 完成）──
  #    模型下载归「总控」的模型路径行（2026-10-01 用户定案：下载 = 配置动作，两版一致）
  $g5 = Add-Group $form "安装" $GX 516 $GW 76
  $btnFiles = Add-Ctl "Button" "复制文件" $g5 14 24 152 30
  Style-Btn $btnFiles $false
  $script:tip.SetToolTip($btnFiles, $tipFiles)
  $lblInstallStatus = Add-Ctl "Label" "" $g5 174 30 460 18
  $lblInstallStatus.ForeColor = $colInfo

  # ── 操作行：保存 / 剥离 / 关闭（剥离 = 保存的破坏性补充，2026-10-01 起并排）──
  #    2026-10-01 用户定案：本行按钮**同宽**（按最长的"保存并生效"实测，随字体/DPI 自适应）
  #    + 统一配色（主按钮深蓝白字，其余浅蓝深字）；『打开用户文件夹』已按用户要求删除
  #    （要看用户文件夹走小狼毫托盘右键的「用户文件夹」）
  $btnRowTexts = @("保存并生效", "剥离", "关闭")
  $btnRowW = 0
  foreach ($t in $btnRowTexts) {
    $w = ([System.Windows.Forms.TextRenderer]::MeasureText($t, $form.Font)).Width + 26
    if ($w -gt $btnRowW) { $btnRowW = $w }
  }
  $btnRowGap = 8
  $btnParamSave = Add-Ctl "Button" "保存并生效" $form 16 600 $btnRowW 32
  $btnStrip = Add-Ctl "Button" "剥离" $form (16 + $btnRowW + $btnRowGap) 600 $btnRowW 32
  $btnClose = Add-Ctl "Button" "关闭" $form (16 + 2 * ($btnRowW + $btnRowGap)) 600 $btnRowW 32
  Style-Btn $btnParamSave $true
  Style-Btn $btnStrip $false
  Style-Btn $btnClose $false
  # 回车 = 保存并生效（源码版同语义：DM_GETDEFID 回答 IDC_SAVE）
  $form.AcceptButton = $btnParamSave
  $script:tip.SetToolTip($btnParamSave, $tipSave)
  $script:tip.SetToolTip($btnStrip, $tipStrip)
  $lblParamStatus = Add-Ctl "Label" "" $form 16 638 668 18
  $lblParamStatus.ForeColor = $colInfo
  $lblFooter = Add-Ctl "Label" ("保存后自动重新部署生效　|　本机逻辑核 " + [Environment]::ProcessorCount + "　|　出错日志：install_error.log（本目录）") $form 16 660 668 16
  $lblFooter.ForeColor = [System.Drawing.Color]::DimGray
  $lblFooter.Font = New-Object System.Drawing.Font($form.Font.FontFamily, [float]($form.Font.Size - 0.75))

  # 参数字段注册表（键 = llm_rerank 键名）；默认值回填（= lua cfg 默认）
  # 2026-12-10：ce_cands 退出配置面 → 不再注册；sent_beam 走参数行单槽。
  $paramEdits = @{
    code_pattern = $txtCodePat
    cpu_cores = $txtCores
    rebeam_key = $txtRebeam
    sent_c2_tau = $txtC2Tau
  }
  foreach ($k in $PARAM_STR_KEYS) { $paramEdits[$k].Text = [string]$PARAM_DEFAULTS[$k] }
  # sent_beam 走参数行双值槽（$txtMaxCand），不在 $paramEdits 里 → 跳过
  #（2026-12-08 修：此前缺 ContainsKey 守卫会让 GUI 启动即空引用崩溃）
  foreach ($k in $PARAM_INT_KEYS) {
    if (-not $paramEdits.ContainsKey($k)) { continue }
    $paramEdits[$k].Text = [string]$PARAM_DEFAULTS[$k]
  }
  foreach ($k in $PARAM_DBL_KEYS) {
    if (-not $paramEdits.ContainsKey($k)) { continue }
    $paramEdits[$k].Text = Format-Tau ([double]$PARAM_DEFAULTS[$k])
  }
  $script:modeSuppress = $true
  # 2026-12-03：两档（旧方案 ngram_group=true 也归入整句＝beam）；2026-12-08
  # 三档：默认值里 sentence_mode=false + xingma=false → 字词档。
  $dm = if (-not [bool]$PARAM_DEFAULTS["sentence_mode"]) { 0 }
        elseif ([bool]$PARAM_DEFAULTS["xingma"]) { 2 } else { 1 }
  $rbWord.Checked = ($dm -eq 0)
  $rbSent.Checked = ($dm -eq 1)
  $rbXmSent.Checked = ($dm -eq 2)
  $script:prevMode = $dm
  $script:modeSuppress = $false
  # 参数行初始默认（2026-12-13）：只有整句档显示「组句束宽」，默认 4；
  # 字词档整行隐藏（CE 固定 32 行/步，无配置项）。
  $script:slotBeam = "4"
  $lblMaxCand.Text = "组句束宽(4-8):"
  $txtMaxCand.Text = $script:slotBeam
  $chkCloudHint.Checked = [bool]$PARAM_DEFAULTS["cloud_hint"]
  & $script:showMaxCandRow ($dm -ge 1)
  & $script:showSentRows ($dm -ge 1)
  & $script:showCodePatRow ($dm -lt 1)

  # ── 模型路径下拉扫描 + 模型状态（与源码版同款：只扫用户文件夹与
  #    %USERPROFILE%\gguf_models，避免遍历整盘）──
  function Get-ModelDirs {
    $d = @()
    if ($RIME_USER) { $d += $RIME_USER }
    if ($env:USERPROFILE) { $d += (Join-Path $env:USERPROFILE "gguf_models") }
    return $d
  }
  function Update-ModelCombo {
    $cur = $cmbModel.Text.Trim()
    $cmbModel.Items.Clear()
    foreach ($d in (Get-ModelDirs)) {
      if (-not (Test-Path $d)) { continue }
      Get-ChildItem $d -Filter *.gguf -File -ErrorAction SilentlyContinue |
        Select-Object -First 8 | ForEach-Object {
          if ($_.FullName -ne $cur) { [void]$cmbModel.Items.Add($_.FullName) }
        }
    }
  }
  function Update-ModelStatus {
    $p = $cmbModel.Text.Trim()
    if (-not $p) { $p = $DEFAULT_MODEL }
    if (Test-Path $p) {
      $len = (Get-Item $p).Length
      $mb = [Math]::Round($len / 1e6)
      # ② A4（2026-11-21）：默认名模型体量精确已知——100~396MB 的半截下载不再
      #    显示"已就绪"（此前 ≥100MB 就报就绪，重排静默失效、用户找不到原因）
      if ((Get-ModelState $p) -eq "suspect") {
        # 文案长度受 $lblModelStatus(140) + $lblModelHint(480) 的**可见宽度**约束
        # （2026-10-09 实测：超长会被 Label 直接截断，末尾看不见）——改文案先量宽
        $lblModelStatus.Text = "模型可疑：仅 $mb MB"
        $lblModelHint.Text = $(if ([IO.Path]::GetFileName($p) -ieq $DEFAULT_MODEL_NAME) {
          "应为 397 MB（疑似未下完）——点『下载模型』续传/重下"
        } else {
          "疑似未下完或损坏——点『下载模型』重下，或用『浏览…』换一个"
        })
      } else {
        $lblModelStatus.Text = "模型已就绪：$mb MB"
        $lblModelHint.Text = ""
      }
    } else {
      # B3（2026-11-21）：缺失态提示补"下一步"链（与源码版逐字一致）
      $lblModelStatus.Text = "模型文件不存在"
      $lblModelHint.Text = "点『下载模型』获取，或手动放到用户文件夹：$DEFAULT_MODEL_NAME"
    }
  }

  # ── 方案清单：用户文件夹（无后缀）+ 程序文件夹预装方案（「（程序）」后缀）；
  #    同名以用户文件夹为准（Rime 解析顺序一致）──
  $SHARED_SUFFIX = "（程序）"
  $script:SchemaItems = @()      # display / name / path / shared
  function Get-SchemaList {
    $list = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    if (Test-Path $RIME_USER) {
      Get-ChildItem $RIME_USER -Filter *.schema.yaml -File -ErrorAction SilentlyContinue |
        Sort-Object Name | ForEach-Object {
          $seen[$_.Name] = $true
          [void]$list.Add([pscustomobject]@{ display = $_.Name; name = $_.Name; path = $_.FullName; shared = $false })
        }
    }
    $shared = Get-SharedDataDir
    if ($shared) {
      Get-ChildItem $shared -Filter *.schema.yaml -File -ErrorAction SilentlyContinue |
        Sort-Object Name | ForEach-Object {
          if (-not $seen.ContainsKey($_.Name)) {
            [void]$list.Add([pscustomobject]@{ display = ($_.Name + $SHARED_SUFFIX); name = $_.Name; path = $_.FullName; shared = $true })
          }
        }
    }
    return $list
  }
  function Get-SelectedSchema {
    if ($cmbSchema.SelectedItem -eq $null) { return $null }
    $disp = $cmbSchema.SelectedItem.ToString()
    return ($script:SchemaItems | Where-Object { $_.display -eq $disp } | Select-Object -First 1)
  }

  # ── 外部改动保护（2026-10-01 用户定案）────────────────────────────
  # 读参数时记下文件指纹；保存前若发现文件已被外部改过 → 弹框确认，避免用陈旧界面值覆盖。
  function Get-FileStamp([string]$path) {
    # 用**内容哈希**而不是时间戳：同内容重写/触摸文件不该误报"被外部修改"
    if (-not (Test-Path $path)) { return "" }
    return (Get-FileHash $path -Algorithm SHA1).Hash
  }
  # 界面是否有未保存改动：与"上次读入时的界面签名"比对（比事件脏标记简单可靠）
  function Get-UiSignature {
    $parts = @()
    foreach ($k in @($PARAM_STR_KEYS) + @($PARAM_INT_KEYS) + @($PARAM_DBL_KEYS)) {
      # sent_beam 不在 $paramEdits（走双值槽）→ 跳过；2026-12-08 修：
      # 缺守卫会让签名计算空引用、GUI 首次读参数就弹异常框
      if (-not $paramEdits.ContainsKey($k)) { continue }
      $parts += [string]$paramEdits[$k].Text.Trim()
    }
    $parts += [string]$chkEnabled.Checked
    # 模式三档（2026-12-08）：0 字词 / 1 音码整句 / 2 形码整句——模式即
    # sentence_mode + xingma 的组合，签名按档位记即可。
    $parts += [string]$(if ($rbXmSent.Checked) { 2 } elseif ($rbSent.Checked) { 1 } else { 0 })
    $parts += [string]$chkDebug.Checked
    $parts += [string]$chkCloudHint.Checked
    $parts += $cmbModel.Text.Trim()
    return ($parts -join "|")
  }
  function Test-UiDirty { return ((Get-UiSignature) -ne $script:UiSig) }
  $script:SuppressRead = $false
  $script:UiSig = ""
  $script:FileStamp = $null
  $script:LoadedDisplay = ""   # 当前已读入界面的方案（切换取消时把下拉拨回它）

  function Read-ParamsToUi {
    $item = Get-SelectedSchema
    if (-not $item) { return }
    $name = $item.name
    $path = $item.path
    $sec = $null
    try { if (Test-Path $path) { $sec = Read-LlmParams $path } } catch { }
    $v = @{}
    foreach ($k in $PARAM_DEFAULTS.Keys) { $v[$k] = $PARAM_DEFAULTS[$k] }
    # 无 llm_rerank 节 = 该方案还没接入：默认勾上「启用」，让"保存并生效"一步完成接入
    # （用户若不想启用，取消勾选再保存即可——那会写入 enabled: false）
    if (-not $sec) { $v.enabled = $true }
    if ($sec) {
      foreach ($k in $PARAM_INT_KEYS) {
        if ($sec.ContainsKey($k)) {
          $n = 0
          if ([int]::TryParse($sec[$k], [ref]$n)) { $v[$k] = $n }
        }
      }
      foreach ($k in $PARAM_DBL_KEYS) {
        if ($sec.ContainsKey($k)) {
          $d = 0.0
          if (Convert-ParamDouble $sec[$k] ([ref]$d)) { $v[$k] = $d }
        }
      }
      foreach ($k in $PARAM_BOOL_KEYS) {
        if ($sec.ContainsKey($k)) { $v[$k] = ($sec[$k] -ieq "true") }
      }
      foreach ($k in $PARAM_STR_KEYS) {
        if ($sec.ContainsKey($k)) { $v[$k] = [string]$sec[$k] }
      }
      if ($sec.ContainsKey("enabled")) { $v.enabled = ($sec["enabled"] -ieq "true") }
    }
    # 整句模式迁移兜底（2026-11-22 two_code_sentence → sentence_mode）：
    # 旧方案只有旧键时沿用其值（保存后自然换新键，不硬忽略致行为退化）
    if ($sec -and (-not $sec.ContainsKey("sentence_mode")) -and
        $sec.ContainsKey("two_code_sentence")) {
      $v.sentence_mode = ($sec["two_code_sentence"] -ieq "true")
    }
    # 组句束宽（2026-12-07 sent_beam）：方案缺键回填默认 4（引擎 env 兜底）
    if (-not ($sec -and $sec.ContainsKey("sent_beam"))) {
      $v.sent_beam = $PARAM_DEFAULTS["sent_beam"]
    }
    foreach ($k in $PARAM_INT_KEYS) {
      if (-not $paramEdits.ContainsKey($k)) { continue }   # sent_beam 走槽
      $paramEdits[$k].Text = [string]$v[$k]
    }
    foreach ($k in $PARAM_DBL_KEYS) {
      if (-not $paramEdits.ContainsKey($k)) { continue }
      $paramEdits[$k].Text = Format-Tau ([double]$v[$k])
    }
    foreach ($k in $PARAM_STR_KEYS) { $paramEdits[$k].Text = [string]$v[$k] }
    # 模式（2026-12-03 → 2026-12-08 三档）：sentence_mode + xingma 组合成
    # 字词 / 音码整句 / 形码整句；旧方案残留的 ngram_group / prefix_confirm
    # 一律忽略（不再有 ngram 档）。
    $script:modeSuppress = $true
    $vm = if (-not [bool]$v.sentence_mode) { 0 }
          elseif ([bool]$v.xingma) { 2 } else { 1 }
    $rbWord.Checked = ($vm -eq 0)
    $rbSent.Checked = ($vm -eq 1)
    $rbXmSent.Checked = ($vm -eq 2)
    $script:prevMode = $vm
    $chkEnabled.Checked = $v.enabled
    $chkDebug.Checked = $v.debug_fusion
    $chkCloudHint.Checked = [bool]$v.cloud_hint
    # 编码匹配：方案值原样回填（仅字词模式显示/生效；2026-12-15 用户令：
    # 整句模式不限制编码，不再锁定 .{2,}）。
    $txtCodePat.Enabled = $true
    $script:modeSuppress = $false
    # 参数行（2026-12-10）：只有整句档显示「组句束宽」；字词档整行隐藏。
    $script:slotBeam = [string]$v.sent_beam
    $txtMaxCand.Text = $script:slotBeam
    $lblMaxCand.Text = "组句束宽(4-8):"
    & $script:showMaxCandRow ([bool]$v.sentence_mode)
    & $script:showSentRows ([bool]$v.sentence_mode)
    & $script:showCodePatRow (-not [bool]$v.sentence_mode)
    # 模型路径：节里是正斜杠，显示统一反斜杠；未配置显示默认路径
    # （model_path 不在 $PARAM_*_KEYS 里——那是六个参数框的键集，故直接从节读）
    $mp = ""
    if ($sec -and $sec.ContainsKey("model_path")) { $mp = [string]$sec["model_path"] }
    if ($mp) { $cmbModel.Text = ($mp -replace '/', '\') } else { $cmbModel.Text = $DEFAULT_MODEL }
    Update-ModelCombo
    Update-ModelStatus
    if ($sec) {
      $lblScheStatus.Text = "已加载 $name 的 llm_rerank 配置节"
      $lblScheStatus.ForeColor = $colInfo
    } elseif ($item.shared) {
      $lblScheStatus.Text = "[未接入] $name 是程序文件夹里的预装方案——点『保存并生效』会先复制到用户文件夹，再补组件行 + 配置节"
      $lblScheStatus.ForeColor = $colErr
    } else {
      $lblScheStatus.Text = "[未接入] $name 里没有 llm_rerank 节——显示默认值（已默认勾选启用），点『保存并生效』即接入"
      $lblScheStatus.ForeColor = $colErr
    }
    # 记文件指纹 + 界面签名（外部改动保护 / 脏标记）
    $script:FileStamp = [pscustomobject]@{ Path = $path; Sig = (Get-FileStamp $path) }
    $script:UiSig = Get-UiSignature
    $script:LoadedDisplay = $item.display
  }

  function Test-ModelPathOk([string]$p) {
    # ③ model_path 必须是绝对路径（运行期直接交给 llama，不做 %VAR% 展开、
    #    也不解析相对路径——相对值会按服务进程 cwd 解析，几乎必然加载失败）
    if (-not $p) { return $true }   # 空 = 用默认
    if ($p -match '^[A-Za-z]:[\\/]') { return $true }   # X:\ 或 X:/
    if ($p -match '^\\\\') { return $true }             # UNC \\server\share
    return $false
  }

  # ── 线程数实测（2026-10-01 用户定案：起点 4 / 终点 8）────────────────
  # 推荐规则本体在 bench_threads.exe（它打 `[RESULT]` 机器可读行），这里只做
  # 「起进程 → 读结果文件（唯一进度通道，工具逐行 flush）→ 弹框给表 + 采用回填」，
  # 免得两版 GUI 各写一套规则。实测期间禁用按钮；关窗时结束子进程。
  $script:BenchProc = $null
  $script:BenchText = New-Object System.Text.StringBuilder
  $BenchTimer = New-Object System.Windows.Forms.Timer
  $BenchTimer.Interval = 400

  function Read-BenchProgress {
    if (-not (Test-Path $BENCH_TMP)) { return }
    $chunk = Read-TextShared $BENCH_TMP
    if (-not $chunk) { return }
    [void]$script:BenchText.Clear()
    [void]$script:BenchText.Append($chunk)
    $last = @($chunk -split "`r?`n" | Where-Object { $_ -match '^\s*thr=' } | Select-Object -Last 1)
    if ($last.Count) {
      $lblParamStatus.Text = "实测中… " + $last[0].Trim()
      $lblParamStatus.ForeColor = $colInfo
    }
  }

  function Stop-Bench {
    if ($script:BenchProc -and -not $script:BenchProc.HasExited) {
      try { $script:BenchProc.Kill() } catch { }
    }
    $script:BenchProc = $null
    $BenchTimer.Stop()
    Remove-Item $BENCH_PID -Force -ErrorAction SilentlyContinue
    $btnBench.Enabled = $true
  }

  function Start-Bench {
    if ($script:BenchProc) { return }
    $lblParamStatus.ForeColor = $colInfo
    # 本机不足 5 线程：不实测，直接取最大线程数（工具内同规则；不加载模型 →
    # 秒回，连模型文件都不需要）
    $cores = Get-LogicalCores
    if ($cores -lt $BenchMinCores) {
      $txtCores.Text = [string]$cores
      [void][System.Windows.Forms.MessageBox]::Show(
        ("本机逻辑核 $cores（不足 $BenchMinCores），不做实测。`n已直接填入最大线程数 $cores——点『保存并生效』应用。"),
        "线程数实测", [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information)
      $lblParamStatus.Text = "本机仅 $cores 线程，已直接填入最大线程数 $cores（点『保存并生效』应用）"
      return
    }
    $exe = Resolve-BenchExe
    if (-not $exe) {
      $lblParamStatus.Text = "[失败] 未找到 bench_threads.exe（应在 bin\bench_threads.exe）"
      $lblParamStatus.ForeColor = $colErr
      return
    }
    # 实测要加载模型：按"保存"同一口径先校验模型路径（绝对路径 / 存在 / 不像半截）
    $model = $cmbModel.Text.Trim()
    if (-not $model) { $model = $DEFAULT_MODEL }
    if (-not (Test-ModelPathOk $model)) {
      $lblParamStatus.Text = "[失败] 实测需要绝对路径的模型：$model"
      $lblParamStatus.ForeColor = $colErr
      return
    }
    $fi = Get-Item -LiteralPath $model -ErrorAction SilentlyContinue
    if (-not $fi) {
      $lblParamStatus.Text = "[失败] 模型文件不存在（实测必须加载模型）：$model"
      $lblParamStatus.ForeColor = $colErr
      return
    }
    if ($fi.Length -lt $MODEL_MIN_BYTES) {
      $lblParamStatus.Text = ("[失败] 模型文件可疑（仅 {0:N0} MB）——先点『下载模型』或换一个" -f ($fi.Length / 1MB))
      $lblParamStatus.ForeColor = $colErr
      return
    }
    if (Stop-StaleBench) {
      $lblParamStatus.Text = "已结束上次遗留的实测进程，由本次接管…"
    }
    Remove-Item $BENCH_TMP -Force -ErrorAction SilentlyContinue
    [void]$script:BenchText.Clear()
    # 线程实测的候选数 = 生产字词口径固定 20 行/步（2026-12-10 用户令；
    # 20×3-token、CE2+CE3 两步，与界面参数解耦，保证延迟可比）。
    $cands = Get-BenchCands ([string]$BenchCands)
    try {
      $argList = @("--out", "`"$BENCH_TMP`"", "--trials", "$BenchTrials", "--cands", "$cands", "--no-wait", "`"$model`"")
      $script:BenchProc = Start-Process -FilePath $exe -ArgumentList $argList `
        -WindowStyle Hidden -RedirectStandardOutput $BENCH_LOG -PassThru
      Set-Content -Path $BENCH_PID -Value $script:BenchProc.Id -Encoding ASCII
    } catch {
      $script:BenchProc = $null
      $lblParamStatus.Text = "[失败] 无法启动 bench_threads.exe：" + $_.Exception.Message
      $lblParamStatus.ForeColor = $colErr
      Write-ErrLog "线程数实测启动失败" ($_.Exception.ToString()) | Out-Null
      return
    }
    $btnBench.Enabled = $false
    $lblParamStatus.Text = "实测中…（4~$([Math]::Min($cores, 8)) 线程 × $BenchTrials 次，t_cand = 20 个 3-token 候选 × CE2+CE3 两步，约 30 秒，期间请勿打字）"
    $BenchTimer.Start()
  }

  $BenchTimer.Add_Tick({
    Read-BenchProgress
    if (-not $script:BenchProc) { $BenchTimer.Stop(); return }
    if (-not $script:BenchProc.HasExited) { return }
    Start-Sleep -Milliseconds 250
    Read-BenchProgress
    $code = $null
    try { $code = $script:BenchProc.ExitCode } catch { }
    $text = $script:BenchText.ToString()
    $script:BenchProc = $null
    $BenchTimer.Stop()
    $btnBench.Enabled = $true
    Remove-Item $BENCH_PID -Force -ErrorAction SilentlyContinue
    $r = Get-BenchResult $text
    if ($code -ne 0 -or -not $r) {
      $lblParamStatus.Text = "[失败] 实测失败（退出码 $code）——换一个模型，或用 CLI：-CliAction bench"
      $lblParamStatus.ForeColor = $colErr
      Write-ErrLog "线程数实测失败（退出码 $code）" $text | Out-Null
      return
    }
    if ($r.Reason -eq 'low_cores') {
      $txtCores.Text = [string]$r.Rec
      $lblParamStatus.Text = "本机不足 $BenchMinCores 线程，已直接填入最大线程数 $($r.Rec)（点『保存并生效』应用）"
      return
    }
    $msg = "本机实测（t_cand = 20 个 3-token 候选 × CE2+CE3 两步的候选段毫秒数，越小越快）：`n`n$($r.Table)`n`n" +
           "推荐 CPU 线程数 = $($r.Rec)（t_cand $($r.RecMs) ms；最优 $($r.BestMs) ms @ $($r.Best) 线程，物理核 $($r.Phys)）。`n`n" +
           "采用该值吗？（采用后点『保存并生效』应用）"
    $ans = [System.Windows.Forms.MessageBox]::Show($msg, "线程数实测 — 推荐值",
             [System.Windows.Forms.MessageBoxButtons]::YesNo,
             [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
      $txtCores.Text = [string]$r.Rec
      $lblParamStatus.Text = "已填入 CPU 线程数 = $($r.Rec)（点『保存并生效』应用）"
    } else {
      $lblParamStatus.Text = "已取消（保留原值 $($txtCores.Text.Trim())）"
    }
  })

  function Save-ParamsFromUi {
    $item = Get-SelectedSchema
    if (-not $item) {
      $lblParamStatus.Text = "请先在顶部选择方案文件"
      $lblParamStatus.ForeColor = $colErr
      return
    }
    $name = $item.name
    $copied = $false
    try {
      # 写入一律落用户文件夹：预装方案先复制过来（Rime 解析顺序 = 用户文件夹优先）
      if ($item.shared) { $copied = $true }
      $path = Resolve-SchemaPath $name $true $null
    } catch {
      $lblParamStatus.Text = "[失败] " + $_.Exception.Message
      $lblParamStatus.ForeColor = $colErr
      Write-ErrLog "保存参数失败（$name）" ($_.Exception.ToString()) | Out-Null
      return
    }
    if (-not (Test-Path $path)) {
      $lblParamStatus.Text = "方案文件不存在: $path"
      $lblParamStatus.ForeColor = $colErr
      return
    }
    # 外部改动保护：读入后文件又被别处改过（手工编辑 / 别的工具写）→ 先问再覆盖
    if ($script:FileStamp -and $script:FileStamp.Path -eq $path -and -not $copied) {
      $now = Get-FileStamp $path
      if ($now -ne $script:FileStamp.Sig) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
          ("方案文件已被外部修改：`n$path`n`n用界面上的值覆盖它？（选『否』= 丢弃界面改动并重新读取）"),
          "文件已变更", [System.Windows.Forms.MessageBoxButtons]::YesNo,
          [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
          Read-ParamsToUi
          $lblParamStatus.Text = "已取消保存并重新读取磁盘上的方案"
          $lblParamStatus.ForeColor = $colInfo
          return
        }
      }
    }
    $p = @{}
    foreach ($k in $PARAM_STR_KEYS) {
      $p[$k] = [string]$paramEdits[$k].Text.Trim()
    }
    foreach ($k in $PARAM_INT_KEYS) {
      if (-not $paramEdits.ContainsKey($k)) { continue }   # sent_beam 走槽
      $n = 0
      if (-not [int]::TryParse($paramEdits[$k].Text.Trim(), [ref]$n)) {
        if ($k -eq "cpu_cores") { $n = 0 }
        else {
          $lblParamStatus.Text = "『$k』不是有效整数：$($paramEdits[$k].Text)"
          return
        }
      }
      # 2026-12-15 同步源码 12.15-1：CPU 线程数钳 [1, 本机逻辑核]（空/0→4）
      if ($k -eq "cpu_cores") {
        if ($n -lt 1) { $n = 4 }
        $maxc = [Environment]::ProcessorCount
        if ($maxc -gt 0 -and $n -gt $maxc) { $n = $maxc }
        $paramEdits[$k].Text = [string]$n
      }
      $p[$k] = $n
    }
    # sent_beam（2026-12-10 参数行单槽）：整句档读框值，字词档保持槽值
    #（字词档不显示该行、也不写 ce_cands——CE 固定 20 行/步）。
    if ($rbSent.Checked -or $rbXmSent.Checked) { $script:slotBeam = $txtMaxCand.Text.Trim() }
    $n = 0
    if (-not [int]::TryParse([string]$script:slotBeam, [ref]$n)) {
      $lblParamStatus.Text = "『组句束宽』不是有效整数：$($script:slotBeam)"
      return
    }
    # 组句束宽硬限制 [4,8]（2026-12-07 用户定案：wx1000 扫描 b8 为准确率峰值）
    if ($n -lt 4) { $n = 4 }
    if ($n -gt 8) { $n = 8 }
    $p["sent_beam"] = $n
    foreach ($k in $PARAM_DBL_KEYS) {
      $d = 0.0
      if (-not (Convert-ParamDouble $paramEdits[$k].Text.Trim() ([ref]$d))) {
        $lblParamStatus.Text = "『$k』不是有效数字：$($paramEdits[$k].Text)"
        return
      }
      if ($d -lt 0) {
        $lblParamStatus.Text = "『$k』不能为负（0 = 关闭）"
        return
      }
      # 第二句显示阈值值域 0-1（超出静默钳制并回写规范值）
      if ($k -eq "sent_c2_tau") {
        if ($d -gt 1) { $d = 1 }
        $paramEdits[$k].Text = Format-Tau $d
      }
      $p[$k] = $d
    }
    $p.enabled = $chkEnabled.Checked
    # 模式（2026-12-03 两档 → 2026-12-08 三档）：音码整句 / 形码整句 均写
    # sentence_mode: true；形码整句另写 xingma: true。ngram_group/prefix_confirm
    # 恒写 false（ngram 档退役，旧值读取端忽略）。
    $p.sentence_mode = [bool]($rbSent.Checked -or $rbXmSent.Checked)
    $p.xingma = [bool]$rbXmSent.Checked
    $p.ngram_group = $false
    $p.prefix_confirm = $false
    $p.debug_fusion = $chkDebug.Checked
    $p.cloud_hint = $chkCloudHint.Checked
    # 2026-12-15 用户令：整句模式不限制编码（不再强制写 code_pattern；保留
    # 字词模式配置原值即可，引擎侧整句模式忽略该键）。
    # ③ 模型路径：空 = 默认；非空必须是绝对路径（相对路径运行期必然加载失败）
    $mpRaw = $cmbModel.Text.Trim()
    if ($mpRaw -and -not (Test-ModelPathOk $mpRaw)) {
      $lblParamStatus.Text = "『模型路径』必须是绝对路径（如 D:\gguf_models\xxx.gguf）或留空用默认：$mpRaw"
      $lblParamStatus.ForeColor = $colErr
      return
    }
    # ④ A1（2026-11-21）：启用重排但模型文件缺失/可疑 → 保存前先确认。此前照样
    #    绿字成功、重排静默不生效，是"装了没效果"的头号来源（源码版同款拦截）
    if ($p.enabled) {
      $mpChk = if ($mpRaw) { $mpRaw } else { $DEFAULT_MODEL }
      $fiChk = Get-Item -LiteralPath $mpChk -ErrorAction SilentlyContinue
      $bad = $false
      $why = ""
      if (-not $fiChk) {
        $bad = $true; $why = "模型文件不存在：$mpChk"
      } elseif ((Get-ModelState $mpChk) -eq "suspect") {
        $bad = $true
        $why = ("模型文件可疑（{0} MB，完整应为 397 MB）：$mpChk" -f [Math]::Round($fiChk.Length / 1e6))
      }
      if ($bad) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
          ($why + "`n`n启用重排将不会生效（打字保持引擎原序）。仍要保存吗？"),
          "模型未就绪", [System.Windows.Forms.MessageBoxButtons]::YesNo,
          [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
          $lblParamStatus.Text = "已取消保存——先点『下载模型』或『浏览…』就位模型，再保存"
          $lblParamStatus.ForeColor = $colInfo
          return
        }
      }
    }
    # N-gram 资产校验与下载已随 ngram 档退役（2026-12-03）：整句模式不再
    # 依赖万象资产，保存不再检查。
    # 模型路径归本页管理（= llm_rerank.model_path）；与源码版同规则：
    # 空 或 等于默认路径 → 写注释占位（默认路径由 llm_filter 兜底）
    $mp = $cmbModel.Text.Trim()
    if ($mp -eq $DEFAULT_MODEL) { $mp = "" }
    # 保存 = 自适应（2026-10-01 用户定案，替代原「接入 LLM」+「保存」两按钮）：
    #   节缺失 / 组件行缺失 / 残留另一版组件行 → 重建接入（剥净 + 插本版组件 + 按界面值写节）
    #   否则                                   → 只重写节
    $need = $null
    try { $need = Test-SchemaNeedsRebuild $path } catch {
      $lblParamStatus.Text = "[失败] 读取方案失败：" + $_.Exception.Message
      $lblParamStatus.ForeColor = $colErr
      Write-ErrLog "保存参数失败（读取 $name）" ($_.Exception.ToString()) | Out-Null
      return
    }
    $logLines = New-Object System.Collections.Generic.List[string]
    $sink = { param($t) [void]$logLines.Add([string]$t) }
    try {
      if ($need.Rebuild) { Edit-SchemaRebuild $path $p $mp $sink }   # enabled 走 $p.enabled（复选框）
      else { Update-LlmSection $path $p $mp }
    } catch {
      $lblParamStatus.Text = "[失败] " + $_.Exception.Message
      $lblParamStatus.ForeColor = $colErr
      Write-ErrLog "保存参数失败（$name）" ($_.Exception.ToString() + "`n" + ($logLines -join "`n")) | Out-Null
      return
    }
    $didRebuild = $need.Rebuild
    $script:FileStamp = [pscustomobject]@{ Path = $path; Sig = (Get-FileStamp $path) }
    $lblParamStatus.Text = "正在重新部署…"
    $lblParamStatus.ForeColor = $colInfo
    $form.Refresh()
    if ($copied) { Refresh-Ui }        # 预装方案已进用户文件夹 → 下拉改列用户那份
    Read-ParamsToUi                    # 让「方案接入」状态行从"未接入"变"已加载"，并刷新脏标记快照
    $act = $(if ($didRebuild) { "已接入并保存" } else { "已保存" })
    $note = @($(if ($copied) { "原为程序文件夹预装方案，已复制到用户文件夹" }), $(if ($didRebuild) { "补齐了组件行：" + $need.Why }) |
              Where-Object { $_ })
    $note = $(if ($note.Count) { "（" + ($note -join "；") + "）" } else { "" })
    $installDir = Find-WeaselDir
    if ($installDir) {
      # A2（2026-11-21）：部署结果按结构化状态反馈——此前失败判定靠"提示|失败|错误"
      # 关键词正则，"请手动重新部署"这类消息不含关键词 → 被误报成成功
      $notes = New-Object System.Collections.Generic.List[string]
      $rdT0 = Get-Date
      $rd = Invoke-Redeploy $installDir { param($t) [void]$notes.Add($t) }
      $rdSecs = [Math]::Round(((Get-Date) - $rdT0).TotalSeconds)
      if ($rd -eq "ok") {
        $lblParamStatus.Text = "$act $name$note，部署完成（$rdSecs 秒）——可以打字验证了"
        $lblParamStatus.ForeColor = $colOk
      } elseif ($rd -eq "background") {
        $lblParamStatus.Text = "$act $name$note；部署仍在后台进行（通常 1 分钟内生效）——若长时间无效请托盘手动重新部署"
        $lblParamStatus.ForeColor = $colInfo
      } elseif ($rd -eq "manual" -or $rd -eq "failed") {
        # 文案与源码版逐字一致（状态细节在日志行 [REDEPLOY=…] 里，不进界面）
        $lblParamStatus.Text = "$act$note；自动重新部署未完成——请手动重新部署：托盘小狼毫 → 重新部署"
        $lblParamStatus.ForeColor = $colErr
      } else {
        $lblParamStatus.Text = "$act $name$note（测试模式：未重新部署）"
        $lblParamStatus.ForeColor = $colInfo
      }
    } else {
      $lblParamStatus.Text = "$act$note；未找到小狼毫目录，请托盘手动重新部署"
      $lblParamStatus.ForeColor = $colErr
    }
  }

  function Refresh-Ui {
    $sel = if ($cmbSchema.SelectedItem) { $cmbSchema.SelectedItem.ToString() } else { "" }
    $script:SchemaItems = Get-SchemaList
    $cmbSchema.Items.Clear()
    foreach ($it in $script:SchemaItems) { [void]$cmbSchema.Items.Add($it.display) }
    if ($cmbSchema.Items.Count -gt 0) {
      # Items.Clear 会先把选择置空，恢复选择时必然触发 SelectedIndexChanged——
      # 这里抑制它，避免"仅重扫列表"顺带把界面改动冲掉（重读由调用方按需显式做）
      $script:SuppressRead = $true
      try {
        if ($sel -and $cmbSchema.Items.Contains($sel)) {
          $cmbSchema.SelectedItem = $sel     # 刷新保持当前选择
        } else {
          $cmbSchema.SelectedIndex = 0
        }
      } finally { $script:SuppressRead = $false }
      # 下拉列表按最长项加宽（预装方案名 + 「（程序）」比框宽长）
      $dw = 0
      foreach ($it in $script:SchemaItems) {
        $w = ([System.Windows.Forms.TextRenderer]::MeasureText($it.display, $form.Font)).Width
        if ($w -gt $dw) { $dw = $w }
      }
      if ($dw -gt 0) { $cmbSchema.DropDownWidth = $dw + 24 }
    }
    $dir = Find-WeaselDir
    $lblInstallStatus.Text = ("安装文件: " + $(if ($PluginReady) { "就绪" } else { "缺失" }) + "  |  小狼毫: " +
                              $(if ($dir) { $dir } else { "未找到（请先安装官方小狼毫）" }))
    $lblInstallStatus.ForeColor = $(if ($dir) { $colInfo } else { $colErr })
    $btnFiles.Enabled = ($PluginReady -and $dir)
    $btnDownload.Enabled = $true
    $hasScheme = ($cmbSchema.Items.Count -gt 0)
    $btnStrip.Enabled = $hasScheme
    $btnParamSave.Enabled = $hasScheme
  }

  # 后台子进程执行（自身 CLI 模式，stdout 落临时文件轮询读入内存）
  # 2026-09-30：界面不再有日志框——输出只用于①状态行最后一行②出错时写
  # install_error.log，因此这里收进 StringBuilder 而不是 TextBox。
  $script:WorkProc = $null
  $script:WorkLog  = Join-Path $env:TEMP "llm_installer_plugin.log"
  $script:WorkOff  = 0
  $script:WorkDone = $true
  $script:WorkText = New-Object System.Text.StringBuilder
  $script:WorkAction = ""
  # 下载模型时路径框为空 = 落默认路径——完成后把实际落点回填到框里
  # （2026-11-17 用户反馈：下载完成后路径框仍是空的，不知道模型下到了哪）
  $script:DlFill = ""
  # A5（2026-11-21）：下载进行中标志 + 目标快照（关窗确认 / 清理杀 curl 用）
  $script:DlInProgress = $false
  $script:DlTarget = ""
  $entryScript = Join-Path $PSScriptRoot "install_plugin.ps1"
  $actionDone = @{
    "copy-files"     = "文件复制完成（rime_llm.dll + lua 已部署，服务已重启）"
    "download-model" = "模型下载完成"
    "schema-add"     = "已接入 LLM（组件行 + llm_rerank 配置节）"
    "schema-remove"  = "已剥离 LLM（组件行 + 配置节）"
  }

  $timer = New-Object System.Windows.Forms.Timer
  $timer.Interval = 250

  function Start-Work([string]$action, [string]$schemaName, [string]$modelPath) {
    if (-not $script:WorkDone) { return }
    $script:WorkDone = $false; $script:WorkOff = 0
    $script:WorkAction = $action
    # A5（2026-11-21）：下载目标在点击时快照——关窗清理按快照杀 curl，不再按
    # "当前路径框文本"（下载中改过输入框就杀不掉真正的下载进程 = 孤儿 curl 续写分片）
    $script:DlTarget = ""
    $script:DlInProgress = $false
    if ($action -eq "download-model") {
      $script:DlTarget = if ($modelPath) { $modelPath } else { $DEFAULT_MODEL }
      $script:DlInProgress = $true
    }
    # 记下"点下载时路径框是否为空"：空 = 落默认路径 → 成功后回填（见 DlFill 注释）
    $script:DlFill = $(if ($action -eq "download-model" -and -not $modelPath) { $DEFAULT_MODEL } else { "" })
    [void]$script:WorkText.Clear()
    if (Test-Path $script:WorkLog) { Remove-Item $script:WorkLog -Force }
    $lblInstallStatus.Text = "执行中…（复制文件 / 模型下载可能需要几分钟）"
    $lblInstallStatus.ForeColor = $colInfo
    $btnFiles.Enabled = $false; $btnDownload.Enabled = $false
    $btnStrip.Enabled = $false
    $btnParamSave.Enabled = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
      $psExe = (Get-Process -Id $PID).Path
      $argList = @("-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File", "`"$entryScript`"",
                   "-CliAction", $action)
      if ($schemaName) { $argList += @("-SchemaName", "`"$schemaName`"") }
      if ($modelPath)  { $argList += @("-ModelPath", "`"$modelPath`"") }
      $script:WorkProc = Start-Process -FilePath $psExe -ArgumentList $argList `
        -WindowStyle Hidden -RedirectStandardOutput $script:WorkLog -PassThru
      $timer.Start()
    } catch {
      $script:WorkDone = $true; $script:WorkProc = $null
      $script:DlInProgress = $false; $script:DlTarget = ""
      $form.Cursor = [System.Windows.Forms.Cursors]::Default
      $lblInstallStatus.Text = "[失败] 无法启动子进程：" + $_.Exception.Message
      $lblInstallStatus.ForeColor = $colErr
      Write-ErrLog "启动子进程失败（$action）" ($_.Exception.ToString()) | Out-Null
      Refresh-Ui
    }
  }
  function Read-WorkLog {
    if (-not (Test-Path $script:WorkLog)) { return }
    try {
      $fs = [IO.File]::Open($script:WorkLog, 'Open', 'Read', 'ReadWrite')
      try {
        if ($fs.Length -le $script:WorkOff) { return }
        $fs.Seek($script:WorkOff, 'Begin') | Out-Null
        $buf = New-Object byte[] ($fs.Length - $script:WorkOff)
        $n = $fs.Read($buf, 0, $buf.Length)
        $script:WorkOff += $n
        $chunk = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
        [void]$script:WorkText.Append($chunk)
        # 进度反馈：把子进程输出的最后一行（curl 百分比等）显示到状态行
        # （[REDEPLOY=…] 是机器可读行，不进状态行显示）
        $last = ($chunk -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '\[REDEPLOY=' } | Select-Object -Last 1)
        if ($last) {
          $last = $last.Trim()
          if ($last.Length -gt 110) { $last = $last.Substring(0, 110) + "…" }
          $lblInstallStatus.Text = $last
          $lblInstallStatus.ForeColor = $colInfo
        }
      } finally { $fs.Close() }
    } catch { }
  }

  $timer.Add_Tick({
    Read-WorkLog
    if (-not $script:WorkProc) { return }
    if (-not $script:WorkProc.HasExited) { return }
    # 先停表复位再弹窗（防 MessageBox 模态循环重入）；失败判定多信号
    Start-Sleep -Milliseconds 200
    Read-WorkLog
    $code = $null
    try { $code = $script:WorkProc.ExitCode } catch { }
    $text = $script:WorkText.ToString()
    $failed = ($text -match '(?m)^\[ERROR\]') -or ($null -ne $code -and $code -ne 0)
    $act = $script:WorkAction
    $timer.Stop()
    $script:WorkDone = $true
    $script:WorkProc = $null
    $script:WorkAction = ""
    $script:DlInProgress = $false; $script:DlTarget = ""
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    Refresh-Ui
    Read-ParamsToUi
    if ($failed) {
      $errLine = ($text -split "`r?`n" | Where-Object { $_ -match '^\[ERROR\]' } | Select-Object -Last 1)
      $msg = if ($errLine) { $errLine -replace '^\[ERROR\]\s*', '' } else { "操作失败（退出码 $code）" }
      $logPath = Write-ErrLog "操作失败：$act（退出码 $code）" ($text.Trim())
      $lblInstallStatus.Text = "[失败] $msg"
      $lblInstallStatus.ForeColor = $colErr
      [System.Windows.Forms.MessageBox]::Show(($msg + "`n`n详细日志：`n" + $logPath), "操作失败",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } else {
      # 下载完成回填默认路径（点下载时路径框为空的场合；含"已存在，无需下载"）。
      # Read-ParamsToUi 刚按方案节重读过模型路径——这里以本次实际落点为准。
      if ($act -eq "download-model" -and $script:DlFill) {
        $cmbModel.Text = $script:DlFill
        Update-ModelStatus
      }
      $script:DlFill = ""
      $doneMsg = $(if ($actionDone.ContainsKey($act)) { $actionDone[$act] } else { "完成" })
      # N-gram 资产链已随 ngram 档退役（2026-12-03）：GUI/CLI 入口都已移除，
      # 整句模式使用 LLM beam，无需万象资产。
      $ngramBad = $false
      # B2（2026-11-21）：真下载完成 → 状态行补"下一步"指引（"已存在"秒回分支不补）
      if ($act -eq "download-model" -and ($text -match '下载完成:')) {
        $doneMsg = $doneMsg + "——接着选方案、点『保存并生效』启用重排"
      }
      # A2（2026-11-21）：子进程动作里的重新部署结果按 [REDEPLOY=…] 机器可读行判定，
      # 未完成（manual/failed/background）→ 绿字改红字提示手动重新部署
      # （此前子进程把重部署警告吞掉，GUI 一律显示成功）
      $rdTok = [regex]::Match($text, '\[REDEPLOY=(\w+)').Groups[1].Value
      if ($rdTok -and $rdTok -ne "ok" -and $rdTok -ne "skipped") {
        $lblInstallStatus.Text = "$doneMsg；自动重新部署未完成（$rdTok）——请托盘手动重新部署"
        $lblInstallStatus.ForeColor = $colErr
      } elseif ($ngramBad) {
        $lblInstallStatus.Text = $doneMsg
        $lblInstallStatus.ForeColor = $colErr
      } else {
        $lblInstallStatus.Text = $doneMsg
        $lblInstallStatus.ForeColor = $colOk
      }
    }
  })

  # ── 事件接线（单页：接入已并入「保存并生效」，本页只剩 剥离 / 保存）──
  # 下拉打开即重扫两处方案列表（外部新增/删除方案无需手动刷新）；界面无未保存改动时
  # 顺便重读当前文件（吸收外部编辑）；有改动则只重扫列表，不覆盖用户输入。
  $cmbSchema.Add_DropDown({
    Refresh-Ui
    if (-not (Test-UiDirty)) { Read-ParamsToUi }
  })
  # 模型路径：手输/下拉/浏览后刷新状态行与下载目标
  $cmbModel.Add_TextChanged({ Update-ModelStatus })
  $cmbModel.Add_SelectedIndexChanged({ Update-ModelStatus })
  $btnModelBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = "GGUF 模型 (*.gguf)|*.gguf|所有文件 (*.*)|*.*"
    $dlg.InitialDirectory = $(if (Test-Path $RIME_USER) { $RIME_USER } else { $env:USERPROFILE })
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
      $cmbModel.Text = $dlg.FileName
      Update-ModelStatus
    }
  })
  $btnFiles.Add_Click({ Start-Work "copy-files" "" "" })
  $btnBench.Add_Click({ Start-Bench })
  $btnDownload.Add_Click({
    # ① 已存在但不完整 → 先确认再覆盖（A4 2026-11-21：默认名体量不符同样拦——
    #    100~230MB 的半截此前会被当成"已存在"直接跳过）
    # 2026-12-02：路径配置项已从 GUI 移除，下载固定落默认模型（用户文件夹）
    $target = $DEFAULT_MODEL
    if (-not $MODEL_URL) {
      [System.Windows.Forms.MessageBox]::Show(
        ("当前版本未配置模型下载地址。`n`n请手动把 $DEFAULT_MODEL_NAME 放到：`n$RIME_USER"),
        "模型下载", [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
      return
    }
    if (Test-Path $target) {
      $len = (Get-Item $target).Length
      if ((Get-ModelState $target) -eq "suspect") {
        $isDef = [IO.Path]::GetFileName($target) -ieq $DEFAULT_MODEL_NAME
        $why = if ($isDef) { "体量不符（{0} MB，完整模型应为 {1} MB）" -f [Math]::Round($MODEL_EXPECTED_BYTES / 1e6) } else { "只有 {0} MB（疑似未下完或损坏）" }
        $ans = [System.Windows.Forms.MessageBox]::Show(
          ("目标路径已有模型文件但" + $why + "：`n{1}`n`n删除它并重新下载？" -f [Math]::Round($len / 1e6), $target),
          "模型文件可疑", [System.Windows.Forms.MessageBoxButtons]::YesNo,
          [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
          $lblParamStatus.Text = "已取消下载（保留现有文件）"
          $lblParamStatus.ForeColor = $colInfo
          return
        }
      }
    }
    Start-Work "download-model" "" $DEFAULT_MODEL
  })
  $btnStrip.Add_Click({
    $item = Get-SelectedSchema
    if (-not $item) {
      [System.Windows.Forms.MessageBox]::Show("请先选择方案文件", "提示") | Out-Null
      return
    }
    if ($item.shared) {
      # 预装方案（程序文件夹）根本没接入过 LLM，剥离无意义也不该动它
      $lblScheStatus.Text = "[提示] $($item.name) 是程序文件夹预装方案（未被修改过）——无可剥离；若要改它请点『保存并生效』（会复制到用户文件夹）"
      $lblScheStatus.ForeColor = $colErr
      return
    }
    Start-Work "schema-remove" $item.name ""
  })
  $btnParamSave.Add_Click({ Save-ParamsFromUi })
  $btnClose.Add_Click({ $form.Close() })
  # A5（2026-11-21）：下载进行中关窗 → 先确认（此前直接关窗杀 curl，用户无感知，
  # 可能以为下载在后台继续）。分片保留可续传，确认弹框里说明。
  $form.Add_FormClosing({
    param($s, $e)
    if ($script:DlInProgress) {
      $mbDone = 0
      $tmp = if ($script:DlTarget) { $script:DlTarget + ".download" } else { "" }
      if ($tmp -and (Test-Path $tmp)) { $mbDone = [Math]::Round((Get-Item $tmp).Length / 1e6) }
      $ans = [System.Windows.Forms.MessageBox]::Show(
        ("模型下载进行中（已下 $mbDone MB，分片保留可续传）。`n关闭将中止下载，确定关闭？"),
        "下载进行中", [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
      if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true }
    }
  })
  # 切方案 = 切配置（配置节在方案里）；重扫列表时的恢复选择被抑制。
  # ④ 有未保存改动时先问（否则切换会把界面改动静默丢掉）；选"否"把下拉拨回去
  $cmbSchema.Add_SelectedIndexChanged({
    if ($script:SuppressRead) { return }
    if (Test-UiDirty) {
      $ans = [System.Windows.Forms.MessageBox]::Show(
        "当前方案有未保存的改动。`n`n切换方案会丢弃这些改动，继续吗？",
        "未保存的改动", [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
      if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
        $script:SuppressRead = $true
        try {
          if ($script:LoadedDisplay -and $cmbSchema.Items.Contains($script:LoadedDisplay)) {
            $cmbSchema.SelectedItem = $script:LoadedDisplay
          }
        } finally { $script:SuppressRead = $false }
        $lblParamStatus.Text = "已取消切换（保留未保存的改动）"
        $lblParamStatus.ForeColor = $colInfo
        return
      }
    }
    Read-ParamsToUi
  })

  # ── 统一 DPI 缩放（必须在全部控件建好之后、显示之前）────────────────────
  # ① 字体先按 k 放大（子控件未显式设字体时继承 → 文字与单行 TextBox 高度一起变大；
  #    实测 $form.Scale 不动字体，所以这步不能省）
  # ② 再 Scale(k,k)：把写死的坐标/尺寸/分组框/ClientSize 全部等比放大
  #    （MeasureText 量出来的宽度是设计值，随后一并被缩放 → 与放大后的文字仍然吻合）
  # 96 DPI（k=1）下整段跳过 → 与本次改动前逐像素一致。
  if ([Math]::Abs($script:DpiK - 1.0) -gt 0.001) {
    $k = [single]$script:DpiK
    $form.Font = New-Object System.Drawing.Font($form.Font.FontFamily, [single]($form.Font.Size * $k))
    $form.Scale((New-Object System.Drawing.SizeF($k, $k)))
    # 页脚小字与「?」徽标是显式设过字体的，跟着一起放大（表单字体已放大 → 按它算）
    $lblFooter.Font = New-Object System.Drawing.Font($form.Font.FontFamily, [float]($form.Font.Size - 0.75 * $k))
  }

  $form.Add_Shown({
    Refresh-Ui
    Read-ParamsToUi
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
               ).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
      $lblParamStatus.Text = "[警告] 未以管理员运行，请用 install_plugin.bat 启动"
      $lblParamStatus.ForeColor = $colErr
    }
  })

  try {
    [void]$form.ShowDialog()
  } catch {
    # GUI 顶层异常：写错误日志 + 弹一次框（正常流程不会有）
    $logPath = Write-ErrLog "GUI 未捕获异常" ($_.Exception.ToString() + "`n" + ($_.ScriptStackTrace))
    [System.Windows.Forms.MessageBox]::Show(("安装器出错：`n" + $_.Exception.Message + "`n`n详细日志：`n" + $logPath),
      "出错", [System.Windows.Forms.MessageBoxButtons]::OK,
      [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    throw
  } finally {
    if ($script:WorkProc -and -not $script:WorkProc.HasExited) {
      try { $script:WorkProc.Kill() } catch { }
    }
    # 关窗时结束线程数实测子进程（它自己不带子进程，直接杀即可；结果文件保留，
    # 下次点『实测线程数』重跑）——与下面 curl 的处理同理
    try { Stop-Bench } catch { }
    # ② 关窗时把 curl 一并结束：下载动作的 curl 是"子进程的孙进程"，
    #    只杀包装 pwsh 会留下一个仍在写分片的孤儿（重开再点会变成两个写入者）。
    #    分片本身保留 → 下次点『下载模型』照样断点续传。
    #    A5（2026-11-21）：目标按点击时快照杀——下载中改过路径框也杀得掉。
    try {
      $dlTarget = $script:DlTarget
      if (-not $dlTarget -and $cmbModel) { $dlTarget = $cmbModel.Text.Trim() }
      if (-not $dlTarget) { $dlTarget = $DEFAULT_MODEL }
      Stop-StaleDownloader ($dlTarget + ".download") $null | Out-Null
    } catch { }
  }
}

Invoke-Installer -CliAction $CliAction -SchemaName $SchemaName -ModelPath $ModelPath
