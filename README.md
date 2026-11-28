<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
    <img src="brand/logo.svg" width="420" alt="Vulcan">
  </picture>
  <h1>Billet-F · Programmable Digital Filtering & RaBitQ Vector Retrieval DSP</h1>
  <p><strong>Synthesizable 100 MHz+ Multi-Tap FIR Filtering & Hardware RaBitQ Quantized Vector Inner-Product · Arria 10 GX HIL</strong></p>
  <p>
    <img src="https://img.shields.io/badge/Target_FPGA-Intel_Arria_10_GX_(10AX115N3F40E2SG)-0f766e?style=flat-square" alt="FPGA">
    <img src="https://img.shields.io/badge/Full--Shell_STA-4--Corner_100_MHz%2B_Closed-0f766e?style=flat-square" alt="STA">
    <img src="https://img.shields.io/badge/Physical_Board_HIL-PCIe_Gen3x8_%2B_DDR4-1d4ed8?style=flat-square" alt="HIL">
    <img src="https://img.shields.io/badge/Benchmarks-Matched_EPYC_CPU_%26_V100_GPU-334155?style=flat-square" alt="Benchmarks">
    <img src="https://img.shields.io/badge/License-MIT-64748b?style=flat-square" alt="License">
  </p>
  <p>
    <a href="https://github.com/aHappend/vulcan-showcase"><strong>Vulcan Showcase</strong></a> · <a href="https://github.com/aHappend/anvil-q">Anvil-Q (LLM)</a> · <a href="https://github.com/aHappend/anvil-e">Anvil-E (Embed)</a> · <a href="https://github.com/aHappend/anvil-en">Anvil-EN (Gemma)</a> · <a href="https://github.com/aHappend/anvil-d">Anvil-D (MLA/MoE)</a> · <a href="https://github.com/aHappend/anvil-qn">Anvil-QN (Qwen3)</a> · <a href="https://github.com/aHappend/bellows-l">Bellows-L</a> · <a href="https://github.com/aHappend/bellows-n">Bellows-N</a> · <a href="https://github.com/aHappend/billet-f">Billet-F</a> · <a href="https://github.com/aHappend/billet-t">Billet-T</a> · <a href="https://github.com/aHappend/crucible-g">Crucible-G</a> · <a href="https://github.com/aHappend/furnace-x">Furnace-X</a> · <a href="https://github.com/aHappend/hammer-v">Hammer-V</a> · <a href="https://github.com/aHappend/rivet-a">Rivet-A</a> · <a href="https://github.com/aHappend/rivet-h">Rivet-H</a> · <a href="https://github.com/aHappend/swage-s">Swage-S</a> · <a href="https://github.com/aHappend/sable">SABLE</a> · <a href="README.zh-CN.md"><strong>简体中文</strong></a>
  </p>
</div>

---

**Billet-F** delivers time-domain digital filtering (`BILLET-F1`) and quantized bitplane inner-product vector retrieval (`BILLET-R1`) integrated inside the full PCIe Gen3x8 + DDR4-2133 Arria 10 GX platform shell.

## Vulcan 3.0 Full-Shell Silicon Signoff Matrix

All chips in `chips/` are synthesized, placed, routed, and timing-closed inside the **complete Intel Arria 10 GX PCIe Gen3x8 + DDR4-2133 platform shell** (`10AX115N3F40E2SG`, Quartus Prime Standard `17.1.0`) and executed bit-exact on physical board hardware (`board_hil`) alongside matched `AMD EPYC 7662` CPU and `NVIDIA Tesla V100` GPU baselines.

