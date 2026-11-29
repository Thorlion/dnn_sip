# Single-system integration

`tb/single_system_top.sv` contains one master core, one slave core, DMA0, DMA1
and both DMA address decoders. OM remains outside the DUT in
`tb/single_system_tb.sv`.

The CONV1–5 filter-group-first schedule and previous XSim baseline are
recorded in [WEIGHT_PREFETCH.md](WEIGHT_PREFETCH.md).

## Caffe bias and pooling

DMA0 loads the Caffe Q8.8 bias for each filter batch into BSP. While packing
each pixel, the slave reads the matching BSP word for each OSP lane. The
multiplier discards six fractional bits from the full product, and the MAC
and 64 × 512-word OSP use signed 24-bit Q14.10. The slave shifts the bias
left by two bits and adds it to the OSP value using a 25-bit sum. The
bias-added result shifts right by two bits and saturates to signed 16-bit
Q8.8 before the LUT register applies ReLU. The single-image programs export
unpooled ReLU results by default.

The CONV2 and CONV3 preparation scripts apply LRN and then 3 × 3, stride-2
max pooling. The CONV4 and CONV5 preparation scripts convert pixel-major
output to CHW. The scripts assume the hardware has already added bias.
When using an older signed pre-bias dump, supply `--convN-bias` with that
layer's corresponding bias binary to add it in software.

On-chip max pooling is available with `--pool-output` and `POOL_OUTPUT=1`.
It pools signed dot products in OSP before the OB bias adder. Use the
unpooled programs for the Caffe sequence, which pools after bias and ReLU
and applies LRN before pooling for CONV1 and CONV2.

```text
Master DMA_CONFIG --> DMA0 CSRs / DMA1 CSRs
Master SCR --------> slave start + instruction-indexed PC

OM async read --> DMA0 --> write decoder --> IB / KSP / BSP / slave IMEM
OM clocked write <-- DMA1 <-- read decoder + synchronous slave OB read
```

## Full 96-filter CONV1

Run from `source`:

```powershell
python new_sw/test_img/script/input_preprocess.py --input new_sw/test_img/script/photo.jpg --output new_hw/tb/single_system_single_img/om_mem/Conv1/input_img.mem
python new_sw/core_instruction/conv1_full_program.py --raw-output
```

This workload uses `master_mem/conv1_master_imem.mem` and
`slave_mem/conv1_slave_imem.mem`. For manual simulation, use
`single_conv_tb` with `LAYER_ID=1` and `POOL_OUTPUT=0`. Stage both programs
with `input_img.mem`, `conv1_weight.mem`, and `conv1_bias.mem` from
`om_mem/Conv1`. The full test instantiates 2 MiB of OM and checks all
290,400 output words against the BGR image, Caffe weights, and biases. The Caffe
geometry uses a 227 × 227 input, 96 filters of shape 3 × 11 × 11, stride 4,
and zero padding. The unpooled output is 55 × 55 × 96.

The master completes all tiles for filters 0–63, then repeats for
filters 64–95. A tile holds up to nine output rows in raw mode or eight
when pooling reserves space in OSP for the boundary maximum. Each 128-word
KSP bank holds one 121-word input-channel slice. DMA0 refills the other IB
buffer before prefetching whole weight slices.

For hardware execution, use these 16-bit OM word addresses.

| CONV1 OM data | Word addresses | Words |
| --- | --- | ---: |
| BGR input | `0x10000..0x35BDA` | 154,587 |
| Caffe weights | `0x36000..0x3E81F` | 34,848 |
| Caffe biases | `0x3E820..0x3E87F` | 96 |
| Unpooled pixel-major output | `0x40000..0x86E5F` | 290,400 |

DMA1 alternates OB banks and writes one burst per pixel for each filter
group. The first group uses 64-word bursts and the second uses 32-word
bursts. Each burst writes directly into the pixel's final channel slots.

```text
OM[0x40000 + (y*55 + x)*96 + filter]
```

The last word is `0x86E5F`. The checker validates the channel slots for
each burst and checks that OB reads and writes use different banks.
The checker exports `conv1_feature_map.mem` and the result log in the
simulator working directory.

## Grouped CONV2

