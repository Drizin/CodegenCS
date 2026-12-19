# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

CodegenCS is a code-generation toolkit where **templates are plain C# files** (`.cs`), compiled on-the-fly with Roslyn and executed via reflection. The repo contains the core library, the model types, and four different *hosts* that compile+run templates (CLI tool, Visual Studio extension, MSBuild task, Roslyn source generator).

Everything builds from `src/` — the solution is `src/CodegenCS.sln`.

## Build & test

All build scripts are PowerShell under `src/`. They build with **`dotnet msbuild`** by default; Visual Studio's `msbuild.exe` is required only for the two legacy VSIX projects (`VS2019Extension`, `VS2022Extension`), which import `Microsoft.VsSDK.targets` and generate non-string resources. Everything else — including the `net472` projects — is SDK-style and builds with the .NET SDK alone. When no VS MSBuild is found the VSIX leg is skipped with a notice rather than failing.

Shared logic lives in `src/build-common.ps1`, which defines **functions only** (dot-sourcing it has no side effects). `build.ps1` dot-sources it once, calls `Get-BuildEnvironment`, and passes the result to each `build-*.ps1` as a `-BuildEnvironment` parameter. Use `Invoke-DotnetRestore` / `Invoke-MSBuildProject` / `Invoke-DotnetTestProject` rather than calling `dotnet` directly — they throw on non-zero exit codes, which `$?` does not reliably report (it does not propagate out of a script block, so the old `if (! $?) { throw }` idiom could pass over a failed project).

```powershell
cd src
.\build.ps1                        # full build (external -> core -> models -> tools [-> sourcegen/msbuild/vsix])
.\build.ps1 -RunTests              # same, plus the two main test projects
.\build.ps1 -configuration Debug   # explicit configuration
.\build-core.ps1                   # just CodegenCS.Core/.Models/.Runtime/.DotNet
.\build-models.ps1                 # DbSchema + NSwagAdapter models
.\build-tools.ps1                  # TemplateBuilder/Launcher/Downloader + dotnet-codegencs (also reinstalls the global tool)
.\build-clean.ps1                  # nukes all bin/obj, packages-local, and ~/.nuget/packages/codegencs*
```

**The default configuration depends on whether you hold the signing key:** with no `-configuration`, the scripts do `if (Test-Path "Release.snk") { Release } else { Debug }`. `src/release.snk` is gitignored (`.gitignore:339`) and only `debug.snk` is committed, so a maintainer who has the release key defaults to Release and a fresh clone defaults to Debug. That is deliberate.

**Target frameworks come from the machine, not from hardcoded lists.** `Get-TargetFrameworks` in `build-common.ps1` decides: Release *forces* every in-support release (`$script:ActiveDotnetReleases`, currently 10 and 11) and throws if a runtime is missing, so a release can never silently cover less; Debug is best-effort and uses the newest runtime present. `net472` is added only for projects that have such a leg and only when the machine can build it. Monikers must be written `net10.0`, never `net10` — NuGet reads the bare two-digit form as .NETFramework 1.0 (the legacy `net11`/`net20`/`net45` spelling) and restore fails with NU1202.

Tests are NUnit (`nunit` 4.x + `NUnit3TestAdapter`, with `Assert = NUnit.Framework.Legacy.ClassicAssert` aliased in the base classes):

```powershell
# whole project
dotnet test --configuration Debug .\Core\CodegenCS.Tests\CodegenCS.Tests.csproj
dotnet test --configuration Debug /p:targetFrameworks=net8 .\Tools\Tests\CodegenCS.Tools.Tests.csproj

# single test / single fixture
dotnet test --configuration Debug .\Core\CodegenCS.Tests\CodegenCS.Tests.csproj --filter "FullyQualifiedName~Test01"
dotnet test --configuration Debug .\Core\CodegenCS.Tests\CodegenCS.Tests.csproj --filter "FullyQualifiedName~CodegenCS.Tests.CoreTests.BasicTests"
```

Test projects: `Core/CodegenCS.Tests` (writer/context/template semantics), `Tools/Tests` (compile+launch a template end to end), `Tools/CodegenCS.Tools.CliTool.Tests` (CLI arg parsing), `VisualStudio/Tests`.

Publishing is `src/publish.ps1` (pushes everything in `packages-local/` to nuget.org). It is untracked and contains a plaintext API key — don't commit it.

## The Debug/Release reference switch (important)

Nearly every `.csproj` has a `<Choose>` block that changes how it references the rest of the toolkit:

- **Debug** → `ProjectReference` to the sibling projects, signed with `debug.snk`.
- **Release** → `PackageReference` to published `CodegenCS.*` versions, signed with `release.snk`, resolved from `src/packages-local/` first (see `src/NuGet.config`).

