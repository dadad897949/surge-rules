#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Windows 开发与 REA (morluto/rea) 逆向分析环境半离线一键安装脚本（管理员 PowerShell 运行）。
.DESCRIPTION
    1. 离线安装基础运行库、Node.js 26、Python 3.13、完整 JDK 21、.NET 10、LLVM、Git、PowerShell 7、uv、ripgrep 等。
    2. 自动检测并部署当前目录中的可选 REA 扩展离线包：
       - ghidra_12.1*.zip  -> 解压到 C:\tools\ghidra 并设置系统级 GHIDRA_INSTALL_DIR（原生二进制反编译）
       - jadx-*.zip        -> 解压到 C:\tools\jadx 并加入 PATH（Android APK 分析）
       - wabt-*.zip        -> 提取 wasm-validate / wasm-objdump / wasm2wat 到 C:\tools（WebAssembly 分析）
       - jq*.exe / jq*.zip -> 部署 jq.exe 到 C:\tools（REA 大型 JSON 证据视图投影）
    3. 联网收尾：安装 corepack + 激活 pnpm、更新 Rust stable、全局安装 ilspycmd。
.PARAMETER Proxy
    HTTP/HTTPS 代理地址，默认 http://127.0.0.1:7890。联网下载强制走代理不回退直连；端口不可达时不写入死代理，跳过全部联网步骤并报错（离线部分照常装）。
.PARAMETER NoProxy
    禁用代理并清除已写入的用户/WinINET/WinHTTP/npm/git 代理配置，全程直连。
.PARAMETER SkipOnline
    跳过所有需联网的步骤（VS Build Tools、Rust、pnpm、ilspycmd）。
.PARAMETER SkipRea
    仅安装基础开发环境，跳过 REA 可选扩展配置。
