# Shared helpers for the build-*.ps1 scripts.
#
# This file defines FUNCTIONS ONLY - dot-sourcing it must have no side effects. Callers do:
#
#     . $PSScriptRoot\build-common.ps1
#     $buildEnv = Get-BuildEnvironment
#
# and then pass $buildEnv explicitly to whatever needs it. The older build-include.ps1 did
# its work at import time and published $msbuild into the caller's scope, which made the
# variable appear from nowhere and depend on which script happened to dot-source first.


# .NET releases that are still in support. Release builds must cover ALL of them and fail
# if any is missing locally - we don't want to silently publish a package that covers less.
# Keep up to date as releases ship and reach end-of-life. Out of support: net6.0 (Nov 2024),
# net7.0 (May 2024), net9.0 (May 2026), net8.0 (Nov 2026).
$script:ActiveDotnetReleases = @(10, 11)

# Oldest .NET Framework release we accept (4.7.2 == release key 461814).
$script:MinimumNetFrameworkRelease = 461814


function Get-PackageVersion {
<#
.SYNOPSIS
    Reads the single <Version> that all packages in this repo share.
.DESCRIPTION
    Every project inherits its version from <Version> in Directory.build.props - the
    packages are one product released together, so they version in lockstep. Scripts that
    need the version (to name a .nupkg, for instance) read it from there instead of
    hardcoding it, so bumping stays a one-line change.
#>
    [CmdletBinding()]
    param([string]$PropsPath = (Join-Path $PSScriptRoot 'Directory.build.props'))

    if (-not (Test-Path $PropsPath)) { throw "Cannot find $PropsPath to read the package version from." }
    $version = ([xml](Get-Content $PropsPath -Raw)).Project.PropertyGroup.Version |
               Where-Object { $_ } | Select-Object -First 1
    if (-not $version) { throw "No <Version> element found in $PropsPath." }
    return ([string]$version).Trim()
}


function Get-BuildEnvironment {
<#
.SYNOPSIS
    Probes the machine once and returns everything the build scripts need to know about it.
.DESCRIPTION
    Returns an object describing the installed .NET SDKs/runtimes, .NET Framework support,
    and whether a real Visual Studio MSBuild is available. Pure - makes no changes.
#>
    [CmdletBinding()]
    param()

    $sdkMajors = @()
    $runtimeMajors = @()
    $dotnetCommand = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($dotnetCommand) {
        # "10.0.116 [C:\Program Files\dotnet\sdk]" -> 10
        $sdkMajors = @(
            & dotnet --list-sdks |
            ForEach-Object { [int](($_ -split '\.')[0]) } |
            Sort-Object -Unique -Descending
        )
        # "Microsoft.NETCore.App 10.0.16 [C:\Program Files\dotnet\shared\...]" -> 10
        # Runtimes, not SDKs: targeting packs for older releases are restored from NuGet,
        # but a runtime has to be present for the output to actually run.
        $runtimeMajors = @(
            & dotnet --list-runtimes |
            Where-Object { $_ -like 'Microsoft.NETCore.App *' } |
            ForEach-Object { [int]((($_ -split '\s+')[1] -split '\.')[0]) } |
            Sort-Object -Unique -Descending
        )
    }

    $hasNetFramework = [bool](
        Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP' -Recurse -ErrorAction SilentlyContinue |
        Get-ItemProperty -Name Version, Release -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -eq 'Full' -and $_.Release -ge $script:MinimumNetFrameworkRelease }
    )

    # Running net472 needs the framework; *building* it also needs reference assemblies.
    # Those ship with Visual Studio and with the standalone targeting pack, and without
    # them 'dotnet msbuild' cannot compile the net472 leg.
    $netFrameworkRefPath = "${Env:ProgramFiles(x86)}\Reference Assemblies\Microsoft\Framework\.NETFramework\v4.7.2"
    $canBuildNetFramework = $hasNetFramework -and (Test-Path $netFrameworkRefPath)

    $vs = Find-VisualStudioMSBuild

    [pscustomobject]@{
        HasDotnet              = [bool]$dotnetCommand
        DotnetSdkMajors        = $sdkMajors
        DotnetRuntimeMajors    = $runtimeMajors
        NewestDotnetRuntime    = $(if ($runtimeMajors.Count -gt 0) { $runtimeMajors[0] } else { $null })
        HasNetFramework        = $hasNetFramework
        CanBuildNetFramework   = $canBuildNetFramework
        VsMSBuildPath          = $(if ($vs) { $vs.Path } else { $null })
        VsVersion              = $(if ($vs) { $vs.Version } else { $null })
        VsDisplayName          = $(if ($vs) { $vs.DisplayName } else { $null })
        ActiveDotnetReleases   = $script:ActiveDotnetReleases
    } | Add-Member -MemberType ScriptProperty -Name HasVsMSBuild -Value { [bool]$this.VsMSBuildPath } -PassThru
}


