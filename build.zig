// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

const std = @import("std");
const linker_scripts = @import("src/board/linker_scripts.zig");

const FwModules = struct {
    ra8_hal: *std.Build.Module,
    ra8_regs: *std.Build.Module,
    ra8_mpu: *std.Build.Module,
    ra8_target_model: *std.Build.Module,
    fw_rpc: *std.Build.Module,
    fw_core: *std.Build.Module,
    fw_arch_armv8m: *std.Build.Module,
    fw_drv_ext: *std.Build.Module,
    fw_wdt_supervisor: *std.Build.Module,
    ra8_c6proto: *std.Build.Module,
    fw_c6link: *std.Build.Module,
    ra8_ble_host: *std.Build.Module,
    ra8_tcpip: *std.Build.Module,
    fw_ota: *std.Build.Module,
    ra8_dfu: *std.Build.Module,
};

fn resolveFwModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) FwModules {
    const fw_dep = b.dependency("ra8_firmware", .{
        .target = target,
        .optimize = optimize,
        .off_target = (target.result.os.tag != .freestanding),
    });
    const tm_dep = b.dependency("ra8_target_model", .{
        .target = target,
        .optimize = optimize,
    });
    const rpc_dep = b.dependency("fw_rpc", .{
        .target = target,
        .optimize = optimize,
    });
    return .{
        .ra8_hal = fw_dep.module("ra8_hal"),
        .ra8_regs = fw_dep.module("ra8_regs"),
        .ra8_mpu = fw_dep.module("ra8_mpu"),
        .ra8_target_model = tm_dep.module("ra8_target_model"),
        .fw_rpc = rpc_dep.module("fw_rpc"),
        .fw_core = fw_dep.module("fw_core"),
        .fw_arch_armv8m = fw_dep.module("fw_arch_armv8m"),
        .fw_drv_ext = fw_dep.module("fw_drv_ext"),
        .fw_wdt_supervisor = fw_dep.module("fw_wdt_supervisor"),
        .ra8_c6proto = fw_dep.module("ra8_c6proto"),
        .fw_c6link = fw_dep.module("fw_c6link"),
        .ra8_ble_host = fw_dep.module("ra8_ble_host"),
        .ra8_tcpip = fw_dep.module("ra8_tcpip"),
        .fw_ota = fw_dep.module("fw_ota"),
        .ra8_dfu = fw_dep.module("ra8_dfu"),
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Optional emulator integration flag.
    const with_emu = b.option(bool, "with-emu", "Enable ra8-emulator integration targets") orelse false;
    const ota_pubkey_hex = b.option(
        []const u8,
        "ota-pubkey",
        "64-char hex Ed25519 verifying key for OTA images (omit for unprovisioned fail-closed builds)",
    );
    if (ota_pubkey_hex) |hex| {
        if (hex.len != 64) {
            std.debug.panic("invalid -Dota-pubkey: expected 64 hex characters (32 bytes), got {d}", .{hex.len});
        }
        for (hex) |ch| {
            if (!std.ascii.isHex(ch)) {
                std.debug.panic("invalid -Dota-pubkey: non-hex character '{c}'", .{ch});
            }
        }
    }
    const build_options = b.addOptions();
    build_options.addOption(?[]const u8, "ota_pubkey_hex", ota_pubkey_hex);
    const build_options_mod = build_options.createModule();

    const fw_host = resolveFwModules(b, target, optimize);

    const test_step = b.step("test", "Run host unit and E2E tests for ra8-espresso-controller");

    const ipc_contract_mod = b.addModule("ipc_contract", .{
        .root_source_file = b.path("src/ipc/contract.zig"),
        .target = target,
        .optimize = optimize,
    });
    const board_mod = b.addModule("board", .{
        .root_source_file = b.path("src/board/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ra8_target_model", .module = fw_host.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_host.ra8_hal },
        },
    });
    const plant_mod = b.addModule("plant", .{
        .root_source_file = b.path("emu/plant/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const m33_mod = b.addModule("m33", .{
        .root_source_file = b.path("src/board/m33/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ipc_contract", .module = ipc_contract_mod },
            .{ .name = "board", .module = board_mod },
            .{ .name = "ra8_target_model", .module = fw_host.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_host.ra8_hal },
            .{ .name = "ra8_mpu", .module = fw_host.ra8_mpu },
            .{ .name = "fw_arch_armv8m", .module = fw_host.fw_arch_armv8m },
            .{ .name = "fw_drv_ext", .module = fw_host.fw_drv_ext },
            .{ .name = "fw_wdt_supervisor", .module = fw_host.fw_wdt_supervisor },
            .{ .name = "fw_core", .module = fw_host.fw_core },
        },
    });
    const ui_mod = b.addModule("ui", .{
        .root_source_file = b.path("src/apps/ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ipc_contract", .module = ipc_contract_mod },
        },
    });

    const ipc_contract_tests = b.addTest(.{ .root_module = ipc_contract_mod });
    const board_tests = b.addTest(.{ .root_module = board_mod });
    const plant_tests = b.addTest(.{ .root_module = plant_mod });
    const m33_tests = b.addTest(.{ .root_module = m33_mod });
    const ui_tests = b.addTest(.{ .root_module = ui_mod });
    test_step.dependOn(&b.addRunArtifact(ipc_contract_tests).step);
    test_step.dependOn(&b.addRunArtifact(board_tests).step);
    test_step.dependOn(&b.addRunArtifact(plant_tests).step);
    test_step.dependOn(&b.addRunArtifact(m33_tests).step);
    test_step.dependOn(&b.addRunArtifact(ui_tests).step);

    // Standalone virtual hardware plant & IC models (zero ra8-emulator dependency).
    const parts_core_mod = b.addModule("parts_core", .{
        .root_source_file = b.path("parts/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "plant", .module = plant_mod },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = parts_core_mod })).step);

    const ble_mod = b.addModule("ble", .{
        .root_source_file = b.path("src/ble/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ra8_ble_host", .module = fw_host.ra8_ble_host },
        },
    });
    const ble_tests = b.addTest(.{ .root_module = ble_mod });
    test_step.dependOn(&b.addRunArtifact(ble_tests).step);

    const ble_e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/ble_bbw_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ble", .module = ble_mod },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ble_e2e_mod })).step);

    const net_mod = b.addModule("net", .{
        .root_source_file = b.path("src/net/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ipc_contract", .module = ipc_contract_mod },
            .{ .name = "board", .module = board_mod },
            .{ .name = "ra8_c6proto", .module = fw_host.ra8_c6proto },
            .{ .name = "fw_c6link", .module = fw_host.fw_c6link },
            .{ .name = "ra8_tcpip", .module = fw_host.ra8_tcpip },
            .{ .name = "fw_ota", .module = fw_host.fw_ota },
            .{ .name = "ra8_dfu", .module = fw_host.ra8_dfu },
            .{ .name = "ra8_hal", .module = fw_host.ra8_hal },
            .{ .name = "fw_rpc", .module = fw_host.fw_rpc },
        },
    });
    const net_tests = b.addTest(.{ .root_module = net_mod });
    test_step.dependOn(&b.addRunArtifact(net_tests).step);

    const net_e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/net_ota_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "board", .module = board_mod },
            .{ .name = "net", .module = net_mod },
            .{ .name = "ra8_c6proto", .module = fw_host.ra8_c6proto },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = net_e2e_mod })).step);

    const m33_e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/m33_safety_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "m33", .module = m33_mod },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m33_e2e_mod })).step);

    const plant_e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/plant_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "board", .module = board_mod },
            .{ .name = "plant", .module = plant_mod },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = plant_e2e_mod })).step);

    const ui_e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/ui_dashboard_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "board", .module = board_mod },
            .{ .name = "plant", .module = plant_mod },
            .{ .name = "ui", .module = ui_mod },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui_e2e_mod })).step);

    const hw_parity_mod = b.createModule(.{
        .root_source_file = b.path("tests/hw_parity_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "board", .module = board_mod },
            .{ .name = "m33", .module = m33_mod },
            .{ .name = "ra8_target_model", .module = fw_host.ra8_target_model },
            .{ .name = "fw_drv_ext", .module = fw_host.fw_drv_ext },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = hw_parity_mod })).step);

    const cpu0_host_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "board", .module = board_mod },
            .{ .name = "ui", .module = ui_mod },
            .{ .name = "ble", .module = ble_mod },
            .{ .name = "net", .module = net_mod },
            .{ .name = "ra8_target_model", .module = fw_host.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_host.ra8_hal },
            .{ .name = "ra8_mpu", .module = fw_host.ra8_mpu },
            .{ .name = "fw_arch_armv8m", .module = fw_host.fw_arch_armv8m },
            .{ .name = "fw_drv_ext", .module = fw_host.fw_drv_ext },
            .{ .name = "fw_wdt_supervisor", .module = fw_host.fw_wdt_supervisor },
            .{ .name = "ra8_c6proto", .module = fw_host.ra8_c6proto },
            .{ .name = "fw_c6link", .module = fw_host.fw_c6link },
            .{ .name = "ra8_ble_host", .module = fw_host.ra8_ble_host },
            .{ .name = "ra8_tcpip", .module = fw_host.ra8_tcpip },
            .{ .name = "fw_ota", .module = fw_host.fw_ota },
            .{ .name = "ra8_dfu", .module = fw_host.ra8_dfu },
            .{ .name = "fw_core", .module = fw_host.fw_core },
        },
    });
    const cpu1_host_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "board", .module = board_mod },
            .{ .name = "m33", .module = m33_mod },
            .{ .name = "ra8_target_model", .module = fw_host.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_host.ra8_hal },
            .{ .name = "ra8_mpu", .module = fw_host.ra8_mpu },
            .{ .name = "fw_arch_armv8m", .module = fw_host.fw_arch_armv8m },
            .{ .name = "fw_drv_ext", .module = fw_host.fw_drv_ext },
            .{ .name = "fw_wdt_supervisor", .module = fw_host.fw_wdt_supervisor },
            .{ .name = "fw_core", .module = fw_host.fw_core },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cpu0_host_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cpu1_host_mod })).step);

    // Freestanding RA8D2 dual-core targets (Cortex-M85 CPU0 + Cortex-M33 CPU1, ZERO SDRAM).
    const cpu0_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },
    });
    const cpu1_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
    });

    const fw_cpu0 = resolveFwModules(b, cpu0_target, .ReleaseSmall);
    const fw_cpu1 = resolveFwModules(b, cpu1_target, .ReleaseSmall);

    const ipc_contract_fs_m85 = b.createModule(.{
        .root_source_file = b.path("src/ipc/contract.zig"),
        .target = cpu0_target,
        .optimize = .ReleaseSmall,
    });
    const board_fs_m85 = b.createModule(.{
        .root_source_file = b.path("src/board/root.zig"),
        .target = cpu0_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "ra8_target_model", .module = fw_cpu0.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_cpu0.ra8_hal },
        },
    });
    const ui_fs_m85 = b.createModule(.{
        .root_source_file = b.path("src/apps/ui/root.zig"),
        .target = cpu0_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "ipc_contract", .module = ipc_contract_fs_m85 },
        },
    });
    const net_fs_m85 = b.createModule(.{
        .root_source_file = b.path("src/net/root.zig"),
        .target = cpu0_target,
        .optimize = .ReleaseSmall,
        .unwind_tables = .none,
        .imports = &.{
            .{ .name = "ipc_contract", .module = ipc_contract_fs_m85 },
            .{ .name = "board", .module = board_fs_m85 },
            .{ .name = "ra8_c6proto", .module = fw_cpu0.ra8_c6proto },
            .{ .name = "fw_c6link", .module = fw_cpu0.fw_c6link },
            .{ .name = "ra8_tcpip", .module = fw_cpu0.ra8_tcpip },
            .{ .name = "fw_ota", .module = fw_cpu0.fw_ota },
            .{ .name = "ra8_dfu", .module = fw_cpu0.ra8_dfu },
            .{ .name = "ra8_hal", .module = fw_cpu0.ra8_hal },
            .{ .name = "fw_rpc", .module = fw_cpu0.fw_rpc },
        },
    });
    const ble_fs_m85 = b.createModule(.{
        .root_source_file = b.path("src/ble/root.zig"),
        .target = cpu0_target,
        .optimize = .ReleaseSmall,
        .unwind_tables = .none,
        .imports = &.{
            .{ .name = "ra8_ble_host", .module = fw_cpu0.ra8_ble_host },
        },
    });
    const ipc_contract_fs_m33 = b.createModule(.{
        .root_source_file = b.path("src/ipc/contract.zig"),
        .target = cpu1_target,
        .optimize = .ReleaseSmall,
    });
    const board_fs_m33 = b.createModule(.{
        .root_source_file = b.path("src/board/root.zig"),
        .target = cpu1_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "ra8_target_model", .module = fw_cpu1.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_cpu1.ra8_hal },
        },
    });
    const m33_fs_m33 = b.createModule(.{
        .root_source_file = b.path("src/board/m33/root.zig"),
        .target = cpu1_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "ipc_contract", .module = ipc_contract_fs_m33 },
            .{ .name = "board", .module = board_fs_m33 },
            .{ .name = "ra8_target_model", .module = fw_cpu1.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_cpu1.ra8_hal },
            .{ .name = "ra8_mpu", .module = fw_cpu1.ra8_mpu },
            .{ .name = "fw_arch_armv8m", .module = fw_cpu1.fw_arch_armv8m },
            .{ .name = "fw_drv_ext", .module = fw_cpu1.fw_drv_ext },
            .{ .name = "fw_wdt_supervisor", .module = fw_cpu1.fw_wdt_supervisor },
            .{ .name = "fw_core", .module = fw_cpu1.fw_core },
        },
    });

    const cpu0_m85_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = cpu0_target,
        .optimize = .ReleaseSmall,
        .unwind_tables = .none,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "board", .module = board_fs_m85 },
            .{ .name = "ui", .module = ui_fs_m85 },
            .{ .name = "ble", .module = ble_fs_m85 },
            .{ .name = "net", .module = net_fs_m85 },
            .{ .name = "ra8_target_model", .module = fw_cpu0.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_cpu0.ra8_hal },
            .{ .name = "ra8_mpu", .module = fw_cpu0.ra8_mpu },
            .{ .name = "fw_arch_armv8m", .module = fw_cpu0.fw_arch_armv8m },
            .{ .name = "fw_drv_ext", .module = fw_cpu0.fw_drv_ext },
            .{ .name = "fw_wdt_supervisor", .module = fw_cpu0.fw_wdt_supervisor },
            .{ .name = "ra8_c6proto", .module = fw_cpu0.ra8_c6proto },
            .{ .name = "fw_c6link", .module = fw_cpu0.fw_c6link },
            .{ .name = "ra8_ble_host", .module = fw_cpu0.ra8_ble_host },
            .{ .name = "ra8_tcpip", .module = fw_cpu0.ra8_tcpip },
            .{ .name = "fw_ota", .module = fw_cpu0.fw_ota },
            .{ .name = "ra8_dfu", .module = fw_cpu0.ra8_dfu },
            .{ .name = "fw_core", .module = fw_cpu0.fw_core },
        },
    });
    const cpu1_m33_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = cpu1_target,
        .optimize = .ReleaseSmall,
        .unwind_tables = .none,
        .imports = &.{
            .{ .name = "board", .module = board_fs_m33 },
            .{ .name = "m33", .module = m33_fs_m33 },
            .{ .name = "ra8_target_model", .module = fw_cpu1.ra8_target_model },
            .{ .name = "ra8_hal", .module = fw_cpu1.ra8_hal },
            .{ .name = "ra8_mpu", .module = fw_cpu1.ra8_mpu },
            .{ .name = "fw_arch_armv8m", .module = fw_cpu1.fw_arch_armv8m },
            .{ .name = "fw_drv_ext", .module = fw_cpu1.fw_drv_ext },
            .{ .name = "fw_wdt_supervisor", .module = fw_cpu1.fw_wdt_supervisor },
            .{ .name = "fw_core", .module = fw_cpu1.fw_core },
        },
    });

    const ld_files = b.addWriteFiles();
    const cpu0_ld = ld_files.add("ra8d2_cpu0_m85.ld", linker_scripts.ra8d2_cpu0_m85_ld);
    const cpu1_ld = ld_files.add("ra8d2_cpu1_m33.ld", linker_scripts.ra8d2_cpu1_m33_ld);

    const cpu0_elf = b.addExecutable(.{
        .name = "ra8_espresso_cpu0_m85.elf",
        .root_module = cpu0_m85_mod,
    });
    cpu0_elf.entry = .{ .symbol_name = "_start" };
    cpu0_elf.setLinkerScript(cpu0_ld);
    cpu0_elf.link_gc_sections = true;
    cpu0_elf.link_function_sections = true;
    cpu0_elf.link_data_sections = true;

    const cpu1_elf = b.addExecutable(.{
        .name = "ra8_espresso_cpu1_m33.elf",
        .root_module = cpu1_m33_mod,
    });
    cpu1_elf.entry = .{ .symbol_name = "_start" };
    cpu1_elf.setLinkerScript(cpu1_ld);
    cpu1_elf.link_gc_sections = true;
    cpu1_elf.link_function_sections = true;
    cpu1_elf.link_data_sections = true;

    const fs_step = b.step("freestanding", "Build freestanding RA8D2 Cortex-M85 (cpu0 with BLE+Net) and Cortex-M33 (cpu1) ELFs");
    fs_step.dependOn(&b.addInstallArtifact(cpu0_elf, .{}).step);
    fs_step.dependOn(&b.addInstallArtifact(cpu1_elf, .{}).step);

    // Optional ra8-emulator CustomPart, 7-scenario SIL fault gate, and `--web` preview.
    if (with_emu) {
        const emu_optimize = optimize;
        const ra8_dep = b.lazyDependency("ra8_emulator", .{
            .target = target,
            .optimize = emu_optimize,
        });
        if (ra8_dep) |dep| {
            const ra8_mod = dep.module("ra8");
            const plant_emu_mod = b.createModule(.{
                .root_source_file = b.path("emu/plant/root.zig"),
                .target = target,
                .optimize = emu_optimize,
            });
            const m33_emu_mod = b.createModule(.{
                .root_source_file = b.path("src/board/m33/root.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{
                    .{ .name = "ipc_contract", .module = ipc_contract_mod },
                    .{ .name = "board", .module = board_mod },
                    .{ .name = "ra8_target_model", .module = fw_host.ra8_target_model },
                    .{ .name = "ra8_hal", .module = fw_host.ra8_hal },
                    .{ .name = "ra8_mpu", .module = fw_host.ra8_mpu },
                    .{ .name = "fw_arch_armv8m", .module = fw_host.fw_arch_armv8m },
                    .{ .name = "fw_drv_ext", .module = fw_host.fw_drv_ext },
                    .{ .name = "fw_wdt_supervisor", .module = fw_host.fw_wdt_supervisor },
                    .{ .name = "fw_core", .module = fw_host.fw_core },
                },
            });
            const parts_mod = b.addModule("parts", .{
                .root_source_file = b.path("parts/board.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{
                    .{ .name = "ra8", .module = ra8_mod },
                    .{ .name = "plant", .module = plant_emu_mod },
                },
            });
            const emu_root_mod = b.createModule(.{
                .root_source_file = b.path("emu/root.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{
                    .{ .name = "ra8", .module = ra8_mod },
                    .{ .name = "parts", .module = parts_mod },
                    .{ .name = "m33", .module = m33_emu_mod },
                },
            });
            const web_mod = b.createModule(.{
                .root_source_file = b.path("emu/web_main.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{
                    .{ .name = "ra8", .module = ra8_mod },
                    .{ .name = "parts", .module = parts_mod },
                },
            });

            const test_emu = b.step("test-emu", "Run ra8-espresso-controller CustomPart + 7-scenario SIL fault-injection gate on compiled RA8D2 ELFs");
            const run_parts_tests = b.addRunArtifact(b.addTest(.{ .root_module = parts_mod }));
            const run_emu_tests = b.addRunArtifact(b.addTest(.{ .root_module = emu_root_mod }));
            run_emu_tests.step.dependOn(fs_step);
            test_emu.dependOn(&run_parts_tests.step);
            test_emu.dependOn(&run_emu_tests.step);

            const web_exe = b.addExecutable(.{
                .name = "ra8-espresso-controller-web",
                .root_module = web_mod,
            });
            b.installArtifact(web_exe);

            const web_step = b.step("web", "Serve live 1024x600 ER-TFT070-6 ra8-espresso-controller --web preview");
            const run_web = b.addRunArtifact(web_exe);
            run_web.addArg("--web");
            run_web.step.dependOn(fs_step);
            web_step.dependOn(&run_web.step);

            const mcp_step = b.step("mcp", "Run ra8-espresso-controller MCP server (stdio)");
            const run_mcp = b.addRunArtifact(web_exe);
            run_mcp.step.dependOn(fs_step);
            mcp_step.dependOn(&run_mcp.step);

            const mcp_http_step = b.step("mcp-http", "Run ra8-espresso-controller MCP HTTP server (--mcp-http)");
            const run_mcp_http = b.addRunArtifact(web_exe);
            run_mcp_http.addArg("--mcp-http");
            run_mcp_http.step.dependOn(fs_step);
            mcp_http_step.dependOn(&run_mcp_http.step);
        }
    } else {
        _ = b.addModule("parts", .{
            .root_source_file = b.path("parts/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "plant", .module = plant_mod },
            },
        });
    }

    const fmt_check = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("verify.zon"),
            b.path("src"),
            b.path("parts"),
            b.path("emu"),
            b.path("tests"),
        },
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "Check Zig formatting");
    fmt_step.dependOn(&fmt_check.step);
}
