param(
    [ValidateRange(1, 4)][int] $Frames = 4,
    [string] $VivadoBin = 'D:/Vivado/2025.1/Vivado/bin',
    [string] $OutputDir,
    [string] $ReferenceDir,
    [switch] $RunOnly
)

$ErrorActionPreference = 'Stop'
$chain = $PSScriptRoot
$hardware = (Resolve-Path (Join-Path $chain '../..')).Path
$workspace = (Resolve-Path (Join-Path $hardware '../..')).Path
$assets = Join-Path $hardware 'tb/single_system_single_img/om_mem'
if (!$OutputDir) {
    $OutputDir = Join-Path $workspace 'tmp/dsip_2x2_pooled_250mhz'
}
$out = (New-Item -Force -ItemType Directory $OutputDir).FullName
$bin = (Resolve-Path $VivadoBin).Path
$vivado = Split-Path $bin
$install = Split-Path $vivado
$tools = Join-Path $bin 'unwrapped/win64.o'
$env:XILINX_VIVADO = $vivado
$env:RDI_APPROOT = $vivado
$env:RDI_BASEROOT = $install
$env:RDI_PLATFORM = 'win64'
$env:RDI_DATADIR = Join-Path $vivado 'data'
$env:RDI_BINDIR = $bin
$env:RDI_LIBDIR = Join-Path $vivado 'lib/win64.o'
$mingw = Join-Path $vivado 'tps/mingw/6.2.0/win64.o/nt/x86_64-w64-mingw32/lib'
$env:Path = "$env:RDI_LIBDIR;$env:RDI_LIBDIR/Default;$mingw;$bin;$env:Path"
if ($ReferenceDir) {
    $ReferenceDir = (Resolve-Path $ReferenceDir).Path.Replace('\', '/')
}

Push-Location $out
try {
    if (!$RunOnly) {
        & python -B (Join-Path $chain 'build_programs.py') $out
        if ($LASTEXITCODE -ne 0) { throw 'Program generation failed' }

        Copy-Item (Join-Path $assets 'Conv1/input_img.mem') .
        foreach ($layer in 1..5) {
            Copy-Item (Join-Path $assets "Conv$layer/conv${layer}_weight.mem") .
            Copy-Item (Join-Path $assets "Conv$layer/conv${layer}_bias.mem") .
        }

        $package = Join-Path $hardware 'ip/master_core/riscv_pkg.sv'
        $inputs = @($package)
        foreach ($dir in @('common', 'ip/master_core', 'ip/slave_core', 'ip/dma')) {
            $inputs += @(Get-ChildItem (Join-Path $hardware $dir) -Recurse -Filter '*.sv' |
                Where-Object { $_.Name -notin @('riscv_pkg.sv', 'data_memory.sv', 'instruction_memory.sv') } |
                ForEach-Object FullName)
        }
        $inputs += Join-Path $hardware 'top/dsip_slave.sv'
        $inputs += @(Get-ChildItem (Join-Path $chain 'rtl') -Filter '*.sv' | ForEach-Object FullName)
        $inputs += Join-Path $chain 'dsip_2x2_tb.sv'

        # Use a source list to keep the invocation below Windows cmd length limits.
        $inputs | ForEach-Object { 'sv work "' + $_.Replace('\', '/') + '"' } |
            Set-Content -Encoding ascii sources.prj
        & (Join-Path $tools 'xvlog.exe') -prj sources.prj -log compile.log
        if ($LASTEXITCODE -ne 0) { throw 'xvlog failed. See compile.log' }
        & (Join-Path $tools 'xelab.exe') --standalone --relax --mt 2 --snapshot dsip_2x2 work.dsip_2x2_tb --log elaborate.log
        if ($LASTEXITCODE -ne 0) { throw 'xelab failed. See elaborate.log' }
    }

    $options = @('-testplusarg', "FRAMES=$Frames")
    if ($ReferenceDir) { $options += @('-testplusarg', "REFERENCE_DIR=$ReferenceDir") }
    $log = "chain_${Frames}_frames.log"
    Set-Content -Path $log -Value ''
    & ./xsim.dir/dsip_2x2/axsim.exe @options | Tee-Object -FilePath $log
    if ($LASTEXITCODE -ne 0 -or !(Select-String -Path $log -Pattern '^CHAIN_PASS' -Quiet)) {
        throw "Chain simulation failed. See $out/$log"
    }
} finally {
    Pop-Location
}
