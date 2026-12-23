<#
.SYNOPSIS
One-time rollout of a private SSMS offline layout to all lab team VMs.
.DESCRIPTION
NOT part of the lab deployment (not referenced by any bicep/CSE). Steps per subscription:
  1. Package the complete offline layout as a ZIP and upload it to the shared storage account (private container).
  2. Create a short-lived read-only SAS URL for the ZIP.
  3. Run a launcher on each team VM via Azure Run Command (no network path from here to the VM needed).
     It starts a SYSTEM scheduled task and returns within seconds. The task downloads and extracts the layout
     over the storage private endpoint, installs it with --passive --noWeb, and re-points the
     "SSMS 22" desktop shortcut to the freshly installed SSMS.exe. Progress goes to C:\Install\ssms-<RunId>.log
     and the final marker to C:\Install\result-<RunId>.txt on the VM. This script polls with short Run Commands,
     because a single Run Command that blocks for 15+ minutes did not report back reliably.
     URL and installer arguments are Base64-encoded for transport so Windows command-line
     parsing cannot split SAS query parameters or alter quoted installer arguments.
     Run the layout bootstrapper from the extracted directory without overriding its installer or manifests.
     Wait for the bootstrapper process itself (not its descendants) and report a timeout instead of hanging.
     Keep the extracted layout on each VM for subsequent repairs and modifications.
  4. Remove the temporary ZIPs. Remove the uploaded blob unless -KeepBlob.
The layout must contain vs_SSMS.exe, vs_installer.opc, Layout.json, Catalog.json and ChannelManifest.json
at its root, plus all packages required by InstallArguments (including recommended components).
Offline-installation certificates and prerequisites must already be installed on the VMs.
Requires Az.Accounts, Az.Compute, Az.Storage, Az.Resources and permissions to list storage keys
(or Storage Blob Data Contributor) and to run commands on the VMs (e.g. Owner/Contributor).
.PARAMETER LayoutPath
Local directory containing the complete private SSMS offline layout, not just the bootstrapper EXE.
.PARAMETER LayoutZipUrl
Alternative to -LayoutPath for slow connections: HTTPS URL of an already packaged layout ZIP.
The storage account copies it server-side, so nothing is uploaded from this machine.
The ZIP must contain the layout files at its root (not inside a subfolder) and the URL must be
directly downloadable without sign-in, e.g. an Azure blob SAS URL with read permission.
Sharing links that open a web page (OneDrive/SharePoint/Seismic viewers) are not supported.
.PARAMETER SubscriptionId
One or more subscriptions to process. Default: the current Az context subscription.
.PARAMETER SharedResourceGroupName
Shared resource group holding the storage account.
.PARAMETER VmName
Optional name filter (wildcards allowed) for the team VMs. Default: VM-*
.PARAMETER InstallArguments
Arguments for the installer. Defaults match the manually verified private-layout command:
the AI and HybridAndMigration workloads, --includeRecommended --passive --norestart --wait.
The script additionally supplies --noWeb. No installer-package or manifest overrides are added.
Run Command executes as SYSTEM; the passive installer UI is not visible in the user's desktop session.
.PARAMETER TimeoutMinutes
Maximum time to wait for the installations of one subscription. Default: 120 minutes.
The installer inside the VM is limited to 75 minutes. A timeout here does not stop an installer
that is still running on a VM; its log and result file stay in C:\Install.
.PARAMETER StartStoppedVMs
Start deallocated/stopped VMs for the install and deallocate them again afterwards.
.PARAMETER KeepBlob
Retain the uploaded ZIP in Azure Storage. Temporary ZIPs are still removed; extracted VM layouts are always retained.
.EXAMPLE
.\Install-PrivateSsmsBuild.ps1 -LayoutPath C:\Temp\SSMS_Layout -SubscriptionId <id> -VmName VM-TEST* -WhatIf
.\Install-PrivateSsmsBuild.ps1 -LayoutPath C:\Temp\SSMS_Layout -SubscriptionId <id> -StartStoppedVMs
.\Install-PrivateSsmsBuild.ps1 -LayoutZipUrl 'https://<account>.blob.core.windows.net/<container>/ssms-layout.zip?<sas>' -SubscriptionId <id>
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Local')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Local')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$LayoutPath,

    [Parameter(Mandatory, ParameterSetName = 'Url')]
    [ValidatePattern('^https://')]
    [string]$LayoutZipUrl,

    [string[]]$SubscriptionId,

    [string]$SharedResourceGroupName = 'rg-sqlhack-shared',

    [string]$VmName = 'VM-*',

    [string]$InstallArguments = '--add Microsoft.SqlServer.Workload.SSMS.AI --add Microsoft.SqlServer.Workload.SSMS.HybridAndMigration --includeRecommended --passive --norestart --wait',

    [string]$ContainerName = 'installers',

    [int]$ThrottleLimit = 10,

    [ValidateRange(1, 1440)]
    [int]$TimeoutMinutes = 120,

    [switch]$StartStoppedVMs,

    [switch]$KeepBlob
)

