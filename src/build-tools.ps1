[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)][ValidateSet('Release','Debug')][string]$configuration,
    [Parameter(Mandatory=$False)][string]$dotnetcodegencsTargetFrameworks,
    [Parameter(Mandatory=$False)]$BuildEnvironment
)

# CLI tool (dotnet-codegencs)
# How to run: .\build-tools.ps1   or   .\build-tools.ps1 -configuration Debug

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

    if (-not $dotnetcodegencsTargetFrameworks) {
        $dotnetcodegencsTargetFrameworks = Get-TargetFrameworks -Configuration $configuration -BuildEnvironment $BuildEnvironment
    }
    Write-Host "Target frameworks: $dotnetcodegencsTargetFrameworks" -ForegroundColor Yellow

    # Libraries behind the CLI tool - all netstandard2.0, built but not packed.
    $libraries = @(
        ".\Tools\TemplateBuilder\CodegenCS.Tools.TemplateBuilder.csproj"
        ".\Tools\TemplateLauncher\CodegenCS.Tools.TemplateLauncher.csproj"
        ".\Tools\TemplateDownloader\CodegenCS.Tools.TemplateDownloader.csproj"
    )

    foreach ($project in $libraries) {
        Invoke-DotnetRestore -Project $project -Configuration $configuration

        Invoke-MSBuildProject -Project $project `
                              -Arguments @(
                                  "/t:Build"
                                  "/p:Configuration=$configuration"
                                  "/p:IncludeSymbols=true"
                                  "/verbosity:minimal"
                                  "/p:ContinuousIntegrationBuild=true"
                              ) `
                              -BuildEnvironment $BuildEnvironment
    }

    # dotnet-codegencs (DotnetTool nupkg/snupkg). Single- and multi-target builds are the
    # same invocation: the framework list rides in as an environment property, which is the
    # only form that survives both msbuild.exe and 'dotnet msbuild' - see the notes on
    # Invoke-MSBuildProject in build-common.ps1.
    Invoke-DotnetRestore -Project ".\Tools\dotnet-codegencs\dotnet-codegencs.csproj" `
                         -Configuration $configuration `
                         -TargetFrameworks $dotnetcodegencsTargetFrameworks

    Invoke-MSBuildProject -Project ".\Tools\dotnet-codegencs\dotnet-codegencs.csproj" `
                          -Arguments @(
                              "/t:Build"
                              "/t:Pack"
                              "/p:PackageOutputPath=..\..\packages-local\"
                              "/p:Configuration=$configuration"
                              "/p:IncludeSymbols=true"
                              "/verbosity:minimal"
                              "/p:ContinuousIntegrationBuild=true"
                          ) `
                          -TargetFrameworks $dotnetcodegencsTargetFrameworks `
                          -BuildEnvironment $BuildEnvironment

    # Global tool (like all other nuget packages) will be in .\packages-local\

    # uninstall/reinstall global tool from local dotnet-codegencs.*.nupkg:
    dotnet tool uninstall -g dotnet-codegencs
    dotnet tool install --global --add-source .\packages-local --no-cache dotnet-codegencs
    if ($LASTEXITCODE -ne 0) { throw "Installing the dotnet-codegencs global tool failed with exit code $LASTEXITCODE." }
    $codegencs = "$($env:USERPROFILE)\.dotnet\tools\dotnet-codegencs.exe" # why %USERPROFILE%\.dotnet\tools is not anymore under path?
    & $codegencs --version

} finally {
    Pop-Location
}