Because the reference *kind* is chosen by `Configuration`, **restore is configuration-sensitive here**: a bare `dotnet restore` resolves the Debug (ProjectReference) graph, and a subsequent Release build then fails against that assets file with errors like `CS0234: The type or namespace name 'Utils' does not exist`. Always restore with `/p:Configuration=<cfg>` — `Invoke-DotnetRestore` requires it for exactly this reason.

So a Release build consumes the nupkgs that earlier steps of `build.ps1` just produced into `packages-local/`. `build.ps1` deliberately wipes `Core/`+`Models/` `bin`/`obj` mid-run in Release so downstream projects pick up the nugets rather than stale project output. Consequence: **bumping a `<Version>` requires updating the matching `PackageReference` versions in the `Otherwise` branches of every consumer**, or Release builds resolve the old package. Versions are per-project and currently drift (Core 3.5.0, Runtime/MSBuild/SourceGenerator 3.5.2, Runtime.VisualStudio 3.1.3).

Libraries target `netstandard2.0` only; `dotnet-codegencs` is the only multi-target project (`net6.0;net7.0;net8.0` in Release, `net$(NETCoreAppMaximumVersion)` in Debug); VS extensions are `net472`.

## Bumping a third-party dependency version

A dependency version is written in up to **four** places, and `CodegenCS.MSBuild` / `CodegenCS.SourceGenerator` silently break if you only change the first:

1. The `<PackageReference ... Version="x">` itself.
2. Hardcoded NuGet-cache paths in those two csprojs — `<None Include="$(PkgNewtonsoft_Json)\..\..\njsonschema\11.6.2\lib\netstandard2.0\NJsonSchema.dll" Pack="true" ...>` (what gets packed into `tasks/` and `analyzers/dotnet/cs`) and the matching `<TargetPathWithTargetPlatformMoniker Include="$(USERPROFILE)\.nuget\packages\njsonschema\11.6.2\...">` entries.
3. Hardcoded `ExternalSymbolsToEmbed\<pkg>.<version>\lib\...` PDB paths in the same two csprojs.
4. The `$snupkgs` array in `build-msbuild.ps1` and `build-sourcegenerator.ps1`, which downloads `<pkg>.<version>.snupkg` from the nuget CDN.

Analyzers/tasks can't carry ordinary package references, which is why these dependencies are hand-copied rather than resolved — see the comment in those build scripts. Note the hand-copied list is already incomplete (`YamlDotNet` and `Namotion.Reflection` are referenced but never packed), so the YAML path in the MSBuild task and source generator would fail at runtime if a template used it.

To audit dependencies: `dotnet list <proj> package --vulnerable --include-transitive` per project — a solution-wide run aborts on `VS2022Extension` before printing results. `dotnet nuget why <proj> <package>` traces which direct reference pins a transitive low.

## Architecture

### Core: `src/Core/`

- **`CodegenCS.Core`** — the heart. `CodegenTextWriter` (`Core/CodegenCS/CodegenTextWriter.cs`, ~2k lines) is a `TextWriter` that reinterprets C# string interpolation as a templating markup language. Read the comment block at the top of that file before touching it: the write pipeline is `Write/WriteLine → InnerWriteFormattable → InnerWrite → InnerWriteRaw → _innerWriter`, and **`InnerWrite` is where all indentation is computed** (it splits multiline blocks line-by-line and re-emits the captured indent). `InnerInlineAction` saves the cursor column so an interpolated multiline object / subtemplate inherits the indentation of the line it was interpolated into. Interpolation of `Action<>`/`Func<>` delegates is lazy, which is what makes subtemplates work.
  - `ControlFlow/` + `Symbols.cs` — the `IF`/`ELSE`/`ENDIF`/`IIF`/`RAW`/`TLW`/`TTW` symbols interpolated into templates (`using static CodegenCS.Symbols`). `IF`/`ENDIF` push/pop onto `_controlFlowSymbols`; writes are suppressed while a block is inactive.
  - `Templating/` — the `ICodegenTemplate` / `ICodegenMultifileTemplate` / `ICodegenStringTemplate` interface family (0/1/2 model generic arities), `TemplateRenderer`, and the wrapper types that let a template be interpolated into another template.
  - `Utils/DependencyContainer.cs` — the hand-rolled IoC used for constructor/method injection into templates and into interpolated delegates.
  - `CodegenContext` / `CodegenOutputFile` — context is a dictionary of relative-path → writer; output stays in memory until saved at the end.
- **`CodegenCS.Models`** — `IModelFactory`, `IInputModel`/`IJsonInputModel`, JSON deserialization of models.
- **`CodegenCS.Runtime`** — types injected into running templates: `ExecutionContext`, `CommandLineArgs`, `ILogger` implementations, and `Reflection/AssembliesLoader` (assembly-resolution shim; it lives here rather than in the VS extension specifically so MSBuild/netcore hosts get the same type identity — see commit `8e4ed99`).
- **`CodegenCS.DotNet`** — `DotNetCodegenContext` + `MSBuildProjectEditor` (adds generated files to `.csproj`).

