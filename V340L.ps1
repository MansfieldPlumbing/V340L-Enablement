[CmdletBinding()]
param(
    [switch]$Help,
    [switch]$List,
    [ValidateSet('Status','Floor','Preset','Tui','HBCC','ExtensionBuild','ExtensionStage','ExtensionRollback')][string]$Mode='Status',
    [ValidateSet('VeryLow','Low','Quiet','Balanced','Fast')][string]$Preset='Balanced',
    [Alias('Profile')][ValidateSet('UltraLow','Fallback300','Conservative','Balanced','Current')][string]$ExtensionProfile='UltraLow',
    [string]$TriageDirectory = (Join-Path $PSScriptRoot 'build\V340L-triage'),
    [Alias('BackupPath')][string]$ExtensionBackupPath,
    [switch]$RestoreTask,
    [Nullable[int]]$CoreMaxMHz,
    [Nullable[int]]$MemoryMaxMHz,
    [Nullable[int]]$CoreTopVoltageMv,
    [Alias('CoreLevelsMHz')][string]$CoreLevelsCsv,
    [Alias('MemoryLevelsMHz')][string]$MemoryLevelsCsv,
    [switch]$Apply,
    [switch]$Restart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$CoreLevelsMHz = @()
$MemoryLevelsMHz = @()
if (-not [string]::IsNullOrWhiteSpace($CoreLevelsCsv)) {
    $CoreLevelsMHz = @($CoreLevelsCsv.Split(',') | ForEach-Object { [int]::Parse($_.Trim()) })
}
if (-not [string]::IsNullOrWhiteSpace($MemoryLevelsCsv)) {
    $MemoryLevelsMHz = @($MemoryLevelsCsv.Split(',') | ForEach-Object { [int]::Parse($_.Trim()) })
}
$valueName = 'PP_PhmSoftPowerPlayTable'
$bootDir = 'C:\ProgramData\V340L-PowerPlay'
$bootTable = Join-Path $bootDir 'V340L-low-first-half-max.bin'
$bootScript = Join-Path $bootDir 'Apply-V340L-PowerPlayAtBoot.ps1'
$coreOffsets = @()
$memoryOffsets = @()

function Show-Help {
    @'
V340L - DISCOVERED DIES, ONE SHARED PROFILE

  V340L.cmd                                Show help and current tables
  V340L.cmd -Mode Tui                      Interactive editor (Tab/F5/Enter)
  V340L.cmd -Mode Floor                    Preview emergency floor
  V340L.cmd -Mode Floor -Apply             Apply floor to every present die
  V340L.cmd -Mode Preset -Preset Fast      Preview one of five presets
  V340L.cmd -Mode Preset -Preset Fast -Apply
  V340L.cmd -CoreMaxMHz 1200 -Apply        Custom core ceiling only
  V340L.cmd -MemoryMaxMHz 700 -Apply       Custom memory ceiling only
  V340L.cmd -CoreTopVoltageMv 1225 -Apply  Lower top core voltage only
  V340L.cmd -CoreLevelsMHz 300,400,560,775,900,1000,1100,1200 -Apply
  V340L.cmd -MemoryLevelsMHz 167,300,500,700 -Apply
  V340L.cmd -Mode HBCC                      Inspect 12 GiB / 8 GiB KMD values
  V340L.cmd -Mode HBCC -Apply               Set HBCC-off values on present dies
  V340L.cmd -Mode ExtensionBuild -Profile UltraLow
  V340L.cmd -Mode ExtensionStage -Profile UltraLow
  V340L.cmd -Mode ExtensionRollback

Combine core and memory arguments to change both. -Apply writes the same
PowerPlay table to every present V340L die. The script discovers driver
class keys; it does not assume a fixed die count or key number.
Restart Windows afterward. -Restart adds an immediate reboot.

Limits: core 200-1500 MHz; memory 167-945 MHz. Clocks must ascend.
Voltage entries are preserved unless -CoreTopVoltageMv is supplied.
'@ | Write-Host
}

function Get-Hash([byte[]]$bytes) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
}
function Get-Clock([byte[]]$bytes, [int]$offset) {
    [int]([BitConverter]::ToUInt32($bytes,$offset) / 100)
}
function Set-Clock([byte[]]$bytes, [int]$offset, [int]$mhz) {
    $encoded = [BitConverter]::GetBytes([uint32]($mhz * 100))
    [Array]::Copy($encoded,0,$bytes,$offset,4)
}
function Check-Table([byte[]]$bytes) {
    if ($bytes.Length -lt 128 -or $bytes.Length -gt 4096 -or [BitConverter]::ToUInt16($bytes,0) -ne $bytes.Length -or
        $bytes[2] -ne 8 -or $bytes[3] -ne 1) {
        throw 'Unexpected table length or PowerPlay revision; no writes made.'
    }
    $gfx = [BitConverter]::ToUInt16($bytes,58)
    $mem = [BitConverter]::ToUInt16($bytes,56)
    if ($gfx -lt 92 -or $mem -lt 92 -or $gfx+2+8*13 -gt $bytes.Length -or
        $mem+2+4*7 -gt $bytes.Length -or $bytes[$gfx] -ne 1 -or $bytes[$gfx+1] -ne 8 -or
        $bytes[$mem] -ne 1 -or $bytes[$mem+1] -ne 4) {
        throw 'Unsupported Vega 10 dependency layout; no writes made.'
    }
    $script:coreOffsets = @(0..7 | ForEach-Object { $gfx+2+13*$_ })
    $script:memoryOffsets = @(0..3 | ForEach-Object { $mem+2+7*$_ })
    foreach ($offset in ($coreOffsets + $memoryOffsets)) {
        if ($offset + 4 -gt $bytes.Length) { throw 'Clock offset is outside table.' }
    }
}
function Check-Levels([int[]]$levels, [int]$count, [int]$minimum, [int]$maximum, [string]$domain) {
    if ($levels.Count -ne $count) { throw "$domain needs exactly $count levels." }
    for ($i=0; $i -lt $levels.Count; $i++) {
        if ($levels[$i] -lt $minimum -or $levels[$i] -gt $maximum) {
            throw "$domain level $i must be $minimum-$maximum MHz."
        }
        if ($i -gt 0 -and $levels[$i] -lt $levels[$i-1]) {
            throw "$domain clocks must be nondecreasing."
        }
    }
}
function Get-Targets {
    $devices = @(Get-PnpDevice -PresentOnly -Class Display | Where-Object {
        $_.InstanceId -match '^PCI\\VEN_1002&DEV_6864&SUBSYS_0C001002&'
    })
    @(foreach ($device in $devices) {
        $driver = (Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName DEVPKEY_Device_Driver).Data
        if ($driver -notmatch '^\{4d36e968-e325-11ce-bfc1-08002be10318\}\\\d{4}$') {
            throw "Unexpected display driver key for $($device.InstanceId): $driver"
        }
        $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\' + $driver
        $item = Get-ItemProperty -LiteralPath $key
        if ($item.DriverDesc -notmatch 'V340L') { throw "Unexpected driver at $key" }
        $property = $item.PSObject.Properties[$valueName]
        $bytes = if ($null -ne $property) { [byte[]]$property.Value } else { $null }
        if ($null -ne $bytes) { Check-Table $bytes }
        [pscustomobject]@{
            Name=$device.FriendlyName; InstanceId=$device.InstanceId; Key=$key
            Bytes=$bytes; Hash=$(if ($null -ne $bytes) { Get-Hash $bytes } else { $null })
        }
    })
}

