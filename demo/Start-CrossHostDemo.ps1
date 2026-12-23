# Guided cross-host demo and failure test for SqlThinClone's shared image library.
# Run it in an elevated PowerShell, in three parts, switching host windows between them:
#   on the publisher:  powershell -ExecutionPolicy Bypass -File .\demo\Start-CrossHostDemo.ps1 -Part Setup
#   on the clone host: powershell -ExecutionPolicy Bypass -File .\demo\Start-CrossHostDemo.ps1 -Part Test
#   on the publisher:  powershell -ExecutionPolicy Bypass -File .\demo\Start-CrossHostDemo.ps1 -Part Cleanup
# Builds an image from a small backup on the publisher (default: the CloneTest database), publishes it
# to \\SQL1\SqlImages, clones it on both servers, then interrupts the publisher while the remote clone
# is in use so the watcher and remount tasks can show the current recovery behaviour.
param(
    [Parameter(Mandatory)][ValidateSet('Setup', 'Test', 'Cleanup')][string]$Part,
    [string]$PublisherHost = 'SQL1',
    [string]$CloneHost = 'SQL2',
    [string]$ImageName = 'CloneTest',
    [string]$Library,
    [string]$ShareName = 'SqlImages',
    [string]$Root = 'C:\SqlThinClone',
    [string]$BackupPath = 'D:\Backups\CloneTest.bak',
    [string]$SqlInstance = '.'
)
$ErrorActionPreference = 'Stop'

