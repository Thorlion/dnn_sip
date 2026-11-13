# Paired-image CONV3–5

Each run processes two images for one layer. For each 64-filter group, the
master loads a KSP chunk once. Each input channel in that chunk streams all
rows of image A, then all rows of image B, before advancing the KSP address.
The slave accumulates A in OSP words 0–168 and B in words 169–337 per lane.
DMA0 prefetches the next weight chunk into the other KSP bank while image B
runs. When the filter group is complete, DMA1 writes the two maps to their
pixel-major addresses in OM. Two runs cover four images.

From `source`, regenerate the six program images with:

```powershell
python new_hw/tb/single_system_double_img/generate.py
```

In Vivado, use `tb/single_conv_double_img_tb.sv` as the simulation top and
set `LAYER_ID` to 3, 4, or 5. Add the shared `single_system_top.sv` and
`single_system_tb.sv` from `../single_system_single_img/tb/` along with the
usual master, slave, DMA, and memory sources. Stage the corresponding master
and slave images from this folder and the layer's `convN_input.mem` and
`convN_weight.mem` from `../single_system_single_img/om_mem/ConvN/` in the
simulation working directory. Set `IMAGE_B_FILE` to load a separate CHW
input file. By default the testbench mirrors image A horizontally to create
image B. The checker exports `convN_image_a_feature_map.mem` and
`convN_image_b_feature_map.mem`.

| OM contents | 16-bit word base address |
| --- | --- |
| Image A input | `0x10000` |
| Image B input | `0x20000` |
| Shared weights | `0x35000` |
| Zero bias | `0x10D000` |
| Image A output | `0x110000` |
| Image B output | `0x120000` |

| Layer | Weight words loaded for both images | Input words loaded per image | Output words stored per image |
| --- | ---: | ---: | ---: |
| CONV3 | 884,736 | 259,584 | 64,896 |
| CONV4 | 663,552 | 194,688 | 64,896 |
| CONV5 | 442,368 | 129,792 | 43,264 |

The testbench checks the transfers and the signed Q8.8 dot products for
both maps. It records MAC, active slave, and full cycle counts in
`single_system_result.log`.

## Measured cycles and OM traffic

The XSim control replay uses a 100 MHz clock and an OM model with independent
read and write ports and zero wait states. Full cycles run from reset release
through the final DMA1 completion. The baseline is two runs of the earlier
single-image schedule. MB uses decimal units and 16-bit transfer words.
The full-datapath tests used the committed MAC-only DALU in an isolated
build. All 346,112 Q8.8 output words matched their references across the
three image pairs, and the cycle and traffic counts matched the replay.

| Layer | Active slave cycles, single runs → pair | Full cycles, single runs → pair | OM load MB, single runs → pair | OM store MB |
| --- | ---: | ---: | ---: | ---: |
| CONV3 | 4,543,632 → 4,538,820 | 5,031,938 → 4,996,903 | 4.577284 → 2.807810 | 0.259584 |
| CONV4 | 3,442,224 → 3,437,844 | 3,834,492 → 3,799,524 | 3.432964 → 2.105858 | 0.259584 |
| CONV5 | 2,294,816 → 2,291,896 | 2,566,370 → 2,538,037 | 2.288644 → 1.403906 | 0.173056 |
| Total | 10,280,672 → 10,268,560 | 11,432,800 → 11,334,464 | 10.298892 → 6.317574 | 0.692224 |

Pairing reduces full cycles by 0.86% and total OM traffic by 36.22% across
CONV3–5. The workload transfers 7.009798 MB per pair, down from 10.991116 MB.