function Test-Administrator {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Request-Elevation {
    param([string]$RequestedMode,[string]$RequestedPreset,[object]$CallerArguments)
    $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File',('"'+$PSCommandPath+'"'),'-Mode',$RequestedMode)
    if ($RequestedMode -eq 'Preset') { $arguments += @('-Preset',$RequestedPreset) }
    if ($RequestedMode -in @('ExtensionBuild','ExtensionStage','ExtensionRollback')) {
        $arguments += @('-ExtensionProfile',$ExtensionProfile)
        if (-not [string]::IsNullOrWhiteSpace($TriageDirectory)) {
            $arguments += @('-TriageDirectory',('"' + $TriageDirectory + '"'))
        }
        if (-not [string]::IsNullOrWhiteSpace($ExtensionBackupPath)) {
            $arguments += @('-ExtensionBackupPath',('"' + $ExtensionBackupPath + '"'))
        }
        if ($RestoreTask) { $arguments += '-RestoreTask' }
    }
    foreach ($name in @('CoreMaxMHz','MemoryMaxMHz','CoreTopVoltageMv','CoreLevelsCsv','MemoryLevelsCsv')) {
        if ($CallerArguments.ContainsKey($name)) {
            $value = $CallerArguments[$name]
            $arguments += "-$name"
            $arguments += $(if ($value -is [array]) { $value -join ',' } else { [string]$value })
        }
    }
    if ($RequestedMode -notin @('ExtensionBuild','ExtensionStage','ExtensionRollback')) {
        $arguments += '-Apply'
    }
    if ($Restart) { $arguments += '-Restart' }
    Write-Host 'Requesting Administrator access...'
    Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList ($arguments -join ' ')
}

class V340DetachedTarget {
    [string] $InstanceId
    [string] $Key
    [string] $DriverDesc
    [string] $InfPath
    [string] $PowerPlayHash
}

class V340RegValueBackup {
    [string] $Name
    [bool] $Present
    [string] $Kind
    [string] $ValueText
}

class V340KeyBackup {
    [string] $InstanceId
    [string] $Key
    [V340RegValueBackup[]] $Values
}

class V340TaskBackup {
    [string] $TaskPath
    [string] $TaskName
    [string] $State
    [string] $XmlPath
}

class V340ExtensionDriverInfo {
    [string] $PublishedName
    [string] $OriginalName
    [string] $ProviderName
    [string] $ClassName
    [string] $ExtensionId
    [string] $DriverVersion
    [string] $SignerName
}

class V340ExtensionBuildResult {
    [string] $Profile
    [string] $InfPath
    [string] $CatalogPath
    [string] $BinaryPath
    [string] $BinaryHash
    [string] $EmbeddedHash
    [string] $ExtensionId
    [string] $DriverVer
    [string] $TargetHardwareId
    [string] $OsCaption
    [int] $OsBuild
    [string] $CatalogTool
    [bool] $CatalogSigned
    [string] $SignerThumbprint
    [V340ExtensionDriverInfo[]] $ConflictingExtensions
    [bool] $BaseDriverPresent
}

$expectedExtensionId = '{dcc0a11c-ef66-4b1d-b53b-f345cfb7f8af}'
$expectedHardwareId = 'PCI\VEN_1002&DEV_6864&SUBSYS_0C001002&REV_05'
$expectedCertThumbprint = '01F1591A8ECB6F462DA84BC14B174A1DF626221B'

function Resolve-KitTool([string]$toolName) {
    $kitCandidate = Join-Path 'C:\bin\windowskit' $toolName
    if (Test-Path -LiteralPath $kitCandidate -PathType Leaf) { return $kitCandidate }
    $cmd = Get-Command $toolName -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { return $cmd.Source }
    foreach ($root in @("${env:ProgramFiles(x86)}\Windows Kits\10\bin")) {
        if (Test-Path -LiteralPath $root) {
            $found = Get-ChildItem -LiteralPath $root -Recurse -Filter $toolName -ErrorAction SilentlyContinue |
                Where-Object { $_.Directory.Name -eq 'x64' } | Select-Object -First 1
            if ($null -ne $found) { return $found.FullName }
        }
    }
    return $null
}

function Get-PublishedExtensionDrivers {
    $lines = @(& pnputil.exe /enum-drivers 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "pnputil /enum-drivers failed with exit code $LASTEXITCODE" }
    $drivers = [Collections.Generic.List[V340ExtensionDriverInfo]]::new()
    $current = $null
    foreach ($rawLine in $lines) {
        $line = [string]$rawLine
        if ($line -match '^\s*Published Name:\s*(.+?)\s*$') {
            $current = [V340ExtensionDriverInfo]::new()
            $current.PublishedName = $matches[1]
            $drivers.Add($current)
            continue
        }
        if ($null -eq $current) { continue }
        if ($line -match '^\s*Original Name:\s*(.+?)\s*$') { $current.OriginalName = $matches[1] }
        elseif ($line -match '^\s*Provider Name:\s*(.+?)\s*$') { $current.ProviderName = $matches[1] }
        elseif ($line -match '^\s*Class Name:\s*(.+?)\s*$') { $current.ClassName = $matches[1] }
        elseif ($line -match '^\s*Extension ID:\s*(.+?)\s*$') { $current.ExtensionId = $matches[1] }
        elseif ($line -match '^\s*Driver Version:\s*(.+?)\s*$') { $current.DriverVersion = $matches[1] }
        elseif ($line -match '^\s*Signer Name:\s*(.+?)\s*$') { $current.SignerName = $matches[1] }
    }
    $drivers.ToArray()
}

function Get-DetachedV340Targets {
    $enumRoot = 'HKLM:\SYSTEM\CurrentControlSet\Enum\PCI'
    $classPrefix = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\'
    $found = [Collections.Generic.List[V340DetachedTarget]]::new()
    $hwKeys = @(Get-ChildItem -LiteralPath $enumRoot -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -like 'VEN_1002&DEV_6864&SUBSYS_0C001002&REV_05*' })
    foreach ($hwKey in $hwKeys) {
        foreach ($instKey in (Get-ChildItem -LiteralPath $hwKey.PSPath -ErrorAction SilentlyContinue)) {
            $ep = Get-ItemProperty -LiteralPath $instKey.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $ep -or [string]::IsNullOrWhiteSpace($ep.Driver)) { continue }
            if ($ep.Driver -notmatch '^\{4d36e968-e325-11ce-bfc1-08002be10318\}\\\d{4}$') { continue }
            $classPath = $classPrefix + $ep.Driver
            $cp = Get-ItemProperty -LiteralPath $classPath -ErrorAction SilentlyContinue
            if ($null -eq $cp -or $cp.DriverDesc -notmatch 'V340L') { continue }
            $ppProp = $cp.PSObject.Properties[$valueName]
            $ppHash = if ($null -ne $ppProp -and $null -ne $ppProp.Value) { Get-Hash ([byte[]]$ppProp.Value) } else { '' }
            $t = [V340DetachedTarget]::new()
            $t.InstanceId = 'PCI\' + $hwKey.PSChildName + '\' + $instKey.PSChildName
            $t.Key = $classPath
            $t.DriverDesc = [string]$cp.DriverDesc
            $t.InfPath = [string]$cp.InfPath
            $t.PowerPlayHash = $ppHash
            $found.Add($t)
        }
    }
    @($found | Sort-Object Key)
}

