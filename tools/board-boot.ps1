# SPDX-License-Identifier: Apache-2.0
# Boots Linux on the Nexys Video from the staging folder that
# tools/rocket-soc.sh and tools/rocket-linux.sh fill, and runs commands there
# (docs/papan-rocket.md). Run it in that folder, on Windows:
#   powershell -File board-boot.ps1 -Bit board-clean.bit -Commands cmds.txt
# The images go over JTAG (about 40 s). The bitstream goes to the FPGA's
# configuration memory only; flash and SD card are not touched.
# Commands: one shell command a line; the script stops at a console line that
# starts with BENCH-END, or after 180 s. The console is in boot.log.
# Images: images (Rocket) or images-nax (NaxRiscv).
# PyPath: a folder with the Python packages litex and pyserial.
param(
    [string]$Bit = 'board-clean.bit',
    [string]$Commands = 'cmds.txt',
    [string]$Images = 'images',
    [string]$Port = 'COM3',
    [string]$PyPath = (Join-Path $env:TEMP 'litex-boot\py'),
    [string]$Vivado = 'C:\AMDDesignTools\2026.2\Vivado\bin\vivado.bat'
)
Set-Location $PSScriptRoot
foreach ($f in $Bit, $Commands, "$Images\boot.json") { if (-not (Test-Path $f)) { "missing: $f"; exit 1 } }
$env:PYTHONPATH = $PyPath
$env:VIVADO = $Vivado
$env:SFL_END = 'jump'
$name = $Images -replace '^images', 'linux'
$env:SFL_JTAG = $name
# ready-made scans, made again when an image is newer
$scan = Get-Item "$name.scan" -ErrorAction SilentlyContinue
$new = Get-ChildItem $Images | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $scan -or $scan.LastWriteTime -lt $new.LastWriteTime) {
    python jtag-load.py gen "$Images\boot.json" $name
    if ($LASTEXITCODE) { exit 1 }
}
Remove-Item boot.log -ErrorAction SilentlyContinue
# the loader must listen before the BIOS starts
$j = Start-Process python -ArgumentList 'board-boot.py', $Port, '1000000', "$Images\boot.json", 'boot.log', $Commands -PassThru -NoNewWindow
Start-Sleep 2
if ($j.HasExited) { 'board-boot.py stopped early (is another program using the port?)'; exit 1 }
cmd.exe /c "$Vivado -mode batch -nojournal -log vivado-program.log -source fpga-board.tcl -tclargs program $Bit" |
    Select-String '^BOARD programmed|^ERROR' | ForEach-Object { $_.Line }
$ok = $false
for ($i = 0; $i -lt 90; $i++) {
    if (Select-String -Path boot.log -Pattern '^BENCH-END' -Quiet) { $ok = $true; break }
    if ($j.HasExited -or (Select-String -Path boot.log -Pattern 'bad reply|Kernel panic|no magic' -Quiet)) { break }
    Start-Sleep 2
}
if (-not $j.HasExited) { Stop-Process -Id $j.Id }
Select-String -Path boot.log -Pattern 'read back|jump|^WALK|^BENCH|panic|bad reply' | ForEach-Object { $_.Line }
if (-not $ok) { 'no BENCH-END'; exit 1 }
