@{
    RootModule           = 'SqlThinClone.psm1'
    ModuleVersion        = '0.5.0'
    GUID                 = 'd71835e0-e762-4b52-955e-c1d7346523d4'
    Author               = 'Richard Armstrong-Finnerty'
    Copyright            = '(c) 2026 Richard Armstrong-Finnerty. MIT licence.'
    Description          = 'Thin, writable SQL Server database clones from a read-only image, using VHDX differencing disks. Dry-run by default.'
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport    = @('Repair-SqlThinClone', 'New-SqlThinCloneImage', 'New-SqlThinClone', 'Get-SqlThinClone', 'Remove-SqlThinClone', 'Remove-SqlThinCloneImage', 'Publish-SqlThinCloneImage', 'New-SqlThinCloneMaskScript', 'Mount-SqlThinClone', 'Register-SqlThinCloneStartupTask', 'Suspend-SqlThinClone', 'Watch-SqlThinCloneLibrary', 'Test-SqlThinClonePrerequisites')
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{
        PSData = @{
            Tags       = @('SQLServer', 'DBA', 'Clone', 'VHDX', 'DevOps', 'TestData')
            ProjectUri = 'https://github.com/rafinnerty/SqlThinClone'
            LicenseUri = 'https://github.com/rafinnerty/SqlThinClone/blob/main/LICENSE'
        }
    }
}