function Invoke-ExtensionBuild([string]$triageRoot, [string]$requestedProfile) {
    $driverDir = Join-Path $triageRoot 'driver'
    $infPath = Join-Path $driverDir 'V340L-PowerPolicy.inf'
    $binPath = Join-Path $triageRoot ($requestedProfile + '.bin')
    $catPath = Join-Path $driverDir 'V340L-PowerPolicy.cat'
    if (-not (Test-Path -LiteralPath $infPath -PathType Leaf)) { throw "Extension INF not found: $infPath" }
    if (-not (Test-Path -LiteralPath $binPath -PathType Leaf)) { throw "Profile binary not found: $binPath" }

    $binBytes = [IO.File]::ReadAllBytes($binPath)
    Check-Table $binBytes
    $binHash = Get-Hash $binBytes

    $infText = [IO.File]::ReadAllText($infPath)
    if ($infText -notmatch '(?im)^\s*Class\s*=\s*Extension\b') { throw 'INF Class must be Extension.' }
    if ($infText -notmatch '(?im)^\s*ClassGuid\s*=\s*\{e2f84ce7-8efa-411c-aa69-97454ca4cb57\}\s*$') { throw 'INF ClassGuid mismatch.' }
    if ($infText -notmatch ('(?im)^\s*ExtensionId\s*=\s*' + [regex]::Escape($expectedExtensionId) + '\s*$')) {
        throw "INF ExtensionId must be $expectedExtensionId."
    }
    if ($infText -notmatch [regex]::Escape($expectedHardwareId)) { throw "INF does not target $expectedHardwareId." }
    if ($infText -notmatch '(?im)^\s*HKR,,EnableUlps,0x00010001,0\s*$') { throw 'INF missing EnableUlps=0.' }
    if ($infText -notmatch '(?im)^\s*HKR,,PP_GPUPowerDownEnabled,0x00010001,0\s*$') { throw 'INF missing PP_GPUPowerDownEnabled=0.' }

    $hexMatch = [regex]::Match($infText, '(?im)^(\s*HKR,,PP_PhmSoftPowerPlayTable,0x00000001,)([0-9a-fA-F,]+)\s*$')
    if (-not $hexMatch.Success) { throw 'INF missing PP_PhmSoftPowerPlayTable binary entry.' }
    $embeddedBytes = [byte[]]@($hexMatch.Groups[2].Value.Split(',') | ForEach-Object { [Convert]::ToByte($_, 16) })
    $embeddedHash = Get-Hash $embeddedBytes

    if ($embeddedHash -ne $binHash) {
        $hexList = ($binBytes | ForEach-Object { $_.ToString('x2') }) -join ','
        $updatedText = $infText.Substring(0, $hexMatch.Groups[2].Index) + $hexList + $infText.Substring($hexMatch.Groups[2].Index + $hexMatch.Groups[2].Length)
        $descMatch = [regex]::Match($updatedText, '(?im)^(\s*Description\s*=\s*")[^"]+("\s*)$')
        if ($descMatch.Success) {
            $updatedText = $updatedText.Substring(0, $descMatch.Index) + $descMatch.Groups[1].Value + "V340L $requestedProfile Power Policy" + $descMatch.Groups[2].Value + $updatedText.Substring($descMatch.Index + $descMatch.Length)
        }
        $verMatch = [regex]::Match($updatedText, '(?im)^(\s*DriverVer\s*=\s*\d{2}/\d{2}/\d{4},\d+\.\d+\.\d+\.)(\d+)\s*$')
        if ($verMatch.Success) {
            $nextRev = ([int]$verMatch.Groups[2].Value) + 1
            $updatedText = $updatedText.Substring(0, $verMatch.Index) + $verMatch.Groups[1].Value + [string]$nextRev + $updatedText.Substring($verMatch.Index + $verMatch.Length)
        }
        [IO.File]::WriteAllText($infPath, $updatedText, [Text.UTF8Encoding]::new($false))
        $infText = [IO.File]::ReadAllText($infPath)
        $hexMatch2 = [regex]::Match($infText, '(?im)^(\s*HKR,,PP_PhmSoftPowerPlayTable,0x00000001,)([0-9a-fA-F,]+)\s*$')
        $embeddedBytes = [byte[]]@($hexMatch2.Groups[2].Value.Split(',') | ForEach-Object { [Convert]::ToByte($_, 16) })
        $embeddedHash = Get-Hash $embeddedBytes
        if ($embeddedHash -ne $binHash) { throw 'INF PowerPlay readback hash mismatch after update.' }
    }

    $driverVerMatch = [regex]::Match($infText, '(?im)^\s*DriverVer\s*=\s*(.+?)\s*$')
    $driverVer = if ($driverVerMatch.Success) { $driverVerMatch.Groups[1].Value.Trim() } else { '' }

    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $osBuild = [int]$cv.CurrentBuild
    $osCaption = "$($cv.ProductName) ($($cv.DisplayVersion), build $osBuild.$($cv.UBR))"

    $published = @(Get-PublishedExtensionDrivers)
    $basePresent = (@($published | Where-Object { $_.PublishedName -ieq 'oem11.inf' -and $_.OriginalName -ieq 'u0385558.inf' }).Count -gt 0)
    $conflicts = [Collections.Generic.List[V340ExtensionDriverInfo]]::new()
    $repoRoot = 'C:\Windows\System32\DriverStore\FileRepository'
    foreach ($drv in ($published | Where-Object { $_.ClassName -ieq 'Extension' -and $_.ExtensionId -ine $expectedExtensionId })) {
        $dirMatches = @(Get-ChildItem -LiteralPath $repoRoot -Directory -Filter ($drv.OriginalName + '_*') -ErrorAction SilentlyContinue)
        foreach ($d in $dirMatches) {
            $infFile = Join-Path $d.FullName $drv.OriginalName
            if (Test-Path -LiteralPath $infFile) {
                $txt = [IO.File]::ReadAllText($infFile)
                if ($txt -match '6864|PP_PhmSoftPowerPlayTable|PP_GPUPowerDownEnabled|EnableUlps\b') {
                    $conflicts.Add($drv)
                }
            }
        }
    }

    $inf2cat = Resolve-KitTool 'inf2cat.exe'
    $makecat = Resolve-KitTool 'makecat.exe'
    $catalogTool = ''
    if ($null -ne $inf2cat) {
        $osArg = if ($osBuild -ge 26100) { '10_GE_X64' } elseif ($osBuild -ge 22000) { '10_NI_X64' } else { '10_VB_X64' }
        & $inf2cat "/driver:$driverDir" "/os:$osArg" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "inf2cat.exe failed with exit code $LASTEXITCODE" }
        $catalogTool = "inf2cat.exe (/os:$osArg)"
    } elseif ($null -ne $makecat) {
        $cdfPath = Join-Path $driverDir 'V340L-PowerPolicy.cdf'
        $cdfContent = @(
            '[CatalogHeader]',
            'Name=V340L-PowerPolicy.cat',
            "ResultDir=$driverDir",
            'PublicVersion=0x0000001',
            'CatalogVersion=2',
            'HashAlgorithms=SHA256',
            'CATATTR1=0x10010001:OSAttr:2:10.0^X64',
            '',
            '[CatalogFiles]',
            "<HASH>V340L-PowerPolicy.inf=$infPath"
        ) -join "`r`n"
        [IO.File]::WriteAllText($cdfPath, $cdfContent + "`r`n", [Text.Encoding]::ASCII)
        try {
            & $makecat -v $cdfPath | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "makecat.exe failed with exit code $LASTEXITCODE" }
        } finally {
            Remove-Item -LiteralPath $cdfPath -Force -ErrorAction SilentlyContinue
        }
        $catalogTool = 'makecat.exe (CatalogVersion=2, SHA256, OSAttr=2:10.0^X64)'
    } else {
        throw 'Neither inf2cat.exe nor makecat.exe was found.'
    }
    if (-not (Test-Path -LiteralPath $catPath -PathType Leaf)) { throw "Catalog was not created: $catPath" }

    $signtool = Resolve-KitTool 'signtool.exe'
    if ($null -eq $signtool) { throw 'signtool.exe not found.' }
    $sig = Get-AuthenticodeSignature -LiteralPath $catPath
    $isSigned = ($sig.Status -eq [Management.Automation.SignatureStatus]::Valid)

    $res = [V340ExtensionBuildResult]::new()
    $res.Profile = $requestedProfile
    $res.InfPath = $infPath
    $res.CatalogPath = $catPath
    $res.BinaryPath = $binPath
    $res.BinaryHash = $binHash
    $res.EmbeddedHash = $embeddedHash
    $res.ExtensionId = $expectedExtensionId
    $res.DriverVer = $driverVer
    $res.TargetHardwareId = $expectedHardwareId
    $res.OsCaption = $osCaption
    $res.OsBuild = $osBuild
    $res.CatalogTool = $catalogTool
    $res.CatalogSigned = $isSigned
    $res.SignerThumbprint = $expectedCertThumbprint
    $res.ConflictingExtensions = $conflicts.ToArray()
    $res.BaseDriverPresent = $basePresent
    return $res
}
class V340TriageStageReceipt {
    [string] $TimeUtc
    [string] $Mode
    [string] $Profile
    [string] $ExtensionId
    [string] $PublishedExtensionName
    [string] $BaseDriverName
    [string] $InfPath
    [string] $CatalogPath
    [string] $PowerPlaySha256
    [string] $BackupJsonPath
    [string[]] $DisabledTasks
    [string[]] $SeededClassKeys
}

