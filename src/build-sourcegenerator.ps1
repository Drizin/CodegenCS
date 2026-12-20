[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)][ValidateSet('Release','Debug')][string]$configuration,
    [Parameter(Mandatory=$False)]$BuildEnvironment
)

$ErrorActionPreference="Stop"

$nugetPE = "C:\ProgramData\chocolatey\bin\NuGetPackageExplorer.exe"
$7z = "C:\Program Files\7-Zip\7z.exe"

# Source Generator(CodegenCS.SourceGenerator)
# How to run: .\build-sourcegenerator.ps1

. $PSScriptRoot\build-common.ps1
if (-not $BuildEnvironment) { $BuildEnvironment = Get-BuildEnvironment }

# Shared by every package in the repo - read from Directory.build.props rather than
# hardcoded, so a version bump stays a one-line change.
$version = Get-PackageVersion

Push-Location $PSScriptRoot
try {

Remove-Item -Recurse -Force -ErrorAction Ignore "$env:HOMEDRIVE$env:HOMEPATH\.nuget\packages\codegencs.sourcegenerator"
# CompilerServer: server failed - server rejected the request due to analyzer / generator issues 'analyzer assembly '<source>\CodegenCS\src\SourceGenerator\CodegenCS.SourceGenerator\bin\Release\netstandard2.0\CodegenCS.SourceGenerator.dll' 
# has MVID '<someguid>' but loaded assembly 'C:\Users\<user>\AppData\Local\Temp\VBCSCompiler\AnalyzerAssemblyLoader\<randompath>\CodegenCS.SourceGenerator.dll' has MVID '<otherguid>'' - SampleProjectWithSourceGenerator (netstandard2.0)
# The compiler server keeps analyzers loaded between builds, so it has to go first -
# otherwise it serves the previous generator from memory no matter what we delete.
& dotnet build-server shutdown *> $null

# Roslyn shadow-copies analyzers before loading them. The folder was
# VBCSCompiler\AnalyzerAssemblyLoader on older SDKs and is
# VBCSCompiler\AnalyzerPathResolver\v1\shadow on current ones, so clear both - the old
# path alone silently stopped matching anything, leaving stale generators behind.
# Delete whole shadow folders rather than just CodegenCS.SourceGenerator.dll: removing the
# generator but leaving its siblings lets Roslyn refresh one and not the others, which
# produces a mismatched set.
foreach ($shadowRoot in @("$($env:TEMP)\VBCSCompiler\AnalyzerAssemblyLoader",
                          "$($env:TEMP)\VBCSCompiler\AnalyzerPathResolver")) {
    if (Test-Path $shadowRoot) {
        Write-Host "Clearing analyzer shadow cache: $shadowRoot" -ForegroundColor DarkGray
        Remove-Item $shadowRoot -Recurse -Force -ErrorAction Ignore
    }
}

if (-not $PSBoundParameters.ContainsKey('configuration'))
{
	if (Test-Path Release.snk) { $configuration = "Release"; } else { $configuration = "Debug"; }
}
Write-Host "Using configuration $configuration..." -ForegroundColor Yellow


# Unfortunately Roslyn Analyzers, Source Generators, and MS Build Tasks they all have terrible support for referencing other assemblies without having those added (and conflicting) to the client project
# To get a Nupkg with SourceLink/Deterministic PDB we have to embed the extract the PDBs from their symbol packages so we can embed them into our published package

mkdir .\ExternalSymbolsToEmbed -EA Ignore | Out-Null
$snupkgs = @(
    "interpolatedcolorconsole.1.0.3.snupkg",
    "newtonsoft.json.13.0.3.snupkg",
    "nswag.core.14.8.0.snupkg",
    "nswag.core.yaml.14.8.0.snupkg",
    "njsonschema.11.6.2.snupkg",
    "njsonschema.annotations.11.6.2.snupkg"
)

foreach ($snupkg in $snupkgs){
    Write-Host $snupkg
    if (-not (Test-Path ".\ExternalSymbolsToEmbed\$snupkg")) {
        curl "https://globalcdn.nuget.org/symbol-packages/$snupkg" -o ".\ExternalSymbolsToEmbed\$snupkg"
    }
}
copy .\packages-local\System.CommandLine.2.0.0-codegencs.snupkg .\ExternalSymbolsToEmbed\
copy .\packages-local\System.CommandLine.NamingConventionBinder.2.0.0-codegencs.snupkg .\ExternalSymbolsToEmbed\
$snupkgs = gci .\ExternalSymbolsToEmbed\*.snupkg
foreach ($snupkg in $snupkgs){
    $name = $snupkg.Name
    $name = $name.Substring(0, $name.Length-7)
    $zipContents = (& $7z l -ba -slt "ExternalSymbolsToEmbed\$name.snupkg" | Out-String) -split"`r`n"
    $zipContents | Select-String "Path = " 
    mkdir "ExternalSymbolsToEmbed\$name\" -ea Ignore | out-null
    & $7z x "ExternalSymbolsToEmbed\$name.snupkg" "-oExternalSymbolsToEmbed\$name\" *.pdb -r -aoa
}



Invoke-DotnetRestore -Project ".\SourceGenerator\CodegenCS.SourceGenerator\CodegenCS.SourceGenerator.csproj" -Configuration $configuration
Invoke-MSBuildProject -Project ".\SourceGenerator\CodegenCS.SourceGenerator\CodegenCS.SourceGenerator.csproj" `
                      -Arguments @(
                          "/t:Build"
                          "/t:Pack"
                          "/p:PackageOutputPath=..\..\packages-local\"
                          "/p:Configuration=$configuration"
                          "/verbosity:minimal"
                          "/p:IncludeSymbols=true"
                          "/p:ContinuousIntegrationBuild=true"
                      ) `
                      -BuildEnvironment $BuildEnvironment

if (Test-Path $nugetPE) { & $nugetPE ".\packages-local\CodegenCS.SourceGenerator.$version.nupkg" }
if (Test-Path $7z) {
    $zipContents = (& $7z l -ba -slt .\packages-local\CodegenCS.SourceGenerator.$version.nupkg | Out-String) -split"`r`n"
    Write-Host "------------" -ForegroundColor Yellow
    $zipContents|Select-String "Path ="
    sleep 2

    # sanity check: nupkg should have debug-build dlls, pdb files, source files, etc.
    if (-not ($zipContents|Select-String "Path = "|Select-String "CodegenCS.Core.dll")) { throw "msbuild failed" } 
    if (-not ($zipContents|Select-String "Path = "|Select-String "CodegenCS.Core.pdb") -and $configuration -eq "Debug") { throw "msbuild failed" } 
}


#dotnet clean ..\Samples\SourceGenerator1\SourceGenerator1.csproj
# Pin the sample to the package we just built. Without this it used whatever version its
# csproj happened to hardcode, so the smoke test silently validated an OLD generator
# downloaded from nuget.org instead of the one under test.
$sampleArgs = @("/p:CodegenCSVersion=$version", "/p:Configuration=$configuration")
Invoke-DotnetRestore -Project "..\Samples\SourceGenerator1\SourceGenerator1.csproj" -Configuration $configuration -AdditionalArguments @("/p:CodegenCSVersion=$version")
Invoke-MSBuildProject -Project "..\Samples\SourceGenerator1\SourceGenerator1.csproj" `
                      -Arguments (@("/t:Rebuild") + $sampleArgs + @("/verbosity:normal")) `
                      -BuildEnvironment $BuildEnvironment

Write-Host "------------" -ForegroundColor Yellow
C:\ProgramData\chocolatey\lib\dnspyex\tools\dnSpy.Console.exe ..\Samples\SourceGenerator1\bin\$configuration\netstandard2.0\SourceGenerator1.dll -t MyFirstClass
C:\ProgramData\chocolatey\lib\dnspyex\tools\dnSpy.Console.exe ..\Samples\SourceGenerator1\bin\$configuration\netstandard2.0\SourceGenerator1.dll -t AnotherSampleClass # should show some methods that were generated on the fly
if (! $?) { throw "Template failed (classes were not added to the compilation)" }

} finally {
    Pop-Location
}

