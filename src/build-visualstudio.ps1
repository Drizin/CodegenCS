[cmdletbinding()]
param(
    [Parameter(Mandatory=$False)][ValidateSet('Release','Debug')][string]$configuration,
    [Parameter(Mandatory=$False)]$BuildEnvironment
)

# Visual Studio Extensions
# How to run: .\build-visualstudio.ps1   or   .\build-visualstudio.ps1 -configuration Debug
#
# The two VSIX projects are the only ones in the repo that are not SDK-style: they import
# Microsoft.VsSDK.targets and generate non-string resources, so they need Visual Studio's
# own MSBuild. Everything else builds with 'dotnet msbuild'.

$ErrorActionPreference = "Stop"

. $PSScriptRoot\build-common.ps1
if (-not $BuildEnvironment) { $BuildEnvironment = Get-BuildEnvironment }

if (-not $BuildEnvironment.HasVsMSBuild) {
    throw "Building the Visual Studio extensions needs Visual Studio's MSBuild, which was not found. Install VS 2022 (or VS Build Tools with the VS SDK) and retry."
}

Push-Location $PSScriptRoot

if (-not $PSBoundParameters.ContainsKey('configuration'))
{
	#if (Test-Path Release.snk) { $configuration = "Release"; } else { $configuration = "Debug"; }
	$configuration = "Debug"
}
Write-Host "Using configuration $configuration..." -ForegroundColor Yellow