### Template pipeline: `src/Tools/`

The compile→load→inject→invoke→save pipeline is shared by all hosts:

1. **`TemplateBuilder`** — `RoslynCompiler.cs` compiles the `.cs` to a `.dll`. It auto-injects `using` directives and assembly references so templates need no boilerplate; the `_namespaces` dictionary maps a namespace to an optional predicate over the template source (e.g. `CodegenCS.Models.DbSchema` is only added if the source mentions `DatabaseSchema`). Add new auto-namespaces/references there.
2. **`TemplateLauncher`** — `TemplateLauncher.cs` reflects over the built assembly: finds the entrypoint class, picks the best constructor and the best `Main()`/`TemplateMain()` overload, resolves/deserializes models, binds template-defined `System.CommandLine` options, invokes, then saves outputs (skipped on exception or non-zero `int` return).
3. **`TemplateDownloader`** — `template clone` (fetches a single `.cs` from the Templates repo or an arbitrary URL, then builds it).
4. **`dotnet-codegencs`** — the CLI shell. `CliCommandParser.cs` wires the command tree: `template run|build|clone` and `model dbschema extract`.

Entrypoint contract (`Main()` or `TemplateMain()`): may return `void`, `int` (non-zero ⇒ error, outputs discarded), or `FormattableString`/`string` (written to the default output file). Default output file is `<TemplateName>.g.cs`.

### Other hosts

- `src/VisualStudio/` — `Shared/` is a shared-project of source linked into both `VS2019Extension` and `VS2022Extension`; templates run in an isolated AppDomain (`Shared/Utils/IsolatedAppDomainWrapper.cs`). `CodegenCS.Runtime.VisualStudio` supplies `VSExecutionContext` (sln/csproj paths) and an Output-Window logger. This component has fragile dependencies — `build-visualstudio.ps1` cleans `bin`/`obj` on every run by design.
- `src/MSBuild/CodegenCS.MSBuild/` — `CodegenBuildTask` hooks `BeforeCompile`, globs `*.csx` in the project folder, runs each.
- `src/SourceGenerator/CodegenCS.SourceGenerator/` — `CodegenGenerator.cs`, same idea at Roslyn-generator time.

Both of the latter two are packaged by `build-msbuild.ps1` / `build-sourcegenerator.ps1`, which do unusual work: because analyzers/tasks can't carry normal package references, they download third-party `.snupkg` files into `src/ExternalSymbolsToEmbed/` and repack the dependency PDBs/sources into the output nupkg (requires 7-Zip and NuGetPackageExplorer at hardcoded paths). These two scripts only run in Release.

### Models: `src/Models/`

`CodegenCS.Models.DbSchema` is the POCO model (`DatabaseSchema`/`Table`/`Column`/`Index`/`ForeignKey`); `CodegenCS.Models.DbSchema.Extractor` is the MSSQL/PostgreSQL reverse-engineering code behind `model dbschema extract`. `CodegenCS.Models.NSwagAdapter` just loads NSwag's `OpenApiDocument` from a file.

## Gotchas

- **Snapshot tests self-heal.** `BaseTest.Assert_That_Content_IsEqual_To_File` / `..._IsEqual_To_TestOutputFolder` *write* the expected file when it doesn't exist and then compare. A deleted/missing `*-TestsOutput/<TestName>/` folder means the test silently passes and records whatever the code currently emits — always verify those folders exist and diff them after changing writer behavior.
- Templates in tests are built from inline `FormattableString`s (see `Tools/Tests/BaseTest.cs`), so a compile error in a test template surfaces as `builderResult.ReturnCode != 0`, not as a C# build failure.
- `src/External/command-line-api` is a git submodule (a fork of `dotnet/command-line-api` published as `System.CommandLine 2.0.0-codegencs`). `build.ps1` reuses its prebuilt nupkgs from `artifacts/` if present and only rebuilds via `build-external.ps1` otherwise — that rebuild is slow.
- Debug builds are strong-named with `debug.snk` and rely on `InternalsVisibleTo` entries that hardcode the matching public key; adding a new test project that touches `internal` members means adding an `InternalsVisibleTo` for **both** keys.
- There is no CI (`.github/` only has `FUNDING.yml`); builds and tests are local-only and assume a Windows machine with Visual Studio.
- The repo root and a few `src/` folders contain untracked scratch artifacts (`EFCoreGenerator.cs`, `NSwagClient.cs/.dll`, `*.g.cs`, `* - Backup.csproj`, `*.csproj.bak`). They are not part of the build — don't treat them as sources.

## Docs

`docs/` has the deep-dives worth reading before changing writer semantics: `CodegenTextWriter.md`, `Indent-Control.md`, `Hybrid-Templates.md`, `CustomModels.md`. `README.md` is the user-facing manual (feature list + a long annotated quickstart). `docs/TODO-REORGANIZE.md` is an untracked scratch doc.
