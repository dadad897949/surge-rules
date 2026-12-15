#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Windows 开发环境半离线一键安装脚本（管理员 PowerShell 运行）。
.DESCRIPTION
    1. 离线安装基础运行库、Node.js 26、Python 3.13、完整 JDK 21、.NET 10、LLVM、Git、PowerShell 7、uv、ripgrep 等。
    2. 联网收尾：安装 corepack + 激活 pnpm、全局安装 ilspycmd。
.PARAMETER Proxy
    HTTP/HTTPS 代理地址，默认 http://127.0.0.1:7890。联网下载强制走代理不回退直连；端口不可达时不写入死代理，跳过全部联网步骤并报错（离线部分照常装）。
.PARAMETER NoProxy
    禁用代理并清除已写入的用户/WinINET/WinHTTP/npm/git 代理配置，全程直连。
.PARAMETER SkipOnline
    跳过所有需联网的步骤（pnpm、ilspycmd）。
#>
[CmdletBinding()]
param(
    [string]$Proxy = 'http://127.0.0.1:7890',
    [switch]$NoProxy,
    [switch]$SkipOnline
)

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host '[FAIL] 请用管理员 PowerShell 运行' -ForegroundColor Red; exit 1
}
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
    @{ Name = 'Node.js 26';       File = 'node-v26.15.0-x64.msi';                      Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'Python 3.13';      File = 'python-3.13.17-amd64.exe';                   Type = 'Exe'; Args = '/quiet InstallAllUsers=1 PrependPath=1 Include_launcher=1 Include_pip=1';                          Online = $false }
    @{ Name = 'Temurin JDK 21';   File = 'temurin-jdk21-x64.msi';                      Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = '.NET SDK 10';      File = 'dotnet-sdk-10.0-win-x64.exe';                Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'LLVM 23';          File = 'LLVM-23.1.7-win64.msi';                      Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'PowerShell 7';     File = 'PowerShell-7.6.11-win-x64.msi';              Type = 'Msi'; Args = 'ADD_PATH=1';                                                                                     Online = $false }
    @{ Name = 'Git';              File = 'Git-2.56.1.2-64-bit.exe';                    Type = 'Exe'; Args = '/VERYSILENT /NORESTART';                                                                         Online = $false }
    @{ Name = '7-Zip';            File = '7z2606-x64.exe';                             Type = 'Exe'; Args = '/S';                                                                                             Online = $false }
    @{ Name = 'uv';               File = 'uv-x86_64-pc-windows-msvc.zip';              Type = 'Zip'; Binaries = @('uv.exe', 'uvx.exe');                                                                       Online = $false }
    @{ Name = 'ripgrep';          File = 'ripgrep-16.0.0-x86_64-pc-windows-msvc.zip';  Type = 'Zip'; Binaries = @('rg.exe');                                                                                  Online = $false }
)

