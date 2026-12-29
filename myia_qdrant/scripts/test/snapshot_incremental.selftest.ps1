<#
.SYNOPSIS
    Regression net for myia_qdrant/scripts/utilities/snapshot_incremental.py (incremental backup).

.DESCRIPTION
    Runs the tool's own selftest (synthetic archives + a real Qdrant snapshot when one is given)
    and returns its exit code. Deliberately thin: the checks live with the code they test, so a
    moved block breaks the selftest instead of silently escaping it.

    PS 5.1 AND PS 7: the tool is Python, so the only requirement is a python 3 on PATH.

.EXAMPLE
    pwsh -File myia_qdrant/scripts/test/snapshot_incremental.selftest.ps1
    pwsh -File myia_qdrant/scripts/test/snapshot_incremental.selftest.ps1 -Fixture d:\path\to\a.snapshot
#>
[CmdletBinding()]
param(
    [string]$Fixture = '',
    # empty by default on purpose: $PSScriptRoot is EMPTY inside a parameter default under
    # Windows PowerShell 5.1 (measured 29/12: Join-Path refused the empty string), so the path is
    # built in the body from $MyInvocation, which is set in both editions.
    [string]$Tool = ''
)

$ErrorActionPreference = 'Stop'

if (-not $Tool) { $Tool = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '..\utilities\snapshot_incremental.py' }
$toolPath = (Resolve-Path -LiteralPath $Tool).Path
if (-not (Test-Path -LiteralPath $toolPath)) { throw "tool not found: $toolPath" }

$pyArgs = @('-I', $toolPath, 'selftest')
if ($Fixture) {
    $fx = (Resolve-Path -LiteralPath $Fixture).Path
    $pyArgs += @('--fixture', $fx)
}

Write-Output "RUN python $($pyArgs -join ' ')"
$out = & python @pyArgs 2>&1
$code = $LASTEXITCODE
$out | ForEach-Object { Write-Output $_ }
Write-Output "EXIT $code"
if ($code -ne 0) { exit $code }
exit 0
