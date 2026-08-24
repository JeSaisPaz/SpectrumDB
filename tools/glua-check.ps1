<#
.SYNOPSIS
    Compile-and-lint gate for SpectrumDB's GLua sources.

.DESCRIPTION
    Runs two passes over the addon:

      1. glualint -- the GLua parser (FPtje/GLuaFixer). This is the authoritative
         syntax gate: it understands GLua's extensions (//, /* */, !, &&, ||, !=,
         continue) and, crucially, REJECTS Lua 5.2 gotos and labels, which GMod's
         LuaJIT 2.0.4 cannot compile.

      2. luajit -b -- bytecode compilation on the same VM family GMod ships.
         Catches anything that parses but will not compile.

    Both tools are expected on PATH (installed to
    C:\Users\Louis\Tools\glua-toolchain\bin\mingw64). Override with -LuaJit /
    -GluaLint if they live elsewhere.

.PARAMETER Tests
    Also run the spec suite on LuaJIT (tools/glua_runner.lua).
#>
[CmdletBinding()]
param(
    [string] $LuaJit    = 'luajit',
    [string] $GluaLint  = 'glualint',
    [switch] $Tests
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
Push-Location $repoRoot

# Addon source only. tests/ mocks the GMod environment and runs outside it, so it
# is deliberately excluded from the GLua conventions gate.
$sourceDirs = @(
    'lua',
    'spectrumdb-adminlog',
    'spectrumdb-economy',
    'spectrumdb-playerstats',
    'spectrumdb-serverlog'
)

$failures = 0

try {
    Write-Host '== glualint (GLua syntax + conventions) ==' -ForegroundColor Cyan
    & $GluaLint --config (Join-Path $repoRoot 'glualint.json') lint @sourceDirs
    if ($LASTEXITCODE -ne 0) {
        $failures++
        Write-Host 'glualint reported issues.' -ForegroundColor Red
    } else {
        Write-Host 'glualint: clean.' -ForegroundColor Green
    }

    Write-Host ''
    Write-Host '== luajit -b (Lua 5.1 bytecode compilation) ==' -ForegroundColor Cyan
    $scratch = [System.IO.Path]::GetTempFileName()
    $compiled = 0
    foreach ($dir in $sourceDirs) {
        foreach ($file in Get-ChildItem -Path $dir -Filter '*.lua' -Recurse -File) {
            $output = & $LuaJit -b $file.FullName $scratch 2>&1
            if ($LASTEXITCODE -ne 0) {
                $failures++
                Write-Host ("FAIL {0}" -f $file.FullName) -ForegroundColor Red
                Write-Host ($output -join [Environment]::NewLine)
            } else {
                $compiled++
            }
        }
    }
    Remove-Item $scratch -Force -ErrorAction SilentlyContinue
    if ($failures -eq 0) {
        Write-Host ("luajit: {0} files compiled." -f $compiled) -ForegroundColor Green
    }

    if ($Tests) {
        Write-Host ''
        Write-Host '== spec suite on LuaJIT ==' -ForegroundColor Cyan
        & $LuaJit (Join-Path $repoRoot 'tools/glua_runner.lua') $repoRoot
        if ($LASTEXITCODE -ne 0) { $failures++ }
    }
}
finally {
    Pop-Location
}

if ($failures -gt 0) { exit 1 }
Write-Host ''
Write-Host 'GLua check passed.' -ForegroundColor Green
