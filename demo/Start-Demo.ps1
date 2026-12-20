# Guided SqlThinClone demo. Run in an elevated PowerShell on the SQL Server host:
#   powershell -ExecutionPolicy Bypass -File \\VBoxSvr\SqlThinClone\demo\Start-Demo.ps1
# Uses an existing image (default SO2013). Creates two clones, shows they are separate, then removes them.
param([string]$ImageName = 'SO2013', [string]$Root = 'S:\SqlThinClone', [string]$SqlInstance = '.')
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\SqlThinClone\SqlThinClone.psd1') -Force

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
function Q([string]$db, [string]$sql) {
    $cn = New-Object System.Data.SqlClient.SqlConnection "Server=$SqlInstance;Database=$db;Integrated Security=SSPI;TrustServerCertificate=True"
    $cn.Open(); try { $c = $cn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 0; $c.ExecuteScalar() } finally { $cn.Dispose() }
}
function Timed([scriptblock]$blk) {
    $t = [Diagnostics.Stopwatch]::StartNew(); & $blk | Out-Null
    Write-Host (" Done in {0:n1} seconds." -f $t.Elapsed.TotalSeconds) -ForegroundColor Green
}
$a = 'demo_alice'; $b = 'demo_bob'

Step '1. What exists now' "One read-only image of StackOverflow2013 and no clones."
Get-SqlThinClone -Root $Root | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize

Step '2. Dry run' "Without -Execute nothing changes: it prints every step, with the exact diskpart and T-SQL."
New-SqlThinClone -Name $a -ImageName $ImageName -SqlInstance $SqlInstance -Root $Root

Step "3. Create clone '$a' for real" "Watch the time: a 50 GB database, cloned in seconds."
Timed { New-SqlThinClone -Name $a -ImageName $ImageName -SqlInstance $SqlInstance -Root $Root -Execute }

Step "4. Create a second clone '$b'" 'Both will be attached at the same time.'
Timed { New-SqlThinClone -Name $b -ImageName $ImageName -SqlInstance $SqlInstance -Root $Root -Execute }

Step '5. Disk used' 'The image holds the full 50 GB; each clone file holds only its own changes.'
Get-SqlThinClone -Root $Root | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize
Write-Host (" Both clones are online in SQL Server: {0}" -f (Q master "SELECT COUNT(*) FROM sys.databases WHERE name IN (N'$a', N'$b') AND state_desc = N'ONLINE'"))

Step '6. They are full, real databases' "Row count of the Posts table in each clone."
foreach ($n in $a, $b) { Write-Host (" {0}: {1:n0} posts" -f $n, (Q $n 'SELECT SUM(rows) FROM sys.partitions WHERE object_id = OBJECT_ID(N''dbo.Posts'') AND index_id IN (0,1)')) }

Step "7. Change data in '$a' only" "Deleting the first 50,000 post IDs in $a."
Write-Host (" Rows deleted in {0}: {1:n0}" -f $a, (Q $a 'DELETE FROM dbo.Posts WHERE Id <= 50000; SELECT @@ROWCOUNT;'))
foreach ($n in $a, $b) { Write-Host (" {0}: {1:n0} posts" -f $n, (Q $n 'SELECT SUM(rows) FROM sys.partitions WHERE object_id = OBJECT_ID(N''dbo.Posts'') AND index_id IN (0,1)')) }
Write-Host " $b is untouched: each clone has its own copy of any page it changes." -ForegroundColor Green

Step '8. The cost of that change' "The delete wrote changed pages to $a's clone file only."
Get-SqlThinClone -Root $Root | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize

Step '9. The image is protected' 'Trying to delete the image while clones depend on it.'
try { Remove-SqlThinCloneImage -Name $ImageName -Root $Root -Execute } catch { Write-Host " Refused: $($_.Exception.Message)" -ForegroundColor Yellow }

Step '10. Clean up' 'Removing both clones. The image stays, ready for the next clone.'
foreach ($n in $a, $b) { Timed { Remove-SqlThinClone -Name $n -Root $Root -Execute } }
Get-SqlThinClone -Root $Root | Format-Table Kind, Name, Image, SizeMB, Clones -AutoSize
Write-Host ''
Write-Host ' Demo complete.' -ForegroundColor Cyan
