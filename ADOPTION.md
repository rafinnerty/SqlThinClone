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

See the [release notes](RELEASE-v0.5.0-rc.2.md) and [README](README.md) for upgrade and usage details. SqlThinClone is an independent project unaffiliated with Redgate.

## How to provision and maintain a clone

The module exports twelve PowerShell commands. This page covers the six local lifecycle commands. The following sections cover masking, recovery and optional sharing.

| Command | Behaviour and safeguards |
|---|---|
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

Repeat clean installation and rollback on fresh hosts. Review permissions, rehearse concurrent creation and run an overnight workload. Repeat the large benchmark on the final package. Verify licences, remove private lab details, document support boundaries and run the Windows and Linux automated checks before tagging a stable release.

For broader adoption, prioritise expiry, ownership, quotas and self-service controls. Keep shared storage experimental until failure and recovery tests justify expanding the scope.
