#!/usr/bin/env python3
"""Generate master and slave IMEM images for 96-filter AlexNet CONV1."""

import argparse
from pathlib import Path

from conv_schedule import KSP_BUFFER_BASES, KSP_LANE_STRIDE, KSP_WORDS, OSP_WORDS, output_tile_rows
from core_compiler import FIELDS, IMEM_DEPTH, encode_instruction, memory_image, write_image
from max_pool_program import emit_pool_store_loop, emit_pooling, store_pool_tile

SYSTEM = Path(__file__).resolve().parents[2] / "new_hw/tb/single_system_single_img"
IMAGE_BASE = 0x10000
WEIGHT_BASE = 0x36000
OUTPUT_BASE = 0x40000
OB_BASE = 0x40000
IMAGE_SIZE = 227
LANES = 64
FILTERS = 96
INPUT_CHANNELS = 3
KERNEL_SIZE = 11
STRIDE = 4
OUTPUT_SIZE = (IMAGE_SIZE - KERNEL_SIZE)//STRIDE + 1
KERNEL_WORDS = KERNEL_SIZE**2
FILTER_WORDS = INPUT_CHANNELS*KERNEL_WORDS
BIAS_BASE = WEIGHT_BASE + FILTERS*FILTER_WORDS
BSP_BASE = 0x20000
OB_WORDS = 1024
SCR_X24 = (24 << 15) | 0x0B
WAIT_ROW = 0x2B
WAIT_DONE = (1 << 12) | WAIT_ROW


def emit_pixel_packer(entry, emit, finish, lanes, *, step=1, load_bias=False):
    """Pack one pixel's filter group, then select the other OB bank."""
    entry(f"pack_pixel_{lanes}")
    for lane in range(lanes):
        emit(**{"OSP mux": lane, "Store OB": 1, "Load OSP": int(lane == 0),
                "OSP delta": step if lane == 0 else 0, "Load BSP": int(load_bias),
                "BSP delta": int(load_bias and lane != 0)})
    finish(**{"OB switch": 1, "BSP clear": int(load_bias)})


