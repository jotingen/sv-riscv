param(
   [ValidateSet(
      'all',
      'wishbone_driver_tb',
      'riscv_alu_shift_tb',
      'riscv_exu_lsu_tb',
      'riscv_ifu_wishbone_tb',
      'riscv_exu_muldiv_tb',
      'riscv_pipeline_tb',
      'riscv_imc_tb',
      'riscv_idu_tb',
      'riscv_csr_tb',
      'riscv_clint_tb',
      'riscv_reri_tb',
      'randomized',
      'randomized_compile'
   )]
   [string]$Test = 'all',
   [switch]$QuartusLpm,
   [ValidateRange(1, 2147483647)]
   [int]$Seed = 1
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
   'riscv_imc_tb',
   'riscv_idu_tb',
   'riscv_csr_tb',
   'riscv_clint_tb',
   'riscv_reri_tb'
)

if ($QuartusLpm -and $Test -ne 'riscv_exu_muldiv_tb') {
   throw 'The Quartus LPM option is only supported for riscv_exu_muldiv_tb.'
}
if ($PSBoundParameters.ContainsKey('Seed') -and $Test -ne 'randomized') {
   throw 'The Seed option is only supported for the randomized test.'
}

if ($env:QUESTA_HOME) {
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

foreach ($tool in @('vlib.exe', 'vlog.exe', 'vsim.exe')) {
   if (-not (Test-Path (Join-Path $questaBin $tool))) {
      throw "Missing Questa tool: $(Join-Path $questaBin $tool)"
   }
}

if (-not $env:SALT_LICENSE_SERVER) {
   $env:SALT_LICENSE_SERVER = [Environment]::GetEnvironmentVariable('SALT_LICENSE_SERVER', 'User')
}

$randomized = $Test -in @('randomized', 'randomized_compile')
$sources = @()
foreach ($line in Get-Content (Join-Path $root 'config\riscv.prj')) {
   if ($line -match '^\s*sv\s+\S+\s+(\S+)\s*$') {
      $relative = $Matches[1] -replace '/', '\'
      if ($randomized -or $relative -match '^\.\.\\(include|src|asserts|tb\\asserts)\\') {
         $sources += [System.IO.Path]::GetFullPath((Join-Path (Join-Path $root 'config') $relative))
      }
   }
}
if ($sources.Count -eq 0) {
   throw 'No source files found in config\riscv.prj.'
}

if ($randomized) {
   $tests = @('tb')
} else {
   if ($Test -ne 'all') {
      $tests = @($Test)
   }
   $sources += Join-Path $root 'tb\riscv_rvfimon.v'
   $sources += Join-Path $root 'tb\riscv_event_checker.sv'
   foreach ($name in $tests) {
      $sources += Join-Path $root "tb\$name.sv"
   }
}

$compileArgs = @('-sv', '-work', 'work', "+incdir+$(Join-Path $root 'tb')")
if ($QuartusLpm) {
   $model = $env:INTEL_LPM_MODEL
   if (-not $model) {
      $model = Join-Path (Split-Path -Parent $questaBin) 'intel\verilog\src\220model.v'
   }
   if (-not (Test-Path $model)) {
      throw 'Intel 220model.v was not found. Set INTEL_LPM_MODEL to its full path.'
   }
   $compileArgs += '+define+RISCV_QUARTUS_LPM'
   $sources = @($model) + $sources
}

$workDir = Join-Path $root "sim\questa-$([Guid]::NewGuid().ToString('N'))"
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