Run from `source` using the unpooled `55 × 55 × 96` CONV1 dump.

```powershell
python new_sw/core_instruction/conv2_prepare_input.py --conv1-output path/to/conv1_feature_map.mem
python new_sw/core_instruction/conv2_program.py
```

The preparation script applies five-channel local response normalization,
then pools with a 3 × 3 window and stride 2. It quantizes the result to
`27 × 27 × 96` Q8.8 samples in CHW order.

CONV2 uses 256 filters of shape `48 × 5 × 5`, stride 1, padding 2, and two
groups. Filter batches 0 and 1 read channels 0–47. Batches 2 and 3 read
channels 48–95. Each batch uses the full OSP for an 18-row tile and a
nine-row tile.
DMA0 loads four input-channel slices per KSP bank and prefetches image rows
into alternating IB banks.

| CONV2 OM data | Word addresses | Words |
| --- | --- | ---: |
| Prepared input | `0x10000..0x2115F` | 69,984 |
| Caffe weights | `0x35000..0x7FFFF` | 307,200 |
| Caffe biases | `0x80000..0x800FF` | 256 |
| Pixel-major output | `0x90000..0xBD8FF` | 186,624 |

DMA1 alternates OB banks and writes 64 channels per pixel per burst.
Output `y, x, filter` is at `0x90000 + (y*27 + x)*256 + filter`.
The checker compares every output word with a grouped fixed-point reference
and exports `conv2_feature_map.mem`.
For manual simulation, select `single_conv_tb` with `LAYER_ID=2` and
stage the two `conv2_*_imem.mem` images, `conv2_input.mem`,
`conv2_weight.mem`, and `conv2_bias.mem` by basename.

## CONV3

Run from `source` using the unpooled CONV2 dump.

```powershell
python new_sw/core_instruction/conv3_prepare_input.py --conv2-output path/to/conv2_feature_map.mem
python new_sw/core_instruction/conv3_program.py
```

The preparation script applies five-channel local response normalization
and 3 × 3 stride-2 max pooling to the CONV2 ReLU output.
It emits `13 × 13 × 256` signed Q8.8 samples in CHW order.

CONV3 uses 384 filters of shape `256 × 3 × 3`, stride 1, and padding 1.
The slave runs six batches of 64 filters. Each batch uses OSP addresses
0–168 for the full 13-row output and loads eight input-channel weight slices
into each KSP bank at a time.

| CONV3 OM data | Word addresses | Words |
| --- | --- | ---: |
| Prepared input | `0x10000..0x1A8FF` | 43,264 |
| Caffe weights | `0x35000..0x10CFFF` | 884,736 |
| Caffe biases | `0x10D000..0x10D17F` | 384 |
| Pixel-major output | `0x110000..0x11FD7F` | 64,896 |

The test uses 4 MiB of OM. DMA1 alternates OB banks and writes 64 channels
per pixel per burst. Output `y, x, filter` is at
`0x110000 + (y*13 + x)*384 + filter`.
The checker exports `conv3_feature_map.mem`.
For manual simulation, select `single_conv_tb` with `LAYER_ID=3` and
stage both `conv3_*_imem.mem` images, `conv3_input.mem`, `conv3_weight.mem`,
and `conv3_bias.mem` by basename.

## Grouped CONV4

Run from `source` using the CONV3 dump.

```powershell
python new_sw/core_instruction/conv4_prepare_input.py --conv3-output path/to/conv3_feature_map.mem
python new_sw/core_instruction/conv4_program.py
```

The preparation script writes `13 × 13 × 384` Q8.8 samples in CHW order.
The CONV4 schedule uses `3 × 3`
kernels, stride 1, and padding 1. Filters 0–191 read input channels 0–191.
Filters 192–383 read channels 192–383. Each group runs in three 64-filter
batches, with 12 input-channel weight slices loaded into each KSP bank at a
time. The OSP and OB packing follow the same schedule as CONV3.

| CONV4 OM data | Word addresses | Words |
| --- | --- | ---: |
| Prepared input | `0x10000..0x1FD7F` | 64,896 |
| Caffe weights | `0x35000..0xD6FFF` | 663,552 |
| Caffe biases | `0x10D000..0x10D17F` | 384 |
| Pixel-major output | `0x110000..0x11FD7F` | 64,896 |

