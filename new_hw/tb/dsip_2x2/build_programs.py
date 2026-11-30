"""Generate partitioned CONV1–5 program banks for the four chain members."""

from dataclasses import replace
from pathlib import Path
import argparse
import sys
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(SOURCE / "new_sw/core_instruction"))

import conv1_full_program as conv1
import conv2_program as conv
from conv3_program import CONV3
from conv4_program import CONV4
from conv5_program import CONV5
from conv_schedule import output_tile_rows

WAIT_DMA0 = 0x0000202B
WAIT_DMA1 = 0x0000302B
REPORT_DONE = 0x00802023  # sw x8, 0(x0). x8 holds 1 for DMA START.
MASTER_BANK_WORDS = 8192
SLAVE_BANK_WORDS = 512
POOLED_LAYERS = (2, 5)  # CONV1 is generated separately.


class ChainProgram(conv1.MasterProgram):
    def label(self, name):
        if name == "park":
            self.emit(WAIT_DMA0, "wait DMA0")
            self.emit(WAIT_DMA1, "wait DMA1")
            self.emit(REPORT_DONE, "report layer completion")
        super().label(name)

    def emit(self, word, comment):
        if isinstance(word, int) and word == conv1.SCR_X24:
            # A buffer switch must wait for the previously launched DMA0.
            super().emit(WAIT_DMA0, "wait for scratchpad refill")
        super().emit(word, comment)

    def dma(self, channel, source, dest, size):
        self.emit((WAIT_DMA0, WAIT_DMA1)[channel], f"wait DMA{channel}")
        super().dma(channel, source, dest, size)

    def delay(self, _iterations, name):
        self.label(name)
        self.emit(WAIT_DMA0, "wait for DMA0 completion")

    def image(self, description=""):
        if len(self.instructions) > MASTER_BANK_WORDS:
            raise ValueError("Chain master program exceeds its ROM bank")
        lines = [f"// {description}"]
        for index, (word, comment) in enumerate(self.instructions):
            pc = index * 4
            if comment.startswith("bne "):
                target = comment.rsplit(", ", 1)[-1]
                if not -4096 <= self.labels[target] - pc < 4096:
                    raise ValueError(f"Branch out of range at {pc:#x}: {comment}")
            value = word(pc) if callable(word) else word
            lines.append(f"{value:08X} // {comment}")
        return "\n".join(lines) + "\n"


def partition_conv1(entries, peer):
    first = peer * conv1.LANES
    count = min(conv1.LANES, conv1.FILTERS - first)
    full_stride = conv1.FILTERS
    emit_store = conv1.emit_pixel_store_loop
    with patch.multiple(
        conv1,
        MasterProgram=ChainProgram,
        FILTERS=count,
        WEIGHT_BASE=conv1.WEIGHT_BASE + first * conv1.FILTER_WORDS,
        BIAS_BASE=conv1.BIAS_BASE + first,
        OUTPUT_BASE=conv1.OUTPUT_BASE + first,
        emit_pixel_store_loop=lambda program, _stride: emit_store(program, full_stride),
    ):
        return conv1.master_program(entries, pool=True)


def partition_layer(entries, layer, peer, *, pool):
    per_group = layer.input_channels // layer.groups
    per_peer = layer.filters // 2
    first_filter = peer * per_peer
    filter_words = per_group * layer.kernel**2
    bias_base = layer.bias_base or conv.WEIGHT_BASE + layer.filters * filter_words
    first_channel = peer * per_group if layer.groups == 2 else 0
    local = replace(
        layer, input_channels=per_group, filters=per_peer, groups=1,
        output_base=layer.output_base + first_filter, bias_base=bias_base + first_filter,
    )
    emit_store = conv.emit_pixel_store_loop
    with patch.multiple(
        conv,
        MasterProgram=ChainProgram,
        WEIGHT_BASE=conv.WEIGHT_BASE + first_filter * filter_words,
        INPUT_BASE=conv.INPUT_BASE + first_channel * layer.size**2,
        emit_pixel_store_loop=lambda program, _stride: emit_store(program, layer.filters),
    ):
        return conv.master_program(entries, local, pool=pool)


def banked(images, words):
    return "".join(f"@{bank * words:08X}\n{image}" for bank, image in enumerate(images))


def build(output):
    output.mkdir(parents=True, exist_ok=True)
    conv1_entries, conv1_image = conv1.slave_program(pool=True)
    for stage, layers in enumerate(((None, conv.CONV2), (CONV3, CONV4, CONV5))):
        master = [[], []]
        slave = []
        for layer in layers:
            if layer is None:
                slave.append(conv1_image)
                for peer in range(2):
                    master[peer].append(partition_conv1(conv1_entries, peer))
            else:
                pool = layer.number in POOLED_LAYERS
                rows = output_tile_rows(layer.size, layer.size, pool=pool)
                entries, image = conv.slave_program(layer.size, rows, layer, pool=pool)
                slave.append(image)
                for peer in range(2):
                    master[peer].append(partition_layer(entries, layer, peer, pool=pool))
        (output / f"stage{stage}_slave.mem").write_text(banked(slave, SLAVE_BANK_WORDS))
        for peer, images in enumerate(master):
            (output / f"dsip{stage*2+peer}_master.mem").write_text(
                banked(images, MASTER_BANK_WORDS)
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    build(parser.parse_args().output)
