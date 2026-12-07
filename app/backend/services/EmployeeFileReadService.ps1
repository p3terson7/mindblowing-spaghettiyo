function Test-EmployeeDataOnWindowsFixedDrive {
    param([string]$Path)

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or
        [string]::IsNullOrWhiteSpace($Path) -or $Path.StartsWith('\\')) {
        return $false
    }

    # Mapped SMB drives report Network, even though they look like C:\.
    # Keep parallel reads for the share and for any path we cannot classify.
    try {
        $root = [IO.Path]::GetPathRoot($Path)
        return ([IO.DriveInfo]::new($root).DriveType -eq [IO.DriveType]::Fixed)
    }
    catch { return $false }
}

function Get-EmployeeFileReadConcurrency {
    $configured = 0
    [int]::TryParse([string]$env:SAPHIR_EMPLOYEE_READ_CONCURRENCY, [ref]$configured) | Out-Null
    if ($configured -in @(1, 2, 4, 8)) { return $configured }
    if ($script:EmployeeFileReadPath -cne [string]$sharedFolder) {
        $script:EmployeeFileReadPath = [string]$sharedFolder
        $script:EmployeeFileReadIsWindowsLocal = Test-EmployeeDataOnWindowsFixedDrive -Path $script:EmployeeFileReadPath
    }
    # Local Windows reads do not need an extra PowerShell pool that only
    # preloads text; the original runspace still parses and normalizes it.
    if ($script:EmployeeFileReadIsWindowsLocal) { return 1 }
    # The repeated SMB experiment showed useful gains through 8 readers.
    # Operators can select 1/2/4/8; never infer an unbounded thread count.
    return 8
}

function Prefetch-EmployeeFileText {
    param([string[]]$Paths, [switch]$ParseEntries)
    $concurrency = Get-EmployeeFileReadConcurrency
    if ($concurrency -eq 1) { return }
    $cold = @($Paths | Where-Object {
        $metadata = $script:FileMetadataCache[$_].Metadata
        $text = $script:TextFileCache[$_]
        (Get-HeldResourceLockCount $_) -eq 0 -and
            ($null -eq $text -or $null -eq $metadata -or $text.LastWriteTicks -ne $metadata.LastWriteTicks -or $text.Length -ne $metadata.Length)
    })
    # Leave incremental refreshes on their existing fast path. No pool creation
    # for one changed employee or an already-populated file cache.
    if ($cold.Count -lt 8) { return }
    $pool = $null; $jobs = New-Object Collections.ArrayList
    $results = New-Object Collections.ArrayList
    try {
        $pool = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $concurrency)
        $pool.Open()
        $workerPath = Join-Path $PSScriptRoot "EmployeeFileReadWorker.ps1"
        $worker = [IO.File]::ReadAllText($workerPath)
        $backendRoot = Split-Path $PSScriptRoot -Parent
        # At most concurrency PowerShell invocations exist at a time, not one
        # pending invocation/runspace per employee. Merge in original path order.
        for ($offset = 0; $offset -lt $cold.Count; $offset += $concurrency) {
            $jobs.Clear()
            for ($index = $offset; $index -lt [Math]::Min($cold.Count, $offset + $concurrency); $index++) {
                $path = $cold[$index]; $entry = $script:FileMetadataCache[$path]
                $metadata = if ($entry -and $entry.Metadata) { $entry.Metadata.PSObject.Copy() } else { $null }
                $validated = if ($entry) { $entry.ValidatedAtUtc } else { [DateTime]::MinValue }
                $shell = [Management.Automation.PowerShell]::Create()
                $shell.RunspacePool = $pool
                [void]$shell.AddScript($worker).AddArgument($path).AddArgument([string]$sharedFolder).AddArgument($backendRoot).AddArgument($metadata).AddArgument($validated).AddArgument([int]$script:SharedDataReadRetryCount).AddArgument([int]$script:SharedDataRetryDelayMs).AddArgument([bool]$ParseEntries)
                try {
                    $handle = $shell.BeginInvoke()
                }
                catch { $shell.Dispose(); throw }
                [void]$jobs.Add([PSCustomObject]@{ shell = $shell; handle = $handle })
            }
            foreach ($job in $jobs) {
                # Keep the collection as an array, even for one result:
                # a scalar PSCustomObject has no Count in Windows PowerShell 5.1.
                $output = @($job.shell.EndInvoke($job.handle))
                # HadErrors also records handled Get-Item misses/retries; the
                # worker returns an explicit terminal failure after FileStore.
                if ($output.Count -ne 1) {
                    throw [InvalidOperationException]::new("Employee read worker returned $($output.Count) results: $(@($job.shell.Streams.Error) -join '; ')")
                }
                $result = $output[0]
                if ($null -ne $result.failure) { throw $result.failure }
                [void]$results.Add($result)
            }
            foreach ($job in $jobs) { $job.shell.Dispose() }
            $jobs.Clear()
        }
        # Publish only after the entire batch succeeded. Workers can parse
        # plain JSON; only the HTTP runspace handles projections and dependency
        # registration. Writer reads never use this preloader.
        foreach ($result in $results) {
            if ($null -eq $result.metadata) {
                Clear-CachedFileContent -Path $result.path
                if ($ParseEntries) { [void]$script:EmployeeEntryFileCache.Remove($result.path) }
                continue
            }
            $script:FileMetadataCache[$result.path] = [PSCustomObject]@{ Metadata = $result.metadata; ValidatedAtUtc = $result.validatedAtUtc }
            $script:TextFileCache[$result.path] = [PSCustomObject]@{ LastWriteTicks = $result.metadata.LastWriteTicks; Length = $result.metadata.Length; Content = $result.content }
            if ($ParseEntries) {
                $script:EmployeeEntryFileCache[$result.path] = [PSCustomObject]@{
                    LastWriteTicks = $result.metadata.LastWriteTicks
                    Length         = $result.metadata.Length
                    RawEntries     = $result.entries
                    Entries        = $null
                }
            }
        }
    }
    finally {
        foreach ($job in $jobs) {
            try { if (-not $job.handle.IsCompleted) { $job.shell.Stop() } } finally { $job.shell.Dispose() }
        }
        if ($pool) {
            $pool.Close(); $pool.Dispose()
        }
    }
}
