$scriptPath = Join-Path $PSScriptRoot 'Install-PrivateSsmsBuild.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)

function Get-TestAssignment {
    param([string]$Name)
    $assignment = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -eq $Name
    }, $true)
    if (-not $assignment) { throw "Assignment for '$Name' not found." }
    return $assignment
}

function New-TestLayout {
    $directory = Join-Path $TestDrive "Layout with spaces [$([Guid]::NewGuid().ToString('N'))]"
    New-Item -Path $directory -ItemType Directory | Out-Null
    foreach ($file in 'vs_setup.exe', 'vs_SSMS.exe', 'vs_installer.opc', 'Layout.json', 'Catalog.json', 'ChannelManifest.json') {
        Set-Content -LiteralPath (Join-Path $directory $file) -Value 'test payload'
    }
    $packageDir = Join-Path $directory 'Packages\Component'
    New-Item -Path $packageDir -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $packageDir 'payload.bin') -Value 'nested payload'
    $hiddenFile = Join-Path $directory 'hidden.bin'
    Set-Content -LiteralPath $hiddenFile -Value 'hidden payload'
    [IO.File]::SetAttributes($hiddenFile, [IO.FileAttributes]::Hidden)
    return $directory
}

function New-TestLayoutArchive {
    param([string]$LayoutPath)
    $layoutArchivePath = Join-Path $TestDrive "$([Guid]::NewGuid().ToString('N')).zip"
    $createArchive = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Member.Value -eq 'CreateFromDirectory'
    }, $true)
    if (-not $createArchive) { throw 'Archive creation not found.' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    & ([scriptblock]::Create($createArchive.Extent.Text))
    return $layoutArchivePath
}

function Invoke-TestRemoteLayout {
    param(
        [string]$Archive,
        [string]$InstallArguments = '--quiet --wait',
        [int]$InstallerExitCode = 0
    )
    $fixtureDir = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
    New-Item -Path $fixtureDir -ItemType Directory | Out-Null
    $capturePath = Join-Path $fixtureDir 'captured.json'
    $fixturePath = Join-Path $fixtureDir 'remote.ps1'
    $vmPath = Join-Path $fixtureDir 'VM Install'
    $sasUrl = 'https://example.blob.core.windows.net/installers/layout.zip?sv=2025-01-05&spr=https&se=2026-11-05T20%3A00%3A00Z&sr=b&sp=r&sig=abc%2Bdef%2Fghi%3D'

    foreach ($name in 'remoteScript', 'sasUrlBase64', 'installArgumentsBase64', 'runId') {
        . ([scriptblock]::Create((Get-TestAssignment $name).Extent.Text))
    }
    $command = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq 'Invoke-AzVMRunCommand'
    }, $true)
    $parameterIndex = -1
    for ($i = 0; $i -lt $command.CommandElements.Count; $i++) {
        if ($command.CommandElements[$i] -is [Management.Automation.Language.CommandParameterAst] -and
            $command.CommandElements[$i].ParameterName -eq 'Parameter') {
            $parameterIndex = $i
            break
        }
    }
    if ($parameterIndex -lt 0) { throw 'Run Command parameters not found.' }
    $payload = & ([scriptblock]::Create($command.CommandElements[$parameterIndex + 1].Extent.Text))
    $payload.Count | Should Be 3
    $payload.UrlBase64 | Should Be $sasUrlBase64
    $payload.ArgumentsBase64 | Should Be $installArgumentsBase64
    $payload.RunId | Should Be $runId

    $stubs = @'
