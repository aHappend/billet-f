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

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$encoding = [Text.UTF8Encoding]::new($false, $true)
[Console]::OutputEncoding = $encoding

function Assert-BytesHash([byte[]]$Bytes, [string]$Expected, [string]$Name) {
    if ($Expected -notmatch '\A[0-9a-fA-F]{64}\z') {
        throw "Missing or invalid SHA-256 pin for $Name"
    }
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $actual = [BitConverter]::ToString($hasher.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant()
        if ($actual -ne $Expected) {
            throw "$Name SHA-256 mismatch: got $actual"
        }
    } finally {
        $hasher.Dispose()
    }
}

try {
    Assert-BytesHash ([IO.File]::ReadAllBytes($PSCommandPath)) $ExpectedScriptSha256 'business script'
    $source = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'Workload.cs'))
    Assert-BytesHash $source $ExpectedWorkloadSha256 'workload companion'
    Add-Type -TypeDefinition ($encoding.GetString($source)) -ReferencedAssemblies @(
        'System.dll', 'System.Runtime.Serialization.dll', 'System.Xml.dll'
    )
    if ($CompileOnly) {
        [Console]::WriteLine('{"workload_protocol":"softreg-readback/v1","passed":true,"hardware_access":false}')
        exit 0
    }
    if ([string]::IsNullOrWhiteSpace($RunIdentity) -or [string]::IsNullOrWhiteSpace($TracePath)) {
        throw 'Missing managed run identity or exclusive trace path'
    }
    $inputData = [IO.File]::ReadAllBytes($InputPath)
    Assert-BytesHash $inputData $ExpectedInputSha256 'staged input'
    $trace = [BilletRetrievalWorkload]::Run($inputData, $ExpectedInputSha256, $ExpectedMagic, $RunIdentity, $DevicePath)
    $bytes = $encoding.GetBytes($trace)
    $destination = [IO.File]::Open($TracePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        $destination.Write($bytes, 0, $bytes.Length)
    } finally {
        $destination.Dispose()
    }
    [Console]::Write($trace)
    exit 0
} catch {
    [Console]::Error.WriteLine($_.Exception.ToString())
    exit 1
}
