"""KMP_BLOCKTIME experiment (2026-12-03, static + Guaranteed 6, c=8, 400 requests each)."""
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager as fm

for f in fm.findSystemFonts():
    if "NotoSansCJK-Regular" in f:
        fm.fontManager.addfont(f)
plt.rcParams["font.family"] = "Noto Sans CJK JP"

labels = ["5 ms\n(vLLM 預設)", "1 ms", "0\n(做完就睡)"]
tps = [213.17, 210.33, 187.05]
thr = [36.5, 29.2, 0.0]
TEAL, ORANGE, INK = "#0e6f7c", "#c4621a", "#18232f"

fig, (a, b) = plt.subplots(1, 2, figsize=(11, 4.2), dpi=180)
bars = a.bar(labels, thr, color=ORANGE, width=0.55)
for r, v in zip(bars, thr):
    a.text(r.get_x() + r.get_width() / 2, v + 1, f"{v:.1f}%", ha="center", fontsize=11)
a.set_title("throttling（被暫停的 CFS 週期比例）", fontsize=11)
a.set_ylim(0, 45)
bars = b.bar(labels, tps, color=TEAL, width=0.55)
for r, v in zip(bars, tps):
    b.text(r.get_x() + r.get_width() / 2, v + 2, f"{v:.1f}", ha="center", fontsize=11)
b.set_title("吞吐量（tok/s，越高越好；縱軸從 150 起）", fontsize=11)
b.set_ylim(150, 225)
b.text(2, 165, "−12%", ha="center", color="white", fontsize=12, fontweight="bold")
for ax in (a, b):
    ax.set_xlabel("KMP_BLOCKTIME")
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)
fig.suptitle("throttling 降到 0，吞吐量反而少 12%：空轉在燒配額，但喚醒更貴", fontsize=12, color=INK)
fig.tight_layout()
fig.savefig("docs/labs/img/aws/28-blocktime-result.png")
