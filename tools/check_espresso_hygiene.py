#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
"""Repository hygiene and cross-file contract parity gate for bsikar/ra8-espresso."""

from __future__ import annotations

import argparse
import os
import re
import shutil
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

TEXT_EXTS = {".zig", ".zon", ".toml", ".py", ".md", ".yml", ".svg"}
SPDX_EXTS = {".zig", ".zon", ".py"}
STALE_PATTERNS = (
    ("0x2210_0000", "stale IPC/display SRAM address 0x2210_0000"),
    ("0x220F_FF00", "stale NOINIT_CRASHLOG address 0x220F_FF00"),
    ("SRAM_UPPER_COMPAT", "removed SRAM_UPPER_COMPAT shim reference"),
    ("apps/espresso/fw_m33", "stale monorepo path apps/espresso/fw_m33"),
    ("2 MiB", "stale 2 MiB SRAM reference (real RA8D2 SRAM is 1,664 KiB)"),
    ("2 MB", "stale 2 MB SRAM reference (real RA8D2 SRAM is 1,664 KiB)"),
)
BAD_PINMUX_RE = re.compile(r"(?<!ra8-)espresso/specs/pinmux\.json")
SELF_NAME = "check_espresso_hygiene.py"


def iter_files(root: Path) -> list[Path]:
    skip_dirs = {".git", ".zig-cache", "zig-out", "__pycache__"}
    files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in sorted(dirnames) if d not in skip_dirs]
        for name in sorted(filenames):
            files.append(Path(dirpath) / name)
    return files


def check_repo(root: Path) -> list[str]:
    errors: list[str] = []
    files = iter_files(root)

    for path in files:
        rel = path.relative_to(root).as_posix()
        if path.name.endswith("_test.zig"):
            errors.append(f"{rel}: forbidden *_test.zig filename (keep tests inline or under tests/)")

        if path.suffix not in TEXT_EXTS:
            continue

        raw = path.read_bytes()
        non_ascii = [
            i + 1
            for i, line in enumerate(raw.splitlines())
            if any(b > 127 for b in line)
        ]
        if non_ascii:
            errors.append(f"{rel}: non-ASCII bytes on lines {non_ascii[:5]}")

        text = raw.decode("utf-8", errors="replace")

        if path.suffix in SPDX_EXTS:
            head = "\n".join(text.splitlines()[:10])
            if "SPDX-License-Identifier: MIT" not in head:
                errors.append(f"{rel}: missing 'SPDX-License-Identifier: MIT' in first 10 lines")

        if path.name == SELF_NAME:
            continue

        for lineno, line in enumerate(text.splitlines(), 1):
            for pat, reason in STALE_PATTERNS:
                if pat in line:
                    errors.append(f"{rel}:{lineno}: {reason}")
            if BAD_PINMUX_RE.search(line):
                errors.append(f"{rel}:{lineno}: stale espresso/specs/pinmux.json (use ra8-espresso/specs/pinmux.json)")

    # Cross-file IPC base parity (0x2218_0000)
    ipc_files = (
        "src/board/linker_contract.zig",
        "src/board/m33/ipc.zig",
        "src/apps/ui/schedule.zig",
        "src/board/m33/ra8d2_hw.zig",
        "emu/e2e_boot.zig",
        "docs/architecture.md",
    )
    for rel in ipc_files:
        p = root / rel
        if not p.exists():
            errors.append(f"{rel}: missing required file for IPC parity check")
            continue
        if "0x2218_0000" not in p.read_text(encoding="utf-8", errors="replace"):
            errors.append(f"{rel}: missing canonical SRAM_IPC address 0x2218_0000")

    # Cross-file OTA bank size parity (448 KiB)
    lc = root / "src/board/linker_contract.zig"
    ota = root / "src/net/ota_dualchip.zig"
    if lc.exists() and ota.exists():
        lc_txt = lc.read_text(encoding="utf-8", errors="replace")
        ota_txt = ota.read_text(encoding="utf-8", errors="replace")
        if "448 * 1024" not in lc_txt:
            errors.append("src/board/linker_contract.zig: expected 448 * 1024 MRAM app slot size")
        if "pub const max_ra8_image_bytes: u32 = 448 * 1024;" not in ota_txt:
            errors.append("src/net/ota_dualchip.zig: max_ra8_image_bytes must equal 448 * 1024")
    else:
        errors.append("missing linker_contract.zig or ota_dualchip.zig for OTA parity check")

    # Docs SRAM & display FB parity
    for rel in ("README.md", "docs/architecture.md"):
        p = root / rel
        if not p.exists():
            errors.append(f"{rel}: missing required documentation file")
            continue
        txt = p.read_text(encoding="utf-8", errors="replace")
        for token in ("1,664 KiB", "0x2205_0000"):
            if token not in txt:
                errors.append(f"{rel}: missing required memory map token {token!r}")

    # SVG XML validity
    svg = root / "docs/architecture.svg"
    if not svg.exists():
        errors.append("docs/architecture.svg: missing architecture diagram")
    else:
        try:
            ET.parse(svg)
        except ET.ParseError as exc:
            errors.append(f"docs/architecture.svg: invalid XML ({exc})")

    return errors


