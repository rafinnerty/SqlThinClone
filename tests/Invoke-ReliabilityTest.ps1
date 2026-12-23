# No Windows storage or SQL commands run here. The filesystem and locks are real.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path "$PSScriptRoot/../SqlThinClone/SqlThinClone.psd1").Path
$module = Import-Module $path -Force -PassThru
$root = Join-Path ([IO.Path]::GetTempPath()) ("tc-" + [guid]::NewGuid())
$originalHost = $env:COMPUTERNAME
if (-not $originalHost) { $env:COMPUTERNAME = 'TestHost' }
try {
    [void](New-Item -ItemType Directory -Path $root)
    $jobs = foreach ($name in 'JobA','JobB') {
        Start-Job -ArgumentList $path,$root,$name -ScriptBlock {
            param($path,$root,$name)
            $ErrorActionPreference = 'Stop'
            & (Import-Module $path -PassThru) {
                param($root,$name)
                $lock = Enter-TcLock $root
                try {
                    $c = Read-TcCatalog $root
                    Start-Sleep -Milliseconds 400
                    $c.Images += [pscustomobject]@{ Name=$name; VhdPath='dummy'; CreatedUtc='test' }
                    Save-TcCatalog $c $root
                }
                finally { $lock.Dispose() }
            } $root $name
        }
    }
    $jobs | Receive-Job -Wait -AutoRemoveJob
    & $module {
        param($root)
        function Check($description, $ok) {
            if (-not $ok) { throw "FAILED: $description" }
            Write-Host "pass  $description"
        }
        function Reject($action, $pattern) {
            try { & $action 6>$null }
            catch {
                if ($_.Exception.Message -notmatch $pattern) { throw }
                Write-Host "pass  refused: $pattern"
                return
            }
            throw "Expected failure matching $pattern"
        }
        $catalog = Read-TcCatalog $root
        Check 'concurrent writers both persisted' (($catalog.Images.Name | Sort-Object) -join ',' -eq 'JobA,JobB')
        Reject { New-SqlThinCloneImage -Name Test -SqlInstance . -BackupPath dummy -Root $root -CloneOperator unqualified } 'CloneOperator'
        $file = Join-Path $root 'catalog.json'
        Check 'previous catalog retained' ((Get-Content "$file.bak" -Raw | ConvertFrom-Json).Images.Count -eq 1)
        $held = Enter-TcLock $root
        try { Reject { Enter-TcLock $root 0 } 'Cannot acquire' }
        finally { $held.Dispose() }
        foreach ($bad in '{}','{"Images":[],"Clones":null}','{"Images":[],"Clones":[],"SchemaVersion":99}') {
            Set-Content -LiteralPath $file -Value $bad
            Reject { Read-TcCatalog $root } 'catalog|property'
        }
        Save-TcCatalog $catalog $root
        $ErrorActionPreference = 'Continue'
        $ran = [Collections.Generic.List[int]]::new()
        $plan = @(
            New-TcStep first '' { Write-Error 'injected error' }
            New-TcStep second '' { $ran.Add(2) }
        )
        Reject { Invoke-TcPlan $plan -TcExecute -TcTitle test } 'Step 1.*injected error'
        Check 'no continuation after Write-Error' ($ran.Count -eq 0)
        $ErrorActionPreference = 'Stop'

        $lib = Join-Path $root 'library'
        [void](New-Item -ItemType Directory -Path $lib)
        $p = Get-TcLibraryPaths $lib AW
        $marker = Get-TcMarkerPath $lib AW $env:COMPUTERNAME Dev
        $paths = Get-TcPaths $root Dev Clone
        $layout = @([pscustomobject]@{FileName='d.mdf';Type='D';FileId=1},[pscustomobject]@{FileName='l.ldf';Type='L';FileId=2})
        Set-Content $p.Vhd 'image'
        Write-TcJsonFile ([pscustomobject]@{Name='AW';Files=$layout}) $p.Manifest
        Set-Content (Join-Path $lib 'notes.json') '{"unrelated":true}'
        Set-Content (Join-Path $lib 'broken.json') 'not-json'
        Check 'library listing ignores stray JSON files' ((@(Get-SqlThinClone -Library $lib | Where-Object Kind -eq 'Image').Name -join ',') -eq 'AW')
        $test = @{failAfterAttach=$true; attached=$false; wrong=$false; failDelete=$true; reserved=$false}
        function Assert-TcLocalInstance {}
        function Get-TcServiceIdentities { 'test' }
        function Get-TcDatabaseState { 'ONLINE' }
        function Test-TcDatabaseExists { $test.attached }
        function Invoke-TcDiskpart {
            $test.reserved = (Test-Path $marker) -and (Read-TcCatalog $root).Clones[0].State -eq 'Reserved'
            Set-Content $paths.Vhd 'child'
        }
        function Grant-TcAccess {}
        function Mount-TcVhd {}
        function Get-TcFreeBytes { $test.free }
        $test.free = 10MB
        Reject { New-SqlThinClone Dev AW . -Root $root -Library $lib -Execute } 'Insufficient free space'
        Check 'space rejection precedes reservations and markers' ((Read-TcCatalog $root).Clones.Count -eq 0 -and !(Test-Path $marker))
        $test.free = 64MB
        Assert-TcCapacity $root
        Check 'pre-mount ignores shared parents' (!(Mount-TcEarlyLocal ([pscustomobject]@{ HostName=$env:COMPUTERNAME; Library='\\remote\share' }) $catalog 'S:\local'))
        Check 'pre-mount ignores records without host ownership' (!(Mount-TcEarlyLocal ([pscustomobject]@{}) $catalog 'S:\local'))
        function Assert-TcMount {}
        function Get-TcOrphanedUsers { if ($test.failAfterAttach) { throw 'after attach' } }
        function Dismount-TcVhd {}
        function Invoke-TcSql {
            param($SqlInstance,$Query,[switch]$NonQuery)
            if ($Query -match 'CREATE DATABASE') { $test.attached = $true }
            elseif ($Query -match 'sp_detach_db') { $test.attached = $false }
            elseif ($Query -match 'master_files' -and $test.attached) {
                foreach ($f in $layout) {
                    $folder = if ($test.wrong) { $root } else { $paths.DbFolder }
                    [pscustomobject]@{physical_name=(Join-Path $folder $f.FileName)}
                }
            }
        }
        function Remove-Item {
            param($LiteralPath,[switch]$Force,$ErrorAction)
            if ($test.failDelete -and $LiteralPath -eq $paths.Vhd) { Write-Error 'disk busy'; return }
            Microsoft.PowerShell.Management\Remove-Item -LiteralPath $LiteralPath -Force
        }
        New-SqlThinClone Dev AW . -Root $root -Library $lib 6>$null
        Check 'dry run has no reservation' (-not (Test-Path $marker) -and (Read-TcCatalog $root).Clones.Count -eq 0)
        Reject { New-SqlThinClone Dev AW . -Root $root -Library $lib -Execute } 'after attach'
        Check 'registered before disk creation' $test.reserved
        Check 'pending clones excluded from automatic remount' (@(Get-TcRemountTargets (Read-TcCatalog $root) $env:COMPUTERNAME).Count -eq 0)
        Reject { Remove-SqlThinCloneImage AW -Library $lib -Execute } 'still has'
        $test.wrong = $true
        Reject { Remove-SqlThinClone Dev -Root $root -Execute } 'Unexpected database file'
        Check 'replacement database untouched' $test.attached
        $test.wrong = $false
        Repair-SqlThinClone Dev -Root $root 6>$null
        Check 'repair dry run keeps reservation' ((Read-TcCatalog $root).Clones[0].State -eq 'Reserved')
        Repair-SqlThinClone Dev -Root $root -Execute 6>$null
        Check 'verified post-attach recovery' ((Read-TcCatalog $root).Clones[0].State -eq 'Ready')
        Reject { Remove-SqlThinClone Dev -Root $root -Execute } 'disk busy'
        Check 'failed deletion preserves both dependencies' ((Test-Path $marker) -and (Read-TcCatalog $root).Clones[0].State -eq 'Removing')
        $test.failDelete = $false
        Remove-SqlThinClone Dev -Root $root -Execute 6>$null
        Check 'retry finishes cleanup' (-not (Test-Path $marker) -and -not (Test-Path $paths.Vhd) -and (Read-TcCatalog $root).Clones.Count -eq 0)
        $test.failAfterAttach = $false
        New-SqlThinClone Dev AW . -Root $root -Library $lib -Execute 6>$null
        Check 'successful creation marks ready' ((Get-SqlThinClone -Root $root | Where-Object Name -eq Dev).State -eq 'Ready')
        Check 'ready clone is a remount target' (@(Get-TcRemountTargets (Read-TcCatalog $root) $env:COMPUTERNAME).Count -eq 1)
        # A failed SQL probe after acquiring the root lock used to suppress all subsequent attempts.
        $test.probes = 0
        function Test-TcShareReachable { $false }
        function Get-TcDatabaseState {
            $test.probes++
            if ($test.probes -eq 1) { throw 'temporary SQL startup failure' }
            'ONLINE'
        }
        Watch-SqlThinCloneLibrary -Root $root -Misses 2 -MaxChecks 4 -IntervalSeconds 0 -Execute 6>$null
        $flag = Get-TcStateFile $root 'suspended' 'Dev'
        Check 'watcher retries after a transient SQL failure' ($test.probes -eq 2 -and (Test-Path $flag))
        Remove-SqlThinClone Dev -Root $root -Execute 6>$null
        Check 'successful removal releases marker' (-not (Test-Path $marker) -and -not $test.attached)
        Set-Content -LiteralPath $marker -Value 'null'
        Reject { Remove-SqlThinCloneImage AW -Library $lib -Execute } 'Invalid marker'
        Check 'unreadable marker protects image' (Test-Path $p.Vhd)
        Check 'no temporary writes left' (@(Get-ChildItem $root -Filter '*.tmp' -Recurse -Force).Count -eq 0)
    } $root
}
finally {
    $env:COMPUTERNAME = $originalHost
    Remove-Item -LiteralPath $root -Recurse -Force
}