function Invoke-ExtensionSign([string]$infPath, [string]$catPath) {
    $signtool = Resolve-KitTool 'signtool.exe'
    if ($null -eq $signtool) { throw 'signtool.exe not found.' }
    & $signtool sign /fd SHA256 /sm /s My /sha1 $expectedCertThumbprint /v $catPath
    if ($LASTEXITCODE -ne 0) { throw "signtool sign failed with exit code $LASTEXITCODE" }
    & $signtool verify /v /pa /c $catPath $infPath
    if ($LASTEXITCODE -ne 0) { throw "signtool verify /pa failed with exit code $LASTEXITCODE" }
}

function Export-DetachedPolicyBackup([V340DetachedTarget[]]$detachedTargets, [string]$backupFile) {
    $names = @($valueName,'EnableUlps','EnableUlps_NA','PP_GPUPowerDownEnabled','KMD_EnablePageMigration','KMD_VirtualSegmentSize')
    $entries = [Collections.Generic.List[V340KeyBackup]]::new()
    foreach ($dt in $detachedTargets) {
        $regItem = Get-Item -LiteralPath $dt.Key
        $regProps = Get-ItemProperty -LiteralPath $dt.Key
        $vals = [Collections.Generic.List[V340RegValueBackup]]::new()
        foreach ($name in $names) {
            $p = $regProps.PSObject.Properties[$name]
            $rv = [V340RegValueBackup]::new()
            $rv.Name = $name
            if ($null -eq $p) {
                $rv.Present = $false
                $rv.Kind = ''
                $rv.ValueText = ''
            } else {
                $rv.Present = $true
                $rv.Kind = $regItem.GetValueKind($name).ToString()
                $rv.ValueText = if ($p.Value -is [byte[]]) { [Convert]::ToBase64String([byte[]]$p.Value) } else { [string]$p.Value }
            }
            $vals.Add($rv)
        }
        $kb = [V340KeyBackup]::new()
        $kb.InstanceId = $dt.InstanceId
        $kb.Key = $dt.Key
        $kb.Values = $vals.ToArray()
        $entries.Add($kb)
    }
    $entries.ToArray() | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $backupFile -Encoding utf8
}

