#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path $PSScriptRoot
$feed = Join-Path $root 'artifacts/packages'
$spec = [xml](Get-Content -Raw -LiteralPath "$root/AurorisNet.ImageGallery.FFmpeg.nuspec")
$version = $spec.package.metadata.version
# The package carries the version of the FFmpeg release it holds. A release with two numbers gets a third, as
# automation/Update-Upstream.ps1 gives it.
$pins = Get-Content -Raw -LiteralPath "$root/build/inputs.json" | ConvertFrom-Json -AsHashtable
$release = $pins.ffmpeg.version
$expectedVersion = if ($release.Split('.').Count -eq 2) { "$release.0" } else { $release }
if ($version -ne $expectedVersion) { throw "Package version $version does not match the pinned FFmpeg $release." }
$testDir = Join-Path $root ('artifacts/test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testDir)
Copy-Item -LiteralPath "$PSScriptRoot/Consumer.csproj" -Destination $testDir

# Reads the names from a list that FFmpeg prints, such as -decoders: the second word of each line below the rule.
function Get-ListedName([string[]] $report) {
    $listed = $false
    foreach ($line in $report) {
        if ($line -match '^\s*-+\s*$') { $listed = $true }
        elseif ($listed -and $line.Trim()) { ($line.Trim() -split '\s+')[1] }
    }
}

# Resolve the package under test exclusively from this build. An earlier copy in the
# global NuGet cache or the public feed could otherwise mask missing package assets.
$config = [xml]@'
<configuration>
  <packageSources>
    <clear />
    <add key="candidate" value="." />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
  <packageSourceMapping>
    <packageSource key="candidate"><package pattern="AurorisNet.ImageGallery.FFmpeg" /></packageSource>
    <packageSource key="nuget.org"><package pattern="*" /></packageSource>
  </packageSourceMapping>
</configuration>
'@
$config.configuration.packageSources.add[0].value = $feed
$config.Save("$testDir/NuGet.Config")
dotnet restore "$testDir/Consumer.csproj" --configfile "$testDir/NuGet.Config" --packages "$testDir/packages" `
    --disable-build-servers "-p:GalleryFFmpegVersion=$version"
dotnet publish "$testDir/Consumer.csproj" --no-restore --disable-build-servers -c Release `
    -p:UseSharedCompilation=false "-p:GalleryFFmpegVersion=$version" -o "$testDir/publish"

# The package copies its files to the build output as well as to the publish output.
$expected = Get-ChildItem -File -LiteralPath "$root/artifacts/native/win-x64"
foreach ($output in 'publish/ffmpeg', 'bin/Release/net10.0/ffmpeg') {
    $actual = Get-ChildItem -File -LiteralPath (Join-Path $testDir $output)
    if (Compare-Object $expected.Name $actual.Name) { throw "The files in $output differ from the native build." }
    foreach ($file in $expected) {
        if ((Get-FileHash -LiteralPath $file.FullName).Hash -ne (Get-FileHash -LiteralPath (Join-Path $testDir "$output/$($file.Name)")).Hash) {
            throw "$output/$($file.Name) differs from the native build."
        }
    }
}

# The licence asks that the sources travel with the binaries. The archive that a release attaches must hold the build
# scripts and every source that build/inputs.json pins.
$archive = [IO.Compression.ZipFile]::OpenRead("$root/artifacts/ffmpeg-$release-sources.zip")
try { $entries = $archive.Entries.FullName } finally { $archive.Dispose() }
$required = @('LICENSE.txt', 'README.md', 'build/Build-Native.ps1', 'build/build-native.sh', 'build/inputs.json', "sources/ffmpeg-$release.tar.xz")
foreach ($name in @($pins.sourcePackages.Keys) + @($pins.otherSources.Keys)) { $required += "sources/$name" }
$missing = $required | Where-Object { $_ -notin $entries }
if ($missing) { throw "The source archive lacks $missing." }
Write-Host 'Passed package files and sources'

$tools = Join-Path $testDir 'publish/ffmpeg'
$ffmpeg = Join-Path $tools 'ffmpeg.exe'
$ffprobe = Join-Path $tools 'ffprobe.exe'
# Windows looks for a tool's libraries in the tool's folder, then in the system folders, then along PATH. With PATH cut
# down to the system folder, a library that the package lacks cannot be found in some other program's folder.
$path = $env:PATH
$env:PATH = Join-Path $env:SystemRoot 'System32'
try {
    # Each tool names the FFmpeg release it was built from in the first line of its version report.
    foreach ($tool in $ffmpeg, $ffprobe) {
        $report = & $tool -hide_banner -version
        if ($report[0] -notlike "* version $release Copyright*") { throw "$tool is not FFmpeg $release. It reports: $($report[0])" }
    }

    # The gallery gives these tools files that it did not make, so what they can open is part of what the package
    # promises: local files only, in the two container families and five codecs that README.md names.
    $protocols = ((& $ffmpeg -hide_banner -protocols).Trim() | Where-Object { $_ }) -join ' '
    if ($protocols -cne 'Supported file protocols: Input: file Output: file') { throw "Unexpected protocols: $protocols" }
    $demuxers = (Get-ListedName (& $ffmpeg -hide_banner -demuxers) | Sort-Object) -join ' '
    if ($demuxers -cne 'matroska,webm mov,mp4,m4a,3gp,3g2,mj2') { throw "Unexpected demuxers: $demuxers" }
    $decoders = (Get-ListedName (& $ffmpeg -hide_banner -decoders) | Sort-Object) -join ' '
    if ($decoders -cne 'h264 hevc libdav1d vp8 vp9') { throw "Unexpected decoders: $decoders" }
    Write-Host 'Passed version and components'

    # The gallery tells a file that is not a video from a failure by FFmpeg's "invalid data" error. FFprobe reports it
    # in its JSON and FFmpeg exits with it.
    $invalidData = -1094995529
    $notVideo = "$root/AurorisNet.ImageGallery.FFmpeg.nuspec"
    $PSNativeCommandUseErrorActionPreference = $false
    $probed = & $ffprobe -v error -select_streams V:0 -show_error -show_entries 'stream=width,height,coded_width,duration:format=duration:error=code' -of json -i $notVideo 2>$null | ConvertFrom-Json
    $probeExit = $LASTEXITCODE
    & $ffmpeg -v error -nostdin -abort_on empty_output -i $notVideo -map 0:V:0 -frames:v 1 -c:v png -f image2 -update 1 "$testDir/not-video.png" 2>$null
    $convertExit = $LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $true
    if ($probeExit -eq 0 -or $probed.error.code -ne $invalidData -or $convertExit -ne $invalidData) {
        throw "Unexpected errors for a file that is not a video: FFprobe exit $probeExit with code $($probed.error.code), FFmpeg exit $convertExit."
    }
    Write-Host 'Passed unsupported input'

    $codecs = @()
    $seeked = $false
    foreach ($sample in Get-ChildItem -File -LiteralPath "$PSScriptRoot/samples") {
        $source = $sample.FullName
        $metadata = & $ffprobe -v error -select_streams V:0 -show_entries 'stream=codec_name,width,height,duration:format=duration' -of json -i $source | ConvertFrom-Json
        if ($metadata.streams.Count -ne 1 -or $metadata.streams[0].width -le 0) { throw "Cannot probe $sample" }
        # Each sample is named after the codec of its video.
        $codecs += $metadata.streams[0].codec_name
        if ($metadata.streams[0].codec_name -ne $sample.BaseName) { throw "$sample holds $($metadata.streams[0].codec_name) video." }
        # Like the gallery, start ten seconds in, or at the beginning of a video too short for a 15 second preview from there.
        $duration = [double]($metadata.streams[0].duration ?? $metadata.format.duration ?? 0)
        $start = if (10 + 15 -gt $duration) { 0 } else { 10 }
        $preview = "$testDir/$($sample.BaseName)-preview.mp4"
        $icon = "$testDir/$($sample.BaseName)-icon.png"
        & $ffmpeg -v error -nostdin -abort_on empty_output -ss $start -i $source -map 0:V:0 -t 15 -an `
            -vf 'scale=260:-2' -c:v libx264 -pix_fmt yuv420p -b:v 60k -f mp4 $preview
        & $ffmpeg -v error -nostdin -abort_on empty_output -i $source -map 0:V:0 `
            -vf 'trim=end_frame=10,scale=100:-1,reverse' -frames:v 1 -c:v png -f image2 -update 1 $icon
        $made = & $ffprobe -v error -show_entries 'stream=codec_name,width,height,pix_fmt:format=duration' -of json $preview | ConvertFrom-Json
        $streams = $made.streams
        if ($streams.Count -ne 1 -or $streams[0].codec_name -ne 'h264' -or $streams[0].pix_fmt -ne 'yuv420p' -or $streams[0].width -ne 260) {
            throw "Unexpected preview for $sample"
        }
        if ($sample.BaseName -eq 'hevc' -and $streams[0].height -le $streams[0].width) { throw 'Lost portrait rotation' }
        # A preview that starts ten seconds in shows that seeking and trimming work: it runs for the 15 seconds asked for.
        if ($start) {
            $seeked = $true
            if ([Math]::Abs([double]$made.format.duration - 15) -gt 1) { throw "The preview of $sample runs for $($made.format.duration) seconds, not 15." }
        }
        $bytes = [IO.File]::ReadAllBytes($icon)
        if ($bytes.Length -lt 24 -or [Convert]::ToHexString($bytes,0,8) -ne '89504E470D0A1A0A' -or
            [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($bytes, 16)) -ne 100) { throw "Unexpected PNG icon for $sample" }
        Write-Host "Passed $($sample.Name)"
    }
    # docs/developing.md promises a sample for every supported codec, and one of them must be long enough to seek in.
    if (Compare-Object $codecs 'av1', 'h264', 'hevc', 'vp8', 'vp9') { throw "The samples cover $codecs, not the five supported codecs." }
    if (!$seeked) { throw 'No sample is long enough for a preview that starts ten seconds in.' }
} finally {
    $env:PATH = $path
}
