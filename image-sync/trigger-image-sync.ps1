<#
.SYNOPSIS
  本地触发 GitHub Actions 的 image-sync workflow（regctl 直传镜像到阿里云 ACR）。

.DESCRIPTION
  通过 GitHub REST API（workflow dispatch）触发 chendw/sync-docker-image 仓库的
  image-sync.yml，并轮询运行状态直到完成。凭据来源（按优先级）：
    1. -Token 参数
    2. 环境变量 GITHUB_TOKEN
    3. git credential 存储中的 github.com 凭据（git credential fill）

  需要 PAT 权限：classic 的 repo，或 fine-grained 的 Actions: Read and write。

  代理：默认走 http://127.0.0.1:7897（-ProxyPort 0 可关闭），curl.exe 不可用时
  自动降级 Invoke-WebRequest。

.EXAMPLE
  # preset 同步（image-sync.sh 内置 BGE-M3 清单），--flat 两级路径
  .\trigger-image-sync.ps1 -SyncList preset

.EXAMPLE
  # custom 模式：临时同步任意镜像（每行一个完整源镜像引用）
  .\trigger-image-sync.ps1 -SyncList custom -ImageList @"
  ghcr.io/huggingface/text-embeddings-inference:cpu-1.8
  docker.io/library/redis:7.0.15-alpine
  "@

.EXAMPLE
  # 只触发不等待 / 轮询已有运行 / 关闭代理
  .\trigger-image-sync.ps1 -NoWait
  .\trigger-image-sync.ps1 -Status
  .\trigger-image-sync.ps1 -ProxyPort 0
#>
[CmdletBinding(DefaultParameterSetName = 'run')]
param(
    # 仓库（owner/repo）
    [string]$Repo = 'chendw/sync-docker-image',

    # workflow 文件名（必须在默认分支）
    [string]$Workflow = 'image-sync.yml',

    # 分支
    [string]$Ref = 'main',

    # 同步清单：preset = image-sync.sh 内置清单；custom = 用 -ImageList 指定
    [ValidateSet('preset', 'custom')]
    [string]$SyncList = 'preset',

    # custom 模式的源镜像列表（每行一个完整引用含 tag），换行分隔
    [string]$ImageList = '',

    # 目标路径附加前缀（如 bge-m3；ACR 个人版需 -Flat）
    [string]$TargetPrefix = '',

    # ACR 个人版两级路径（目标 <registry>/<ns>/<name>:<tag>）
    [switch]$Flat,

    # 单镜像失败继续同步其余
    [switch]$ContinueOnError,

    # PAT（默认取 GITHUB_TOKEN 环境变量或 git credential 存储）
    [string]$Token = '',

    # 本地代理端口（0 = 不走代理）
    [int]$ProxyPort = 7897,

    # 触发后不等待完成
    [switch]$NoWait,

    # 只查看最近运行状态，不触发
    [switch]$Status,

    # 轮询间隔秒数
    [int]$PollInterval = 15,

    # 轮询超时分钟
    [int]$TimeoutMinutes = 60
)

$ErrorActionPreference = 'Stop'
$script:ApiBase = "https://api.github.com/repos/$Repo"

function Write-Log([string]$Level, [string]$Msg) {
    Write-Host "[$Level] $Msg"
}

# ---------------- 代理设置 ----------------
$proxyArgs = @()
if ($ProxyPort -gt 0) {
    $proxyArgs = @('-x', "http://127.0.0.1:$ProxyPort")
    Write-Log '信息' "使用代理 http://127.0.0.1:$ProxyPort"
}

# ---------------- HTTP 封装（curl 优先，IWR 降级） ----------------
function Invoke-GhApi {
    param(
        [string]$Method,
        [string]$Url,
        [string]$Body,
        [switch]$AllowNoToken
    )
    $headers = @(
        '-H', 'Accept: application/vnd.github+json',
        '-H', 'X-GitHub-Api-Version: 2022-11-28'
    )
    if (-not $AllowNoToken) {
        $headers += @('-H', "Authorization: Bearer $script:Token")
    }
    # curl.exe：win10 1803+ / PS7 自带；用数组参数避免引号转义问题
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $all = @('-s', '-S', '-w', "`n%{http_code}") + $proxyArgs + @('-X', $Method) + $headers + @($Url)
        if ($Body) { $all += @('-d', $Body) }
        $raw = & $curl @all 2>&1
        $out = ($raw | Where-Object { $_ -is [string] }) -join "`n"
        $out = $out.TrimEnd()
        $idx = $out.LastIndexOf("`n")
        $code = $out.Substring($idx + 1).Trim()
        $resp = if ($idx -ge 0) { $out.Substring(0, $idx) } else { '' }
        return @{ Code = $code; Body = $resp }
    }
    else {
        Write-Log '警告' "未找到 curl.exe，降级 Invoke-WebRequest"
        $params = @{
            Method      = $Method
            Uri         = $Url
            Headers     = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
            ErrorAction = 'SilentlyContinue'
        }
        if ($ProxyPort -gt 0) { $params.Proxy = "http://127.0.0.1:$ProxyPort" }
        if (-not $AllowNoToken) {
            $params.Headers['Authorization'] = "Bearer $script:Token"
        }
        if ($Body) { $params.Body = $Body; $params.ContentType = 'application/json' }
        try {
            $r = Invoke-WebRequest @params -UseBasicParsing
            return @{ Code = "$([int]$r.StatusCode)"; Body = $r.Content }
        }
        catch {
            $sc = $null
            if ($_.Exception.Response) { $sc = [int]$_.Exception.Response.StatusCode }
            return @{ Code = "$sc"; Body = '' }
        }
    }
}