$script:shortcutSaved = $false
function Invoke-WebRequest {
    param($Uri, $OutFile, [switch]$UseBasicParsing)
    $script:capturedUrl = $Uri
    Copy-Item -LiteralPath '__ARCHIVE__' -Destination $OutFile
}
function Get-Process {
    param($Name, $ErrorAction)
}
function Start-Process {
    param($FilePath, $ArgumentList, $WorkingDirectory, [switch]$Wait, [switch]$PassThru)
    $script:capturedInstaller = $FilePath
    $script:capturedArguments = $ArgumentList
    $script:capturedWorkingDirectory = $WorkingDirectory
    $process = [pscustomobject]@{ ExitCode = __EXITCODE__; Handle = 1; Id = 1 }
    Add-Member -InputObject $process -MemberType ScriptMethod -Name WaitForExit -Value { param($Milliseconds) $true }
    $process
}
function Get-ChildItem {
    param($Path, $Filter, [switch]$Recurse, $ErrorAction)
    [pscustomobject]@{
        FullName = 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE\SSMS.exe'
        DirectoryName = 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE'
        LastWriteTime = Get-Date
        VersionInfo = [pscustomobject]@{ ProductVersion = 'private-test' }
    }
}
function New-Object {
    param($ComObject)
    if ($ComObject -ne 'WScript.Shell') { throw "Unexpected COM object: $ComObject" }
    $shell = [pscustomobject]@{}
    Add-Member -InputObject $shell -MemberType ScriptMethod -Name CreateShortcut -Value {
        param($Path)
        $shortcut = [pscustomobject]@{ TargetPath = ''; WorkingDirectory = ''; IconLocation = '' }
        Add-Member -InputObject $shortcut -MemberType ScriptMethod -Name Save -Value {
            $script:shortcutSaved = $true
        }
        return $shortcut
    }
    return $shell
}
'@
    $stubs = $stubs.Replace('__ARCHIVE__', $Archive.Replace("'", "''")).Replace('__EXITCODE__', [string]$InstallerExitCode)
    $fixture = $remoteScript.Replace('try {', "$stubs`r`ntry {").Replace("'C:\Install'", "'$($vmPath.Replace("'", "''"))'")
    $fixture += @"

[pscustomobject]@{
    Url = `$script:capturedUrl
    Arguments = `$script:capturedArguments
    Installer = `$script:capturedInstaller
    WorkingDirectory = `$script:capturedWorkingDirectory
    ShortcutSaved = `$script:shortcutSaved
    ArchivePath = `$archivePath
    LayoutDir = `$layoutDir
} | ConvertTo-Json | Set-Content -LiteralPath '$($capturePath.Replace("'", "''"))' -Encoding UTF8
"@
    Set-Content -LiteralPath $fixturePath -Value $fixture -Encoding UTF8
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $commandLine = "`"$powershell`" -NoProfile -NonInteractive -File `"$fixturePath`" -UrlBase64 $($payload.UrlBase64) -ArgumentsBase64 $($payload.ArgumentsBase64) -RunId $($payload.RunId)"
    $output = & $env:ComSpec /d /s /c "`"$commandLine`"" 2>&1
    $LASTEXITCODE | Should Be 0
    return [pscustomobject]@{
        Output = $output -join "`n"
        Captured = Get-Content -LiteralPath $capturePath -Raw | ConvertFrom-Json
        ExpectedUrl = $sasUrl
        RunId = $payload.RunId
        ResultText = (@(Get-ChildItem -LiteralPath $vmPath -Filter 'result-*.txt' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join '').Trim()
        LogText = (@(Get-ChildItem -LiteralPath $vmPath -Filter 'ssms-*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join '')
    }
}

function Invoke-TestPoll {
    param([string]$Result, [string]$Log, [string]$TaskState)
    $dir = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
    New-Item -Path $dir -ItemType Directory | Out-Null
    if ($Log) { Set-Content -LiteralPath (Join-Path $dir 'ssms-run1.log') -Value $Log }
    if ($Result) { Set-Content -LiteralPath (Join-Path $dir 'result-run1.txt') -Value $Result }
    . ([scriptblock]::Create((Get-TestAssignment 'pollScript').Extent.Text))
    $stub = if ($TaskState) {
        "function Get-ScheduledTask { param(`$TaskName, `$ErrorAction) [pscustomobject]@{ State = '$TaskState' } }"
    }
    else {
        'function Get-ScheduledTask { param($TaskName, $ErrorAction) }'
    }
    $script = $pollScript.Replace("`$dir = 'C:\Install'", "`$dir = '$($dir.Replace("'", "''"))'`r`n$stub")
    return (@(& ([scriptblock]::Create($script)) -RunId 'run1') -join "`n")
}

function Invoke-TestRollout {
    param([switch]$WhatIf, [switch]$KeepBlob, [switch]$FailSas)
    $fixtureDir = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
    New-Item -Path $fixtureDir -ItemType Directory | Out-Null
    $fixturePath = Join-Path $fixtureDir 'rollout.ps1'
    $capturePath = Join-Path $fixtureDir 'rollout.json'
    $stubs = @'
$script:uploads = @()
$script:deletedBlobs = @()
$script:commands = @()
function Import-Module { param($Name, $ErrorAction) }
function Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'mock-sub' } } }
function Set-AzContext { param($SubscriptionId) }
function Get-AzStorageAccount {
    param($ResourceGroupName)
    [pscustomobject]@{ StorageAccountName = 'mockstorage'; ResourceGroupName = $ResourceGroupName }
}
function Get-AzVM {
    param([switch]$Status)
    [pscustomobject]@{
        Name = 'VM-test'
        ResourceGroupName = 'rg-test'
        PowerState = 'VM running'
        StorageProfile = [pscustomobject]@{ OsDisk = [pscustomobject]@{ OsType = 'Windows' } }
    }
}
function Get-AzStorageAccountKey {
    param($ResourceGroupName, $Name)
    [pscustomobject]@{ Value = 'mock-value' }
}
function New-AzStorageContext { param($StorageAccountName, $StorageAccountKey) 'mock-context' }
function Get-AzStorageContainer { param($Name, $Context, $ErrorAction) 'mock-container' }
function Set-AzStorageBlobContent {
    param($File, $Container, $Blob, $Context, [switch]$Force)
    $copy = Join-Path '__FIXTURE__' "upload-$($script:uploads.Count).zip"
    Copy-Item -LiteralPath $File -Destination $copy
    $script:uploads += [pscustomobject]@{ Source = $File; Copy = $copy; Blob = $Blob }
}
function New-AzStorageBlobSASToken {
    param($Container, $Blob, $Context, $Permission, $Protocol, $ExpiryTime, [switch]$FullUri)
    if (__FAILSAS__) { throw 'SAS failure for test' }
    'https://example.blob.core.windows.net/installers/layout.zip?sv=test&sp=r&sig=test'
}
function Invoke-AzVMRunCommand {
    param($ResourceGroupName, $VMName, $CommandId, $ScriptString, $Parameter, [switch]$AsJob)
    $kind = if ($ScriptString -match 'Register-ScheduledTask') { 'launch' } else { 'poll' }
    $script:commands += [pscustomobject]@{ VM = $VMName; Kind = $kind; Parameter = $Parameter }
    [pscustomobject]@{ State = 'Completed'; Kind = $kind }
}
function Wait-Job { param($Job, [switch]$Any, $Timeout) $Job }
function Receive-Job {
    param($Job, $ErrorAction)
    $message = if ($Job.Kind -eq 'launch') { 'SSMS_INSTALL_STARTED;RunId=test' } else { "SSMS_POLL=DONE`nSSMS_INSTALL_RESULT=OK;RebootPending=False" }
    [pscustomobject]@{ Value = @([pscustomobject]@{ Message = $message }) }
}
function Remove-AzStorageBlob {
    param($Container, $Blob, $Context, [switch]$Force, $ErrorAction)
    $script:deletedBlobs += $Blob
}
'@
    $stubs = $stubs.Replace('__FIXTURE__', $fixtureDir.Replace("'", "''")).Replace('__FAILSAS__', "`$$([bool]$FailSas)")
    $body = $ast.Extent.Text.Substring($ast.ParamBlock.Extent.EndOffset)
    $fixture = "[CmdletBinding(SupportsShouldProcess)]`r`n$($ast.ParamBlock.Extent.Text)`r`n$stubs`r`ntry {`r`n$body`r`n}"
    $fixture += @"

catch {
    `$script:rolloutError = `$_.Exception.Message
}
finally {
    [pscustomobject]@{
        Uploads = @(`$script:uploads)
        DeletedBlobs = @(`$script:deletedBlobs)
        Commands = @(`$script:commands)
        ArchivePath = `$layoutArchivePath
        Error = `$script:rolloutError
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath '$($capturePath.Replace("'", "''"))' -Encoding UTF8 -WhatIf:`$false
}
"@
    Set-Content -LiteralPath $fixturePath -Value $fixture -Encoding UTF8
    $directory = New-TestLayout
    $command = "& '$($fixturePath.Replace("'", "''"))' -LayoutPath '$($directory.Replace("'", "''"))' -SubscriptionId @('mock-one', 'mock-two') -WhatIf:`$$([bool]$WhatIf) -KeepBlob:`$$([bool]$KeepBlob)"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $output = & $powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $encoded 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($output -join "`n") }
    return Get-Content -LiteralPath $capturePath -Raw | ConvertFrom-Json
}

Describe 'Private SSMS offline layout rollout' {
    It 'has valid PowerShell syntax' {
        @($parseErrors).Count | Should Be 0
    }

    It 'accepts a complete layout directory before loading Azure modules' {
        $validation = [scriptblock]::Create($ast.Extent.Text.Substring(0, (Get-TestAssignment 'remoteScript').Extent.StartOffset))
        $directory = New-TestLayout
        { & $validation -LayoutPath $directory } | Should Not Throw
        { & $validation -LayoutPath (Join-Path $directory 'vs_SSMS.exe') } | Should Throw
    }

    It 'rejects a layout missing <File>' -TestCases @(
        @{ File = 'vs_SSMS.exe' }
        @{ File = 'vs_installer.opc' }
        @{ File = 'Layout.json' }
        @{ File = 'Catalog.json' }
        @{ File = 'ChannelManifest.json' }
    ) {
        param($File)
        $validation = [scriptblock]::Create($ast.Extent.Text.Substring(0, (Get-TestAssignment 'remoteScript').Extent.StartOffset))
        $directory = New-TestLayout
        Remove-Item -LiteralPath (Join-Path $directory $File)
        { & $validation -LayoutPath $directory } | Should Throw "missing '$File'"
    }

    It 'archives the layout contents at the ZIP root including nested and hidden packages' {
        $directory = New-TestLayout
        $archive = New-TestLayoutArchive $directory
        $extracted = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        [IO.Compression.ZipFile]::ExtractToDirectory($archive, $extracted)
        foreach ($file in 'vs_setup.exe', 'vs_SSMS.exe', 'vs_installer.opc', 'Layout.json', 'Catalog.json', 'ChannelManifest.json', 'Packages\Component\payload.bin', 'hidden.bin') {
            $expected = [IO.File]::ReadAllBytes((Join-Path $directory $file))
            $actual = [IO.File]::ReadAllBytes((Join-Path $extracted $file))
            [Convert]::ToBase64String($actual) | Should Be ([Convert]::ToBase64String($expected))
        }
    }

    It 'preserves SAS and quoted arguments through cmd.exe without adding installer or manifest overrides' {
        $directory = New-TestLayout
        $archive = New-TestLayoutArchive $directory
        $arguments = '--quiet --wait --installPath "C:\SSMS Private" --test "A&B|C<D>E"'
        $result = Invoke-TestRemoteLayout -Archive $archive -InstallArguments $arguments
        $captured = $result.Captured
        $captured.Url | Should Be $result.ExpectedUrl
        $expectedArguments = "$arguments --noWeb"
        $captured.Arguments | Should Be $expectedArguments
        $captured.Arguments | Should Not Match '--noUpdateInstaller'
        $captured.WorkingDirectory | Should Be $captured.LayoutDir
        $captured.Installer | Should Be (Join-Path $captured.LayoutDir 'vs_SSMS.exe')
        (Test-Path -LiteralPath $captured.Installer) | Should Be $true
        (Test-Path -LiteralPath $captured.ArchivePath) | Should Be $false
    }

    It 'uses the exact manually verified installer arguments by default' {
        $defaultArguments = ($ast.ParamBlock.Parameters |
            Where-Object { $_.Name.VariablePath.UserPath -eq 'InstallArguments' }).DefaultValue.SafeGetValue()
        $result = Invoke-TestRemoteLayout -Archive (New-TestLayoutArchive (New-TestLayout)) -InstallArguments $defaultArguments
        $result.Captured.Arguments | Should Be '--add Microsoft.SqlServer.Workload.SSMS.AI --add Microsoft.SqlServer.Workload.SSMS.HybridAndMigration --includeRecommended --passive --norestart --wait --noWeb'
        $result.Captured.WorkingDirectory | Should Be $result.Captured.LayoutDir
        $result.Captured.Installer | Should Be (Join-Path $result.Captured.LayoutDir 'vs_SSMS.exe')
    }

    It 'keeps the layout and updates the shortcut on installer exit <Code>' -TestCases @(
        @{ Code = 0; Reboot = 'False' }
        @{ Code = 3010; Reboot = 'True' }
    ) {
        param($Code, $Reboot)
        $result = Invoke-TestRemoteLayout -Archive (New-TestLayoutArchive (New-TestLayout)) -InstallerExitCode $Code
        $result.Output | Should Match "SSMS_INSTALL_RESULT=OK;RebootPending=$Reboot"
        $result.Output | Should Not Match 'SSMS_INSTALL_RESULT=FAILED'
        $result.Captured.ShortcutSaved | Should Be $true
        (Test-Path -LiteralPath $result.Captured.LayoutDir -PathType Container) | Should Be $true
        (Test-Path -LiteralPath $result.Captured.ArchivePath) | Should Be $false
        $result.ResultText | Should Be "SSMS_INSTALL_RESULT=OK;RebootPending=$Reboot"
        $result.LogText | Should Match 'Desktop shortcut updated'
        $result.Captured.LayoutDir | Should Match "SSMSLayout-$($result.RunId)$"
    }

    It 'reports installer failure <Code> without changing the shortcut and removes only the downloaded ZIP' -TestCases @(
        @{ Code = 1603 }
        @{ Code = 5003 }
    ) {
        param($Code)
        $result = Invoke-TestRemoteLayout -Archive (New-TestLayoutArchive (New-TestLayout)) -InstallerExitCode $Code
        $result.Output | Should Match "failed with exit code $Code"
        $result.Output | Should Match 'SSMS_INSTALL_RESULT=FAILED'
        $result.Output | Should Match 'Setup logs \(SYSTEM\):'
        $result.Output | Should Not Match 'SSMS_INSTALL_RESULT=OK'
        $result.ResultText | Should Be 'SSMS_INSTALL_RESULT=FAILED'
        $result.LogText | Should Match "failed with exit code $Code"
        $result.Captured.ShortcutSaved | Should Be $false
        (Test-Path -LiteralPath $result.Captured.Installer) | Should Be $true
        (Test-Path -LiteralPath $result.Captured.ArchivePath) | Should Be $false
    }

    It 'does not launch setup when the extracted layout is incomplete' {
        $directory = New-TestLayout
        Remove-Item -LiteralPath (Join-Path $directory 'vs_installer.opc')
        $result = Invoke-TestRemoteLayout -Archive (New-TestLayoutArchive $directory)
        $result.Output | Should Match "missing 'vs_installer.opc'"
        $result.Output | Should Match 'SSMS_INSTALL_RESULT=FAILED'
        $result.Captured.Installer | Should BeNullOrEmpty
        $result.Captured.ShortcutSaved | Should Be $false
        (Test-Path -LiteralPath $result.Captured.ArchivePath) | Should Be $false
    }

    It 'reports poll state <State> without waiting for the installer' -TestCases @(
        @{ State = 'DONE'; Result = 'SSMS_INSTALL_RESULT=OK;RebootPending=False'; Log = 'finished'; Task = ''; Expect = 'SSMS_INSTALL_RESULT=OK' }
        @{ State = 'RUNNING'; Result = ''; Log = "first`nsecond"; Task = 'Running'; Expect = 'second' }
        @{ State = 'LOST'; Result = ''; Log = 'started'; Task = ''; Expect = 'started' }
    ) {
        param($State, $Result, $Log, $Task, $Expect)
        $text = Invoke-TestPoll -Result $Result -Log $Log -TaskState $Task
        $text | Should Match "SSMS_POLL=$State"
        $text | Should Match $Expect
    }

    It 'has valid launcher, poll and worker scripts with the worker embedded in the launcher script text' {
        foreach ($name in 'remoteScript', 'launcherScript', 'pollScript') {
            . ([scriptblock]::Create((Get-TestAssignment $name).Extent.Text))
        }
        { [scriptblock]::Create($remoteScript) } | Should Not Throw
        { [scriptblock]::Create($pollScript) } | Should Not Throw
        $launcher = $launcherScript.Replace('__WORKER_BASE64__', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($remoteScript)))
        { [scriptblock]::Create($launcher) } | Should Not Throw
        $launcherScript | Should Match '__WORKER_BASE64__'
        $launcherScript | Should Match "New-ScheduledTaskPrincipal -UserId 'SYSTEM'"
    }

    It 'reuses one temporary ZIP across subscriptions and removes it and the uploaded blobs' {
        $result = Invoke-TestRollout
        $result.Error | Should BeNullOrEmpty
        $result.Uploads.Count | Should Be 2
        $result.Uploads[0].Source | Should Be $result.Uploads[1].Source
        $result.Uploads[0].Blob | Should Match '\.zip$'
        $result.DeletedBlobs.Count | Should Be 2
        @($result.Commands | Where-Object Kind -eq 'launch').Count | Should Be 2
        @($result.Commands | Where-Object Kind -eq 'poll').Count | Should Be 2
        $launch = @($result.Commands | Where-Object Kind -eq 'launch')[0]
        $poll = @($result.Commands | Where-Object Kind -eq 'poll')[0]
        $launch.Parameter.RunId | Should Match '^[0-9a-f]{32}$'
        $poll.Parameter.RunId | Should Be $launch.Parameter.RunId
        @($launch.Parameter.PSObject.Properties).Count | Should Be 3
        (@($launch.Parameter.PSObject.Properties | ForEach-Object { $_.Value.Length }) | Measure-Object -Sum).Sum | Should BeLessThan 3000
        (Test-Path -LiteralPath $result.ArchivePath) | Should Be $false
        $zip = [IO.Compression.ZipFile]::OpenRead($result.Uploads[0].Copy)
        try {
            @($zip.Entries | Where-Object FullName -eq 'vs_SSMS.exe').Count | Should Be 1
        }
        finally {
            $zip.Dispose()
        }
    }

    It 'does not create an archive, upload or start installations with WhatIf' {
        $result = Invoke-TestRollout -WhatIf
        $result.Error | Should BeNullOrEmpty
        $result.Uploads.Count | Should Be 0
        $result.Commands.Count | Should Be 0
        $result.DeletedBlobs.Count | Should Be 0
        (Test-Path -LiteralPath $result.ArchivePath) | Should Be $false
    }

    It 'keeps uploaded blobs with KeepBlob but still removes the local temporary ZIP' {
        $result = Invoke-TestRollout -KeepBlob
        $result.Error | Should BeNullOrEmpty
        $result.Uploads.Count | Should Be 2
        $result.DeletedBlobs.Count | Should Be 0
        (Test-Path -LiteralPath $result.ArchivePath) | Should Be $false
    }

    It 'cleans up the uploaded blob and temporary ZIP if SAS generation fails' {
        $result = Invoke-TestRollout -FailSas
        $result.Error | Should Be 'SAS failure for test'
        $result.Uploads.Count | Should Be 1
        $result.DeletedBlobs.Count | Should Be 1
        $result.Commands.Count | Should Be 0
        (Test-Path -LiteralPath $result.ArchivePath) | Should Be $false
    }
}
