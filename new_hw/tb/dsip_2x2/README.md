# Four-DSIP chain

The first vertical pair processes CONV1–2 and the second processes CONV3–5.
The four members reuse the single-DSIP CPU and slave datapath. Each pair
shares one OM read port, and the OM1 write arbiter accepts stores from
either pair. Grants are round-robin across complete DMA bursts.

`dsip_2x2_top` exposes the two OM interfaces and a host-controlled layer
start and completion interface. Set the program bank and address offsets
while the pair is stopped. Keep that configuration through completion,
when both masters have finished and their DMA transfers have drained.
The chain program images reuse the existing VSYNC and HSYNC instructions
as local DMA completion waits. The four-stage master uses `EBREAK` to
signal layer completion after both waits. Regenerate older master images
with `build_programs.py` to update their completion instruction.
The testbench drives the master and
slave/DMA clocks at 250 MHz. Commands and completion still use the
existing handshakes between the two clock inputs.

From the workspace root, run Vivado XSim with

```powershell
& source/new_hw/tb/dsip_2x2/run_xsim.ps1 -Frames 4
```

Use `-VivadoBin` to specify a different installation. The default output
directory is `tmp/dsip_2x2_pooled_250mhz`. To compare every output with a Q14.10 reference
with saturating Q8.8 outputs, pass `-ReferenceDir` pointing to a directory containing
`conv1/conv1_feature_map.mem` through `conv5/conv5_feature_map.mem` for the
pooling and LRN settings described below. The reference stores pixel-major words.

The testbench repeats the existing quantized Caffe image fixture. The slave
runs 3 × 3 stride-2 max pooling in OSP for CONV1, CONV2, and CONV5. The OB
packer adds bias, saturates to Q8.8, and applies ReLU before DMA1. The workload
omits LRN. Each CONV2 output is written into one of two handoff slots in OM1.
The testbench rearranges DMA output from pixel-major to CHW at zero simulated
time between layers.

`CHAIN_PASS` reports the sum of active times for each pair and the full
first-input-to-last-output elapsed time. The larger pair sum is the
Table VI-style critical latency. Per-layer read and write wait counters sum
cycles in which a DMA requested a port and lacked a grant. These cycles
can overlap slave computation. OM delivers a word every granted cycle.
The simulation covers arbitration and clock crossings in RTL, and leaves
physical DDR latency and FPGA timing to board-level evaluation.

## Four-frame run with 250 MHz masters

This benchmark used the previous five-stage master.

| Vertical set or metric | Simulated latency |
| --- | ---: |
| CONV1–2 | 49.208 ms |
| CONV3–5 | 53.633 ms |
| Table VI-style critical latency | 53.633 ms |
| First input to fourth output | 65.922 ms |

This Verilator run uses the same program images and DMA word counts as
the 100 MHz master run below. All 1,009,024 stored words matched the same
no-LRN Q14.10 reference with saturated Q8.8 outputs. Vivado XSim compiled
and elaborated the 250 MHz testbench.

## Previous four-frame run with 100 MHz masters

This benchmark used the previous five-stage master.

| Vertical set or metric | Simulated latency |
| --- | ---: |
| CONV1–2 | 58.902 ms |
| CONV3–5 | 87.794 ms |
| Table VI-style critical latency | 87.794 ms |
| First input to fourth output | 102.514 ms |

The 100 MHz masters controlled 250 MHz slaves and DMAs. The four-frame
Verilator run matched all 1,009,024 stored words against an independent
no-LRN Q14.10 reference with saturated Q8.8 outputs.
Vivado XSim compiled and elaborated the pooled testbench.

## Previous four-frame run with host LRN and pooling

| Vertical set or metric | Simulated latency |
| --- | ---: |
| CONV1–2 | 65.510 ms |
| CONV3–5 | 88.390 ms |
| Table VI-style critical latency | 88.390 ms |
| First input to fourth output | 104.739 ms |

All 2,600,320 output words matched the independent Q14.10 reference in
that four-frame Verilator run. The DMAs stored full-resolution outputs,
and the testbench applied LRN and pooling after CONV1 and CONV2 at zero
simulated time. CONV5 was exported at full resolution. Vivado XSim
compiled and elaborated the testbench for that configuration.