| Generation | Chip | Architecture & Verification Scope | Full-Shell 4-Corner STA | Whole-Shell Utilization (`10AX115`) | Physical Board HIL | Deliverables |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Gen-1 (v3.0)** | [**BILLET-F1**](chips/billet-f1/README.md) | Programmable fixed-point multi-tap FIR filter · Dual-bank coefficient SRAM, rounding/saturation MAC & DDR4 stream bridge | **`116.85 MHz`** (`WNS +1.442 ns`)<br><sub>PCIe `263.16` · DDR4 `298.78 MHz`</sub> | `42,341 ALMs (10 %)`<br><sub>`2 DSPs` · `203 M20K`</sub> | **PASSED**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/billet-f1/REPORT.pdf) · [RTL](chips/billet-f1/rtl/) · [Evidence](chips/billet-f1/evidence/) |
| **Branch-R (v3.0)** | [**BILLET-R1**](chips/billet-r1/README.md) | Hardware RaBitQ quantized vector inner-product & Top-K RAG retrieval DSP engine · Popcount bitplane dot-product & distance scorer | **`121.65 MHz`** (`WNS +1.780 ns`)<br><sub>PCIe `264.97` · DDR4 `300.12 MHz`</sub> | `47,659 ALMs (11 %)`<br><sub>`4 DSPs` · `212 M20K`</sub> | **PASSED**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/billet-r1/REPORT.pdf) · [RTL](chips/billet-r1/rtl/) · [Evidence](chips/billet-r1/evidence/) |

## Engineering Report Visual Preview

### BILLET-F1 · Vulcan 3.0 Engineering Report Preview ([`chips/billet-f1/REPORT.pdf`](chips/billet-f1/REPORT.pdf))
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/billet-f1/REPORT.pdf"><img src="chips/billet-f1/report_preview/page-1.png" width="100%" alt="BILLET-F1 Page 1"></a><br><sub><strong>Page 1 · Executive Summary &amp; Architecture</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-f1/REPORT.pdf"><img src="chips/billet-f1/report_preview/page-2.png" width="100%" alt="BILLET-F1 Page 2"></a><br><sub><strong>Page 2 · Microarchitecture &amp; Verification</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-f1/REPORT.pdf"><img src="chips/billet-f1/report_preview/page-3.png" width="100%" alt="BILLET-F1 Page 3"></a><br><sub><strong>Page 3 · Full-Shell STA, HIL &amp; Benchmarks</strong></sub></td>
  </tr>
</table>

### BILLET-R1 · Vulcan 3.0 Engineering Report Preview ([`chips/billet-r1/REPORT.pdf`](chips/billet-r1/REPORT.pdf))
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/billet-r1/REPORT.pdf"><img src="chips/billet-r1/report_preview/page-1.png" width="100%" alt="BILLET-R1 Page 1"></a><br><sub><strong>Page 1 · Executive Summary &amp; Architecture</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-r1/REPORT.pdf"><img src="chips/billet-r1/report_preview/page-2.png" width="100%" alt="BILLET-R1 Page 2"></a><br><sub><strong>Page 2 · Microarchitecture &amp; Verification</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-r1/REPORT.pdf"><img src="chips/billet-r1/report_preview/page-3.png" width="100%" alt="BILLET-R1 Page 3"></a><br><sub><strong>Page 3 · Full-Shell STA, HIL &amp; Benchmarks</strong></sub></td>
  </tr>
</table>

## Repository Structure

```text
billet-f/
├── README.md               # Formal English documentation
├── README.zh-CN.md         # Formal Simplified Chinese documentation
├── brand/                  # Light/dark vector identity assets
├── chips/
│   ├── billet-f1/             # BILLET-F1 (RTL, tests, STA/HIL receipts, REPORT.pdf)
│   ├── billet-r1/             # BILLET-R1 (RTL, tests, STA/HIL receipts, REPORT.pdf)
├── archive-v2/             # Pre-3.0 historical design snapshots
└── LICENSE                 # MIT License
```

---
<p align="center"><sub>Author: <strong>Sufeng Guo</strong> · <a href="https://github.com/aHappend/vulcan-showcase">Vulcan Silicon Showcase</a> · <a href="LICENSE">MIT License</a></sub></p>
