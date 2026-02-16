import unittest

from fouettes_executor_sdk import banner


class BannerTest(unittest.TestCase):
    def test_banner_contains_sdk_name(self) -> None:
        self.assertIn("fouettes-executor-sdk", banner())


if __name__ == "__main__":
    unittest.main()
