<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
    <img src="brand/logo.svg" width="420" alt="Vulcan">
  </picture>
  <h1>Billet-F · 可编程数字滤波与 RaBitQ 量化向量检索 DSP 芯片家族</h1>
  <p><strong>可综合 100 MHz+ 多抽头 FIR 数字滤波器与硬件 RaBitQ 量化向量内积检索引擎 · Intel Arria 10 GX 真机闭环验证</strong></p>
  <p>
    <img src="https://img.shields.io/badge/目标器件-Intel_Arria_10_GX_(10AX115N3F40E2SG)-0f766e?style=flat-square" alt="FPGA">
    <img src="https://img.shields.io/badge/全壳时序签核-四温度角_100_MHz%2B_闭合-0f766e?style=flat-square" alt="STA">
    <img src="https://img.shields.io/badge/物理板卡_HIL-PCIe_Gen3x8_%2B_DDR4-1d4ed8?style=flat-square" alt="HIL">
    <img src="https://img.shields.io/badge/异构对标-同口径_EPYC_CPU_与_V100_GPU-334155?style=flat-square" alt="Benchmarks">
    <img src="https://img.shields.io/badge/开源协议-MIT-64748b?style=flat-square" alt="License">
  </p>
  <p>
    <a href="https://github.com/aHappend/vulcan-showcase"><strong>Vulcan 总览</strong></a> · <a href="https://github.com/aHappend/anvil-q">Anvil-Q (LLM)</a> · <a href="https://github.com/aHappend/anvil-e">Anvil-E (编码器)</a> · <a href="https://github.com/aHappend/anvil-en">Anvil-EN (Gemma)</a> · <a href="https://github.com/aHappend/anvil-d">Anvil-D (MLA/MoE)</a> · <a href="https://github.com/aHappend/anvil-qn">Anvil-QN (Qwen3)</a> · <a href="https://github.com/aHappend/bellows-l">Bellows-L</a> · <a href="https://github.com/aHappend/bellows-n">Bellows-N</a> · <a href="https://github.com/aHappend/billet-f">Billet-F</a> · <a href="https://github.com/aHappend/billet-t">Billet-T</a> · <a href="https://github.com/aHappend/crucible-g">Crucible-G</a> · <a href="https://github.com/aHappend/furnace-x">Furnace-X</a> · <a href="https://github.com/aHappend/hammer-v">Hammer-V</a> · <a href="https://github.com/aHappend/rivet-a">Rivet-A</a> · <a href="https://github.com/aHappend/rivet-h">Rivet-H</a> · <a href="https://github.com/aHappend/swage-s">Swage-S</a> · <a href="https://github.com/aHappend/sable">SABLE</a> · <a href="README.md"><strong>English</strong></a>
  </p>
</div>

---

**Billet-F** 涵盖可编程多抽头时域数字滤波芯片（`BILLET-F1`）与面向 RAG 的硬件级 RaBitQ 位平面量化向量内积检索芯片（`BILLET-R1`），均已完成全壳四角静态时序签核与物理上板实测。

## Vulcan 3.0 全壳物理硅片签核总表

`chips/` 目录下的芯片均在 **完整 Intel Arria 10 GX PCIe Gen3x8 + DDR4-2133 平台外壳**（`10AX115N3F40E2SG`，Quartus Prime Standard `17.1.0`）内完成布局布线与四角静态时序闭合，并通过物理板卡真机上板逐字节验证（`board_hil`）及同口径 `AMD EPYC 7662` CPU 与 `NVIDIA Tesla V100` GPU 基准测试。

