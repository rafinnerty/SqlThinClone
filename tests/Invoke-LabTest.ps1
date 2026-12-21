<#
    Run elevated on a disposable Windows SQL Server. Supply either a backup to
    build a new image or a published image to exercise a second host. A failed
    test leaves the unique root and catalog for investigation.
#>
[CmdletBinding(DefaultParameterSetName='Local')]
param(
    [Parameter(Mandatory,ParameterSetName='Local')][string]$BackupPath,
    [Parameter(Mandatory,ParameterSetName='Shared')][string]$Library,
    [Parameter(Mandatory,ParameterSetName='Shared')][string]$ImageName,
    [string]$SqlInstance = '.',
    [string]$BaseFolder = 'C:\SqlThinCloneTests',
    [switch]$Execute
)
$ErrorActionPreference = 'Stop'
$module = Import-Module "$PSScriptRoot/../SqlThinClone/SqlThinClone.psd1" -Force -PassThru
$id = 'Lab' + [guid]::NewGuid().ToString('N').Substring(0,12)
$root = Join-Path $BaseFolder $id
$first = $id + 'A'
$second = $id + 'B'
Write-Host "Test root $root, databases $first and $second on $SqlInstance"
if (-not $Execute) { Write-Host 'Dry run. Add -Execute to create and remove two test clones.'; return }
if (Test-Path -LiteralPath $root) { throw 'Test root already exists.' }
$source = @{}
if ($Library) { $source.Library = $Library }
else {
    $ImageName = $id
    New-SqlThinCloneImage -Name $id -BackupPath $BackupPath -Root $root -SqlInstance $SqlInstance -Execute
}
foreach ($name in $first,$second) {
    New-SqlThinClone -Name $name -ImageName $ImageName @source -Root $root -SqlInstance $SqlInstance -Execute
}
$ready = @(Get-SqlThinClone -Root $root | Where-Object { $_.Kind -eq 'Clone' -and $_.State -eq 'Ready' })
if ($ready.Count -ne 2) { throw 'Expected two ready clones.' }
# Use a dry run for the refusal check to protect the supplied shared image.
try {
    Remove-SqlThinCloneImage -Name $ImageName -Root $root @source
    throw 'Dependency guard did not fire.'
}
catch { if ($_.Exception.Message -notmatch 'still has') { throw } }
& $module {
    param($instance,$first,$second,$id)
    Invoke-TcSql -SqlInstance $instance -Database $first -Query "CREATE TABLE dbo.[$id](n int); INSERT dbo.[$id] VALUES (42);" -NonQuery
    Invoke-TcSql -SqlInstance $instance -Database $second -Query "IF OBJECT_ID(N'dbo.$id') IS NOT NULL THROW 50001, 'Clone isolation failed', 1;" -NonQuery
    foreach ($db in $first,$second) {
        $errors = @(Invoke-TcSql -SqlInstance $instance -Query "DBCC CHECKDB ([$db]) WITH TABLERESULTS, NO_INFOMSGS;")
        if ($errors.Count) { throw "CHECKDB reported errors in $db." }
    }
} $SqlInstance $first $second $id
foreach ($name in $first,$second) { Remove-SqlThinClone -Name $name -Root $root -Execute }
if (-not $Library) { Remove-SqlThinCloneImage -Name $id -Root $root -Execute }
if (@(Get-SqlThinClone -Root $root).Count) { throw 'Test catalog not empty.' }
Write-Host 'PASS: clone creation, parent guard, isolation, CHECKDB and removal.'