function Find-VisualStudioMSBuild {
<#
.SYNOPSIS
    Locates Visual Studio's msbuild.exe, or returns $null when only the .NET SDK is present.
.DESCRIPTION
    Only the legacy VSIX projects need this - everything else builds with 'dotnet msbuild'.
    Probes the usual install locations, then asks vswhere about non-default ones.
#>
    [CmdletBinding()]
    param()

    # Ask vswhere first - it knows about layouts no hardcoded list can keep up with.
    #
    #  -prerelease is REQUIRED: without it vswhere silently ignores prerelease channels, so
    #   an Insiders install (e.g. "Visual Studio Professional 2026" under
    #   ...\Microsoft Visual Studio\18\Insiders) looks like no Visual Studio at all and
    #   every VS-only step gets skipped.
    #  Filtering on productId is what actually separates Visual Studio from other shells
    #   that install on the VS platform: SQL Server Management Studio registers as an
    #   instance, declares Microsoft.Component.MSBuild, and ships an MSBuild.exe - but has
    #   no VSSDK or WebApplication targets, so building our VSIX/web projects with it fails.
    #   '-requires Microsoft.Component.MSBuild' does NOT exclude it.
    $vswhere = "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $wanted = @(
            'Microsoft.VisualStudio.Product.Enterprise'
            'Microsoft.VisualStudio.Product.Professional'
            'Microsoft.VisualStudio.Product.Community'
            'Microsoft.VisualStudio.Product.BuildTools'
        )
        $json = & $vswhere -all -prerelease -products * -format json 2>$null
        if ($LASTEXITCODE -eq 0 -and $json) {
            # Two Windows PowerShell 5.1 quirks to get past before the data is usable:
            #  - vswhere returns the document as a string[], so join it first.
            #  - 5.1 emits a parsed JSON array as ONE wrapped pipeline item, where 7
            #    enumerates it. '| ForEach-Object { $_ }' unwraps it the same way in both,
            #    whereas @(... | ConvertFrom-Json) counts 1 instance under 5.1 and 2 under 7.
            $instances = @(($json -join [Environment]::NewLine) | ConvertFrom-Json | ForEach-Object { $_ }) |
                Where-Object { $wanted -contains $_.productId } |
                # Prefer a released install over a prerelease one, then the newest.
                Sort-Object @{ Expression = { [bool]$_.isPrerelease } },
                            @{ Expression = { try { [version]$_.installationVersion } catch { [version]'0.0' } }; Descending = $true }
            foreach ($instance in $instances) {
                $exe = Join-Path $instance.installationPath 'MSBuild\Current\Bin\MSBuild.exe'
                if (-not (Test-Path $exe)) {
                    # Older layouts put it under a numbered folder (15.0, 14.0, ...).
                    $exe = Get-ChildItem (Join-Path $instance.installationPath 'MSBuild') -Recurse -Filter 'MSBuild.exe' -ErrorAction SilentlyContinue |
                           Where-Object { $_.FullName -notmatch '\\amd64\\' } |
                           Select-Object -First 1 -ExpandProperty FullName
                }
                if ($exe) {
                    $version = [version]'0.0'
                    try { $version = [version]$instance.installationVersion } catch { }
                    return [pscustomobject]@{
                        Path        = $exe
                        Version     = $version
                        DisplayName = $instance.displayName
                    }
                }
            }
        }
    }

    # Fallback for machines without vswhere (VS 2017 and older, or a broken installer).
    $candidates = @(
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\msbuild.exe",
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\msbuild.exe",
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\msbuild.exe",
        "$Env:ProgramFiles\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\Enterprise\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\Professional\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\Community\MSBuild\Current\Bin\msbuild.exe",
        "${Env:ProgramFiles(x86)}\Microsoft Visual Studio\2019\BuildTools\MSBuild\Current\Bin\msbuild.exe"
    )
    $fallback = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($fallback) {
        # Infer the version from the install folder (...\2022\Professional\... -> 17.0).
        $version = [version]'0.0'
        if ($fallback -match '\\(\d{4})\\') {
            switch ($Matches[1]) {
                '2022' { $version = [version]'17.0' }
                '2019' { $version = [version]'16.0' }
                '2017' { $version = [version]'15.0' }
            }
        }
        return [pscustomobject]@{ Path = $fallback; Version = $version; DisplayName = 'Visual Studio' }
    }
    return $null
}


