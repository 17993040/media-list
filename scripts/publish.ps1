# publish.ps1
# 每日 5:00 发布：把 channels.json 变成 App 订阅的两份清单，并生成微信摘要
# 只改 live-all3.m3u / live-all3-full.m3u，不碰两个点播 JSON（点播由云端维护）

param(
  [string]$Root = (Split-Path $PSScriptRoot -Parent),
  [switch]$NoWriteBack
)

$ErrorActionPreference = 'Stop'
$cfgPath = Join-Path $Root 'config/channels.json'
$outDir = Join-Path $Root 'out'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

if (-not (Test-Path -LiteralPath $cfgPath)) { throw "找不到 $cfgPath" }
$cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$chs = $cfg.channels

# 台表五组（2026-12-17 用户拍板）：央视台 / 卫视频道 / 港澳台 / 体育娱乐 / 地方台。
# 港澳台、体育娱乐、地方台 = 动态组：自动扩容，有源上、无源下（7 天 / 3 轮）。
$groupAllow = @('央视台', '卫视频道', '港澳台', '体育娱乐', '地方台')
$StrictGroups = @('港澳台', '体育娱乐', '地方台')
$DynFail = @{}; $DynOff = @{}
$groupFixed = 0
foreach ($c in @($chs)) {
  if ($groupAllow -notcontains [string]$c.group) {
    Write-Host "警告：$($c.name) 的分组「$($c.group)」不在五组内，本轮不发布"
    $groupFixed++
  }
}
if ($groupFixed -gt 0) { Write-Host "分组校正：$groupFixed 台越界，本轮不发布"; $chs = @($chs | Where-Object { $groupAllow -contains [string]$_.group }) }

# 【钉线表】唯一的"人工确认主线"来源就是 config/pins.json，本文件不再写死任何地址。
# pins 每台可带 backups[] 与 mustKeep；mustKeep 的台被判死也不许自动换线，只报警。
$PinMap = @{}; $PinBak = @{}; $MustKeep = @{}; $DropHosts = @()
$pinsPath = Join-Path $Root 'config/pins.json'
if (Test-Path -LiteralPath $pinsPath) {
  try {
    $pinsObj = Get-Content -LiteralPath $pinsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in @($pinsObj.pins)) {
      if (-not $p.name -or -not $p.url) { continue }
      $PinMap[[string]$p.name] = [string]$p.url
      if ($p.backups) { $PinBak[[string]$p.name] = @($p.backups | Where-Object { $_ }) }
      if ($p.mustKeep) { $MustKeep[[string]$p.name] = $true }
    }
    if ($pinsObj.dropHosts) { $DropHosts = @($pinsObj.dropHosts | Where-Object { $_ }) }
    Write-Host ("pins.json 已加载：钉住 " + $PinMap.Count + " 台 / mustKeep " + $MustKeep.Count + " 台")
  } catch { Write-Host ("pins.json 解析失败，按无钉线发布：" + $_.Exception.Message) }
} else { Write-Host "pins.json 不存在，按无钉线发布" }