if (-not $Library) { $Library = "\\$PublisherHost\$ShareName" }
elseif (-not $PSBoundParameters.ContainsKey('ShareName')) {
    $ShareName = ($Library.TrimEnd('\') -split '\\')[-1]
}

$c1 = 'xdemo_sql1'; $c2 = 'xdemo_sql2'
$expectedHost = @{ Setup = $PublisherHost; Test = $CloneHost; Cleanup = $PublisherHost }[$Part]
if ($env:COMPUTERNAME -ne $expectedHost) { throw "Part '$Part' runs on $expectedHost; this is $env:COMPUTERNAME. Run it on $expectedHost, or pass -PublisherHost / -CloneHost to match this lab." }

# Find the module next to the repo copy of this script, or beside a loose copy of it.
$module = @(
    (Join-Path $PSScriptRoot '..\SqlThinClone\SqlThinClone.psd1')
    (Join-Path $PSScriptRoot 'SqlThinClone\SqlThinClone.psd1')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $module) { throw 'SqlThinClone module not found. Run the script from the repository demo folder so it can find the module beside it.' }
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
# and pages the clone hasn't changed come from the image on the publisher.
$coldRead = @'
CHECKPOINT; DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
DECLARE @t nvarchar(300) = (SELECT TOP (1) QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name)
    FROM sys.tables t JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
    GROUP BY t.schema_id, t.name ORDER BY SUM(p.rows) DESC);
DECLARE @sql nvarchar(400) = N'SELECT COUNT_BIG(*) FROM ' + @t + N' WITH (INDEX(0));';
EXEC (@sql);
'@

Write-Host " Running as $(whoami) on $env:COMPUTERNAME; SQL Server sees you as $(Q master 'SELECT SUSER_SNAME()' $SqlInstance)." -ForegroundColor Gray

switch ($Part) {
    'Setup' {
        Step '1. The library share' "An empty folder shared as $Library. Domain Admins can change it; every server in the domain can read it."
        Get-SmbShareAccess $ShareName | Format-Table AccountName, AccessRight -AutoSize
        Show-Library

        Step '2. Build a local image' "$BackupPath, restored once into a read-only VHDX on $PublisherHost (about 30 seconds for CloneTest)."
        if (Get-SqlThinClone -Root $Root | Where-Object { $_.Kind -eq 'Image' -and $_.Name -eq $ImageName }) {
            Write-Host " Image '$ImageName' already exists; reusing it." -ForegroundColor Yellow
        } else {
            Timed { New-SqlThinCloneImage -Name $ImageName -SqlInstance $SqlInstance -BackupPath $BackupPath -Root $Root -Execute }
        }

        Step '3. Publish it to the library: dry run' 'Prints the steps and changes nothing.'
        Publish-SqlThinCloneImage -Name $ImageName -Root $Root -Library $Library

        Step '4. Publish it for real' 'Copies the image to the share, marks it read-only, then writes its manifest.'
        Timed { Publish-SqlThinCloneImage -Name $ImageName -Root $Root -Library $Library -Execute }
        Get-FileHash "$Library\$ImageName.vhdx" | Select-Object -ExpandProperty Hash | Set-Content "$Root\xdemo-hash.txt"
        Write-Host " Image hash saved, to prove at the end that nothing changed it." -ForegroundColor Gray
        Show-Library

        Step "5. Clone it on $PublisherHost from the library" "Clone '$c1', then write a row into it."
        Timed { New-SqlThinClone -Name $c1 -ImageName $ImageName -Library $Library -SqlInstance $SqlInstance -Root $Root -Execute }
        Q $c1 "CREATE TABLE dbo.xdemo_probe (written_on sysname); INSERT dbo.xdemo_probe VALUES (@@SERVERNAME);" $SqlInstance | Out-Null
        Write-Host " Rows in $c1.dbo.xdemo_probe: $(Q $c1 'SELECT COUNT(*) FROM dbo.xdemo_probe' $SqlInstance)"
        Show-Library
        Write-Host ''
        Write-Host " Setup done. Now go to $CloneHost and run -Part Test." -ForegroundColor Cyan
    }

    'Test' {
        Step "1. $CloneHost sees the library" "Same share, read from another server."
        Result (Test-Path "$Library\$ImageName.json") "library manifest is reachable from $CloneHost"
        Show-Library

        Step "2. Clone on $CloneHost from the same image" "Clone '$c2'. Watch the time: the first remote clone can take longer than a local one."
        Timed { New-SqlThinClone -Name $c2 -ImageName $ImageName -Library $Library -SqlInstance $SqlInstance -Root $Root -Execute }
        Result ((Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'" $SqlInstance) -eq 'ONLINE') "$c2 is online on $CloneHost"
        Show-Library

        Step '3. The clones are separate' "$PublisherHost wrote a table into $c1. It must not be in $c2."
        Result ((Q $c2 "SELECT COUNT(*) FROM sys.tables WHERE name = N'xdemo_probe'" $SqlInstance) -eq 0) "$PublisherHost's table is not in $c2"
        try { Write-Host " For comparison, $c1 on $PublisherHost has $(Q $c1 'SELECT COUNT(*) FROM dbo.xdemo_probe' $PublisherHost) row(s) in it." }
        catch { Write-Host " (Couldn't query $PublisherHost from here: $($_.Exception.Message))" -ForegroundColor Yellow }

        Step "4. The image is protected from $CloneHost" 'Two attempts: delete it through the tool, then open the file for writing directly.'
        try { Remove-SqlThinCloneImage -Name $ImageName -Library $Library -Execute 6>$null; Result $false 'the tool deleted the image' }
        catch { Result $true "the tool refused: $($_.Exception.Message)" }
        try { $fs = [IO.File]::Open("$Library\$ImageName.vhdx", 'Open', 'ReadWrite'); $fs.Dispose(); Result $false 'the image file opened for writing' }
        catch { Result $true "opening the file for writing was refused ($($_.Exception.GetBaseException().Message.Trim()))" }
        Write-Host ' Note: a Domain Admin could still clear the read-only flag by hand. Locking that down is a share-permission job.' -ForegroundColor Gray

        Step '5. Baseline read' "A cold read of the biggest table in $c2. Its pages come from the image on $PublisherHost, over the network."
        Timed { Write-Host " Rows: $(Q $c2 $coldRead $SqlInstance)" }

        Step "6. FAILURE TEST: interrupt $PublisherHost" 'Watch the RC2 watcher and remount tasks. For planned work, suspend clones first; this step is the unplanned path.'
        Write-Host " Register-SqlThinCloneStartupTask should already have installed 'SqlThinClone watch' and 'SqlThinClone remount' on $CloneHost." -ForegroundColor Gray
        Write-Host " The watcher checks the library SMB port every 5 seconds. After two misses it takes $c2 offline and marks it suspended," -ForegroundColor Gray
        Write-Host ' before SQL Server reads through a dropped disk. A sudden outage can still win that race.' -ForegroundColor Gray
        Write-Host " On the Hyper-V host, disconnect the adapter $PublisherHost uses for $Library, or on $PublisherHost run:" -ForegroundColor Yellow
        Write-Host '     Get-NetAdapter | Where-Object Status -eq Up | Format-Table Name, Status, MacAddress' -ForegroundColor White
        Write-Host '     Disable-NetAdapter -Name "<library adapter>" -Confirm:$false' -ForegroundColor White
        Write-Host " For a planned outage instead, run Suspend-SqlThinClone -Root $Root -Library $Library -Execute on $CloneHost first." -ForegroundColor Gray
        Wait-Enter " Press Enter once $PublisherHost is disconnected"
        Write-Host ' Repeating the cold read. Giving it up to 3 minutes...' -ForegroundColor Gray
        $t = [Diagnostics.Stopwatch]::StartNew()
        try { $rows = Q $c2 $coldRead $SqlInstance 180; Write-Host (" It answered ({0:n0} rows) after {1:n1} s." -f $rows, $t.Elapsed.TotalSeconds) -ForegroundColor Yellow }
        catch { Write-Host (" It failed after {0:n1} s: {1}" -f $t.Elapsed.TotalSeconds, $_.Exception.Message) -ForegroundColor Yellow }
        Write-Host " Database state now: $(Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'" $SqlInstance)"
        $disk = Get-DiskImage -ImagePath (Join-Path $Root "clones\$c2.vhdx") -ErrorAction SilentlyContinue
        Write-Host " Clone disk attached: $($disk.Attached)"
        Write-Host ' Expected with the watcher: the clone goes offline and is marked suspended, rather than hanging on a dropped disk.' -ForegroundColor Gray
        Write-Host " Check $Root\logs\watch-*.log and $Root\suspended. If SQL Server later refuses to cycle an ONLINE database, see restart-needed." -ForegroundColor Gray

        Step "7. Reconnect $PublisherHost" 'The remount task should bring the suspended clone back once the share answers.'
        Write-Host " On the Hyper-V host, reconnect $PublisherHost's library adapter, or on $PublisherHost run:" -ForegroundColor Yellow
        Write-Host '     Enable-NetAdapter -Name "<library adapter>" -Confirm:$false' -ForegroundColor White
        Wait-Enter " Press Enter once $PublisherHost is reconnected"
        Write-Host ' Waiting up to 6 minutes for SMB and the remount task...' -ForegroundColor Gray
        $recovered = $false
        foreach ($i in 1..18) {
            Start-Sleep 20
            try {
                $state = Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'" $SqlInstance
                if ($state -eq 'ONLINE') {
                    Write-Host " Cold read after reconnecting: $(Q $c2 $coldRead $SqlInstance 180) rows" -ForegroundColor Green
                    $recovered = $true
                    break
                }
                Write-Host " Database state: $state (attempt $i of 18)" -ForegroundColor Gray
            } catch { Write-Host " Still recovering: $($_.Exception.Message)" -ForegroundColor Yellow }
        }
        if (-not $recovered) { Write-Host " Database state: $(Q master "SELECT state_desc FROM sys.databases WHERE name = N'$c2'" $SqlInstance)" }
        Write-Host ' If the clone is still offline, inspect the remount log and run Mount-SqlThinClone -Execute after the share is reachable.' -ForegroundColor Gray

        Step '8. Is anything damaged?' "DBCC CHECKDB on $c2."
        try { Timed { Q $c2 'DBCC CHECKDB WITH NO_INFOMSGS, ALL_ERRORMSGS' $SqlInstance } ; Result $true 'CHECKDB clean' }
        catch { Result $false "CHECKDB: $($_.Exception.Message)" }

        Step "9. Remove $CloneHost's clone" 'Detach, dismount, delete, and remove its marker from the library.'
        try { Timed { Remove-SqlThinClone -Name $c2 -Root $Root -Execute } }
        catch { Write-Host " Removal failed: $($_.Exception.Message)" -ForegroundColor Red; Write-Host ' Leave the clone in place, restore connectivity if needed, then retry Remove-SqlThinClone after inspecting the catalog.' -ForegroundColor Yellow }
        Result (-not (Test-Path "$Library\$ImageName.clones\$CloneHost.$c2.json")) "$CloneHost's marker is gone from the library"
        Show-Library
        Write-Host ''
        Write-Host " Test done. Review the watcher and remount logs, then go back to $PublisherHost and run -Part Cleanup." -ForegroundColor Cyan
    }

    'Cleanup' {
        Step "1. Remove $PublisherHost's clone" "Clone '$c1'."
        Timed { Remove-SqlThinClone -Name $c1 -Root $Root -Execute }

        Step '2. Was the image ever changed?' 'Compare its hash with the one saved at publish time.'
        $saved = Get-Content "$Root\xdemo-hash.txt"
        Result ((Get-FileHash "$Library\$ImageName.vhdx").Hash -eq $saved) 'library image hash unchanged, including through the network cut'

        Step "3. Remove the image from the library and from $PublisherHost" 'Refused if any clone anywhere still uses it.'
        Remove-SqlThinCloneImage -Name $ImageName -Library $Library -Execute
        Remove-SqlThinCloneImage -Name $ImageName -Root $Root -Execute
        Remove-Item "$Root\xdemo-hash.txt" -ErrorAction SilentlyContinue
        Show-Library
        Get-SqlThinClone -Root $Root | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize
        Write-Host ' Cleanup done. The original local image used by the single-host demo should still be there with 0 clones.' -ForegroundColor Cyan
    }
}