The separate test reuses the CONV3 address bases and 4 MiB OM. The checker
exports the CONV4 ReLU results to `conv4_feature_map.mem`. For manual simulation, select `single_conv_tb`
with `LAYER_ID=4` and stage both `conv4_*_imem.mem` images,
`conv4_input.mem`, `conv4_weight.mem`, and `conv4_bias.mem` by basename.

## Grouped CONV5

Run from `source` using the CONV4 dump.

```powershell
python new_sw/core_instruction/conv5_prepare_input.py --conv4-output path/to/conv4_feature_map.mem
python new_sw/core_instruction/conv5_program.py
```

The preparation script writes `13 × 13 × 384` Q8.8 samples in CHW order.
The CONV5 schedule uses `3 × 3`
kernels, stride 1, and padding 1. Filters 0–127 read input channels 0–191,
and filters 128–255 read input channels 192–383. Each group runs in two
64-filter batches, with 12 input-channel weight slices per KSP load.

Each 64-filter batch computes all 13 output rows before reusing OSP.
DMA1 writes 64 channels per pixel per burst. The output contains the
CONV5 ReLU results.

| CONV5 OM data | Word addresses | Words |
| --- | --- | ---: |
| Prepared input | `0x10000..0x1FD7F` | 64,896 |
| Caffe weights | `0x35000..0xA0FFF` | 442,368 |
| Caffe biases | `0x10D000..0x10D0FF` | 256 |
| Pixel-major output | `0x110000..0x11A8FF` | 43,264 |

The separate simulation uses the same 4 MiB OM and address bases as CONV4.
The checker exports `conv5_feature_map.mem`.
For manual simulation, select `single_conv_tb` with `LAYER_ID=5` and
stage both `conv5_*_imem.mem` images, `conv5_input.mem`, `conv5_weight.mem`,
and `conv5_bias.mem` by basename.

Pool the CONV5 dump to produce the `256 × 6 × 6` CHW input for FC6.

```powershell
python new_sw/core_instruction/conv5_prepare_output.py --conv5-output path/to/conv5_feature_map.mem --output pool5_output.mem
```

## FC6 and FC7

Select `single_conv_tb` with `LAYER_ID=6` or `LAYER_ID=7` and `POOL_OUTPUT=0`.
For the selected layer, stage its `fcN_master_imem.mem` and `fcN_slave_imem.mem`
with `fcN_input.mem`, `fcN_weight.mem`, and `fcN_bias.mem` by basename in the
simulator working directory. The checker compares all 4,096 output words and
writes `fcN_feature_map.mem` in neuron order.

| Layer | Input words | Output neurons | Weight words | 128-word chunks per batch |
| --- | ---: | ---: | ---: | ---: |
| FC6 | 9,216 | 4,096 | 37,748,736 | 72 |
| FC7 | 4,096 | 4,096 | 16,777,216 | 32 |

The master walks 64 batches of 64 neurons. In each batch, DMA0 stages 128
input words in IB and 128 weights per lane in KSP. The slave computes one
64-lane dot-product chunk at a time and keeps one Q14.10 partial sum per OSP
lane between chunks. It then adds the batch's BSP biases and writes the 64
ReLU results as Q8.8 words. DMA1 drains each batch into a contiguous range
in OM. Reloads are serialized with the slave's `WAIT_DONE` sequence.

| OM word range | FC6 | FC7 |
| --- | --- | --- |
| Input | `0x00010000..0x000123FF` | `0x00010000..0x00010FFF` |
| Weights | `0x00020000..0x0241FFFF` | `0x00020000..0x0101FFFF` |
| Biases | `0x02420000..0x02420FFF` | `0x01020000..0x01020FFF` |
| Output | `0x02421000..0x02421FFF` | `0x01021000..0x01021FFF` |

The staged input fixtures come from a Q14.10 software replay with OB
saturation. For a hardware
chain, replace the FC6 fixture with pooled CONV5 output and the FC7 fixture
with the output of the FC6 run. Run these commands from `source`.