# ---------- 0. 发布前 Gate：公网形态被判死的线不许进清单 ----------
# 家宽形态（/tsfile/live/、/newlive/live/hls/、/hls/数字/）在机房永远判死，这里一律不采信；
# 判定只用 8 小时内新鲜的那份测活结果，过期就当没测过，宁可不换线。
$DeadSet = @{}
$BlackSet = @{}
$OkSet = @{}
$gateFresh = $false
$gateSwapped = @()
$gateBlocked = @()
$okFile = Join-Path $Root 'live-cn-ok.txt'
if (Test-Path -LiteralPath $okFile) {
  $txt = Get-Content -LiteralPath $okFile -Raw -Encoding UTF8
  if ($txt -match '# ts=(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
    $tsG = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null)
    $ageH = (([datetime]::UtcNow.AddHours(8)) - $tsG).TotalHours
    if ($ageH -ge -0.5 -and $ageH -le 8) { $gateFresh = $true }
  }
  if ($gateFresh) {
    $sec = 'ok'
    foreach ($ln in ($txt -split "`n")) {
      $t = $ln.Trim()
      if ($t -eq '---failed---') { $sec = 'failed'; continue }
      if (-not $t -or $t.StartsWith('#')) { continue }
      if (-not $t.StartsWith('http')) { continue }
      $u = ($t -split "`t")[0]
      if ($sec -eq 'ok') { $OkSet[$u] = $true } else { $DeadSet[$u] = $true }
    }
  }
}
# 2026-12-21：云测不新鲜时沿用上次有效判死快照，避免 Gate 失效后把已判死的线重新放出去
$gateSnap = Join-Path $outDir 'gate-dead.json'
$gateSnapUsed = $false
if ($gateFresh) {
  try {
    $snapObj = [ordered]@{ ts = ([datetime]::UtcNow.AddHours(8)).ToString('yyyy-MM-dd HH:mm:ss'); urls = @($DeadSet.Keys) }
    [IO.File]::WriteAllText($gateSnap, ($snapObj | ConvertTo-Json -Depth 3), [Text.UTF8Encoding]::new($false))
  } catch { }
} elseif (Test-Path -LiteralPath $gateSnap) {
  try {
    $so = Get-Content -LiteralPath $gateSnap -Raw -Encoding UTF8 | ConvertFrom-Json
    $snapTs = [datetime]::MinValue
    if ($so.ts -and [datetime]::TryParse([string]$so.ts, [ref]$snapTs)) {
      if (((([datetime]::UtcNow.AddHours(8)) - $snapTs).TotalDays) -le 7) {
        foreach ($u in @($so.urls)) { if ($u) { $DeadSet[[string]$u] = $true } }
        $gateSnapUsed = $true
      }
    }
  } catch { }
}
# pins.json 里的 dropUrls 是永久拉黑地址，跟测活新不新鲜无关，一律不许进清单
$blackN = 0
if ($pinsObj -and @($pinsObj.dropUrls).Count -gt 0) {
  foreach ($d in @($pinsObj.dropUrls)) {
    $du = if ($d -is [string]) { $d } else { $d.url }
    if ($du) { $DeadSet[[string]$du] = $true; $BlackSet[[string]$du] = $true; $blackN++ }
  }
}
Write-Host ("发布前 Gate：" + $(if ($gateFresh) { "生效，判死 " + $DeadSet.Count + " 条" } elseif ($gateSnapUsed) { "云测不新鲜，沿用 " + $so.ts + " 的判死快照 " + $DeadSet.Count + " 条" } else { "测活结果不新鲜，本次不做判死替换" }) + $(if ($blackN) { " / 拉黑地址 " + $blackN + " 条" } else { "" }))
function Test-HomeForm([string]$u) { return [bool]($u -and ($u -match '/tsfile/live/|/newlive/live/hls/|/hls/\d+/')) }
# 该地址是否不许发布：拉黑地址永远拦；其余只有「非家宽形态 + 被判死」才拦
function Test-Blocked([string]$u) {
  if (-not $u) { return $false }
  if ($BlackSet.ContainsKey([string]$u)) { return $true }
  foreach ($hp in $DropHosts) { if ($u -like "*$hp*") { return $true } }
  return (-not (Test-HomeForm ([string]$u)) -and $DeadSet.ContainsKey([string]$u))
}
# 动态组（港澳台/体育娱乐/地方台）专用判死：不吃家宽豁免，机房判死就算死
function Test-BlockedStrict([string]$u) {
  if (-not $u) { return $false }
  if ($BlackSet.ContainsKey([string]$u)) { return $true }
  foreach ($hp in $DropHosts) { if ($u -like "*$hp*") { return $true } }
  return $DeadSet.ContainsKey([string]$u)
}
# 永久拉黑（dropUrls / dropHosts）不参与"本地优先"，本地也翻不了案
function Test-HardBlocked([string]$u) {
  if (-not $u) { return $false }
  if ($BlackSet.ContainsKey([string]$u)) { return $true }
  foreach ($hp in $DropHosts) { if ($u -like "*$hp*") { return $true } }
  return $false
}
# 本地结论优先（2026-12-12）：台表 lastLocal 比 lastCloud 新，说明这台是本地在家里
# 实测并改过线的，机房结论（cloud=fail / gate 判死）不能反过来把它换掉，只报警。
function Test-LocalNewer($c) {
  $ll = [string]$c.lastLocal; $lc = [string]$c.lastCloud
  if (-not $ll) { return $false }
  if (-not $lc) { return $true }
  $a = [datetime]::MinValue; $b = [datetime]::MinValue
  if (-not [datetime]::TryParse($ll, [ref]$a)) { return $false }
  if (-not [datetime]::TryParse($lc, [ref]$b)) { return $true }
  return ($a -gt $b)
}
# ---------- 0b. 本地家宽结论（config/local-truth.json，14 天有效期） ----------
# 本地复核台只对"云端判死 / 未定"的台出结论。有效期内：本地实测能播的线 → 直接采用，
# 机房 gate 判死不换线；永久拉黑（dropUrls/dropHosts）与 pins 钉线不受它影响。
$LocalByChan = @{}
$LocalTime = $null
$LocalPath = Join-Path $Root 'config/local-truth.json'
if (Test-Path -LiteralPath $LocalPath) {
  try {
    $lt = Get-Content -LiteralPath $LocalPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $vd = if ($lt.validDays) { [int]$lt.validDays } else { 14 }
    $ltTs = [datetime]::MinValue
    if ($lt.ts -and [datetime]::TryParse([string]$lt.ts, [ref]$ltTs)) {
      $ageD = (([datetime]::UtcNow.AddHours(8)) - $ltTs).TotalDays
      if ($ageD -le $vd) {
        $LocalTime = $ltTs
        foreach ($it in @($lt.items)) {
          if (-not $it.url -or -not $it.localOk) { continue }
          $nm = [string]$it.name
          if (-not $LocalByChan.ContainsKey($nm)) { $LocalByChan[$nm] = @() }
          $LocalByChan[$nm] += [string]$it.url
        }
        Write-Host ("本地结论已加载：$(@($lt.items).Count) 条 / 生成于 " + $ltTs.ToString('yyyy-MM-dd HH:mm') + "（有效期 $vd 天）")
      } else {
        Write-Host ("本地结论已过期（" + [int]$ageD + " 天 > $vd 天），本轮不采信，退回机房结论")
      }
    }
  } catch { Write-Host ("local-truth.json 解析失败，忽略：" + $_.Exception.Message) }
}

