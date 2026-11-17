"""Emit in-place AlexNet 3x3, stride-2 MAX pooling for the single-image schedule."""


def pooled_size(size):
    return (size - 3) // 2 + 1


def emit_pooling(entry, emit, finish, width, height, tile_rows, osp_words):
    columns = pooled_size(width)
    carry = osp_words - (2 * columns - 1)
    tiled = tile_rows < height
    if tiled and (tile_rows % 2 or tile_rows * width > carry):
        raise ValueError("Pooling tiles need an even height and room for one sparse carry row")

    def emit_max_row(read_offsets, dest_offset):
        emit(**{"Set breakpoint": 6, "Set iteration": columns - 1})
        previous = 0
        for index, offset in enumerate(read_offsets):
            emit(**{"OSP delta": offset - previous, "Load OSP": 1, "MAX/MAC": 1,
                    "ACC": 1 if index == 0 else 3})
            if index == 0:
                # On loopback, the first load is at N+3 after the previous
                # store issued. Use the N+4 issue slot to carry EOA forward.
                emit(**{"MAX/MAC": 1, "ACC": 2})
            previous = offset
        emit(**{"OSP delta": dest_offset - previous, "Store OSP": 1, "MAX/MAC": 1, "ACC": 2})
        # The loop branch at N+2 starts the next window at N+3.
        emit()
        emit(**{"OSP delta": 2 - dest_offset, "Conditional loop": 6})

    def emit_pass(name, rows, row_step, offsets):
        entry(name)
        emit(**{"OSP clear": 1, "Set breakpoint": 7, "Set iteration": rows - 1})
        emit_max_row(offsets, 0)
        emit(**{"OSP delta": row_step - 2 * columns, "Conditional loop": 7})
        finish()

    for rows in sorted({min(tile_rows, height - oy) for oy in range(0, height, tile_rows)}):
        # Store each horizontal maximum at its window's first column.
        emit_pass(f"pool_horizontal_{rows}", rows, width, (0, 1, 2))
        if rows >= 3:
            # Store each regular pooled row at its first horizontal input row.
            emit_pass(f"pool_vertical_{rows}", pooled_size(rows), 2 * width, (0, width, 2 * width))

    entry("pool_next_output_row")
    finish(**{"OSP delta": 2 * width - 2 * columns})

    if tiled:
        # The first output row in the next tile spans the two previous rows
        # and row zero. Preserve their partial maximum in the high OSP slots.
        tail = (tile_rows - 2) * width
        entry("pool_save_tail")
        emit(**{"OSP clear": 1, "OSP delta": tail})
        emit_max_row((0, width), carry - tail)
        finish()

        entry("pool_boundary")
        emit(**{"OSP clear": 1, "OSP delta": carry})
        emit_max_row((0, -carry), 0)
        finish()

        entry("prepare_pool_boundary")
        finish(**{"OSP clear": 1, "OSP delta": carry - 2, "Load BSP": 1})


def store_pool_tile(p, entries, run_slave, width, rows, lanes, *, has_previous, has_next):
    """Pool a finished tile and keep the existing pixel-major DMA1 store loop."""
    pack = entries[f"pack_pixel_{lanes}"]
    run_slave(f"pool_horizontal_{rows}")
    if has_previous:
        run_slave("pool_boundary")
        run_slave("prepare_pool_boundary")
        p.load(24, pack)
        p.load(22, pooled_size(width))
        p.jump(29, "store_tile")

    output_rows = pooled_size(rows)
    if output_rows:
        run_slave(f"pool_vertical_{rows}")
        run_slave("prepare_output")
        p.load(24, pack)
        p.load(9, output_rows)
        p.jump(30, "store_pool_rows")

    if has_next:
        run_slave("pool_save_tail")


def emit_pool_store_loop(p, entries, width):
    """Run the existing pack/store loop over the sparse pooled rows in OSP."""
    p.label("store_pool_rows")
    p.load(22, pooled_size(width))
    p.jump(29, "store_tile")
    p.immediate(9, 9, -1)
    p.branch_nonzero(9, "advance_pool_output")
    p.jump_register(0, 30)

    p.label("advance_pool_output")
    p.immediate(4, 24, 0)
    p.load(24, entries["pool_next_output_row"])
    p.jump(3, "run_slave")
    p.immediate(24, 4, 0)
    p.jump(0, "store_pool_rows")
