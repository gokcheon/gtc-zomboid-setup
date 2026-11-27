# GTC Zomboid Setup v2 - 3층: ① 위치 찾기 + ② 모드 받기 + ③ 버디 설치 + ④ 실행 옵션 + ⑤ 서버 주소
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Title   = 'GTC 서버 설치'
$WorkDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogPath = Join-Path $WorkDir 'setup_log.txt'
$StallMinutes = 10
$PollSeconds  = 5

function Write-Log([string]$m) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch { }
}

function Read-Text([string]$p) {
    return [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
}

# ---------- ① 위치 찾기 ----------
function Find-Steam {
    $sp = $null
    $k = Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
    if ($k -and $k.SteamPath) { $sp = $k.SteamPath }
    if (-not $sp) {
        $k = Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue
        if ($k -and $k.InstallPath) { $sp = $k.InstallPath }
    }
    if ($sp) { $sp = $sp -replace '/', '\' }
    if ($sp -and (Test-Path -LiteralPath (Join-Path $sp 'steam.exe'))) { return $sp }
    return $null
}

function Find-Game([string]$steam, [string]$appId) {
    $libs = New-Object System.Collections.Generic.List[string]
    $libs.Add($steam)
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($m in [regex]::Matches((Read-Text $vdf), '"path"\s+"([^"]+)"')) {
            $libs.Add(($m.Groups[1].Value -replace '\\\\', '\'))
        }
    }
    foreach ($lib in ($libs | Select-Object -Unique)) {
        $acf = Join-Path $lib "steamapps\appmanifest_$appId.acf"
        if (-not (Test-Path -LiteralPath $acf)) { continue }
        $m = [regex]::Match((Read-Text $acf), '"installdir"\s+"([^"]+)"')
        if (-not $m.Success) { continue }
        $game = Join-Path $lib ('steamapps\common\' + $m.Groups[1].Value)
        if (Test-Path -LiteralPath $game) {
            return [pscustomobject]@{
                Library     = $lib
                GameDir     = $game
                WorkshopDir = (Join-Path $lib "steamapps\workshop\content\$appId")
            }
        }
    }
    return $null
}

function Find-LastUser([string]$steam) {
    $p = Join-Path $steam 'config\loginusers.vdf'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    foreach ($m in [regex]::Matches((Read-Text $p), '"(\d{17})"\s*\{([^}]*)\}')) {
        if ($m.Groups[2].Value -match '"MostRecent"\s+"1"') {
            $id64 = [UInt64]$m.Groups[1].Value
            return [pscustomobject]@{
                SteamId64 = $id64
                AccountId = ($id64 - [UInt64]76561197960265728)
            }
        }
    }
    return $null
}

# ---------- ② 모드 받기 ----------
function Get-ModIds {
    $fallback = @($script:Config.workshopItems | ForEach-Object { [string]$_ })
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $body = 'collectioncount=1&publishedfileids%5B0%5D=' + [string]$script:Config.collectionId
        $r = Invoke-RestMethod -Method Post `
            -Uri 'https://api.steampowered.com/ISteamRemoteStorage/GetCollectionDetails/v1/' `
            -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 15
        $d = $r.response.collectiondetails[0]
        $ids = @($d.children | ForEach-Object { [string]$_.publishedfileid } |
            Where-Object { $_ -match '^\d+$' } | Select-Object -Unique)
        if ($ids.Count -gt 0) {
            Write-Log ("모드 목록: 스팀 모음집에서 {0}개 받음" -f $ids.Count)
            return [pscustomobject]@{ Ids = $ids; Source = 'steam' }
        }
        Write-Log '모드 목록: 스팀 응답에 항목이 없어 예비 목록 사용'
    }
    catch {
        Write-Log ("모드 목록: 스팀 조회 실패, 예비 목록 사용 ({0})" -f $_.Exception.Message)
    }
    return [pscustomobject]@{ Ids = $fallback; Source = 'config' }
}

function Get-Downloaded([string]$wsDir, $ids) {
    $n = 0
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($id in $ids) {
        $d = Join-Path $wsDir $id
        $ok = $false
        if (Test-Path -LiteralPath $d) {
            $f = Get-ChildItem -LiteralPath $d -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($f) { $ok = $true }
        }
        if ($ok) { $n++ } else { $missing.Add($id) }
    }
    return [pscustomobject]@{ Count = $n; Missing = $missing }
}

# ---------- ③ 버디 설치 ----------
function Find-BuddyFile([string]$root, [string]$name) {
    if (-not (Test-Path -LiteralPath $root)) { return $null }
    $all = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter $name -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) { return $null }
    $inLibs = @($all | Where-Object { $_.Directory.Name -eq 'libs' })
    if ($inLibs.Count -gt 0) { $all = $inLibs }
    $f = $all | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    return $f.FullName
}

function Test-SameFile([string]$a, [string]$b) {
    if (-not (Test-Path -LiteralPath $b)) { return $false }
    if ((Get-Item -LiteralPath $a).Length -ne (Get-Item -LiteralPath $b).Length) { return $false }
    $ha = (Get-FileHash -LiteralPath $a -Algorithm SHA256).Hash
    $hb = (Get-FileHash -LiteralPath $b -Algorithm SHA256).Hash
    return ($ha -eq $hb)
}

function Install-Buddy {
    Set-Row 3 'run' '버디 파일을 게임 폴더에 넣는 중…'
    $root = Join-Path $script:Game.WorkshopDir ([string]$script:Config.zombieBuddyId)
    $copied = 0
    foreach ($name in @('ZombieBuddy.jar', 'zbNative.dll')) {
        $src = Find-BuddyFile $root $name
        if (-not $src) {
            Write-Log ("③ 실패: {0} 을(를) {1} 아래에서 찾지 못함" -f $name, $root)
            Set-Row 3 'fail' '버디 파일을 못 찾았어요. [기록 복사]로 보내주세요.'
            return $false
        }
        $dst = Join-Path $script:Game.GameDir $name
        if (Test-SameFile $src $dst) {
            Write-Log ("③ {0}: 이미 같은 파일이 있음 ({1})" -f $name, $src)
            continue
        }
        try {
            Copy-Item -LiteralPath $src -Destination $dst -Force
            $copied++
            Write-Log ("③ {0}: 복사함 {1} -> {2}" -f $name, $src, $dst)
        }
        catch {
            Write-Log ("③ 실패: {0} 복사 오류 ({1})" -f $name, $_.Exception.Message)
            Set-Row 3 'fail' '좀보이드를 끄고 [다시 시도]를 눌러주세요.'
            return $false
        }
    }
    if ($copied -gt 0) { Set-Row 3 'ok' '완료 · 버디 파일을 게임 폴더에 넣었어요.' }
    else { Set-Row 3 'ok' '완료 · 이미 설치되어 있어요.' }
    return $true
}

# ---------- ④ 실행 옵션 ----------
$Latin1 = [System.Text.Encoding]::GetEncoding(28591)

function Get-LaunchInfo([string]$text, [string]$appId) {
    $target = @('*', 'software', 'valve', 'steam', 'apps', $appId)
    $rx = New-Object System.Text.RegularExpressions.Regex('"((?:\\.|[^"\\])*)"|\{|\}')
    $depth = 0
    $md = 0
    $key = $null
    $info = [pscustomobject]@{ AppsOpen = -1; BlockOpen = -1; ValIndex = -1; ValLength = 0; Value = '' }
    foreach ($m in $rx.Matches($text)) {
        $v = $m.Value
        if ($v -eq '{') {
            if ($md -eq $depth -and $depth -lt $target.Count -and $null -ne $key) {
                $t = $target[$depth]
                if ($t -eq '*' -or $t -ieq $key) { $md++ }
            }
            $depth++
            if ($md -eq $depth) {
                if ($depth -eq 5) { $info.AppsOpen = $m.Index }
                elseif ($depth -eq 6) { $info.BlockOpen = $m.Index }
            }
            $key = $null
        }
        elseif ($v -eq '}') {
            if ($md -eq $depth) {
                if ($depth -eq 6) { break }
                $md--
            }
            $depth--
            $key = $null
        }
        else {
            if ($null -eq $key) { $key = $m.Groups[1].Value }
            else {
                if ($md -eq 6 -and $depth -eq 6 -and $key -ieq 'LaunchOptions') {
                    $info.ValIndex  = $m.Groups[1].Index
                    $info.ValLength = $m.Groups[1].Length
                    $info.Value     = $m.Groups[1].Value
                }
                $key = $null
            }
        }
    }
    return $info
}

function Merge-Launch([string]$old, [string]$full) {
    $opt = ($full.Trim() -split '\s+')[0]
    $o = $old.Trim()
    if ($o -eq '') { return "$opt --" }
    $prefix = ''
    $rest = $o
    $i = $o.IndexOf('%command%')
    if ($i -ge 0) {
        $prefix = $o.Substring(0, $i + 9) + ' '
        $rest = $o.Substring($i + 9).Trim()
    }
    if ($rest -eq '') { return ($prefix + "$opt --") }
    if ($rest -match '(^|\s)--(\s|$)') { return ($prefix + "$opt " + $rest) }
    return ($prefix + "$opt -- " + $rest)
}

function Set-LaunchText([string]$text, $info, [string]$appId, [string]$newValue) {
    if ($info.ValIndex -ge 0) {
        return ($text.Substring(0, $info.ValIndex) + $newValue + $text.Substring($info.ValIndex + $info.ValLength))
    }
    if ($info.BlockOpen -ge 0) {
        $ins = "`n`t`t`t`t`t`t`"LaunchOptions`"`t`t`"$newValue`""
        return $text.Insert($info.BlockOpen + 1, $ins)
    }
    if ($info.AppsOpen -ge 0) {
        $ins = "`n`t`t`t`t`t`"$appId`"`n`t`t`t`t`t{`n`t`t`t`t`t`t`"LaunchOptions`"`t`t`"$newValue`"`n`t`t`t`t`t}"
        return $text.Insert($info.AppsOpen + 1, $ins)
    }
    return $null
}

function Get-ConfigTargets([string]$steam) {
    $list = New-Object System.Collections.Generic.List[string]
    $ud = Join-Path $steam 'userdata'
    $user = Find-LastUser $steam
    if ($user) {
        $p = Join-Path $ud ("{0}\config\localconfig.vdf" -f $user.AccountId)
        if (Test-Path -LiteralPath $p) { $list.Add($p) }
    }
    if ($list.Count -eq 0 -and (Test-Path -LiteralPath $ud)) {
        foreach ($d in (Get-ChildItem -LiteralPath $ud -Directory -ErrorAction SilentlyContinue)) {
            $p = Join-Path $d.FullName 'config\localconfig.vdf'
            if (Test-Path -LiteralPath $p) { $list.Add($p) }
        }
    }
    return @($list)
}

function Test-SteamRunning {
    return [bool](Get-Process -Name steam -ErrorAction SilentlyContinue)
}

function Stop-Steam([string]$steam) {
    if (-not (Test-SteamRunning)) { return $true }
    Start-Process -FilePath (Join-Path $steam 'steam.exe') -ArgumentList '-shutdown'
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 500
        [System.Windows.Forms.Application]::DoEvents()
        if (-not (Test-SteamRunning)) { break }
    }
    if (Test-SteamRunning) {
        Write-Log '④ 스팀이 30초 안에 꺼지지 않아 강제 종료'
        Stop-Process -Name steam -Force -ErrorAction SilentlyContinue
        Stop-Process -Name steamwebhelper -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 2
    return (-not (Test-SteamRunning))
}

function Set-LaunchOption {
    $appId = [string]$script:Config.appId
    $want  = [string]$script:Config.launchOption
    Set-Row 4 'run' '실행 옵션을 확인하는 중…'
    $targets = @(Get-ConfigTargets $script:Steam)
    if ($targets.Count -eq 0) {
        Write-Log '④ 실패: userdata 아래에서 localconfig.vdf 를 찾지 못함'
        Set-Row 4 'fail' '스팀 설정 파일을 못 찾았어요. [기록 복사]로 보내주세요.'
        return $false
    }
    $pending = New-Object System.Collections.Generic.List[string]
    $already = 0
    foreach ($path in $targets) {
        $info = Get-LaunchInfo ([System.IO.File]::ReadAllText($path, $Latin1)) $appId
        if ($info.Value -match 'zbNative') { $already++; Write-Log ("④ 이미 들어 있음: {0} = {1}" -f $path, $info.Value); continue }
        if ($info.BlockOpen -lt 0 -and $info.AppsOpen -lt 0) { Write-Log ("④ 구조를 찾지 못함: {0}" -f $path); continue }
        Write-Log ("④ 넣을 대상: {0} (현재 값: '{1}')" -f $path, $info.Value)
        $pending.Add($path)
    }
    if ($pending.Count -eq 0) {
        if ($already -gt 0) { Set-Row 4 'ok' '완료 · 이미 들어 있어요.'; return $true }
        Set-Row 4 'fail' '스팀 설정을 읽지 못했어요. [기록 복사]로 보내주세요.'
        return $false
    }
    if (Get-Process -Name ProjectZomboid64 -ErrorAction SilentlyContinue) {
        Write-Log '④ 멈춤: 좀보이드 실행 중'
        Set-Row 4 'fail' '좀보이드를 끄고 [다시 시도]를 눌러주세요.'
        return $false
    }
    if (Test-SteamRunning) {
        $msg = "실행 옵션을 넣으려면 스팀을 잠깐 껐다 켜야 해요.`n다른 게임이 켜져 있으면 먼저 꺼주세요.`n`n[확인]을 누르면 스팀을 껐다 켭니다."
        $a = [System.Windows.Forms.MessageBox]::Show($form, $msg, $Title,
            [System.Windows.Forms.MessageBoxButtons]::OKCancel, [System.Windows.Forms.MessageBoxIcon]::Information)
        if ($a -ne [System.Windows.Forms.DialogResult]::OK) {
            Write-Log '④ 멈춤: 스팀 종료 안내에서 취소'
            Set-Row 4 'fail' '멈췄어요. [다시 시도]를 누르면 이어서 해요.'
            return $false
        }
    }
    Set-Row 4 'run' '스팀을 끄는 중…'
    $wasRunning = Test-SteamRunning
    if (-not (Stop-Steam $script:Steam)) {
        Write-Log '④ 실패: 스팀이 꺼지지 않음'
        Set-Row 4 'fail' '스팀을 직접 종료한 뒤 [다시 시도]를 눌러주세요.'
        return $false
    }
    $ok = $true
    try {
        Set-Row 4 'run' '실행 옵션을 넣는 중…'
        foreach ($path in $pending) {
            $text = [System.IO.File]::ReadAllText($path, $Latin1)
            $info = Get-LaunchInfo $text $appId
            if ($info.Value -match 'zbNative') { continue }
            $newValue = Merge-Launch $info.Value $want
            $newText  = Set-LaunchText $text $info $appId $newValue
            if ($null -eq $newText) { Write-Log ("④ 실패: 넣을 위치 없음 {0}" -f $path); $ok = $false; continue }
            Copy-Item -LiteralPath $path -Destination ($path + '.gtcbak') -Force
            [System.IO.File]::WriteAllText($path, $newText, $Latin1)
            $check = Get-LaunchInfo ([System.IO.File]::ReadAllText($path, $Latin1)) $appId
            if ($check.Value -match 'zbNative') {
                Write-Log ("④ 넣음: {0} = {1}" -f $path, $check.Value)
            }
            else {
                Copy-Item -LiteralPath ($path + '.gtcbak') -Destination $path -Force
                Write-Log ("④ 실패: 넣은 뒤 확인이 안 되어 원본으로 되돌림 {0}" -f $path)
                $ok = $false
            }
        }
    }
    catch {
        Write-Log ("④ 오류: {0}" -f $_.Exception.Message)
        $ok = $false
    }
    finally {
        if ($wasRunning) { Start-Process -FilePath (Join-Path $script:Steam 'steam.exe') }
    }
    if (-not $ok) {
        Set-Row 4 'fail' '넣지 못했어요. [기록 복사]로 보내주세요.'
        return $false
    }
    Set-Row 4 'ok' '완료 · 실행 옵션을 넣었어요.'
    return $true
}

# ---------- ⑤ 서버 주소 ----------
function Show-Server {
    $name = [string]$script:Config.serverName
    $ip   = [string]$script:Config.serverIp
    $port = [string]$script:Config.serverPort
    Set-Row 5 'ok' ("{0} · IP {1} · 포트 {2}`n비밀번호는 곡천님께 받아서 직접 입력하세요." -f $name, $ip, $port)
    $btnCopyIp.Visible = $true
    $btnCopyPort.Visible = $true
    Write-Log ("⑤ 서버 주소 표시: {0}:{1}" -f $ip, $port)
}

# ---------- 창 ----------
$cText   = [System.Drawing.Color]::FromArgb(30, 30, 30)
$cSub    = [System.Drawing.Color]::FromArgb(110, 110, 110)
$cLine   = [System.Drawing.Color]::FromArgb(225, 225, 225)
$cBlue   = [System.Drawing.Color]::FromArgb(24, 95, 165)
$cGreen  = [System.Drawing.Color]::FromArgb(59, 109, 17)
$cRed    = [System.Drawing.Color]::FromArgb(163, 45, 45)
$fTitle  = New-Object System.Drawing.Font('Malgun Gothic', 10)
$fTitleB = New-Object System.Drawing.Font('Malgun Gothic', 10, [System.Drawing.FontStyle]::Bold)
$fSmall  = New-Object System.Drawing.Font('Malgun Gothic', 9)
$fIcon   = New-Object System.Drawing.Font('Segoe UI Symbol', 11)

$form = New-Object System.Windows.Forms.Form
$form.Text = $Title
$form.Font = $fTitle
$form.BackColor = [System.Drawing.Color]::White
$form.ClientSize = New-Object System.Drawing.Size(480, 432)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false

function Add-Label($x, $y, $w, $h, $text, $font, $color) {
    $l = New-Object System.Windows.Forms.Label
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    $l.Text = $text
    $l.Font = $font
    $l.ForeColor = $color
    $form.Controls.Add($l)
    return $l
}

function Add-Line($y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Location = New-Object System.Drawing.Point(16, $y)
    $l.Size = New-Object System.Drawing.Size(448, 1)
    $l.BackColor = $cLine
    $form.Controls.Add($l)
}

[void](Add-Label 16 14 448 22 '약 10~30분 걸려요. 중간에 스팀이 한 번 꺼졌다 켜져요.' $fSmall $cSub)

$script:Rows = @{}
function Add-Row($n, $y, $title, $detailHeight) {
    Add-Line $y
    $icon   = Add-Label 16 ($y + 9) 26 24 ([string][char]0x25CB) $fIcon $cSub
    $ttl    = Add-Label 46 ($y + 9) 418 22 $title $fTitle $cSub
    $detail = Add-Label 46 ($y + 31) 418 $detailHeight '대기' $fSmall $cSub
    $script:Rows[$n] = [pscustomobject]@{ Icon = $icon; Title = $ttl; Detail = $detail }
}

Add-Row 1 44  '1. 스팀·좀보이드 위치 찾기' 18
Add-Row 2 100 '2. 모드 받기' 36
Add-Row 3 204 '3. 좀보이드 버디 설치' 18
Add-Row 4 260 '4. 스팀 실행 옵션 넣기' 18
Add-Row 5 316 '5. 서버 주소 안내' 36
Add-Line 392

$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(46, 170)
$bar.Size = New-Object System.Drawing.Size(418, 8)
$bar.Minimum = 0
$bar.Maximum = 100
$bar.Visible = $false
$form.Controls.Add($bar)
$countLabel = Add-Label 46 181 418 18 '' $fSmall $cSub

function New-Button($x, $w, $text) {
    $b = New-Object System.Windows.Forms.Button
    $b.Location = New-Object System.Drawing.Point($x, 398)
    $b.Size = New-Object System.Drawing.Size($w, 28)
    $b.Text = $text
    $b.Font = $fSmall
    $form.Controls.Add($b)
    return $b
}
$btnLog    = New-Button 16 90 '기록 복사'
$btnCancel = New-Button 268 80 '취소'
$btnMain   = New-Button 354 110 '설치 시작'

function New-CopyButton($x, $w, $text) {
    $b = New-Object System.Windows.Forms.Button
    $b.Location = New-Object System.Drawing.Point($x, 321)
    $b.Size = New-Object System.Drawing.Size($w, 24)
    $b.Text = $text
    $b.Font = $fSmall
    $b.Visible = $false
    $form.Controls.Add($b)
    $b.BringToFront()
    return $b
}
$btnCopyIp   = New-CopyButton 300 78 'IP 복사'
$btnCopyPort = New-CopyButton 382 82 '포트 복사'

function Set-Row($n, [string]$state, $detail) {
    $r = $script:Rows[$n]
    switch ($state) {
        'wait' { $r.Icon.Text = [string][char]0x25CB; $r.Icon.ForeColor = $cSub;   $r.Title.Font = $fTitle;  $r.Title.ForeColor = $cSub }
        'run'  { $r.Icon.Text = [string][char]0x25B6; $r.Icon.ForeColor = $cBlue;  $r.Title.Font = $fTitleB; $r.Title.ForeColor = $cText }
        'ok'   { $r.Icon.Text = [string][char]0x2714; $r.Icon.ForeColor = $cGreen; $r.Title.Font = $fTitle;  $r.Title.ForeColor = $cText }
        'fail' { $r.Icon.Text = [string][char]0x2716; $r.Icon.ForeColor = $cRed;   $r.Title.Font = $fTitleB; $r.Title.ForeColor = $cText }
    }
    if ($null -ne $detail) { $r.Detail.Text = [string]$detail }
    if ($state -eq 'fail') { $r.Detail.ForeColor = $cRed } else { $r.Detail.ForeColor = $cSub }
    $form.Refresh()
}

function Set-Count($count, $total) {
    $bar.Visible = $true
    if ($total -gt 0) { $bar.Value = [int][Math]::Floor(100 * $count / $total) } else { $bar.Value = 0 }
    $countLabel.Text = ("{0}개 중 {1}개 받음" -f $total, $count)
}

function Stop-Install([string]$mainText) {
    $script:Phase = 'idle'
    $timer.Stop()
    $btnMain.Enabled = $true
    $btnMain.Text = $mainText
}

function Complete-Mods {
    $timer.Stop()
    $script:Phase = 'running'
    Set-Row 2 'ok' ("완료 · 모드 {0}개를 모두 받았어요." -f $script:Total)
    Write-Log ("② 완료: {0}/{1}" -f $script:Total, $script:Total)
    $ok = Install-Buddy
    if (-not $ok) { Stop-Install '다시 시도'; return }
    $ok = Set-LaunchOption
    if (-not $ok) { Stop-Install '다시 시도'; return }
    Show-Server
    $script:Phase = 'done'
    $btnCancel.Enabled = $false
    $btnMain.Enabled = $true
    $btnMain.Text = '닫기'
    Write-Log '설치 완료 (①~⑤)'
    $msg = "설치가 끝났어요.`n`n" +
           "1. 좀보이드를 실행하세요. ZombieBuddy 승인 창이 뜨면 허용을 누르세요.`n" +
           "2. 참가 → 5번 칸의 IP와 포트를 입력하세요.`n" +
           "3. 서버 비밀번호는 곡천님께 받아서 입력하세요."
    [System.Windows.Forms.MessageBox]::Show($form, $msg, $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
}

function Start-Install {
    $btnMain.Enabled = $false
    $btnMain.Text = '설치 중…'
    $script:Phase = 'running'

    # ① 위치 찾기
    Set-Row 1 'run' '찾는 중…'
    $steam = Find-Steam
    $game  = $null
    if ($steam) { $game = Find-Game $steam ([string]$script:Config.appId) }
    if (-not $steam -or -not $game) {
        Write-Log ("① 실패: 스팀={0} 좀보이드 찾음={1}" -f $steam, ($null -ne $game))
        Set-Row 1 'fail' '못 찾았어요. 좀보이드를 한 번 실행하고 다시 눌러주세요.'
        Stop-Install '다시 시도'
        return
    }
    $script:Game = $game
    $script:Steam = $steam
    $user = Find-LastUser $steam
    Write-Log ("① 스팀 폴더: {0}" -f $steam)
    Write-Log ("① 좀보이드 폴더: {0}" -f $game.GameDir)
    Write-Log ("① 창작마당 폴더: {0}" -f $game.WorkshopDir)
    if ($user) { Write-Log ("① 마지막 로그인 계정 번호: {0}" -f $user.AccountId) } else { Write-Log '① 마지막 로그인 계정: 찾지 못함' }
    Set-Row 1 'ok' '완료'

    # ② 모드 받기
    Set-Row 2 'run' '모드 목록을 확인하는 중…'
    $list = Get-ModIds
    $script:Ids   = @($list.Ids)
    $script:Total = $script:Ids.Count
    if ($script:Total -eq 0) {
        Write-Log '② 실패: 모드 목록이 비어 있음'
        Set-Row 2 'fail' '모드 목록을 받지 못했어요. 인터넷 연결을 확인하고 다시 눌러주세요.'
        Stop-Install '다시 시도'
        return
    }
    $res = Get-Downloaded $game.WorkshopDir $script:Ids
    Set-Count $res.Count $script:Total
    Write-Log ("② 시작: {0}/{1} (목록 출처: {2})" -f $res.Count, $script:Total, $list.Source)
    if ($res.Count -ge $script:Total) { Complete-Mods; return }

    Start-Process ('steam://url/CommunityFilePage/' + [string]$script:Config.collectionId)
    Set-Row 2 'run' "스팀에 열린 모음집 페이지에서 초록색 '모두 구독'을 눌러주세요."
    $script:LastCount  = $res.Count
    $script:LastChange = Get-Date
    $script:Phase = 'waiting'
    $timer.Start()
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $PollSeconds * 1000
$timer.Add_Tick({
    if ($script:Phase -ne 'waiting') { return }
    try {
        $res = Get-Downloaded $script:Game.WorkshopDir $script:Ids
        Set-Count $res.Count $script:Total
        if ($res.Count -ne $script:LastCount) { $script:LastCount = $res.Count; $script:LastChange = Get-Date }
        if ($res.Count -ge $script:Total) { Complete-Mods; return }

        if (((Get-Date) - $script:LastChange).TotalMinutes -ge $StallMinutes) {
            $timer.Stop()
            $left = $script:Total - $res.Count
            Write-Log ("② 멈춤: {0}/{1}, 못 받은 번호: {2}" -f $res.Count, $script:Total, ($res.Missing -join ','))
            $msg = ("{0}분 동안 모드 {1}개가 받아지지 않았어요.`n`n" -f $StallMinutes, $left) +
                   "스팀 라이브러리 → 다운로드에서 일시 중지된 항목이 없는지, '모두 구독'을 눌렀는지 확인해 주세요.`n`n" +
                   "[예] 계속 기다리기`n[아니요] 여기서 멈추기 (같은 파일을 다시 실행하면 이어서 진행돼요)"
            $a = [System.Windows.Forms.MessageBox]::Show($form, $msg, $Title,
                [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($a -eq [System.Windows.Forms.DialogResult]::Yes) {
                $script:LastChange = Get-Date
                $timer.Start()
            }
            else {
                Set-Row 2 'fail' ("모드 {0}개를 받지 못했어요. [기록 복사]를 눌러 곡천님께 보내주세요." -f $left)
                Stop-Install '다시 시도'
            }
        }
    }
    catch {
        Write-Log ("② 오류: {0}" -f $_.Exception.Message)
        Set-Row 2 'fail' '확인 중 오류가 났어요. [기록 복사]를 눌러 곡천님께 보내주세요.'
        Stop-Install '다시 시도'
    }
})

$btnMain.Add_Click({
    if ($script:Phase -eq 'done') { $form.Close(); return }
    try { Start-Install }
    catch {
        Write-Log ("오류: {0}" -f $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($form, "예상하지 못한 오류가 났어요.`n[기록 복사]를 눌러 곡천님께 보내주세요.", $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        Stop-Install '다시 시도'
    }
})
$btnCancel.Add_Click({ $form.Close() })
$btnCopyIp.Add_Click({
    try { [System.Windows.Forms.Clipboard]::SetText([string]$script:Config.serverIp); $btnCopyIp.Text = '복사됨' } catch { $btnCopyIp.Text = '복사 실패' }
})
$btnCopyPort.Add_Click({
    try { [System.Windows.Forms.Clipboard]::SetText([string]$script:Config.serverPort); $btnCopyPort.Text = '복사됨' } catch { $btnCopyPort.Text = '복사 실패' }
})
$btnLog.Add_Click({
    $t = ''
    if (Test-Path -LiteralPath $LogPath) { $t = Read-Text $LogPath }
    if ([string]::IsNullOrWhiteSpace($t)) { $t = '기록이 아직 없어요.' }
    try {
        [System.Windows.Forms.Clipboard]::SetText($t)
        $btnLog.Text = '복사됨'
    }
    catch { $btnLog.Text = '복사 실패' }
})
$form.Add_FormClosing({ $timer.Stop(); Write-Log ("창 닫힘 (상태: {0})" -f $script:Phase) })

# ---------- 시작 ----------
$script:Phase = 'idle'
try {
    Write-Log '--- 시작 (v2 3층: 5단계 전체) ---'
    $script:Config = Get-Content -LiteralPath (Join-Path $WorkDir 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
}
catch {
    Write-Log ("설정 읽기 실패: {0}" -f $_.Exception.Message)
    [System.Windows.Forms.MessageBox]::Show("설정 파일을 읽지 못했어요.`n인터넷 연결을 확인하고 GTC_Setup.bat을 다시 실행해 주세요.", $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    exit 1
}
[void]$form.ShowDialog()
exit 0
