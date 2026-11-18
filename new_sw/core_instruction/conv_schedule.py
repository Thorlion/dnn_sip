"""Scratchpad capacity and packing rules shared by the convolution generators."""

KSP_WORDS = 128
KSP_LANE_STRIDE = 256
KSP_BUFFER_BASES = (0x10000, 0x14000)
OSP_WORDS = 512


def output_tile_rows(height, width, *, pool=False):
    """Return the largest row tile that fits one filter's OSP lane."""
    if not 0 < width <= OSP_WORDS or height <= 0:
        raise ValueError("At least one complete output row must fit in OSP")
    if pool and min(height, width) < 3:
        raise ValueError("3x3 max pooling needs at least three rows and columns")
    if height * width <= OSP_WORDS:
        return height
    if not pool:
        return OSP_WORDS // width
    # The tiled stride-2 pool stores one sparse row of horizontal maxima
    # between tiles. Its 2-spaced addresses occupy this many OSP slots.
    carry_span = 2 * ((width - 3) // 2 + 1) - 1
    rows = (OSP_WORDS - carry_span) // width
    rows -= rows % 2  # Keep pooling windows aligned at each tile boundary.
    if rows < 2:
        raise ValueError("Tiled pooling needs two output rows and a carry row in OSP")
    return rows


def fit_weight_burst(cycles, remaining_words, slice_words, burst_cycles):
    """Fit the largest burst of whole channel slices in this filter's lane."""
    if slice_words <= 0 or remaining_words < 0 or remaining_words % slice_words:
        raise ValueError("A weight transfer must start and end on a channel slice")
    for words in range(remaining_words, 0, -slice_words):
        cost = burst_cycles(words)
        if cost <= cycles:
            return words, cost
    return 0, 0
