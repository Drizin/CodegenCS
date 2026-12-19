[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)][ValidateSet('Release','Debug')][string]$configuration
)

# How to run: .\build-external.ps1   or   .\build-external.ps1 -configuration Debug
#
# NOTE: this updates the git submodule in place (init / pull / checkout main), so it
# changes your working tree. build.ps1 only calls it when the prebuilt System.CommandLine
# packages are missing from External\command-line-api\artifacts.

$ErrorActionPreference = "Stop"

Push-Location $PSScriptRoot

try {

    if (-not $PSBoundParameters.ContainsKey('configuration'))
    {
        if (Test-Path Release.snk) { $configuration = "Release"; } else { $configuration = "Debug"; }
    }
    Write-Host "Using configuration $configuration..." -ForegroundColor Yellow

    New-Item -ItemType Directory -Force -Path ".\packages-local"

    git submodule init
    git pull --recurse-submodules
    git submodule update --remote --recursive

    Push-Location .\External\command-line-api\
    try {
        git checkout main
        Remove-Item -Recurse ~\.nuget\packages\System.CommandLine* -Force -ErrorAction Ignore
        dotnet clean

        dotnet pack /p:PackageVersion=2.0.0-codegencs -c $configuration
        if ($LASTEXITCODE -ne 0) { throw "Packing System.CommandLine failed with exit code $LASTEXITCODE." }

        $shipping = ".\artifacts\packages\$configuration\Shipping"
        foreach ($package in @(
            "System.CommandLine.2.0.0-codegencs.nupkg"
            "System.CommandLine.2.0.0-codegencs.snupkg"
            "System.CommandLine.NamingConventionBinder.2.0.0-codegencs.nupkg"
            "System.CommandLine.NamingConventionBinder.2.0.0-codegencs.snupkg"
        )) {
            copy (Join-Path $shipping $package) ..\..\packages-local\
        }
    } finally {
        Pop-Location
    }

} finally {
    Pop-Location
}
