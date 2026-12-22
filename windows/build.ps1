<#
.SYNOPSIS
  Builds CokacRemote Viewer for Windows into windows/build/CokacRemoteViewer.

.DESCRIPTION
  Needs nothing installed: it uses the C# compiler that is part of Windows (.NET Framework
  4.8) and downloads the WebView2 SDK, checked against the hash below, on the first build.

.PARAMETER Test
  Also builds and runs the unit tests.

.PARAMETER Package
  Also writes the ZIP and SHA256SUMS.txt to dist/.
#>
[CmdletBinding()]
param([switch]$Test, [switch]$Package)

$ErrorActionPreference = 'Stop'
$WebView2Version = '1.0.4402.50'
$WebView2Sha512 = '424rmGU0W+m74G3HM6s+MvPDZa8hGdIsU87vRgVDkzKg67q5Hp2t7quzdEXWqh1KkofUHkcgwHj2dZts1fDR0Q=='

$windows = $PSScriptRoot
$root = Split-Path -Parent $windows
$build = Join-Path $windows 'build'
$app = Join-Path $build 'CokacRemoteViewer'
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$utf8 = New-Object Text.UTF8Encoding $false
New-Item -ItemType Directory -Force $app | Out-Null

function Invoke-Csc([string[]]$Arguments) {
    & $csc /nologo /utf8output /codepage:65001 /optimize+ /warnaserror+ /platform:x64 $Arguments
    if ($LASTEXITCODE -ne 0) { throw 'Compilation failed' }
}

function Get-WebView2 {
    $folder = Join-Path $windows ".deps\webview2-$WebView2Version"
    if (Test-Path "$folder\lib") { return $folder }
    New-Item -ItemType Directory -Force "$windows\.deps" | Out-Null
    $archive = "$folder.zip"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $url = "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/$WebView2Version/microsoft.web.webview2.$WebView2Version.nupkg"
    (New-Object Net.WebClient).DownloadFile($url, $archive)
    $sha = [Security.Cryptography.SHA512]::Create()
    $actual = [Convert]::ToBase64String($sha.ComputeHash([IO.File]::ReadAllBytes($archive)))
    if ($actual -cne $WebView2Sha512) { throw "The WebView2 SDK does not have the expected hash: $actual" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $folder)
    return $folder
}

# The page scripts are shared with the Mac app: take them out of the Swift sources.
function Get-SwiftString([string]$File, [string]$Name) {
    $text = [IO.File]::ReadAllText((Join-Path $root "Sources\CokacRemoteViewer\$File"))
    $match = [regex]::Match($text, "(?s)static let $Name = (#?)`"`"`"\r?\n(.*?)\r?\n *`"`"`"\1\r?\n")
    if (-not $match.Success) { throw "$Name not found in $File" }
    $value = $match.Groups[2].Value
    if (-not $match.Groups[1].Value -and $value.Contains('\')) { throw "$Name in $File has Swift escapes" }
    return $value
}
$page = [IO.File]::ReadAllText("$windows\src\page.js")
$page = $page.Replace('/*STREAM_MONITOR*/', (Get-SwiftString 'StreamMonitor.swift' 'script'))
$page = $page.Replace('/*CLIPBOARD*/', (Get-SwiftString 'ViewerController.swift' 'clipboardScript'))
$page = $page.Replace('/*STATE*/', (Get-SwiftString 'ViewerController.swift' 'stateScript'))
[IO.File]::WriteAllText("$build\page.js", $page, $utf8)

[xml]$plist = [IO.File]::ReadAllText("$root\Packaging\Info.plist") -replace '<!DOCTYPE[^>]*>', ''
$keys = @($plist.plist.dict.ChildNodes)
function Get-PlistValue([string]$Name) {
    for ($i = 0; $i -lt $keys.Count; $i += 2) { if ($keys[$i].InnerText -eq $Name) { return $keys[$i + 1].InnerText } }
    throw "$Name not found in Info.plist"
}
$version = Get-PlistValue 'CFBundleShortVersionString'
$number = "$version.$(Get-PlistValue 'CFBundleVersion')"
[IO.File]::WriteAllText("$build\Version.cs", @"
[assembly: System.Reflection.AssemblyVersion("$number")]
[assembly: System.Reflection.AssemblyFileVersion("$number")]
[assembly: System.Reflection.AssemblyInformationalVersion("$version")]
"@, $utf8)

if ($Test) {
    Invoke-Csc @('/target:exe', "/out:$build\UnitTests.exe", '/r:System.Web.Extensions.dll',
        "$windows\tests\UnitTests.cs", "$windows\src\KeyMap.cs", "$windows\src\KeyRouter.cs",
        "$windows\src\HostAddress.cs", "$windows\src\Log.cs", "$windows\src\PageBridge.cs")
    & "$build\UnitTests.exe"
    if ($LASTEXITCODE -ne 0) { throw 'Unit tests failed' }
}

$sdk = Get-WebView2
$core = "$sdk\lib\net462\Microsoft.Web.WebView2.Core.dll"
$forms = "$sdk\lib\net462\Microsoft.Web.WebView2.WinForms.dll"
Invoke-Csc (@('/target:winexe', "/out:$app\CokacRemoteViewer.exe",
    '/r:System.Web.Extensions.dll', "/r:$core", "/r:$forms",
    "/win32icon:$windows\CokacRemoteViewer.ico", "/win32manifest:$windows\src\app.manifest",
    "/resource:$build\page.js,page.js", "$build\Version.cs") + (Get-ChildItem "$windows\src\*.cs").FullName)
Copy-Item "$windows\src\app.config" "$app\CokacRemoteViewer.exe.config"
Copy-Item $core, $forms, "$sdk\runtimes\win-x64\native\WebView2Loader.dll", "$root\LICENSE" $app
Copy-Item "$sdk\LICENSE.txt" "$app\WebView2-LICENSE.txt"
Write-Host "Built $app ($version)"

if ($Package) {
    $dist = Join-Path $root 'dist'
    New-Item -ItemType Directory -Force $dist | Out-Null
    $zip = "$dist\CokacRemoteViewer-$version-windows-x64.zip"
    Compress-Archive -Force $app $zip
    $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText("$dist\SHA256SUMS-windows.txt", "$hash  $(Split-Path -Leaf $zip)`n", $utf8)
    Write-Host "Packaged $zip"
}
