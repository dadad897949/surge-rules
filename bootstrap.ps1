# Windows 开机自举：环境全还原机器专用
# 管理员 PowerShell 运行。代理地址改下面一行，不用代理留空
$Proxy = "http://127.0.0.1:7890"

$ErrorActionPreference = 'Continue'
# 代理先设: winget 和各安装器下载都要走它
if ($Proxy) { $env:HTTP_PROXY = $Proxy; $env:HTTPS_PROXY = $Proxy }

# 0. winget 自举（系统没带或被还原掉时先装它）
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Host "未检测到 winget，正在安装 ..." -ForegroundColor Cyan
    $tmp = "$env:TEMP\winget-bootstrap"; New-Item -ItemType Directory -Force $tmp | Out-Null
    Invoke-WebRequest 'https://aka.ms/Microsoft.VCLibs.x64.14.00.Desktop.appx' -OutFile "$tmp\VCLibs.appx"
    Invoke-WebRequest 'https://github.com/microsoft/microsoft-ui-xaml/releases/download/v2.8.6/Microsoft.UI.Xaml.2.8.x64.appx' -OutFile "$tmp\UIXaml.appx"
    Invoke-WebRequest 'https://aka.ms/getwinget' -OutFile "$tmp\winget.msixbundle"
    Add-AppxPackage "$tmp\VCLibs.appx"
    Add-AppxPackage "$tmp\UIXaml.appx"
    Add-AppxPackage "$tmp\winget.msixbundle"
    $env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [System.Environment]::GetEnvironmentVariable('Path', 'User')
}
winget --version
winget source update

function Install-Winget($Id, $Name) {
    Write-Host "安装 $Name ..." -ForegroundColor Cyan
    winget install -e --id $Id --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity
}

# 1. 运行库与编译依赖
Install-Winget 'Microsoft.VCRedist.2015+.x64' 'VC++ 运行库 x64'
Install-Winget 'Microsoft.VCRedist.2015+.x86' 'VC++ 运行库 x86'
Write-Host "安装 VS Build Tools (MSVC + Windows SDK) ..." -ForegroundColor Cyan
winget install -e --id Microsoft.VisualStudio.2022.BuildTools --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity --override "--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"

# 2. 底座
Install-Winget 'OpenJS.NodeJS.LTS' 'Node.js LTS'
Install-Winget 'Python.Python.3.13' 'Python 3.13'
Install-Winget 'astral-sh.uv' 'uv'
Install-Winget 'EclipseAdoptium.Temurin.21.JDK' 'JDK 21'
Install-Winget 'Microsoft.DotNet.SDK.10' '.NET SDK 10'
Install-Winget 'Rustlang.Rustup' 'Rust (rustup)'

# 3. 日常
Install-Winget 'Microsoft.PowerShell' 'PowerShell 7'
Install-Winget 'Git.Git' 'Git'
Install-Winget '7zip.7zip' '7-Zip'
Install-Winget 'BurntSushi.ripgrep.MSVC' 'ripgrep'
Install-Winget 'LLVM.LLVM' 'LLVM/Clang'

# 刷新 PATH
$env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [System.Environment]::GetEnvironmentVariable('Path', 'User') + ';' +
            "$env:USERPROFILE\.cargo\bin"

# 4. npm 升级 + pnpm
npm install -g npm@latest
if (-not (Get-Command corepack -ErrorAction SilentlyContinue)) { npm install -g corepack }
corepack enable
corepack prepare pnpm@latest --activate

# 5. Rust 工具链更新到最新 stable
rustup update stable
rustup default stable

# 6. 代理
if ($Proxy) {
    [System.Environment]::SetEnvironmentVariable('HTTP_PROXY',  $Proxy, 'User')
    [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Proxy, 'User')
    $env:HTTP_PROXY = $Proxy; $env:HTTPS_PROXY = $Proxy
    npm config set proxy $Proxy
    npm config set https-proxy $Proxy
    git config --global http.proxy $Proxy
    git config --global https.proxy $Proxy
    Write-Host "代理已设: $Proxy" -ForegroundColor Green
}

Write-Host "`n=== 验证 ===" -ForegroundColor Cyan
pwsh -v; node -v; npm -v; pnpm -v; py -3 --version; uv --version
java -version; dotnet --version; rustc --version; cargo --version; git --version; rg --version; clang --version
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
