# Guided cross-host demo and failure test for SqlThinClone's shared image library.
# Run it in an elevated PowerShell, in three parts, switching VM windows between them:
#   on SQL1:  powershell -ExecutionPolicy Bypass -File \\VBoxSvr\SqlThinClone\demo\Start-CrossHostDemo.ps1 -Part Setup
#   on SQL2:  powershell -ExecutionPolicy Bypass -File \\VBoxSvr\SqlThinClone\demo\Start-CrossHostDemo.ps1 -Part Test
#   on SQL1:  powershell -ExecutionPolicy Bypass -File \\VBoxSvr\SqlThinClone\demo\Start-CrossHostDemo.ps1 -Part Cleanup
# Builds an image from a small backup on SQL1 (default: the 2 GB CloneTest test database), publishes it to \\SQL1\SqlImages, clones it on both servers,
# then cuts SQL1's network while SQL2's clone is in use to see what really happens.
param(
    [Parameter(Mandatory)][ValidateSet('Setup', 'Test', 'Cleanup')][string]$Part,
    [string]$ImageName = 'CloneTest',
    [string]$Library = '\\SQL1\SqlImages',
    [string]$Root = 'S:\SqlThinClone',
    [string]$BackupPath = 'S:\Backups\CloneTest.bak'
)
$ErrorActionPreference = 'Stop'

$c1 = 'xdemo_sql1'; $c2 = 'xdemo_sql2'
$expectedHost = @{ Setup = 'SQL1'; Test = 'SQL2'; Cleanup = 'SQL1' }[$Part]
if ($env:COMPUTERNAME -ne $expectedHost) { throw "Part '$Part' runs on $expectedHost; this is $env:COMPUTERNAME. Run it in the $expectedHost VM window." }

# Find the module: next to the repo copy of this script, beside a loose copy of it, on the host share, or the lab copy.
$module = @(
    (Join-Path $PSScriptRoot '..\SqlThinClone\SqlThinClone.psd1')
    (Join-Path $PSScriptRoot 'SqlThinClone\SqlThinClone.psd1')
    '\\VBoxSvr\SqlThinClone\SqlThinClone\SqlThinClone.psd1'
    'C:\Temp\tc\stc\SqlThinClone.psd1'
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $module) { throw 'SqlThinClone module not found. Run the script from \\VBoxSvr\SqlThinClone\demo\ so it can find the module beside it.' }
Import-Module $module -Force
if ((Get-Module SqlThinClone).Version -lt [version]'0.2.0') { throw "Module at $module is version $((Get-Module SqlThinClone).Version); the library needs 0.2.0 or later." }

# The ISE has no console, so Console.ReadLine would hang there; it shows Read-Host as a dialog instead.
function Wait-Enter([string]$text) {
    if ($Host.Name -match "ISE") { [void](Read-Host $text) }
    else { Write-Host ($text + "...") -ForegroundColor Yellow -NoNewline; [void][Console]::ReadLine() }
}
function Step([string]$title, [string]$say) {
    Write-Host ''
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
    Write-Host " $title" -ForegroundColor Cyan
    if ($say) { Write-Host " $say" -ForegroundColor Gray }
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
    Wait-Enter ' Press Enter to run it'
}
function Q([string]$db, [string]$sql, [string]$server = '.', [int]$timeout = 0) {
    $cn = New-Object System.Data.SqlClient.SqlConnection "Server=$server;Database=$db;Integrated Security=SSPI;TrustServerCertificate=True;Connect Timeout=15"
    $cn.Open(); try { $c = $cn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = $timeout; $c.ExecuteScalar() } finally { $cn.Dispose() }
}
function Timed([scriptblock]$blk) {
    $t = [Diagnostics.Stopwatch]::StartNew(); & $blk | Out-Null
    Write-Host (" Done in {0:n1} seconds." -f $t.Elapsed.TotalSeconds) -ForegroundColor Green
}
function Result([bool]$ok, [string]$text) {
    if ($ok) { Write-Host " PASS  $text" -ForegroundColor Green } else { Write-Host " FAIL  $text" -ForegroundColor Red }
}
function Show-Library { Get-SqlThinClone -Library $Library | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize }
# A cold read of the biggest table: emptying the buffer pool forces SQL Server to read the clone's disk,
# and pages the clone hasn't changed come from the image on SQL1.
$coldRead = @'
CHECKPOINT; DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
DECLARE @t nvarchar(300) = (SELECT TOP (1) QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name)
    FROM sys.tables t JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
    GROUP BY t.schema_id, t.name ORDER BY SUM(p.rows) DESC);