$ErrorActionPreference = 'Stop'

if ($PSCmdlet.ParameterSetName -eq 'Local') {
    $LayoutPath = (Resolve-Path -LiteralPath $LayoutPath).ProviderPath
    foreach ($file in 'vs_SSMS.exe', 'vs_installer.opc', 'Layout.json', 'Catalog.json', 'ChannelManifest.json') {
        if (-not (Test-Path -LiteralPath (Join-Path $LayoutPath $file) -PathType Leaf)) {
            throw "Offline layout '$LayoutPath' is missing '$file'. Supply the complete layout directory."
        }
    }
}

# Worker: runs inside the VM as SYSTEM in a scheduled task started by the launcher below.
# Output goes to C:\Install\ssms-<RunId>.log; the final marker goes to C:\Install\result-<RunId>.txt.
$remoteScript = @'
param(
    [Parameter(Mandatory)][string]$UrlBase64,
    [Parameter(Mandatory)][string]$ArgumentsBase64,
    [string]$RunId = [Guid]::NewGuid().ToString('N')
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$archivePath = $null
$dir = 'C:\Install'
$layoutId = $RunId
$script:logPath = $null
function Write-Step {
    param([string]$Message)
    Write-Output $Message
    if ($script:logPath) { Add-Content -LiteralPath $script:logPath -Value "$(Get-Date -Format s) $Message" }
}
$installTimeoutMinutes = 75
try {
    $Url = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($UrlBase64))
    $Arguments = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ArgumentsBase64))
    New-Item -Path $dir -ItemType Directory -Force | Out-Null
    $script:logPath = Join-Path $dir "ssms-$layoutId.log"
    $archivePath = Join-Path $dir "$layoutId.zip"
    $layoutDir = Join-Path $dir "SSMSLayout-$layoutId"

    Write-Step 'Downloading private SSMS offline layout.'
    Invoke-WebRequest -Uri $Url -OutFile $archivePath -UseBasicParsing

    Write-Step "Extracting offline layout to '$layoutDir'. Keep this directory for repairs."
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $layoutDir)
    $installer = Join-Path $layoutDir 'vs_SSMS.exe'
    foreach ($file in 'vs_SSMS.exe', 'vs_installer.opc', 'Layout.json', 'Catalog.json', 'ChannelManifest.json') {
        if (-not (Test-Path -LiteralPath (Join-Path $layoutDir $file) -PathType Leaf)) {
            throw "Extracted offline layout is missing '$file'."
        }
    }
    $Arguments = "$Arguments --noWeb"

    Get-Process -Name 'ssms' -ErrorAction SilentlyContinue | ForEach-Object {
        Stop-Process -Id $_.Id -Force
    }

    Write-Step "Installing private SSMS build (timeout $installTimeoutMinutes minutes)."
    # Start-Process -Wait also waits for lingering child processes of the Visual Studio installer.
    $p = Start-Process -FilePath $installer -ArgumentList $Arguments -WorkingDirectory $layoutDir -PassThru
    $null = $p.Handle
    $started = Get-Date
    while (-not $p.WaitForExit(60000)) {
        $elapsed = [int]((Get-Date) - $started).TotalMinutes
        Write-Step "Installer running for $elapsed minutes (PID $($p.Id))."
        if ($elapsed -ge $installTimeoutMinutes) {
            throw "SSMS installer did not finish within $installTimeoutMinutes minutes (PID $($p.Id) still running)."
        }
    }
    Write-Step "Installer exit code: $($p.ExitCode)"
    if ($p.ExitCode -notin 0, 3010) { throw "SSMS installation failed with exit code $($p.ExitCode)." }

    # The most recently written SSMS.exe is the one just installed/updated.
    $root = Join-Path $env:ProgramFiles 'Microsoft SQL Server Management Studio 22'
    $ssms = Get-ChildItem -Path $root -Filter 'SSMS.exe' -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -like '*\Common7\IDE\SSMS.exe' } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $ssms) { throw "SSMS.exe not found below '$root'." }
    Write-Step "SSMS.exe: $($ssms.FullName) ($($ssms.VersionInfo.ProductVersion))"

    $link = (New-Object -ComObject WScript.Shell).CreateShortcut("$env:Public\Desktop\SSMS 22.lnk")
    $link.TargetPath = $ssms.FullName
    $link.WorkingDirectory = $ssms.DirectoryName
    $link.IconLocation = "$($ssms.FullName),0"
    $link.Save()
    Write-Step 'Desktop shortcut updated.'

    $finalResult = "SSMS_INSTALL_RESULT=OK;RebootPending=$($p.ExitCode -eq 3010)"
    Write-Step $finalResult
}
catch {
    Write-Step "ERROR: $($_.Exception.Message)"
    Write-Step "Setup logs (SYSTEM): $env:windir\SystemTemp\dd_*.log and $env:TEMP\dd_*.log"
    # Result output is limited to a few KB: keep the excerpt short.
    $logs = @(Get-ChildItem -Path "$env:windir\SystemTemp\dd_*.log", "$env:TEMP\dd_*.log" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    $short = { param($line) $l = $line.Trim(); if ($l.Length -gt 220) { $l.Substring(0, 220) } else { $l } }
    $boot = $logs | Where-Object { $_.Name -like 'dd_bootstrapper_*' } | Select-Object -First 1
    if ($boot) {
        Write-Step "--- tail $($boot.FullName)"
        Get-Content -LiteralPath $boot.FullName -Tail 12 | ForEach-Object { Write-Step (& $short $_) }
    }
    $errLog = $logs | Where-Object { $_.Name -like 'dd_setup_*_errors.log' -and $_.Length -gt 0 } | Select-Object -First 1
    if ($errLog) {
        Write-Step "--- $($errLog.FullName)"
        Get-Content -LiteralPath $errLog.FullName | Where-Object { $_ -match "^Package |Details|ReturnCode" } |
            Select-Object -First 10 | ForEach-Object { Write-Step (& $short $_) }
    }
    $finalResult = 'SSMS_INSTALL_RESULT=FAILED'
    Write-Step $finalResult
}
finally {
    if ($archivePath -and (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
        Remove-Item -LiteralPath $archivePath -Force
    }
    # Written last: the host polls for this file, because a long Run Command may not report back.
    if (Test-Path -LiteralPath $dir -PathType Container) {
        Set-Content -LiteralPath (Join-Path $dir "result-$layoutId.txt") -Value $finalResult
    }
    Unregister-ScheduledTask -TaskName "SSMS-PrivateInstall-$layoutId" -Confirm:$false -ErrorAction SilentlyContinue
}
'@

# Launcher: returns within seconds. Starts the worker as a SYSTEM scheduled task so that no long-running
# Run Command and no Run Command output pipe are tied to the installation.
$launcherScript = @'
param(
    [Parameter(Mandatory)][string]$UrlBase64,
    [Parameter(Mandatory)][string]$ArgumentsBase64,
    [Parameter(Mandatory)][string]$RunId
)
$ErrorActionPreference = 'Stop'
# Embedded in the script text: Run Command parameters are limited by the Windows command line length.
$WorkerBase64 = '__WORKER_BASE64__'
$dir = 'C:\Install'
New-Item -Path $dir -ItemType Directory -Force | Out-Null
$workerPath = Join-Path $dir "ssms-worker-$RunId.ps1"
$workerText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($WorkerBase64))
[IO.File]::WriteAllText($workerPath, $workerText, (New-Object Text.UTF8Encoding($true)))
$taskName = "SSMS-PrivateInstall-$RunId"
$taskArguments = "-NoProfile -ExecutionPolicy Bypass -File `"$workerPath`" -UrlBase64 $UrlBase64 -ArgumentsBase64 $ArgumentsBase64 -RunId $RunId"
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArguments
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 3) -StartWhenAvailable
Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Write-Output "SSMS_INSTALL_STARTED;RunId=$RunId"
'@

# Poller: short Run Command that reports the state of the worker without waiting for it.
$pollScript = @'
param([Parameter(Mandatory)][string]$RunId)
$dir = 'C:\Install'
$result = Join-Path $dir "result-$RunId.txt"
$log = Join-Path $dir "ssms-$RunId.log"
$text = if (Test-Path -LiteralPath $log -PathType Leaf) { Get-Content -LiteralPath $log -Raw } else { '' }
if (Test-Path -LiteralPath $result -PathType Leaf) {
    if ($text.Length -gt 3000) { $text = $text.Substring($text.Length - 3000) }
    Write-Output 'SSMS_POLL=DONE'
    Write-Output $text
    Write-Output (Get-Content -LiteralPath $result -Raw)
    return
}
$task = Get-ScheduledTask -TaskName "SSMS-PrivateInstall-$RunId" -ErrorAction SilentlyContinue
if (-not $task -or $task.State -notin 'Running', 'Queued') {
    Write-Output 'SSMS_POLL=LOST'
    if ($text.Length -gt 3000) { $text = $text.Substring($text.Length - 3000) }
    Write-Output $text
    return
}
Write-Output 'SSMS_POLL=RUNNING'
Write-Output ((($text -split "`r?`n") | Where-Object { $_ } | Select-Object -Last 1))
'@

foreach ($m in 'Az.Accounts', 'Az.Compute', 'Az.Storage', 'Az.Resources') {
    Import-Module $m -ErrorAction Stop
}

if (-not (Get-AzContext)) { Connect-AzAccount | Out-Null }
if (-not $SubscriptionId) { $SubscriptionId = @((Get-AzContext).Subscription.Id) }

$blobName = "ssms-layout-$([Guid]::NewGuid().ToString('N')).zip"
$layoutArchivePath = Join-Path ([IO.Path]::GetTempPath()) $blobName
$summary = [System.Collections.Generic.List[object]]::new()
$pollIntervalSeconds = 60

try {
    foreach ($sub in $SubscriptionId) {
        Write-Host "=== Subscription $sub ===" -ForegroundColor Cyan
        Set-AzContext -SubscriptionId $sub | Out-Null

        $storage = @(Get-AzStorageAccount -ResourceGroupName $SharedResourceGroupName)
        if ($storage.Count -ne 1) {
            throw "Expected exactly one storage account in '$SharedResourceGroupName' of subscription $sub, found $($storage.Count)."
        }
        $storage = $storage[0]

        $vms = @(Get-AzVM -Status | Where-Object {
                $_.ResourceGroupName -ne $SharedResourceGroupName -and
                $_.StorageProfile.OsDisk.OsType -eq 'Windows' -and
                $_.Name -like $VmName
            })
        if ($vms.Count -eq 0) {
            Write-Warning "No matching team VMs in subscription $sub."
            continue
        }
        Write-Host "Target VMs ($($vms.Count)): $($vms.Name -join ', ')"

        # Account key preferred (shared key access is enabled on this account); fall back to Entra ID (user delegation SAS).
        $ctx = $null
        try {
            $key = (Get-AzStorageAccountKey -ResourceGroupName $storage.ResourceGroupName -Name $storage.StorageAccountName)[0].Value
            $ctx = New-AzStorageContext -StorageAccountName $storage.StorageAccountName -StorageAccountKey $key
        }
        catch {
            Write-Warning "Could not read storage account key ($($_.Exception.Message)); using Entra ID authentication."
            $ctx = New-AzStorageContext -StorageAccountName $storage.StorageAccountName -UseConnectedAccount
        }

        if (-not $PSCmdlet.ShouldProcess("$($storage.StorageAccountName)/$ContainerName/$blobName", 'Upload and install offline layout')) { continue }

        if ($PSCmdlet.ParameterSetName -eq 'Local' -and -not (Test-Path -LiteralPath $layoutArchivePath -PathType Leaf)) {
            Write-Host "Packaging offline layout '$LayoutPath'..."
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::CreateFromDirectory(
                $LayoutPath, $layoutArchivePath, [IO.Compression.CompressionLevel]::Fastest, $false)
        }

        if (-not (Get-AzStorageContainer -Name $ContainerName -Context $ctx -ErrorAction SilentlyContinue)) {
            New-AzStorageContainer -Name $ContainerName -Context $ctx -Permission Off | Out-Null
        }
        $startedByUs = [System.Collections.Generic.List[object]]::new()
        $timedOut = [System.Collections.Generic.List[string]]::new()
        $jobs = @{}
        $blobUploaded = $false
        try {
            if ($PSCmdlet.ParameterSetName -eq 'Url') {
                # Server-side copy: the data never passes through this machine's internet connection.
                Write-Host 'Copying layout ZIP into storage from -LayoutZipUrl (server-side)...'
                $blobUploaded = $true
                $copyState = Start-AzStorageBlobCopy -AbsoluteUri $LayoutZipUrl -DestContainer $ContainerName `
                    -DestBlob $blobName -DestContext $ctx -Force | Get-AzStorageBlobCopyState -WaitForComplete
                if ($copyState.Status -ne 'Success') {
                    throw "Copy from -LayoutZipUrl failed with status '$($copyState.Status)'. The URL must be directly downloadable without sign-in (e.g. an Azure blob SAS URL)."
                }
            }
            else {
                Set-AzStorageBlobContent -File $layoutArchivePath -Container $ContainerName -Blob $blobName -Context $ctx -Force | Out-Null
                $blobUploaded = $true
            }
            $sasUrl = New-AzStorageBlobSASToken -Container $ContainerName -Blob $blobName -Context $ctx `
                -Permission r -Protocol HttpsOnly -ExpiryTime (Get-Date).AddHours(8) -FullUri
            # Run Command passes parameters through cmd.exe on Windows; do not send raw SAS ampersands.
            $sasUrlBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sasUrl))
            $installArgumentsBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($InstallArguments))
            $workerBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($remoteScript))
            $launcher = $launcherScript.Replace('__WORKER_BASE64__', $workerBase64)
            $runId = [Guid]::NewGuid().ToString('N')
            Write-Host "Uploaded to $($storage.StorageAccountName)/$ContainerName/$blobName"

            foreach ($vm in $vms) {
                if ($vm.PowerState -ne 'VM running') {
                    if (-not $StartStoppedVMs) {
                        Write-Warning "$($vm.Name) is '$($vm.PowerState)' - skipped (use -StartStoppedVMs)."
                        $summary.Add([pscustomobject]@{ Subscription = $sub; VM = $vm.Name; Result = "Skipped ($($vm.PowerState))" })
                        continue
                    }
                    Write-Host "Starting $($vm.Name)..."
                    Start-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name | Out-Null
                    $startedByUs.Add($vm)
                }

                # Throttle parallel Run Commands
                while (@($jobs.Keys | Where-Object { $jobs[$_].Job.State -eq 'Running' }).Count -ge $ThrottleLimit) {
                    Wait-Job -Job @($jobs.Values.Job | Where-Object State -eq 'Running') -Any | Out-Null
                }

                Write-Host "Starting install on $($vm.Name)..."
                $job = Invoke-AzVMRunCommand -ResourceGroupName $vm.ResourceGroupName -VMName $vm.Name `
                    -CommandId 'RunPowerShellScript' -ScriptString $launcher `
                    -Parameter @{ UrlBase64 = $sasUrlBase64; ArgumentsBase64 = $installArgumentsBase64; RunId = $runId } -AsJob
                $jobs[$vm.Name] = @{ Job = $job; VM = $vm }
            }

            # The launcher only starts a scheduled task on the VM and returns within seconds.
            $pending = [System.Collections.Generic.List[string]]::new()
            foreach ($name in @($jobs.Keys)) {
                $launchJob = $jobs[$name].Job
                Wait-Job -Job $launchJob -Timeout 900 | Out-Null
                $failure = $null
                if ($launchJob.State -in 'Running', 'NotStarted') {
                    $failure = 'Failed: starting the installer task timed out'
                }
                else {
                    try {
                        $res = Receive-Job -Job $launchJob -ErrorAction Stop
                        $text = ($res.Value | ForEach-Object { $_.Message }) -join "`n"
                        if ($text -match 'SSMS_INSTALL_STARTED') { $pending.Add($name) }
                        else { $failure = "Failed: installer task was not started`n$text" }
                    }
                    catch {
                        $failure = "Failed: $($_.Exception.Message)"
                    }
                }
                if ($failure) {
                    Write-Warning "$name : $failure"
                    $summary.Add([pscustomobject]@{ Subscription = $sub; VM = $name; Result = $failure })
                }
            }
            if ($pending.Count -gt 0) {
                Write-Host "Installer started on: $($pending -join ', '). Polling every $pollIntervalSeconds s (timeout $TimeoutMinutes min)."
            }

            # Poll with short Run Commands; a single Run Command that blocks for 15+ minutes did not report back reliably.
            $polls = @{}
            $pollStarted = @{}
            $nextPoll = @{}
            $lastStatus = @{}
            foreach ($name in $pending) { $nextPoll[$name] = Get-Date }
            $waitStarted = Get-Date
            $deadline = $waitStarted.AddMinutes($TimeoutMinutes)
            $nextHeartbeat = $waitStarted.AddMinutes(5)
            while ($pending.Count -gt 0 -and (Get-Date) -lt $deadline) {
                foreach ($name in $pending) {
                    if (-not $polls.ContainsKey($name) -and (Get-Date) -ge $nextPoll[$name]) {
                        $vm = $jobs[$name].VM
                        $polls[$name] = Invoke-AzVMRunCommand -ResourceGroupName $vm.ResourceGroupName -VMName $vm.Name `
                            -CommandId 'RunPowerShellScript' -ScriptString $pollScript -Parameter @{ RunId = $runId } -AsJob
                        $pollStarted[$name] = Get-Date
                    }
                }
                if ($polls.Count -gt 0) {
                    Wait-Job -Job @($polls.Values) -Any -Timeout 30 | Out-Null
                }
                else {
                    Start-Sleep -Seconds 5
                }

                foreach ($name in @($polls.Keys)) {
                    $pollJob = $polls[$name]
                    if ($pollJob.State -in 'Running', 'NotStarted') {
                        if ((Get-Date) -gt $pollStarted[$name].AddMinutes(10)) {
                            Write-Warning "$name : status query did not return within 10 minutes; retrying."
                            Stop-Job -Job $pollJob -ErrorAction SilentlyContinue
                            $polls.Remove($name)
                            $nextPoll[$name] = Get-Date
                        }
                        continue
                    }
                    $polls.Remove($name)
                    $nextPoll[$name] = (Get-Date).AddSeconds($pollIntervalSeconds)
                    try {
                        $res = Receive-Job -Job $pollJob -ErrorAction Stop
                        $text = ($res.Value | ForEach-Object { $_.Message }) -join "`n"
                    }
                    catch {
                        Write-Warning "$name : status query failed ($($_.Exception.Message)); retrying."
                        continue
                    }
                    if ($text -match 'SSMS_POLL=DONE') {
                        $pending.Remove($name) | Out-Null
                        Write-Host "--- $name ---`n$text"
                        $result = 'Failed'
                        if ($text -match 'SSMS_INSTALL_RESULT=OK') {
                            $result = if ($text -match 'RebootPending=True') { 'OK (reboot pending)' } else { 'OK' }
                        }
                        $summary.Add([pscustomobject]@{ Subscription = $sub; VM = $name; Result = $result })
                    }
                    elseif ($text -match 'SSMS_POLL=LOST') {
                        $pending.Remove($name) | Out-Null
                        Write-Host "--- $name ---`n$text"
                        $summary.Add([pscustomobject]@{ Subscription = $sub; VM = $name; Result = 'Failed: installer task ended without a result' })
                    }
                    else {
                        $lastStatus[$name] = ($text -replace '(?s)^.*?SSMS_POLL=RUNNING\s*', '').Trim()
                    }
                }

                if ($pending.Count -gt 0 -and (Get-Date) -ge $nextHeartbeat) {
                    $minutes = [int]((Get-Date) - $waitStarted).TotalMinutes
                    Write-Host "Still installing after $minutes min:"
                    foreach ($name in $pending) { Write-Host "  $name : $($lastStatus[$name])" }
                    $nextHeartbeat = (Get-Date).AddMinutes(5)
                }
            }
            foreach ($pollJob in @($polls.Values)) { Stop-Job -Job $pollJob -ErrorAction SilentlyContinue }
            foreach ($name in $pending) {
                Write-Warning "$name : no result after $TimeoutMinutes minutes. Check C:\Install\ssms-$runId.log and result-$runId.txt on the VM."
                $timedOut.Add($name)
                $summary.Add([pscustomobject]@{ Subscription = $sub; VM = $name; Result = "Timeout after $TimeoutMinutes min (state unknown)" })
            }
        }
        finally {
            foreach ($vm in $startedByUs) {
                if ($timedOut.Contains($vm.Name)) {
                    Write-Warning "$($vm.Name) is not deallocated because its installation may still be running."
                    continue
                }
                Write-Host "Deallocating $($vm.Name) (was stopped before)..."
                Stop-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -Force | Out-Null
            }
            if ($blobUploaded -and -not $KeepBlob) {
                Remove-AzStorageBlob -Container $ContainerName -Blob $blobName -Context $ctx -Force -ErrorAction Stop
                Write-Host 'Offline layout blob removed.'
            }
        }
    }
}
finally {
    if (Test-Path -LiteralPath $layoutArchivePath -PathType Leaf) {
        Remove-Item -LiteralPath $layoutArchivePath -Force
    }
}

$summary | Format-Table -AutoSize
