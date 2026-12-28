# -FilesOnly checks the staged and committed files and stops there: no GPU, any system.
[CmdletBinding()]
param([string]$OutputDirectory=(Join-Path $PSScriptRoot 'output'),[switch]$FilesOnly)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
# A tracked file that .gitignore excludes was forced in. The ! lines in .gitignore are the allow list.
$blocked=@(git -C $PSScriptRoot -c core.quotepath=false -c core.ignorecase=true ls-files --cached --ignored --exclude-per-directory=.gitignore)
if($LASTEXITCODE -ne 0){throw 'git ls-files failed.'}
if($blocked.Count){throw ('Files that .gitignore keeps out of this repository: '+($blocked -join ', '))}
if($FilesOnly){'PASS files';return}
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$started=[DateTime]::UtcNow
$probe=@(& (Join-Path $PSScriptRoot 'Probe-DirectMLV340.ps1'))
$gemm=@(& (Join-Path $PSScriptRoot 'Test-DirectMLGemm.ps1'))
$receipt=[ordered]@{schemaVersion=1;startedUtc=$started.ToString('o');finishedUtc=[DateTime]::UtcNow.ToString('o');powerShell=$PSVersionTable.PSVersion.ToString();probe=$probe;gemm=$gemm}
$path=Join-Path $OutputDirectory ("enablement-{0}.json" -f $started.ToString('yyyyMMdd-HHmmss-fff'))
$receipt | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $path -Encoding utf8
[pscustomobject]@{Receipt=$path;ProbeResults=$probe.Count;GemmResults=$gemm.Count}