function Write-BuildEnvironment {
<#
.SYNOPSIS
    Prints what Get-BuildEnvironment found, so a failed build is diagnosable from its log.
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$BuildEnvironment)

    Write-Host "Build environment:" -ForegroundColor Cyan
    Write-Host ("  .NET SDKs           : " + $(if ($BuildEnvironment.DotnetSdkMajors) { $BuildEnvironment.DotnetSdkMajors -join ', ' } else { '(none)' }))
    Write-Host ("  .NET runtimes       : " + $(if ($BuildEnvironment.DotnetRuntimeMajors) { $BuildEnvironment.DotnetRuntimeMajors -join ', ' } else { '(none)' }))
    Write-Host ("  .NET Framework 4.7.2: " + $(if ($BuildEnvironment.CanBuildNetFramework) { 'yes (can build net472)' } elseif ($BuildEnvironment.HasNetFramework) { 'runtime only - no reference assemblies' } else { 'no' }))
    if ($BuildEnvironment.HasVsMSBuild) {
        Write-Host ("  Visual Studio        : $($BuildEnvironment.VsDisplayName) (v$($BuildEnvironment.VsVersion))")
        Write-Host ("  Visual Studio MSBuild: " + $BuildEnvironment.VsMSBuildPath)
    } else {
        Write-Host "  Visual Studio MSBuild: not found - VSIX projects will be skipped" -ForegroundColor Yellow
    }
}


function Get-TargetFrameworks {
<#
.SYNOPSIS
    Works out which target frameworks to build, from the machine and the configuration.
.DESCRIPTION
    Release FORCES every in-support release (ActiveDotnetReleases) and throws if any is
    missing, so a release build can never quietly cover less than it should.
    Debug is best-effort: it uses the newest runtime present and never throws for a
    missing release.
    -IncludeNetFramework adds the net472 leg for the projects that have one; in Release
    that is required, in Debug it is included only when the machine can build it.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Debug','Release')][string]$Configuration,
        [Parameter(Mandatory)]$BuildEnvironment,
        [switch]$IncludeNetFramework
    )

    $frameworks = @()

    if ($Configuration -eq 'Release') {
        $missing = @($BuildEnvironment.ActiveDotnetReleases | Where-Object { $BuildEnvironment.DotnetRuntimeMajors -notcontains $_ })
        if ($missing) {
            throw ("Release builds must cover .NET " + ($BuildEnvironment.ActiveDotnetReleases -join ', ') +
                   " but this machine has no .NET " + ($missing -join ', ') + " runtime. " +
                   "Install it from https://dotnet.microsoft.com/download, or edit `$script:ActiveDotnetReleases in build-common.ps1.")
        }
        if ($IncludeNetFramework -and -not $BuildEnvironment.CanBuildNetFramework) {
            throw ("Release builds must cover net472 but this machine cannot build it. " +
                   "Install the .NET Framework 4.7.2 targeting pack (or Visual Studio) and retry.")
        }
        if ($IncludeNetFramework) { $frameworks += 'net472' }
        # Oldest first, matching how the monikers are normally written.
        $frameworks += @($BuildEnvironment.ActiveDotnetReleases | Sort-Object | ForEach-Object { "net$_.0" })
    }
    else {
        if ($IncludeNetFramework -and $BuildEnvironment.CanBuildNetFramework) { $frameworks += 'net472' }
        if ($BuildEnvironment.NewestDotnetRuntime) {
            $frameworks += "net$($BuildEnvironment.NewestDotnetRuntime).0"
        }
        if (-not $frameworks) { throw "Can't find .NET or .NET Framework on this machine." }
    }

    # The ".0" above is not optional: NuGet reads a bare two-digit "net10" as
    # .NETFramework 1.0 (the legacy net11/net20/net45 spelling), so .NET 10+ monikers
    # must be written "net10.0" or restore fails with NU1202.
    return ($frameworks -join ';')
}


