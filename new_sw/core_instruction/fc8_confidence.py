#!/usr/bin/env python3
"""Read signed Q8.8 FC8 logits and report softmax confidence."""

import argparse
import math
from pathlib import Path

from conv2_prepare_input import read_words
from fc_program import OUTPUTS


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logits", type=Path, help="FC8 feature-map .mem file")
    parser.add_argument("--class-id", type=int, default=7, help="Caffe class index (default: rooster)")
    args = parser.parse_args()
    if not 0 <= args.class_id < OUTPUTS[8]:
        parser.error(f"--class-id must be in 0..{OUTPUTS[8] - 1}")

    logits = read_words(args.logits, OUTPUTS[8])
    top = max(range(len(logits)), key=logits.__getitem__)
    peak = logits[top]
    scores = [math.exp((logit - peak) / 256) for logit in logits]
    total = math.fsum(scores)
    rank = 1 + sum(logit > logits[args.class_id] for logit in logits)
    print(f"Class {args.class_id}: {100 * scores[args.class_id] / total:.12g}% (rank {rank})")
    print(f"Top class {top}: {100 / total:.6f}%")


if __name__ == "__main__":
    main()
