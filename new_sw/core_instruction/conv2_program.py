#!/usr/bin/env python3
"""Build the DSIP instruction images for grouped AlexNet CONV2."""

import argparse
from dataclasses import dataclass
from pathlib import Path

from conv1_full_program import (
    BSP_BASE, LANES, OB_BASE, OSP_WORDS, SCR_X24, SYSTEM, WAIT_DONE, WAIT_ROW,
    MasterProgram, emit_bias_load, emit_pixel_packer, emit_pixel_store_loop,
)
from conv_schedule import KSP_BUFFER_BASES, KSP_LANE_STRIDE, KSP_WORDS, fit_weight_burst, output_tile_rows
from core_compiler import FIELDS, IMEM_DEPTH, encode_instruction, memory_image, write_image
from max_pool_program import emit_pool_store_loop, emit_pooling, store_pool_tile

INPUT_BASE = 0x10000
WEIGHT_BASE = 0x35000


@dataclass(frozen=True)
class Layer:
    number: int
    size: int
    input_channels: int
    filters: int
    kernel: int
    groups: int
    ksp_channels: int
    output_base: int
    bias_base: int | None = None

    @property
    def batches(self):
        return self.filters // LANES

    @property
    def tile_rows(self):
        return output_tile_rows(self.size, self.size)

    @property
    def ksp_load_words(self):
        return self.ksp_channels*self.kernel**2

CONV2 = Layer(number=2, size=27, input_channels=96, filters=256, kernel=5,
              groups=2, ksp_channels=4, output_base=0x90000)
INPUT_CHANNELS = CONV2.input_channels
SIZE = CONV2.size


def tile_shape(layer, oy, tile_rows):
    padding = layer.kernel // 2
    end_oy = min(oy + tile_rows, layer.size)
    first_y = max(0, oy - padding)
    end_y = min(layer.size, end_oy + padding)
    return (end_oy - oy, first_y - (oy - padding), end_y - first_y), first_y


def input_rows(shape, kernel):
    """Yield the first kernel row, OSP row step, and pass count per IB row."""
    rows, first_y, count = shape
    previous_oy = 0
    for y in range(first_y, first_y + count):
        first_oy = max(0, y - kernel + 1)
        end_oy = min(rows, y + 1)
        yield y - first_oy, first_oy - previous_oy, end_oy - first_oy
        previous_oy = end_oy - 1