function Restore-DetachedPolicyBackup([V340KeyBackup[]]$entries) {
    foreach ($entry in $entries) {
        foreach ($v in $entry.Values) {
            if (-not $v.Present) {
                Remove-ItemProperty -LiteralPath $entry.Key -Name $v.Name -ErrorAction SilentlyContinue
                continue
            }
            if ($v.Kind -eq 'Binary') {
                $rawBytes = [Convert]::FromBase64String($v.ValueText)
                New-ItemProperty -LiteralPath $entry.Key -Name $v.Name -PropertyType Binary -Value $rawBytes -Force | Out-Null
            } elseif ($v.Kind -eq 'DWord') {
                New-ItemProperty -LiteralPath $entry.Key -Name $v.Name -PropertyType DWord -Value ([int]$v.ValueText) -Force | Out-Null
            } else {
                New-ItemProperty -LiteralPath $entry.Key -Name $v.Name -PropertyType String -Value $v.ValueText -Force | Out-Null
            }
        }
    }
}

if ($Mode -eq 'ExtensionBuild') {
    $build = Invoke-ExtensionBuild $TriageDirectory $ExtensionProfile
    Write-Host "Extension INF validated: $($build.InfPath)"
    Write-Host "  OS: $($build.OsCaption)"
    Write-Host "  Profile: $($build.Profile) | Binary SHA256: $($build.BinaryHash)"
    Write-Host "  Embedded INF SHA256: $($build.EmbeddedHash)"
    Write-Host "  ExtensionId: $($build.ExtensionId) | DriverVer: $($build.DriverVer)"
    Write-Host "  Target HWID: $($build.TargetHardwareId)"
    Write-Host "  Base driver oem11.inf present: $($build.BaseDriverPresent)"
    Write-Host "  Conflicting extensions found: $($build.ConflictingExtensions.Count)"
    Write-Host "  Catalog ($($build.CatalogTool)): $($build.CatalogPath)"
    if (Test-Administrator) {
        Invoke-ExtensionSign $build.InfPath $build.CatalogPath
        $build.CatalogSigned = $true
        Write-Host "  Catalog signed and verified with CN=V340L Test ($($build.SignerThumbprint))."
    } else {
        Write-Warning "Catalog built unsigned (non-elevated session cannot read LocalMachine\\My private key $($build.SignerThumbprint)). Run -Mode ExtensionStage as Administrator to sign, disable the old boot writer, seed detached keys, and stage into DriverStore."
    }
    return
}

if ($Mode -eq 'ExtensionStage') {
    if (-not (Test-Administrator)) { Request-Elevation $Mode $Preset $PSBoundParameters; return }
    $build = Invoke-ExtensionBuild $TriageDirectory $ExtensionProfile
    if (-not $build.BaseDriverPresent) { throw 'Base driver oem11.inf (u0385558.inf) is missing; refusing to stage extension.' }
    if ($build.ConflictingExtensions.Count -gt 0) {
        $names = ($build.ConflictingExtensions | ForEach-Object { "$($_.PublishedName) ($($_.OriginalName))" }) -join ', '
        throw "Conflicting extension packages detected: $names"
    }
    Invoke-ExtensionSign $build.InfPath $build.CatalogPath

    $backupDir = Join-Path $bootDir 'backups'
    [IO.Directory]::CreateDirectory($backupDir) | Out-Null
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')

    $taskBackups = [Collections.Generic.List[V340TaskBackup]]::new()
    $disabledTasks = [Collections.Generic.List[string]]::new()
    $allTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue)
    foreach ($task in $allTasks) {
        $actText = ($task.Actions | ForEach-Object {
    $Exec = $_.PSObject.Properties['Execute']
    $ArgsProperty = $_.PSObject.Properties['Arguments']
    if ($null -ne $Exec) {
        $ArgumentText = if ($null -ne $ArgsProperty) {
            $ArgsProperty.Value
        } else { '' }
        "$($Exec.Value) $ArgumentText"
    }
}) -join ' '
        if ($task.TaskName -match 'V340|PowerPlay' -or $actText -match 'Apply-V340L-PowerPlayAtBoot|V340L-PowerPlay') {
            $xmlOut = Join-Path $backupDir ("task-$($task.TaskName)-$stamp.xml")
            Export-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath | Set-Content -LiteralPath $xmlOut -Encoding utf8
            $tb = [V340TaskBackup]::new()
            $tb.TaskPath = $task.TaskPath
            $tb.TaskName = $task.TaskName
            $tb.State = [string]$task.State
            $tb.XmlPath = $xmlOut
            $taskBackups.Add($tb)
            if ($task.State -ne 'Disabled') {
                Disable-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath | Out-Null
            }
            $disabledTasks.Add(($task.TaskPath + $task.TaskName))
        }
    }
    $taskBackupJson = Join-Path $backupDir "tasks-before-extension-$stamp.json"
    $taskBackups.ToArray() | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $taskBackupJson -Encoding utf8

    $detached = @(Get-DetachedV340Targets)
    if ($detached.Count -eq 0) { throw 'No detached V340L 22Q4 class keys found; no writes made.' }
    $regBackupFile = Join-Path $backupDir "extension-before-$stamp.json"
    Export-DetachedPolicyBackup $detached $regBackupFile
    $backupEntries = @([System.Text.Json.JsonSerializer]::Deserialize((Get-Content -LiteralPath $regBackupFile -Raw), [V340KeyBackup[]]))

    $profileBytes = [IO.File]::ReadAllBytes($build.BinaryPath)
    $seededKeys = [Collections.Generic.List[string]]::new()
    try {
        foreach ($dt in $detached) {
            New-ItemProperty -LiteralPath $dt.Key -Name $valueName -PropertyType Binary -Value $profileBytes -Force | Out-Null
            New-ItemProperty -LiteralPath $dt.Key -Name 'EnableUlps' -PropertyType DWord -Value 0 -Force | Out-Null
            New-ItemProperty -LiteralPath $dt.Key -Name 'PP_GPUPowerDownEnabled' -PropertyType DWord -Value 0 -Force | Out-Null
            New-ItemProperty -LiteralPath $dt.Key -Name 'KMD_EnablePageMigration' -PropertyType DWord -Value 0 -Force | Out-Null
            New-ItemProperty -LiteralPath $dt.Key -Name 'KMD_VirtualSegmentSize' -PropertyType DWord -Value 0 -Force | Out-Null
            $rbBytes = [byte[]](Get-ItemPropertyValue -LiteralPath $dt.Key -Name $valueName)
            if ((Get-Hash $rbBytes) -ne $build.BinaryHash) { throw "PowerPlay readback mismatch at $($dt.Key)" }
            if ((Get-ItemPropertyValue -LiteralPath $dt.Key -Name 'EnableUlps') -ne 0) { throw "EnableUlps readback mismatch at $($dt.Key)" }
            if ((Get-ItemPropertyValue -LiteralPath $dt.Key -Name 'PP_GPUPowerDownEnabled') -ne 0) { throw "PP_GPUPowerDownEnabled readback mismatch at $($dt.Key)" }
            $seededKeys.Add($dt.Key)
        }
    } catch {
        Restore-DetachedPolicyBackup $backupEntries
        throw
    }

    $addOut = @(& pnputil.exe /add-driver $build.InfPath 2>&1)
    if ($LASTEXITCODE -ne 0) {
        Restore-DetachedPolicyBackup $backupEntries
        throw ("pnputil /add-driver failed ($LASTEXITCODE): " + ($addOut -join ' '))
    }
    $afterDrivers = @(Get-PublishedExtensionDrivers)
    $extPublished = @($afterDrivers | Where-Object { $_.ExtensionId -ieq $expectedExtensionId })
    if ($extPublished.Count -ne 1) { throw "Expected 1 published extension for $expectedExtensionId, found $($extPublished.Count)." }
    $baseStillThere = @($afterDrivers | Where-Object { $_.PublishedName -ieq 'oem11.inf' -and $_.OriginalName -ieq 'u0385558.inf' })
    if ($baseStillThere.Count -ne 1) { throw 'Base driver oem11.inf check failed after staging!' }

    $receipt = [V340TriageStageReceipt]::new()
    $receipt.TimeUtc = [DateTime]::UtcNow.ToString('o')
    $receipt.Mode = 'ExtensionStage'
    $receipt.Profile = $build.Profile
    $receipt.ExtensionId = $build.ExtensionId
    $receipt.PublishedExtensionName = $extPublished[0].PublishedName
    $receipt.BaseDriverName = 'oem11.inf'
    $receipt.InfPath = $build.InfPath
    $receipt.CatalogPath = $build.CatalogPath
    $receipt.PowerPlaySha256 = $build.BinaryHash
    $receipt.BackupJsonPath = $regBackupFile
    $receipt.DisabledTasks = $disabledTasks.ToArray()
    $receipt.SeededClassKeys = $seededKeys.ToArray()
    $receiptPath = Join-Path $backupDir "extension-stage-receipt-$stamp.json"
    $receipt | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $receiptPath -Encoding utf8
    Write-Host "Staged $($extPublished[0].PublishedName) ($($build.Profile), $($build.BinaryHash)) with oem11.inf intact."
    Write-Host "Seeded $($seededKeys.Count) detached V340L key(s). Receipt: $receiptPath"
    return
}