```powershell
python new_sw/core_instruction/fc_program.py --parameters new_sw/model/alexnet_q88
python new_sw/core_instruction/fc_program.py --conv5-output path/to/conv5_feature_map.mem
python new_sw/core_instruction/fc_program.py --fc6-output path/to/fc6_feature_map.mem
```

The weight `.mem` files are generated locally from the neuron-major Q8.8
binaries. They occupy about 273 MB combined as hexadecimal text.

## File-driven testbench

The bare `single_system_tb` used by the Vivado project defaults to CONV1.
It expects `conv1_master_imem.mem`, `conv1_slave_imem.mem`, `input_img.mem`,
`conv1_weight.mem`, and `conv1_bias.mem` in the simulator working directory. Set `LAYER_ID` on
`single_conv_tb` to select the layer's harness parameters and output checks.

The testbench supplies clock, reset, OM preloads, address checks, and logging.
Its OM has independent read and write ports. Reads are combinational when
enabled, and writes occur on the rising edge. Addresses and transfer counts
use 16-bit words. DMA CSR offsets use bytes. The CONV1 image starts at
`0x10000` and the weight tensor starts at `0x36000`.

`MASTER_IMEM_FILE` and `SLAVE_IMEM_FILE` select the program images. Master
records are 32-bit words and slave records are 64-bit words. The testbench
passes the filenames to the DUT memory wrappers for preload.

To regenerate the Caffe input image from `source`, run

```powershell
python new_sw/test_img/script/input_preprocess.py --input path/to/image.jpg --output new_hw/tb/single_system_single_img/om_mem/Conv1/input_img.mem
```

## Execution and logs

Clock period is 10 ns. Reset is held low for four clock periods, then the
bare harness runs up to `MAX_CYCLES` (default 8500000). Each full-layer
checker terminates after verifying the final OM output. `single_system_result.log` records preload
ranges, DMA completion pulses, sticky slave completion's rising edge, and
every OM write's time/address/data. Slave completion does not end the bench;
the master can continue its remaining row transfers.

The top retains the existing enabled lane/memory masks and instruction-controlled
loads, stores, and IB/KSP/OB buffer-switch commands (0 holds, 1 toggles).
Each switching instruction uses the new buffer; reset selects buffer 0 and
SCR retains the active buffers. DMA_CONFIG and SCR in your master program
control transfers and slave entry PC. Scheduling belongs to that program;
there is no master-readable DMA/slave status, automatic buffer swap, or
address-counter reset on SCR. Instruction DONE is exposed
through the top's `o_slave_done` output for external observation.

Slave instruction bit 37 (`Row done` in the workbook) produces a one-cycle
`o_slave_row_done` event after its instruction's final store drains. The top
connects it to the master. `WAIT_ROW` (`.word 0x0000002b`, custom-1) stalls
master fetch/decode until it consumes one live or remembered row event.
Older master instructions finish during the wait. Reset or SCR clears the
one pending event. Multiple unconsumed events coalesce. The DMA-only harness
ties both slave completion inputs low.

The generated programs use `WAIT_ROW` at the end of a loaded input row.
Setup and output packing use `WAIT_DONE` (`.word 0x0000102b`), which waits
for the slave to halt after the current run. Use `--wave` to capture a
waveform and open GTKWave.

```powershell
python new_hw/script/run.py test=single_system
python new_hw/script/run.py test=single_system --wave
```

Results go to `DSIP/tmp/verilator/single_system/`: `compile.log`,
`simulation.log`, `single_system_result.log`, and `single_system.vcd` with
`--wave`. GTKWave opens only with `--wave`. The separate `master_dma` test
retains its existing assertions and `PASS` marker.

## Previous verification

The earlier smoke-test harness passed Verilator runs in
`DSIP/tmp/verilator/single_system_check/` and
`DSIP/tmp/verilator/single_system_init_check/`. It loaded a generated slave
program through DMA0 and checked `2.0 * 3.0 - 1.0 = 5.0` at OM[3072].
A separate `DSIP/tmp/verilator/slave_imem_init_check/` run checked 64-bit
preloading and partial 16-bit programming writes. Those runs predate this
cleanup and do not verify the current file-driven harness.
