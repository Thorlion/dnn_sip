#!/usr/bin/env python3
"""Pool CONV5's bias-added ReLU output into the 256x6x6 Caffe FC6 input."""

import argparse
from pathlib import Path

from conv2_prepare_input import pool_to_chw, read_words
from conv5_program import CONV5
from core_compiler import write_image


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--conv5-output", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.resolve() == args.conv5_output.resolve():
        parser.error("Output must be a separate file")
    words = read_words(args.conv5_output, CONV5.size**2 * CONV5.filters)
    if any(word < 0 for word in words):
        parser.error("Expected the unpooled CONV5 output after ReLU")
    pooled = pool_to_chw(words, CONV5.size, CONV5.filters)
    write_image(args.output, "".join(f"{word:04X}\n" for word in pooled))
    print(f"Wrote {len(pooled):,} Q8.8 words in CHW order to {args.output}")


if __name__ == "__main__":
    main()