# ---------------- Token 获取 ----------------
# 注意: -Status 也要查询 API, 同样需要 Token, 不能跳过获取逻辑
if (-not $Token) { $Token = $env:GITHUB_TOKEN }
if (-not $Token) {
    # 尝试 git credential 存储取 github.com 凭据
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($git) {
        Write-Log '信息' '尝试从 git credential 存储读取 github.com 凭据...'
        $credInput = "protocol=https`nhost=github.com`n"
        $cred = $credInput | & $git credential fill 2>$null
        if ($cred) {
            $kv = @{}
            foreach ($line in $cred) {
                $p = $line.IndexOf('=')
                if ($p -gt 0) { $kv[$line.Substring(0, $p)] = $line.Substring($p + 1) }
            }
            if ($kv['password']) { $Token = $kv['password'] }
        }
    }
}
if (-not $Token) {
    Write-Log '失败' '未取得 GitHub Token: 请传 -Token、设置 GITHUB_TOKEN 环境变量, 或 git credential 存储已有 github.com 凭据'
    exit 1
}

# ---------------- Status：只查看 ----------------
if ($Status) {
    $r = Invoke-GhApi -Method GET -Url "$script:ApiBase/actions/workflows/$Workflow/runs?per_page=5"
    if ($r.Code -ne '200') {
        Write-Log '失败' "查询运行列表失败 HTTP $($r.Code): $($r.Body)"
        exit 1
    }
    $json = $r.Body | ConvertFrom-Json
    if (-not $json.workflow_runs) {
        Write-Log '信息' '该 workflow 暂无运行记录（触发一次后再查看）'
        exit 0
    }
    foreach ($run in $json.workflow_runs) {
        Write-Host ("{0}  {1}  {2}  #{3}  {4}" -f $run.created_at, $run.status, $run.conclusion, $run.run_number, $run.html_url)
    }
    exit 0
}

# ---------------- 入参校验 ----------------
if ($SyncList -eq 'custom' -and -not $ImageList.Trim()) {
    Write-Log '失败' 'custom 模式必须提供 -ImageList, 每行一个完整源镜像引用'
    exit 1
}

# ---------------- 构造 inputs ----------------
$inputs = @{
    sync_list         = $SyncList
    flat              = [bool]$Flat
    continue_on_error = [bool]$ContinueOnError
}
if ($SyncList -eq 'custom') { $inputs['image_list'] = $ImageList }
if ($TargetPrefix)          { $inputs['target_prefix'] = $TargetPrefix }

$bodyObj = @{ ref = $Ref; inputs = $inputs }
$body = $bodyObj | ConvertTo-Json -Depth 5
# PS5.1 ConvertTo-Json 会把 boolean 转成小写 true/false，符合 GitHub 要求
Write-Log '信息' "触发参数: $body"

# ---------------- 触发 dispatch ----------------
$r = Invoke-GhApi -Method POST -Url "$script:ApiBase/actions/workflows/$Workflow/dispatches" -Body $body
if ($r.Code -ne '204') {
    Write-Log '失败' "触发失败 HTTP $($r.Code): $($r.Body)"
    if ($r.Code -eq '403') { Write-Log '提示' 'Token 需要 repo 权限(classic)或 Actions: Read and write(fine-grained)' }
    if ($r.Code -eq '422') { Write-Log '提示' '常见原因: workflow 不在默认分支 / ref 不存在 / inputs 名称不匹配' }
    exit 1
}
Write-Log '成功' "已触发 $Workflow @ $Ref"

if ($NoWait) {
    Write-Log '提示' ("查看状态: .\trigger-image-sync.ps1 -Status 或 https://github.com/$Repo/actions")
    exit 0
}

# ---------------- 轮询等待完成 ----------------
Write-Log '信息' "等待运行启动, 轮询间隔 $PollInterval 秒, 超时 $TimeoutMinutes 分钟..."
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$runUrl = ''
$createdAfter = (Get-Date).ToUniversalTime().AddSeconds(-5).ToString('yyyy-MM-ddTHH:mm:ssZ')

Start-Sleep -Seconds $PollInterval
while ((Get-Date) -lt $deadline) {
    $r = Invoke-GhApi -Method GET -Url "$script:ApiBase/actions/workflows/$Workflow/runs?event=workflow_dispatch&per_page=3"
    if ($r.Code -eq '200') {
        $json = $r.Body | ConvertFrom-Json
        $run = $json.workflow_runs | Where-Object { $_.created_at -ge $createdAfter } | Select-Object -First 1
        if ($run) {
            $runUrl = $run.html_url
            Write-Host ("[{0}] 状态: {1} {2}" -f (Get-Date -Format 'HH:mm:ss'), $run.status, $run.conclusion)
            if ($run.status -eq 'completed') {
                if ($run.conclusion -eq 'success') {
                    Write-Log '成功' "同步完成: $runUrl"
                    exit 0
                }
                Write-Log '失败' "运行结论: $($run.conclusion), 详情: $runUrl"
                exit 1
            }
        }
        else {
            Write-Host ("[{0}] 等待运行出现..." -f (Get-Date -Format 'HH:mm:ss'))
        }
    }
    else {
        Write-Log '警告' "查询状态失败 HTTP $($r.Code), 继续重试"
    }
    Start-Sleep -Seconds $PollInterval
}
Write-Log '失败' "轮询超时 $TimeoutMinutes 分钟, 请手动查看 https://github.com/$Repo/actions"
exit 1
