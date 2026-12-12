# Windows 开发依赖离线安装（管理员 PowerShell 运行）
# 例外需联网：VS Build Tools 工作负载、Rust 工具链本体、npm/pnpm 激活
$ErrorActionPreference = 'Continue'
$Here = if ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
$Proxy = "http://127.0.0.1:7890"
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "请用管理员 PowerShell 运行" -ForegroundColor Red; return
}
$need = @('vc_redist.x64.exe','vc_redist.x86.exe','vs_BuildTools.exe','node-v26.15.0-x64.msi','python-3.13.17-amd64.exe','temurin-jdk21-x64.msi','dotnet-sdk-10.0-win-x64.exe','rustup-init.exe','LLVM-23.1.7-win64.msi','PowerShell-7.6.11-win-x64.msi','Git-2.56.1.2-64-bit.exe','7z2606-x64.exe','uv-x86_64-pc-windows-msvc.zip','ripgrep-16.0.0-x86_64-pc-windows-msvc.zip')
$missing = $need | Where-Object { -not (Test-Path (Join-Path $Here $_)) }
if ($missing) { Write-Host "当前目录缺安装包: $($missing -join ', ')" -ForegroundColor Red; Write-Host "请在 zip 解压目录里运行" -ForegroundColor Red; return }
# 代理先设: Build Tools 工作负载和 Rust 工具链下载都要走它
[System.Environment]::SetEnvironmentVariable('HTTP_PROXY',  $Proxy, 'User')
[System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Proxy, 'User')
$env:HTTP_PROXY = $Proxy; $env:HTTPS_PROXY = $Proxy
function Run($File, $ArgsList) {
    Write-Host "安装 $File ..." -ForegroundColor Cyan
    $p = Start-Process -FilePath (Join-Path $Here $File) -ArgumentList $ArgsList -Wait -NoNewWindow -PassThru
    if ($p.ExitCode -notin 0,3010,1641) { Write-Host "警告: $File 退出码 $($p.ExitCode)" -ForegroundColor Yellow }
}
function Msi($File) {
    Write-Host "安装 $File ..." -ForegroundColor Cyan
    $p = Start-Process msiexec.exe -ArgumentList "/i `"$Here\$File`" /qn /norestart" -Wait -NoNewWindow -PassThru
    if ($p.ExitCode -notin 0,3010,1641) { Write-Host "警告: $File 退出码 $($p.ExitCode)" -ForegroundColor Yellow }
}
function Refresh-Path {
    $env:Path = [System.Environment]::GetEnvironmentVariable('Path','Machine') + ';' +
                [System.Environment]::GetEnvironmentVariable('Path','User') + ';' +
                "$env:USERPROFILE\.cargo\bin;C:\tools;C:\Program Files\LLVM\bin"
}

# 0. winget 缺失时装包内三件套
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Add-AppxPackage (Join-Path $Here 'Microsoft.VCLibs.x64.14.00.Desktop.appx')
    Add-AppxPackage (Join-Path $Here 'Microsoft.UI.Xaml.2.8.x64.appx')
    Add-AppxPackage (Join-Path $Here 'winget.msixbundle')
    Refresh-Path
}

# 1. VC++ 运行库
Run 'vc_redist.x64.exe' '/quiet /norestart'
Run 'vc_redist.x86.exe' '/quiet /norestart'

# 2. VS Build Tools（引导器离线，工作负载需联网）
Run 'vs_BuildTools.exe' '--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended'

# 3. 底座
Msi 'node-v26.15.0-x64.msi'
Run 'python-3.13.17-amd64.exe' '/quiet InstallAllUsers=1 PrependPath=1'
Msi 'temurin-jdk21-x64.msi'
Run 'dotnet-sdk-10.0-win-x64.exe' '/quiet /norestart'
Run 'rustup-init.exe' '-y'
Msi 'LLVM-23.1.7-win64.msi'

# 4. 日常
Msi 'PowerShell-7.6.11-win-x64.msi'
Run 'Git-2.56.1.2-64-bit.exe' '/VERYSILENT /NORESTART'
Run '7z2606-x64.exe' '/S'

# 5. uv / ripgrep 解压到 C:\tools
New-Item -ItemType Directory -Force 'C:\tools' | Out-Null
Expand-Archive (Join-Path $Here 'uv-x86_64-pc-windows-msvc.zip') 'C:\tools' -Force
Expand-Archive (Join-Path $Here 'ripgrep-16.0.0-x86_64-pc-windows-msvc.zip') 'C:\tools' -Force
$rg = Get-ChildItem 'C:\tools' -Directory -Filter 'ripgrep-*' | Select-Object -First 1
if ($rg) { Copy-Item (Join-Path $rg.FullName 'rg.exe') 'C:\tools\rg.exe' -Force }
$machinePath = [System.Environment]::GetEnvironmentVariable('Path','Machine')
$jdk = Get-ChildItem 'C:\Program Files\Eclipse Adoptium' -Directory -Filter 'jdk-21*' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($jdk) {
    [System.Environment]::SetEnvironmentVariable('JAVA_HOME', $jdk.FullName, 'Machine')
    $env:JAVA_HOME = $jdk.FullName
}
foreach ($p in @('C:\tools','C:\Program Files\LLVM\bin', $(if ($jdk) { Join-Path $jdk.FullName 'bin' }))) {
    if (-not $p) { continue }
    if ($machinePath -notlike "*$p*") { $machinePath = "$machinePath;$p" }
}
[System.Environment]::SetEnvironmentVariable('Path', $machinePath, 'Machine')
Refresh-Path

# 7. 联网收尾：npm 升级、pnpm、Rust 工具链
npm config set proxy $Proxy
npm config set https-proxy $Proxy
npm install -g npm@latest
git config --global http.proxy $Proxy
git config --global https.proxy $Proxy
corepack enable
corepack prepare pnpm@latest --activate
rustup update stable
rustup default stable
Refresh-Path

Write-Host "`n=== 验证 ===" -ForegroundColor Cyan
winget --version; pwsh -v; node -v; npm -v; pnpm -v; py -3 --version; uv --version
java -version; dotnet --version; rustc --version; cargo --version; git --version; rg --version
clang --version; lld-link --version; llvm-objdump --version
Write-Host "`n完成。新开终端后所有命令生效。" -ForegroundColor Green

# UTF-8: pwsh 7 profile
$profileDir = Join-Path $HOME 'Documents\PowerShell'
New-Item -ItemType Directory -Force $profileDir | Out-Null
@'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$PSDefaultParameterValues['Out-File:Encoding'] = 'utf8'
'@ | Set-Content -Encoding UTF8 (Join-Path $profileDir 'Microsoft.PowerShell_profile.ps1')
Write-Host "UTF-8 profile 已写入" -ForegroundColor Green
