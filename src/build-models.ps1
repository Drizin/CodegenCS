[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)][ValidateSet('Release','Debug')][string]$configuration,
    [Parameter(Mandatory=$False)]$BuildEnvironment
)

# How to run: .\build-models.ps1   or   .\build-models.ps1 -configuration Debug

$ErrorActionPreference = "Stop"

. $PSScriptRoot\build-common.ps1
if (-not $BuildEnvironment) { $BuildEnvironment = Get-BuildEnvironment }

Push-Location $PSScriptRoot

try {

    if (-not $PSBoundParameters.ContainsKey('configuration'))
    {
        if (Test-Path Release.snk) { $configuration = "Release"; } else { $configuration = "Debug"; }
    }
    Write-Host "Using configuration $configuration..." -ForegroundColor Yellow

    # DbSchema.Extractor is referenced by dotnet-codegencs rather than published on its
    # own, so it is built but not packed.
    $projects = @(
        @{ Path = ".\Models\CodegenCS.Models.DbSchema\CodegenCS.Models.DbSchema.csproj";                   Pack = $true  }
        @{ Path = ".\Models\CodegenCS.Models.DbSchema.Extractor\CodegenCS.Models.DbSchema.Extractor.csproj"; Pack = $false }
        @{ Path = ".\Models\CodegenCS.Models.NSwagAdapter\CodegenCS.Models.NSwagAdapter.csproj";           Pack = $true  }
    )

    foreach ($project in $projects) {
        Invoke-DotnetRestore -Project $project.Path -Configuration $configuration

        $arguments = @("/t:Build")
        if ($project.Pack) {
            $arguments += "/t:Pack"
            $arguments += "/p:PackageOutputPath=..\..\packages-local\"
        }
        $arguments += @(
            "/p:Configuration=$configuration"
            "/p:IncludeSymbols=true"
            "/verbosity:minimal"
            "/p:ContinuousIntegrationBuild=true"
        )

        Invoke-MSBuildProject -Project $project.Path -Arguments $arguments -BuildEnvironment $BuildEnvironment
    }

} finally {
    Pop-Location
}
