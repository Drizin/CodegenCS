[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)]
    [ValidateSet('Release','Debug')]
    [string]$configuration="Debug",
    [switch] $RunTests = $false
)

# How to run: .\build.ps1

if (-not $PSBoundParameters.ContainsKey('configuration'))
{
	# release.snk is gitignored, so only a maintainer who holds the signing key has it -
	# for them Release is the sensible default, and a fresh clone gets Debug.
	if (Test-Path "Release.snk") { $configuration = "Release"; } else { $configuration = "Debug"; }
}
Write-Host "Using configuration $configuration..." -ForegroundColor Yellow

$ErrorActionPreference="Stop"

# Functions only - nothing happens on dot-source. See build-common.ps1.
. $PSScriptRoot\build-common.ps1

$buildEnv = Get-BuildEnvironment
Write-BuildEnvironment $buildEnv

# Which frameworks to build. Release forces every in-support release and throws if the
# machine can't cover them; Debug just uses whatever is installed. net472 is the "where
# applicable" leg: the test project has one, dotnet-codegencs does not (a .NET tool can't
# be packed for .NET Framework).
$dotnetcodegencsTargetFrameworks = Get-TargetFrameworks -Configuration $configuration -BuildEnvironment $buildEnv
$testsTargetFrameworks           = Get-TargetFrameworks -Configuration $configuration -BuildEnvironment $buildEnv -IncludeNetFramework
Write-Host "Target frameworks - dotnet-codegencs: $dotnetcodegencsTargetFrameworks" -ForegroundColor Yellow
Write-Host "Target frameworks - tests           : $testsTargetFrameworks" -ForegroundColor Yellow

. .\build-clean.ps1

New-Item -ItemType Directory -Force -Path ".\packages-local"

$commandLinePkg1 =".\External\command-line-api\artifacts\packages\$configuration\Shipping\System.CommandLine.2.0.0-codegencs.nupkg"
$commandLinePkg2 =".\External\command-line-api\artifacts\packages\$configuration\Shipping\System.CommandLine.2.0.0-codegencs.snupkg"
$commandLinePkg3 =".\External\command-line-api\artifacts\packages\$configuration\Shipping\System.CommandLine.NamingConventionBinder.2.0.0-codegencs.nupkg"
$commandLinePkg4 =".\External\command-line-api\artifacts\packages\$configuration\Shipping\System.CommandLine.NamingConventionBinder.2.0.0-codegencs.snupkg"

if ((Test-Path $commandLinePkg1) -and (Test-Path $commandLinePkg2) -and (Test-Path $commandLinePkg3) -and (Test-Path $commandLinePkg4))
{
    # no need to rebuild this huge package every time, unless you modify it
    copy $commandLinePkg1 .\packages-local\
    copy $commandLinePkg2 .\packages-local\
    copy $commandLinePkg3 .\packages-local\
    copy $commandLinePkg4 .\packages-local\
} else {
    . .\build-external.ps1 -Configuration $configuration
}

. .\build-core.ps1 -Configuration $configuration -BuildEnvironment $buildEnv

. .\build-models.ps1 -Configuration $configuration -BuildEnvironment $buildEnv

if ($configuration -eq "Release")
{
	# For release builds we clear bin/obj again to ensure that all further builds will use the locally published nugets
    Get-ChildItem .\Core\ -Recurse | Where{$_.FullName -CMatch ".*\\bin$" -and $_.PSIsContainer} | Remove-Item -Recurse -Force -ErrorAction Ignore
    Get-ChildItem .\Core\ -Recurse | Where{$_.FullName -CMatch ".*\\obj$" -and $_.PSIsContainer} | Remove-Item -Recurse -Force -ErrorAction Ignore
    Get-ChildItem .\Models\ -Recurse | Where{$_.FullName -CMatch ".*\\bin$" -and $_.PSIsContainer} | Remove-Item -Recurse -Force -ErrorAction Ignore
    Get-ChildItem .\Models\ -Recurse | Where{$_.FullName -CMatch ".*\\obj$" -and $_.PSIsContainer} | Remove-Item -Recurse -Force -ErrorAction Ignore
}

. .\build-tools.ps1 -Configuration $configuration -dotnetcodegencsTargetFrameworks $dotnetcodegencsTargetFrameworks -BuildEnvironment $buildEnv

if ($configuration -eq "Release") {
  . .\build-sourcegenerator.ps1 -Configuration $configuration -BuildEnvironment $buildEnv
  . .\build-msbuild.ps1 -Configuration $configuration -BuildEnvironment $buildEnv
}

# Unit tests # TODO: break this into CORE tests, MODEL tests, CLITESTS
if ($RunTests) {
    Invoke-DotnetRestore -Project ".\Core\CodegenCS.Tests\CodegenCS.Tests.csproj" -Configuration $configuration
    Invoke-MSBuildProject -Project ".\Core\CodegenCS.Tests\CodegenCS.Tests.csproj" `
                          -Arguments @("/t:Build", "/p:Configuration=$configuration", "/verbosity:minimal") `
                          -BuildEnvironment $buildEnv
    Invoke-DotnetTestProject -Project ".\Core\CodegenCS.Tests\CodegenCS.Tests.csproj" -Configuration $configuration

    # Restore, build and test must all agree on the framework list, otherwise the build
    # fails with NETSDK1005 "Assets file doesn't have a target for ...".
    Invoke-DotnetRestore -Project ".\Tools\Tests\CodegenCS.Tools.Tests.csproj" `
                         -Configuration $configuration `
                         -TargetFrameworks $testsTargetFrameworks
    Invoke-MSBuildProject -Project ".\Tools\Tests\CodegenCS.Tools.Tests.csproj" `
                          -Arguments @("/t:Build", "/p:Configuration=$configuration", "/verbosity:minimal") `
                          -TargetFrameworks $testsTargetFrameworks `
                          -BuildEnvironment $buildEnv
    Invoke-DotnetTestProject -Project ".\Tools\Tests\CodegenCS.Tools.Tests.csproj" `
                             -Configuration $configuration `
                             -TargetFrameworks $testsTargetFrameworks
}

# The VSIX projects are the only ones that are not SDK-style: they import
# Microsoft.VsSDK.targets and generate non-string resources, neither of which the .NET
# SDK's MSBuild can do. Skip them (loudly) rather than failing the whole build.
if ($buildEnv.HasNetFramework -and $buildEnv.HasVsMSBuild) {
    . .\build-visualstudio.ps1 -Configuration $configuration -BuildEnvironment $buildEnv
} else {
    Write-Host "Skipping Visual Studio extensions (needs .NET Framework + Visual Studio MSBuild)." -ForegroundColor Yellow
}
