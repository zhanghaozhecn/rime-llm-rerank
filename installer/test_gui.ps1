# test_gui.ps1 — 插件版安装器 GUI/CLI 自动化测试（沙箱隔离）
#
# 隔离：$env:APPDATA 重定向到沙箱目录，GUI/CLI 子进程继承——所有 schema
# 读写物理落在沙箱，杜绝误伤活配置（2026-09-29 源码版 GUI 测试事故同款
# 教训：无隔离 + 下拉默认第一项 = 打在活方案上）。
# 测试钩子（install_plugin.ps1 内置）：
#   LLM_INSTALLER_NO_REDEPLOY=1  跳过重新部署（沙箱内无小狼毫可部署）
#   RIME_LLM_FAKE_CORES=N        伪装逻辑核数（bench_threads.exe 与 GUI 同读；
#                                本机没法真的变成 4 核，「不足 5 线程不实测」
#                                这条分支只能靠它验证。G13 全程设为 3）
# 用 pwsh 7 运行：pwsh -File test_gui.ps1
$ErrorActionPreference = "Stop"
# CLI 子进程的 stdout 是 UTF-8（install_plugin.ps1 里显式设了 OutputEncoding），
# 而父进程默认按控制台代码页（本机 GBK）解码 → 断言中文必然全变乱码。
# 统一按 UTF-8 解码才能断言中文（纯 ASCII 断言不受影响）。
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
$entry = Join-Path $PSScriptRoot "install_plugin.ps1"
$sandbox = Join-Path $env:TEMP ("llminst_sandbox_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
$rime = Join-Path $sandbox "Rime"
$test = Join-Path $rime "zz_test_gui.schema.yaml"
$psExe = (Get-Process -Id $PID).Path
$script:fail = 0
function Assert([string]$name, [bool]$cond) {
  if ($cond) { Write-Host ("  [PASS] " + $name) }
  else { $script:fail++; Write-Host ("  [FAIL] " + $name) }
}
function Show-File {
  Get-Content $test -Encoding UTF8 | ForEach-Object -Begin { $i = 1 } -Process { Write-Host ("    {0}: {1}" -f $i, $_); $i++ }
}
function Run-Cli([string]$action) {
  & $psExe -NoProfile -ExecutionPolicy Bypass -File $entry -CliAction $action -SchemaName "zz_test_gui.schema.yaml" 2>$null
}

$realAppData = $env:APPDATA               # 真实用户目录（bench 用真模型；仅读）
$env:APPDATA = $sandbox                    # 全部子进程继承 → 读写全落沙箱
$env:LLM_INSTALLER_NO_REDEPLOY = "1"
# 用户目录也要钉在沙箱：GUI 现在优先注册表 RimeUserDir（真实机器上指向真目录），
# 该覆盖变量优先级最高，保证测试读写全落沙箱
$env:RIME_LLM_USER_DIR = Join-Path $sandbox "Rime"
# N-gram 组句资产（2026-11-24）：沙箱准备不了 391MB 真资产 → 用 GUI 内置
# 测试钩子 LLM_INSTALLER_FAKE_NGRAM_FILE（内容 "ok" = 资产齐；其它非空 =
# 缺失原因原文，每次调用现读文件 → 测试可中途改写）。G4c/G4d 用它验证
# 保存时的"缺资产提示"分支（勾选事件的 managed 回调跨进程 BM_CLICK 不触发，
# 与 S/T 同族怪癖，故只测保存路径）。
$env:LLM_INSTALLER_FAKE_NGRAM_FILE = Join-Path $sandbox "ngram_fake.txt"
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
Set-Content -LiteralPath $env:LLM_INSTALLER_FAKE_NGRAM_FILE -Value "ok" -Encoding ascii
# 线程数实测：GUI 相位全程伪装成 3 逻辑核（<5 → 不实测、直接取最大线程数）；
# 真机路径（≥5 核）另走 G13b 的 CLI 子进程（环境变量可按用例切换）
$env:RIME_LLM_FAKE_CORES = "3"
try {
  New-Item -ItemType Directory -Path $rime -Force | Out-Null

  # ══ CLI 相位：schema-add 参数保留 / 剥离 ══════════════════
  Write-Host "== C1: 干净方案 schema-add（全键生效行 + 默认值）=="
  @'
schema:
  schema_id: zz_test
engine:
  processors:
    - ascii_composer
  filters:
    - simplifier
    - uniquifier
'@ | Out-File -FilePath $test -Encoding ascii
  Run-Cli "schema-add" | Out-Null
  $f = Get-Content $test -Encoding UTF8
  Assert "llm_rerank 节恰 1" ((($f | Where-Object { $_ -match '^llm_rerank:' }).Count) -eq 1)
  Assert "组件行已插" ((($f | Select-String "lua_processor@\*llm_processor").Count) -eq 1 -and
                      (($f | Select-String "lua_filter@\*llm_filter").Count) -eq 1)
  Assert "enabled: true" (($f | Where-Object { $_ -match '^\s+enabled: true\s*$' }).Count -eq 1)
  Assert "模板无 com_context（配置项已删）" (($f | Where-Object { $_ -match 'com_context' }).Count -eq 0)
  Assert "无 freq_beta（标定产物退出配置面 2026-11-05）" (($f | Where-Object { $_ -match 'freq_beta' }).Count -eq 0)
  Assert "sentence_mode: false（默认关闭，2026-11-22 取代 two_code_sentence）" (($f | Where-Object { $_ -match '^\s+sentence_mode: false\s*$' }).Count -eq 1)
  Assert "无 prefix_confirm 行（2026-11-24 并入 ngram_group）" (($f | Where-Object { $_ -match 'prefix_confirm' }).Count -eq 0)
  Assert "无 expected_length_weight（elw 退役 2026-11-07）" (($f | Where-Object { $_ -match 'expected_length_weight' }).Count -eq 0)
  Assert "code_pattern: '.{4}'（默认）" (($f | Where-Object { $_ -match "^\s+code_pattern: '\.\{4\}'" }).Count -eq 1)

  Write-Host "== C2: 自定义参数 + model_path 后重跑 schema-add（逐键保留）=="
  @'
schema:
  schema_id: zz_test
engine:
  processors:
    - lua_processor@*llm_processor
    - ascii_composer
  filters:
    - simplifier
    - uniquifier
    - lua_filter@*llm_filter

llm_rerank:
  enabled: true
  com_context: false
  min_code_len: 3
  max_code_len: 0 # 0=不限制（旧键，应被剥除）
  min_tokens: 2
  code_pattern: '[abcde]{4}'
  max_tokens: 12
  ce_budget: 5
  cpu_cores: 6
  freq_beta: 2.25
  expected_length_weight: 0.35
  two_code_sentence: true
  debug_fusion: true
  model_path: "d:/gguf_models/zz_test.gguf"
'@ | Out-File -FilePath $test -Encoding ascii
  Run-Cli "schema-add" | Out-Null
  $f = Get-Content $test -Encoding UTF8
  Assert "残留 freq_beta 行已剥（标定产物退出配置面）" (($f | Where-Object { $_ -match 'freq_beta' }).Count -eq 0)
  Assert "残留 expected_length_weight 行已剥（elw 退役）" (($f | Where-Object { $_ -match 'expected_length_weight' }).Count -eq 0)
  Assert "sentence_mode: true（旧键 two_code_sentence 迁移，2026-11-22）" (($f | Where-Object { $_ -match '^\s+sentence_mode: true\s*$' }).Count -eq 1)
  Assert "旧键 two_code_sentence 已剥（整句模式改名）" (($f | Where-Object { $_ -match 'two_code_sentence' }).Count -eq 0)
  Assert "max_tokens 保留 12" (($f | Where-Object { $_ -match '^\s+max_tokens: 12\s*$' }).Count -eq 1)
  Assert "code_pattern 锁定 .{2,}（整句模式 on 迁移，2026-11-22）" (($f | Where-Object { $_ -match "^\s+code_pattern: '\.\{2,\}'\s*$" }).Count -eq 1)
  Assert "残留 min_tokens 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'min_tokens' }).Count -eq 0)
  Assert "残留 min_code_len 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'min_code_len' }).Count -eq 0)
  Assert "残留 max_code_len 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'max_code_len' }).Count -eq 0)
  Assert "cpu_cores 保留 6" (($f | Where-Object { $_ -match '^\s+cpu_cores: 6\s*$' }).Count -eq 1)
  Assert "残留 com_context 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'com_context' }).Count -eq 0)
  Assert "debug_fusion 保留 true" (($f | Where-Object { $_ -match '^\s+debug_fusion: true\s*$' }).Count -eq 1)
  Assert "无 prefix_confirm 行（旧键退役、重建节剥除）" (($f | Where-Object { $_ -match 'prefix_confirm' }).Count -eq 0)
  Assert "model_path 保留" (($f | Where-Object { $_ -match '^\s+model_path: d:/gguf_models/zz_test\.gguf\s*$' }).Count -eq 1)
  Assert "llm_rerank 节仍恰 1" ((($f | Where-Object { $_ -match '^llm_rerank:' }).Count) -eq 1)
  Assert "组件行仍恰各 1" ((($f | Select-String "lua_processor@\*llm_processor").Count) -eq 1 -and
                          (($f | Select-String "lua_filter@\*llm_filter").Count) -eq 1)

  Write-Host "== C3: schema-remove 剥净 =="
  Run-Cli "schema-remove" | Out-Null
  $f = Get-Content $test -Encoding UTF8
  Assert "llm_rerank 节已删" ((($f | Where-Object { $_ -match '^llm_rerank:' }).Count) -eq 0)
  Assert "组件行已删" ((($f | Select-String "lua_processor@|lua_filter@").Count) -eq 0)

  # ══ GUI 相位：参数配置页 ═══════════════════════════════
  Write-Host "== GUI 启动（沙箱 APPDATA）=="
  
  $proc = Start-Process -FilePath $psExe -ArgumentList @("-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$entry`"") -PassThru
  $hw = [IntPtr]::Zero
  for ($t = 0; $t -lt 24; $t++) {
    Start-Sleep -Milliseconds 500
    $proc.Refresh()
    if ($proc.HasExited) { break }
    if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { $hw = $proc.MainWindowHandle; break }
  }
  if ($hw -eq [IntPtr]::Zero) { throw "GUI 窗口未出现（脚本解析失败或崩溃）" }
  Start-Sleep -Seconds 2

  Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Collections.Generic;
public class W {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, ref int pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L; public int T; public int R; public int B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll", EntryPoint="SendMessageW")] public static extern IntPtr SendMsg(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll", EntryPoint="PostMessageW")] public static extern bool PostMsg(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll", EntryPoint="SendMessageW", CharSet=CharSet.Unicode)] public static extern IntPtr SendMsgBuf(IntPtr h, uint m, IntPtr w, [Out][MarshalAs(UnmanagedType.LPWStr)] StringBuilder s);
  [DllImport("user32.dll", EntryPoint="SendMessageW", CharSet=CharSet.Unicode)] public static extern IntPtr SendMsgStr(IntPtr h, uint m, IntPtr w, [MarshalAs(UnmanagedType.LPWStr)] string s);
  static List<IntPtr> found;
  static bool Cb(IntPtr h, IntPtr l) { found.Add(h); return true; }
  public static List<IntPtr> Children(IntPtr p) { found = new List<IntPtr>(); EnumChildWindows(p, Cb, IntPtr.Zero); return new List<IntPtr>(found); }
  // GUI 进程的模态框（WinForms MessageBox 也是 #32770）
  public static IntPtr FindDialog(int pid) {
    IntPtr hit = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      int p = 0; GetWindowThreadProcessId(h, ref p);
      if (p != pid) return true;
      var sb = new StringBuilder(64);
      GetClassName(h, sb, 64);
      if (sb.ToString() == "#32770") { hit = h; return false; }
      return true;
    }, IntPtr.Zero);
    return hit;
  }
}
"@

  function Get-WText([IntPtr]$h) {
    $len = [int][W]::SendMsg($h, 0x000E, [IntPtr]::Zero, [IntPtr]::Zero)
    if ($len -le 0) { return "" }
    $sb = New-Object System.Text.StringBuilder ($len + 2)
    [void][W]::SendMsgBuf($h, 0x000D, [IntPtr]($len + 1), $sb)
    return $sb.ToString()
  }
  function Get-Ctls {
    $list = @()
    foreach ($h in [W]::Children($hw)) {
      $cn = New-Object System.Text.StringBuilder 256
      [void][W]::GetClassName($h, $cn, 256)
      $r = New-Object "W+RECT"
      [void][W]::GetWindowRect($h, [ref]$r)
      $list += [pscustomobject]@{
        h = $h; cls = $cn.ToString(); text = (Get-WText $h)
        vis = [W]::IsWindowVisible($h)
        parent = [W]::GetParent($h)
        x = $r.L; y = $r.T; w = ($r.R - $r.L); hh = ($r.B - $r.T)
      }
    }
    return $list
  }
  function Find-Button([string]$text) {
    (Get-Ctls | Where-Object { $_.vis -and $_.cls -match "BUTTON" -and $_.text -eq $text } | Select-Object -First 1).h
  }
  # 控件是否存在（按文本；跨进程 $null 与 [IntPtr]::Zero 不可比，故用计数判据）
  function Has-Text([string]$text) {
    @(Get-Ctls | Where-Object { $_.text -eq $text }).Count -gt 0
  }
  # ComboBox 列表项（跨进程：CB_GETCOUNT + CB_GETLBTEXT）
  function Find-Combo {
    (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -First 1).h
  }
  function Combo-Items([IntPtr]$h) {
    $n = [int][W]::SendMsg($h, 0x0146, [IntPtr]::Zero, [IntPtr]::Zero)
    $out = @()
    for ($i = 0; $i -lt $n; $i++) {
      $len = [int][W]::SendMsg($h, 0x0149, [IntPtr]$i, [IntPtr]::Zero)
      if ($len -le 0) { continue }
      $sb = New-Object System.Text.StringBuilder ($len + 2)
      [void][W]::SendMsgBuf($h, 0x0148, [IntPtr]$i, $sb)
      $out += $sb.ToString()
    }
    return $out
  }
  # 原生下拉框的键盘选择由控件自身处理并向父窗口发 CBN_SELCHANGE（WinForms 据此更新
  # 托管 SelectedIndex）——故无需跨进程 SetFocus，直接投 VK_END 选最后一项即可
  function Combo-SelectLast([IntPtr]$h) {
    [void][W]::SendMsg($h, 0x0100, [IntPtr]0x23, [IntPtr]::Zero)   # WM_KEYDOWN VK_END
    [void][W]::SendMsg($h, 0x0101, [IntPtr]0x23, [IntPtr]::Zero)   # WM_KEYUP
    Start-Sleep -Milliseconds 700
  }
  function Find-Check([string]$needle) {
    (Get-Ctls | Where-Object { $_.vis -and $_.cls -match "BUTTON" -and $_.text -like ("*" + $needle + "*") } | Select-Object -First 1).h
  }
  # 按钮类控件是否可见（按文本；用于「前缀自动确认」只在整句模式显示的断言）
  function Check-Visible([string]$needle) {
    $c = Get-Ctls | Where-Object { $_.cls -match "BUTTON" -and $_.text -like ("*" + $needle + "*") } | Select-Object -First 1
    if (-not $c) { return $false }
    return [bool]$c.vis
  }
  function Click-Btn([IntPtr]$h) {
    [void][W]::PostMsg($h, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)   # BM_CLICK(Post!)
    Start-Sleep -Milliseconds 600
  }
  function Check-State([IntPtr]$h) { [int][W]::SendMsg($h, 0x00F0, [IntPtr]::Zero, [IntPtr]::Zero) }  # BM_GETCHECK
  function Set-Check([IntPtr]$h, [int]$v) { [void][W]::SendMsg($h, 0x00F1, [IntPtr]$v, [IntPtr]::Zero) }  # BM_SETCHECK
  function Any-Text([string]$needle) {
    $t = (Get-Ctls | Where-Object { $_.vis } | ForEach-Object { $_.text }) -join "`n"
    return $t.Contains($needle)
  }
  # 单页界面（2026-09-30 定案）参数框 = 三个参数分组框里的 EDIT。
  # 判据：EDIT 的**直接父窗口文本** ∈ {触发条件, 推理规模}
  #   （2026-11-22 起「候选排序融合」组取消、整句模式移入触发条件）
  #   —— 天然排除「模型路径」下拉框内嵌的 EDIT（其父是 ComboBox）。
  # 跨进程读控件文本必须走 WM_GETTEXT（GetWindowText 对无 caption 的子控件
  #   返回空串；见顶层 AGENTS 关键坑 10）。
  function Get-ParamEdits {
    @(Get-Ctls | Where-Object {
        if ($_.cls -notmatch '\.Edit\.') { return $false }
        if ($_.parent -eq [IntPtr]::Zero) { return $false }
        $ptxt = Get-WText $_.parent
        return (@('触发条件', '推理规模') -contains $ptxt)
      } | Sort-Object y, x)
  }
  function Set-Edit($e, [string]$v) { [void][W]::SendMsgStr($e.h, 0x000C, [IntPtr]::Zero, $v) }  # WM_SETTEXT
  # 找 GUI 进程（不是测试进程！）的模态确认框并点掉指定按钮。
  # 关键：**必须 Post 不能 Send**——切方案的处理里会弹模态框，SendMessage 会把测试线程
  # 和 GUI 线程一起卡在框上，后面的点按钮代码永远执行不到（2026-10-01 实测卡死）。
  function Dismiss-Prompt([string]$ButtonText) {
    $gpid = 0
    [void][W]::GetWindowThreadProcessId($hw, [ref]$gpid)
    $dlg = [IntPtr]::Zero
    for ($i = 0; $i -lt 25; $i++) {
      $dlg = [W]::FindDialog([int]$gpid)
      if ($dlg -ne [IntPtr]::Zero) { break }
      Start-Sleep -Milliseconds 200
    }
    if ($dlg -eq [IntPtr]::Zero) { return $false }   # 没弹框 = 界面干净，正常
    foreach ($h in [W]::Children($dlg)) {
      if ((Get-WText $h) -eq $ButtonText) {
        [void][W]::PostMsg($h, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)   # BM_CLICK(Post!)
        Start-Sleep -Milliseconds 400
        return $true
      }
    }
    $id = if ($ButtonText -eq "是") { 6 } else { 7 }
    [void][W]::SendMsg($dlg, 0x0111, [IntPtr]$id, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 400
    return $true
  }
  # 重读参数：刷新按钮已删（2026-10-01）→ 用"切走再切回"触发真实的选择变更（会重读该方案）。
  # 界面有未保存改动时切方案会弹"未保存的改动"确认框 → 默认答"是"（丢弃并切），-Answer "否" 走取消分支。
  function Combo-Key([IntPtr]$h, [int]$vk, [string]$Answer = "是") {
    [void][W]::PostMsg($h, 0x0100, [IntPtr]$vk, [IntPtr]::Zero)   # WM_KEYDOWN(Post!)
    [void][W]::PostMsg($h, 0x0101, [IntPtr]$vk, [IntPtr]::Zero)   # WM_KEYUP
    if ($Answer) { [void](Dismiss-Prompt $Answer) }
    Start-Sleep -Milliseconds 600
  }
  # 展开/收起下拉：触发 GUI 的重扫（外部新增/删除方案后清死项，与"刷新"按钮等价的用户动作）
  function Rescan-Schemas {
    [void][W]::SendMsg($cmb, 0x014F, [IntPtr]1, [IntPtr]::Zero)   # CB_SHOWDROPDOWN 展开
    Start-Sleep -Milliseconds 700
    [void][W]::SendMsg($cmb, 0x014F, [IntPtr]0, [IntPtr]::Zero)   # 收起
    Start-Sleep -Milliseconds 400
  }
  function Reload-Params([string]$Answer = "是") {
    Combo-Key $cmb 0x23 $Answer   # VK_END → 最后一项（程序文件夹预装方案）
    Combo-Key $cmb 0x24 $Answer   # VK_HOME → 第一项（沙箱用户方案）
  }

  Write-Host "== G1: 未接入方案读参数（默认值）=="
  Assert "状态含 未接入" (Any-Text "未接入")
  # G0（2026-09-30 用户定案）：参数说明**不再直出**界面——一个配置项一行，
  # 行末「?」徽标（Text="?"，悬停弹 ToolTip）。
  $labels = @(Get-Ctls | Where-Object { $_.cls -match '\.Static\.' } | ForEach-Object { $_.text })
  $labelAll = $labels -join "`n"
  Assert "界面无直出说明（无 正则（全串匹配））" (-not $labelAll.Contains("正则（全串匹配）"))
  Assert "界面无直出说明（无 0 = 关闭）" (-not $labelAll.Contains("0 = 关闭"))
  Assert "界面无直出说明（无 一般不用改）" (-not $labelAll.Contains("一般不用改"))
  Assert "「?」徽标 ≥ 6 个" ((@($labels | Where-Object { $_ -eq "?" }).Count) -ge 6)
  # 单页化 + 去日志 + 按钮归位（2026-09-30 用户定案）
  Assert "无日志框（无大号多行 EDIT）" (@(Get-Ctls | Where-Object { $_.cls -match '\.Edit\.' -and $_.w -gt 400 -and $_.hh -gt 100 }).Count -eq 0)
  Assert "「接入 LLM」已并入保存（按钮已移除）" (-not (Has-Text "接入 LLM"))
  Assert "「刷新」已移除（打开下拉即重扫）" (-not (Has-Text "刷新"))
  Assert "「剥离」仍在" ((Find-Button "剥离") -ne [IntPtr]::Zero)
  Assert "「复制文件」在页" ((Find-Button "复制文件") -ne [IntPtr]::Zero)
  Assert "「下载模型」在页" ((Find-Button "下载模型") -ne [IntPtr]::Zero)
  # 2026-10-01 定案：剥离并到「保存并生效」右侧；下载模型归总控模型路径行（两版一致）
  $bSave = Find-Button "保存并生效"; $bStrip2 = Find-Button "剥离"; $bDl = Find-Button "下载模型"
  $rSave = (Get-Ctls | Where-Object { $_.h -eq $bSave })[0]
  $rStrip = (Get-Ctls | Where-Object { $_.h -eq $bStrip2 })[0]
  $rDl    = (Get-Ctls | Where-Object { $_.h -eq $bDl })[0]
  $rModel = (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -Last 1)
  Assert "剥离在保存右侧且同排" (($rStrip.x -gt $rSave.x + $rSave.w - 4) -and ([Math]::Abs($rStrip.y - $rSave.y) -le 4))
  Assert "下载模型与模型路径同排" (([Math]::Abs($rDl.y - $rModel.y) -le 8) -and ($rDl.x -gt $rModel.x))
  Assert "旧「方案配置加 LLM」已移除" (-not (Has-Text "方案配置加 LLM"))
  Assert "旧「方案配置去 LLM」已移除" (-not (Has-Text "方案配置去 LLM"))
  Assert "旧「读取参数」已移除" (-not (Has-Text "读取参数"))
  Assert "旧「导入…」已移除" (-not (Has-Text "导入…"))
  # 方案下拉 = 用户文件夹 + 程序文件夹（预装方案带「（程序）」后缀）
  $cmb = Find-Combo
  $items = Combo-Items $cmb
  Write-Host ("  方案下拉（{0} 项）: {1}" -f $items.Count, ($items -join ' | '))
  Assert "方案下拉含沙箱用户文件夹方案" (@($items | Where-Object { $_ -eq 'zz_test_gui.schema.yaml' }).Count -eq 1)
  $prog = @($items | Where-Object { $_ -like "*（程序）" })
  Assert ("程序文件夹预装方案已列出（实测 $($prog.Count) 个）") ($prog.Count -ge 1)
  $e = Get-ParamEdits
  Assert ("参数框数 = 4（实测 $($e.Count)：$(($e | ForEach-Object { $_.text }) -join '|')）") ($e.Count -eq 4)
  Assert "code_pattern = .{4}" ((Get-WText $e[0].h) -eq ".{4}")
  Assert "max_tokens = 20" ((Get-WText $e[1].h) -eq "20")
  Assert "ce_budget = 12" ((Get-WText $e[2].h) -eq "12")
  Assert "cpu_cores = 4" ((Get-WText $e[3].h) -eq "4")
  Assert "「用户词频权重」行已移除（β 退出配置面）" (-not (Has-Text "用户词频权重"))
  Assert "「预期词长权重」行已移除（elw 退役）" (-not (Has-Text "预期词长权重"))
  Assert "「整句模式」复选框已就位（不带英文键名）" (Has-Text "整句模式")
  Assert "「候选排序融合」组已取消（整句模式移入触发条件，2026-11-22）" (-not (Has-Text "候选排序融合"))
  # 复选框状态不在此断言：BM_GETCHECK 跨进程读不到 WinForms 主题复选框的
  # 内部态（渲染/保存均正确，2026-09-29 截图+落盘双验证）——复选框断言
  # 统一走 BM_CLICK 切换 + 保存落盘（G4 读入态保持 / G7 点击翻转）

  Write-Host "== G1b: A1 拦截——启用但模型缺失，保存弹确认；选『否』= 取消且文件未动 =="
  $beforeG1b = (Get-FileHash $test -Algorithm SHA1).Hash
  Click-Btn (Find-Button "保存并生效")
  Start-Sleep -Milliseconds 400
  $hitG1b = Dismiss-Prompt "否"
  Assert "模型缺失保存弹确认框（A1）" $hitG1b
  Assert "选否后取消保存（状态行）" (Any-Text "已取消保存")
  Assert "选否后方案文件未改动" ((Get-FileHash $test -Algorithm SHA1).Hash -eq $beforeG1b)

  Write-Host "== G2: 未接入方案点保存 → 自动接入（补组件行 + 写节；无节默认勾选启用）=="
  $before = (Get-Item $test).LastWriteTimeUtc
  $beforeText = Get-Content $test -Raw -Encoding UTF8
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # A1：启用但模型缺失 → 确认框，沙箱无模型 → 答"是"继续
  Start-Sleep -Milliseconds 900
  Assert "状态含 已接入并保存" (Any-Text "已接入并保存")
  $f2 = Get-Content $test -Encoding UTF8
  Assert "已插入 lua_processor 组件行" ((@($f2 | Where-Object { $_ -match 'lua_processor@\*llm_processor' })).Count -eq 1)
  Assert "已插入 lua_filter 组件行" ((@($f2 | Where-Object { $_ -match 'lua_filter@\*llm_filter' })).Count -eq 1)
  Assert "已写入 llm_rerank 节" ((@($f2 | Where-Object { $_ -match '^llm_rerank:' })).Count -eq 1)
  Assert "enabled: true（无节方案默认勾选启用）" ((@($f2 | Where-Object { $_ -match '^\s+enabled: true\s*$' })).Count -eq 1)
  Assert "文件确已改写" ((Get-Content $test -Raw -Encoding UTF8) -ne $beforeText)

  Write-Host "== G2b: 节在但组件行被删 → 保存自动补齐组件行 =="
  $cur = Get-Content $test -Raw -Encoding UTF8
  $stripped = ($cur -split "`r?`n" | Where-Object { $_ -notmatch 'lua_processor@\*llm_processor' }) -join "`r`n"
  Set-Content -Path $test -Value $stripped -Encoding ascii -NoNewline
  Reload-Params
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # A1 确认框（同 G2）
  Start-Sleep -Milliseconds 900
  $f2b = Get-Content $test -Encoding UTF8
  Assert "缺组件行时状态含 已接入并保存" (Any-Text "已接入并保存")
  Assert "lua_processor 组件行已补回" ((@($f2b | Where-Object { $_ -match 'lua_processor@\*llm_processor' })).Count -eq 1)
  Assert "lua_filter 组件行仍恰 1 行" ((@($f2b | Where-Object { $_ -match 'lua_filter@\*llm_filter' })).Count -eq 1)
  Assert "配置节未重复" ((@($f2b | Where-Object { $_ -match '^llm_rerank:' })).Count -eq 1)

  Write-Host "== G3: 已接入方案读参数（自定义值回填）=="
  @'
schema:
  schema_id: zz_test
engine:
  processors:
    - lua_processor@*llm_processor
    - ascii_composer
  filters:
    - simplifier
    - uniquifier
    - lua_filter@*llm_filter

llm_rerank:
  enabled: true
  com_context: false
  min_code_len: 3
  max_code_len: 0 # 0=不限制（旧键）
  min_tokens: 2
  code_pattern: '.{3,4}'
  max_tokens: 12
  ce_budget: 5
  cpu_cores: 6
  freq_beta: 2.25
  expected_length_weight: 0.35
  two_code_sentence: true
  debug_fusion: true
  model_path: "d:/gguf_models/zz_test.gguf"
'@ | Out-File -FilePath $test -Encoding ascii
  Reload-Params
  Assert "状态含 已加载" (Any-Text "已加载")
  Assert "code_pattern 锁定显示 .{2,}（整句模式 on，原 .{3,4} 被覆盖）" ((Get-WText $e[0].h) -eq ".{2,}")
  Assert "max_tokens = 12" ((Get-WText $e[1].h) -eq "12")
  Assert "cpu_cores = 6" ((Get-WText $e[3].h) -eq "6")

  Write-Host "== G3b: 打开下拉重扫方案列表（外部新增方案后无需手动刷新）=="
  $extra = Join-Path (Split-Path $test -Parent) "zz_extra.schema.yaml"
  @'
schema:
  schema_id: zz_extra
engine:
  filters:
    - uniquifier
'@ | Out-File -FilePath $extra -Encoding ascii
  [void][W]::SendMsg($cmb, 0x014F, [IntPtr]1, [IntPtr]::Zero)   # CB_SHOWDROPDOWN 展开
  Start-Sleep -Milliseconds 700
  [void][W]::SendMsg($cmb, 0x014F, [IntPtr]0, [IntPtr]::Zero)   # 收起
  Start-Sleep -Milliseconds 300
  $items2 = Combo-Items $cmb
  Assert "打开下拉后新方案已出现在列表" (@($items2 | Where-Object { $_ -eq 'zz_extra.schema.yaml' }).Count -eq 1)
  Assert "当前选择未被打乱（仍是沙箱方案）" ((Get-WText $cmb) -eq 'zz_test_gui.schema.yaml')
  Remove-Item $extra -Force

  Write-Host "== G3c: 界面无改动时打开下拉 → 重读当前文件（吸收外部编辑）=="
  (Get-Content $test -Raw -Encoding UTF8) -replace 'max_tokens: 12', 'max_tokens: 99' |
    Set-Content $test -Encoding ascii -NoNewline
  [void][W]::SendMsg($cmb, 0x014F, [IntPtr]1, [IntPtr]::Zero)
  Start-Sleep -Milliseconds 900
  [void][W]::SendMsg($cmb, 0x014F, [IntPtr]0, [IntPtr]::Zero)
  Assert "外部改动已被重读进界面（max_tokens = 99）" ((Get-WText $e[1].h) -eq "99")
  # 复原（后续相位断言 12 的语义）
  (Get-Content $test -Raw -Encoding UTF8) -replace 'max_tokens: 99', 'max_tokens: 12' |
    Set-Content $test -Encoding ascii -NoNewline

  Write-Host "== G3d: 界面有未保存改动时打开下拉 → 不覆盖用户输入 =="
  Set-Edit $e[1] "77"
  (Get-Content $test -Raw -Encoding UTF8) -replace 'max_tokens: 12', 'max_tokens: 55' |
    Set-Content $test -Encoding ascii -NoNewline
  [void][W]::SendMsg($cmb, 0x014F, [IntPtr]1, [IntPtr]::Zero)
  Start-Sleep -Milliseconds 900
  [void][W]::SendMsg($cmb, 0x014F, [IntPtr]0, [IntPtr]::Zero)
  Assert "未保存的界面输入未被冲掉（仍是 77）" ((Get-WText $e[1].h) -eq "77")
  Set-Edit $e[1] "12"     # 复原
  Read-Host 2>$null | Out-Null

  Write-Host "== G4: 保存（整句模式 on → code_pattern 锁定 .{2,}；复选框按读入态落盘；freq_beta 旧行被剥）=="
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # A1 确认框（同 G2）
  Assert "状态含 已保存（A2 部署反馈改版后措辞）" (Any-Text "已保存")
  $f = Get-Content $test -Encoding UTF8
  Assert "enabled: true（读入态保持）" (($f | Where-Object { $_ -match '^\s+enabled: true\s*$' }).Count -eq 1)
  Assert "debug_fusion: true（读入态保持）" (($f | Where-Object { $_ -match '^\s+debug_fusion: true\s*$' }).Count -eq 1)
  Assert "残留 com_context 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'com_context' }).Count -eq 0)
  Assert "残留 freq_beta 行已剥（标定产物退出配置面）" (($f | Where-Object { $_ -match 'freq_beta' }).Count -eq 0)
  Assert "残留 expected_length_weight 行已剥（elw 退役）" (($f | Where-Object { $_ -match 'expected_length_weight' }).Count -eq 0)
  Assert "sentence_mode: true（旧键读入态迁移落盘）" (($f | Where-Object { $_ -match '^\s+sentence_mode: true\s*$' }).Count -eq 1)
  Assert "旧键 two_code_sentence 已剥（整句模式改名）" (($f | Where-Object { $_ -match 'two_code_sentence' }).Count -eq 0)
  Assert "残留 min_tokens 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'min_tokens' }).Count -eq 0)
  Assert "残留 min_code_len 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'min_code_len' }).Count -eq 0)
  Assert "残留 max_code_len 行已剥（死键收敛）" (($f | Where-Object { $_ -match 'max_code_len' }).Count -eq 0)
  Assert "code_pattern 落盘锁定 .{2,}（整句模式 on）" (($f | Where-Object { $_ -match "^\s+code_pattern: '\.\{2,\}'\s*$" }).Count -eq 1)
  Assert "max_tokens 保留 12" (($f | Where-Object { $_ -match '^\s+max_tokens: 12\s*$' }).Count -eq 1)
  Assert "model_path 保留" (($f | Where-Object { $_ -match '^\s+model_path: d:/gguf_models/zz_test\.gguf\s*$' }).Count -eq 1)
  Assert "组件行未动" ((($f | Select-String "lua_processor@\*llm_processor").Count) -eq 1 -and
                      (($f | Select-String "lua_filter@\*llm_filter").Count) -eq 1)
  Assert "llm_rerank 节恰 1" ((($f | Where-Object { $_ -match '^llm_rerank:' }).Count) -eq 1)
  Assert "无 prefix_confirm 行（单开关，旧键不写）" (($f | Where-Object { $_ -match 'prefix_confirm' }).Count -eq 0)
  Assert "ngram_group: false（默认关闭，整句模式 on 但未勾选）" (($f | Where-Object { $_ -match '^\s+ngram_group: false\s*$' }).Count -eq 1)
  Assert "「N-gram 组句候选」可见（整句模式 on 才显示）" (Check-Visible "N-gram 组句候选")
  Show-File

  Write-Host "== G4b: 单开关口径（前缀自动确认并入 N-gram，旧键不再出现）=="
  $f = Get-Content $test -Encoding UTF8
  Assert "旧 prefix_confirm 键从未出现" (($f | Where-Object { $_ -match 'prefix_confirm' }).Count -eq 0)
  Assert "sentence_mode: true（未动保持）" (($f | Where-Object { $_ -match '^\s+sentence_mode: true\s*$' }).Count -eq 1)

  Write-Host "== G4c: N-gram 组句勾选 → 落盘 true + 缺资产保存提示（选是）=="
  $hNgram = Find-Check "N-gram 组句候选"
  [void][W]::SendMsg($hNgram, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)  # BM_CLICK 勾选（与 G4b 同款）
  Start-Sleep -Milliseconds 300
  Set-Content -LiteralPath $env:LLM_INSTALLER_FAKE_NGRAM_FILE `
               -Value "MISSING: C:\fake\llm_ngram\wanxiang-lts-zh-hans.gram" -Encoding ascii
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # 模型未就绪（沙箱无模型）
  [void](Dismiss-Prompt "是")   # N-gram 资产未就绪
  $f = Get-Content $test -Encoding UTF8
  Assert "ngram_group: true（缺资产确认后落盘）" (($f | Where-Object { $_ -match '^\s+ngram_group: true\s*$' }).Count -eq 1)

  Write-Host "== G4d: N-gram 缺资产保存选『否』→ 取消保存 =="
  $h1 = (Get-FileHash $test -Algorithm MD5).Hash
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # 模型未就绪
  [void](Dismiss-Prompt "否")   # N-gram 资产未就绪 → 取消
  Assert "状态含 已取消保存" (Any-Text "已取消保存")
  Assert "文件未改动" ((Get-FileHash $test -Algorithm MD5).Hash -eq $h1)
  Set-Content -LiteralPath $env:LLM_INSTALLER_FAKE_NGRAM_FILE -Value "ok" -Encoding ascii
  [void][W]::SendMsg($hNgram, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)  # 取消勾选（后续相位回到 false）
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # 模型未就绪
  $f = Get-Content $test -Encoding UTF8
  Assert "ngram_group: false（取消勾选后落盘）" (($f | Where-Object { $_ -match '^\s+ngram_group: false\s*$' }).Count -eq 1)

  Write-Host "== G5: 幂等重存（逐字节一致）=="
  $h1 = (Get-FileHash $test -Algorithm MD5).Hash
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # A1 确认框（同 G2）
  $h2 = (Get-FileHash $test -Algorithm MD5).Hash
  Assert "文件逐字节一致" ($h1 -eq $h2)

  Write-Host "== G6: 非法输入 ce_budget=abc → 拒绝保存 =="
  Set-Edit $e[2] "abc"
  Click-Btn (Find-Button "保存并生效")
  Assert "状态含 不是有效整数" (Any-Text "不是有效整数")
  Assert "文件未改动" ((Get-FileHash $test -Algorithm MD5).Hash -eq $h2)
  Set-Edit $e[2] "5"   # 恢复合法值

  Write-Host "== G7: 复选框 BM_CLICK 切换 + 保存落盘 =="
  [void][W]::SendMsg((Find-Check "启用 LLM 重排"), 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)  # true→false
  [void][W]::SendMsg((Find-Check "整句模式"), 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)  # true→false
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")
  $f = Get-Content $test -Encoding UTF8
  Assert "enabled: false（点击翻转）" (($f | Where-Object { $_ -match '^\s+enabled: false\s*$' }).Count -eq 1)
  Assert "sentence_mode: false（点击翻转）" (($f | Where-Object { $_ -match '^\s+sentence_mode: false\s*$' }).Count -eq 1)
  Assert "无 prefix_confirm 行（整句模式关也不写旧键）" (($f | Where-Object { $_ -match 'prefix_confirm' }).Count -eq 0)
  Assert "ngram_group: false（整句模式关 → 恒落 false）" (($f | Where-Object { $_ -match '^\s+ngram_group: false\s*$' }).Count -eq 1)
  # 取消勾选的"恢复原值"联动走 CheckedChanged——**跨进程 BM_CLICK 不触发
  # managed 事件**（与 WM_SETTEXT 不触发 TextChanged 同族怪癖；原生检查态
  # 已翻转、保存端 BM_GETCHECK 读到 false）→ 框文本残留锁定值 '.{2,}' 随
  # 保存落盘。真实用户鼠标点击必然触发事件恢复原值，此链产品可达、测试
  # 不可达（无 managed 注入手段），不断言。
  Assert "code_pattern = .{2,}（跨进程点击事件不触发，锁定残留随 off 落盘）" (($f | Where-Object { $_ -match "^\s+code_pattern: '\.\{2,\}'\s*$" }).Count -eq 1)
  Assert "debug_fusion: true（未动保持）" (($f | Where-Object { $_ -match '^\s+debug_fusion: true\s*$' }).Count -eq 1)
  Assert "freq_beta 仍不存在" (($f | Where-Object { $_ -match 'freq_beta' }).Count -eq 0)

  Write-Host "== G8: 重读回环（保存值回到界面）=="
  Reload-Params
  Assert "max_tokens 字段 = 12" ((Get-WText $e[1].h) -eq "12")
  Assert "code_pattern 字段 = .{2,}（off 读入 = 方案节值，见 G7 怪癖注）" ((Get-WText $e[0].h) -eq ".{2,}")
  Assert "「N-gram 组句候选」隐藏（读入 sentence_mode off）" (-not (Check-Visible "N-gram 组句候选"))

  Write-Host "== G9: 只在出错时写 install_error.log（GUI 程序目录）=="
  $logFile = Join-Path $PSScriptRoot "install_error.log"
  if (Test-Path $logFile) { Remove-Item $logFile -Force }
  Click-Btn (Find-Button "保存并生效")            # 正常保存
  Assert "正常保存不写错误日志" (-not (Test-Path $logFile))
  # 方案文件设为只读 → 保存必失败 → 状态行失败 + 写日志
  Set-ItemProperty -Path $test -Name IsReadOnly -Value $true
  Click-Btn (Find-Button "保存并生效")
  Start-Sleep -Milliseconds 600
  Assert "失败状态出现在状态行" (Any-Text "失败")
  Assert "错误日志已生成" (Test-Path $logFile)
  if (Test-Path $logFile) {
    $lg = Get-Content $logFile -Raw -Encoding UTF8
    Assert "日志含『保存参数失败』" ($lg -match "保存参数失败")
    Write-Host ("  日志首行: " + ($lg -split "`r?`n")[0])
  }
  Set-ItemProperty -Path $test -Name IsReadOnly -Value $false

  Write-Host "== G10: 程序文件夹预装方案可选中 + 保存即自动复制到用户文件夹并接入 =="
  $progName = @($prog | Select-Object -Last 1) -replace '（程序）$', ''
  $sharedDir = Join-Path (Get-ItemProperty 'HKLM:\SOFTWARE\Rime\Weasel' -Name WeaselRoot).WeaselRoot 'data'
  $sharedFile = Join-Path $sharedDir $progName
  $before = (Get-FileHash $sharedFile -Algorithm SHA256).Hash
  Combo-SelectLast $cmb
  $sel = (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -First 1).text
  Assert ("已选中预装方案（实测 '$sel'）") ($sel -like "*（程序）")
  Assert "选中预装方案时状态提示会先复制" (Any-Text "程序文件夹里的预装方案")
  Click-Btn (Find-Button "保存并生效")
  [void](Dismiss-Prompt "是")   # A1 确认框（预装方案无节默认勾选启用，沙箱无模型）
  $copiedFile = Join-Path (Join-Path $sandbox "Rime") $progName
  $ok = $false
  for ($t = 0; $t -lt 40 -and -not $ok; $t++) {
    Start-Sleep -Milliseconds 500
    if ((Test-Path $copiedFile) -and ((Get-Content $copiedFile -Raw -Encoding UTF8) -match 'llm_rerank:')) { $ok = $true }
  }
  Assert "预装方案已复制到用户文件夹并写入配置节" $ok
  if (Test-Path $copiedFile) {
    $cf = Get-Content $copiedFile -Encoding UTF8
    Assert "复制件含 lua_processor 组件行" (($cf | Where-Object { $_ -match 'lua_processor@\*llm_processor' }).Count -eq 1)
    Assert "复制件含 lua_filter 组件行" (($cf | Where-Object { $_ -match 'lua_filter@\*llm_filter' }).Count -eq 1)
    Assert "复制件 enabled: true" (($cf | Where-Object { $_ -match '^\s+enabled: true\s*$' }).Count -eq 1)
    Remove-Item $copiedFile -Force
  }
  Assert "程序文件夹原件未被改动" ((Get-FileHash $sharedFile -Algorithm SHA256).Hash -eq $before)
  # G10 留下的死项必须清掉：预装方案复制到用户文件夹后又删除，但下拉列表还列着
  # 它——不清的话 G12 的 HOME 切换会落在死项上（文件已删 = 按"未接入"处理 →
  # 默认勾选启用 + 模型缺失 → A1 确认框无人应答，模态卡死后续所有保存；
  # 2026-11-21 A1 上线后暴露的这个测试自身死角，旧套件靠"保存总是静默成功"掩盖）
  Rescan-Schemas

  Write-Host "== G12: 五处薄弱点修复的覆盖（默认路径 / 可疑文件 / 下载确认 / 相对路径 / 遗留 curl 接管）=="
  # ⑤ 默认模型路径跟着"用户目录"（沙箱由 RIME_LLM_USER_DIR 钉住；此前硬编码 %APPDATA%）。
  # 2026-11-21：zz_test 经 G3/G4 已带显式 model_path——先剥掉它，让"节无 model_path
  # → 框显示默认路径"分支真正走到（旧套件靠 G10 死项的"未接入默认值"意外覆盖，
  # 死项清掉后该断言会落到 zz_test 的显式路径上而假失败）
  (Get-Content $test -Raw -Encoding UTF8) -replace '(?m)^\s*model_path:[^\r\n]*\r?\n?', '' |
    Set-Content $test -Encoding ascii -NoNewline
  Rescan-Schemas
  $modelCmb = (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -Last 1)
  # 回到沙箱用户方案（G10 停在预装方案上）
  Combo-SelectLast $cmb
  Combo-Key $cmb 0x24 "是"
  Start-Sleep -Milliseconds 400
  $modelBox = (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -Last 1).text
  $expectDef = Join-Path (Join-Path $sandbox "Rime") "chime12l-q4km.gguf"
  Write-Host ("  模型路径框 = " + $modelBox)
  Assert ("默认模型路径 = 用户目录下的默认名（实测 '$modelBox'）") ($modelBox -eq $expectDef)
  # ③ 相对路径必须被拒绝（不落盘）
  $before12 = (Get-FileHash $test -Algorithm SHA1).Hash
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, "model.gguf")
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")
  Assert "相对路径保存被拒绝" (Any-Text "必须是绝对路径")
  Assert "被拒绝时方案文件未被改写" ((Get-FileHash $test -Algorithm SHA1).Hash -eq $before12)
  # ① 指向 2KB 的假模型 → 保存后状态行报"可疑"（不再谎报已就绪）
  $small = Join-Path (Join-Path $sandbox "Rime") "small.gguf"
  [IO.File]::WriteAllBytes($small, (New-Object byte[] 2048))
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, $small)
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")
  Assert "小文件显示为可疑" (Any-Text "模型可疑")
  # ①b 已存在但偏小时点下载 → 先弹确认；选"否"→ 取消且不启动下载
  $curlBefore = @(Get-Process curl -ErrorAction SilentlyContinue).Count
  Click-Btn (Find-Button "下载模型")
  [void](Dismiss-Prompt "否")
  Start-Sleep -Milliseconds 400
  Assert "取消下载提示出现在状态行" (Any-Text "已取消下载")
  Assert ("未启动新的 curl（实测 {0} 个）" -f @(Get-Process curl -ErrorAction SilentlyContinue).Count) (@(Get-Process curl -ErrorAction SilentlyContinue).Count -eq $curlBefore)
  Remove-Item $small -Force
  # 恢复默认路径并保存（界面干净化，后续动作不再弹确认）
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, $expectDef)
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")
  Assert "恢复默认路径后保存成功" (Any-Text "已保存")
  # ④ 切换方案时若有未保存改动：选"否"→ 保留改动；选"是"→ 丢弃并重读
  Rescan-Schemas   # 先清掉死项，保证"切走再切回"落回沙箱方案
  $e12 = Get-ParamEdits
  Set-Edit $e12[1] "77"
  Set-Content $test -Value ((Get-Content $test -Raw -Encoding UTF8) -replace 'max_tokens: \d+', 'max_tokens: 55') -Encoding ascii -NoNewline
  Reload-Params "否"
  Assert ("切换被取消后界面值保留（实测 '" + (Get-WText $e12[1].h) + "'）") ((Get-WText $e12[1].h) -eq "77")
  Assert "取消提示出现在状态行" (Any-Text "已取消切换")
  Reload-Params "是"
  $selNow = (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -First 1).text
  $vAfter = Get-WText $e12[1].h
  Write-Host ("  [诊断] 切换后：选中='$selNow' max_tokens='$vAfter'")
  # 只断言"未保存的 77 被丢弃"（落点是哪个方案取决于列表里是否还有死项，不构成行为承诺）；
  # "切回原方案后读回磁盘值"的严格版本在源码版套件 phase11(d) 里有同款覆盖
  Assert ("确认切换后未保存值被丢弃（实测 '$vAfter'）") ($vAfter -ne "77")

  # ══ G13：线程数实测（2026-10-01 用户定案：起点 4 / 终点 8；不足 5 线程不实测）══
  Write-Host "== G13: 『实测线程数』按钮 + 不足 5 线程直接取最大（GUI 全程假 3 核）=="
  $e13 = Get-ParamEdits
  $bBench = Find-Button "实测线程数"
  Assert "「实测线程数」按钮在页" ($bBench -ne [IntPtr]::Zero)
  $rBench = (Get-Ctls | Where-Object { $_.h -eq $bBench })[0]
  $rCores13 = (Get-Ctls | Where-Object { $_.h -eq $e13[3].h })[0]
  Assert "按钮在 CPU 线程数框右侧且同排" (($rBench.x -gt $rCores13.x + $rCores13.w) -and
                                        ([Math]::Abs($rBench.y - $rCores13.y) -le 6))
  # 行末「?」徽标列不被按钮压到（该行最近的徽标）
  $badge = @(Get-Ctls | Where-Object { $_.cls -match '\.Static\.' -and $_.text -eq "?" } |
             Sort-Object { [Math]::Abs($_.y - $rBench.y) } | Select-Object -First 1)
  if ($badge.Count) {
    Assert ("按钮右边界不越过「?」徽标列（按钮 $($rBench.x + $rBench.w) < 徽标 $($badge[0].x)）") `
      (($rBench.x + $rBench.w) -lt $badge[0].x)
  }
  Set-Edit $e13[3] "6"                    # 先填别的值，确认会被覆盖
  Click-Btn $bBench
  [void](Dismiss-Prompt "确定")           # 不足 5 线程 → 提示框（只有确定）
  Start-Sleep -Milliseconds 500
  Assert ("不足 5 线程：CPU 线程数被直接填成 3（实测 '" + (Get-WText $e13[3].h) + "'）") ((Get-WText $e13[3].h) -eq "3")
  Assert "状态行说明『不做实测』" (Any-Text "直接填入最大线程数")
  Set-Edit $e13[3] "4"                    # 复原（后续相位不依赖）

  Write-Host "== G13b: CLI bench（真机 ≥5 核路径 + 不足 5 核路径）=="
  $benchModel = Join-Path (Join-Path $realAppData "Rime") "chime12l-q4km.gguf"   # 真模型只读
  if (Test-Path $benchModel) {
    $env:RIME_LLM_FAKE_CORES = "5"       # 5 核 → 实测 4~5 两档（快）
    $o = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $entry -CliAction bench `
          -ModelPath $benchModel -BenchTrials 5 2>&1 | Out-String)
    Assert "CLI 实测输出含 [RESULT] reason=ok" ($o -match 'reason=ok')
    Assert "CLI 输出含 推荐 CPU 线程数" ($o -match '推荐 CPU 线程数')
    $rec13 = -1
    $m13 = [regex]::Match($o, 'rec=(\d+)')
    if ($m13.Success) { $rec13 = [int]$m13.Groups[1].Value }
    Assert ("推荐值落在 4..8（实测 $rec13）") ($rec13 -ge 4 -and $rec13 -le 8)
    Assert ("实测档位只扫 4 起（未出现 thr= 3）") (-not ($o -match 'thr=\s*3:'))
  } else {
    Write-Host "  （跳过真机路径：$benchModel 不存在）"
  }
  $env:RIME_LLM_FAKE_CORES = "3"
  $o3 = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $entry -CliAction bench 2>&1 | Out-String)
  Assert "CLI 不足 5 线程：直接推荐最大线程数 3" ($o3 -match '直接推荐最大线程数 3')
  Assert "CLI 不足 5 线程：不进实测（无 thr= 行）" (-not ($o3 -match 'thr='))
  Assert "CLI 不足 5 线程：无需模型文件" ($o3 -match '不做实测')

  # ② 遗留 curl 接管：起 CLI 下载 → 杀包装进程留下 curl → 再起一次 → 旧进程被接管
  #（走 CLI 而非 GUI：WinForms 组合框的托管 Text 与跨进程 WM_SETTEXT 不一定同步，
  #  而 CLI 与 GUI 用的是同一个 Download-ModelAction + Stop-StaleDownloader）
  if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    $dlT = Join-Path (Join-Path $sandbox "Rime") "dl_test.gguf"
    $tmpT = $dlT + ".download"
    $cliArgs = @("-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
                 "-File", $entry, "-CliAction", "download-model", "-ModelPath", $dlT)
    $pa = Start-Process -FilePath $psExe -ArgumentList $cliArgs -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 3
    $szA = if (Test-Path $tmpT) { (Get-Item $tmpT).Length } else { -1 }
    Assert ("下载已启动：分片出现（{0} 字节）" -f $szA) (Test-Path $tmpT)
    Assert "下载已启动：pid 文件出现" (Test-Path ($tmpT + ".pid"))
    $pidA = (Get-Content ($tmpT + ".pid") -ErrorAction SilentlyContinue | Select-Object -First 1)
    Stop-Process -Id $pa.Id -Force
    Start-Sleep -Seconds 1
    $nA = @(Get-Process curl -ErrorAction SilentlyContinue).Count
    Write-Host ("  [诊断] 遗留 curl PID=$pidA（curl 进程数 $nA）")
    Assert ("强杀包装进程后 curl 成为遗留（{0} 个）" -f $nA) ($nA -ge 1)
    $pb = Start-Process -FilePath $psExe -ArgumentList $cliArgs -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 3
    $pidB = (Get-Content ($tmpT + ".pid") -ErrorAction SilentlyContinue | Select-Object -First 1)
    Write-Host ("  [诊断] 接管后 pid = $pidB（旧 $pidA）")
    Assert ("接管后 pid 文件换成新进程（旧 $pidA → 新 $pidB）") ($pidB -and ("$pidB" -ne "$pidA"))
    Assert ("旧下载进程已结束（PID $pidA）") (-not (Get-Process -Id ([int]$pidA) -ErrorAction SilentlyContinue))
    Assert ("接管后只剩一个 curl（实测 {0} 个）" -f @(Get-Process curl -ErrorAction SilentlyContinue).Count) (@(Get-Process curl -ErrorAction SilentlyContinue).Count -eq 1)
    Get-Process curl -ErrorAction SilentlyContinue | Stop-Process -Force
    Stop-Process -Id $pb.Id -Force -ErrorAction SilentlyContinue
    Remove-Item ($dlT + "*") -Force -ErrorAction SilentlyContinue
  } else {
    Write-Host "  （跳过 ②：本机无 curl.exe）"
  }

  # ══ G14：下载完成自动回填默认路径（2026-11-17 用户反馈：下载后路径框是空的）══
  # 点『下载模型』时路径框为空 = 落默认路径——完成（含"已存在无需下载"）后框里
  # 应填回实际落点。为了不被 Read-ParamsToUi 的"节无 model_path → 显示默认"掩盖：
  # 先给方案节写入一个显式 model_path（指向别处的小文件），完成回调按节重读会
  # 把框填成那个路径——回填必须以本次实际落点为准把它覆盖成默认路径才算修好。
  # 用"已存在"分支秒回（预置**精确体量**假体在默认落点），不真下载。
  # A4（2026-11-21）：已存在跳过判据收紧为精确字节 386,751,840（与
  # install_plugin.ps1 的 $MODEL_EXPECTED_BYTES 同值）——此前预置 105MB 假体
  # 也能走"已存在"分支，正是这次修掉的半截误判
  Write-Host "== G14-pre: A4——默认名半截文件（105MB）点下载先确认（体量提示）=="
  # 体量提示从**确认框文本**断言：跨进程 WM_SETTEXT 不触发 WinForms TextChanged
  # （本套件 646 行注释的同款已知怪癖），状态行的模型可疑显示走不了这条路；
  # A4 的用户可见文案在确认框里逐字出现，通道可靠
  $fakeHalf = Join-Path (Join-Path $sandbox "Rime") "chime12l-q4km.gguf"
  $fsH = [IO.File]::Create($fakeHalf); [void]$fsH.SetLength(105MB); $fsH.Close()
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, "")   # 清空 = 默认路径
  Start-Sleep -Milliseconds 300
  $curlCntH = @(Get-Process curl -ErrorAction SilentlyContinue).Count
  Click-Btn (Find-Button "下载模型")
  $gpidH = 0
  [void][W]::GetWindowThreadProcessId($hw, [ref]$gpidH)
  $dlgH = [IntPtr]::Zero
  for ($tH = 0; $tH -lt 25; $tH++) {
    $dlgH = [W]::FindDialog([int]$gpidH)
    if ($dlgH -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 200
  }
  Assert "半截文件点下载弹确认框（A4）" ($dlgH -ne [IntPtr]::Zero)
  $dtxtH = (@([W]::Children($dlgH)) | ForEach-Object { Get-WText $_ }) -join "`n"
  Assert "确认框含体量提示（应为 397 MB）" $dtxtH.Contains("应为 397 MB")
  [void](Dismiss-Prompt "否")
  Assert "取消下载（保留现有文件）" (Any-Text "已取消下载")
  Assert ("取消后未启动 curl（实测 {0} 个）" -f @(Get-Process curl -ErrorAction SilentlyContinue).Count) `
    (@(Get-Process curl -ErrorAction SilentlyContinue).Count -eq $curlCntH)
  Remove-Item $fakeHalf -Force
  Write-Host "== G14: 下载完成自动回填默认路径（空框点下载 → 框 = 默认路径）=="
  $g14mp = Join-Path (Join-Path $sandbox "Rime") "g14_other.gguf"
  [IO.File]::WriteAllBytes($g14mp, (New-Object byte[] 2048))
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, $g14mp)
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")            # 方案节写入显式 model_path
  # 保存落在**当前选中**的方案上（G12④ 切换后落点不定，别假设是 $test）；
  # 下载完成前选中项不变 → "任一用户方案含 g14_other" 即前置成立
  Assert "G14 前置：显式 model_path 已存入选中方案" (@(Get-ChildItem (Join-Path $sandbox "Rime") -Filter *.schema.yaml |
    Where-Object { (Get-Content $_.FullName -Encoding UTF8 |
      Where-Object { $_ -match 'model_path:' -and $_ -match 'g14_other' }).Count -ge 1 }).Count -ge 1)
  $fakeFull = Join-Path (Join-Path $sandbox "Rime") "chime12l-q4km.gguf"
  $fs14 = [IO.File]::Create($fakeFull); [void]$fs14.SetLength(386751840); $fs14.Close()
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, "")   # 清空路径框 = 用户场景
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "下载模型")               # 落默认路径；已存在 → 秒完成
  $g14ok = $false
  for ($t14 = 0; $t14 -lt 30; $t14++) {
    Start-Sleep -Milliseconds 500
    if (Any-Text "模型下载完成") { $g14ok = $true; break }
  }
  Assert "已存在分支快速完成（状态行『模型下载完成』）" $g14ok
  $g14box = (Get-Ctls | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -Last 1).text
  Assert ("模型路径框已回填默认路径（实测 '$g14box'）") ($g14box -eq $expectDef)
  Assert "模型状态显示已就绪" (Any-Text "模型已就绪")
  Remove-Item $fakeFull, $g14mp -Force
  [void][W]::SendMsgStr($modelCmb.h, 0x000C, [IntPtr]::Zero, $expectDef)   # 收尾复原
  Start-Sleep -Milliseconds 300
  Click-Btn (Find-Button "保存并生效")

  # ══ G13c：真机实测路径（≥5 核 + 真模型 → 弹框给表+推荐值 → 采用回填）══
  # 套件前段全程假 3 核（只覆盖"不实测"分支），这里重开一个假 5 核的 GUI，
  # 把「起子进程 → 读结果文件 → 解析 [RESULT] → 弹框 → 回填」整条链路跑通。
  # 依赖本机模型（不存在则跳过）——套件是本机维护用，不发布。
  Write-Host "== G13c: 真机实测路径（假 5 核 + 真模型，约 20 秒）=="
  $benchModel2 = Join-Path (Join-Path $realAppData "Rime") "chime12l-q4km.gguf"  # 真模型只读
  if (-not (Test-Path $benchModel2)) {
    Write-Host "  （跳过：$benchModel2 不存在）"
  } else {
    Get-Process pwsh, powershell -ErrorAction SilentlyContinue |
      Where-Object { $_.Id -ne $PID -and $_.MainWindowTitle -like "*LLM 重排安装器*" } |
      Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    $env:RIME_LLM_FAKE_CORES = "5"
    # 必须带 -WindowStyle Hidden（同首次启动）：否则 pwsh 的控制台窗口会成为
    # MainWindowHandle，枚举到的全是控制台而不是 WinForms 窗体（实测踩到）
    $p2 = Start-Process -FilePath $psExe -ArgumentList @("-NoProfile", "-STA", "-ExecutionPolicy",
             "Bypass", "-WindowStyle", "Hidden", "-File", "`"$entry`"") -PassThru
    $hw2 = [IntPtr]::Zero
    for ($t = 0; $t -lt 24; $t++) {
      Start-Sleep -Milliseconds 500
      $p2.Refresh()
      if ($p2.HasExited) { break }
      if ($p2.MainWindowHandle -ne [IntPtr]::Zero) { $hw2 = $p2.MainWindowHandle; break }
    }
    if ($hw2 -eq [IntPtr]::Zero) { throw "第二次 GUI 启动失败（真机实测路径）" }
    Start-Sleep -Seconds 2
    # 本相位**不复用**上面那套绑定 $hw 的辅助函数（$hw 指向第一个已被杀掉的窗口），
    # 全部按 $hw2 现枚举，避免"读到死窗口 → 空结果"。
    function Get-CtlsOf([IntPtr]$w) {
      $list = @()
      foreach ($h in [W]::Children($w)) {
        $cn = New-Object System.Text.StringBuilder 256
        [void][W]::GetClassName($h, $cn, 256)
        $r = New-Object "W+RECT"
        [void][W]::GetWindowRect($h, [ref]$r)
        $list += [pscustomobject]@{
          h = $h; cls = $cn.ToString(); text = (Get-WText $h)
          vis = [W]::IsWindowVisible($h); parent = [W]::GetParent($h)
          x = $r.L; y = $r.T; w = ($r.R - $r.L); hh = ($r.B - $r.T)
        }
      }
      return $list
    }
    $c2 = Get-CtlsOf $hw2
    $cmbModel2 = @($c2 | Where-Object { $_.cls -match '(?i)COMBOBOX' } | Select-Object -Last 1)
    $btnBench2 = @($c2 | Where-Object { $_.cls -match 'BUTTON' -and $_.text -eq "实测线程数" } | Select-Object -First 1)
    $edCores2 = @($c2 | Where-Object {
        if ($_.cls -notmatch '\.Edit\.') { return $false }
        return (@('触发条件', '推理规模') -contains (Get-WText $_.parent))
      } | Sort-Object y, x)
    Assert "第二个 GUI 上找到 按钮/模型框/参数框" ($btnBench2.Count -eq 1 -and $cmbModel2.Count -eq 1 -and $edCores2.Count -eq 4)
    if ($btnBench2.Count -eq 1 -and $cmbModel2.Count -eq 1 -and $edCores2.Count -eq 4) {
      # 模型路径：跨进程 WM_SETTEXT 能同步到 WinForms ComboBox 的托管 Text（G12 已证）
      [void][W]::SendMsgStr($cmbModel2[0].h, 0x000C, [IntPtr]::Zero, $benchModel2)
      Start-Sleep -Milliseconds 500
      [void][W]::SendMsgStr($edCores2[3].h, 0x000C, [IntPtr]::Zero, "4")
      [void][W]::PostMsg($btnBench2[0].h, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)   # BM_CLICK(Post!)
      $dlg = [IntPtr]::Zero
      for ($t = 0; $t -lt 130; $t++) {   # 最多等 ~65 秒（4~5 档 × 41 次 + 模型加载）
        Start-Sleep -Milliseconds 500
        $gpid2 = 0
        [void][W]::GetWindowThreadProcessId($hw2, [ref]$gpid2)
        $dlg = [W]::FindDialog([int]$gpid2)
        if ($dlg -ne [IntPtr]::Zero) { break }
        $p2.Refresh()
        if ($p2.HasExited) { break }
      }
      Assert "真机实测弹出推荐值框（65 秒内）" ($dlg -ne [IntPtr]::Zero)
      if ($dlg -ne [IntPtr]::Zero) {
        $dtext = (@([W]::Children($dlg)) | ForEach-Object { Get-WText $_ }) -join "`n"
        Assert "弹框含逐档延迟表（thr= 行）" ($dtext -match 'thr=\s*4:')
        Assert "弹框含推荐值行" ($dtext -match '推荐 CPU 线程数 = \d+')
        # 应答：中文 Windows 的 Yes 按钮文案是「是(&Y)」→ 先按文本前缀点，再按 IDYES 兜底
        $hit = $false
        foreach ($h in [W]::Children($dlg)) {
          if ((Get-WText $h) -like "是*") {
            [void][W]::PostMsg($h, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero); $hit = $true; break
          }
        }
        if (-not $hit) { [void][W]::PostMsg($dlg, 0x0111, [IntPtr]6, [IntPtr]::Zero) }
        Start-Sleep -Milliseconds 900
        $filled = Get-WText $edCores2[3].h
        Assert ("采用后回填 CPU 线程数 = 推荐值（实测 '$filled'）") ($filled -match '^[4-8]$')
      }
    }
    # 关窗：应连带结束 bench_threads 子进程
    [void]$p2.CloseMainWindow()
    Start-Sleep -Seconds 2
    if (-not $p2.HasExited) { try { $p2.Kill() } catch { } }
    Start-Sleep -Milliseconds 500
    Assert ("关窗后无遗留 bench_threads 进程（实测 {0} 个）" -f @(Get-Process bench_threads -ErrorAction SilentlyContinue).Count) (@(Get-Process bench_threads -ErrorAction SilentlyContinue).Count -eq 0)
    Get-Process bench_threads -ErrorAction SilentlyContinue | Stop-Process -Force
  }

  # ══ CLI 相位：download-ngram（2026-11-24 用户定案：开关里直接下载安装）══
  # file:// 源替代 GitHub（本机到 GitHub release CDN 实测只有几 KB/s）：
  # 校验链完整——断点 curl → 精确体量转正 → zip 解压 → 六库校验。
  Write-Host "== N1: download-ngram（file:// 源）=="
  $ngroot = Join-Path $sandbox "llm_ngram"
  $ngsrc = Join-Path $sandbox "ngsrc"
  New-Item -ItemType Directory -Path $ngsrc -Force | Out-Null
  $fakeGram = Join-Path $ngsrc "wanxiang-lts-zh-hans.gram"
  $fs = [IO.File]::Create($fakeGram); $fs.SetLength(390786092); $fs.Close()
  $dsrc = Join-Path $ngsrc "dictsrc"
  New-Item -ItemType Directory -Path $dsrc -Force | Out-Null
  foreach ($n in @("zi", "jichu", "duoyin", "diming", "mingren", "yiren")) {
    Set-Content -LiteralPath (Join-Path $dsrc "$n.dict.yaml") -Value "name: $n" -Encoding utf8
  }
  $fakeZip = Join-Path $ngsrc "dicts.zip"
  Compress-Archive -Path (Join-Path $dsrc '*') -DestinationPath $fakeZip -Force
  # 万象引擎词典（2026-11-30）：下载 + 写 luna_pinyin 补丁；沙箱用小文件
  $fakeWx = Join-Path $ngsrc "wanxiang.dict.yaml"
  Set-Content -LiteralPath $fakeWx -Value "name: wanxiang" -Encoding utf8
  $env:RIME_LLM_WANXIANG_PATH = Join-Path $env:RIME_LLM_USER_DIR "wanxiang.dict.yaml"
  $env:RIME_LLM_WANXIANG_URL = "file:///" + ($fakeWx -replace '\\', '/')
  $env:RIME_LLM_WANXIANG_MIN_BYTES = "1"
  $env:RIME_LLM_NGRAM_PATH = Join-Path $ngroot "wanxiang-lts-zh-hans.gram"
  $env:RIME_LLM_NGRAM_DICT = Join-Path $ngroot "dicts"
  $env:RIME_LLM_NGRAM_URL = "file:///" + ($fakeGram -replace '\\', '/')
  $env:RIME_LLM_NGRAM_DICTS_URL = "file:///" + ($fakeZip -replace '\\', '/')
  $env:RIME_LLM_NGRAM_DICTS_MIN_BYTES = "1"
  Run-Cli "download-ngram" | Out-Null
  Assert "download-ngram 退出码 0" ($LASTEXITCODE -eq 0)
  $gfi = Get-Item -LiteralPath $env:RIME_LLM_NGRAM_PATH -ErrorAction SilentlyContinue
  Assert "语法模型落位且体量精确" ($gfi -and $gfi.Length -eq 390786092)
  $nmiss = @(@("zi", "jichu", "duoyin", "diming", "mingren", "yiren") |
            Where-Object { -not (Test-Path (Join-Path $env:RIME_LLM_NGRAM_DICT "$_.dict.yaml")) })
  Assert "六库解压就位" ($nmiss.Count -eq 0)
  Assert "万象引擎词典落位" (Test-Path -LiteralPath $env:RIME_LLM_WANXIANG_PATH)
  $cf = Join-Path $env:RIME_LLM_USER_DIR "luna_pinyin.custom.yaml"
  $cfl = @(Get-Content -LiteralPath $cf -Encoding UTF8 -ErrorAction SilentlyContinue)
  Assert "luna_pinyin.custom.yaml patch 到 wanxiang" `
         (($cfl | Where-Object { $_ -match 'translator/dictionary:\s*wanxiang' }).Count -eq 1)
  Assert "词库包已删除" (-not (Test-Path (Join-Path $ngroot "dicts.zip")))
  $out2 = Run-Cli "download-ngram"
  Assert "二次执行幂等（已就绪跳过）" (($out2 -join "`n") -match '已就绪')
  foreach ($k in @("RIME_LLM_NGRAM_PATH", "RIME_LLM_NGRAM_DICT", "RIME_LLM_NGRAM_URL",
                   "RIME_LLM_NGRAM_DICTS_URL", "RIME_LLM_NGRAM_DICTS_MIN_BYTES",
                   "RIME_LLM_WANXIANG_PATH", "RIME_LLM_WANXIANG_URL",
                   "RIME_LLM_WANXIANG_MIN_BYTES")) {
    Remove-Item "Env:$k" -ErrorAction SilentlyContinue
  }
}
finally {
  Get-Process pwsh, powershell -ErrorAction SilentlyContinue |
    Where-Object { $_.Id -ne $PID -and $_.MainWindowTitle -like "*LLM 重排安装器*" } |
    Stop-Process -Force -ErrorAction SilentlyContinue
  Remove-Item Env:LLM_INSTALLER_NO_REDEPLOY -ErrorAction SilentlyContinue
Remove-Item Env:RIME_LLM_USER_DIR -ErrorAction SilentlyContinue
Remove-Item Env:RIME_LLM_FAKE_CORES -ErrorAction SilentlyContinue

  Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:fail -eq 0) { Write-Host "`nALL PASS" } else { Write-Host "`nFAILED: $($script:fail)"; exit 1 }