if (-not $chs) { throw 'channels.json 缺少 channels 字段' }
$missP = @()
foreach ($k in $PinMap.Keys) { if (-not (@($chs | Where-Object { $_.name -eq $k }).Count)) { $missP += $k } }
if ($missP.Count -gt 0) { Write-Host ("警告：pins 里的台在 channels.json 找不到，钉线已失效：" + ($missP -join '、')) }

# ---------- 1. 读上一版清单，用于算新增 / 删除 / 换线 ----------
$prevMap = @{}
$prevPath = Join-Path $Root 'live-all3.m3u'
if (Test-Path -LiteralPath $prevPath) {
  $nm = ''
  foreach ($l in (Get-Content -LiteralPath $prevPath -Encoding UTF8)) {
    if ($l -match '^#EXTINF') {
      $nm = ($l -replace '^#EXTINF[^,]*,', '').Trim()
      $nm = $nm -replace '\[华为云已测\]', '' -replace '〔待补〕', '' -replace '〔备〕', ''
    } elseif ($l -notmatch '^#' -and $l.Trim() -match '^http') {
      if ($nm) { $prevMap[$nm] = $l.Trim() }
      $nm = ''
    }
  }
}

# ---------- 2. 生成两份清单 ----------
# 主清单：每台 1 条，只放当前能用的（main 优先，main 空则拿第一条备线顶上）
# 全量清单：同名同 tvg-id 多线路（1 主 + 最多 2 备），供 OK影视 聚合切线路
function Get-Label($c) {
  # 台名一律干净输出，不带任何内部标记（[华为云已测]/〔待补〕都不许进 m3u）
  return $c.name
}

$sbMain = New-Object System.Text.StringBuilder
[void]$sbMain.Append("#EXTM3U`n")
$sbFull = New-Object System.Text.StringBuilder
[void]$sbFull.Append("#EXTM3U`n")