try {

	# VSToolsPath used to be hardcoded to the "Professional" 2022 install. Derive it from
	# whichever MSBuild we actually found: <vsroot>\MSBuild\Current\Bin\msbuild.exe ->
	# <vsroot>\MSBuild\Microsoft\VisualStudio\<highest vNN.0>.
	if (-not $env:VSToolsPath) {
		$vsRoot = (Get-Item $BuildEnvironment.VsMSBuildPath).Directory.Parent.Parent.Parent.FullName
		$vsToolsRoot = Join-Path $vsRoot "MSBuild\Microsoft\VisualStudio"
		if (Test-Path $vsToolsRoot) {
			$vsToolsVersion = Get-ChildItem $vsToolsRoot -Directory |
							  Where-Object { $_.Name -match '^v\d+\.\d+$' } |
							  Sort-Object { [version]($_.Name.TrimStart('v')) } -Descending |
							  Select-Object -First 1
			if ($vsToolsVersion) {
				$env:VSToolsPath = $vsToolsVersion.FullName
				Write-Host "VSToolsPath: $env:VSToolsPath" -ForegroundColor DarkGray
			}
		}
		if (-not $env:VSToolsPath) {
			Write-Host "Could not derive VSToolsPath from $($BuildEnvironment.VsMSBuildPath) - letting MSBuild resolve it." -ForegroundColor Yellow
		}
	}

	# This component is hard to debug (fragile dependencies) so it's better to clean on each build
	Get-ChildItem .\VisualStudio\ -Recurse | Where{$_.FullName -CMatch ".*\\bin$" -and $_.PSIsContainer} | Remove-Item -Recurse -Force -ErrorAction Ignore
	Get-ChildItem .\VisualStudio\ -Recurse | Where{$_.FullName -CMatch ".*\\obj$" -and $_.PSIsContainer} | Remove-Item -Recurse -Force -ErrorAction Ignore
	Get-ChildItem .\VisualStudio\ -Recurse | Where{$_.FullName -Match ".*\\obj\\.*project.assets.json$"} | Remove-Item

	# CodegenCS.Runtime.VisualStudio is SDK-style (net472), so the .NET SDK builds it fine.
	Invoke-DotnetRestore -Project ".\VisualStudio\CodegenCS.Runtime.VisualStudio\CodegenCS.Runtime.VisualStudio.csproj" -Configuration $configuration
	Invoke-MSBuildProject -Project ".\VisualStudio\CodegenCS.Runtime.VisualStudio\CodegenCS.Runtime.VisualStudio.csproj" `
						  -Arguments @(
							  "/t:Build"
							  "/p:Configuration=$configuration"
							  "/p:IncludeSymbols=true"
							  "/verbosity:minimal"
							  "/p:ContinuousIntegrationBuild=true"
						  ) `
						  -BuildEnvironment $BuildEnvironment

	# The VSIX projects themselves - Visual Studio MSBuild only.
	$vsixProjects = @(
		@{ Project = ".\VisualStudio\VS2022Extension\VS2022Extension.csproj"; Vsix = ".\VisualStudio\VS2022Extension\bin\$configuration\CodegenCS.VisualStudio.VS2022Extension.vsix" }
	)

	# The "Compatibility Edition" targets VS 16-17 (its manifest says [16.0, 18.0)) and pins
	# Microsoft.VSSDK.BuildTools 16.11.69. Built with Visual Studio 18+ its schema validator
	# cannot resolve its own XSD and every element is reported as undeclared:
	#   VSSDK1062: The 'http://schemas.microsoft.com/developer/vsx-schema/2011:Dependencies'
	#   element is not declared.
	# The generated manifest is in fact well formed and identical in shape to the VS2022 one,
	# which validates fine under the same MSBuild - the only difference is the pinned VSSDK.
	# So build it only where it is supported, instead of pretending it works.
	# NOTE: this project needs real maintenance regardless - its manifest still lists File
	# assets under ..\..\Core\CodegenCS\bin\Debug\net472\ (the libraries are netstandard2.0
	# only now, so that folder does not exist) pinned to CodegenCS 3.5.0 with the debug key.
	if ($BuildEnvironment.VsVersion -and $BuildEnvironment.VsVersion.Major -lt 18) {
		$vsixProjects += @{ Project = ".\VisualStudio\VS2019Extension\VS2019Extension.csproj"; Vsix = ".\VisualStudio\VS2019Extension\bin\$configuration\CodegenCS.VisualStudio.VS2019Extension.vsix" }
	} else {
		Write-Host "Skipping the VS2019 Compatibility Edition: it pins Microsoft.VSSDK.BuildTools 16.11.69 and targets VS [16.0, 18.0), but the only Visual Studio here is $($BuildEnvironment.VsDisplayName) (v$($BuildEnvironment.VsVersion)). Build it from VS 2019/2022, or retire it." -ForegroundColor Yellow
	}

	foreach ($vsix in $vsixProjects) {
		# Restore with Visual Studio's MSBuild, NOT 'dotnet restore'. These are legacy
		# (non-SDK) projects, and a dotnet restore writes assets that VS's
		# Microsoft.NuGet.targets then resolves down the old ResolveNuGetPackageAssets path,
		# which fails - "error : Your project file doesn't list 'win' as a RuntimeIdentifier"
		# on VS2022Extension and "VSSDK1062: ... 'Dependencies' element is not declared" on
		# VS2019Extension. Restoring with the same engine that builds them resolves both; no
		# csproj or vsixmanifest changes are needed.
		#
		# NOTE: the VS2019 restore used to point at ".\VisualStudio\VS2022Extension\VS2019Extension.csproj",
		# a path that does not exist, and its result was never checked.
		Invoke-MSBuildProject -Project $vsix.Project `
							  -Arguments @("/t:Restore", "/p:Configuration=$configuration") `
							  -Engine VisualStudio `
							  -BuildEnvironment $BuildEnvironment

		Invoke-MSBuildProject -Project $vsix.Project `
							  -Arguments @("/t:Build", "/p:Configuration=$configuration") `
							  -Engine VisualStudio `
							  -BuildEnvironment $BuildEnvironment

		copy $vsix.Vsix .\packages-local\
	}

	# The secret to VSIX painless-troubleshooting is inspecting the VSIX package:
	# & "C:\Program Files\7-Zip\7zFM.exe" .\VisualStudio\VS2022Extension\bin\Debug\CodegenCS.VSExtensions.VisualStudio2022.vsix
	# Sometimes command-line shows errors that Visual Studio ignores
	# Sometimes in the extension folder we will have ZERO-bytes files

} finally {
    Pop-Location
}
