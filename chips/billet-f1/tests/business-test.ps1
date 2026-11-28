param(
    [switch]$CompileOnly,
    [string]$ExpectedMagic,
    [string]$ExpectedWorkloadSha256,
    [string]$ExpectedScriptSha256,
    [string]$RunIdentity,
    [string]$DevicePath,
    [string]$InputPath,
    [string]$ExpectedInputSha256,
    [string]$TracePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$encoding = [Text.UTF8Encoding]::new($false, $true)
[Console]::OutputEncoding = $encoding
$vectorIds = @(
    'asymmetric', 'clipping', 'ties', 'stream_256', 'impulse_dc',
    'single_tone_attenuation', 'multi_tone_attenuation',
    'reload_low_to_high', 'reload_high_to_band', 'reload_band_to_asymmetric',
    'stream_4096', 'stream_16384'
)
$inputLimit = 2097152
$traceLimit = 1048576

function Assert-Pin([byte[]]$Bytes, [string]$Expected, [string]$Label) {
    if ($Expected -cnotmatch '^[0-9a-f]{64}$') { throw "Invalid SHA-256 pin for $Label" }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $actual = ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
    if ($actual -cne $Expected) { throw "$Label SHA-256 mismatch: $actual" }
}

function Get-Code($Value) {
    if (($Value -isnot [int] -and $Value -isnot [long]) -or $Value -lt 0 -or $Value -gt 65535) {
        throw 'Sample and coefficient inputs must be unsigned 16-bit integers'
    }
    return [System.UInt16]$Value
}

function Assert-Fields($Object, [string[]]$Fields, [string]$Label) {
    if ($Object -isnot [PSCustomObject]) { throw "Expected an object for $Label" }
    $names = @($Object.PSObject.Properties.Name)
    if ($names.Count -ne $Fields.Count) { throw "Incorrect field count for $Label" }
    foreach ($field in $Fields) {
        if ($names -cnotcontains $field) { throw "Missing $field in $Label" }
    }
}

function Read-Phase($Values, [int]$Minimum, [int]$Maximum, [string]$Label) {
    Assert-Fields $Values @('coefficients', 'samples') $Label
    if ($Values.coefficients -isnot [array] -or $Values.coefficients.Count -ne 32 -or
        $Values.samples -isnot [array] -or $Values.samples.Count -lt $Minimum -or
        $Values.samples.Count -gt $Maximum) {
        throw "Invalid phase dimensions for $Label"
    }
    [System.UInt16[]]$bank = @($Values.coefficients | ForEach-Object { Get-Code $_ })
    [System.UInt16[]]$samples = @($Values.samples | ForEach-Object { Get-Code $_ })
    return [BilletPhase]::new($bank, $samples)
}

try {
    $source = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'Workload.cs'))
    Assert-Pin ([IO.File]::ReadAllBytes($PSCommandPath)) $ExpectedScriptSha256 'business-test.ps1'
    Assert-Pin $source $ExpectedWorkloadSha256 'Workload.cs'
    Add-Type -TypeDefinition ($encoding.GetString($source)) -Language CSharp
    if ($CompileOnly) {
        [Console]::Write('{"passed":true,"compile_only":true,"hardware_access":false}')
        exit 0
    }

    if ($ExpectedMagic -cne '0x42494c4c45544631' -or
        [String]::IsNullOrWhiteSpace($RunIdentity) -or [String]::IsNullOrWhiteSpace($DevicePath) -or
        [String]::IsNullOrWhiteSpace($InputPath) -or [String]::IsNullOrWhiteSpace($TracePath)) {
        throw 'Missing or invalid Runtime workload bindings'
    }
    $inputLength = [IO.FileInfo]::new($InputPath).Length
    if ($inputLength -lt 1 -or $inputLength -gt $inputLimit) { throw 'Staged workload exceeds input budget' }
    $inputBytes = [IO.File]::ReadAllBytes($InputPath)
    if ($inputBytes.Length -ne $inputLength) { throw 'Staged workload changed while reading' }
    Assert-Pin $inputBytes $ExpectedInputSha256 'staged vectors'
    $payload = $encoding.GetString($inputBytes) | ConvertFrom-Json
    Assert-Fields $payload @('schema', 'workload_protocol', 'runs') 'staged envelope'
    if ((Get-Code $payload.schema) -ne 1 -or $payload.workload_protocol -isnot [string] -or
        $payload.workload_protocol -cne 'softreg-readback/v1' -or $payload.runs -isnot [array] -or
        $payload.runs.Count -ne 3) {
        throw 'Incorrect staged workload envelope'
    }

    $qualified = [Collections.Generic.List[object]]::new()
    foreach ($run in $payload.runs) {
        Assert-Fields $run @('vectors') 'run'
        if ($run.vectors -isnot [array] -or $run.vectors.Count -ne $vectorIds.Count) {
            throw 'Incorrect vector count'
        }
        $vectors = [Collections.Generic.List[object]]::new()
        for ($position = 0; $position -lt $vectorIds.Count; $position++) {
            $vector = $run.vectors[$position]
            Assert-Fields $vector @('id', 'inputs') 'vector'
            $id = $vectorIds[$position]
            if ($vector.id -isnot [string] -or $vector.id -cne $id) {
                throw "Expected vector $id at position $position"
            }
            $values = $vector.inputs
            [BilletPhase[]]$phases = @()
            if ($position -lt 3) {
                Assert-Fields $values @('c0', 'c1', 'c2', 'x0', 'x1', 'x2', 'x3') $id
                [System.UInt16[]]$bank = [System.UInt16[]]::new(32)
                for ($i = 0; $i -lt 3; $i++) { $bank[$i] = Get-Code $values."c$i" }
                [System.UInt16[]]$samples = @(0..3 | ForEach-Object { Get-Code $values."x$_" })
                $phases = @([BilletPhase]::new($bank, $samples))
            } elseif ($id.StartsWith('reload_', [StringComparison]::Ordinal)) {
                Assert-Fields $values @('phases') $id
                if ($values.phases -isnot [array] -or $values.phases.Count -ne 2) {
                    throw "Expected two ordered phases for $id"
                }
                $phases = @(
                    (Read-Phase $values.phases[0] 1 256 $id)
                    (Read-Phase $values.phases[1] 1 256 $id)
                )
            } else {
                $length = switch -CaseSensitive ($id) {
                    'stream_4096' { 4096 }
                    'stream_16384' { 16384 }
                    'impulse_dc' { 128 }
                    'multi_tone_attenuation' { 128 }
                    default { 256 }
                }
                $phases = @((Read-Phase $values $length $length $id))
            }
            $vectors.Add(@{id = $id; phases = $phases})
        }
        $qualified.Add(@{vectors = $vectors.ToArray()})
    }
    # Reserve the exact trace before MMIO; never overwrite a prior result.
    $traceFile = [IO.FileStream]::new($TracePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $result = [Collections.Generic.List[object]]::new()
        $comparisons = 0
        $device = [BilletBoard]::new($DevicePath, $ExpectedMagic)
        try {
            foreach ($run in $qualified) {
                $rows = [Collections.Generic.List[object]]::new()
                foreach ($vector in $run.vectors) {
                    $rows.Add($device.Run($vector.id, $vector.phases))
                    $comparisons++
                }
                $result.Add(@{vectors = $rows.ToArray()})
            }
            $trace = [ordered]@{
                workload_protocol = 'softreg-readback/v1'
                passed = $true
                hardware_access = $true
                run_identity = $RunIdentity
                device_path = $DevicePath
                input_sha256 = $ExpectedInputSha256
                expected_magic = $ExpectedMagic
                observed_magic = $device.ObservedMagic
                comparisons = $comparisons
                mismatches = 0
                comparison_scope = 'Register identity, protocol and counts; Runtime independently compares output_hex bytes'
                wall_time_scope = 'Sum of job intervals from start MMIO to observed done; excludes reset, bank load and metric reads'
                observations = $device.Observations
                runs = $result.ToArray()
            }
        } finally {
            $device.Dispose()
        }
        $json = ConvertTo-Json -InputObject $trace -Depth 12 -Compress
        $bytes = $encoding.GetBytes($json)
        if ($bytes.Length -gt $traceLimit) { throw 'Full trace exceeds the admitted transport budget' }
        $traceFile.Write($bytes, 0, $bytes.Length)
        $traceFile.Flush($true)
    } finally {
        $traceFile.Dispose()
    }
    [Console]::Write($json)
    exit 0
} catch {
    [Console]::Error.WriteLine($_.ToString())
    exit 1
}