$newMap = @{}
$relinked = @()
$fullLines = 0
$mainLines = 0
$noSrc = 0
$multiLineChs = 0
foreach ($c in $chs) {
  # 主线选线：main 有就用；main 空则拿第一条备线顶上，避免清单里出现死条目
  $liveUrl = $null
  if ($c.main) { $liveUrl = [string]$c.main }
  # 本地家宽结论优先：云端判死或未定、本地 14 天内实测能播 → 先用本地这条线
  $localPick = $null
  if ($LocalByChan.ContainsKey([string]$c.name)) {
    foreach ($lu in @($LocalByChan[[string]$c.name])) {
      if (-not $lu) { continue }
      if (Test-HardBlocked ([string]$lu)) { continue }
      $localPick = [string]$lu; break
    }
  }
  if ($localPick -and ((-not $c.main) -or ([string]$c.cloud -ne 'ok'))) { $liveUrl = $localPick }
  # 家宽形态的主线：机房永远测不通，cloud=fail 也不换线，否则天天把能看的换成死源
  # 本地结论更新（lastLocal > lastCloud）时同样不换：本地是在家里实测过的，机房判死不作数
  $strict = ($StrictGroups -contains [string]$c.group)
  $homeForm = if ($strict) { $false } else { Test-HomeForm ([string]$c.main) }
  $localNewer = Test-LocalNewer $c
  # 2026-12-21：本地 14 天内实测活的线先顶上去，strict 的 failStreak/判死门槛不再能把它挡在清单外
  if ($localPick) { $liveUrl = $localPick }
  if ($strict) {
    # 有一版新主线（发布记录里没有这条）或云端已判 OK → 连续失败计数清零，算复活
    $fsPrev = [int]$c.failStreak
    $mainChanged = ($prevMap.ContainsKey([string]$c.name) -and $prevMap[[string]$c.name] -ne [string]$c.main)
    if ($mainChanged -or [string]$c.cloud -eq 'ok') { $fsPrev = 0 }
    if ($fsPrev -ge 3 -and -not $localPick) {
      $DynOff[[string]$c.name] = $true
      $noSrc++; $newMap[$c.name] = ''; continue
    }
    if (-not $localPick -and $c.main -and ((Test-BlockedStrict ([string]$c.main)) -or ([string]$c.cloud -eq 'fail' -and -not $localNewer))) {
      $DynFail[[string]$c.name] = $true
      $alt = $null
      foreach ($b in @($c.backup)) { if ($b -and -not (Test-BlockedStrict ([string]$b))) { $alt = [string]$b; break } }
      $liveUrl = $alt
      if (-not $alt) { $DynOff[[string]$c.name] = $true }
    }
  } elseif ((-not $c.main) -or ($c.cloud -eq 'fail' -and -not $homeForm -and -not $localNewer)) {
    foreach ($b in @($c.backup)) { if ($b -and -not (Test-Blocked ([string]$b))) { $liveUrl = [string]$b; break } }
  }

  # 钉线优先（pins.json）。钉线被判死也不自动换，只记入 Gate 报警
  if ($PinMap.ContainsKey($c.name)) {
    $liveUrl = $PinMap[$c.name]
    if (Test-Blocked ([string]$liveUrl)) {
      $gateBlocked += $c.name
    }
  } elseif ($gateFresh -and $liveUrl -and (Test-Blocked ([string]$liveUrl)) -and ((-not $localNewer) -or (Test-HardBlocked ([string]$liveUrl)))) {
    # 公网主线被判死：换成没被判死的备线，绝不把死链塞进主清单
    # 例外：本地结论更新且不是永久拉黑 → 以本地为准，不换线（只记一条提示）
    $alt = $null
    $bakAll = @($c.backup) + $(if ($PinBak.ContainsKey($c.name)) { $PinBak[$c.name] } else { @() })
    foreach ($b in $bakAll) {
      if (-not $b) { continue }
      if (Test-Blocked ([string]$b)) { continue }
      $alt = [string]$b; break
    }
    if ($alt) { $gateSwapped += $c.name; $liveUrl = $alt } else { $gateBlocked += $c.name }
  }


  # 本地结论最终盖章：本地实测能播的线，机房 gate 不换（钉线 / 已报警台除外）
  if ($localPick -and -not $PinMap.ContainsKey($c.name) -and -not ($gateBlocked -contains $c.name)) {
    $liveUrl = $localPick
  }

  if (-not $liveUrl) {
    # 无源台不入清单（2026-12-12 用户要求）：避免客户端出现打不开的 void 条目
    $noSrc++; $newMap[$c.name] = '' ; continue
  }
  $label = Get-Label $c
  [void]$sbMain.Append("#EXTINF:-1 group-title=`"$($c.group)`",$label`n$liveUrl`n"); $mainLines++


  $newMap[$c.name] = [string]$liveUrl
  if ($prevMap.ContainsKey($c.name) -and $liveUrl -and $prevMap[$c.name] -ne [string]$liveUrl) {
    $relinked += $c.name
  }

  # 全量清单：同一个台的所有线同名、同 tvg-id，播放器才会聚合成"线路 1/2/3"
  $tid = 'ch' + ('{0:D3}' -f [int]$c.seq)
  $urls = @()
  if ($liveUrl) { $urls += $liveUrl }
  foreach ($b in @($c.backup)) {
    if (-not $b) { continue }
    if ($urls.Count -ge 5) { break }
    if (Test-Blocked ([string]$b)) { continue }
    $urls += [string]$b
  }
  # 主线被判死、备线顶上时，旧主线也留在全量里当一条备选（总上限 5 条）
  if ($c.main -and $c.main -ne $liveUrl -and $urls.Count -lt 5) {
    if (-not (Test-Blocked ([string]$c.main))) {
      $urls += [string]$c.main
    }
  }
  $seen = @{}
  $uniq = @()
  foreach ($x in $urls) {
    if ($x -and -not $seen.ContainsKey($x)) { $seen[$x] = 1; $uniq += $x }
  }
  if (-not $uniq) { $uniq = @('http://0.0.0.0:1/void.m3u8') }
  if ($uniq.Count -gt 1) { $multiLineChs++ }
  foreach ($x in $uniq) {
    [void]$sbFull.Append("#EXTINF:-1 tvg-id=`"$tid`" tvg-name=`"$($c.name)`" group-title=`"$($c.group)`",$($c.name)`n$x`n")
    $fullLines++
  }
}

# 保险：台数明显异常就不覆盖，保留上一版清单
if ($chs.Count -lt 70) { throw ("台数异常（$($chs.Count) 台，低于 70），不覆盖现有清单") }

[IO.File]::WriteAllText((Join-Path $Root 'live-all3.m3u'), $sbMain.ToString(), [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText((Join-Path $Root 'live-all3-full.m3u'), $sbFull.ToString(), [Text.UTF8Encoding]::new($false))

# ---------- 2b. 回写 channels.json：本次实际发布的线写回主线，第二天不用再猜 ----------
# 只改 main / backup / lastPublish，其余字段（seq/group/must/note…）原样保留。
  # 2026-12-21 幂等：同一天第二次发布只刷清单，不再回写状态。
  # 否则一次发布被当成一轮失败（failStreak +1），同天跑两次就多记一轮，台会莫名下线、备用线被削。
  $todayBj = [datetime]::UtcNow.AddHours(8).ToString('yyyy-MM-dd')
  $stateF2 = Join-Path $outDir 'publish-run.json'
  $lastRunDate = '' 
  if (Test-Path -LiteralPath $stateF2) {
    try { $lastRunDate = [string]((Get-Content -LiteralPath $stateF2 -Raw -Encoding UTF8 | ConvertFrom-Json).lastRunDate) } catch { }
  }
  if ($lastRunDate -eq $todayBj) {
    Write-Host ("发布幂等：$todayBj 已回写过状态，本轮只刷清单，不动 channels.json")
    $NoWriteBack = $true
  }
if (-not $NoWriteBack) {
  $nowWb = [datetime]::UtcNow.AddHours(8)
  $wbChg = 0
  foreach ($c in $chs) {
    $u = [string]$newMap[$c.name]
    if ($StrictGroups -contains [string]$c.group) {
      $nm0 = [string]$c.name
      $fs0 = [int]$c.failStreak
      if ($DynFail.ContainsKey($nm0)) { $fs0 = $fs0 + 1 }
      elseif ([string]$c.cloud -eq 'ok') { $fs0 = 0 }
      $off = ($fs0 -ge 3) -or $DynOff.ContainsKey($nm0)
      if (-not $c.main) {
        $lc0 = [string]$c.lastCloud; $agD = 999.0
        if ($lc0) {
          $d0 = [datetime]::MinValue
          if ([datetime]::TryParse($lc0, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d0)) { $agD = ([datetime]::UtcNow - $d0.ToUniversalTime()).TotalDays }
        }
        if (-not $lc0 -or $agD -gt 7) { $off = $true }
      }
      if ($MustKeep.ContainsKey($nm0)) { $off = $false }
      $c | Add-Member -NotePropertyName failStreak -NotePropertyValue $fs0 -Force
      $c | Add-Member -NotePropertyName disabled -NotePropertyValue ([bool]$off) -Force
    }
    if (-not $u) { continue }
    if ([string]$c.main -ne $u) { $c.main = $u; $wbChg++ }
    if (-not ($gateBlocked -contains $c.name)) {
      # 不再强贴 cloud='ok'（2026-12-12）：发布不等于测活，贴 ok 会把云端 fail 洗成假 ok。
      # 只有探活结果里真有这条、确实判活的，才把 cloud 置 ok。
      $nowC = $nowWb.ToString('yyyy-MM-dd HH:mm:ss')
      if ($OkSet.ContainsKey([string]$u)) {
        if ([string]$c.cloud -ne 'ok') { $c | Add-Member -NotePropertyName cloud -NotePropertyValue 'ok' -Force }
        $c | Add-Member -NotePropertyName lastCloud -NotePropertyValue $nowC -Force
      } elseif ($DeadSet.ContainsKey([string]$u)) {
        # 2026-12-21：判死也要落 fail。以前只升不降，cloud 永远停在最后一次 ok，
        # 出现 cloud=ok 配 failStreak=6 的自相矛盾状态，依赖 cloud 的判断全部失真。
        if ([string]$c.cloud -ne 'fail') { $c | Add-Member -NotePropertyName cloud -NotePropertyValue 'fail' -Force }
        $c | Add-Member -NotePropertyName lastCloud -NotePropertyValue $nowC -Force
      }
    }
    $bk = @()
    $candB = @($c.backup) + $(if ($PinBak.ContainsKey($c.name)) { $PinBak[$c.name] } else { @() })
    foreach ($b in $candB) {
      if (-not $b) { continue }
      if ([string]$b -eq $u) { continue }
      if (Test-Blocked ([string]$b)) { continue }
      if ($bk -contains [string]$b) { continue }
      $bk += [string]$b
      if ($bk.Count -ge 3) { break }
    }
    $c | Add-Member -NotePropertyName backup -NotePropertyValue $bk -Force
    $c | Add-Member -NotePropertyName lastPublish -NotePropertyValue $nowWb.ToString('yyyy-MM-dd HH:mm') -Force
  }
  $cfg | Add-Member -NotePropertyName updated -NotePropertyValue $nowWb.ToString('yyyy-MM-dd HH:mm') -Force
  [IO.File]::WriteAllText((Join-Path $Root 'config/channels.json'), (($cfg | ConvertTo-Json -Depth 10) + "`n"), [Text.UTF8Encoding]::new($false))
  Write-Host "channels.json 已回写：$wbChg 台主线变更"
  try {
    [IO.File]::WriteAllText($stateF2, ((@{ lastRunDate = $todayBj; ts = $nowWb.ToString('yyyy-MM-dd HH:mm:ss') } | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
    Write-Host ("发布状态已记录：lastRunDate=$todayBj")
    try { if (Get-Command git -ErrorAction SilentlyContinue) { & git -C $Root add 'out/publish-run.json' 2>$null } } catch { }
  } catch { Write-Host "写 publish-run.json 失败：$($_.Exception.Message)" }
  # 工作流的 git add 列表里没有这个文件（改 workflow 要 workflow scope，本机没有），
  # 这里自己把它放进暂存区，后面工作流的 commit 就会一并提交。本机没装 git 就跳过。
  try {
    if (Get-Command git -ErrorAction SilentlyContinue) { & git -C $Root add 'config/channels.json' 2>$null }
  } catch { Write-Host "暂存 channels.json 失败（不影响清单发布）：$($_.Exception.Message)" }
}

# ---------- 3. 统计 ----------
$total = $chs.Count
$hasSrc = @($newMap.Keys | Where-Object { $newMap[$_] }).Count   # 2026-12-21：按实际进清单的台算
$pending = $total - $hasSrc
$markedOk = @($chs | Where-Object { $_.cloud -eq 'ok' }).Count

$g = @{}
foreach ($c in ($chs | Group-Object group)) { $g[$c.Name] = $c.Count }

$addedNames = @()
$removedNames = @()
if ($prevMap.Count -gt 0) {
  # 2026-12-21：按实际进清单的条目算增减，不再拿台表凑数（无源台曾被算成“新增”）
  $addedNames = @($newMap.Keys | Where-Object { $newMap[$_] -and -not $prevMap.ContainsKey($_) })
  $removedNames = @($prevMap.Keys | Where-Object { -not ($newMap.ContainsKey($_) -and $newMap[$_]) })
}

# ---------- 4. 云端 / 扫源 / 点播数据 ----------
$rep = $null
$repPath = Join-Path $outDir 'cloud-report.json'
if (Test-Path -LiteralPath $repPath) {
  try { $rep = Get-Content -LiteralPath $repPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $rep = $null }
}

$nowBj = [datetime]::UtcNow.AddHours(8)
$todayBj = $nowBj.ToString('yyyy-MM-dd')

$cloudFresh = $false
$cloudTime = ''
$cloudAge = ''
if ($rep -and $rep.ts) {
  try {
    $raw = $rep.ts
    if ($raw -is [datetime]) {
      $utc = if ($raw.Kind -eq [DateTimeKind]::Local) { $raw.ToUniversalTime() }
             elseif ($raw.Kind -eq [DateTimeKind]::Utc) { $raw }
             else { [datetime]::SpecifyKind($raw, [DateTimeKind]::Utc) }
    } else {
      $utc = [datetime]::Parse([string]$raw, [Globalization.CultureInfo]::InvariantCulture,
        ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal))
    }
    $bj = $utc.AddHours(8)
    $cloudTime = $bj.ToString('HH:mm')
    $mins = ($nowBj - $bj).TotalMinutes
    # 发布应在云测之后，且相隔不超过 3 小时；早于云测或过久都视为不可信
    $cloudFresh = ($mins -ge -5 -and $mins -le 180)
    if ($mins -ge 0) {
      $cloudAge = if ($mins -lt 60) { "{0} 分钟前" -f [int]$mins } else { "{0} 小时前" -f [math]::Round($mins / 60, 1) }
    }
  } catch { $cloudFresh = $false }
}

$scanTotal = 0; $scanAlive = 0; $scanCand = 0
$candPath = Join-Path $outDir 'candidates.json'
if (Test-Path -LiteralPath $candPath) {
  try {
    $cj = Get-Content -LiteralPath $candPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cj.candidates) { $scanCand = @($cj.candidates).Count }
    if ($cj.scanned) { $scanTotal = [int]$cj.scanned }
    if ($cj.alive) { $scanAlive = [int]$cj.alive }
    if ($cj.stats) {
      if ($cj.stats.scanned) { $scanTotal = [int]$cj.stats.scanned }
      if ($cj.stats.alive) { $scanAlive = [int]$cj.stats.alive }
    }
  } catch { }
}

$vodTotal = 0; $vodPass = 0; $vodDeleted = @(); $vodDryRun = $true
if ($rep -and $rep.vod) {
  $vodTotal = [int]$rep.vod.total
  $vodPass = [int]$rep.vod.pass
  $vodDryRun = [bool]$rep.vod.dryRun
  if ($rep.vod.deleted) { $vodDeleted = @($rep.vod.deleted) }
}
if (-not $vodTotal) {
  try {
    $lj = Get-Content -LiteralPath (Join-Path $Root 'libretv-sub3.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($lj.sources) { $vodTotal = @($lj.sources).Count }
  } catch { }
}

# ---------- 5. 通知文本 ----------
$sbNote = New-Object System.Text.StringBuilder
# 2026-12-21：publish.yml 里 cond && '' || '临时补跑' 命中空串会落到后者（GHA 里空串是假值），
# 链式和定时跑也带着“临时补跑”。这里按事件名兜一层，只有手动触发才这么标。
$noteRaw = [string]$env:PUBLISH_NOTE
if ($env:GITHUB_EVENT_NAME -and $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -and $noteRaw -eq '临时补跑') { $noteRaw = '正常班次' }
$runNote = if ($noteRaw) { "（$noteRaw）" } else { '' }
[void]$sbNote.Append("【本次补源报告】$($nowBj.ToString('yyyy-MM-dd HH:mm'))（北京时间）$runNote`n")
[void]$sbNote.Append("直播总数：$total 台（有源 $hasSrc / 待补 $pending，无源未入清单 $noSrc）`n")
[void]$sbNote.Append("新增直播：$($addedNames.Count) 条  删除直播：$($removedNames.Count) 条  换线 $($relinked.Count) 台`n")
$gateTxt = if (-not $gateFresh) { '测活结果不新鲜，本次不做判死替换' }
           elseif ($gateSwapped.Count -eq 0 -and $gateBlocked.Count -eq 0) { '无死链，未改动' }
           else { "替换 $(@($gateSwapped).Count) 台$(if(@($gateSwapped).Count){'（'+((@($gateSwapped) | Select-Object -First 5) -join '、')+'）'}) / 钉线被判死保留 $(@($gateBlocked).Count) 台$(if(@($gateBlocked).Count){'（'+((@($gateBlocked) | Select-Object -First 5) -join '、')+'）'})" }
[void]$sbNote.Append("发布前 Gate：$gateTxt`n")
if ($LocalTime) { [void]$sbNote.Append("本地家宽结论：采信（" + $LocalTime.ToString('yyyy-MM-dd HH:mm') + "，" + $LocalByChan.Count + " 台有本地实测线）`n") }
elseif ($LocalPath -and (Test-Path -LiteralPath $LocalPath)) { [void]$sbNote.Append("本地家宽结论：已过期或无效，本轮按机房结论`n") }
$crit = @($gateBlocked | Where-Object { $MustKeep.ContainsKey([string]$_) })
if ($crit.Count -gt 0) { [void]$sbNote.Append("【严重】关键台被判死、按钉线保留未换：$($crit -join '、')（请本地实测后改 pins.json）`n") }
if ($missP.Count -gt 0) { [void]$sbNote.Append("【警告】pins 里的台在 channels.json 找不到：$($missP -join '、')`n") }
$vodDelTxt = ''
if ($vodDeleted.Count -gt 0) {
  $dl = @($vodDeleted | Select-Object -First 3)
  $vodDelTxt = '（' + ($dl -join '、') + $(if ($vodDeleted.Count -gt 3) { '…' } else { '' }) + '）'
}
$vodPackTxt = '本轮未产出'
if ($rep -and $rep.vod -and $rep.vod.pack) {
  $pkSites = @($rep.vod.pack.sites)
  if ($rep.vod.pack.ok -and $rep.vod.pack.file) { $vodPackTxt = "$($rep.vod.pack.file)（$($pkSites.Count) 站）" }
  elseif ($pkSites.Count -gt 0) { $vodPackTxt = "无可用，沿用上一份（$($pkSites.Count) 站）" }
  else { $vodPackTxt = '无可用，沿用上一份' }
}
$vodAliveTxt = if ($vodTotal -gt 0) { "存活 $vodPass 个" } else { '存活 未测' }
[void]$sbNote.Append("点播源：共 $vodTotal 个    $vodAliveTxt    剔除 $($vodDeleted.Count) 个$vodDelTxt`n")
[void]$sbNote.Append("点播整包：$vodPackTxt`n")

if ($rep -and $cloudFresh) {
  $cloudFail = [int]$rep.scanned - [int]$rep.pass
  $ageTxt = if ($cloudAge) { "，${cloudAge}完成" } else { '' }
  [void]$sbNote.Append("云测 $cloudTime（候选 $($rep.scanned) / 通过 $($rep.pass) / 判死 $cloudFail$ageTxt）`n")
} elseif ($rep) {
  [void]$sbNote.Append("云测未回写：最新报告停在 $cloudTime$(if($cloudAge){"（$cloudAge）"})，本次沿用旧配置`n")
} else {
  [void]$sbNote.Append("云测未回写：没有找到云端报告，本次沿用旧配置`n")
}

# 云端扫源/编号表规模：从云端日志里取；取不到就不显示，避免出现旧的 03:00 假数据
$cbTxt = ''
if ($rep -and $rep.log -and $cloudFresh) {
  $cbTables = ''; $cbCodes = ''; $cbStations = ''; $cbCands = ''
  foreach ($l in @($rep.log)) {
    if ($l -match '编号表：(\d+) 套表 / (\d+) 条对应') { $cbTables = $Matches[1]; $cbCodes = $Matches[2] }
    if ($l -match '编号表：源站 (\d+) 个，造出候选 (\d+) 条') { $cbStations = $Matches[1]; $cbCands = $Matches[2] }
  }
  if ($cbTables) { $cbTxt = "扫源 $cloudTime：编号 $cbTables 套 / $cbCodes 条对应，源站 $cbStations 个，新候选 $cbCands 条" }
}
if ($cbTxt) { [void]$sbNote.Append("$cbTxt`n") }

# 台标鉴定（本机打分，>=8 分自动转正；只在有结果/该提醒时出一行）
$logoStatePath = Join-Path $outDir 'logo-score\state.json'
if (Test-Path $logoStatePath) {
  try {
    $ls = Get-Content -LiteralPath $logoStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $lsAgeH = ((Get-Date).ToUniversalTime() - ([datetimeoffset]::Parse($ls.updated)).UtcDateTime).TotalHours
    $lAp = [int]$ls.autoPass; $lRj = [int]$ls.reject; $lRc = [int]$ls.recheck; $lEr = [int]$ls.error
    if ($lsAgeH -gt 36) {
      [void]$sbNote.Append("台标鉴定：本机 $([int]$lsAgeH) 小时没出结果，新线暂留待选池`n")
    } elseif ($lAp -gt 0) {
      $lNames = @($ls.promoted | Select-Object -First 5) -join '、'
      if (@($ls.promoted).Count -gt 5) { $lNames += '…' }
      [void]$sbNote.Append("台标鉴定：转正 $lAp 条（$lNames） 复检 $lRc / 被拒 $lRj / 异常 $lEr`n")
    } elseif ($lRj -ge 5) {
      [void]$sbNote.Append("台标鉴定：今天 $lRj 条台标对不上被拒，攒到阈值，需要本机看一次对照图`n")
    } elseif ($lRc -ge 5) {
      $lSheet = if ($ls.sheet) { "，本机看 $($ls.sheet)" } else { '' }
      [void]$sbNote.Append("台标鉴定：$lRc 条读不出台名（源站没填频道名），在待选池里堆着$lSheet`n")
    }
  } catch { }
}

# 待确认：判不了或读出台名不符的，已按原填台名挂上（客户端看不出异常），等人工确认
$unkPath = Join-Path $outDir 'logo-score\unknown.json'
if (Test-Path -LiteralPath $unkPath) {
  try {
    $uk = Get-Content -LiteralPath $unkPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $ukCount = [int]$uk.count
    if ($ukCount -gt 0) {
      $ukNames = @($uk.items | ForEach-Object {
        $n = $_.name
        if ($_.real -and $_.real -ne $_.name) { $n += "→" + $_.real }
        $n
      } | Select-Object -First 6)
      $ukWrong = @($uk.items | Where-Object { $_.sort -eq 'wrong' }).Count
      $ukMore = if ($ukCount -gt 6) { '…' } else { '' }
      [void]$sbNote.Append("待确认 $ukCount 条（已按原名挂上，不影响播放）$(if($ukWrong -gt 0){"，读出台名不符 $ukWrong 条"})：$($ukNames -join '、')$ukMore`n")
    }
  } catch { }
}

$gLine = @()
foreach ($k in @('央视台', '卫视频道', '港澳台', '体育娱乐', '地方台')) {
  if ($g.ContainsKey($k)) { $gLine += "$k $($g[$k])" }
}
[void]$sbNote.Append("分组：" + ($gLine -join ' / ') + "`n")
[void]$sbNote.Append("订阅直链（raw 直连）：`n")
[void]$sbNote.Append("  https://raw.githubusercontent.com/17993040/media-list/main/libretv-sub3.json`n")
[void]$sbNote.Append("  https://raw.githubusercontent.com/17993040/media-list/main/okys7.json`n")
[void]$sbNote.Append("LibreTV 数据源订阅 https://ghproxy.net/https://raw.githubusercontent.com/17993040/media-list/main/libretv-sub3.json`n")
[void]$sbNote.Append("OK 影视 配置 https://ghproxy.net/https://raw.githubusercontent.com/17993040/media-list/main/okys7.json`n")
[void]$sbNote.Append("完整清单: https://ghproxy.net/https://raw.githubusercontent.com/17993040/media-list/main/每日报告.txt")

[IO.File]::WriteAllText((Join-Path $outDir '通知.txt'), $sbNote.ToString(), [Text.UTF8Encoding]::new($false))

# ---------- 6. 每日报告（微信里只放链接，明细看这个） ----------
$sbRep = New-Object System.Text.StringBuilder
[void]$sbRep.Append("# 影视源每日报告`n`n")
[void]$sbRep.Append("- 生成时间：$($nowBj.ToString('yyyy-MM-dd HH:mm:ss')) 北京时间`n")
[void]$sbRep.Append("- 直播 $total 台（有源 $hasSrc / 待补 $pending / 华为云已测 $markedOk，无源未入清单 $noSrc）`n")
[void]$sbRep.Append("- 清单条目：主线 $mainLines 条 / 全量 $fullLines 条（无源未入清单 $noSrc 台）`n`n")

if ($addedNames.Count) { [void]$sbRep.Append("## 新增直播`n" + ($addedNames -join '、') + "`n`n") }
if ($removedNames.Count) { [void]$sbRep.Append("## 删除直播`n" + ($removedNames -join '、') + "`n`n") }
if ($relinked.Count) { [void]$sbRep.Append("## 换线`n" + ($relinked -join '、') + "`n`n") }

[void]$sbRep.Append("## 动态组（港澳台 / 体育娱乐 / 地方台）`n")
$entChs = @($chs | Where-Object { @('ent', 'hmt', 'local') -contains [string]$_.gid })
if ($entChs.Count) {
  foreach ($c in $entChs) {
    $st = if ($c.main) { '有源' } else { '无源' }
    $onl = if ($DynOff.ContainsKey([string]$c.name)) { '下线' } else { '在线' }
    [void]$sbRep.Append("- [$($c.group)] $($c.name)：$st / $onl，备线 $(@($c.backup | Where-Object {$_}).Count) 条，$($c.note)`n")
  }
} else {
  [void]$sbRep.Append("- 本轮无在册台`n")
}
[void]$sbRep.Append("`n")

[void]$sbRep.Append("## 点播站（$vodTotal 个，通过 $vodPass）`n")
if ($rep -and $rep.vod -and $rep.vod.detail) {
  foreach ($d in $rep.vod.detail) {
    $flag = if ($d.ok) { 'OK' } else { 'XX' }
    [void]$sbRep.Append("- $flag $($d.name)：$($d.stage)$(if($d.verified){'（已验证出片）'}else{''})`n")
  }
}
if ($vodDeleted.Count) {
  [void]$sbRep.Append("`n### 本轮剔除`n" + ($vodDeleted -join '、') + "`n")
}
if ($vodDryRun) { [void]$sbRep.Append("`n> 点播当前为空跑模式，只报告不删。`n") }

[void]$sbRep.Append("`n## 全部台状态`n")
foreach ($c in $chs) {
  $u = if ($c.main) { '主线有' } else { '主线无' }
  [void]$sbRep.Append("- [$($c.group)] $($c.name)：$u，备线 $(@($c.backup | Where-Object {$_}).Count)，cloud=$($c.cloud)$(if($c.note){"，$($c.note)"})`n")
}

[IO.File]::WriteAllText((Join-Path $Root '每日报告.txt'), $sbRep.ToString(), [Text.UTF8Encoding]::new($false))

Write-Output "发布完成：$total 台 / 全量 $fullLines 条 / 换线 $($relinked.Count) / 点播剔除 $($vodDeleted.Count)"
Write-Output "通知字数：$($sbNote.Length)"
