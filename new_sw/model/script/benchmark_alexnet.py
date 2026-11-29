#!/usr/bin/env python3
"""Compare DSIP arithmetic, wide Q8.8, and FP32 on a Stable ImageNet-1K ZIP."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import ctypes
from dataclasses import dataclass
from io import BytesIO
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
from time import monotonic
from zipfile import ZipFile

import numpy as np
from PIL import Image
import torch
from torch import nn
from torch.nn import functional as F

from alexnet_pytorch import CaffeAlexNet, MODEL_DIR, PARAM_DIR


MODEL_NAMES = ("dsip_q14_10", "software_q8_8", "fp32")
LAYERS = ("conv1", "conv2", "conv3", "conv4", "conv5", "fc6", "fc7", "fc8")
CAFFE_MODEL = MODEL_DIR / "alexnet_caffe/bvlc_alexnet.caffemodel"
IMAGE_SIZE = 227
SCALE = 256


def archive_images(archive, per_class=None):
    classes = {}
    for entry in archive.infolist():
        path = PurePosixPath(entry.filename)
        if path.suffix.lower() not in (".jpg", ".jpeg", ".png"):
            continue
        match = re.fullmatch(r"(\d{3})_.+", path.parent.name)
        if not match:
            raise ValueError(f"Expected an ImageNet class-index prefix in {entry.filename!r}")
        label = int(match.group(1))
        classes.setdefault(label, []).append(entry)
    if not classes:
        raise ValueError("The archive contains no labeled images")
    selected = [
        (entry, label)
        for label, images in sorted(classes.items())
        for entry in sorted(images, key=lambda entry: entry.filename)[:per_class]
    ]
    return selected, len(classes)


def load_parameters(caffe_model, q88_params):
    sys.path.insert(0, str(MODEL_DIR / "alexnet_caffe"))
    from caffe_pb2 import NetParameter

    caffe = NetParameter()
    caffe.ParseFromString(caffe_model.read_bytes())
    blobs = {layer.name: layer.blobs for layer in caffe.layer or caffe.layers if layer.name in LAYERS}
    with torch.device("meta"):
        layout = CaffeAlexNet()
    for name in LAYERS:
        layer = getattr(layout, name)
        values = []
        for kind, blob, shape in zip(("weight", "bias"), blobs[name], (layer.weight.shape, layer.bias.shape), strict=True):
            raw = blob.double_data if len(blob.double_data) else blob.data
            full = np.fromiter(raw, dtype=np.float32, count=len(raw)).reshape(tuple(shape))
            path = q88_params / f"{name}_{kind}.bin"
            if path.stat().st_size != 2 * full.size:
                raise ValueError(f"Expected {full.size:,} Q8.8 words in {path}")
            fixed = np.fromfile(path, dtype="<i2").reshape(full.shape)
            values.append((torch.from_numpy(full), fixed))
        geometry = (layer.stride[0], layer.padding[0], layer.groups) if isinstance(layer, nn.Conv2d) else None
        yield name, geometry, values


def build_backend(output_dir, compiler):
    path = Path(__file__).with_name("dsip_alexnet_mac.cpp")
    suffix = ".dll" if os.name == "nt" else ".so"
    output = output_dir / f"dsip_alexnet_mac{suffix}"
    command = [compiler, "-std=c++20", "-O3", "-march=native", "-shared"]
    command += ["-static-libgcc", "-static-libstdc++"] if os.name == "nt" else ["-fPIC"]
    subprocess.run([*command, str(path), "-o", str(output)], check=True)
    native = ctypes.CDLL(str(output.resolve()))
    int16 = np.ctypeslib.ndpointer(dtype=np.int16, flags="C_CONTIGUOUS")
    uint32 = np.ctypeslib.ndpointer(dtype=np.uint32, flags="C_CONTIGUOUS")
    for function, count in ((native.dsip_conv, 9), (native.dsip_fc, 3)):
        function.argtypes = [int16, int16, uint32, *([ctypes.c_int] * count)]
        function.restype = None
    return native


@dataclass(frozen=True)
class Layer:
    name: str
    geometry: tuple[int, int, int] | None
    fp_weights: torch.Tensor
    fp_bias: torch.Tensor
    q88_weights: torch.Tensor
    q88_aligned_bias: torch.Tensor
    dsip_weights: np.ndarray
    dsip_aligned_bias: np.ndarray

    @classmethod
    def create(cls, name, geometry, values):
        (fp_weights, weights), (fp_bias, bias) = values
        if geometry:
            groups = geometry[2]
            packed = weights.reshape(groups, weights.shape[0] // groups, *weights.shape[1:]).transpose(0, 2, 3, 4, 1)
            dsip_bias = (bias.astype(np.int32) << 2)[None, :, None, None]
        else:
            packed = weights.T
            dsip_bias = (bias.astype(np.int32) << 2)[None, :]
        return cls(name, geometry, fp_weights, fp_bias, torch.tensor(weights, dtype=torch.float64),
                   torch.tensor(bias, dtype=torch.float64) * SCALE, np.ascontiguousarray(packed), dsip_bias)

    def affine(self, image, weights, bias):
        if self.geometry is None:
            return F.linear(image.flatten(1), weights, bias)
        stride, pad, groups = self.geometry
        return F.conv2d(image, weights, bias, stride, pad, groups=groups)

    def dsip_affine(self, image, native, pool):
        image = np.ascontiguousarray(image)
        shape = self.q88_weights.shape
        if self.geometry:
            batch, channels, height, width = image.shape
            filters, _, kernel, _ = shape
            stride, pad, groups = self.geometry
            out_height = (height + 2 * pad - kernel) // stride + 1
            out_width = (width + 2 * pad - kernel) // stride + 1
            sums = np.empty((batch, filters, out_height, out_width), np.uint32)
            function = native.dsip_conv
            args = (channels, height, width, filters, kernel, stride, pad, groups)
        else:
            image = image.reshape(len(image), -1)
            sums = np.empty((len(image), shape[0]), np.uint32)
            function = native.dsip_fc
            args = (shape[1], shape[0])
        tasks = [
            pool.submit(function, image[index:index + 1], self.dsip_weights, sums[index:index + 1], 1, *args)
            for index in range(len(image))
        ]
        for task in tasks:
            task.result()
        # Modulo addition lets us narrow after the sum and recover every low
        # bit of the wrapping MAC/OSP, including a wrapped per-product result.
        acc = (sums & 0xFFFFFF).astype(np.int32)
        acc = (acc ^ 0x800000) - 0x800000
        # LI's 25-bit signed bias addition cannot overflow these operands.
        return ((acc + self.dsip_aligned_bias) >> 2).clip(-32768, 32767).astype(np.int16)


def quantize(x):
    return (x * SCALE).round().clamp(-32768, 32767).to(torch.int16)


def pool_layer(name, values, *, fixed):
    if name not in ("conv1", "conv2", "conv5"):
        return values
    if fixed:
        values = values.to(torch.float64) / SCALE
    if name in ("conv1", "conv2"):
        values = F.local_response_norm(values, 5, alpha=0.0001, beta=0.75, k=1.0)
    values = F.max_pool2d(values, kernel_size=3, stride=2, ceil_mode=True)
    return quantize(values) if fixed else values


def infer(images, layers, native, pool):
    fp32 = torch.from_numpy(images)
    q88 = quantize(fp32.to(torch.float64))
    dsip = q88
    for layer in layers:
        fp32 = layer.affine(fp32, layer.fp_weights, layer.fp_bias)
        # Float64 GEMM represents the int16 products and every sum exactly.
        q88 = layer.affine(q88.to(torch.float64), layer.q88_weights, layer.q88_aligned_bias)
        q88 = (q88 / SCALE).round().clamp(-32768, 32767).to(torch.int16)
        dsip = torch.from_numpy(layer.dsip_affine(dsip.numpy(), native, pool))
        # FC8 uses signed logits in all three software models.
        if layer.name != "fc8":
            fp32 = fp32.relu()
            q88 = q88.clamp_min(0)
            dsip = dsip.clamp_min(0)
        fp32 = pool_layer(layer.name, fp32, fixed=False)
        q88 = pool_layer(layer.name, q88, fixed=True)
        dsip = pool_layer(layer.name, dsip, fixed=True)
    return dsip.numpy(), q88.numpy(), fp32.numpy()


def preprocess(archive, batch):
    from input_preprocess import CAFFE_MEAN_BGR, alexnet_preprocess

    images = np.empty((len(batch), 3, IMAGE_SIZE, IMAGE_SIZE), dtype=np.float32)
    for index, (entry, _) in enumerate(batch):
        with Image.open(BytesIO(archive.read(entry))) as image:
            crop = np.asarray(alexnet_preprocess(image), dtype=np.float64)
        images[index] = (crop[..., ::-1] - CAFFE_MEAN_BGR).transpose(2, 0, 1)
    return images


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--batch-size", type=int, default=16)
    parser.add_argument("--threads", type=int, default=6)
    parser.add_argument("--per-class", type=int, help="Limit images per class for a smaller run")
    parser.add_argument("--caffe-model", type=Path, default=CAFFE_MODEL)
    parser.add_argument("--q88-params", type=Path, default=PARAM_DIR)
    parser.add_argument("--compiler", default=shutil.which("g++") or "g++")
    args = parser.parse_args()
    if min(args.batch_size, args.threads, args.per_class or 1) < 1 or args.per_class == 0:
        parser.error("Batch size, thread count and class limit must be positive")

    args.report.parent.mkdir(parents=True, exist_ok=True)
    sys.path.insert(0, str(MODEL_DIR.parent / "test_img/script"))
    torch.set_num_threads(args.threads)
    started = monotonic()
    native = build_backend(args.report.resolve().parent, args.compiler)
    layers = [Layer.create(*entry) for entry in load_parameters(args.caffe_model, args.q88_params)]
    hits = {name: np.zeros((1000, 2), dtype=np.int64) for name in MODEL_NAMES}
    with ZipFile(args.archive) as archive, ThreadPoolExecutor(max_workers=args.threads) as pool, torch.inference_mode():
        samples, classes = archive_images(archive, args.per_class)
        total = len(samples)
        print(f"Evaluating {total:,} images across {classes:,} classes", flush=True)
        for start in range(0, total, args.batch_size):
            batch = samples[start:start + args.batch_size]
            labels = np.array([label for _, label in batch])
            logits = infer(preprocess(archive, batch), layers, native, pool)
            for name, scores in zip(MODEL_NAMES, logits, strict=True):
                # Stable sorting breaks equal logits by ascending class index.
                ranked = np.argsort(-scores.astype(np.float64), axis=1, kind="stable")[:, :5]
                np.add.at(hits[name][:, 0], labels, ranked[:, 0] == labels)
                np.add.at(hits[name][:, 1], labels, (ranked == labels[:, None]).any(axis=1))
            done = min(start + args.batch_size, total)
            if start == 0 or start // args.batch_size % 10 == 9 or done == total:
                print(f"{done:,}/{total:,} images in {monotonic() - started:.1f} s", flush=True)

    class_sizes = Counter(label for _, label in samples)
    report = {
        "archive": str(args.archive.resolve()),
        "images": total,
        "classes": classes,
        "images_per_class": dict(sorted(class_sizes.items())),
        "seconds": monotonic() - started,
        "models": {},
    }
    for name, counts in hits.items():
        top1, top5 = map(int, counts.sum(axis=0))
        report["models"][name] = {"top1_correct": top1, "top5_correct": top5,
                                  "top1_pct": 100 * top1 / total, "top5_pct": 100 * top5 / total}
        print(f"{name:18s} top-1 {100 * top1 / total:6.2f}% ({top1:,}/{total:,}), "
              f"top-5 {100 * top5 / total:6.2f}% ({top5:,}/{total:,})", flush=True)
    args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
