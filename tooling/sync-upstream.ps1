<#
.SYNOPSIS
  AgentBox 上游同步助手：安全查看、选择性 Cherry-Pick 或合并原作者 ccch1mneyyy/dsh-Go 的新特性。

.EXAMPLES
  .\tooling\sync-upstream.ps1 -Action status
  .\tooling\sync-upstream.ps1 -Action log -Limit 25
  .\tooling\sync-upstream.ps1 -Action cherry-pick -Commit <sha>
  .\tooling\sync-upstream.ps1 -Action merge
#>
param(
  [ValidateSet('status', 'log', 'merge', 'cherry-pick')]
  [string]$Action = 'status',
  [int]$Limit = 25,
  [string]$Commit = ''
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $Repo

# 确保 upstream 远端存在且指向原作者仓库
$hasUpstream = (git remote) -contains 'upstream'
if (-not $hasUpstream) {
  Write-Host '[sync] Adding upstream remote -> https://github.com/ccch1mneyyy/dsh-Go.git' -ForegroundColor Cyan
  git remote add upstream https://github.com/ccch1mneyyy/dsh-Go.git
}

Write-Host '[sync] Fetching upstream/main ...' -ForegroundColor Cyan
git fetch upstream main --no-tags

switch ($Action) {
  'status' {
    $ahead = (git rev-list --count upstream/main..HEAD).Trim()
    $behind = (git rev-list --count HEAD..upstream/main).Trim()
    Write-Host "当前分支 $(git branch --show-current)：领先上游 $ahead 个提交，落后上游 $behind 个提交。" -ForegroundColor Green
    if ([int]$behind -gt 0) {
      Write-Host "`n上游最新提交预览（前 10 条）：" -ForegroundColor Yellow
      git log --oneline -n 10 HEAD..upstream/main
      Write-Host "`n提示：运行 '.\tooling\sync-upstream.ps1 -Action log -Limit 30' 查看完整列表，" -ForegroundColor Gray
      Write-Host "      运行 '.\tooling\sync-upstream.ps1 -Action cherry-pick -Commit <SHA>' 精准接入单个新特性，" -ForegroundColor Gray
      Write-Host "      或运行 '.\tooling\sync-upstream.ps1 -Action merge' 在独立分支执行安全预合并。" -ForegroundColor Gray
    }
  }
  'log' {
    Write-Host "=== 上游尚未合入的新提交（最多 $Limit 条）===" -ForegroundColor Yellow
    git log --oneline --no-merges -n $Limit HEAD..upstream/main
  }
  'cherry-pick' {
    if (-not $Commit) { throw '请通过 -Commit <SHA> 指定要接入的上游提交哈希。' }
    if (git status --porcelain) { throw '当前工作区有未提交改动，请先提交或 stash 后再 cherry-pick。' }
    $branch = "sync/pick-$($Commit.Substring(0, [Math]::Min(8, $Commit.Length)))"
    git checkout -b $branch
    Write-Host "[sync] 已切至安全分支 $branch，开始 cherry-pick $Commit ..." -ForegroundColor Cyan
    git cherry-pick -x $Commit
    Write-Host "[sync] 完成！验证无误后可切回 main 并执行: git merge --ff-only $branch" -ForegroundColor Green
  }
  'merge' {
    if (git status --porcelain) { throw '当前工作区有未提交改动，请先提交或 stash 后再执行合并。' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmm'
    $branch = "sync/upstream-$stamp"
    git checkout -b $branch
    Write-Host "[sync] 已切至安全分支 $branch，开始试合并 upstream/main（不自动提交）..." -ForegroundColor Cyan
    git merge --no-commit --no-ff upstream/main
    Write-Host "`n请检查冲突文件（详见 docs/UPSTREAM_SYNC.md 的 AgentBox 保护清单），确认无误后执行 git commit。" -ForegroundColor Yellow
  }
}