def emit_bias_load(p, source, lanes, batch):
    """Load one filter batch into BSP before the slave packs its outputs."""
    p.load(12, source)
    p.load(13, BSP_BASE)
    p.load(9, lanes)
    p.dma(0, 12, 13, 9)
    p.delay((lanes + 5)//6, f"bias_dma_wait_{batch}")


def slave_program(*, pool=False):
    instructions = []
    entries = {}

    def emit(**controls):
        fields = {field.name: 0 for field in FIELDS}
        if unknown := controls.keys() - fields.keys():
            raise ValueError(f"Unknown fields: {unknown}")
        fields.update(controls)
        for field in FIELDS:
            if not field.minimum <= fields[field.name] <= field.maximum:
                raise ValueError(f"PC {len(instructions)}: {field.name} out of range")
        instructions.append(encode_instruction(fields))

    def entry(name):
        entries[name] = len(instructions)

    def finish(*, row_done=False, **controls):
        emit(**controls, **{"Done": 1, "Row done": int(row_done)})

    def mac(**controls):
        emit(**controls, **{"Load IB": 1, "Load KSP": 1, "MULT1": 1, "MULT2": 1})

    def horizontal(ky, initialize, row_done):
        # Entry and exit use the same KSP channel base and OSP row base.
        first_tap = {"Load OSP": int(not initialize), "ACC": int(not initialize)}
        tap = {"IB delta": 1, "KSP delta": 1, "ACC": 2}
        tap_repeats = KERNEL_SIZE - 3
        tap_end = KERNEL_SIZE - 1
        mac(**first_tap, **{"IB clear": 1, "KSP delta": ky*KERNEL_SIZE,
                            "Set breakpoint": 1, "Set iteration": tap_repeats})
        mac(**tap, **{"Conditional loop": 1})
        mac(**tap, **{"Store OSP": 1, "Set breakpoint": 2, "Set iteration": OUTPUT_SIZE - 2})
        mac(**first_tap, **{"IB delta": STRIDE - tap_end, "KSP delta": -tap_end, "OSP delta": 1,
                            "Set breakpoint": 1, "Set iteration": tap_repeats})
        mac(**tap, **{"Conditional loop": 1})
        mac(**tap, **{"Store OSP": 1, "Conditional loop": 2})
        finish(row_done=row_done, **{"KSP delta": -(ky*KERNEL_SIZE + tap_end), "OSP delta": 1 - OUTPUT_SIZE})

    for row_done in (False, True):
        for ky in range(KERNEL_SIZE):
            # The first kernel row of the tile's first channel initializes OSP.
            if ky == 0:
                entry((f"init_{ky}", row_done))
                horizontal(ky, initialize=True, row_done=row_done)
            entry((f"accumulate_{ky}", row_done))
            horizontal(ky, initialize=False, row_done=row_done)

    for step in (0, -1, -2):
        entry(f"next_input_{step}")
        finish(**{"IB switch": 1, "OSP delta": step*OUTPUT_SIZE})
    entry("next_output_row")
    finish(**{"OSP delta": OUTPUT_SIZE})

    entry("begin_channel")
    finish(**{"OSP clear": 1})
    entry("switch_channel")
    finish(**{"OSP clear": 1, "KSP switch": 1})
    if pool:
        tile_rows = output_tile_rows(OUTPUT_SIZE, OUTPUT_SIZE, pool=True)
        emit_pooling(entry, emit, finish, OUTPUT_SIZE, OUTPUT_SIZE, tile_rows, OSP_WORDS)
    pack_step = 2 if pool else 1
    entry("prepare_output")
    finish(**{"OSP clear": 1, "OSP delta": OSP_WORDS - pack_step, "Load BSP": 1})
    emit_pixel_packer(entry, emit, finish, LANES, step=pack_step, load_bias=True)
    emit_pixel_packer(entry, emit, finish, FILTERS - LANES, step=pack_step, load_bias=True)

    if len(instructions) > IMEM_DEPTH:
        raise ValueError("Slave program exceeds IMEM depth")
    return entries, memory_image(dict(enumerate(instructions)))


class MasterProgram:
    """Assemble the RV32 instructions used by the CONV1 schedule."""

    def __init__(self):
        self.instructions = []
        self.labels = {}

    def emit(self, word, comment):
        self.instructions.append((word, comment))

    def label(self, name):
        self.labels[name] = 4*len(self.instructions)

    def immediate(self, rd, rs, value, funct3=0):
        if not -2048 <= value < 2048:
            raise ValueError(f"I-type immediate out of range: {value}")
        mnemonic = {0: "addi", 4: "xori", 7: "andi"}[funct3]
        self.emit(((value & 0xFFF) << 20) | (rs << 15) | (funct3 << 12) | (rd << 7) | 0x13,
                  f"{mnemonic} x{rd}, x{rs}, {value}")

    def load(self, rd, value):
        if -2048 <= value < 2048:
            self.immediate(rd, 0, value)
        else:
            upper = (value + 2048) >> 12
            self.emit((upper << 12) | (rd << 7) | 0x37, f"lui x{rd}, 0x{upper:X}")
            low = value - (upper << 12)
            if low:
                self.immediate(rd, rd, low)

    def load_label(self, rd, name):
        self.emit(lambda pc: (((self.labels[name] + 2048) >> 12) << 12) | (rd << 7) | 0x37,
                  f"lui x{rd}, %hi({name})")
        self.emit(lambda pc: ((self.labels[name] & 0xFFF) << 20) | (rd << 15) | (rd << 7) | 0x13,
                  f"addi x{rd}, x{rd}, %lo({name})")

    def add(self, rd, rs1, rs2):
        self.emit((rs2 << 20) | (rs1 << 15) | (rd << 7) | 0x33, f"add x{rd}, x{rs1}, x{rs2}")

    def branch_nonzero(self, rs, target):
        def encode(pc):
            offset = (self.labels[target] - pc) & 0x1FFF
            return (((offset >> 12) << 31) | (((offset >> 5) & 0x3F) << 25)
                    | (rs << 15) | (1 << 12) | (((offset >> 1) & 0xF) << 8)
                    | (((offset >> 11) & 1) << 7) | 0x63)
        self.emit(encode, f"bne x{rs}, x0, {target}")

    def jump(self, rd, target):
        def encode(pc):
            offset = (self.labels[target] - pc) & 0x1FFFFF
            return (((offset & 0x100000) << 11) | ((offset & 0x7FE) << 20)
                    | ((offset & 0x800) << 9) | (offset & 0xFF000) | (rd << 7) | 0x6F)
        self.emit(encode, f"jal x{rd}, {target}")

    def jump_register(self, rd, rs):
        self.emit((rs << 15) | (rd << 7) | 0x67, f"jalr x{rd}, 0(x{rs})")

    def dma(self, channel, source, dest, size):
        for offset, reg in ((0, source), (4, dest), (8, size), (12, 8)):
            self.emit((offset << 20) | (reg << 15) | (channel << 12) | 0x78,
                      f"DMA_CONFIG dma{channel}, 0x{offset:02x}, x{reg}")

    def delay(self, iterations, name):
        self.load(10, iterations)
        self.label(name)
        self.emit(0x13, "nop")
        self.immediate(10, 10, -1)
        self.branch_nonzero(10, name)

    def image(self, description="96-filter Caffe AlexNet CONV1. Generated by conv1_full_program.py."):
        if len(self.instructions) >= 4096:
            raise ValueError("Master program exceeds IMEM depth")
        lines = [f"// {description}",
                 "// DMA addresses and transfer sizes count 16-bit words."]
        labels_at = {address: name for name, address in self.labels.items()}
        for index, (word, comment) in enumerate(self.instructions):
            pc = 4*index
            if pc in labels_at:
                lines.extend(["", f"// {labels_at[pc]}:"])
            lines.append(f"{(word(pc) if callable(word) else word):08X} // PC {pc:04X}: {comment}")
        return "\n".join(lines) + "\n"


def emit_pixel_store_loop(p, filters):
    """Write one channel group per pixel directly to its pixel-major address."""
    # x16/x17/x18 are the DMA source, destination, and group width. x22 counts
    # pixels, x24 is the packer PC, x28 tracks the current OB bank base.
    p.label("store_tile")
    p.emit(SCR_X24, "SCR x24")
    p.emit(WAIT_DONE, "WAIT_DONE")
    p.dma(1, 16, 17, 18)
    p.immediate(17, 17, filters)
    p.add(16, 16, 18)
    p.immediate(16, 16, OB_WORDS - 1, funct3=7)
    p.immediate(28, 28, OB_WORDS, funct3=4)
    p.add(16, 16, 28)
    p.immediate(22, 22, -1)
    # The next pack uses the other bank and takes at least a full DMA burst.
    p.branch_nonzero(22, "store_tile")
    p.jump_register(0, 29)


def master_program(slave_entries, *, pool=False):
    if not KERNEL_WORDS <= KSP_WORDS < 2*KERNEL_WORDS:
        raise ValueError("The CONV1 schedule requires one weight slice per KSP bank")
    p = MasterProgram()
    tile_rows = output_tile_rows(OUTPUT_SIZE, OUTPUT_SIZE, pool=pool)
    init_offset = slave_entries[("accumulate_0", True)] - slave_entries[("init_0", True)]
    if slave_entries[("accumulate_0", False)] - slave_entries[("init_0", False)] != init_offset:
        raise ValueError("Initialization routines must have the same length")
    def run_slave(name):
        p.load(24, slave_entries[name])
        p.jump(3, "run_slave")

    def prepare_weights(first_filter, channel, buffer):
        p.load(12, WEIGHT_BASE + first_filter*FILTER_WORDS + channel*KERNEL_WORDS)
        p.load(13, KSP_BUFFER_BASES[buffer])
        p.load(14, min(LANES, FILTERS - first_filter))

    # Persistent registers: x5/x6 next input source/IB bank, x16/x17/x18
    # DMA1 source/destination/length, x19 next channel's first row source,
    # x20 OSP-init entry offset, x21 first row prefetched, x28 OB bank base,
    # and x12/x13/x14 next weight source/destination/remaining lanes.
    p.load(8, 1)
    p.load(6, 1024)
    p.load(7, IMAGE_SIZE)
    p.load(11, KERNEL_WORDS)
    p.load(16, OB_BASE)
    p.load(28, OB_BASE)

    # Start with channel 0 in the reset-selected KSP buffer. Further slices
    # go into the inactive buffer during computation of the preceding channel.
    active_buffer = 0
    resident = [(0, 0), None]
    prepare_weights(0, 0, active_buffer)
    p.load(9, LANES)
    p.jump(15, "load_weights")

    shapes = {}
    for first_filter in range(0, FILTERS, LANES):
        lanes = min(LANES, FILTERS - first_filter)
        batch = first_filter // LANES
        p.label(f"filter_group_{batch}")
        emit_bias_load(p, BIAS_BASE + first_filter, lanes, batch)
        p.load(17, OUTPUT_BASE + first_filter)
        p.load(18, lanes)
        for tile, oy in enumerate(range(0, OUTPUT_SIZE, tile_rows)):
            end_oy = min(oy + tile_rows, OUTPUT_SIZE)
            first_y = STRIDE*oy
            rows = end_oy - oy
            name = shapes.setdefault(rows, f"shape_{len(shapes)}")
            # Keep channel 1 and the last outer channel across tiles. The
            # next tile starts with that outer channel and reloads the other.
            channels = range(INPUT_CHANNELS)
            if tile % 2:
                channels = channels[::-1]
            for index, channel in enumerate(channels):
                buffer = resident.index((first_filter, channel))
                run_slave("switch_channel" if buffer != active_buffer else "begin_channel")
                active_buffer = buffer

                incoming = None
                if index + 1 < INPUT_CHANNELS:
                    incoming = (first_filter, channels[index + 1])
                elif end_oy == OUTPUT_SIZE and first_filter + lanes < FILTERS:
                    incoming = (first_filter + lanes, 0)
                prefetch = incoming is not None and incoming not in resident
                if prefetch:
                    write_buffer = 1 - active_buffer
                    prepare_weights(*incoming, write_buffer)
                    resident[write_buffer] = incoming

                next_channel = channels[index + 1] if index + 1 < INPUT_CHANNELS else None
                next_channel_first_row = (IMAGE_BASE + (next_channel*IMAGE_SIZE + first_y)*IMAGE_SIZE
                                          if next_channel is not None else 0)
                p.load(19, next_channel_first_row)
                # The previous channel already loaded row one for this channel.
                p.load(21, int(index != 0))
                p.load(5, IMAGE_BASE + (channel*IMAGE_SIZE + first_y + int(index != 0))*IMAGE_SIZE)
                p.load(20, init_offset if index else 0)
                p.jump(4, name)
                if prefetch:
                    # Any slices that did not fit during MAC must finish
                    # before the next channel can select this KSP buffer.
                    p.jump(31, "finish_prefetch")

            if pool:
                store_pool_tile(p, slave_entries, run_slave, OUTPUT_SIZE, end_oy - oy, lanes,
                                has_previous=oy > 0, has_next=end_oy < OUTPUT_SIZE)
            else:
                run_slave("prepare_output")
                p.load(24, slave_entries[f"pack_pixel_{lanes}"])
                p.load(22, (end_oy - oy)*OUTPUT_SIZE)
                p.jump(29, "store_tile")

    p.label("park")
    p.jump(0, "park")
    p.emit(0x13, "nop")
    p.emit(0x13, "nop")

    ib_wait_iterations = (IMAGE_SIZE + 5)//6
    weight_wait_iterations = (KERNEL_WORDS + 9)//6
    for rows, name in shapes.items():
        count = STRIDE*(rows - 1) + KERNEL_SIZE
        p.label(name)
        p.branch_nonzero(21, f"{name}_first_row_ready")
        p.jump(1, "load_input")
        p.delay(ib_wait_iterations, f"{name}_first_dma_wait")
        p.label(f"{name}_first_row_ready")
        previous_oy = 0
        for y in range(count):
            targets = [(oy, y - STRIDE*oy) for oy in range(rows) if 0 <= y - STRIDE*oy < KERNEL_SIZE]
            run_slave(f"next_input_{targets[0][0] - previous_oy}")
            for index, (oy, ky) in enumerate(targets):
                if index:
                    run_slave("next_output_row")
                initialize = ky == 0
                row_done = index == len(targets) - 1
                refill = index == 0 and y + 1 < count
                operation = f"init_{ky}" if initialize else f"accumulate_{ky}"
                p.load(24, slave_entries[(operation, row_done)])
                if initialize:
                    p.add(24, 24, 20)
                if row_done and y + 1 == count:
                    p.jump(3, "run_channel_tail")
                else:
                    p.jump(3, f"run_pass_{int(refill)}_{int(row_done)}")
                previous_oy = oy
        p.jump_register(0, 4)

    p.label("run_slave")
    p.emit(SCR_X24, "SCR x24")
    p.emit(WAIT_DONE, "WAIT_DONE")
    p.jump_register(0, 3)

    # Reserve control cycles from each horizontal pass's MAC budget for
    # entering/leaving the helper, plus the input DMA when this pass refills IB.
    horizontal_macs = OUTPUT_SIZE*KERNEL_SIZE
    weight_burst_cycles = 6*weight_wait_iterations + 20
    for refill in (0, 1):
        available = horizontal_macs - 16
        if refill:
            available -= 6*ib_wait_iterations + 20
        burst_limit = available // weight_burst_cycles
        for row_done in (0, 1):
            name = f"run_pass_{refill}_{row_done}"
            p.label(name)
            p.emit(SCR_X24, "SCR x24")
            if refill:
                p.jump(1, "load_input")
            p.branch_nonzero(14, f"{name}_prefetch")
            p.label(f"{name}_wait")
            p.emit(WAIT_ROW if row_done else WAIT_DONE, "WAIT_ROW" if row_done else "WAIT_DONE")
            p.jump_register(0, 3)
            p.label(f"{name}_prefetch")
            if refill:
                p.delay(ib_wait_iterations, f"{name}_ib_wait")
            p.load(9, burst_limit)
            p.jump(15, "load_weights")
            p.jump(0, f"{name}_wait")

    p.label("run_channel_tail")
    p.branch_nonzero(19, "run_channel_tail_refill")
    p.jump(0, "run_pass_0_1")
    p.label("run_channel_tail_refill")
    p.immediate(5, 19, 0)
    p.jump(0, "run_pass_1_1")

    p.label("finish_prefetch")
    p.branch_nonzero(14, "load_remaining_weights")
    p.jump_register(0, 31)
    p.label("load_remaining_weights")
    p.immediate(9, 14, 0)
    p.jump(15, "load_weights")
    p.jump_register(0, 31)

    p.label("load_input")
    p.dma(0, 5, 6, 7)
    p.immediate(5, 5, IMAGE_SIZE)
    p.immediate(6, 6, 1024, funct3=4)
    p.jump_register(0, 1)

    p.label("load_weights")
    p.dma(0, 12, 13, 11)
    p.delay(weight_wait_iterations, "weight_dma_wait")
    p.immediate(12, 12, FILTER_WORDS)
    p.immediate(13, 13, KSP_LANE_STRIDE)
    p.immediate(14, 14, -1)
    p.immediate(9, 9, -1)
    p.branch_nonzero(14, "weight_burst_budget")
    p.jump_register(0, 15)
    p.label("weight_burst_budget")
    p.branch_nonzero(9, "load_weights")
    p.jump_register(0, 15)

    emit_pixel_store_loop(p, FILTERS)
    if pool:
        emit_pool_store_loop(p, slave_entries, OUTPUT_SIZE)
        return p.image("96-filter Caffe AlexNet CONV1 with 3x3 stride-2 MAX pooling and weight prefetch.")
    return p.image()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--master", type=Path, default=SYSTEM / "master_mem/conv1_master_imem.mem")
    parser.add_argument("--slave", type=Path, default=SYSTEM / "slave_mem/conv1_slave_imem.mem")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--pool-output", dest="pool", action="store_true", help="Pool in OSP before packing.")
    output.add_argument("--raw-output", dest="pool", action="store_false", help="Store the unpooled ReLU map.")
    parser.set_defaults(pool=False)
    args = parser.parse_args()
    entries, slave = slave_program(pool=args.pool)
    master = master_program(entries, pool=args.pool)
    write_image(args.master, master)
    write_image(args.slave, slave)


if __name__ == "__main__":
    main()