if ($Mode -eq 'ExtensionRollback') {
    if (-not (Test-Administrator)) { Request-Elevation $Mode $Preset $PSBoundParameters; return }
    $backupDir = Join-Path $bootDir 'backups'
    $targetBackup = $ExtensionBackupPath
    if ([string]::IsNullOrWhiteSpace($targetBackup)) {
        $latest = Get-ChildItem -LiteralPath $backupDir -Filter 'extension-before-*.json' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
        if ($null -eq $latest) { throw "No extension-before-*.json backup found in $backupDir" }
        $targetBackup = $latest.FullName
    }
    if (-not (Test-Path -LiteralPath $targetBackup -PathType Leaf)) { throw "Backup file not found: $targetBackup" }
    $entries = @([System.Text.Json.JsonSerializer]::Deserialize((Get-Content -LiteralPath $targetBackup -Raw), [V340KeyBackup[]]))
    Restore-DetachedPolicyBackup $entries
    Write-Host "Restored $($entries.Count) detached V340L key(s) from $targetBackup."

    $published = @(Get-PublishedExtensionDrivers)
    $extDrivers = @($published | Where-Object { $_.ExtensionId -ieq $expectedExtensionId })
    foreach ($ed in $extDrivers) {
        if ($ed.PublishedName -ieq 'oem11.inf' -or $ed.OriginalName -ieq 'u0385558.inf') {
            throw "Refusing to delete base driver $($ed.PublishedName)."
        }
        & pnputil.exe /delete-driver $ed.PublishedName /uninstall
        if ($LASTEXITCODE -ne 0) { throw "pnputil /delete-driver $($ed.PublishedName) failed ($LASTEXITCODE)." }
        Write-Host "Removed extension $($ed.PublishedName) ($($ed.OriginalName)); oem11.inf preserved."
    }
    if ($RestoreTask) {
        $latestTaskFile = Get-ChildItem -LiteralPath $backupDir -Filter 'tasks-before-extension-*.json' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
        if ($null -ne $latestTaskFile) {
            $tasks = @([System.Text.Json.JsonSerializer]::Deserialize((Get-Content -LiteralPath $latestTaskFile.FullName -Raw), [V340TaskBackup[]]))
            foreach ($tb in $tasks) {
                if ($tb.State -ne 'Disabled') {
                    Enable-ScheduledTask -TaskName $tb.TaskName -TaskPath $tb.TaskPath | Out-Null
                    Write-Host "Re-enabled scheduled task $($tb.TaskPath)$($tb.TaskName)."
                }
            }
        }
    }
    return
}

if ($Help -or ($Mode -eq 'Status' -and -not $Apply)) { Show-Help }
$targets = @(Get-Targets)
if ($Mode -ne 'Tui') {
Write-Host "Discovered $($targets.Count) present V340L die(s)."
foreach ($target in $targets) {
    if ($Mode -eq 'HBCC') { continue }
    if (-not $List -and ($Mode -ne 'Status' -or $PSBoundParameters.ContainsKey('CoreMaxMHz') -or
        $PSBoundParameters.ContainsKey('MemoryMaxMHz') -or $CoreLevelsMHz.Count -gt 0 -or $MemoryLevelsMHz.Count -gt 0)) {
        Write-Host "  $($target.Key.Split('\')[-1]) $($target.InstanceId.Split('\')[-1]) core-max=$(if($null -ne $target.Bytes){Get-Clock $target.Bytes $coreOffsets[-1]}else{'no-table'})"
        continue
    }
    Write-Host "  $($target.InstanceId)"
    Write-Host "    $($target.Key)"
    if ($null -ne $target.Bytes) {
        Write-Host "    PowerPlay 8.1 SHA256 $($target.Hash)"
        Write-Host "    Core MHz: $(@(foreach ($offset in $coreOffsets) { Get-Clock $target.Bytes $offset }) -join ', ')"
        Write-Host "    Memory MHz: $(@(foreach ($offset in $memoryOffsets) { Get-Clock $target.Bytes $offset }) -join ', ')"
    } else { Write-Host '    No SPPT override installed; supply a verified Vega 10 8.1 table before editing.' }
}
}
if ($Mode -eq 'Status' -and -not $Apply -and -not $PSBoundParameters.ContainsKey('CoreMaxMHz') -and
    -not $PSBoundParameters.ContainsKey('MemoryMaxMHz') -and -not $PSBoundParameters.ContainsKey('CoreTopVoltageMv') -and $CoreLevelsMHz.Count -eq 0 -and
    $MemoryLevelsMHz.Count -eq 0) { return }
