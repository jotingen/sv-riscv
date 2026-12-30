param(
   [string[]]$Suite = @('rv32ui', 'rv32um', 'rv32ua', 'rv32uc', 'rv32mi', 'rv32si'),
   [string]$Test = '*',
   [string]$Gcc = $env:RISCV_GCC,
   [ValidateSet('Verilator', 'Questa')]
   [string]$Simulator = 'Verilator',
   # Verilator only: dump a VCD of each test next to its log.
   [switch]$Waves,
   [switch]$Fpu,
   [switch]$FetchLines,
   # Buffer stores to the test memory in the post-commit store buffer.
   [switch]$StoreBuffer,
   # Disable pipelined RAM reads, so every load waits for the ROB head.
   [switch]$NoRamReads,
   # Cache the test memory in L1I/L1D caches of this many 16-byte lines (0 disables).
   [int]$L1Lines = 0,
   # Exercise the SoC's pipelined drain with the watchdog disabled.
   [switch]$PipelinedStores
)

# Builds riscv-tests p-environment programs with a bare-metal RISC-V GCC, linked at the
# core reset vector, and runs each with dv\tb\riscv_tests_tb.sv in Verilator (the
# model shared with util\run-coremark.py) or Questa.

$ErrorActionPreference = 'Stop'
$fpSuites = @('rv32uf', 'rv32ud')
$Fpu = $Fpu -or ($Suite | Where-Object { $_ -in $fpSuites })
if ($PipelinedStores -and (!$StoreBuffer -or !$L1Lines)) {
   throw 'PipelinedStores requires StoreBuffer and L1Lines.'
}
$root = Split-Path -Parent $PSScriptRoot
$testsRoot = Join-Path $root 'vendor\riscv-tests'

# Tests that need features the core does not implement.
$skip = @{
   'rv32mi-breakpoint' = 'Sdtrig trigger module'
   'rv32mi-instret_overflow' = 'Smcntrpmf/hpm counter overflow'
   'rv32mi-pmpaddr' = 'PMP'
   'rv32ui-ma_data' = 'hardware misaligned loads/stores (the core traps; firmware emulates)'
}

