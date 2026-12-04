# 在 Windows 上触发 GitHub Actions 构建并下载未签名 IPA。
# 前置：已安装 GitHub CLI 并 `gh auth login`（需要 repo + workflow 权限）。
# 用法： powershell -ExecutionPolicy Bypass -File Tools\windows_build_ipa.ps1 [-Ref ios16] [-Configuration Release]

param(
    [string]$Repo = "85162262/ZYNPG_JH",
    [string]$Ref = "ios16",
    [string]$Configuration = "Release",
    [string]$OutDir = ".\out"
)

$ErrorActionPreference = "Stop"

Write-Host "== 触发构建 $Repo@$Ref ($Configuration) ==" -ForegroundColor Cyan
gh workflow run ios-unsigned-ipa.yml --repo $Repo --ref $Ref -f configuration=$Configuration

Write-Host "== 等待运行实例排队 ==" -ForegroundColor Cyan
$runId = $null
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 3
    $runId = gh run list --repo $Repo --workflow ios-unsigned-ipa.yml --branch $Ref --limit 1 --json databaseId --jq '.[0].databaseId'
    if ($runId) { break }
}
if (-not $runId) { throw "没能拿到 run id" }
Write-Host "run id = $runId"

Write-Host "== 等待构建完成（macOS runner 排队时间不定，最长约 40 分钟）==" -ForegroundColor Cyan
gh run watch $runId --repo $Repo --exit-status --interval 20
if ($LASTEXITCODE -ne 0) {
    Write-Host "构建失败，抓取日志：" -ForegroundColor Red
    gh run view $runId --repo $Repo --log-failed | Select-Object -Last 80
    exit 1
}

Write-Host "== 下载 IPA ==" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
gh run download $runId --repo $Repo -n ZYNPG_JH-unsigned-ipa -D $OutDir
Get-ChildItem $OutDir -Recurse -Filter *.ipa | Select-Object FullName, @{n='MB';e={[math]::Round($_.Length/1MB,1)}}

Write-Host "完成：未签名 IPA 已下载，需 TrollStore / SideStore / AltStore 自签安装。" -ForegroundColor Green
