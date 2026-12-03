"""Draw where the 8 vCPUs went during the static + Guaranteed run (numbers read off flamegraph-static-20261203.svg)."""
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager as fm

for f in fm.findSystemFonts():
    if "NotoSansCJK-Regular" in f:
        fm.fontManager.addfont(f)
plt.rcParams["font.family"] = "Noto Sans CJK JP"

# % of all samples (8 vCPUs x 30 s)
parts = [
    ("JIT 矩陣運算", 34.49, "#0e6f7c"),
    ("其他推論計算", 14.90, "#5fa8b3"),
    ("OMP 空轉等待", 11.45, "#c4621a"),
    ("yield\n忙等", 6.85, "#e39a5f"),
    ("排程器\nPython", 6.95, "#8a96a8"),
    ("其他程序", 1.23, "#c9ced6"),
    ("閒置", 24.13, "#eceae3"),
]
fig, ax = plt.subplots(figsize=(12, 2.9), dpi=180)
left = 0.0
for name, pct, color in parts:
    cpus = pct / 100 * 8
    ax.barh(0, cpus, left=left, color=color, edgecolor="white", height=0.55)
    if cpus > 0.45:
        ax.text(left + cpus / 2, 0, f"{name}\n{cpus:.2f}", ha="center", va="center", fontsize=9.5,
                color="white" if color in ("#0e6f7c", "#c4621a", "#5fa8b3", "#8a96a8") else "#18232f")
    left += cpus
ax.axvline(6, color="#18232f", lw=2, ls="--")
ax.text(6.08, -0.2, "← CPU limit = 6", fontsize=10, color="#18232f")
ax.set_xlim(0, 8)
ax.set_yticks([])
ax.set_xlabel("vCPU 顆數（m7a.2xlarge 共 8 顆）")
ax.set_title("static + Guaranteed、c=8 負載下，8 顆 vCPU 的時間花在哪（perf record 30 秒、23,760 個樣本）", fontsize=11)
for s in ("top", "right", "left"):
    ax.spines[s].set_visible(False)
fig.tight_layout()
fig.savefig("docs/labs/img/aws/26-cpu-breakdown-static.png")