def _make_clean_fixture(base: Path) -> None:
    files = {
        "README.md": "# demo\n1,664 KiB\n0x2205_0000\n",
        "docs/architecture.md": "# arch\n1,664 KiB\n0x2205_0000\n0x2218_0000\n",
        "docs/architecture.svg": '<svg xmlns="http://www.w3.org/2000/svg"></svg>\n',
        "src/board/linker_contract.zig": "// SPDX-License-Identifier: MIT\n0x2218_0000\n448 * 1024\n",
        "src/board/m33/ipc.zig": "// SPDX-License-Identifier: MIT\n0x2218_0000\n",
        "src/apps/ui/schedule.zig": "// SPDX-License-Identifier: MIT\n0x2218_0000\n",
        "src/board/m33/ra8d2_hw.zig": "// SPDX-License-Identifier: MIT\n0x2218_0000\n",
        "emu/e2e_boot.zig": "// SPDX-License-Identifier: MIT\n0x2218_0000\n",
        "src/net/ota_dualchip.zig": "// SPDX-License-Identifier: MIT\npub const max_ra8_image_bytes: u32 = 448 * 1024;\n",
    }
    for rel, content in files.items():
        p = base / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")


def run_selftest() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="espresso-hygiene-test-"))
    try:
        clean = tmp / "clean"
        _make_clean_fixture(clean)
        errs = check_repo(clean)
        assert not errs, f"clean fixture unexpectedly failed: {errs}"

        bad_ascii = tmp / "bad_ascii"
        _make_clean_fixture(bad_ascii)
        (bad_ascii / "README.md").write_bytes(b"1,664 KiB 0x2205_0000 \xe2\x80\x94 bad\n")
        assert any("non-ASCII" in e for e in check_repo(bad_ascii)), "failed to catch non-ASCII"

        bad_spdx = tmp / "bad_spdx"
        _make_clean_fixture(bad_spdx)
        (bad_spdx / "src/net/ota_dualchip.zig").write_text(
            "pub const max_ra8_image_bytes: u32 = 448 * 1024;\n", encoding="utf-8"
        )
        assert any("SPDX" in e for e in check_repo(bad_spdx)), "failed to catch missing SPDX"

        bad_ipc = tmp / "bad_ipc"
        _make_clean_fixture(bad_ipc)
        (bad_ipc / "src/apps/ui/schedule.zig").write_text(
            "// SPDX-License-Identifier: MIT\n0x2210_0000\n", encoding="utf-8"
        )
        errs_ipc = check_repo(bad_ipc)
        assert any("0x2210_0000" in e for e in errs_ipc), "failed to catch stale 0x2210_0000"

        print("check_espresso_hygiene selftest: PASS (4/4 cases)")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("."), help="Repository root")
    parser.add_argument("--selftest", action="store_true", help="Run built-in self-tests")
    args = parser.parse_args()

    if args.selftest:
        return run_selftest()

    errors = check_repo(args.root.resolve())
    if errors:
        print(f"check_espresso_hygiene: FAIL ({len(errors)} issue(s))")
        for err in errors:
            print(f"  - {err}")
        return 1

    print("check_espresso_hygiene: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
