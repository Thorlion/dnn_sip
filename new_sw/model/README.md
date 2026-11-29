This folder includes all of AlexNet quantized parameters in Q8.8.

The single-system OM preload treats the supplied `.bin` files as little-endian
16-bit words. `bin_to_mem.py` writes one four-digit hexadecimal word per line,
preserving both the stored bits and the original flat parameter order.
It does not perform another quantization or change the weight layout.

Run this command from `source` to regenerate the Caffe CONV1 weight preload.

```powershell
python new_sw/model/script/bin_to_mem.py --input new_sw/model/alexnet_q88/conv1_weight.bin --output new_hw/tb/single_system_single_img/om_mem/Conv1/conv1_weight.mem
python new_sw/model/script/bin_to_mem.py --input new_sw/model/alexnet_q88/conv1_bias.bin --output new_hw/tb/single_system_single_img/om_mem/Conv1/conv1_bias.mem
```

CONV1 contains 34,848 weight words (`96 * 3 * 11 * 11`) in BGR filter-plane
order and 96 bias words. Each single-image CONV program loads its filters'
biases into BSP in filter batches. The OM ranges and input layout are
documented in [the single-system README](../../new_hw/tb/single_system_single_img/README.md).

## PyTorch inference

`script/alexnet_pytorch.py` loads the Q8.8 weight and bias words for all eight
BVLC AlexNet layers. It decodes each signed word as `word / 256` and exports
a standard PyTorch `state_dict`. These values are exact in FP32. The model
uses the Caffe 227 × 227 BGR input, grouped convolutions, LRN, and 1,000 FC8
logits. The forward pass uses floating-point arithmetic with Q8.8 parameters.

From `source`, with PyTorch, NumPy, and Pillow installed, run

```powershell
python new_sw/model/script/alexnet_pytorch.py export
python new_sw/model/script/alexnet_pytorch.py predict new_sw/test_img/script/photo.jpg
```

The default checkpoint is `new_sw/model/alexnet_q88/alexnet_pytorch_q88.pt`.
Use `export --params DIR --output FILE` for another parameter directory or
checkpoint path. Import `load_model` and `load_image` from `alexnet_pytorch`
to run inference in Python. The model returns logits and the CLI applies
softmax to print confidence scores in Caffe class order.

## AlexNet accuracy benchmark

Run `script/benchmark_alexnet.py` on the Stable ImageNet-1K ZIP or a subset
with the original three-digit class prefixes in its parent folder names.
The evaluator reads directly from the ZIP, uses the same Caffe BGR crop
for all three models, and writes exact top-1 and top-5 hit counts to JSON.
It needs the original `.caffemodel`, the Q8.8 parameter binaries, PyTorch,
NumPy, Pillow, protobuf, and a C++20 compiler such as `g++`.

```powershell
python new_sw/model/script/benchmark_alexnet.py path/to/stable-imagenet1k-v1.zip --report path/to/results.json
```

The DSIP model truncates each product by six bits, wraps the MAC and OSP
at 24 bits, aligns the bias in a 25-bit sum, and truncates and saturates at
the Q8.8 output. The Q8.8 software model accumulates full products and
rounds once per output. The FP32 model uses the original Caffe parameters.
All three use the Caffe normalization and pooling order. The benchmark
models the dense arithmetic through FC8 in software with signed logits.

