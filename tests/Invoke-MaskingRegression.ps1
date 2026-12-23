#Requires -Version 5.1
<#
    Windows integration test on a disposable SQL Server. Provide a trusted
    working directory writable by SQL Server and the elevated operator.
    Creates a unique synthetic database and an isolated catalog. On failure,
    inspect the logged paths and retain the fixture for diagnosis.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BaseFolder,
    [string]$SqlPackagePath = 'SqlPackage.exe',
    [string]$SqlInstance = '.',
    [switch]$Execute
)
$ErrorActionPreference = 'Stop'
$module = Import-Module "$PSScriptRoot\..\SqlThinClone\SqlThinClone.psd1" -PassThru -Force
$id = 'Mask' + [guid]::NewGuid().ToString('N').Substring(0,10)
$root = Join-Path $BaseFolder $id
$backup = Join-Path $BaseFolder "$id.bak"
Write-Host "Synthetic source $id on $SqlInstance, root $root, backup $backup"
if (!$Execute) { Write-Host 'Dry run. Add -Execute to run the live regression.'; return }
if (!(Test-Path -LiteralPath $BaseFolder -PathType Container) -or (Test-Path $root) -or (Test-Path $backup)) {
    throw 'Check the working directory.'
}
& $module { param($instance) Assert-TcLocalInstance $instance } $SqlInstance

function Invoke-FixtureSql($Database, $Sql, [switch]$Read) {
    & $module {
        param($instance,$db,$text,$rows)
        Invoke-TcSql -SqlInstance $instance -Database $db -Query $text -NonQuery:(!$rows)
    } $SqlInstance $Database $Sql $Read.IsPresent
}

# Search ASCII and both alignments of UTF-16LE without deleting zero bytes.
# Retain the overlap so a value spanning buffer boundaries is still found.

function Measure-Fixture($path){
 $f=[IO.File]::OpenRead($path)
 $seen=@{};$markers=0
 try{
 $buf=New-Object byte[] 1048576
 $carry=0
 while(($n=$f.Read($buf,$carry,$buf.Length-$carry)) -gt 0){
 $len=$carry+$n
 foreach($pair in @(@([Text.Encoding]::ASCII,0),@([Text.Encoding]::Unicode,0),@([Text.Encoding]::Unicode,1))){
 $s=$pair[0].GetString($buf,$pair[1],$len-$pair[1])
 foreach($match in [regex]::Matches($s,'SYNTHETICQZ(?:(?:name|tel)[1-9][0-9]{0,3}|[1-9][0-9]{0,3}@invalid\.test)?')){
 if($match.Index*$pair[0].GetByteCount('A')+$pair[1] -ge $len-128 -and $f.Position -lt $f.Length){continue}
 $markers++
 if($match.Length -gt 11){$seen[$match.Value]=1}
 }
 }
 $carry=[math]::Min(128,$len)
 [Array]::Copy($buf,$len-$carry,$buf,0,$carry)
 }
 }finally{$f.Dispose()}
 [pscustomobject]@{Markers=$markers;Values=$seen.Count;Emails=@($seen.Keys|Where-Object {$_ -like '*@invalid.test'}).Count}
}

$fixtureSql = @'
CREATE TABLE dbo.PersonQ (
    k int PRIMARY KEY, FullName nvarchar(120), Email nvarchar(140), Phone nvarchar(40)
);
CREATE TABLE dbo.SaleQ (k int PRIMARY KEY REFERENCES dbo.PersonQ(k), Email nvarchar(140));
WITH z AS (
    SELECT TOP (5000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) n
    FROM sys.all_objects a CROSS JOIN sys.all_objects b
)
INSERT dbo.PersonQ
SELECT n, CONCAT(N'SYNTHETICQZname',n), CONCAT(N'SYNTHETICQZ',n,'@invalid.test'),
    CASE WHEN n%10=0 THEN NULL ELSE CONCAT(N'SYNTHETICQZtel',n) END FROM z;
INSERT dbo.SaleQ SELECT k,Email FROM dbo.PersonQ;
'@
$quotedBackup = $backup.Replace("'","''")
Invoke-FixtureSql master "CREATE DATABASE [$id]"
Invoke-FixtureSql $id $fixtureSql
Invoke-FixtureSql master "BACKUP DATABASE [$id] TO DISK=N'$quotedBackup' WITH COPY_ONLY,CHECKSUM"
$common = @{ Root=$root; SqlInstance=$SqlInstance; Execute=$true }
$plain = $id + 'Plain'
$masked = $id + 'Masked'
$clone = $id + 'Check'
New-SqlThinCloneImage -Name $plain -BackupPath $backup @common
$scriptFile = "$root\mask.sql"

 $email=@{Name='Email';ColumnType='nvarchar';MaskingType='Internet';SubType='Email'}
 $cfg=@{Tables=@(@{Name='PersonQ';Columns=@($email,@{Name='FullName';ColumnType='nvarchar';MaskingType='Name';SubType='FullName'},@{Name='Phone';ColumnType='nvarchar';MaskingType='Phone';SubType='PhoneNumber'})},@{Name='SaleQ';Columns=@($email)})}
 $cfg|ConvertTo-Json -Depth 7|Set-Content "$root\mask.json" -Encoding UTF8
 New-SqlThinCloneMaskScript -ConfigPath "$root\mask.json" -OutFile $scriptFile|Out-Null

New-SqlThinCloneImage -Name $masked -BackupPath $backup -PostRestoreScript $scriptFile -SqlPackagePath $SqlPackagePath @common
$a = Measure-Fixture "$root\images\$plain.vhdx"
$b = Measure-Fixture "$root\images\$masked.vhdx"
Write-Host "Control distinct emails $($a.Emails), masked marker hits $($b.Markers)"
if ($a.Emails -ne 5000 -or $b.Markers -ne 0) { throw 'Physical masking regression.' }
New-SqlThinClone -Name $clone -ImageName $masked @common
$proof = @'
SELECT COUNT(*) AS MatchesFound FROM dbo.PersonQ p
JOIN dbo.SaleQ s ON p.k=s.k AND p.Email=s.Email
WHERE p.Email LIKE '%@example.com' AND p.FullName NOT LIKE '%SYNTHETICQZ%'
AND ((p.k%10=0 AND p.Phone IS NULL) OR (p.k%10<>0 AND p.Phone LIKE '07700 900[0-9][0-9][0-9]'))
'@
if ((Invoke-FixtureSql $clone $proof -Read).MatchesFound -ne 5000) { throw 'Logical masking regression.' }
if (@(Invoke-FixtureSql master "DBCC CHECKDB ([$clone]) WITH TABLERESULTS, NO_INFOMSGS" -Read).Count) { throw 'CHECKDB failed.' }
Remove-SqlThinClone -Root $root -Name $clone -Execute
foreach ($image in $plain,$masked) { Remove-SqlThinCloneImage -Root $root -Name $image -Execute }
# A pooled connection from fixture setup can still reference this disposable
# database. Use one master batch and restrict the cleanup to this run's name.
if ($id -notmatch '^Mask[0-9a-f]{10}$') { throw 'Unexpected fixture name.' }
Invoke-FixtureSql master "ALTER DATABASE [$id] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$id]"
Remove-Item -LiteralPath $backup
Write-Host 'PASS: positive control, physical scan, logical checks and CHECKDB.'
