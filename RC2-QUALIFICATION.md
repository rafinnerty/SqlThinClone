# SQL Server local RC2 qualification

23 December 2026 · Windows Server 2022 · SQL Server 2025 · Hyper-V · v0.5.0-rc.2

This report covers an isolated candidate tested in separate catalogs alongside RC1. Permanent tasks remained on RC1 during isolated testing. The subsequent upgrade is described below. The two SQL guests hold independent golden images. During the crash test SQL1 acted as a remote client and journal writer only.

## Masking

RC1 restored a backup of a masked staging database. In the reproduction, 341 distinct synthetic value patterns, including 171 complete email addresses, remained in its disk image. SQL page inspection mapped several affected pages to sysobjvalues and another to plan_persist_query_text. Clearing query history, cleaning free pages and updating statistics did not reliably eliminate the originals. RC2 therefore creates fresh physical files and transports the processed schema and rows with Microsoft SqlPackage 170.6.60.2. It did not copy the staging database pages into the image.

| Measurement | Unmasked control | RC2 scripted image |
|---|---:|---:|
| Marker occurrences | 19,500 | 0 |
| Distinct matching values | 14,500 | 0 |
| Complete original emails | 5,000 | 0 |

The scan reads the raw VHDX using ASCII and UTF-16LE at both byte alignments with overlapping buffers. The masked clone retained 5,000 cross-table joins, 4,500 replacement phone numbers and 500 NULLs. The prefix query returned zero matching Query Store entries. The old generation stayed readable and retained its test write while the new one was built. Removing the old generation did not affect the new clone. Both passed DBCC CHECKDB. Restricted provisioning, including a fresh write, succeeded using a trusted local administrator with SQL sysadmin membership 0. The image hash was unchanged.

This test establishes removal of known markers in this workload. It cannot prove that unrelated values, definitions or data types are safe. It does not repair previously built images.

## Capacity and interrupted operations

An undersized 1 GiB virtual image was rejected before creating the file. On a separate 2,049 MiB test volume reduced to 10 MiB free, RC2 reported available and required bytes (10,485,760 and 67,108,864) before creating a child reservation. No database, child disk or reservation survived. Freeing the test space allowed creation, integrity checking and removal. The parent digest matched and the test volume was removed.

Stopping the creation pipeline after attachment left a protected Reserved clone. Repair promoted it to Ready and CHECKDB passed. Interrupting removal after dismount left a protected Removing entry. Retry removed the disk and catalog entry.

## Automated and live lifecycle tests

| Runtime | Self-tests | Reliability checks |
|---|---:|---:|
| Windows PowerShell 5.1 | 131 passed | 32 passed |
| PowerShell 7 | 131 passed | 32 passed |

| Server | Completed cycles | Median creation | Median removal including validation |
|---|---:|---:|---:|
| SQL1 | 25 | 1.34 s | 3.95 s |
| SQL2 | 25 | 1.23 s | 3.89 s |

Each cycle reused one of three names, verified a local disk, wrote and read a marker, ran CHECKDB and checked for residual child, catalog, mount and database entries. Both parent hashes matched. SQL1 initially stopped at its baseline check because the reproduction databases were still present. The fixtures were removed and all 25 SQL1 cycles ran in a separate job. SQL2 completed all 25 in the first job.

## Abrupt SQL2 VM power loss

With the source image local to SQL2, SQL1 sent numbered transactions and durably journaled attempts and acknowledgements. A temporary managed-account startup task loaded RC2. A rollback checkpoint was taken before the crash workload. This was a Hyper-V guest power cut, not a physical host outage.

| Check | RC1 | RC2 |
|---|---:|---:|
| Acknowledged rows and payloads reconciled | 577/577 | 577/577 |
| Unacknowledged final transaction 578 present | No | No |
| SQL file-open events 17204 and 17207 | 2 | 0 |
| Disk event 51 | 4 | 0 |
| New write, checkpoint, independent read and CHECKDB | Passed | Passed |

The RC1 SQL events named the test MDF and LDF before SQL2 could mount the clone. Disk warnings named the guest's transient disk 2 around disk recovery. These observations do not establish a host hardware fault. On RC2 the transcript recorded the standard mount API refusing the dirty image, successful log replay via diskpart, and an early mount before MSSQLSERVER startup. SQL saw the database online. No matching SQL or storage warnings appeared in the queried guest logs between boot and validation. This is a single observed recovery. It does not guarantee startup ordering on another machine.

Tested module SHA-256: `EA2C33E29A1FFB6007DB342C01A0D780ADE12B359E2FDB94C357589D3AF87C66`.

## Packaged smoke tests

The first SQL1 masking run passed the physical scan but a pooled connection prevented removal of the synthetic database. The corrected test closes connections only to its own disposable source. The previous synthetic source and backup were removed before the rerun.

The final packaged rerun completed on 23 December at 22:07. SQL1 detected 5,000 distinct control emails and zero masked markers. Logical validation, CHECKDB and cleanup passed. SQL1 and SQL2 both passed clone creation, parent protection, isolation, CHECKDB and removal. Both RC2 cycle catalogs were empty. Both existing RC1 remount tasks reported Ready.

SQL1 opened six databases and SQL2 opened four. Each made three Kerberos connections to its peer. Domain authentication, DNS, trust, SQL image shares, SYSVOL and NETLOGON passed. The DC passed DCDiag and basic DNS tests.

This report supersedes the pending status in the initial local RC2 archive. The module and test scripts are unchanged from the v0.5.0-rc.2 tag.

The large StackOverflow2013 performance profile was measured on RC1 and was not repeated for RC2. These results cover local Windows cloning and a disposable synthetic mask, without a production deployment or an external release.

## Permanent installation and cold restart

After isolated testing, both Windows hosts loaded RC2 from their scheduled-task and default module paths. All five remount tasks returned success. Both watchers ran. The first post-installation check omitted the required SQL instance. The corrected test created a local clone per server, wrote and read a marker, ran CHECKDB and removed each clone.

In a second test each host had one writable child of its own local parent. The two SQL guests and domain controller shut down gracefully. Both remount tasks ran 82 seconds after boot and returned success. Both databases retained their distinct markers, accepted a fresh write and passed CHECKDB. The test clones were removed and each local parent retained. Final domain, share, Kerberos and database checks passed.

This qualifies the tested local configuration for disposable development and testing. Shared-parent failover, sensitive-data certification and production use remain outside the scope. The [adoption guide](ADOPTION.md) describes what to check in a new environment.