#>
[CmdletBinding()]
param(
    [string]$Proxy = 'http://127.0.0.1:7890',
    [switch]$NoProxy,
    [switch]$SkipOnline,
    [switch]$SkipRea
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$ToolsDir  = 'C:\tools'
$script:Failures       = [System.Collections.Generic.List[string]]::new()
$script:RebootRequired = $false
$script:ActiveProxy    = $null

# 单一数据源：必选离线安装包清单
$Installers = @(
    @{ Name = 'VC++ x64';         File = 'vc_redist.x64.exe';                          Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'VC++ x86';         File = 'vc_redist.x86.exe';                          Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'VS Build Tools';   File = 'vs_BuildTools.exe';                          Type = 'Exe'; Args = '--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended';  Online = $true  }
    @{ Name = 'Node.js 26';       File = 'node-v26.15.0-x64.msi';                      Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'Python 3.13';      File = 'python-3.13.17-amd64.exe';                   Type = 'Exe'; Args = '/quiet InstallAllUsers=1 PrependPath=1 Include_launcher=1 Include_pip=1';                          Online = $false }
    @{ Name = 'Temurin JDK 21';   File = 'temurin-jdk21-x64.msi';                      Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = '.NET SDK 10';      File = 'dotnet-sdk-10.0-win-x64.exe';                Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'Rustup';           File = 'rustup-init.exe';                            Type = 'Exe'; Args = '-y';                                                                                             Online = $true  }
    @{ Name = 'LLVM 23';          File = 'LLVM-23.1.7-win64.msi';                      Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'PowerShell 7';     File = 'PowerShell-7.6.11-win-x64.msi';              Type = 'Msi'; Args = 'ADD_PATH=1';                                                                                     Online = $false }
    @{ Name = 'Git';              File = 'Git-2.56.1.2-64-bit.exe';                    Type = 'Exe'; Args = '/VERYSILENT /NORESTART';                                                                         Online = $false }
    @{ Name = '7-Zip';            File = '7z2606-x64.exe';                             Type = 'Exe'; Args = '/S';                                                                                             Online = $false }
    @{ Name = 'uv';               File = 'uv-x86_64-pc-windows-msvc.zip';              Type = 'Zip'; Binaries = @('uv.exe', 'uvx.exe');                                                                       Online = $false }
    @{ Name = 'ripgrep';          File = 'ripgrep-16.0.0-x86_64-pc-windows-msvc.zip';  Type = 'Zip'; Binaries = @('rg.exe');                                                                                  Online = $false }
)

$WingetPackages = @(
    'Microsoft.VCLibs.x64.14.00.Desktop.appx'
    'Microsoft.UI.Xaml.2.8.x64.appx'
    'winget.msixbundle'
)

#region 基础工具函数

function Write-Info([string]$Msg) { Write-Host "[INFO] $Msg" -ForegroundColor Cyan }
function Write-Ok([string]$Msg)   { Write-Host "[ OK ] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "[WARN] $Msg" -ForegroundColor Yellow }
function Write-Skip([string]$Msg) { Write-Host "[SKIP] $Msg" -ForegroundColor DarkGray }
function Write-Fail([string]$Msg) { Write-Host "[FAIL] $Msg" -ForegroundColor Red }

function Record-Failure([string]$Step, [string]$Reason) {
    $entry = "$Step : $Reason"
    $script:Failures.Add($entry)
    Write-Fail $entry
}

function Test-ProxyReachable([string]$ProxyUrl) {
    try {
        $uri = [System.Uri]$ProxyUrl
        $tcp = [System.Net.Sockets.TcpClient]::new()
        try {
            $ar = $tcp.BeginConnect($uri.Host, $uri.Port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(1500, $false) -and $tcp.Connected) {
                $tcp.EndConnect($ar)
                return $true
            }
            return $false
        } finally {
            $tcp.Close()
        }
    } catch {
        return $false
    }
}

function Send-EnvironmentChange {
    try {
        if (-not ('Win32.NativeMethods' -as [type])) {
            Add-Type -Namespace 'Win32' -Name 'NativeMethods' -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(
    IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam,
    uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
        }
        $result = [UIntPtr]::Zero
        [void][Win32.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 0x0002, 5000, [ref]$result)
    } catch {
        Write-Warn "广播环境变量变更失败（新终端可能需要注销/重启生效）: $($_.Exception.Message)"
    }
}

function Add-MachinePathEntry([string[]]$Entries) {
    $envKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
    $changed = $false
    try {
        $raw     = $envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $seen    = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $current = [System.Collections.Generic.List[string]]::new()

        if ($raw) {
            foreach ($seg in ($raw -split ';')) {
                $trimmed = $seg.Trim()
                if ($trimmed -and $seen.Add($trimmed.TrimEnd('\'))) {
                    $current.Add($trimmed)
                }
            }
        }

        foreach ($entry in $Entries) {
            if (-not $entry) { continue }
            $trimmed = $entry.Trim()
            if ($trimmed -and $seen.Add($trimmed.TrimEnd('\'))) {
                $current.Add($trimmed)
                $changed = $true
            }
        }

        if ($changed) {
            $envKey.SetValue('Path', ($current -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
        }
    } finally {
        if ($envKey) { $envKey.Close() }
    }

    if ($changed) {
        Send-EnvironmentChange
    }
}

function Sync-SessionPath {
    $parts = @(
        [System.Environment]::GetEnvironmentVariable('Path', 'Machine')
        [System.Environment]::GetEnvironmentVariable('Path', 'User')
        (Join-Path $env:USERPROFILE '.cargo\bin')
        (Join-Path $env:USERPROFILE '.dotnet\tools')
        (Join-Path $env:APPDATA 'npm')
        $ToolsDir
        (Join-Path $ToolsDir 'jadx\bin')
        'C:\Program Files\LLVM\bin'
        'C:\Program Files\nodejs'
        'C:\Program Files\7-Zip'
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps')
    ) -join ';'

    $seen   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unique = [System.Collections.Generic.List[string]]::new()
    foreach ($seg in ($parts -split ';')) {
        $trimmed = $seg.Trim()
        if ($trimmed -and $seen.Add($trimmed.TrimEnd('\'))) {
            $unique.Add($trimmed)
        }
    }
    $env:Path = $unique -join ';'
}

function Invoke-InstallerProcess([string]$Name, [string]$FilePath, [string]$ArgumentList) {
    Write-Info "安装 $Name ..."
    try {
        $p = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -Wait -NoNewWindow -PassThru
        $retry = 0
        while ($p.ExitCode -eq 1618 -and $retry -lt 3) {
            $retry++
            Write-Warn "$Name 遇到另一安装进行中 (1618)，等 15 秒重试 ($retry/3) ..."
            Start-Sleep -Seconds 15
            $p = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -Wait -NoNewWindow -PassThru
        }
        if ($p.ExitCode -eq 1638) {
            Write-Warn "$Name 系统已有另一版本 (1638)，按已安装处理"
        } elseif ($p.ExitCode -in 3010, 1641) {
            $script:RebootRequired = $true
            Write-Warn "$Name 安装完成，需要重启生效 (ExitCode=$($p.ExitCode))"
        } elseif ($p.ExitCode -ne 0) {
            Record-Failure $Name "退出码 $($p.ExitCode)"
        } else {
            Write-Ok "$Name 安装完成"
        }
    } catch {
        Record-Failure $Name $_.Exception.Message
    }
}

function Install-ZipTool([string]$Name, [string]$ZipPath, [string[]]$Binaries) {
    Write-Info "解压安装 $Name ..."
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("dev-install-" + [System.Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force -Path $ToolsDir, $tmp | Out-Null
        Expand-Archive -Path $ZipPath -DestinationPath $tmp -Force
        foreach ($bin in $Binaries) {
            $found = Get-ChildItem -Path $tmp -Filter $bin -File -Recurse | Select-Object -First 1
            if (-not $found) {
                throw "压缩包中未找到 $bin"
            }
            Copy-Item -Path $found.FullName -Destination (Join-Path $ToolsDir $bin) -Force
        }
        Write-Ok "$Name 已部署到 $ToolsDir"
    } catch {
        Record-Failure $Name $_.Exception.Message
    } finally {
        if (Test-Path $tmp) { Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Install-ZipDirectory([string]$Name, [string]$ZipPath, [string]$TargetDir, [string]$MarkerRelativePath) {
    Write-Info "解压部署 $Name -> $TargetDir ..."
    # 在目标同盘创建临时目录，避免 %TEMP% 位于其他盘符时 Move-Item 跨卷失败
    $parentDir = Split-Path -Parent $TargetDir
    $tmp = Join-Path $parentDir (".tmp-" + [System.Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force -Path $parentDir, $tmp | Out-Null
        Expand-Archive -Path $ZipPath -DestinationPath $tmp -Force

        # 若压缩包顶层仅含单一目录则自动剥离一层，避免套娃目录
        $topItems = @(Get-ChildItem -Path $tmp)
        $srcRoot  = if ($topItems.Count -eq 1 -and $topItems[0].PSIsContainer) { $topItems[0].FullName } else { $tmp }

        if ($MarkerRelativePath -and -not (Test-Path (Join-Path $srcRoot $MarkerRelativePath))) {
            throw "解压后未找到预期文件: $MarkerRelativePath"
        }
        if (Test-Path $TargetDir) {
            Remove-Item -Path $TargetDir -Recurse -Force
        }
        Move-Item -Path $srcRoot -Destination $TargetDir
        Write-Ok "$Name 已部署到 $TargetDir"
        return $true
    } catch {
        Record-Failure $Name $_.Exception.Message
        return $false
    } finally {
        if (Test-Path $tmp) { Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-External([string]$Label, [scriptblock]$Command) {
    Write-Info $Label
    try {
        $global:LASTEXITCODE = 0
        & $Command
        if ($LASTEXITCODE -ne 0) {
            Record-Failure $Label "退出码 $LASTEXITCODE"
        }
    } catch {
        Record-Failure $Label $_.Exception.Message
    }
}

function Set-PwshUtf8Profile {
    $docsDir     = [Environment]::GetFolderPath('MyDocuments')
    $profileDir  = Join-Path $docsDir 'PowerShell'
    $profilePath = Join-Path $profileDir 'Microsoft.PowerShell_profile.ps1'
    $startMarker = '# >>> dev-env utf8 >>>'
    $endMarker   = '# <<< dev-env utf8 <<<'
    $block = @"
$startMarker
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
`$OutputEncoding = [System.Text.Encoding]::UTF8
`$PSDefaultParameterValues['Out-File:Encoding'] = 'utf8'
$endMarker
"@

    New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    $existing = if (Test-Path $profilePath) { Get-Content -Path $profilePath -Raw -Encoding UTF8 } else { '' }
    if ($existing -and ($existing -match [regex]::Escape($startMarker)) -and ($existing -match [regex]::Escape($endMarker))) {
        $pattern = "(?s)" + [regex]::Escape($startMarker) + ".*?" + [regex]::Escape($endMarker)
        $updated = [regex]::Replace($existing, $pattern, $block.Replace('$', '$$'))
    } elseif ($existing) {
        $updated = $existing.TrimEnd() + "`r`n`r`n" + $block + "`r`n"
    } else {
        $updated = $block + "`r`n"
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($profilePath, $updated, $utf8NoBom)
    Write-Ok "PowerShell 7 UTF-8 Profile 已更新（保留原有配置）: $profilePath"
}

#endregion

#region 1. 前置校验

$requiredFiles = $Installers | Where-Object { -not ($SkipOnline -and $_.Online) } | ForEach-Object { $_.File }
$missing = @($requiredFiles | Where-Object { -not (Test-Path (Join-Path $ScriptDir $_)) })
if ($missing.Count -gt 0) {
    Write-Fail "当前目录缺少必选安装包: $($missing -join ', ')"
    Write-Fail "请在离线包解压目录中运行本脚本（当前目录: $ScriptDir）"
    exit 1
}

#endregion

#region 2. 代理探测与配置

if (-not $NoProxy -and -not $SkipOnline -and $Proxy) {
    if (Test-ProxyReachable $Proxy) {
        $script:ActiveProxy = $Proxy
        [System.Environment]::SetEnvironmentVariable('HTTP_PROXY',  $Proxy, 'User')
        [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Proxy, 'User')
        $env:HTTP_PROXY  = $Proxy
        $env:HTTPS_PROXY = $Proxy

        # 国外官方源，经代理下载
        $env:RUSTUP_DIST_SERVER    = 'https://static.rust-lang.org'
        $env:RUSTUP_UPDATE_ROOT    = 'https://static.rust-lang.org/rustup'
        $env:COREPACK_NPM_REGISTRY = 'https://registry.npmjs.org'

        # corepack >=0.35 需此开关才认 HTTP(S)_PROXY；NO_PROXY 防本地服务被塞进代理
        $env:NODE_USE_ENV_PROXY = '1'
        [System.Environment]::SetEnvironmentVariable('NODE_USE_ENV_PROXY', '1', 'User')
        $env:NO_PROXY = 'localhost,127.0.0.1'
        [System.Environment]::SetEnvironmentVariable('NO_PROXY', 'localhost,127.0.0.1', 'User')

        Write-Ok "代理可用，已启用: $Proxy"

        # VS 安装器走 WinINET/WinHTTP 系统代理，补齐两处并配置本地绕过
        $proxyHostPort = ([System.Uri]$Proxy).Authority
        $inetKey = $null
        try {
            $inetKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Internet Settings', $true)
            $inetKey.SetValue('ProxyEnable', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
            $inetKey.SetValue('ProxyServer', $proxyHostPort, [Microsoft.Win32.RegistryValueKind]::String)
            $inetKey.SetValue('ProxyOverride', 'localhost;127.0.0.1;<local>', [Microsoft.Win32.RegistryValueKind]::String)
            & netsh winhttp set proxy "proxy-server=$proxyHostPort" 'bypass-list=<local>;localhost;127.0.0.1' | Out-Null
            Write-Ok "系统代理 (WinINET/WinHTTP) 已指向 $proxyHostPort（含本地绕过）"
        } catch {
            Record-Failure '系统代理设置' $_.Exception.Message
        } finally {
            if ($inetKey) { $inetKey.Close() }
        }
    } else {
        # 代理不可达时不写入死代理到用户环境变量，跳过联网步骤但照常安装离线部分
        $SkipOnline = $true
        Record-Failure '代理' "$Proxy 不可达，未写入代理并已跳过全部联网步骤（VS/Rust/pnpm/ilspycmd），离线部分照常安装；确认 FlClash 已开且端口正确后重跑"
    }
} elseif ($NoProxy) {
    # 清掉上次运行留下的用户与系统代理配置，保证真直连
    foreach ($v in 'HTTP_PROXY','HTTPS_PROXY','NODE_USE_ENV_PROXY','NO_PROXY') {
        [System.Environment]::SetEnvironmentVariable($v, $null, 'User')
        Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue
    }
    $inetKey = $null
    try {
        $inetKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Internet Settings', $true)
        if ($inetKey) {
            $inetKey.SetValue('ProxyEnable', 0, [Microsoft.Win32.RegistryValueKind]::DWord)
        }
        & netsh winhttp reset proxy | Out-Null
        Write-Ok "已清除用户环境变量及系统 WinINET/WinHTTP 代理，使用直连"
    } catch {
        Write-Warn "清理系统代理失败: $($_.Exception.Message)"
    } finally {
        if ($inetKey) { $inetKey.Close() }
    }
    $script:ActiveProxy = $null
}

#endregion

#region 3. 可选：补装 winget 离线包（自动识别 x64 WindowsAppRuntime 依赖）

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    $missingWinget = @($WingetPackages | Where-Object { -not (Test-Path (Join-Path $ScriptDir $_)) })
    if ($missingWinget.Count -gt 0) {
        Write-Warn "系统缺少 winget，且目录缺少离线包 ($($missingWinget -join ', '))，已跳过 winget 安装"
    } else {
        Write-Info "系统缺少 winget，正在安装离线依赖与包体 ..."
        $extraRuntime = @(
            Get-ChildItem -Path $ScriptDir -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'Microsoft.WindowsAppRuntime*x64*' -and $_.Extension -in '.appx', '.msix' } |
                ForEach-Object { $_.Name }
        )
        foreach ($pkg in ($WingetPackages[0..1] + $extraRuntime + $WingetPackages[2])) {
            try {
                Add-AppxPackage -Path (Join-Path $ScriptDir $pkg)
            } catch {
                if ($_.Exception.Message -match '0x80073D06|higher version|更高版本') {
                    Write-Warn "winget 依赖 $pkg 系统已有更高版本，跳过"
                } else {
                    Record-Failure "winget ($pkg)" $_.Exception.Message
                }
            }
        }
        Sync-SessionPath
    }
}

#endregion

#region 4. 安装必选离线/半离线组件

foreach ($item in $Installers) {
    if ($SkipOnline -and $item.Online) {
        Write-Warn "跳过需联网组件: $($item.Name)"
        continue
    }

    $fullPath = Join-Path $ScriptDir $item.File
    switch ($item.Type) {
        'Exe' { Invoke-InstallerProcess -Name $item.Name -FilePath $fullPath -ArgumentList $item.Args }
        'Msi' {
            $msiArgs = if ($item.Args) { "/i `"$fullPath`" /qn /norestart $($item.Args)" } else { "/i `"$fullPath`" /qn /norestart" }
            Invoke-InstallerProcess -Name $item.Name -FilePath 'msiexec.exe' -ArgumentList $msiArgs
        }
        'Zip' { Install-ZipTool -Name $item.Name -ZipPath $fullPath -Binaries $item.Binaries }
    }
}

#endregion

#region 5. 可选：部署 REA (morluto/rea) 扩展离线工具

$extraMachinePaths = [System.Collections.Generic.List[string]]::new()
$extraMachinePaths.Add($ToolsDir)
$extraMachinePaths.Add('C:\Program Files\LLVM\bin')
$extraMachinePaths.Add('C:\Program Files\7-Zip')

if (-not $SkipRea) {
    New-Item -ItemType Directory -Force -Path $ToolsDir | Out-Null

    # 5.1 Ghidra 12.1.x（REA 原生二进制反编译依赖，需匹配 12.1.x 并配置 GHIDRA_INSTALL_DIR）
    $ghidraDir = Join-Path $ToolsDir 'ghidra'
    $ghidraZip = Get-ChildItem -Path $ScriptDir -Filter 'ghidra_12.1*.zip' -File -ErrorAction SilentlyContinue |
                 Sort-Object Name -Descending | Select-Object -First 1
    if ($ghidraZip) {
        if (Install-ZipDirectory -Name 'Ghidra 12.1.x' -ZipPath $ghidraZip.FullName -TargetDir $ghidraDir -MarkerRelativePath 'support\analyzeHeadless.bat') {
            [System.Environment]::SetEnvironmentVariable('GHIDRA_INSTALL_DIR', $ghidraDir, 'Machine')
            $env:GHIDRA_INSTALL_DIR = $ghidraDir
            Write-Ok "已设置 GHIDRA_INSTALL_DIR=$ghidraDir"
        }
    } elseif (Test-Path (Join-Path $ghidraDir 'support\analyzeHeadless.bat')) {
        [System.Environment]::SetEnvironmentVariable('GHIDRA_INSTALL_DIR', $ghidraDir, 'Machine')
        $env:GHIDRA_INSTALL_DIR = $ghidraDir
        Write-Ok "检测到现有 Ghidra，已确保 GHIDRA_INSTALL_DIR=$ghidraDir"
    } else {
        Write-Skip "未发现 ghidra_12.1*.zip（如需 REA 原生二进制反编译，将 Ghidra 12.1.x zip 放入同目录重跑即可）"
    }

    # 5.2 JADX（REA Android APK 分析依赖）
    $jadxDir = Join-Path $ToolsDir 'jadx'
    $jadxZip = Get-ChildItem -Path $ScriptDir -Filter 'jadx-*.zip' -File -ErrorAction SilentlyContinue |
               Sort-Object Name -Descending | Select-Object -First 1
    if ($jadxZip) {
        if (Install-ZipDirectory -Name 'JADX' -ZipPath $jadxZip.FullName -TargetDir $jadxDir -MarkerRelativePath 'bin\jadx.bat') {
            $extraMachinePaths.Add((Join-Path $jadxDir 'bin'))
        }
    } elseif (Test-Path (Join-Path $jadxDir 'bin\jadx.bat')) {
        $extraMachinePaths.Add((Join-Path $jadxDir 'bin'))
    } else {
        Write-Skip "未发现 jadx-*.zip（如需 REA 分析 Android APK，放入同目录重跑即可）"
    }

    # 5.3 WABT（REA WebAssembly 静态检查：wasm-validate / wasm-objdump / wasm2wat）
    $wabtZip = Get-ChildItem -Path $ScriptDir -Filter 'wabt-*.zip' -File -ErrorAction SilentlyContinue |
               Sort-Object Name -Descending | Select-Object -First 1
    if ($wabtZip) {
        Install-ZipTool -Name 'WABT (WebAssembly)' -ZipPath $wabtZip.FullName -Binaries @('wasm-validate.exe', 'wasm-objdump.exe', 'wasm2wat.exe')
    } else {
        Write-Skip "未发现 wabt-*.zip（如需 REA 静态检查 WASM，放入同目录重跑即可）"
    }

    # 5.4 jq（REA 官方文档投影大型 JSON 证据视图用）
    $jqExe = Get-ChildItem -Path $ScriptDir -Filter 'jq*.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    $jqZip = Get-ChildItem -Path $ScriptDir -Filter 'jq*.zip' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($jqExe) {
        try {
            Copy-Item -Path $jqExe.FullName -Destination (Join-Path $ToolsDir 'jq.exe') -Force
            Write-Ok "jq 已部署到 $ToolsDir\jq.exe"
        } catch {
            Record-Failure 'jq' $_.Exception.Message
        }
    } elseif ($jqZip) {
        Install-ZipTool -Name 'jq' -ZipPath $jqZip.FullName -Binaries @('jq.exe')
    } else {
        Write-Skip "未发现 jq*.exe / jq*.zip（建议放入，便于配合 rea inspect-analysis-view 裁剪大 JSON 证据）"
    }
}

#endregion

#region 6. 环境变量与 JAVA_HOME（完整 JDK 21，含 javac）配置

$jdk = Get-ChildItem -Path 'C:\Program Files\Eclipse Adoptium' -Directory -Filter 'jdk-21*' -ErrorAction SilentlyContinue |
       Sort-Object Name -Descending | Select-Object -First 1
if ($jdk) {
    [System.Environment]::SetEnvironmentVariable('JAVA_HOME', $jdk.FullName, 'Machine')
    $env:JAVA_HOME = $jdk.FullName
    $extraMachinePaths.Add((Join-Path $jdk.FullName 'bin'))
    if (Test-Path (Join-Path $jdk.FullName 'bin\javac.exe')) {
        Write-Ok "已设置完整 JDK 21: JAVA_HOME=$($jdk.FullName)"
    } else {
        Write-Warn "JAVA_HOME=$($jdk.FullName) 未检测到 javac.exe，Ghidra/JADX 需要完整 64 位 JDK 21"
    }
} else {
    Write-Warn "未检测到 Eclipse Adoptium JDK 21 目录，跳过 JAVA_HOME 设置"
}

Add-MachinePathEntry -Entries $extraMachinePaths.ToArray()
Sync-SessionPath

#endregion

#region 7. 联网收尾：npm / pnpm / git / Rust / ilspycmd

if (-not $SkipOnline) {
    if (Get-Command npm -ErrorAction SilentlyContinue) {
        if ($NoProxy) {
            Invoke-External '清除 npm proxy' { npm config delete proxy; npm config delete https-proxy; $global:LASTEXITCODE = 0 }
        }
        if ($script:ActiveProxy) {
            Invoke-External '配置 npm proxy'       { npm config set proxy $script:ActiveProxy }
            Invoke-External '配置 npm https-proxy' { npm config set https-proxy $script:ActiveProxy }
        }

        # Node.js 26 已自带最新配套 npm，不再原地 --prefix 覆盖安装以避免 Windows EPERM 文件锁损坏
        # Node.js 25+ 不再内置 corepack，需先单独安装
        if (-not (Get-Command corepack -ErrorAction SilentlyContinue)) {
            Invoke-External '安装 corepack' { npm install -g corepack }
            Sync-SessionPath
        }
        if (Get-Command corepack -ErrorAction SilentlyContinue) {
            Invoke-External '启用 corepack'    { corepack enable }
            Invoke-External '激活 pnpm@latest' { corepack prepare pnpm@latest --activate }
        }
    } else {
        Record-Failure 'npm/pnpm 收尾' '未找到 npm 命令'
    }

    if (Get-Command git -ErrorAction SilentlyContinue) {
        if ($NoProxy) {
            Invoke-External '清除 git proxy' { git config --global --unset http.proxy; git config --global --unset https.proxy; $global:LASTEXITCODE = 0 }
        }
        if ($script:ActiveProxy) {
            Invoke-External '配置 git http.proxy'  { git config --global http.proxy $script:ActiveProxy }
            Invoke-External '配置 git https.proxy' { git config --global https.proxy $script:ActiveProxy }
        }
    } else {
        Record-Failure 'git 配置' '未找到 git 命令'
    }

    if (Get-Command rustup -ErrorAction SilentlyContinue) {
        Invoke-External '更新 Rust stable'     { rustup update stable }
        Invoke-External '设置默认工具链 stable' { rustup default stable }
    } else {
        Record-Failure 'Rust 工具链收尾' '未找到 rustup 命令'
    }

    # 可选：为 REA 的 .NET 深度反编译补装 ilspycmd
    if (-not $SkipRea -and (Get-Command dotnet -ErrorAction SilentlyContinue)) {
        if (-not (Get-Command ilspycmd -ErrorAction SilentlyContinue)) {
            Invoke-External '安装 ilspycmd (.NET 反编译)' { dotnet tool install -g ilspycmd }
            Sync-SessionPath
        }
    }

    Sync-SessionPath
} else {
    Write-Warn "已跳过 npm/pnpm/git/Rust/ilspycmd 联网收尾"
}

#endregion

#region 8. 写入 PowerShell 7 UTF-8 Profile

try {
    Set-PwshUtf8Profile
} catch {
    Record-Failure 'PowerShell 7 Profile' $_.Exception.Message
}

#endregion

#region 9. 安装结果验证与 REA 体检

Write-Host "`n=== 基础与 REA 环境验证 ===" -ForegroundColor Cyan
$checks = @(
    @{ Name = 'winget';       Cmd = 'winget';       Args = @('--version'); Required = $false }
    @{ Name = 'pwsh';         Cmd = 'pwsh';         Args = @('-v');        Required = $true  }
    @{ Name = 'node';         Cmd = 'node';         Args = @('-v');        Required = $true  }
    @{ Name = 'npm';          Cmd = 'npm';          Args = @('-v');        Required = $true  }
    @{ Name = 'pnpm';         Cmd = 'pnpm';         Args = @('-v');        Required = $false }
    @{ Name = 'py';           Cmd = 'py';           Args = @('-3', '--version'); Required = $true }
    @{ Name = 'uv';           Cmd = 'uv';           Args = @('--version'); Required = $true  }
    @{ Name = 'java';         Cmd = 'java';         Args = @('-version');  Required = $true  }
    @{ Name = 'javac';        Cmd = 'javac';        Args = @('-version');  Required = $true  }
    @{ Name = 'dotnet';       Cmd = 'dotnet';       Args = @('--version'); Required = $true  }
    @{ Name = 'rustc';        Cmd = 'rustc';        Args = @('--version'); Required = $false }
    @{ Name = 'cargo';        Cmd = 'cargo';        Args = @('--version'); Required = $false }
    @{ Name = 'git';          Cmd = 'git';          Args = @('--version'); Required = $true  }
    @{ Name = 'rg';           Cmd = 'rg';           Args = @('--version'); Required = $true  }
    @{ Name = 'clang';        Cmd = 'clang';        Args = @('--version'); Required = $true  }
    @{ Name = 'lld-link';     Cmd = 'lld-link';     Args = @('--version'); Required = $true  }
    @{ Name = 'llvm-objdump'; Cmd = 'llvm-objdump'; Args = @('--version'); Required = $true  }
    @{ Name = '7z';           Cmd = '7z';           Args = @('i');         Required = $true  }
    @{ Name = 'python';       Cmd = 'python';       Args = @('--version'); Required = $true  }
    @{ Name = 'pip';          Cmd = 'pip';          Args = @('--version'); Required = $true  }
    @{ Name = 'jq';           Cmd = 'jq';           Args = @('--version'); Required = $false }
    @{ Name = 'jadx';         Cmd = 'jadx';         Args = @('--version'); Required = $false }
    @{ Name = 'wasm2wat';     Cmd = 'wasm2wat';     Args = @('--version'); Required = $false }
    @{ Name = 'ilspycmd';     Cmd = 'ilspycmd';     Args = @('--version'); Required = $false }
)

foreach ($c in $checks) {
    if (-not $SkipOnline -and $c.Name -in 'pnpm','rustc','cargo') { $c.Required = $true }
    if (Get-Command $c.Cmd -ErrorAction SilentlyContinue) {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $global:LASTEXITCODE = 0
            $out = (& $c.Cmd @($c.Args) 2>&1 | Where-Object { "$_".Trim() } | Select-Object -First 1) -as [string]
            if ($LASTEXITCODE -ne 0) {
                Write-Host ("  [FAIL] {0,-13} 版本命令退出码 {1}: {2}" -f $c.Name, $LASTEXITCODE, $out) -ForegroundColor Red
                if ($c.Required) { Record-Failure "验证 $($c.Name)" "版本命令退出码 $LASTEXITCODE" }
            } else {
                Write-Host ("  [ OK ] {0,-13} {1}" -f $c.Name, $out) -ForegroundColor Green
            }
        } catch {
            Write-Host ("  [WARN] {0,-13} 执行异常: {1}" -f $c.Name, $_.Exception.Message) -ForegroundColor Yellow
            if ($c.Required) { Record-Failure "验证 $($c.Name)" $_.Exception.Message }
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } elseif ($c.Required) {
        Write-Host ("  [MISS] {0,-13} 未在当前 PATH 中找到" -f $c.Name) -ForegroundColor Yellow
        Record-Failure "验证 $($c.Name)" '未在 PATH 中找到'
    } else {
        Write-Host ("  [OPT ] {0,-13} 未安装（按需可选）" -f $c.Name) -ForegroundColor DarkGray
    }
}

# 检查 REA 关键环境变量与 CDP 浏览器
if (-not $SkipRea) {
    Write-Host "`n=== REA 专项检查 ===" -ForegroundColor Cyan
    if ($env:GHIDRA_INSTALL_DIR -and (Test-Path (Join-Path $env:GHIDRA_INSTALL_DIR 'support\analyzeHeadless.bat'))) {
        Write-Ok "GHIDRA_INSTALL_DIR = $env:GHIDRA_INSTALL_DIR"
    } else {
        Write-Skip "GHIDRA_INSTALL_DIR 未配置（仅分析 JS/Electron/.NET/网页时无需 Ghidra）"
    }

    $cdpBrowser = @(
        'C:\Program Files\Google\Chrome\Application\chrome.exe'
        'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
        'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
        'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($cdpBrowser) {
        Write-Ok "CDP 浏览器可用: $cdpBrowser"
    } else {
        Write-Warn "未检测到 Chrome / Edge（REA 网页 CDP 观察需要 Chromium 系浏览器）"
    }
}

Write-Host "`n=== 汇总 ===" -ForegroundColor Cyan
if ($script:RebootRequired) {
    Write-Warn "部分组件返回了需重启状态码 (3010/1641)，建议重启后再使用。"
}
if ($script:Failures.Count -gt 0) {
    Write-Fail "共 $($script:Failures.Count) 项执行失败:"
    foreach ($f in $script:Failures) {
        Write-Host "  - $f" -ForegroundColor Red
    }
    exit 1
}

Write-Ok "全部完成。请新开终端使环境变量生效。"
exit 0

#endregion
