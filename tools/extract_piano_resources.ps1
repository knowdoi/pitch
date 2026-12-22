param(
  [string]$ApkPath = 'C:\Users\Dream\Desktop\pitch\2.2.0.apk',
  [string]$Aapt2Path = 'C:\Users\Dream\AppData\Local\Android\Sdk\build-tools\36.1.0\aapt2.exe',
  [string]$Destination = 'C:\Users\Dream\Desktop\pitch\pitch\entry\src\main\resources\rawfile\piano'
)

$ErrorActionPreference = 'Stop'
$expectedApkSha256 = 'F06590C6B61DCF44231CF62C9C0F91F52659F1AFE6D5172F584626EF3D7B1667'

if (-not (Test-Path -LiteralPath $ApkPath -PathType Leaf)) {
  throw "APK not found: $ApkPath"
}
if (-not (Test-Path -LiteralPath $Aapt2Path -PathType Leaf)) {
  throw "aapt2 not found: $Aapt2Path"
}

$actualApkSha256 = (Get-FileHash -LiteralPath $ApkPath -Algorithm SHA256).Hash
if ($actualApkSha256 -ne $expectedApkSha256) {
  throw "Unexpected APK SHA-256: $actualApkSha256"
}

$resourceLines = & $Aapt2Path dump resources $ApkPath
$resourceMap = @{}
$pendingResourceName = $null
foreach ($line in $resourceLines) {
  if ($line -match '^\s*resource\s+0x[0-9a-fA-F]+\s+raw/(p(?:0[1-9]|[1-8][0-9]))\s*$') {
    $pendingResourceName = $Matches[1]
    continue
  }
  if ($null -ne $pendingResourceName -and
    $line -match '^\s*\(\)\s+\(file\)\s+([^\s]+)(?:\s+type=.*)?\s*$') {
    $resourceMap[$pendingResourceName] = $Matches[1]
    $pendingResourceName = $null
  }
}
if ($resourceMap.Count -ne 88) {
  throw "Expected 88 piano resources, found $($resourceMap.Count)"
}

New-Item -ItemType Directory -Path $Destination -Force | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($ApkPath)
$manifestEntries = @()
try {
  for ($resourceIndex = 1; $resourceIndex -le 88; $resourceIndex++) {
    $resourceName = 'p{0:D2}' -f $resourceIndex
    $sourceEntryName = [string]$resourceMap[$resourceName]
    $sourceEntry = $archive.GetEntry($sourceEntryName)
    if ($null -eq $sourceEntry) {
      throw "APK member missing for ${resourceName}: $sourceEntryName"
    }
    $destinationPath = Join-Path $Destination ($resourceName + '.ogg')
    $sourceStream = $sourceEntry.Open()
    try {
      $destinationStream = [System.IO.File]::Open(
        $destinationPath,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None)
      try {
        $sourceStream.CopyTo($destinationStream)
        $destinationStream.Flush($true)
      } finally {
        $destinationStream.Dispose()
      }
    } finally {
      $sourceStream.Dispose()
    }

    $midi = 20 + $resourceIndex
    $pitchClasses = @('C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B')
    $noteName = $pitchClasses[$midi % 12] + ([Math]::Floor($midi / 12) - 1).ToString()
    $sourceKey = if ($noteName.Contains('#')) {
      '#' + $noteName.Replace('#', '')
    } else {
      $noteName
    }
    $manifestEntries += [ordered]@{
      index = $resourceIndex
      midi = $midi
      noteName = $noteName
      sourceKey = $sourceKey
      androidResource = 'raw/' + $resourceName
      apkMember = $sourceEntryName
      harmonyRawfile = 'piano/' + $resourceName + '.ogg'
      byteLength = (Get-Item -LiteralPath $destinationPath).Length
      sha256 = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
  }
} finally {
  $archive.Dispose()
}

$manifest = [ordered]@{
  schemaVersion = 1
  sourceApk = '2.2.0.apk'
  sourcePackage = 'hc.kaleido.pitchanalyzer'
  sourceVersion = '2.2.0'
  sourceApkSha256 = $actualApkSha256.ToLowerInvariant()
  usage = 'local-development-learning-only'
  keyRange = 'A0-C8'
  keyCount = 88
  maxConcurrentStreamsObserved = 10
  entries = $manifestEntries
}
$manifestPath = Join-Path $Destination 'piano-map.json'
$json = $manifest | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($manifestPath, $json + [Environment]::NewLine,
  [System.Text.UTF8Encoding]::new($false))

Write-Output "Extracted 88 piano OGG resources to $Destination"
Write-Output "Manifest: $manifestPath"