def weight_prefetch_plan(row_setups, layer, ib_wait_iterations, *, prefetch_next_channel=False):
    """Prefetch whole filter-channel slices into the inactive KSP buffer."""
    padding = layer.kernel // 2
    # Budget from the MACs and row branch alone. Leave the OSP spacing cycle
    # available as slack in the DMA schedule.
    pass_cycles = layer.size*layer.kernel - padding*(padding + 1) + 1
    lane_words = layer.ksp_load_words
    slice_words = layer.kernel**2
    filter_words = layer.input_channels // layer.groups * slice_words
    lane_step_cycles = 4 if filter_words > 2047 else 3
    lane = offset = 0
    channels = []
    for _ in range(layer.ksp_channels):
        rows = []
        for index, (_, _, passes) in enumerate(row_setups):
            # Leave time for staging the next SCR and entering WAIT_ROW.
            # An IB refill also takes a call, CSR writes, and a DMA drain wait.
            cycles = passes*pass_cycles - 4
            if index + 1 < len(row_setups):
                cycles -= 14 + 6*ib_wait_iterations
            elif prefetch_next_channel:
                # Reserve the last row's issue slot for the next channel's
                # first IB load and the branch that skips it at tile end.
                cycles -= 20 + 6*ib_wait_iterations
            jobs = []
            while lane < LANES:
                left = lane_words - offset
                def burst_cycles(words):
                    # Include command setup, the delay loop and lane advances.
                    return 6*((words + 5)//6) + 13 + (lane_step_cycles if words == left else 0)

                words, cost = fit_weight_burst(cycles, left, slice_words, burst_cycles)
                if not words:
                    break
                end_of_lane = words == left
                jobs.append((words, end_of_lane))
                cycles -= cost
                if end_of_lane:
                    lane += 1
                    offset = 0
                else:
                    offset += words
            rows.append(jobs)
        channels.append(rows)
    return channels, lane_words - offset if offset else 0


def slave_program(width, tile_rows, layer=CONV2, *, paired=False, pool=False):
    """Emit one slave run per IB row and a shared output packer."""
    if not 1 <= layer.ksp_load_words <= KSP_WORDS:
        raise ValueError("Weight chunk must fit in one KSP bank")
    if paired and (tile_rows != layer.size or 2*width*tile_rows > OSP_WORDS):
        raise ValueError("Paired images require two complete spatial maps in OSP")
    if paired and pool:
        raise ValueError("Pooling uses the single-image schedule")
    entries = {}
    instructions = []
    kernel = layer.kernel
    padding = kernel // 2

    def emit(**controls):
        values = {field.name: 0 for field in FIELDS}
        if unknown := controls.keys() - values.keys():
            raise ValueError(f"Unknown fields: {unknown}")
        values.update(controls)
        for field in FIELDS:
            if not field.minimum <= values[field.name] <= field.maximum:
                raise ValueError(f"PC {len(instructions)}: {field.name} out of range")
        instructions.append(encode_instruction(values))

    def entry(name):
        entries[name] = len(instructions)

    def finish(*, row_done=False, **controls):
        emit(**controls, **{"Done": 1, "Row done": int(row_done)})

    def emit_input_row(first_ky, osp_step, pass_count):
        # Each pass uses the same IB row and a different kernel and OSP row.
        emit(**{"IB switch": 1, "KSP delta": first_ky*kernel + padding,
                "OSP delta": osp_step*width, "Set breakpoint": 5, "Set iteration": pass_count - 1})
        first_tap = {"Load OSP": 1, "ACC": 1}
        tap = {"IB delta": 1, "KSP delta": 1, "ACC": 2}

        def mac(**controls):
            emit(**controls, **{"Load IB": 1, "Load KSP": 1, "MULT1": 1, "MULT2": 1})

        if kernel == 3:
            # The next pass's first load and the first interior load both need
            # to miss writes still draining from the previous pass.
            emit()

        # Left windows all start at input column zero, skipping padded taps.
        for ox in range(padding):
            taps = kernel - padding + ox
            if ox == 0:
                mac(**first_tap, **{"IB clear": 1})
            else:
                mac(**first_tap, **{"IB delta": 2 - taps, "KSP delta": 1 - taps, "OSP delta": 1})
            for _ in range(taps - 2):
                mac(**tap)
            if ox == padding - 1 and kernel != 3:
                mac(**tap, **{"Store OSP": 1, "Set breakpoint": 2,
                               "Set iteration": width - 2*padding - 1})
            else:
                mac(**tap, **{"Store OSP": 1})

        # Interior windows advance one pixel and use every tap.
        interior_step = {"IB delta": 2 - kernel, "KSP delta": 1 - kernel, "OSP delta": 1}
        if kernel == 3:
            # Read the following window's partial sum on the middle tap,
            # then restore the current OSP address for its store. The first
            # tap of the following window consumes the held read via MLO.
            interior_windows = width - 2*padding
            prefetch = {"Load OSP": 1, "OSP delta": 1}
            store = {"Store OSP": 1, "OSP delta": -1}
            mac(**first_tap, **interior_step)
            mac(**tap, **prefetch)
            if interior_windows > 1:
                mac(**tap, **store, **{"Set breakpoint": 2, "Set iteration": interior_windows - 2})
                mac(**interior_step, **{"ACC": 1})
                mac(**tap, **prefetch)
                mac(**tap, **store, **{"Conditional loop": 2})
            else:
                mac(**tap, **store)
        else:
            mac(**first_tap, **interior_step, **{"Set breakpoint": 1, "Set iteration": kernel - 3})
            mac(**tap, **{"Conditional loop": 1})
            mac(**tap, **{"Store OSP": 1, "Conditional loop": 2})

        # Right windows drop one trailing tap per pixel.
        for taps in range(kernel - 1, kernel - padding - 1, -1):
            mac(**{"Load OSP": int(kernel != 3), "ACC": 1,
                   "IB delta": 1 - taps, "KSP delta": -taps, "OSP delta": 1})
            for _ in range(taps - 2):
                mac(**tap)
            mac(**tap, **{"Store OSP": 1})
        # Continue at the preceding kernel row and the next OSP row.
        last_tap = kernel - padding - 1
        emit(**{"KSP delta": padding - kernel - last_tap, "OSP delta": 1, "Conditional loop": 5})
        finish(row_done=True, **{"KSP delta": (pass_count - first_ky)*kernel - padding, "OSP delta": -width})

    row_setups = set()
    for oy in range(0, layer.size, tile_rows):
        shape, _ = tile_shape(layer, oy, tile_rows)
        row_setups.update(input_rows(shape, kernel))
    for setup in sorted(row_setups):
        entry(setup)
        emit_input_row(*setup)

    # A tiled pooling schedule preserves the partial maxima above the raw tile.
    entry("clear_tile_osp")
    clear_words = width * tile_rows if pool and tile_rows < layer.size else OSP_WORDS
    blocks, tail = divmod(clear_words, 64)
    emit(**{"OSP clear": 1, "OSP delta": OSP_WORDS - 1,
            "Set breakpoint": 5 if blocks else 0, "Set iteration": max(0, blocks - 1)})
    if blocks:
        emit(**{"Set breakpoint": 6, "Set iteration": 63})
        emit(**{"OSP delta": 1, "Store OSP": 1, "Conditional loop": 6})
        emit(**{"Conditional loop": 5})
    if tail:
        emit(**{"Set breakpoint": 6, "Set iteration": tail - 1})
        emit(**{"OSP delta": 1, "Store OSP": 1, "Conditional loop": 6})
    finish()

    entry("begin_channel")
    finish(**{"OSP clear": 1})
    if paired:
        entry("begin_channel_second")
        finish(**{"OSP clear": 1, "OSP delta": width*tile_rows})
    entry("begin_weight_chunk")
    finish(**{"KSP switch": 1, "OSP clear": 1})
    entry("advance_channel")
    finish(**{"KSP delta": kernel**2})
    entry("rewind_ksp")
    finish(**{"KSP delta": (-layer.ksp_load_words) % KSP_WORDS})

    if pool:
        emit_pooling(entry, emit, finish, width, layer.size, tile_rows, OSP_WORDS)
    pack_step = 2 if pool else 1
    entry("prepare_output")
    finish(**{"OSP clear": 1, "OSP delta": OSP_WORDS - pack_step, "Load BSP": 1})
    if paired:
        entry("prepare_output_second")
        finish(**{"OSP clear": 1, "OSP delta": width*tile_rows - 1, "Load BSP": 1})
    emit_pixel_packer(entry, emit, finish, LANES, step=pack_step, load_bias=not paired)

    if len(instructions) > IMEM_DEPTH:
        raise ValueError("Slave program exceeds IMEM depth")
    return entries, memory_image(dict(enumerate(instructions)))


def master_program(entries, layer=CONV2, *, second_image=None, pool=False):
    p = MasterProgram()
    paired = second_image is not None
    if paired and pool:
        raise ValueError("Pooling uses the single-image schedule")
    size = layer.size
    channels_per_group = layer.input_channels // layer.groups
    if channels_per_group % layer.ksp_channels:
        raise ValueError("The KSP chunk must divide the input channels per group")
    weight_chunks = channels_per_group // layer.ksp_channels
    tile_rows = output_tile_rows(size, size, pool=pool)
    overlap_weights = weight_chunks > 1 or layer.batches > 1 or tile_rows < size
    ib_wait_iterations = max(1, (size + 2)//6)
    filters_per_group = layer.filters // layer.groups
    filter_words = channels_per_group*layer.kernel**2
    bias_base = layer.bias_base
    if bias_base is None:
        bias_base = WEIGHT_BASE + layer.filters*filter_words

    def run_slave(name):
        p.load(24, entries[name])
        p.jump(3, "run_slave")

    def prefetch_weight(words, end_of_lane):
        p.load(9, words)
        p.load(10, (words + 5)//6)
        p.jump(1, "prefetch_weight_slice")
        if end_of_lane:
            if filter_words > 2047:
                p.add(12, 12, 25)
                p.immediate(12, 12, -layer.ksp_load_words)
            else:
                p.immediate(12, 12, filter_words - layer.ksp_load_words)
            p.immediate(13, 13, KSP_LANE_STRIDE - layer.ksp_load_words)
            p.immediate(14, 14, -1)

    def run_input_rows(row_setups, name, weight_jobs=()):
        if not paired:
            first_row_ready = f"{name}_first_row_ready"
            p.branch_nonzero(31, first_row_ready)
            p.immediate(5, 19, 0)
        p.jump(1, "load_input")
        p.delay((size + 9)//6, f"{name}_first_dma_wait")
        if not paired:
            p.load(31, 1)
            p.label(first_row_ready)
            p.immediate(29, 29, -1)
        p.load(24, entries[row_setups[0]])
        for row in range(len(row_setups)):
            p.emit(SCR_X24, "SCR x24")
            refill_ib = row + 1 < len(row_setups)
            jobs = weight_jobs[row] if weight_jobs else ()
            if refill_ib:
                p.jump(1, "load_input")
                if jobs:
                    p.delay(ib_wait_iterations, f"{name}_ib_wait_{row}")
            elif not paired:
                # Fill the other IB bank while the slave runs the last row.
                # load_input leaves x5 at row two of the successor channel.
                prefetch = f"{name}_prefetch_next_channel"
                weights = f"{name}_last_row_weights"
                p.branch_nonzero(29, prefetch)
                p.jump(0, weights)
                p.label(prefetch)
                p.immediate(5, 19, size**2)
                p.jump(1, "load_input")
                if jobs:
                    p.delay(ib_wait_iterations, f"{name}_next_channel_ib_wait")
                p.label(weights)
            for words, end_of_lane in jobs:
                prefetch_weight(words, end_of_lane)
            if refill_ib:
                # Stage the next PC so its SCR immediately follows WAIT_ROW.
                p.load(24, entries[row_setups[row + 1]])
            p.emit(WAIT_ROW, "WAIT_ROW")

    def select_input_plane():
        if paired:
            # Run A with the current KSP slice, then use that slice for B.
            # x29 is free here and leaves the prefetch routine's x4 intact.
            p.immediate(5, 19, 0)
            p.jump_register(29, 21)
            run_slave("begin_channel_second")
            p.add(5, 19, 31)

    def store_output(prepare, rows):
        run_slave(prepare)
        p.load(24, entries[f"pack_pixel_{LANES}"])
        p.load(22, rows*size)
        p.jump(29, "store_tile")

    # x5/x6 track the next IB source and bank. x16..x18 hold DMA1 CSRs.
    # x19/x21 select the current input plane and row schedule. x22 holds the
    # next tile or group's weight base, then counts pixels during packing.
    # x23/x26 select the KSP bank and current chunk. x28 is the OB bank base.
    # During single-image compute, x29 counts the tile's remaining channels
    # and x31 records whether the first channel has primed the IB stream.
    p.load(6, 1024)
    p.load(7, size)
    p.load(8, 1)
    p.load(11, layer.ksp_load_words)
    p.load(15, KSP_BUFFER_BASES[0] ^ KSP_BUFFER_BASES[1])
    p.load(16, OB_BASE)
    p.load(18, LANES)
    p.load(28, OB_BASE)
    p.load(23, KSP_BUFFER_BASES[1])
    if paired:
        second_input_base, second_output_base = second_image
        p.load(31, second_input_base - INPUT_BASE)
    if filter_words > 2047:
        p.load(25, filter_words)
    if paired:
        p.load(12, bias_base)
        p.load(13, BSP_BASE)
        p.dma(0, 12, 13, 8)

    shapes = {}
    for batch in range(layer.batches):
        first_filter = batch*LANES
        group = first_filter // filters_per_group
        first_channel = group*channels_per_group
        p.label(f"filter_group_{batch}")
        if not paired:
            emit_bias_load(p, bias_base + first_filter, LANES, batch)
        p.load(17, layer.output_base + first_filter)
        for oy in range(0, size, tile_rows):
            shape, first_y = tile_shape(layer, oy, tile_rows)
            rows = shape[0]
            name = shapes.setdefault(shape, f"shape_{len(shapes)}")
            run_slave("clear_tile_osp")
            p.load_label(21, name)
            p.load(19, INPUT_BASE + (first_channel*size + first_y)*size)
            if not paired:
                p.load(29, channels_per_group)
                p.load(31, 0)
            p.load(26, WEIGHT_BASE + first_filter*filter_words)
            if overlap_weights:
                p.load_label(20, f"{name}_prefetch")
                next_batch = batch if oy + rows < size else batch + 1
                has_next_batch = next_batch < layer.batches
                p.load(22, WEIGHT_BASE + next_batch*LANES*filter_words if has_next_batch else 0)
            batch_entry = "compute_batch"
            if overlap_weights and (oy > 0 or batch > 0):
                batch_entry = "compute_prefetched_batch"
            p.jump(2, batch_entry)
            if pool:
                store_pool_tile(p, entries, run_slave, size, rows, LANES,
                                has_previous=oy > 0, has_next=oy + rows < size)
            else:
                store_output("prepare_output", rows)
            if paired:
                p.load(17, second_output_base + first_filter)
                store_output("prepare_output_second", rows)

    p.label("park")
    p.jump(0, "park")
    p.emit(0x13, "nop")
    p.emit(0x13, "nop")

    p.label("compute_batch")
    p.load(27, weight_chunks)
    p.label("weight_chunk")
    p.immediate(12, 26, 0)
    p.immediate(13, 23, 0)
    p.load(14, LANES)
    p.jump(1, "load_weights")
    if overlap_weights:
        p.jump(0, "weight_chunk_ready")
        p.label("compute_prefetched_batch")
        p.load(27, weight_chunks)
        p.label("weight_chunk_ready")
    # Set up the first channel while switching to the newly loaded KSP bank.
    run_slave("begin_weight_chunk")
    p.emit((15 << 20) | (23 << 15) | (4 << 12) | (23 << 7) | 0x33, "xor x23, x23, x15")
    if overlap_weights:
        p.immediate(27, 27, -1)
        p.branch_nonzero(27, "compute_with_weight_prefetch")
        p.branch_nonzero(22, "compute_with_batch_prefetch")
    p.load(30, layer.ksp_channels)
    p.jump(0, "compute_channel")
    p.label("input_channel")
    run_slave("begin_channel")
    p.label("compute_channel")
    select_input_plane()
    p.jump_register(29 if paired else 4, 21)
    run_slave("advance_channel")
    p.immediate(19, 19, size**2)
    p.immediate(30, 30, -1)
    p.branch_nonzero(30, "input_channel")
    run_slave("rewind_ksp")
    if not overlap_weights:
        p.immediate(26, 26, layer.ksp_load_words)
        p.immediate(27, 27, -1)
        p.branch_nonzero(27, "weight_chunk")
    p.jump_register(0, 2)

    if overlap_weights:
        p.label("compute_with_weight_prefetch")
        # The next chunk's DMA cursor walks the inactive bank across channels.
        p.immediate(12, 26, layer.ksp_load_words)
        p.jump(0, "prefetch_inactive_ksp")
        p.label("compute_with_batch_prefetch")
        p.immediate(12, 22, 0)
        p.label("prefetch_inactive_ksp")
        p.immediate(13, 23, 0)
        p.load(14, LANES)
        p.jump_register(4, 20)
        p.branch_nonzero(14, "load_remaining_weights")
        p.jump(0, "weight_prefetch_done")
        p.label("load_remaining_weights")
        p.jump(1, "load_weights")
        p.label("weight_prefetch_done")
        p.branch_nonzero(27, "advance_weight_chunk")
        p.jump_register(0, 2)
        p.label("advance_weight_chunk")
        p.immediate(26, 26, layer.ksp_load_words)
        p.jump(0, "weight_chunk_ready")

    for shape, name in shapes.items():
        p.label(name)
        row_setups = list(input_rows(shape, layer.kernel))
        run_input_rows(row_setups, name)
        p.jump_register(0, 29 if paired else 4)
        if overlap_weights:
            p.label(f"{name}_prefetch")
            channels, unfinished = weight_prefetch_plan(
                row_setups, layer, ib_wait_iterations, prefetch_next_channel=not paired,
            )
            channels = [tuple(tuple(row) for row in jobs) for jobs in channels]
            shared = {}
            for jobs in dict.fromkeys(channels):
                if channels.count(jobs) > 1:
                    shared[jobs] = f"{name}_prefetch_rows_{len(shared)}"
            for channel, jobs in enumerate(channels):
                if channel:
                    run_slave("begin_channel")
                select_input_plane()
                if jobs in shared:
                    p.jump(30, shared[jobs])
                else:
                    run_input_rows(row_setups, f"{name}_prefetch_{channel}", jobs)
                run_slave("advance_channel")
                p.immediate(19, 19, size**2)
            run_slave("rewind_ksp")
            if unfinished:
                prefetch_weight(unfinished, True)
            p.jump_register(0, 4)
            for jobs, label in shared.items():
                p.label(label)
                run_input_rows(row_setups, label, jobs)
                p.jump_register(0, 30)

    p.label("run_slave")
    p.emit(SCR_X24, "SCR x24")
    p.emit(WAIT_DONE, "WAIT_DONE")
    p.jump_register(0, 3)

    p.label("load_input")
    p.dma(0, 5, 6, 7)
    p.immediate(5, 5, size)
    p.immediate(6, 6, 1024, funct3=4)
    p.jump_register(0, 1)

    p.label("load_weights")
    p.dma(0, 12, 13, 11)
    p.delay((layer.ksp_load_words + 9)//6, "weight_dma_wait")
    if filter_words > 2047:
        p.add(12, 12, 25)
    else:
        p.immediate(12, 12, filter_words)
    p.immediate(13, 13, KSP_LANE_STRIDE)
    p.immediate(14, 14, -1)
    p.branch_nonzero(14, "load_weights")
    p.jump_register(0, 1)

    if overlap_weights:
        p.label("prefetch_weight_slice")
        p.dma(0, 12, 13, 9)
        p.label("prefetch_weight_wait")
        p.emit(0x13, "nop")
        p.immediate(10, 10, -1)
        p.branch_nonzero(10, "prefetch_weight_wait")
        p.add(12, 12, 9)
        p.add(13, 13, 9)
        p.jump_register(0, 1)

    emit_pixel_store_loop(p, layer.filters)
    if pool:
        emit_pool_store_loop(p, entries, size)
        return p.image(f"{layer.filters}-filter AlexNet CONV{layer.number} with 3x3 stride-2 MAX pooling.")
    if paired:
        return p.image(f"Paired-image {layer.filters}-filter CONV{layer.number}.")
    return p.image(f"{layer.filters}-filter CONV{layer.number}. Generated by conv{layer.number}_program.py.")


def main(layer=CONV2):
    parser = argparse.ArgumentParser(description=f"Build the DSIP instruction images for AlexNet CONV{layer.number}.")
    stem = f"conv{layer.number}"
    parser.add_argument("--master", type=Path, default=SYSTEM / f"master_mem/{stem}_master_imem.mem")
    parser.add_argument("--slave", type=Path, default=SYSTEM / f"slave_mem/{stem}_slave_imem.mem")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--pool-output", dest="pool", action="store_true", help="Store the max-pooled map.")
    output.add_argument("--raw-output", dest="pool", action="store_false", help="Store the unpooled ReLU map.")
    parser.set_defaults(pool=False)
    args = parser.parse_args()
    tile_rows = output_tile_rows(layer.size, layer.size, pool=args.pool)
    entries, slave = slave_program(layer.size, tile_rows, layer, pool=args.pool)
    write_image(args.master, master_program(entries, layer, pool=args.pool))
    write_image(args.slave, slave)


if __name__ == "__main__":
    main()
