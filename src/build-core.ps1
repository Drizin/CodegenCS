[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)][ValidateSet('Release','Debug')][string]$configuration,
    [Parameter(Mandatory=$False)]$BuildEnvironment
)

# How to run:
# .\build-core.ps1
# or
# .\build-core.ps1 -configuration Debug

$ErrorActionPreference = "Stop"

. $PSScriptRoot\build-common.ps1
# Supplied by build.ps1; probed here too so this script still works on its own.
if (-not $BuildEnvironment) { $BuildEnvironment = Get-BuildEnvironment }

Push-Location $PSScriptRoot

try {

    if (-not $PSBoundParameters.ContainsKey('configuration'))
    {
        if (Test-Path Release.snk) { $configuration = "Release"; } else { $configuration = "Debug"; }
    }
    Write-Host "Using configuration $configuration..." -ForegroundColor Yellow

    # All netstandard2.0, all packed the same way.
    $projects = @(
        ".\Core\CodegenCS\CodegenCS.Core.csproj"
        ".\Core\CodegenCS.Models\CodegenCS.Models.csproj"
        ".\Core\CodegenCS.Runtime\CodegenCS.Runtime.csproj"
        ".\Core\CodegenCS.DotNet\CodegenCS.DotNet.csproj"
    )

    foreach ($project in $projects) {
        # Restore in its own invocation: MSBuild evaluates a project before Restore writes
        # project.assets.json, so combining /t:Restore with /t:Build in one invocation can
        # build against a stale evaluation.
        Invoke-DotnetRestore -Project $project -Configuration $configuration

        Invoke-MSBuildProject -Project $project `
                              -Arguments @(
                                  "/t:Build"
                                  "/t:Pack"
                                  "/p:PackageOutputPath=..\..\packages-local\"
                                  "/p:Configuration=$configuration"
                                  "/p:IncludeSymbols=true"
                                  "/verbosity:minimal"
                                  "/p:ContinuousIntegrationBuild=true"
                              ) `
                              -BuildEnvironment $BuildEnvironment
    }

} finally {
    Pop-Location
}
