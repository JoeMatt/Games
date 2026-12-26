param([ValidateSet('64bit','arm64')][string]$Architecture, [string]$ManifestPath, [string]$Root, [switch]$ReuseScoop)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Assert([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
    Write-Host "PASS: $Message"
}
if ((Test-Path $Root) -and !$ReuseScoop) { throw "Qualification root must be new: $Root" }
New-Item $Root -ItemType Directory -Force | Out-Null
Start-Transcript -Path (Join-Path $Root $(if ($ReuseScoop) { 'retry.log' } else { 'result.log' }))
try {
    $cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture
    Assert ($cpu -eq $(if ($Architecture -eq 'arm64') { 12 } else { 9 })) "Native Windows CPU architecture $Architecture ($cpu)"
    $env:SCOOP = Join-Path $Root 'scoop'
    $env:SCOOP_GLOBAL = Join-Path $Root 'global'
    $env:SCOOP_CACHE = Join-Path $Root 'cache'
    $installer = Join-Path $Root 'install.ps1'
    if (!$ReuseScoop) {
        Invoke-WebRequest https://get.scoop.sh -UseBasicParsing -OutFile $installer
        & $installer -ScoopDir $env:SCOOP -ScoopGlobalDir $env:SCOOP_GLOBAL -ScoopCacheDir $env:SCOOP_CACHE -RunAsAdmin
    }
    $scoop = Join-Path $env:SCOOP 'apps\scoop\current\bin\scoop.ps1'
    Assert (Test-Path $scoop) 'Scoop installed in isolated root'
    & $scoop config last_update (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss.fffffffK')
    $bucket = Join-Path $env:SCOOP 'buckets\vj-qualification\bucket'
    New-Item $bucket -ItemType Directory -Force | Out-Null
    $latest = Get-Content $ManifestPath -Raw | ConvertFrom-Json
    $old = Get-Content $ManifestPath -Raw | ConvertFrom-Json
    $old.version = '3.15.0'
    $old.architecture.'64bit'.url = $old.architecture.'64bit'.url.Replace('3.16.0','3.15.0')
    $old.architecture.'64bit'.hash = '46123456be6dbce6b3d5a05a19aad8667a55ee89683b1eefb9f0773efda08d4f'
    $old.architecture.arm64.url = $old.architecture.arm64.url.Replace('3.16.0','3.15.0')
    $old.architecture.arm64.hash = '135c117b9eaae30369fdd3cc3f216741a3c747e574c5d2c07720ca44d8f5acc9'
    $bucketManifest = Join-Path $bucket 'virtualjaguar.json'
    $old | ConvertTo-Json -Depth 20 | Set-Content -Encoding UTF8 $bucketManifest
    & $scoop install vj-qualification/virtualjaguar -a $Architecture
    $current = Join-Path $env:SCOOP 'apps\virtualjaguar\current'
    $exe = Join-Path $current 'virtualjaguar.exe'
    Assert (Test-Path (Join-Path $current 'portable.txt')) '3.15.0 portable install'
    Assert (Test-Path $exe) 'Executable present'
    $info = Get-Content (Join-Path $current 'scoop-manifest.json') -Raw | ConvertFrom-Json
    Assert ($info.version -eq '3.15.0') 'Installed 3.15.0'
    $bytes = [IO.File]::ReadAllBytes($exe)
    $machine = [BitConverter]::ToUInt16($bytes, [BitConverter]::ToInt32($bytes, 0x3c) + 4)
    Assert ($machine -eq $(if ($Architecture -eq 'arm64') { 0xaa64 } else { 0x8664 })) 'Installed executable matches native architecture'
    $rom = Join-Path $Root 'yarc.j64'
    Invoke-WebRequest https://raw.githubusercontent.com/libretro/virtualjaguar-libretro/v3.16.0/test/roms/yarc.j64 -UseBasicParsing -OutFile $rom
    function Run-App([string]$Version) {
        $stdout = Join-Path $Root "$Version.stdout.txt"
        $stderr = Join-Path $Root "$Version.stderr.txt"
        $proc = Start-Process -FilePath $exe -ArgumentList @('--headless','--data-dir',"`"$data`"",'--frames','60',"`"$rom`"") -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru -Wait
        Get-Content $stdout,$stderr
        Assert ($proc.ExitCode -eq 0) "$Version app headless execution"
        Assert ((Get-Content $stderr -Raw) -match 'ui\.emu_thread off -> wanted off') "$Version reads the persisted setting"
    }
    $data = Join-Path $current 'data'
    Assert (Test-Path $data) 'Scoop created portable data junction'
    New-Item (Join-Path $data 'saves') -ItemType Directory -Force | Out-Null
    $settings = Join-Path $data 'config.ini'
    Set-Content $settings @('ui.scale=1.25', 'ui.emu_thread=0')
    $sentinel = Join-Path $data 'saves\scoop-qualification.srm'
    Set-Content $sentinel 'qualification-save'
    $persist = Join-Path $env:SCOOP 'persist\virtualjaguar\data'
    Assert (Test-Path (Join-Path $persist 'config.ini')) 'Settings are linked to Scoop persistence'
    Run-App '3.15.0'
    $configHash = (Get-FileHash $settings).Hash
    $saveHash = (Get-FileHash $sentinel).Hash
    Copy-Item $ManifestPath $bucketManifest -Force
    & $scoop update virtualjaguar
    $info = Get-Content (Join-Path $current 'scoop-manifest.json') -Raw | ConvertFrom-Json
    Assert ($info.version -eq $latest.version) 'Upgraded to 3.16.0'
    Assert ((Get-FileHash $settings).Hash -eq $configHash) 'Settings preserved across upgrade'
    Assert ((Get-FileHash $sentinel).Hash -eq $saveHash) 'Save preserved across upgrade'
    Run-App '3.16.0'
    $configHash = (Get-FileHash $settings).Hash
    & $scoop uninstall virtualjaguar
    Assert (!(Test-Path $exe)) 'Uninstall removes application executable'
    Assert (!(Test-Path (Join-Path $env:SCOOP 'shims\virtualjaguar.exe'))) 'Uninstall removes shim'
    Assert ((Get-FileHash (Join-Path $persist 'config.ini')).Hash -eq $configHash) 'Uninstall retains settings'
    Assert ((Get-FileHash (Join-Path $persist 'saves\scoop-qualification.srm')).Hash -eq $saveHash) 'Uninstall retains save'
    & $scoop install vj-qualification/virtualjaguar -a $Architecture
    Assert ((Get-FileHash $settings).Hash -eq $configHash) 'Reinstall restores settings'
    Assert ((Get-FileHash $sentinel).Hash -eq $saveHash) 'Reinstall restores save'
    & $scoop uninstall virtualjaguar
    Assert (!(Test-Path $exe)) 'Final uninstall removes application'
    Write-Host 'QUALIFICATION PASS'
} finally { Stop-Transcript }