$WingetPackages = @(
    'Microsoft.VCLibs.x64.14.00.appx'
    'Microsoft.VCLibs.x64.14.00.Desktop.appx'
    'Microsoft.WindowsAppRuntime.1.8.x64.appx'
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
        (Join-Path $env:USERPROFILE '.dotnet\tools')
        (Join-Path $env:APPDATA 'npm')
        $ToolsDir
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

$requiredFiles = $Installers | Where-Object { -not $_.Online } | ForEach-Object { $_.File }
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
        $env:http_proxy  = $Proxy
        $env:https_proxy = $Proxy

        # 国外官方源，经代理下载
        $env:COREPACK_NPM_REGISTRY = 'https://registry.npmjs.org'

        # corepack >=0.35 需此开关才认 HTTP(S)_PROXY；NO_PROXY 防本地服务被塞进代理
        $env:NODE_USE_ENV_PROXY = '1'
        [System.Environment]::SetEnvironmentVariable('NODE_USE_ENV_PROXY', '1', 'User')
        $env:NO_PROXY = 'localhost,127.0.0.1'
        [System.Environment]::SetEnvironmentVariable('NO_PROXY', 'localhost,127.0.0.1', 'User')

        Write-Ok "代理可用，已启用: $Proxy"

        # 部分联网工具走 WinINET/WinHTTP 系统代理，补齐两处并配置本地绕过
        $proxyHostPort = ([System.Uri]$Proxy).Authority
        $inetKey = $null
        try {
            $inetKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Internet Settings', $true)
            $inetKey.SetValue('ProxyEnable', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
            $inetKey.SetValue('ProxyServer', $proxyHostPort, [Microsoft.Win32.RegistryValueKind]::String)
            $inetKey.SetValue('ProxyOverride', 'localhost;127.0.0.1;<local>', [Microsoft.Win32.RegistryValueKind]::String)
            & netsh winhttp set proxy "proxy-server=$proxyHostPort" 'bypass-list=<local>;localhost;127.0.0.1' | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "netsh winhttp set proxy 退出码 $LASTEXITCODE" }
            Write-Ok "系统代理 (WinINET/WinHTTP) 已指向 $proxyHostPort（含本地绕过）"
        } catch {
            Record-Failure '系统代理设置' $_.Exception.Message
        } finally {
            if ($inetKey) { $inetKey.Close() }
        }
    } else {
        # 代理不可达时不写入死代理到用户环境变量，跳过联网步骤但照常安装离线部分
        $SkipOnline = $true
        Record-Failure '代理' "$Proxy 不可达，未写入代理并已跳过全部联网步骤（pnpm/ilspycmd），离线部分照常安装；确认 FlClash 已开且端口正确后重跑"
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

#region 3. 可选：补装 winget 离线包（VCLibs + WindowsAppRuntime 1.8 依赖）

$wingetOk = $false
if (Get-Command winget -ErrorAction SilentlyContinue) {
    try { $null = & winget --version; $wingetOk = ($LASTEXITCODE -eq 0) } catch { $wingetOk = $false }
}
if (-not $wingetOk) {
    $missingWinget = @($WingetPackages | Where-Object { -not (Test-Path (Join-Path $ScriptDir $_)) })
    if ($missingWinget.Count -gt 0) {
        Write-Warn "系统缺少 winget，且目录缺少离线包 ($($missingWinget -join ', '))，已跳过 winget 安装"
    } else {
        Write-Info "系统缺少 winget，正在安装离线依赖与包体 ..."
        $appxNames = @{
            'Microsoft.VCLibs.x64.14.00.appx' = 'Microsoft.VCLibs.140.00'
            'Microsoft.VCLibs.x64.14.00.Desktop.appx' = 'Microsoft.VCLibs.140.00.UWPDesktop'
            'Microsoft.WindowsAppRuntime.1.8.x64.appx' = 'Microsoft.WindowsAppRuntime.1.8'
            'winget.msixbundle' = 'Microsoft.DesktopAppInstaller'
        }
        foreach ($pkg in $WingetPackages) {
            if (Get-AppxPackage -AllUsers -Name $appxNames[$pkg] -ErrorAction SilentlyContinue) {
                Write-Skip "winget 依赖 $pkg 系统已安装，跳过"
                continue
            }
            try {
                Add-AppxPackage -Path (Join-Path $ScriptDir $pkg)
            } catch {
                if ($_.Exception.Message -match '0x80073D02|0x80073D06|higher version|更高版本|正在使用') {
                    Write-Warn "winget 依赖 $pkg 已存在或资源占用，跳过"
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
    if (-not (Test-Path $fullPath)) { Write-Warn "跳过缺失组件: $($item.Name)"; continue }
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

#region 5. PATH 准备

$extraMachinePaths = [System.Collections.Generic.List[string]]::new()
$extraMachinePaths.Add($ToolsDir)
$extraMachinePaths.Add('C:\Program Files\LLVM\bin')
$extraMachinePaths.Add('C:\Program Files\7-Zip')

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
        Write-Warn "JAVA_HOME=$($jdk.FullName) 未检测到 javac.exe，JDK 不完整"
    }
} else {
    Write-Warn "未检测到 Eclipse Adoptium JDK 21 目录，跳过 JAVA_HOME 设置"
}

Add-MachinePathEntry -Entries $extraMachinePaths.ToArray()
Sync-SessionPath

#endregion

#region 7. 联网收尾：npm / pnpm / git / ilspycmd

if (-not $SkipOnline) {
    if (Get-Command npm -ErrorAction SilentlyContinue) {
        if ($NoProxy) {
            Invoke-External '清除 npm proxy' { npm config delete proxy; npm config delete https-proxy; $global:LASTEXITCODE = 0 }
        }
        if ($script:ActiveProxy) {
            $px = $script:ActiveProxy; Invoke-External '配置 npm proxy'       { npm config set proxy $px }.GetNewClosure()
            Invoke-External '配置 npm https-proxy' { npm config set https-proxy $px }.GetNewClosure()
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
            $px = $script:ActiveProxy; Invoke-External '配置 git http.proxy'  { git config --global http.proxy $px }.GetNewClosure()
            Invoke-External '配置 git https.proxy' { git config --global https.proxy $px }.GetNewClosure()
        }
    } else {
        Record-Failure 'git 配置' '未找到 git 命令'
    }

    # ilspycmd（.NET 反编译）
    if (Get-Command dotnet -ErrorAction SilentlyContinue) {
        if (-not (Get-Command ilspycmd -ErrorAction SilentlyContinue)) {
            Invoke-External '安装 ilspycmd (.NET 反编译)' { dotnet tool install -g ilspycmd }
            Sync-SessionPath
        }
    }

    Sync-SessionPath
} else {
    Write-Warn "已跳过 npm/pnpm/git/ilspycmd 联网收尾"
}

#endregion

#region 8. 写入 PowerShell 7 UTF-8 Profile

try {
    Set-PwshUtf8Profile
} catch {
    Record-Failure 'PowerShell 7 Profile' $_.Exception.Message
}

#endregion

#region 9. 安装结果验证

Write-Host "`n=== 环境验证 ===" -ForegroundColor Cyan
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
    @{ Name = 'git';          Cmd = 'git';          Args = @('--version'); Required = $true  }
    @{ Name = 'rg';           Cmd = 'rg';           Args = @('--version'); Required = $true  }
    @{ Name = 'clang';        Cmd = 'clang';        Args = @('--version'); Required = $true  }
    @{ Name = 'lld-link';     Cmd = 'lld-link';     Args = @('--version'); Required = $true  }
    @{ Name = 'llvm-objdump'; Cmd = 'llvm-objdump'; Args = @('--version'); Required = $true  }
    @{ Name = '7z';           Cmd = '7z';           Args = @('i');         Required = $true  }
    @{ Name = 'python';       Cmd = 'python';       Args = @('--version'); Required = $true  }
    @{ Name = 'pip';          Cmd = 'pip';          Args = @('--version'); Required = $true  }
    @{ Name = 'ilspycmd';     Cmd = 'ilspycmd';     Args = @('--version'); Required = $false }
)

foreach ($c in $checks) {
    if (-not $SkipOnline -and $c.Name -eq 'pnpm') { $c.Required = $true }
    if (Get-Command $c.Cmd -ErrorAction SilentlyContinue) {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $global:LASTEXITCODE = 0
            # PS 5.1 下管道后读 $LASTEXITCODE 不可靠：先直跑存退出码，再取首行
            $rawOut = & $c.Cmd @($c.Args) 2>&1
            $code = $LASTEXITCODE
            $out = (@($rawOut) | Where-Object { "$_".Trim() } | Select-Object -First 1) -as [string]
            if ($code -ne 0) {
                Write-Host ("  [FAIL] {0,-13} 版本命令退出码 {1}: {2}" -f $c.Name, $code, $out) -ForegroundColor Red
                if ($c.Required) { Record-Failure "验证 $($c.Name)" "版本命令退出码 $code" }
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
