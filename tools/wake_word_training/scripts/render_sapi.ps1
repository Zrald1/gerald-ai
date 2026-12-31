<#
render_sapi.ps1 — deterministic Windows SAPI corpus renderer (16 kHz / 16-bit / mono PCM WAV).

Internal training tooling. It drives the locally installed Windows speech voices through SAPI 5;
nothing here is user-facing, so the voice names are allowed to appear.

    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/render_sapi.ps1 -Jobs <jobs.tsv>

Jobs file: TAB-separated, one job per line, no header:

    <out.wav> TAB <voice-name> TAB <text-or-SAPI-XML>

`<voice-name>` is the voice's short name as printed by `-ListVoices` (e.g. `Microsoft Zira
Desktop`). Rows whose output file already exists AND is a non-empty WAV are skipped, so the
generator is resumable: kill it, rerun it, only the missing clips are rendered.

Output format is SAPI `SAFT16kHz16BitMono` (SpAudioFormat.Type = 18), so there is no resampling
step and the corpus is reproducible byte-for-byte on the same machine.

`-ListVoices` prints `short-name<TAB>lang-id<TAB>gender<TAB>age` per installed voice and exits.
#>
param(
    [string]$Jobs,
    [switch]$ListVoices
)

$ErrorActionPreference = "Stop"

$voice = New-Object -ComObject SAPI.SpVoice
$voices = $voice.GetVoices()

function Get-ShortName($token) {
    $n = $null
    try { $n = $token.GetAttribute("Name") } catch {}
    if (-not $n) { $n = $token.GetDescription() }
    return $n
}

if ($ListVoices) {
    for ($i = 0; $i -lt $voices.Count; $i++) {
        $t = $voices.Item($i)
        $lang = ""; $gender = ""; $age = ""
        try { $lang = $t.GetAttribute("Language") } catch {}
        try { $gender = $t.GetAttribute("Gender") } catch {}
        try { $age = $t.GetAttribute("Age") } catch {}
        Write-Output ("{0}`t{1}`t{2}`t{3}" -f (Get-ShortName $t), $lang, $gender, $age)
    }
    exit 0
}

if (-not $Jobs) { throw "no -Jobs file given (or pass -ListVoices)" }

$fmt = New-Object -ComObject SAPI.SpAudioFormat
$fmt.Type = 18   # SAFT16kHz16BitMono

$byName = @{}
for ($i = 0; $i -lt $voices.Count; $i++) {
    $t = $voices.Item($i)
    $byName[(Get-ShortName $t)] = $i
    $byName[$t.GetDescription()] = $i
}

$rendered = 0
$skipped = 0
$failed = 0

foreach ($line in [System.IO.File]::ReadAllLines($Jobs)) {
    if (-not $line.Trim()) { continue }
    $parts = $line -split "`t", 3
    if ($parts.Count -lt 3) { throw "bad job line: $line" }
    $out = $parts[0]
    $voiceName = $parts[1]
    $text = $parts[2]

    if ((Test-Path $out) -and ((Get-Item $out).Length -gt 44)) { $skipped++; continue }

    $idx = $byName[$voiceName]
    if ($null -eq $idx) { throw "voice not installed: $voiceName" }
    $voice.Voice = $voices.Item($idx)

    $dir = Split-Path -Parent $out
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if (Test-Path $out) { Remove-Item $out -Force }

    $fs = New-Object -ComObject SAPI.SpFileStream
    $fs.Format = $fmt
    # 3 = SSFMCreateForWrite, 0 = not a trusted format
    $fs.Open($out, 3, $false)
    $voice.AudioOutputStream = $fs
    try {
        if ($text.StartsWith("<")) {
            # 8 = SVSFIsXML
            [void]$voice.Speak($text, 8)
        } else {
            [void]$voice.Speak($text, 0)
        }
        $rendered++
    } catch {
        $failed++
        Write-Warning "render failed: $out : $_"
    } finally {
        $fs.Close()
    }
}

Write-Output ("rendered {0}, skipped {1}, failed {2}" -f $rendered, $skipped, $failed)
