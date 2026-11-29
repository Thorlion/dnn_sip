#!/usr/bin/env python3
"""Export the Q8.8 Caffe AlexNet parameters as a PyTorch state dict."""

import argparse
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile

import numpy as np
import torch
from torch import nn
from torch.nn import functional as F


MODEL_DIR = Path(__file__).resolve().parents[1]
PARAM_DIR = MODEL_DIR / "alexnet_q88"
CHECKPOINT = PARAM_DIR / "alexnet_pytorch_q88.pt"


class CaffeAlexNet(nn.Module):
    """BVLC AlexNet inference with a mean-subtracted BGR input in NCHW order."""

    def __init__(self):
        super().__init__()
        self.conv1 = nn.Conv2d(3, 96, 11, stride=4)
        self.conv2 = nn.Conv2d(96, 256, 5, padding=2, groups=2)
        self.conv3 = nn.Conv2d(256, 384, 3, padding=1)
        self.conv4 = nn.Conv2d(384, 384, 3, padding=1, groups=2)
        self.conv5 = nn.Conv2d(384, 256, 3, padding=1, groups=2)
        self.norm = nn.LocalResponseNorm(5, alpha=0.0001, beta=0.75, k=1.0)
        self.pool = nn.MaxPool2d(3, stride=2, ceil_mode=True)
        self.fc6 = nn.Linear(256 * 6 * 6, 4096)
        self.fc7 = nn.Linear(4096, 4096)
        self.fc8 = nn.Linear(4096, 1000)

    def forward(self, image):
        x = self.pool(self.norm(F.relu(self.conv1(image))))
        x = self.pool(self.norm(F.relu(self.conv2(x))))
        x = F.relu(self.conv3(x))
        x = F.relu(self.conv4(x))
        x = self.pool(F.relu(self.conv5(x)))
        x = F.relu(self.fc6(x.flatten(1)))
        x = F.relu(self.fc7(x))
        return self.fc8(x)


def export_checkpoint(params_dir: Path, output: Path) -> None:
    model = CaffeAlexNet()
    with torch.no_grad():
        for name, parameter in model.named_parameters():
            path = params_dir / f"{name.replace('.', '_')}.bin"
            if path.resolve() == output.resolve():
                raise ValueError(f"Checkpoint destination overlaps the source file {path}")
            if path.stat().st_size != 2 * parameter.numel():
                raise ValueError(f"{path} must contain {parameter.numel():,} little-endian int16 words")
            words = np.fromfile(path, dtype="<i2")
            # Caffe convolutions use OIHW and dense weights use output-major order.
            # Each signed Q8.8 value is exactly representable in float32.
            values = torch.from_numpy(words.astype(np.float32)).reshape_as(parameter)
            parameter.copy_(values / 256)
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary_path = None
    try:
        with NamedTemporaryFile(mode="wb", dir=output.parent, prefix=".alexnet_", delete=False) as temporary:
            temporary_path = Path(temporary.name)
            torch.save(model.state_dict(), temporary)
        temporary_path.replace(output)
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


def load_model(checkpoint: Path = CHECKPOINT) -> CaffeAlexNet:
    model = CaffeAlexNet()
    state_dict = torch.load(checkpoint, map_location="cpu", weights_only=True)
    model.load_state_dict(state_dict)
    return model.eval()


def load_image(path: Path) -> torch.Tensor:
    """Apply the DSIP image preprocessing and decode the Q8.8 pixels."""
    from PIL import Image

    sys.path.insert(0, str(MODEL_DIR.parent / "test_img/script"))
    from input_preprocess import CROP_SIZE, alexnet_preprocess, quantize_caffe_bgr_chw

    with Image.open(path) as photo:
        words = quantize_caffe_bgr_chw(alexnet_preprocess(photo))
    return torch.tensor(words, dtype=torch.float32).reshape(1, 3, CROP_SIZE, CROP_SIZE) / 256


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    export = commands.add_parser("export", help="Convert Q8.8 parameter binaries to a .pt checkpoint")
    export.add_argument("--params", type=Path, default=PARAM_DIR)
    export.add_argument("--output", type=Path, default=CHECKPOINT)
    predict = commands.add_parser("predict", help="Run PyTorch inference and print the top five Caffe classes")
    predict.add_argument("image", type=Path)
    predict.add_argument("--checkpoint", type=Path, default=CHECKPOINT)
    args = parser.parse_args()

    if args.command == "export":
        export_checkpoint(args.params, args.output)
        print(f"Saved PyTorch checkpoint to {args.output.resolve()}")
    else:
        model = load_model(args.checkpoint)
        with torch.inference_mode():
            scores, indices = model(load_image(args.image)).softmax(dim=1)[0].topk(5)
        for index, score in zip(indices.tolist(), scores.tolist()):
            print(f"Class {index}: {100 * score:.4f}%")


if __name__ == "__main__":
    main()
