param(
   [ValidateSet(
      'all',
      'wishbone_driver_tb',
      'riscv_alu_shift_tb',
      'riscv_exu_lsu_tb',
      'riscv_ifu_wishbone_tb',
      'riscv_exu_muldiv_tb',
      'riscv_pipeline_tb',
      'riscv_rob_tb',
      'riscv_memory_queue_tb',
      'riscv_store_buffer_tb',
      'riscv_l1_cache_tb',
      'riscv_cbo_tb',
      'riscv_fp_tb',
      'riscv_br_tage_tb',
      'riscv_branch_tb',
      'riscv_imc_tb',
      'riscv_idu_tb',
      'riscv_csr_tb',
      'riscv_clint_tb',
      'riscv_reri_tb',
      'riscv_sv32_walk_tb',
      'riscv_sv32_tb',
      'randomized',
      'randomized_compile'
   )]
   [string]$Test = 'all',
   [ValidateRange(1, 2147483647)]
   [int]$Seed = 1,
   [ValidateSet('Verilator', 'Questa')]
   [string]$Simulator = 'Verilator',
   # Verilator only: dump a VCD of each test to its model directory.
   [switch]$Waves
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tests = @(
   'wishbone_driver_tb',
   'riscv_alu_shift_tb',
   'riscv_exu_lsu_tb',
   'riscv_ifu_wishbone_tb',
   'riscv_exu_muldiv_tb',
   'riscv_pipeline_tb',
   'riscv_rob_tb',
   'riscv_memory_queue_tb',
   'riscv_store_buffer_tb',
   'riscv_l1_cache_tb',
   'riscv_cbo_tb',
   'riscv_fp_tb',
   'riscv_br_tage_tb',
   'riscv_branch_tb',
   'riscv_imc_tb',
   'riscv_idu_tb',
   'riscv_csr_tb',
   'riscv_clint_tb',
   'riscv_reri_tb',
   'riscv_sv32_walk_tb',
   'riscv_sv32_tb'
)

if ($PSBoundParameters.ContainsKey('Seed') -and $Test -ne 'randomized') {
   throw 'The Seed option is only supported for the randomized test.'
}
if ($Waves -and $Simulator -ne 'Verilator') {
   throw 'The Waves option is only supported with Verilator.'
}

$questaBin = $null
if ($Simulator -eq 'Verilator') {
   # Skip Questa discovery.
} elseif ($env:QUESTA_HOME) {
   $questaBin = Join-Path $env:QUESTA_HOME 'win64'
   if (-not (Test-Path (Join-Path $questaBin 'vlog.exe'))) {
      throw "QUESTA_HOME must point to a Questa installation containing win64\vlog.exe."
   }
} else {
   $vlog = Get-Command 'vlog.exe' -ErrorAction SilentlyContinue
   if ($vlog) {
      $questaBin = Split-Path -Parent $vlog.Source
   } else {
      $alteraRoot = Join-Path $env:SystemDrive 'altera'
      $questaBin = $null
      if (Test-Path $alteraRoot) {
         foreach ($version in Get-ChildItem $alteraRoot -Directory | Sort-Object Name -Descending) {
            $candidate = Join-Path $version.FullName 'questa_fse\win64'
            if (Test-Path (Join-Path $candidate 'vlog.exe')) {
               $questaBin = $candidate
               break
            }
         }
      }
      if (-not $questaBin) {
         throw 'Questa was not found. Set QUESTA_HOME to the Questa installation directory.'
      }
   }
}

if ($Simulator -eq 'Questa') {
   foreach ($tool in @('vlib.exe', 'vlog.exe', 'vsim.exe')) {
      if (-not (Test-Path (Join-Path $questaBin $tool))) {
         throw "Missing Questa tool: $(Join-Path $questaBin $tool)"
      }
   }
   if (-not $env:SALT_LICENSE_SERVER) {
      $env:SALT_LICENSE_SERVER = [Environment]::GetEnvironmentVariable('SALT_LICENSE_SERVER', 'User')
   }
}

$randomized = $Test -in @('randomized', 'randomized_compile')
if ($randomized) {
   $tests = @('tb')
} elseif ($Test -ne 'all') {
   $tests = @($Test)
}
$fpu = 'riscv_fp_tb' -in $tests
$sources = @()
foreach ($line in Get-Content (Join-Path $root 'dv\sim\riscv.prj')) {
   if ($line -match '^\s*sv\s+\S+\s+(\S+)\s*$') {
      $relative = $Matches[1] -replace '/', '\'
      $fpSource = $relative -match '^\.\.\\\.\.\\(vendor|build)\\hardfloat\\'
      if (!$fpu -and $fpSource) { continue }
      if ($randomized -or $fpSource -or $relative -match '^\.\.\\(\.\.\\rtl|asserts)\\') {
         $sources += [System.IO.Path]::GetFullPath((Join-Path (Join-Path $root 'dv\sim') $relative))
      }
   }
}
if ($sources.Count -eq 0) {
   throw 'No source files found in dv\sim\riscv.prj.'
}

if (!$randomized) {
   $sources += Join-Path $root 'dv\tb\riscv_rvfimon.v'
   $sources += Join-Path $root 'dv\tb\riscv_event_checker.sv'
}
$commonSources = $sources
if (-not $randomized) {
   foreach ($name in $tests) {
      $sources += Join-Path $root "dv\tb\$name.sv"
   }
}

function Test-Log([string]$name, [string]$log, [int]$exitCode) {
   $result = Get-Content $log -Raw
   if ($exitCode -ne 0 -or $result -notmatch [regex]::Escape("$name passed") -or
       $result -match '(?m)^(#?\s*\*\* (Error|Fatal):|.*%(Error|Fatal))') {
      throw "$name did not complete successfully; see $log."
   }
}

if ($Simulator -eq 'Verilator') {
   $python = Get-Command 'python' -ErrorAction SilentlyContinue
   if (-not $python) { throw 'Python is required to build Verilator models.' }
   $builder = Join-Path $root 'util\verilator_build.py'
   $suffix = if ($Waves) { '-waves' } else { '' }
   foreach ($name in $tests) {
      $mdir = Join-Path $root "dv\sim\verilator\$name$suffix"
      $testSources = if ($randomized) { $sources } else { $commonSources + (Join-Path $root "dv\tb\$name.sv") }
      $buildArgs = @('--top', $name, '--timing', '--mdir', $mdir, '--incdir', (Join-Path $root 'dv\tb'))
      if ($Waves) { $buildArgs += '--waves' }
      Write-Host "Building $name (Verilator): $mdir"
      $exe = & $python.Source $builder @buildArgs @testSources
      if ($LASTEXITCODE -ne 0) { throw "$name Verilator build failed." }
      if ($Test -eq 'randomized_compile') {
         Write-Host 'Randomized testbench compiled; it was not run.'
         return
      }
      $simArgs = @()
      if ($randomized) {
         Write-Host "Randomized test seed: $Seed"
         $simArgs += "+verilator+seed+$Seed"
      }
      if ($Waves) {
         $vcd = Join-Path $mdir "$name.vcd"
         $simArgs += "+waves=$vcd"
      }
      $log = Join-Path $mdir "$name.log"
      # Native stderr would otherwise raise under ErrorActionPreference Stop.
      $ErrorActionPreference = 'Continue'
      & $exe @simArgs *> $log
      $exitCode = $LASTEXITCODE
      $ErrorActionPreference = 'Stop'
      Test-Log $name $log $exitCode
      Write-Host "PASS $name"
      if ($Waves) { Write-Host "Waves: $vcd" }
   }
   if ($randomized) {
      Write-Host 'Randomized test passed.'
   } else {
      Write-Host 'Selected directed tests passed.'
   }
   return
}

$compileArgs = @('-sv', '-work', 'work', "+incdir+$(Join-Path $root 'dv\tb')")
if ($fpu) {
   & python (Join-Path $root 'util\hardfloat.py')
   if ($LASTEXITCODE -ne 0) { throw 'HardFloat preparation failed.' }
   $compileArgs += @("+incdir+$(Join-Path $root 'vendor\hardfloat\source')",
      "+incdir+$(Join-Path $root 'vendor\hardfloat\source\RISCV')")
}

$workDir = Join-Path $root "dv\sim\questa-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $workDir | Out-Null
Write-Host "Questa output: $workDir"
Push-Location $workDir
try {
   & (Join-Path $questaBin 'vlib.exe') 'work'
   if ($LASTEXITCODE -ne 0) { throw 'Questa library creation failed.' }

   & (Join-Path $questaBin 'vlog.exe') @compileArgs @sources
   if ($LASTEXITCODE -ne 0) { throw 'Questa compilation failed.' }
   if ($Test -eq 'randomized_compile') {
      Write-Host 'Randomized testbench compiled; it was not run.'
      return
   }

   $simArgs = @()
   if ($randomized) {
      Write-Host "Randomized test seed: $Seed"
      $simArgs += @('-sv_seed', "$Seed")
   }
   foreach ($name in $tests) {
      $log = Join-Path $workDir "$name.log"
      & (Join-Path $questaBin 'vsim.exe') -c -onfinish exit -l $log @simArgs "work.$name" -do 'run -all'
      if ($LASTEXITCODE -ne 0) { throw "$name simulation failed." }
      $result = Get-Content $log -Raw
      if ($result -notmatch [regex]::Escape("$name passed") -or
          $result -match '(?m)^#?\s*\*\* (Error|Fatal):') {
         throw "$name did not complete successfully; see $log."
      }
   }
   if ($randomized) {
      Write-Host 'Randomized test passed.'
   } else {
      Write-Host 'Selected directed tests passed.'
   }
} finally {
   Pop-Location
}