function Invoke-DotnetRestore {
<#
.SYNOPSIS
    Restores one project for a specific configuration, and throws if it fails.
.DESCRIPTION
    Configuration is NOT optional here. Most repos can restore once for all configurations,
    but this one cannot: every csproj picks its dependencies with
    <Choose><When Condition="'$(Configuration)' == 'Debug'">, taking ProjectReferences in
    Debug and PackageReferences in Release. A bare 'dotnet restore' therefore resolves the
    Debug graph, and a following Release build fails against that stale assets file with
    errors like "CS0234: The type or namespace name 'Utils' does not exist".
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Configuration,
        [string]$TargetFrameworks,
        [string[]]$AdditionalArguments = @()
    )

    $previousTargetFrameworks = $env:TargetFrameworks
    try {
        if ($PSBoundParameters.ContainsKey('TargetFrameworks') -and $TargetFrameworks) {
            $env:TargetFrameworks = $TargetFrameworks
        }
        # Restore must see the same properties as the build when they select dependencies -
        # e.g. /p:CodegenCSVersion, which picks the PackageReference version in the samples.
        & dotnet restore $Project "/p:Configuration=$Configuration" @AdditionalArguments
        if ($LASTEXITCODE -ne 0) {
            throw "Restore of '$Project' failed with exit code $LASTEXITCODE."
        }
    } finally {
        $env:TargetFrameworks = $previousTargetFrameworks
    }
}


function Invoke-MSBuildProject {
<#
.SYNOPSIS
    Builds one project, defaulting to 'dotnet msbuild', and throws if it fails.
.DESCRIPTION
    Prefer the .NET SDK: every project here is SDK-style except the two legacy VSIX
    projects, which import Microsoft.VsSDK.targets and need -Engine VisualStudio.

    Always throws on a non-zero exit code. Callers must NOT rely on $? for this - it does
    not propagate out of a script block or reliably out of a wrapper function, so the old
    'if (! $?) { throw "msbuild failed" }' idiom could silently pass over a failed project.

    -TargetFrameworks is applied as an ENVIRONMENT property rather than /p:. MSBuild's
    command line treats ';' inside /p: as a property separator (/p:A=1;B=2), so a list
    value has to be quoted for MSBuild's own parser, and that quoting is not portable:
      - /p:TargetFrameworks="net10.0;net11.0" works with Visual Studio's msbuild.exe, but
        the 'dotnet' muxer normalises the quotes away before MSBuild sees them and the
        second framework is read as a switch ("MSB1006: Property is not valid"). Windows
        PowerShell 5.1 and PowerShell 7 also quote differently, so it fails for only some.
      - /p:TargetFrameworks=net10.0%3Bnet11.0 escapes past the parser but makes the
        semicolon literal, so TargetFrameworks stops being a list and the inner build
        fails with NETSDK1046.
    An environment property skips the command-line parser entirely and behaves the same
    for msbuild.exe and 'dotnet msbuild', in both shells. The csprojs declare their
    <TargetFrameworks> with Condition="'$(TargetFrameworks)' == ''" so this value wins.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [string[]]$Arguments = @(),
        [ValidateSet('Dotnet','VisualStudio')][string]$Engine = 'Dotnet',
        [string]$TargetFrameworks,
        $BuildEnvironment
    )

    if ($Engine -eq 'VisualStudio') {
        if (-not $BuildEnvironment -or -not $BuildEnvironment.HasVsMSBuild) {
            throw "Project '$Project' needs Visual Studio's MSBuild, which was not found. Install VS 2022 or VS Build Tools."
        }
        $exe = $BuildEnvironment.VsMSBuildPath
        $invoke = { & $exe $Project @Arguments }
    } else {
        $invoke = { & dotnet msbuild $Project @Arguments }
    }

    $previousTargetFrameworks = $env:TargetFrameworks
    try {
        if ($PSBoundParameters.ContainsKey('TargetFrameworks') -and $TargetFrameworks) {
            $env:TargetFrameworks = $TargetFrameworks
        }
        & $invoke
        if ($LASTEXITCODE -ne 0) {
            throw "Build of '$Project' failed with exit code $LASTEXITCODE ($Engine)."
        }
    } finally {
        $env:TargetFrameworks = $previousTargetFrameworks
    }
}


function Invoke-DotnetTestProject {
<#
.SYNOPSIS
    Runs 'dotnet test' for one project and throws when tests fail.
.DESCRIPTION
    'dotnet test' reports failures through its exit code only. $ErrorActionPreference
    does not apply to native exit codes, so without this check build.ps1 reported success
    while tests were failing.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Configuration,
        [string]$TargetFrameworks
    )

    $previousTargetFrameworks = $env:TargetFrameworks
    try {
        if ($PSBoundParameters.ContainsKey('TargetFrameworks') -and $TargetFrameworks) {
            $env:TargetFrameworks = $TargetFrameworks
        }
        & dotnet test --configuration $Configuration $Project
        if ($LASTEXITCODE -ne 0) {
            throw "Tests failed in '$Project' (exit code $LASTEXITCODE)."
        }
    } finally {
        $env:TargetFrameworks = $previousTargetFrameworks
    }
}
