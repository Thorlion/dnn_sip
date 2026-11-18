import unittest

from conv_schedule import fit_weight_burst, output_tile_rows


class ConvScheduleTests(unittest.TestCase):
    def test_alexnet_output_tiles(self):
        self.assertEqual(output_tile_rows(55, 55), 9)
        self.assertEqual(output_tile_rows(55, 55, pool=True), 8)
        self.assertEqual(output_tile_rows(27, 27, pool=True), 18)
        self.assertEqual(output_tile_rows(13, 13, pool=True), 13)

    def test_weight_window_cannot_split_channel_slice(self):
        # The burst fits four slices with 12 cycles to spare, but not five.
        self.assertEqual(fit_weight_burst(100, 125, 25, lambda words: words // 25 * 22), (100, 88))
        self.assertEqual(fit_weight_burst(21, 125, 25, lambda words: words // 25 * 22), (0, 0))

    def test_weight_window_accounts_for_lane_advance(self):
        # Ending a lane costs an extra three cycles in this example.
        words, cycles = fit_weight_burst(90, 75, 25, lambda n: 15 + n + (3 if n == 75 else 0))
        self.assertEqual((words, cycles), (50, 65))