| 代际 | 芯片代号 | 微架构与工程验证范围 | 全壳四角静态时序（STA） | 含外壳整芯片资源占用 | 物理板卡上板（HIL） | 公开工程交付物 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Gen-1 (v3.0)** | [**BILLET-F1**](chips/billet-f1/README.zh-CN.md) | 可编程定点多抽头 FIR 数字滤波器 · 双体系数 SRAM、舍入饱和乘累加通路与 DDR4 流式桥接 | **`116.85 MHz`**（`WNS +1.442 ns`）<br><sub>PCIe `263.16` · DDR4 `298.78 MHz`</sub> | `42,341 ALMs (10 %)`<br><sub>`2 DSPs` · `203 M20K`</sub> | **实测通过**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/billet-f1/REPORT.pdf) · [RTL](chips/billet-f1/rtl/) · [凭证](chips/billet-f1/evidence/) |
| **Branch-R (v3.0)** | [**BILLET-R1**](chips/billet-r1/README.zh-CN.md) | 硬件级 RaBitQ 量化向量内积与 Top-K 检索增强（RAG）信号处理芯片 · 位平面并行 Popcount 内积与距离排序引擎 | **`121.65 MHz`**（`WNS +1.780 ns`）<br><sub>PCIe `264.97` · DDR4 `300.12 MHz`</sub> | `47,659 ALMs (11 %)`<br><sub>`4 DSPs` · `212 M20K`</sub> | **实测通过**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/billet-r1/REPORT.pdf) · [RTL](chips/billet-r1/rtl/) · [凭证](chips/billet-r1/evidence/) |

## 工程签核报告图文预览

### BILLET-F1 · Vulcan 3.0 工程签核报告图文预览（[`chips/billet-f1/REPORT.pdf`](chips/billet-f1/REPORT.pdf)）
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/billet-f1/REPORT.pdf"><img src="chips/billet-f1/report_preview/page-1.png" width="100%" alt="BILLET-F1 第 1 页"></a><br><sub><strong>第 1 页 · 芯片定位与微架构总览</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-f1/REPORT.pdf"><img src="chips/billet-f1/report_preview/page-2.png" width="100%" alt="BILLET-F1 第 2 页"></a><br><sub><strong>第 2 页 · 数据通路设计与验证矩阵</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-f1/REPORT.pdf"><img src="chips/billet-f1/report_preview/page-3.png" width="100%" alt="BILLET-F1 第 3 页"></a><br><sub><strong>第 3 页 · 全壳时序、上板实测与基准对比</strong></sub></td>
  </tr>
</table>

### BILLET-R1 · Vulcan 3.0 工程签核报告图文预览（[`chips/billet-r1/REPORT.pdf`](chips/billet-r1/REPORT.pdf)）
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/billet-r1/REPORT.pdf"><img src="chips/billet-r1/report_preview/page-1.png" width="100%" alt="BILLET-R1 第 1 页"></a><br><sub><strong>第 1 页 · 芯片定位与微架构总览</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-r1/REPORT.pdf"><img src="chips/billet-r1/report_preview/page-2.png" width="100%" alt="BILLET-R1 第 2 页"></a><br><sub><strong>第 2 页 · 数据通路设计与验证矩阵</strong></sub></td>
    <td align="center" width="33%"><a href="chips/billet-r1/REPORT.pdf"><img src="chips/billet-r1/report_preview/page-3.png" width="100%" alt="BILLET-R1 第 3 页"></a><br><sub><strong>第 3 页 · 全壳时序、上板实测与基准对比</strong></sub></td>
  </tr>
</table>

## 仓库目录结构

```text
billet-f/
├── README.md               # 正式英文技术文档
├── README.zh-CN.md         # 正式简体中文技术文档
├── brand/                  # 浅色/深色自适应矢量品牌标识
├── chips/
│   ├── billet-f1/             # BILLET-F1（RTL、测试、STA/HIL 凭证与工程报告）
│   ├── billet-r1/             # BILLET-R1（RTL、测试、STA/HIL 凭证与工程报告）
├── archive-v2/             # 3.0 之前历史探索版本归档
└── LICENSE                 # MIT 开源协议
```

---
<p align="center"><sub>作者：<strong>郭苏峰（Sufeng Guo）</strong> · <a href="https://github.com/aHappend/vulcan-showcase">Vulcan 硅片成果总览</a> · <a href="LICENSE">MIT 开源协议</a></sub></p>
