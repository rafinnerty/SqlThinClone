# SqlThinClone technical adoption guide

**Who should try it?** A SQL Server team that repeatedly restores the same database for development, integration tests or training. Each developer gets a writable database. The team pays the storage cost of one full image per host, plus the changes each copy makes.

**Release status.** RC2 passed acceptance for independent local cloning on two Windows SQL Server hosts in a Hyper-V lab. The project is still a technical preview. Start with disposable data and retain a conventional restore path.

> **Version warning.** This guide covers the module at [v0.5.0-rc.2](https://github.com/rafinnerty/SqlThinClone/tree/v0.5.0-rc.2). RC1 lacks the physical masking fix. Use the [completed qualification report](RC2-QUALIFICATION.md) on this branch for the final test results.

### What each host needs

SQL1 and SQL2 each build or retain a local, read-only parent VHDX, called a golden image. A clone is a child disk attached as a database. Windows reads unchanged blocks from the parent and stores new writes in the child. A clone on SQL2 can therefore run while SQL1 is offline.

Clones on one host still depend on the same parent. Losing that file can affect every child. Two independently built images can also represent different source dates or masking results. Record the backup, generation, script version and image checksum on each host.

### When the trade-off works

| Workload | Adoption decision |
|---|---|
| Repeated test resets | Pilot local clones. Build once, create fresh copies for each run and discard them when the run ends. |
| One occasional restore | Compare with a normal restore first. Creating the parent can take longer than restoring one database. |
| Heavy writes or rebuilds | Measure latency and child growth with the actual workload. A child may approach the size of a full copy. |
| Critical or irreplaceable data | Keep an independent recovery plan. This preview does not establish production availability or disaster recovery guarantees. |

### What the sign-off covers

The approved design uses local storage for both parent and child. Shared libraries remain available for evaluation. A shared parent introduces a live network dependency and changes the failure behaviour.

See the [release notes](RELEASE-v0.5.0-rc.2.md) and [README](README.md) for usage details. Upgrade, lock and catalog notes are below. SqlThinClone is an independent project unaffiliated with Redgate.

## Upgrading to v0.5

Stop other writers and scheduled tasks before upgrading. Back up each catalog and the library metadata. Upgrade **all** writers and restart any running watcher with the new module before resuming operations. A v0.4 writer ignores the new locks and reservation states. Existing catalog entries without a state are treated as ready. The first successful write adds schema version 1.

Use one absolute local root per host and a separate, trusted library directory. Keep the same paths when running under a scheduled account. Restrict write access to module files, catalog, task scripts and library metadata to trusted operators and the accounts that need it. The module does not harden these ACLs for you.

- Executing commands serialize changes through an exclusive file handle on `.sqlthinclone.lock` in the root and, when needed, the shared library. Writers acquire the local lock first. The empty file can remain after a run. Do not delete it. A busy writer can time out after 30 seconds of retries. Long restores and publishes can delay other operations, including the watcher.
- Catalog writes use a unique temporary file and replace the existing catalog with a backup of the previous version in `catalog.json.bak`. A malformed catalog or unknown schema stops the operation. Reconcile a backup with actual disks and markers before restoring it. It can predate a new dependency.
- Clone creation reserves the local name and records a library marker if required before creating the child disk. The local state changes from `Reserved` to `Ready` after attachment and file checks. A shared marker records the reservation, while the local catalog holds the current state.
- Removal checks the expected host, paths, mounted disk and SQL database files before detaching an existing database. New clones also record the expected file names. Older clones use the expected database folder. Avoid simultaneous manual SQL or disk changes. The locks coordinate cooperating module commands only.

## How to provision and maintain a clone

The module exports thirteen PowerShell commands. This page covers the six local lifecycle commands. The following sections cover masking, recovery and optional sharing.

| Command | Behaviour and safeguards |
|---|---|
| Test-SqlThinClonePrerequisites | Read-only host check. Reports elevation, diskpart/VHDX, local NTFS `-Root`, free space, SQL connectivity and service-account access as Pass/Warn/Fail/Skip. Does not change disks, databases or ACLs. |
| New-SqlThinCloneImage | Read a local full backup’s file layout, allocate a VHDX, restore the database, detach it and mark the parent read-only. Scripted builds take the separate route in the masking section. |
| New-SqlThinClone | Reserve a name, create a differencing disk, mount it and attach the database. Validate files before recording Ready. Review login mappings and orphaned users. |
| Get-SqlThinClone | List local or library images, dependencies, clone states, paths and file sizes. Use the same root as the provisioning task. |
| Repair-SqlThinClone | Check a Reserved entry against its parent, mount, paths and applicable library marker. Promote an attached, online clone to Ready when the checks pass. |
| Remove-SqlThinClone | Check host and file identity before detaching and deleting the child. Retry an interrupted Removing entry after investigating the cause. All private changes are lost. |
| Remove-SqlThinCloneImage | Refuse removal while registered children depend on the image. Retire old generations only after checking all consumers. |

### Preview the first build

Run from the extracted package on the target host. Replace the example paths with an isolated local root and a disposable backup readable by the SQL Server service. These commands only preview the image build.

~~~powershell
Import-Module .\SqlThinClone\SqlThinClone.psd1 -Force
$root = 'D:\ClonePilot'
New-SqlThinCloneImage -Name DemoGold -SqlInstance . -Root $root `
    -BackupPath 'D:\Backups\Demo.bak'
~~~

Review the proposed paths and disk operations. Add **-Execute** only when ready to build. Once the image exists, preview a child with the command below. Use separate names for the database and image.

~~~powershell
New-SqlThinClone -Name DemoA -ImageName DemoGold -SqlInstance . -Root $root
~~~

Provisioning, mounting, repair and removal default to a preview. An execution plan cannot predict every live SQL, permission or storage failure.

## Masking and access to sensitive data

**Treat every RC1 masked image as potentially sensitive.** In a controlled reproduction, 171 complete synthetic email addresses remained recoverable on disk after masking. Restrict old copies, review earlier distribution and rebuild from trusted backups before reuse.

### How a scripted RC2 build works

**1. Review the rules.** Optional dbatools discovery can suggest sensitive columns. Inspect the JSON manually, including free text and unexpected columns. New-SqlThinCloneMaskScript generates set-based T-SQL for review. It refuses unsupported rules, missing columns and listed primary, unique or foreign-key columns.

**2. Check the replacements.** Rules cover names, usernames, email, phone, dates, addresses, card numbers, neutral text, custom formats and static values. A fresh salt makes matching inputs repeatable within a run under the same rule. NULLs remain NULL. Test truncation, duplicate values and joins across independently masked databases.

**3. Build fresh files.** Every -PostRestoreScript build processes a staging restore. Microsoft SqlPackage exports schema and rows to a BACPAC and imports them into an empty database on the new disk. RC2 compares table names and row counts. A failed transfer stops the build without copying the staging pages into the image.

**4. Validate separately.** Run tests/Invoke-MaskingRegression.ps1 on synthetic data first. Then check your own columns, free text, stored definitions, literals and relationships. Compare users, permissions, identity values, constraints, triggers, database options and application behaviour after import.

### Who can access the data?

The image builder needs SQL sysadmin. A trusted Windows login selected through **-CloneOperator** can provision clones separately. The builder changes ownership of the restored copy and grants the operator Modify and permission-changing rights on its database files. Resolve conflicting user mappings before building a new generation.

Protect the source backup, staging area, temporary exports, scripts, logs, partial builds and attached files. Restrict module and task edits to trusted administrators. Check inherited permissions. The module does not harden every directory for you.

Use a trusted absolute -SqlPackagePath. RC2 tested SqlPackage 170.6.60.2, supplied separately. Its Windows-integrated connection trusts the server certificate. Review that choice for your environment. A clean marker scan cannot certify anonymisation.

## Restart, storage failure and recovery

Register-SqlThinCloneStartupTask configures scheduled remount and watcher jobs. A group managed service account (gMSA) lets Windows manage its password. The lab’s local remount tasks start one minute after boot and repeat every five minutes. Check the task’s actual module path, account, root and last result on every host.

### Responding to local failures

| Symptom | What the operator should do |
|---|---|
| Database unavailable after boot | Check domain logon, task history, SQL service state, disk attachment and the root’s logs folder. Mount-SqlThinClone can mount eligible local disks before SQL starts. Startup order can vary. |
| Dirty child disk | RC2 can use diskpart to replay the disk log and retain the attachment. Check Windows storage events, reconcile acknowledged writes, run DBCC CHECKDB and test a fresh write. |
| Reserved or Removing | Pause competing writers. Compare the catalog, VHDX paths and actual SQL files before repair or removal. Repair does not repeat the orphaned-user check. Never delete a lock or marker to force progress. |
| Volume near capacity | Stop new builds. Check the parent, children, logs, staging files and underlying host storage. Free space safely, then retry. The 64 MiB child minimum cannot guarantee space for later writes. |
| Parent missing or damaged | Stop dependent activity. Preserve the children and identify their exact parent generation. Do not substitute another image with the same name. Recover from verified backups or recreate disposable clones. |

### Optional shared libraries

Publish-SqlThinCloneImage copies a parent into a library. Use -Library to provision against it. Shared markers track dependencies across hosts. Keep markers until their children are gone. Restore connectivity before retrying incomplete removal.

Before planned downtime, use Suspend-SqlThinClone and verify suspension. Watch-SqlThinCloneLibrary polls SMB and attempts suspension after repeated misses. A sudden outage may win the race. After recovery, inspect restart-needed records. The optional -RestartSqlServer setting can disconnect every database on the instance.

A remote child still reads its original blocks across SMB. Shared-parent outage recovery, clustered storage and large-scale library permissions are outside the local sign-off.

## What the tests established

The RC2 evaluation used Windows Server 2022 and SQL Server 2025 on Hyper-V. Treat these results as observations from a two-host lab. They do not predict your disk latency, concurrency limits or recovery time.

| RC2 test | Observed result |
|---|---|
| Local lifecycle | 25 create, write, read, CHECKDB and removal cycles per host. Median creation was 1.34 seconds on SQL1 and 1.23 seconds on SQL2. Both parent hashes were unchanged. |
| Cold restart | Both permanent remount tasks ran 82 seconds after boot. Both clones retained the original marker, accepted a new write and passed CHECKDB. This was a graceful shutdown. |
| Abrupt guest power loss | In one SQL2 power cut, all 577 acknowledged rows and payloads matched an independent journal. The last unacknowledged transaction was absent. Physical host failure was not tested. |
| Masking | The scanner detected 5,000 distinct original emails in the control and zero known markers in the new image. All 5,000 test joins matched and 500 phone NULLs survived. |
| Failure handling | An undersized image and a child on a volume with 10 MiB free were refused. Retry after freeing space, repair of interrupted creation and retry of removal passed. |
| Automated checks | 131 self-tests and 32 reliability checks passed in each of Windows PowerShell 5.1 and PowerShell 7. Simulated failures complement the live tests. |

### Earlier performance results from RC1

The StackOverflow2013 test used a 51.53 GiB restored database. A conventional restore took 178.33 seconds. Building the image took 215.45 seconds. From that existing image, ten sequential clone creations took 21.39 seconds and the children initially occupied 360 MiB in total.

Image plus children occupied 50.61 GiB. Ten full copies would occupy about 515 GiB, extrapolating from one restore. That excludes backups, host checkpoints and later writes. The median write batch with a checkpoint took 590 ms on a clone versus 399 ms on the conventional copy.

Sources include the [RC2 qualification report](RC2-QUALIFICATION.md), the deployment and restart tests, and the RC1 StackOverflow2013 benchmark. The large benchmark has not been repeated on RC2.

## Lab acceptance checklist

Run this on a Windows SQL Server VM before trusting the tool with anything real. Use a sample database such as AdventureWorks, never production data.

- [x] Dry run of `New-SqlThinCloneImage`: the plan reads correctly and nothing is created under `C:\SqlThinClone`
- [x] Build the image; record how long the restore takes and the size of `AW.vhdx`
- [x] Record the image's hash: `Get-FileHash C:\SqlThinClone\images\AW.vhdx`
- [x] Create two clones; time each one and record the size of each clone file
- [x] Both clones attached at once, so the disk-signature collision handling works
- [x] Update a table in `dev_alice`; the same rows in `dev_bob` are unchanged
- [x] The image hash is unchanged after writing to the clones
- [x] `Remove-SqlThinCloneImage` refuses while the clones exist
- [x] Remove both clones, then the image; nothing is left mounted (`Get-Disk`) and no folders are left under `mounts`
- [x] Restart the server with a clone attached, then check the disk remounts and the database comes back online
- [x] Cut the power mid-write; every acknowledged write is still there afterwards

## Earlier lab history

These notes record earlier preview and RC1 runs. They are retained for honesty and comparison. RC2 local results are in the [qualification report](RC2-QUALIFICATION.md).

### v0.5.0-rc.1 qualification, 22 December 2026

On Windows Server 2022 and SQL Server 2025 build 17.0.1165.4, a managed account without SQL sysadmin created a clone on SQL2 from a fresh SQL1 image built with `-CloneOperator`. The account had local administrator rights. Attempts to write the shared parent and manifest were denied. A separate read-only lock test failed before catalog reservation.

During a 40-second interruption of SQL2 SMB traffic to SQL1, the watcher took the clone offline. The first scheduled recovery reported SQL error 823 and left the clone in `RECOVERY_PENDING`. The next scheduled attempt resumed it about nine minutes after connectivity returned. No one started recovery manually and SQL Server did not restart.

All 206 acknowledged transactions matched the independent client journal, including their payloads. Transaction 207 had no acknowledgement and was absent. A new write, checkpoint, readback and full `DBCC CHECKDB` passed. Treat error 823 as a storage incident and investigate it even if recovery succeeds. One run gives no guarantee for other outages.

The 126 self-tests and 28 reliability checks passed on both Windows PowerShell 5.1 and Linux PowerShell.

### v0.5 preview qualification, 22 December 2026

Both Windows Server 2022 lab hosts ran SQL Server 2025 build 17.0.1165.4. Separate TCP queries between hosts confirmed Kerberos in both directions. The local and SMB lab tests each created two writable clones, verified isolation and parent protection, ran `DBCC CHECKDB` on both and removed them. The 126 self-tests and 26 reliability checks passed on Linux PowerShell.

Two hosts then started creating a clone with the same name against one shared image about 13 ms apart. Each retained its own marker and data. Holding SQL1's marker open forced removal to fail after disk deletion. The catalog retained `Removing`. Retrying cleared SQL1's entry without disrupting SQL2. After SQL2 rebooted, the v0.5 startup task running under a managed service account automatically recovered its clone from `RECOVERY_PENDING`. Its test row and `CHECKDB` passed.

**An unexpected SMB outage interrupted an active write.** During a controlled interruption of SQL2's SMB traffic to SQL1, the watcher detected two missed checks. SQL Server reported an unavailable transaction log, the writer lost its session and Windows logged a delayed-write error. The watcher took the clone offline. After connectivity returned, the operator triggered the remount task. The clone resumed without restarting SQL Server, its existing row survived and `CHECKDB` passed. This test did not establish whether every in-flight write survived. For planned outages use suspension first.

After cleanup the shared parent SHA-256 matched the original and no clone markers remained. The test used elevated credentials for provisioning. The remount and watcher results cover the managed account only.

#### StackOverflow2013 timing sample

One SQL2 lab run used a 51.53 GiB database and the same compressed, checksummed backup on local storage for both paths. A conventional restore with checksum verification took 390.6 s. Building a reusable image took 241.4 s and produced a 50.25 GiB parent. The three writable clones were created sequentially and kept online together.

| Operation | Creation time | Initial child VHDX | After writes to clone 1 |
|---|---:|---:|---:|
| Clone 1 | 7.01 s | 36 MiB | 196 MiB |
| Clone 2 | 3.62 s | 36 MiB | 36 MiB |
| Clone 3 | 3.09 s | 36 MiB | 36 MiB |

The write test inserted 8,192 rows with an 8,000-byte character column into a new table on clone 1 and issued a checkpoint. All 8,192 rows were present and a full `DBCC CHECKDB` passed on clone 1. The table was absent from both siblings. Sizes are guest-visible VHDX file lengths. They exclude the parent, backup, VM snapshots and host filesystem overhead.

A bounded aggregate over Posts returned the same count and score sum on all four databases. The median of five repeats after the first query was 80 ms on the conventional restore and 69, 65 and 78 ms on the clones. These are single-run lab observations with uncontrolled caches and different restore paths. They do not establish a general query speed advantage.

### v0.5 reliability preview, 21 December 2026

On SQL1 (SQL Server build 17.0.1165.4), the live test restored a CloneTest backup to a new image, attached two writable VHDX clones and confirmed both reached `Ready`. The parent removal preview refused deletion. A probe table created in one clone was absent from the other. Both clones passed `DBCC CHECKDB`. Removal left the test catalog empty.

A separate test published a fresh image into a library folder on SQL1. With a real VHDX attached, the test forced the orphaned-user check to throw. The clone remained `Reserved`, its marker blocked parent removal, and `Repair-SqlThinClone` promoted it to `Ready`. The recovered database passed `DBCC CHECKDB`. Removing it cleared both the marker and the local clone entry. This run accessed the library through a local path.

On SQL2, Windows PowerShell passed all 126 self-tests and 26 reliability checks. Those suites simulate SQL and disk operations. In a separate live test, SQL2 (SQL Server build 17.0.1000.7) attached two writable clones of the same image on SQL1 over SMB. The parent deletion guard, isolation probe and DBCC CHECKDB passed. Removing both clones left the local test catalog empty and no shared markers. The local Windows administrator initially lacked access to the SQL1 share. The successful run used an elevated domain account with share access and SQL sysadmin rights.

After SQL2 removed the clones, SQL1 verified that the published parent image had the same SHA-256 digest as before testing (`1CF9B481415D635748D7F8AED0CCED6F238EBF12E7168CAE058CA693C3AA310A`). SQL1 then removed the disposable library image, its manifest and empty marker folder, and the local test image and catalog entry. Test logs and working directories were retained.

### Earlier releases

December 2026, on a Windows Server 2022 VM: SQL Server 2025 CU11, 10 vCPU and 10 GB RAM, data on a dynamically allocated virtual disk. The engine runs as a gMSA.

| | AdventureWorks2022 | StackOverflow2013 |
|---|---|---|
| Backup | 200 MB | 13.9 GB (compressed, copy-only) |
| Build the image (restore into a new VHDX) | 15 s | 735 s |
| Image file | 420 MB | 51,460 MB |
| Create a clone | 3.1 s and 2.5 s | 10.3 s and 3.6 s |
| Clone file after attach | 36 MB each | 36 MB each |
| Remove a clone | about 4.5 s | 6.6 s and 4.6 s |

Clone time does not grow with the size of the database: a clone is a new differencing disk, a mount and an attach.

A clone of the 50 GB database holds 106.5 million rows, and `DBCC CHECKDB` on it came back clean in 307 s.

**Across servers:** an AdventureWorks image published to a share on SQL1 (8 s, 420 MB) was cloned on SQL1 in 5.7 s and on SQL2 in 42.7 s, each clone 36 MB. A write in SQL1's clone did not appear in SQL2's, `DBCC CHECKDB` on SQL2's clone (reading the image over the network) was clean, the library listed both hosts' clones, deleting the image was refused until both were removed, and the image's hash was unchanged. Why the first clone on SQL2 took longer than on SQL1 has not been investigated yet.

**Masking** (run later on a rebuilt lab: SQL Server 2025 with the December 2026 security update, build 17.0.1165.4, not CU11)**:** a test database of 20,000 fake people (names, emails, phones, NI numbers, addresses, card numbers, plus NI numbers, emails and names hidden in columns called `Ref2`, `Col7` and `Notes`). dbatools' scan found all 13 personal-data columns, including the hidden ones, plus one false alarm (`Product.ProductId`). Its generated config proposed masking every column, keys included. With a reviewed config, dbatools masked about 14,000 rows in 25 minutes before the run was stopped; the generated T-SQL script masked all 50,000 rows, rebuilt the tables and emptied the log in 6.3 s. Afterwards: no masked value equal to its original except one phone number that was already in the 07700 900xxx range; all NI numbers, phone numbers and card numbers (Luhn) valid in shape; no orphaned rows; emails shared between tables still matched (10,002 before and after); `DBCC CHECKDB` clean. A byte search for 25 sample originals found all 25 in the unmasked image file and none in the masked image file. A script listing a primary-key column was refused before changing anything.

**Restarts** (v0.4, same rebuilt lab): two clones on SQL1 and a clone of the library image on SQL2, each with a probe row, and the start-up task registered on both as a gMSA. Each case was checked with the remount log, the database state, the probe rows and `DBCC CHECKDB`.

| Case | Result |
|---|---|
| Restart SQL1 | Both clones `RECOVERY_PENDING` to `ONLINE` 1 minute after start-up (the task waited for SQL Server); probe rows intact; CHECKDB clean |
| Restart SQL2 | Library clone remounted the same way |
| SQL1 (the library) restarting under SQL2's clone, no watcher, five times | Windows dropped the clone's disk each time. Four times the remount task reattached it and cycled the database with nothing else restarted. Once SQL Server kept the dead files open and reads failed with "device not ready" until the SQL Server service was restarted; CHECKDB clean afterwards. The failed reads were not recorded in `msdb.dbo.suspect_pages`, so that can't serve as a health check |
| Restart-needed handling | flagged clone failed every run with the message; with `-RestartSqlServer` the run restarted SQL Server and the clone came back; a flag older than SQL Server's last start cleared itself |
| `Suspend-SqlThinClone`, then restarting SQL1 | database offline and disk detached; a remount run during the outage left it alone (2.9 s, no hang on the dead share); the 5-minute run resumed it once the share was back; CHECKDB clean |
| Watcher, SQL1 restarted twice while SQL2 read the clone | share missed about 18 s after the restart began; clone offline 12–14 s later; no read failed; resumed by the 5-minute run; CHECKDB clean |
| Watcher, SQL1 powered off while SQL2 read the clone | share missed after 11 s; taking the clone offline took 56 s, waiting for reads stuck on the dead share; no read failed; resumed after SQL1 came back |
| A clone taken `OFFLINE` on purpose, through two restarts | disk remounted, database left `OFFLINE` |
| The 5-minute timer | fired every 5 minutes, across restarts; only runs that changed something kept a log |
| Power cut on SQL1 while inserting into a clone | 4,760 inserts acknowledged before the cut, all 4,760 present afterwards; CHECKDB clean |

The first runs found bugs that are now fixed: the task started 10 seconds after boot, before the gMSA could log on, so it never ran; after the power cut `Mount-DiskImage` said "Access is denied" until diskpart replayed the disk's log; and a start-up trigger's repeats only begin after the next restart, so the 5-minute runs are a timer of their own.

Every check in the lab acceptance list above passed for both databases. Both clones of a database were attached at once (Windows gave the second disk a new signature), a table created in one clone did not appear in the other, and the image's hash was the same before and after. Hashing the 51 GB image with `Get-FileHash` took about two hours on this VM, so it is a lab check, not something to run routinely.

## Next steps for adopters and maintainers

### Before you run a pilot

**Check compatibility.** The project lists Windows Server 2016 or Windows 10 and later, local SQL Server 2012 or later, and elevated Windows PowerShell 5.1 or PowerShell 7. Verify your exact versions. Use data and log files only, with images up to 2 TB. Exclude TDE, FILESTREAM, full-text catalogues, Linux hosts and containers from this pilot.

**Set a capacity budget.** Allow the original file sizes plus 64 MiB of image headroom and room for staging, export, import and child growth. Monitor physical storage beneath the VM as well as guest free space. Set your own quotas and expiry process.

**Isolate privileges.** Disk attachment requires local administration. The lab’s managed SQL login had CREATE ANY DATABASE, ALTER ANY DATABASE and VIEW SERVER STATE. Use a dedicated test instance. Review effective file, share and SQL access before granting operator rights.

### A practical acceptance test

- Start with a synthetic backup. Create two clones. Write a unique row to one, prove the other cannot see it and check the parent hash. Record provisioning time, space use and write latency against a conventional restore.

- Restart with active clones. Verify task results, marker persistence, new writes and CHECKDB. Practise discarding a child and recovering from a separate backup. Stop the rollout if data crosses clones or recovery depends on unexplained manual steps.

- Before upgrading, pause all writers, save catalogs and library metadata, upgrade every writer and restart watchers. Older writers can ignore locks. Reconcile any catalog backup with actual disks and markers before rollback.

The module locks the root before the library and replaces catalog.json with a backup of its prior version. A busy writer can time out after 30 seconds. Manual disk or SQL operations bypass these locks.

### Before publishing v0.5.0

Repeat clean installation and rollback on fresh hosts. Review permissions, rehearse concurrent creation and run an overnight workload. Repeat the large benchmark on the final package. Verify licences, remove private lab details, document support boundaries and run the Windows automated checks before tagging a stable release.

For broader adoption, prioritise expiry, ownership, quotas and self-service controls. Keep shared storage experimental until failure and recovery tests justify expanding the scope.