DECLARE @sql nvarchar(400) = N'SELECT COUNT_BIG(*) FROM ' + @t + N' WITH (INDEX(0));';
EXEC (@sql);
'@

Write-Host " Running as $(whoami) on $env:COMPUTERNAME; SQL Server sees you as $(Q master 'SELECT SUSER_SNAME()')." -ForegroundColor Gray

switch ($Part) {
    'Setup' {
        Step '1. The library share' "An empty folder shared as $Library. Domain Admins can change it; every server in the domain can read it."
        Get-SmbShareAccess SqlImages | Format-Table AccountName, AccessRight -AutoSize
        Show-Library

        Step '2. Build a local image' "$BackupPath, restored once into a read-only VHDX on SQL1 (about 30 seconds for CloneTest)."
        if (Get-SqlThinClone -Root $Root | Where-Object { $_.Kind -eq 'Image' -and $_.Name -eq $ImageName }) {
            Write-Host " Image '$ImageName' already exists; reusing it." -ForegroundColor Yellow
        } else {
            Timed { New-SqlThinCloneImage -Name $ImageName -SqlInstance . -BackupPath $BackupPath -Root $Root -Execute }
        }

        Step '3. Publish it to the library: dry run' 'Prints the steps and changes nothing.'
        Publish-SqlThinCloneImage -Name $ImageName -Root $Root -Library $Library

        Step '4. Publish it for real' 'Copies the image to the share, marks it read-only, then writes its manifest.'
        Timed { Publish-SqlThinCloneImage -Name $ImageName -Root $Root -Library $Library -Execute }
        Get-FileHash "$Library\$ImageName.vhdx" | Select-Object -ExpandProperty Hash | Set-Content "$Root\xdemo-hash.txt"
        Write-Host " Image hash saved, to prove at the end that nothing changed it." -ForegroundColor Gray
        Show-Library

        Step "5. Clone it on SQL1 from the library" "Clone '$c1', then write a row into it."
        Timed { New-SqlThinClone -Name $c1 -ImageName $ImageName -Library $Library -SqlInstance . -Root $Root -Execute }
        Q $c1 "CREATE TABLE dbo.xdemo_probe (written_on sysname); INSERT dbo.xdemo_probe VALUES (@@SERVERNAME);" | Out-Null
        Write-Host " Rows in $c1.dbo.xdemo_probe: $(Q $c1 'SELECT COUNT(*) FROM dbo.xdemo_probe')"
        Show-Library
        Write-Host ''
        Write-Host ' Setup done. Now go to the SQL2 window and run -Part Test.' -ForegroundColor Cyan
    }

    'Test' {
        Step '1. SQL2 sees the library' "Same share, read from another server."
        Result (Test-Path "$Library\$ImageName.json") 'library manifest is reachable from SQL2'
        Show-Library

        Step "2. Clone on SQL2 from the same image" "Clone '$c2'. In the last test the first clone here took 17 s against 7 s on SQL1; watch the time."
        Timed { New-SqlThinClone -Name $c2 -ImageName $ImageName -Library $Library -SqlInstance . -Root $Root -Execute }
        Result ((Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'") -eq 'ONLINE') "$c2 is online on SQL2"
        Show-Library

        Step '3. The clones are separate' "SQL1 wrote a table into $c1. It must not be in $c2."
        Result ((Q $c2 "SELECT COUNT(*) FROM sys.tables WHERE name = N'xdemo_probe'") -eq 0) "SQL1's table is not in $c2"
        try { Write-Host " For comparison, $c1 on SQL1 has $(Q $c1 'SELECT COUNT(*) FROM dbo.xdemo_probe' 'SQL1') row(s) in it." }
        catch { Write-Host " (Couldn't query SQL1 from here: $($_.Exception.Message))" -ForegroundColor Yellow }

        Step '4. The image is protected from SQL2' 'Two attempts: delete it through the tool, then open the file for writing directly.'
        try { Remove-SqlThinCloneImage -Name $ImageName -Library $Library -Execute 6>$null; Result $false 'the tool deleted the image' }
        catch { Result $true "the tool refused: $($_.Exception.Message)" }
        try { $fs = [IO.File]::Open("$Library\$ImageName.vhdx", 'Open', 'ReadWrite'); $fs.Dispose(); Result $false 'the image file opened for writing' }
        catch { Result $true "opening the file for writing was refused ($($_.Exception.GetBaseException().Message.Trim()))" }
        Write-Host ' Note: a Domain Admin could still clear the read-only flag by hand. Locking that down is a share-permission job.' -ForegroundColor Gray

        Step '5. Baseline read' "A cold read of the biggest table in $c2. Its pages come from the image on SQL1, over the network."
        Timed { Write-Host " Rows: $(Q $c2 $coldRead)" }

        Step '6. FAILURE TEST: cut SQL1 off the network' 'This is the real test. Nobody knows the answer yet, including me.'
        Write-Host ' On your Linux PC, in a terminal, run:' -ForegroundColor Yellow
        Write-Host '     VBoxManage controlvm sql1 setlinkstate2 off' -ForegroundColor White
        Write-Host " (or in the SQL1 window: Devices > Network > untick 'Connect Network Adapter 2')." -ForegroundColor Gray
        Wait-Enter ' Press Enter once SQL1 is disconnected'
        Write-Host ' Repeating the cold read. Giving it up to 3 minutes...' -ForegroundColor Gray
        $t = [Diagnostics.Stopwatch]::StartNew()
        try { $rows = Q $c2 $coldRead '.' 180; Write-Host (" It answered ({0:n0} rows) after {1:n1} s." -f $rows, $t.Elapsed.TotalSeconds) -ForegroundColor Yellow }
        catch { Write-Host (" It failed after {0:n1} s: {1}" -f $t.Elapsed.TotalSeconds, $_.Exception.Message) -ForegroundColor Yellow }
        Write-Host " Database state now: $(Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'")"
        $disk = Get-DiskImage -ImagePath (Join-Path $Root "clones\$c2.vhdx") -ErrorAction SilentlyContinue
        Write-Host " Clone disk attached: $($disk.Attached)"
        Write-Host ' What we want: an error, not a hang, and no damage once the network is back.' -ForegroundColor Gray

        Step '7. Reconnect SQL1' 'Does the clone recover by itself?'
        Write-Host ' On your Linux PC run:' -ForegroundColor Yellow
        Write-Host '     VBoxManage controlvm sql1 setlinkstate2 on' -ForegroundColor White
        Wait-Enter ' Press Enter once SQL1 is reconnected'
        Write-Host ' Waiting 20 s for the SMB connection to come back...' -ForegroundColor Gray
        Start-Sleep 20
        try { Write-Host " Cold read after reconnecting: $(Q $c2 $coldRead '.' 180) rows" -ForegroundColor Green } catch { Write-Host " Still failing: $($_.Exception.Message)" -ForegroundColor Yellow }
        Write-Host " Database state: $(Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'")"

        Step '8. Is anything damaged?' "DBCC CHECKDB on $c2."
        try { Timed { Q $c2 'DBCC CHECKDB WITH NO_INFOMSGS, ALL_ERRORMSGS' } ; Result $true 'CHECKDB clean' }
        catch { Result $false "CHECKDB: $($_.Exception.Message)" }

        Step "9. Remove SQL2's clone" 'Detach, dismount, delete, and remove its marker from the library.'
        try { Timed { Remove-SqlThinClone -Name $c2 -Root $Root -Execute } }
        catch { Write-Host " Removal failed: $($_.Exception.Message)" -ForegroundColor Red; Write-Host ' Leave it as it is and tell Claude; it needs cleaning up by hand.' -ForegroundColor Yellow }
        Result (-not (Test-Path "$Library\$ImageName.clones\SQL2.$c2.json")) "SQL2's marker is gone from the library"
        Show-Library
        Write-Host ''
        Write-Host ' Test done. Copy the output above for Claude, then go back to SQL1 and run -Part Cleanup.' -ForegroundColor Cyan
    }

    'Cleanup' {
        Step "1. Remove SQL1's clone" "Clone '$c1'."
        Timed { Remove-SqlThinClone -Name $c1 -Root $Root -Execute }

        Step '2. Was the image ever changed?' 'Compare its hash with the one saved at publish time.'
        $saved = Get-Content "$Root\xdemo-hash.txt"
        Result ((Get-FileHash "$Library\$ImageName.vhdx").Hash -eq $saved) 'library image hash unchanged, including through the network cut'

        Step '3. Remove the image from the library and from SQL1' 'Refused if any clone anywhere still uses it.'
        Remove-SqlThinCloneImage -Name $ImageName -Library $Library -Execute
        Remove-SqlThinCloneImage -Name $ImageName -Root $Root -Execute
        Remove-Item "$Root\xdemo-hash.txt" -ErrorAction SilentlyContinue
        Show-Library
        Get-SqlThinClone -Root $Root | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize
        Write-Host ' Cleanup done. SO2013 should still be there with 0 clones.' -ForegroundColor Cyan
    }
}