if (-not (Test-Path (Join-Path $testsRoot 'env\p\riscv_test.h'))) {
   throw 'riscv-tests is missing; run: git submodule update --init --depth 1 --recursive vendor/riscv-tests'
}
if (-not $Gcc) {
   foreach ($name in @('riscv-none-elf-gcc', 'riscv64-unknown-elf-gcc', 'riscv32-unknown-elf-gcc')) {
      $found = Get-Command $name -ErrorAction SilentlyContinue
      if ($found) {
         $Gcc = $found.Source
         break
      }
   }
}
if (-not $Gcc -and $env:LOCALAPPDATA) {
   $Gcc = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'xPacks') -Directory -Filter 'xpack-riscv-none-elf-gcc-*' `
      -ErrorAction SilentlyContinue | Sort-Object Name -Descending |
      ForEach-Object { Join-Path $_.FullName 'bin\riscv-none-elf-gcc.exe' } |
      Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $Gcc -or -not (Test-Path $Gcc)) {
   throw 'RISC-V GCC was not found. Put riscv-none-elf-gcc on PATH, set RISCV_GCC, or pass -Gcc.'
}
$prefix = $Gcc -replace 'gcc(\.exe)?$', ''
$objcopy = "${prefix}objcopy"
$nm = "${prefix}nm"

$questaBin = $null
if ($Simulator -eq 'Verilator') {
   # Skip Questa discovery.
} elseif ($env:QUESTA_HOME) {
   $questaBin = Join-Path $env:QUESTA_HOME 'win64'
} else {
   $vlog = Get-Command 'vlog.exe' -ErrorAction SilentlyContinue
   if ($vlog) {
      $questaBin = Split-Path -Parent $vlog.Source
   } else {
      $alteraRoot = Join-Path $env:SystemDrive 'altera'
      if (Test-Path $alteraRoot) {
         foreach ($version in Get-ChildItem $alteraRoot -Directory | Sort-Object Name -Descending) {
            $candidate = Join-Path $version.FullName 'questa_fse\win64'
            if (Test-Path (Join-Path $candidate 'vlog.exe')) {
               $questaBin = $candidate
               break
            }
         }
      }
   }
}
if ($Simulator -eq 'Questa' -and (-not $questaBin -or -not (Test-Path (Join-Path $questaBin 'vsim.exe')))) {
   throw 'Questa was not found. Set QUESTA_HOME to the Questa installation directory.'
}
if ($Waves -and $Simulator -ne 'Verilator') {
   throw 'The Waves option is only supported with Verilator.'
}
if (-not $env:SALT_LICENSE_SERVER) {
   $env:SALT_LICENSE_SERVER = [Environment]::GetEnvironmentVariable('SALT_LICENSE_SERVER', 'User')
}

$workDir = Join-Path $root 'dv\sim\riscv-tests'
$buildDir = Join-Path $workDir 'build'
New-Item -ItemType Directory -Force -Path $buildDir | Out-Null

# The p environment expects RAM at 0x80000000; this core resets to RESET_PC (0x200).
# Tests that align .text.init further are reached through a harness JAL trampoline.
$linkScript = Join-Path $buildDir 'link.ld'
@'
OUTPUT_ARCH( "riscv" )
ENTRY(_start)

SECTIONS
{
  . = 0x200;
  .text.init : { *(.text.init) }
  . = ALIGN(0x1000);
  .tohost : { *(.tohost) }
  . = ALIGN(0x1000);
  .text : { *(.text) }
  . = ALIGN(0x1000);
  .data : { *(.data) }
  .bss : { *(.bss) }
  _end = .;
}
'@ | Set-Content -Encoding ascii $linkScript

$programs = @()
foreach ($suiteName in $Suite) {
   $makefrag = Join-Path $testsRoot "isa\$suiteName\Makefrag"
   if (-not (Test-Path $makefrag)) {
      throw "Unknown riscv-tests suite: $suiteName"
   }
   $text = (Get-Content $makefrag -Raw) -replace '\\\r?\n', ' '
   if ($text -notmatch "(?m)^${suiteName}_sc_tests\s*=\s*(.*)$") {
      throw "No test list found in $makefrag"
   }
   $march = 'rv32ima'
   if ($Fpu) { $march += 'fd' }
   if ($suiteName -eq 'rv32uc') { $march += 'c' }
   $march += '_zicsr_zifencei'
   foreach ($name in ($Matches[1].Trim() -split '\s+')) {
      if ($name -notlike $Test) { continue }
      $id = "$suiteName-$name"
      $elf = Join-Path $buildDir "$id.elf"
      $hex = Join-Path $buildDir "$id.hex"
      $testIncludes = @()
      if ($id -eq 'rv32si-dirty') {
         # The test constructs a megapage PTE using DRAM_BASE, while this
         # harness links and backs RAM at zero instead of 0x80000000.
         $dramHeader = Join-Path $buildDir 'dirty-dram-base.h'
         @'
#include "../encoding.h"
#undef DRAM_BASE
#define DRAM_BASE 0
'@ | Set-Content -Encoding ascii $dramHeader
         $testIncludes = @('-include', $dramHeader)
      }
      & $Gcc "-march=$march" '-mabi=ilp32' '-static' '-mcmodel=medany' '-fvisibility=hidden' `
         '-nostdlib' '-nostartfiles' `
         "-I$(Join-Path $testsRoot 'env\p')" "-I$(Join-Path $testsRoot 'isa\macros\scalar')" `
         @testIncludes "-T$linkScript" (Join-Path $testsRoot "isa\$suiteName\$name.S") '-o' $elf
      if ($LASTEXITCODE -ne 0) { throw "Failed to build $id" }
      & $objcopy '-O' 'verilog' $elf $hex
      if ($LASTEXITCODE -ne 0) { throw "Failed to convert $id" }
      $symbols = & $nm $elf
      $symbol = $symbols | Where-Object { $_ -match '\stohost$' }
      $start = $symbols | Where-Object { $_ -match '\s_start$' }
      if (-not $symbol -or -not $start) { throw "No tohost or _start symbol in $id" }
      $programs += [pscustomobject]@{
         Id = $id
         Hex = $hex
         ToHost = ($symbol -split '\s+')[0]
         Entry = ($start -split '\s+')[0]
      }
   }
}
if ($programs.Count -eq 0) {
   throw 'No tests selected.'
}

$sources = @()
foreach ($line in Get-Content (Join-Path $root 'dv\sim\riscv.prj')) {
   if ($line -match '^\s*sv\s+\S+\s+(\S+)\s*$') {
      $relative = $Matches[1] -replace '/', '\'
      if ($relative -match '^\.\.\\\.\.\\rtl\\' -or $relative -eq '..\asserts\riscv_assert.sv' -or
          ($Fpu -and $relative -match '^\.\.\\\.\.\\(vendor|build)\\hardfloat\\')) {
         $sources += [System.IO.Path]::GetFullPath((Join-Path (Join-Path $root 'dv\sim') $relative))
      }
   }
}
$sources += Join-Path $root 'dv\tb\riscv_event_checker.sv'
$sources += Join-Path $root 'dv\tb\riscv_tests_tb.sv'