if ($Mode -eq 'HBCC') {
    $names = @('KMD_EnablePageMigration','KMD_VirtualSegmentSize')
    foreach ($target in $targets) {
        $item = Get-ItemProperty -LiteralPath $target.Key
        foreach ($name in $names) {
            $p = $item.PSObject.Properties[$name]
            Write-Host "  $($target.Key.Split('\')[-1]) $name=$(if ($null -eq $p) { '<absent>' } else { $p.Value })"
        }
    }
    if (-not $Apply) { Write-Host 'Preview only. -Apply sets both values to DWORD 0; reboot afterward.'; return }
    if ($targets.Count -eq 0) { throw 'No present V340L dies; no writes made.' }
    if (-not (Test-Administrator)) { Request-Elevation 'HBCC' $Preset $PSBoundParameters; return }
    $backupDir = Join-Path $bootDir 'backups'
    [IO.Directory]::CreateDirectory($backupDir) | Out-Null
    $backup = @(foreach ($target in $targets) {
        $item = Get-ItemProperty -LiteralPath $target.Key
        [pscustomobject]@{InstanceId=$target.InstanceId;Key=$target.Key;Values=@(foreach ($name in $names) {
            $p=$item.PSObject.Properties[$name]
            [pscustomobject]@{Name=$name;Present=($null -ne $p);Value=$(if($null -ne $p){$p.Value}else{$null});Kind=$(if($null -ne $p){(Get-Item -LiteralPath $target.Key).GetValueKind($name).ToString()}else{$null})}
        })}
    })
    $backupPath = Join-Path $backupDir ('hbcc-before-'+[DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')+'.json')
    $backup | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $backupPath
    try {
        foreach ($target in $targets) {
            foreach ($name in $names) { New-ItemProperty -LiteralPath $target.Key -Name $name -PropertyType DWord -Value 0 -Force | Out-Null }
        }
        foreach ($target in $targets) {
            foreach ($name in $names) {
                if ((Get-ItemPropertyValue -LiteralPath $target.Key -Name $name) -ne 0) { throw "HBCC readback failed at $($target.Key) $name" }
            }
        }
    } catch {
        foreach ($entry in $backup) {
            foreach ($value in $entry.Values) {
                if ($value.Present) { New-ItemProperty -LiteralPath $entry.Key -Name $value.Name -PropertyType $value.Kind -Value $value.Value -Force | Out-Null }
                else { Remove-ItemProperty -LiteralPath $entry.Key -Name $value.Name -ErrorAction SilentlyContinue }
            }
        }
        throw
    }
    Write-Host "HBCC KMD overrides verified on $($targets.Count) die(s). Backup: $backupPath"
    Write-Host 'Reboot, then check Task Manager dedicated memory (expected about 8 GiB per die).'
    if ($Restart) { Restart-Computer -Force }
    return
}
if ($Mode -eq 'Tui') {
    . (Join-Path $PSScriptRoot 'V340L-TUI.ps1')
    $choice = Invoke-V340Tui $targets $coreOffsets $memoryOffsets
    if ($null -eq $choice) { return }
    $Mode = $choice.Mode
    $Preset = $choice.Preset
    if ($choice.CoreMaxMHz -gt 0) { $CoreMaxMHz = [int]$choice.CoreMaxMHz; $PSBoundParameters['CoreMaxMHz'] = $CoreMaxMHz }
    if ($choice.MemoryMaxMHz -gt 0) { $MemoryMaxMHz = [int]$choice.MemoryMaxMHz; $PSBoundParameters['MemoryMaxMHz'] = $MemoryMaxMHz }
    $Apply = $true
}
if ($targets.Count -eq 0) { throw 'No present V340L dies; no writes made.' }
if (@($targets | Where-Object { $null -eq $_.Bytes }).Count -gt 0) { throw 'A present die lacks an SPPT override; no writes made.' }
$hashes = @($targets | Select-Object -ExpandProperty Hash -Unique)
if ($hashes.Count -ne 1) { throw 'Present registry tables differ. Resolve this before applying one shared profile.' }

$candidate = [byte[]]$targets[0].Bytes.Clone()
$core = @(foreach ($offset in $coreOffsets) { Get-Clock $candidate $offset })
$memory = @(foreach ($offset in $memoryOffsets) { Get-Clock $candidate $offset })
if ($Mode -eq 'Floor') {
    $core = @(300,300,300,300,300,300,300,300)
    $memory = @(167,167,167,167)
}
if ($Mode -eq 'Preset') {
    $ceiling = switch ($Preset) {
        'VeryLow' { @(600,300) }
        'Low' { @(750,470) }
        'Quiet' { @(900,600) }
        'Balanced' { @(1050,700) }
        'Fast' { @(1200,800) }
    }
    $core = @($core | ForEach-Object { [Math]::Min($_,$ceiling[0]) })
    $memory = @($memory | ForEach-Object { [Math]::Min($_,$ceiling[1]) })
    $core[7] = $ceiling[0]
    $memory[3] = $ceiling[1]
}
if ($CoreLevelsMHz.Count -gt 0 -and $PSBoundParameters.ContainsKey('CoreMaxMHz')) {
    throw 'Use either -CoreMaxMHz or -CoreLevelsMHz.'
}
if ($MemoryLevelsMHz.Count -gt 0 -and $PSBoundParameters.ContainsKey('MemoryMaxMHz')) {
    throw 'Use either -MemoryMaxMHz or -MemoryLevelsMHz.'
}
if ($CoreLevelsMHz.Count -gt 0) { $core = $CoreLevelsMHz }
elseif ($PSBoundParameters.ContainsKey('CoreMaxMHz')) { $core[7] = [int]$CoreMaxMHz }
if ($MemoryLevelsMHz.Count -gt 0) { $memory = $MemoryLevelsMHz }
elseif ($PSBoundParameters.ContainsKey('MemoryMaxMHz')) { $memory[3] = [int]$MemoryMaxMHz }
Check-Levels $core 8 200 1500 'Core'
Check-Levels $memory 4 167 945 'Memory'
for ($i=0; $i -lt 8; $i++) { Set-Clock $candidate $coreOffsets[$i] $core[$i] }
for ($i=0; $i -lt 4; $i++) { Set-Clock $candidate $memoryOffsets[$i] $memory[$i] }
if ($PSBoundParameters.ContainsKey('CoreTopVoltageMv')) {
    # Vega 10 8.1 GFXCLK entries carry VDDC lookup indices, not inline millivolts.
    $lookup = [BitConverter]::ToUInt16($candidate,62)
    $gfx = [BitConverter]::ToUInt16($candidate,58)
    $mem = [BitConverter]::ToUInt16($candidate,56)
    if ($lookup -lt 92 -or $lookup + 2 -gt $candidate.Length -or $candidate[$lookup] -ne 1) {
        throw 'Unsupported VDDC lookup table; no writes made.'
    }
    $count = [int]$candidate[$lookup+1]
    if ($count -ne 8 -or $lookup + 2 + 2*$count -gt $candidate.Length) {
        throw 'Unexpected VDDC lookup count; no writes made.'
    }
    $topIndex = [int]$candidate[$gfx+2+13*7+4]
    if ($topIndex -ne 7) { throw 'Top core state does not use VDDC lookup index 7; no writes made.' }
    foreach ($i in 0..6) {
        if ($candidate[$gfx+2+13*$i+4] -eq $topIndex) {
            throw 'Top VDDC index is shared by another core state; no writes made.'
        }
    }
    foreach ($i in 0..3) {
        if ($candidate[$mem+2+7*$i+4] -eq $topIndex) {
            throw 'Top VDDC index is shared by a memory state; no writes made.'
        }
    }
    $topOffset = $lookup+2+2*$topIndex
    $previousVoltage = [int][BitConverter]::ToUInt16($candidate,$topOffset-2)
    $currentVoltage = [int][BitConverter]::ToUInt16($candidate,$topOffset)
    if ($CoreTopVoltageMv -lt $previousVoltage -or $CoreTopVoltageMv -gt 1500) {
        throw "Top core voltage must be $previousVoltage-1500 mV; no writes made."
    }
    $encoded = [BitConverter]::GetBytes([uint16]$CoreTopVoltageMv)
    [Array]::Copy($encoded,0,$candidate,$topOffset,2)
    Write-Host "Top core VDDC lookup mV: $currentVoltage -> $CoreTopVoltageMv"
}
$newHash = Get-Hash $candidate
Write-Host "Target core MHz: $($core -join ', ')"
Write-Host "Target memory MHz: $($memory -join ', ')"
Write-Host "Target SHA256: $newHash"
if (-not $Apply) { Write-Host 'Preview only. Add -Apply to install this profile on every present die.'; return }
if (-not ($Mode -in @('Floor','Preset') -or $PSBoundParameters.ContainsKey('CoreMaxMHz') -or
    $PSBoundParameters.ContainsKey('MemoryMaxMHz') -or $PSBoundParameters.ContainsKey('CoreTopVoltageMv') -or $CoreLevelsMHz.Count -gt 0 -or $MemoryLevelsMHz.Count -gt 0)) {
    throw '-Apply requires a clock or voltage argument.'
}
if ($newHash -eq $hashes[0]) { Write-Host 'All present tables already match the requested profile.'; return }

if (-not (Test-Administrator)) { Request-Elevation $Mode $Preset $PSBoundParameters; return }

$bootManaged = (Test-Path -LiteralPath $bootTable) -and (Test-Path -LiteralPath $bootScript)
if ($bootManaged) {
    $oldBootBytes = [IO.File]::ReadAllBytes($bootTable)
    $oldBootHash = Get-Hash $oldBootBytes
    if ($oldBootHash -ne $hashes[0]) { throw 'Boot profile differs from the present registry tables; no writes made.' }
    $oldBootScript = [IO.File]::ReadAllText($bootScript)
    $expectedText = "`$expectedHash = '$oldBootHash'"
    if (-not $oldBootScript.Contains($expectedText)) { throw 'Boot task hash guard differs from installed profile; no writes made.' }
    $newBootScript = $oldBootScript.Replace($expectedText, "`$expectedHash = '$newHash'")
}
$backupDir = Join-Path $bootDir 'backups'
[IO.Directory]::CreateDirectory($backupDir) | Out-Null
$stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
$backupFile = Join-Path $backupDir "before-$stamp.json"
$backup = @($targets | ForEach-Object { [pscustomobject]@{InstanceId=$_.InstanceId;Key=$_.Key;BinaryBase64=[Convert]::ToBase64String($_.Bytes)} })
$backup | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $backupFile
$written = @()
try {
    foreach ($target in $targets) {
        $written += $target
        New-ItemProperty -LiteralPath $target.Key -Name $valueName -PropertyType Binary -Value $candidate -Force | Out-Null
        $readback = [byte[]](Get-ItemPropertyValue -LiteralPath $target.Key -Name $valueName)
        if ((Get-Hash $readback) -ne $newHash) { throw "Readback mismatch at $($target.Key)" }
    }
    if ($bootManaged) {
        [IO.File]::WriteAllBytes($bootTable,$candidate)
        [IO.File]::WriteAllText($bootScript,$newBootScript,[Text.UTF8Encoding]::new($false))
        if ((Get-Hash ([IO.File]::ReadAllBytes($bootTable))) -ne $newHash) { throw 'Boot table readback mismatch.' }
        if (-not ([IO.File]::ReadAllText($bootScript)).Contains("`$expectedHash = '$newHash'")) { throw 'Boot script readback mismatch.' }
    }
} catch {
    foreach ($target in $written) {
        New-ItemProperty -LiteralPath $target.Key -Name $valueName -PropertyType Binary -Value $target.Bytes -Force | Out-Null
    }
    if ($bootManaged) {
        [IO.File]::WriteAllBytes($bootTable,$oldBootBytes)
        [IO.File]::WriteAllText($bootScript,$oldBootScript,[Text.UTF8Encoding]::new($false))
    }
    throw
}
Write-Host "Applied identical registry tables to $($targets.Count) present die(s). Backup: $backupFile"
if (-not $bootManaged) { Write-Warning 'No managed boot task was found; this tool did not create one. Reapply after new device installation if needed.' }
Write-Host 'The driver loads the new clocks after a Windows restart.'
if ($Restart) { Restart-Computer -Force }
