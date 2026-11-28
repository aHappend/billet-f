# BILLET-R1 (Branch-R (v3.0))

[English](README.md) · [简体中文](README.zh-CN.md) · [Family Home](../../README.md) · [**Full Engineering Report (`REPORT.pdf`)**](REPORT.pdf)

## Overview

Hardware RaBitQ quantized vector inner-product & Top-K RAG retrieval DSP engine · Popcount bitplane dot-product & distance scorer.

This directory contains the **Vulcan 3.0 full-shell silicon release** of `BILLET-R1`, verified end-to-end through cycle-accurate simulation, negative-control mutation testing, matched `AMD EPYC 7662` CPU and `NVIDIA Tesla V100` GPU benchmarking, 4-corner full-shell Quartus Prime 17.1 static timing closure on Intel Arria 10 GX (`10AX115N3F40E2SG`), and physical PCIe Gen3x8 + DDR4-2133 hardware-in-the-loop (`board_hil`) execution.

## Physical Silicon Signoff Summary

| Metric | Verified Full-Shell Result |
| :--- | :--- |
| **Target FPGA Device** | Intel Arria 10 GX `10AX115N3F40E2SG` |
| **Platform Integration Scope** | Full PCIe Gen3x8 + DDR4-2133 Platform Shell (All 95 Active Clocks Closed) |
| **Core Clock STA (`100 MHz` Target)** | **`121.65 MHz`** (`WNS +1.780 ns`, `WHS +0.011 ns`) |
| **PCIe / DDR4 Clock Closure** | PCIe `coreclkout`: **`264.97 MHz`** · DDR4 `usr_clk`: **`300.12 MHz`** |
| **Whole-Shell Resource Utilization** | `47,659 / 427,200 ( 11 % ) ALMs` · `4 / 1,518 ( < 1 % ) DSPs` · `212 / 2,713 ( 8 % ) M20K` |
| **Physical Board HIL (`PCIe Gen3x8 + DDR4`)** | **PASSED** (`rpd_sha256: 2813277625ad53bc…`, `3` deterministic runs) |

## Directory Contents

- [`REPORT.pdf`](REPORT.pdf) — Complete engineering report (architecture, RTL design, verification matrix, 4-corner STA, physical HIL, and matched CPU/GPU benchmarks)
- [`rtl/`](rtl/) — Synthesizable SystemVerilog RTL and timing constraints (`7` files)
- [`tests/`](tests/) — Verification testbenches, reference models, and matched CPU/GPU/HIL harnesses (`17` files)
- [`evidence/`](evidence/) — Public post-fit STA ([`quartus-sta-summary.json`](evidence/quartus-sta-summary.json)) and physical board HIL ([`board-hil-summary.json`](evidence/board-hil-summary.json)) receipts