Push-Location $workDir
try {
   if ($Simulator -eq 'Verilator') {
      $python = Get-Command 'python' -ErrorAction SilentlyContinue
      if (-not $python) { throw 'Python is required to build the Verilator model.' }
      $modelArgs = @()
      $modelDir = Join-Path $root 'dv\sim\coremark\verilator'
      if ($FetchLines) {
         $modelDir += '-lines'
         $modelArgs += '--fetch-lines'
      }
      if ($StoreBuffer) {
         $modelDir += '-sb'
         $modelArgs += '--store-buffer'
      }
      if ($NoRamReads) {
         $modelDir += '-noram'
         $modelArgs += '--no-ram-reads'
      }
      if ($Fpu) {
         $modelDir += '-fp'
         $modelArgs += '--fpu'
      }
      if ($L1Lines) {
         $modelDir += "-l1x$L1Lines"
         $modelArgs += @('--l1-lines', "$L1Lines")
      }
      if ($PipelinedStores) {
         $modelDir += '-pipe1'
         $modelArgs += @('--store-pipeline', '1')
      }
      if ($Waves) {
         # A separate traced model keeps the CoreMark model fast.
         $modelDir = Join-Path $workDir "$(Split-Path -Leaf $modelDir)-waves"
         $modelArgs += @('--waves', '--mdir', $modelDir)
      }
      & $python.Source (Join-Path $root 'util\run-coremark.py') --build-simulator @modelArgs | Out-Host
      if ($LASTEXITCODE -ne 0) { throw 'Verilator build failed.' }
      $verilatorSim = Join-Path $modelDir 'riscv_tests_tb.exe'
      if (-not (Test-Path $verilatorSim)) {
         $verilatorSim = Join-Path $modelDir 'riscv_tests_tb'
      }
   } else {
      $includes = @()
      if ($Fpu) {
         & python (Join-Path $root 'util\hardfloat.py')
         if ($LASTEXITCODE -ne 0) { throw 'HardFloat preparation failed.' }
         $includes += @("+incdir+$(Join-Path $root 'vendor\hardfloat\source')",
            "+incdir+$(Join-Path $root 'vendor\hardfloat\source\RISCV')")
      }
      if (Test-Path 'work') { Remove-Item -Recurse -Force 'work' }
      & (Join-Path $questaBin 'vlib.exe') 'work' | Out-Null
      $defines = @()
      if ($FetchLines) { $defines += '+define+FETCH_LINES' }
      if ($StoreBuffer) { $defines += '+define+STORE_BUFFER' }
      if ($NoRamReads) { $defines += '+define+NO_RAM_READS' }
      if ($Fpu) { $defines += '+define+ENABLE_FPU' }
      if ($L1Lines) { $defines += "+define+L1_LINES=$L1Lines" }
      if ($PipelinedStores) { $defines += '+define+STORE_PIPELINE=1' }
      & (Join-Path $questaBin 'vlog.exe') -sv -work work -quiet @includes @defines @sources
      if ($LASTEXITCODE -ne 0) { throw 'Questa compilation failed.' }
      & (Join-Path $questaBin 'vopt.exe') -quiet 'work.riscv_tests_tb' -o 'riscv_tests_opt' | Out-Null
      if ($LASTEXITCODE -ne 0) { throw 'Questa optimization failed.' }
   }

   $passed = @()
   $failed = @()
   $skipped = @()
   foreach ($program in $programs) {
      if ($skip.ContainsKey($program.Id)) {
         Write-Host ("SKIP {0} ({1})" -f $program.Id, $skip[$program.Id])
         $skipped += $program.Id
         continue
      }
      $log = Join-Path $buildDir "$($program.Id).log"
      $plusargs = @("+hex=$($program.Hex)", "+tohost=$($program.ToHost)", "+entry=$($program.Entry)",
         "+name=$($program.Id)")
      if ($Waves) {
         $plusargs += "+waves=$(Join-Path $buildDir "$($program.Id).vcd")"
      }
      if ($Simulator -eq 'Verilator') {
         # Native stderr would otherwise raise under ErrorActionPreference Stop.
         $ErrorActionPreference = 'Continue'
         & $verilatorSim @plusargs *> $log
         $exitCode = $LASTEXITCODE
         $ErrorActionPreference = 'Stop'
      } else {
         & (Join-Path $questaBin 'vsim.exe') -c -quiet -onfinish exit -l $log 'riscv_tests_opt' `
            @plusargs -do 'run -all' | Out-Null
         $exitCode = 0
      }
      $result = Get-Content $log -Raw
      $errorPattern = '(?m)^(#?\s*\*\* (Error|Fatal):|%(Error|Fatal)).*$'
      if ($exitCode -eq 0 -and $result -match [regex]::Escape("$($program.Id) passed") -and
          $result -notmatch $errorPattern) {
         Write-Host "PASS $($program.Id)"
         $passed += $program.Id
      } else {
         $reason = ([regex]::Match($result, $errorPattern)).Value
         Write-Host "FAIL $($program.Id) $reason"
         $failed += $program.Id
      }
   }
   Write-Host ("riscv-tests: {0} passed, {1} failed, {2} skipped" -f $passed.Count, $failed.Count, $skipped.Count)
   if ($failed.Count -ne 0) { throw "riscv-tests failures: $($failed -join ', ')" }
} finally {
   Pop-Location
}
