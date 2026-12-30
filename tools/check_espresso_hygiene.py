#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
"""Repository hygiene and cross-file contract parity gate for bsikar/ra8-espresso-controller."""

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
    ("docs/reference/ra8d2-hardware-user-manual.pdf", "stale missing local PDF reference"),
)
BAD_PINMUX_RE = re.compile(r"(?:^|[\s(\`\'\"])espresso/specs/pinmux\.json")
FLOAT_FIELD_RE = re.compile(r"\.([a-z0-9_]+)\s*=\s*([0-9]+(?:\.[0-9]+)?)")
SELF_NAME = "check_espresso_hygiene.py"


def iter_files(root: Path) -> list[Path]:
    skip_dirs = {".git", ".zig-cache", "zig-out", "zig-pkg", "__pycache__"}
    files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in sorted(dirnames) if d not in skip_dirs]
        for name in sorted(filenames):
            files.append(Path(dirpath) / name)
    return files


def _parse_float_fields(text: str) -> dict[str, float]:
    out: dict[str, float] = {}
    for m in FLOAT_FIELD_RE.finditer(text):
        out[m.group(1)] = float(m.group(2))
    return out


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
                errors.append(f"{rel}:{lineno}: stale espresso/specs/pinmux.json (use ra8-espresso-controller/specs/pinmux.json)")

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

    # Thermal threshold parity: gaggia_e24.zig & cpu1_main.zig calibrated cutoffs MUST sit below 155 C thermostat
    e24_path = root / "src/board/gaggia_e24.zig"
    cpu1_path = root / "src/cpu1_main.zig"
    if e24_path.exists():
        e24_vals = _parse_float_fields(e24_path.read_text(encoding="utf-8", errors="replace"))
        sw_cut = e24_vals.get("sw_hard_cutoff_c")
        tstat = e24_vals.get("series_thermostat_c")
        tco = e24_vals.get("tco_fuse_c")
        if sw_cut is None or tstat is None or tco is None:
            errors.append("src/board/gaggia_e24.zig: missing thermal hierarchy limits")
        elif not (sw_cut < tstat < tco and sw_cut <= 152.0):
            errors.append(
                f"src/board/gaggia_e24.zig: invalid thermal hierarchy sw_hard_cutoff_c={sw_cut} < series_thermostat_c={tstat} < tco_fuse_c={tco}"
            )
    if cpu1_path.exists():
        cpu1_vals = _parse_float_fields(cpu1_path.read_text(encoding="utf-8", errors="replace"))
        abs_max = cpu1_vals.get("abs_max_boiler_c")
        steam_max = cpu1_vals.get("max_steam_boiler_c")
        dry_rate = cpu1_vals.get("dry_fire_rate_c_per_s")
        if abs_max is None or abs_max >= 155.0:
            errors.append(f"src/cpu1_main.zig: calibrated abs_max_boiler_c ({abs_max}) must be < 155.0 C thermostat")
        if steam_max is None or steam_max > 150.0:
            errors.append(f"src/cpu1_main.zig: calibrated max_steam_boiler_c ({steam_max}) must be <= 150.0 C")
        if dry_rate is None or dry_rate > 3.0:
            errors.append(f"src/cpu1_main.zig: calibrated dry_fire_rate_c_per_s ({dry_rate}) must be <= 3.0 C/s for 1.10 kg boiler")

    # Parts manifest parity check (pins for rotary encoder, NAU7802 scale, ESP32-C6, GPT3 B)
    manifest = root / "parts/manifest.toml"
    if manifest.exists():
        m_txt = manifest.read_text(encoding="utf-8", errors="replace")
        for req_tok in ("P112/GTIOC3B", "P300", "P407", "P601", "1.6 s"):
            if req_tok not in m_txt:
                errors.append(f"parts/manifest.toml: missing required hardware parity token {req_tok!r}")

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
        "src/board/gaggia_e24.zig": (
            "// SPDX-License-Identifier: MIT\n"
            ".sw_hard_cutoff_c = 152.0,\n"
            ".series_thermostat_c = 155.0,\n"
            ".tco_fuse_c = 184.0,\n"
        ),
        "src/cpu1_main.zig": (
            "// SPDX-License-Identifier: MIT\n"
            ".max_steam_boiler_c = 150.0,\n"
            ".abs_max_boiler_c = 152.0,\n"
            ".dry_fire_rate_c_per_s = 2.4,\n"
        ),
        "parts/manifest.toml": "P112/GTIOC3B P300 P407 P601 1.6 s\n",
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

        bad_thermal = tmp / "bad_thermal"
        _make_clean_fixture(bad_thermal)
        (bad_thermal / "src/cpu1_main.zig").write_text(
            "// SPDX-License-Identifier: MIT\n.max_steam_boiler_c = 165.0,\n.abs_max_boiler_c = 175.0,\n.dry_fire_rate_c_per_s = 4.2,\n",
            encoding="utf-8",
        )
        errs_th = check_repo(bad_thermal)
        assert any("abs_max_boiler_c" in e for e in errs_th), "failed to catch unsafe thermal cutoff"

        bad_manifest = tmp / "bad_manifest"
        _make_clean_fixture(bad_manifest)
        (bad_manifest / "parts/manifest.toml").write_text("P112\n", encoding="utf-8")
        errs_man = check_repo(bad_manifest)
        assert any("manifest.toml" in e for e in errs_man), "failed to catch manifest parity drift"

        print("check_espresso_hygiene selftest: PASS (6/6 cases)")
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
