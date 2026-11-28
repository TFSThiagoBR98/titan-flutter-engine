#!/usr/bin/env python3
import unittest
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).parent))

from patch_series import (
    collect_patch_paths,
    parse_all_series,
    parse_series,
    parse_series_directories,
)


class PatchSeriesTest(unittest.TestCase):
    def test_collects_paths_from_all_patch_files(self) -> None:
        samples = {
            "always.patch": """\
diff --git a/engine/src/always.gn b/engine/src/always.gn
index 1111111..2222222 100644
--- a/engine/src/always.gn
+++ b/engine/src/always.gn
""",
            "dependency.patch": """\
# Repo: engine/src/flutter/third_party/swiftshader
diff --git a/third_party/marl/BUILD.gn b/third_party/marl/BUILD.gn
index 3333333..4444444 100644
--- a/third_party/marl/BUILD.gn
+++ b/third_party/marl/BUILD.gn
diff --git a/third_party/marl/created.gn b/third_party/marl/created.gn
new file mode 100644
--- /dev/null
+++ b/third_party/marl/created.gn
""",
        }
        with TemporaryDirectory() as temporary_directory:
            patch_paths = []
            for name, contents in samples.items():
                patch_path = Path(temporary_directory) / name
                patch_path.write_text(contents, encoding="utf-8")
                patch_paths.append(patch_path)

            self.assertEqual(
                collect_patch_paths(patch_paths),
                [
                    ".\tengine/src/always.gn",
                    "engine/src/flutter/third_party/swiftshader\tthird_party/marl/BUILD.gn",
                    "engine/src/flutter/third_party/swiftshader\tthird_party/marl/created.gn",
                ],
            )

    def test_filters_entries_by_cpu_and_libc(self) -> None:
        series = """
        # Always applied.
        impeller-vulkan
        cross-linux-arm cpu=arm
        musl libc=musl
        """

        self.assertEqual(
            parse_series(series, cpu="x64", libc="glibc"),
            ["impeller-vulkan"],
        )
        self.assertEqual(
            parse_series(series, cpu="arm", libc="glibc"),
            ["impeller-vulkan", "cross-linux-arm"],
        )
        self.assertEqual(
            parse_series(series, cpu="arm", libc="musl"),
            ["impeller-vulkan", "cross-linux-arm", "musl"],
        )

    def test_returns_all_entries_for_the_unconditional_build_series(self) -> None:
        series = """
        linux-target-matrix cpu=arm
        linux-compiler-runtime libc=musl
        linux-musl cpu=arm libc=musl
        """

        self.assertEqual(
            parse_all_series(series),
            ["linux-target-matrix", "linux-compiler-runtime", "linux-musl"],
        )

    def test_concatenates_base_and_extra_series_in_order(self) -> None:
        with TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            base_directory = root / "base"
            extra_directory = root / "extra"
            base_folder = base_directory / "base-group"
            extra_folder = extra_directory / "extra-group"
            base_folder.mkdir(parents=True)
            extra_folder.mkdir(parents=True)
            (base_directory / "series").write_text("base-group\n", encoding="utf-8")
            (extra_directory / "series").write_text(
                "extra-group\n", encoding="utf-8"
            )

            self.assertEqual(
                parse_series_directories([base_directory, extra_directory]),
                [base_folder, extra_folder],
            )

    def test_rejects_missing_folder_in_an_extra_series(self) -> None:
        with TemporaryDirectory() as temporary_directory:
            extra_directory = Path(temporary_directory) / "extra"
            extra_directory.mkdir()
            (extra_directory / "series").write_text(
                "missing-group\n", encoding="utf-8"
            )

            with self.assertRaisesRegex(
                ValueError,
                f"patch folder does not exist: {extra_directory / 'missing-group'}",
            ):
                parse_series_directories([extra_directory])


if __name__ == "__main__":
    unittest.main()
