#!/usr/bin/env python3
"""Generate paired-image master and slave programs for AlexNet CONV3–5."""

import sys
from pathlib import Path

SYSTEM = Path(__file__).resolve().parent
sys.path.insert(0, str(SYSTEM.parents[2] / "new_sw/core_instruction"))

from conv2_program import master_program, slave_program
from conv3_program import CONV3
from conv4_program import CONV4
from conv5_program import CONV5
from core_compiler import write_image

SECOND_IMAGE = (0x20000, 0x120000)  # Input and output OM word addresses.


def main():
    for layer in (CONV3, CONV4, CONV5):
        entries, slave = slave_program(layer.size, layer.size, layer, paired=True)
        master = master_program(entries, layer, second_image=SECOND_IMAGE)
        stem = f"conv{layer.number}_double_img"
        write_image(SYSTEM / "master_mem" / f"{stem}_master_imem.mem", master)
        write_image(SYSTEM / "slave_mem" / f"{stem}_slave_imem.mem", slave)


if __name__ == "__main__":
    main()
