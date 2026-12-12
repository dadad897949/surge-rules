#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Windows 开发依赖半离线一键安装脚本（管理员 PowerShell 运行）。
.DESCRIPTION
    从当前脚本所在目录离线安装运行库、语言运行时与常用 CLI 工具，
    并对 VS Build Tools 工作负载、Rust 工具链及 npm/pnpm 执行联网收尾。
.PARAMETER Proxy
    HTTP/HTTPS 代理地址，默认 http://127.0.0.1:7890。若端口不可达则自动回退直连。
.PARAMETER NoProxy
    禁用代理检测与代理配置，全程直连。
.PARAMETER SkipOnline
    跳过所有需联网的步骤（VS Build Tools、Rust 工具链、npm/pnpm 升级与激活）。
#>
[CmdletBinding()]
param(
    [string]$Proxy = 'http://127.0.0.1:7890',
    [switch]$NoProxy,
    [switch]$SkipOnline
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$ToolsDir  = 'C:\tools'
$script:Failures       = [System.Collections.Generic.List[string]]::new()
$script:RebootRequired = $false
$script:ActiveProxy    = $null

# 单一数据源：安装包清单（用于前置校验与顺序安装）
$Installers = @(
    @{ Name = 'VC++ x64';         File = 'vc_redist.x64.exe';                      Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'VC++ x86';         File = 'vc_redist.x86.exe';                      Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'VS Build Tools';   File = 'vs_BuildTools.exe';                      Type = 'Exe'; Args = '--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended';  Online = $true  }
    @{ Name = 'Node.js 26';       File = 'node-v26.15.0-x64.msi';                  Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'Python 3.13';      File = 'python-3.13.17-amd64.exe';               Type = 'Exe'; Args = '/quiet InstallAllUsers=1 PrependPath=1';                                                         Online = $false }
    @{ Name = 'Temurin JDK 21';   File = 'temurin-jdk21-x64.msi';                  Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = '.NET SDK 10';      File = 'dotnet-sdk-10.0-win-x64.exe';            Type = 'Exe'; Args = '/quiet /norestart';                                                                              Online = $false }
    @{ Name = 'Rustup';           File = 'rustup-init.exe';                        Type = 'Exe'; Args = '-y';                                                                                             Online = $true  }
    @{ Name = 'LLVM 23';          File = 'LLVM-23.1.7-win64.msi';                  Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'PowerShell 7';     File = 'PowerShell-7.6.11-win-x64.msi';          Type = 'Msi'; Args = '';                                                                                               Online = $false }
    @{ Name = 'Git';              File = 'Git-2.56.1.2-64-bit.exe';                Type = 'Exe'; Args = '/VERYSILENT /NORESTART';                                                                         Online = $false }
    @{ Name = '7-Zip';            File = '7z2606-x64.exe';                         Type = 'Exe'; Args = '/S';                                                                                             Online = $false }
    @{ Name = 'uv';               File = 'uv-x86_64-pc-windows-msvc.zip';          Type = 'Zip'; Binaries = @('uv.exe', 'uvx.exe');                                                                       Online = $false }
    @{ Name = 'ripgrep';          File = 'ripgrep-16.0.0-x86_64-pc-windows-msvc.zip'; Type = 'Zip'; Binaries = @('rg.exe');                                                                               Online = $false }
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

function Add-MachinePathEntry([string[]]$Entries) {
    $raw     = [System.Environment]::GetEnvironmentVariable('Path', 'Machine')
    $current = [System.Collections.Generic.List[string]]::new()
    if ($raw) {
        foreach ($seg in ($raw -split ';')) {
            $trimmed = $seg.Trim().TrimEnd('\')
            if ($trimmed -and -not ($current | Where-Object { $_.TrimEnd('\') -ieq $trimmed })) {
                $current.Add($seg.Trim())
            }
        }
    }

    $changed = $false
    foreach ($entry in $Entries) {
        if (-not $entry) { continue }
        $norm = $entry.Trim().TrimEnd('\')
        if ($norm -and -not ($current | Where-Object { $_.TrimEnd('\') -ieq $norm })) {
            $current.Add($entry.Trim())
            $changed = $true
        }
    }

    if ($changed) {
        [System.Environment]::SetEnvironmentVariable('Path', ($current -join ';'), 'Machine')
    }
}

function Sync-SessionPath {
    $parts = @(
        [System.Environment]::GetEnvironmentVariable('Path', 'Machine')
        [System.Environment]::GetEnvironmentVariable('Path', 'User')
        (Join-Path $env:USERPROFILE '.cargo\bin')
        (Join-Path $env:APPDATA 'npm')
        $ToolsDir
        'C:\Program Files\LLVM\bin'
        'C:\Program Files\nodejs'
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
        if ($p.ExitCode -in 3010, 1641) {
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
    if ($existing -match [regex]::Escape($startMarker)) {
        $pattern = "(?s)" + [regex]::Escape($startMarker) + ".*?" + [regex]::Escape($endMarker)
        $updated = [regex]::Replace($existing, $pattern, $block.Replace('$', '$$'))
    } elseif ($existing) {
        $updated = $existing.TrimEnd() + "`r`n`r`n" + $block + "`r`n"
    } else {
        $updated = $block + "`r`n"
    }

    # 无 BOM UTF-8 写入 Profile（PowerShell 7 原生读取 UTF-8）
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($profilePath, $updated, $utf8NoBom)
    Write-Ok "PowerShell 7 UTF-8 Profile 已更新（保留原有配置）: $profilePath"
}

#endregion

#region 1. 前置校验

$requiredFiles = $Installers | Where-Object { -not ($SkipOnline -and $_.Online) } | ForEach-Object { $_.File }
$missing = @($requiredFiles | Where-Object { -not (Test-Path (Join-Path $ScriptDir $_)) })
if ($missing.Count -gt 0) {
    Write-Fail "当前目录缺少安装包: $($missing -join ', ')"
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
        Write-Ok "代理可用，已启用: $Proxy"
    } else {
        Write-Warn "代理 $Proxy 不可达，将跳过代理配置并尝试直连（如需禁用提示请加 -NoProxy）"
    }
}

#endregion

#region 3. 可选：补装 winget 三件套

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    $missingWinget = @($WingetPackages | Where-Object { -not (Test-Path (Join-Path $ScriptDir $_)) })
    if ($missingWinget.Count -gt 0) {
        Write-Warn "系统缺少 winget，且目录缺少离线包 ($($missingWinget -join ', '))，已跳过 winget 安装"
    } else {
        Write-Info "系统缺少 winget，正在安装离线三件套 ..."
        foreach ($pkg in $WingetPackages) {
            try {
                Add-AppxPackage -Path (Join-Path $ScriptDir $pkg)
            } catch {
                Record-Failure "winget ($pkg)" $_.Exception.Message
            }
        }
        Sync-SessionPath
    }
}

#endregion

#region 4. 安装离线/半离线组件

foreach ($item in $Installers) {
    if ($SkipOnline -and $item.Online) {
        Write-Warn "已指定 -SkipOnline，跳过需联网组件: $($item.Name)"
        continue
    }

    $fullPath = Join-Path $ScriptDir $item.File
    switch ($item.Type) {
        'Exe' { Invoke-InstallerProcess -Name $item.Name -FilePath $fullPath -ArgumentList $item.Args }
        'Msi' { Invoke-InstallerProcess -Name $item.Name -FilePath 'msiexec.exe' -ArgumentList "/i `"$fullPath`" /qn /norestart" }
        'Zip' { Install-ZipTool -Name $item.Name -ZipPath $fullPath -Binaries $item.Binaries }
    }
}

#endregion

#region 5. 环境变量与 JAVA_HOME 配置

$jdk = Get-ChildItem -Path 'C:\Program Files\Eclipse Adoptium' -Directory -Filter 'jdk-21*' -ErrorAction SilentlyContinue |
       Sort-Object Name -Descending | Select-Object -First 1
$extraMachinePaths = @($ToolsDir, 'C:\Program Files\LLVM\bin')
if ($jdk) {
    [System.Environment]::SetEnvironmentVariable('JAVA_HOME', $jdk.FullName, 'Machine')
    $env:JAVA_HOME = $jdk.FullName
    $extraMachinePaths += (Join-Path $jdk.FullName 'bin')
    Write-Ok "已设置 JAVA_HOME=$($jdk.FullName)"
} else {
    Write-Warn "未检测到 Eclipse Adoptium JDK 21 目录，跳过 JAVA_HOME 设置"
}

Add-MachinePathEntry -Entries $extraMachinePaths
Sync-SessionPath

#endregion

#region 6. 联网收尾：npm / pnpm (Node 26 需单独装 corepack) / git / Rust

if (-not $SkipOnline) {
    if (Get-Command npm -ErrorAction SilentlyContinue) {
        if ($script:ActiveProxy) {
            Invoke-External '配置 npm proxy'       { npm config set proxy $script:ActiveProxy }
            Invoke-External '配置 npm https-proxy' { npm config set https-proxy $script:ActiveProxy }
        }
        Invoke-External '升级 npm@latest' { npm install -g npm@latest }

        # Node.js 25+ 不再内置 corepack，需先单独安装
        if (-not (Get-Command corepack -ErrorAction SilentlyContinue)) {
            Invoke-External '安装 corepack' { npm install -g corepack }
            Sync-SessionPath
        }
        if (Get-Command corepack -ErrorAction SilentlyContinue) {
            Invoke-External '启用 corepack'       { corepack enable }
            Invoke-External '激活 pnpm@latest'    { corepack prepare pnpm@latest --activate }
        }
    } else {
        Record-Failure 'npm/pnpm 收尾' '未找到 npm 命令'
    }

    if (Get-Command git -ErrorAction SilentlyContinue) {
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

    Sync-SessionPath
} else {
    Write-Warn "已指定 -SkipOnline，跳过 npm/pnpm/git/Rust 联网收尾"
}

#endregion

#region 7. 写入 PowerShell 7 UTF-8 Profile

try {
    Set-PwshUtf8Profile
} catch {
    Record-Failure 'PowerShell 7 Profile' $_.Exception.Message
}

#endregion

#region 8. 安装结果验证与汇总

Write-Host "`n=== 环境验证 ===" -ForegroundColor Cyan
$checks = @(
    @{ Name = 'winget';      Cmd = 'winget';      Args = @('--version') }
    @{ Name = 'pwsh';        Cmd = 'pwsh';        Args = @('-v') }
    @{ Name = 'node';        Cmd = 'node';        Args = @('-v') }
    @{ Name = 'npm';         Cmd = 'npm';         Args = @('-v') }
    @{ Name = 'pnpm';        Cmd = 'pnpm';        Args = @('-v') }
    @{ Name = 'py';          Cmd = 'py';          Args = @('-3', '--version') }
    @{ Name = 'uv';          Cmd = 'uv';          Args = @('--version') }
    @{ Name = 'java';        Cmd = 'java';        Args = @('-version') }
    @{ Name = 'dotnet';      Cmd = 'dotnet';      Args = @('--version') }
    @{ Name = 'rustc';       Cmd = 'rustc';       Args = @('--version') }
    @{ Name = 'cargo';       Cmd = 'cargo';       Args = @('--version') }
    @{ Name = 'git';         Cmd = 'git';         Args = @('--version') }
    @{ Name = 'rg';          Cmd = 'rg';          Args = @('--version') }
    @{ Name = 'clang';       Cmd = 'clang';       Args = @('--version') }
    @{ Name = 'lld-link';    Cmd = 'lld-link';    Args = @('--version') }
    @{ Name = 'llvm-objdump'; Cmd = 'llvm-objdump'; Args = @('--version') }
)

foreach ($c in $checks) {
    if (Get-Command $c.Cmd -ErrorAction SilentlyContinue) {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $out = (& $c.Cmd @($c.Args) 2>&1 | Select-Object -First 1) -as [string]
            Write-Host ("  [ OK ] {0,-13} {1}" -f $c.Name, $out) -ForegroundColor Green
        } catch {
            Write-Host ("  [WARN] {0,-13} 执行异常: {1}" -f $c.Name, $_.Exception.Message) -ForegroundColor Yellow
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } else {
        Write-Host ("  [MISS] {0,-13} 未在当前 PATH 中找到" -f $c.Name) -ForegroundColor Yellow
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
