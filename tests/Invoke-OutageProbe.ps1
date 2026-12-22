<#
    Run on a disposable clone. Journal must be on independent local storage.
    Write stops on the first SQL exception. Reconcile after unattended recovery.
    This script does not interrupt the network or start any recovery tasks.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Write','Reconcile')][string]$Mode,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]{0,100}$')][string]$Database,
    [Parameter(Mandatory)][string]$Journal,
    [string]$SqlInstance = '.',
    [ValidateRange(1,100000)][int]$Count = 2000,
    [ValidateRange(0,60000)][int]$IntervalMs = 100
)
$ErrorActionPreference = 'Stop'
$builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
$builder['Data Source'] = $SqlInstance
$builder['Initial Catalog'] = $Database
$builder['Integrated Security'] = $true
$builder['Pooling'] = $false
$conn = New-Object System.Data.SqlClient.SqlConnection $builder.ConnectionString
$log = $null
function Record([string]$Line) {
    $log.WriteLine($Line)
    $log.Flush()
    $log.BaseStream.Flush($true)
}
try {
    $conn.Open()
    $cmd = $conn.CreateCommand()
    $cmd.CommandTimeout = 60
    if ($Mode -eq 'Write') {
        $stream = [IO.File]::Open($Journal,'CreateNew','Write','Read')
        $log = [IO.StreamWriter]::new($stream)
        $run = [guid]::NewGuid().ToString()
        Record "Run $run"
        $cmd.CommandText = @'
CREATE TABLE dbo.TcOutageProbe (txn int PRIMARY KEY, run_id uniqueidentifier NOT NULL, payload char(4000) NOT NULL);
'@
        [void]$cmd.ExecuteNonQuery()
        $cmd.CommandText = @'
SET XACT_ABORT ON;
BEGIN TRANSACTION;
INSERT dbo.TcOutageProbe VALUES (@n, @run, REPLICATE(CHAR(65+@n%26),4000));
COMMIT TRANSACTION WITH (DELAYED_DURABILITY = OFF);
'@
        $cmd.Parameters.Add('@run',[Data.SqlDbType]::UniqueIdentifier).Value = [guid]$run
        $n = $cmd.Parameters.Add('@n',[Data.SqlDbType]::Int)
        for ($i=1; $i -le $Count; $i++) {
            $n.Value = $i
            Record "Try $i"
            try { [void]$cmd.ExecuteNonQuery() }
            catch {
                Record "Unknown $i"
                Write-Warning "Transaction $i needs reconciliation. $($_.Exception.Message)"
                return
            }
            Record "Ack $i"
            if ($IntervalMs) { Start-Sleep -Milliseconds $IntervalMs }
        }
        "Completed $Count transactions without a SQL exception."
        return
    }
    $lines = [IO.File]::ReadAllLines($Journal)
    if ($lines.Count -lt 3 -or $lines[0] -notmatch '^Run (.+)$') { throw 'Missing run or transaction evidence.' }
    $run = [guid]$Matches[1]
    $ack = 0
    $unknown = 0
    for ($j=1; $j -lt $lines.Count; $j+=2) {
        $next = $ack + 1
        if ($lines[$j] -ne "Try $next" -or $j+1 -ge $lines.Count) { throw 'Incomplete or invalid journal.' }
        if ($lines[$j+1] -eq "Ack $next") { $ack++ }
        elseif ($lines[$j+1] -eq "Unknown $next" -and $j+2 -eq $lines.Count) { $unknown = $next }
        else { throw 'Invalid transaction outcome.' }
    }
    if (!$ack) { throw 'No acknowledged transactions.' }
    $cmd.CommandText = @'
SELECT txn, run_id, CASE WHEN payload COLLATE Latin1_General_100_BIN2 = REPLICATE(CHAR(65+txn%26),4000) THEN 1 ELSE 0 END
FROM dbo.TcOutageProbe ORDER BY txn;
'@
    $reader = $cmd.ExecuteReader()
    $rows = 0
    try {
        while ($reader.Read()) {
            $rows++
            if ($reader.GetInt32(0) -ne $rows -or $reader.GetGuid(1) -ne $run -or $reader.GetInt32(2) -ne 1) {
                throw "Unexpected ID, run or payload at row $rows."
            }
        }
    } finally { $reader.Close() }
    if ($rows -lt $ack -or ($rows -gt $ack -and $rows -ne $unknown)) { throw "Expected $ack acknowledged rows. Found $rows." }
    [pscustomobject]@{ Run=$run; Acknowledged=$ack; Rows=$rows; UnknownId=$unknown; UnknownPresent=($unknown -gt 0 -and $rows -eq $unknown) }
} finally {
    if ($log) { $log.Dispose() }
    $conn.Dispose()
}
