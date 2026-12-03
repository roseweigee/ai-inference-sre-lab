"""Why OpenMP spin-waiting shows up as throttling: a schematic timeline plus the measured quota split.
Numbers in the lower panel come from the static + Guaranteed profile (docs/labs/AMD-EPYC-CPU-TUNING.zh-TW.md §5.2)."""
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager as fm
from matplotlib.patches import Patch

for f in fm.findSystemFonts():
    if "NotoSansCJK-Regular" in f:
        fm.fontManager.addfont(f)
plt.rcParams["font.family"] = "Noto Sans CJK JP"

TEAL, ORANGE, GREY, INK, LIGHT, RED = "#0e6f7c", "#c4621a", "#8a96a8", "#18232f", "#eceae3", "#b3261e"
fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(12, 7.2), dpi=180, gridspec_kw={"height_ratios": [1.35, 1]})

# ---- panel 1: schematic, two parallel regions on 3 of the 5 OpenMP threads ----
work = [[6, 3], [4.5, 4], [3, 2.5]]          # ms of work per thread in region 1 and region 2
gap = 1.5                                    # the main thread's serial part between regions (Python, scheduler)
rows = []
y = 0
for label, sleep in (("KMP_BLOCKTIME=5（vLLM 預設）", False), ("KMP_BLOCKTIME=0", True)):
    for t, (w1, w2) in enumerate(work):
        yy = y + t
        r1_end, r2_start = 6, 6 + gap + (0.4 if sleep else 0)
        ax1.barh(yy, w1, left=0, color=TEAL, height=0.6)
        idle = r2_start - w1
        if sleep:
            ax1.barh(yy, idle - 0.4, left=w1, color=LIGHT, height=0.6, edgecolor="#c9ced6", hatch="..")
            ax1.barh(yy, 0.4, left=r2_start - 0.4, color=INK, height=0.6)       # wake-up
        else:
            ax1.barh(yy, idle, left=w1, color=ORANGE, height=0.6)
        ax1.barh(yy, w2, left=r2_start, color=TEAL, height=0.6)
        ax1.text(-0.2, yy, f"執行緒 {t + 1}", ha="right", va="center", fontsize=9)
    ax1.text(-3.2, y + 1, label, ha="right", va="center", fontsize=10, fontweight="bold")
    y += 4
ax1.axvline(6, color=INK, lw=1, ls=":")
ax1.text(6.05, 7.35, "barrier：等最慢的執行緒；之後主執行緒還有一段序列工作", fontsize=9, color=INK)
ax1.set_xlim(-8.5, 12.5)
ax1.set_ylim(7.8, -0.8)
ax1.set_yticks([])
ax1.set_xticks(range(0, 13, 2))
ax1.set_xlabel("時間（ms，示意）")
ax1.spines["bottom"].set_bounds(0, 12)
for s in ("top", "right", "left"):
    ax1.spines[s].set_visible(False)
ax1.legend(handles=[Patch(color=TEAL, label="計算"), Patch(color=ORANGE, label="空轉（算 CPU、扣配額）"),
                    Patch(facecolor=LIGHT, edgecolor="#c9ced6", hatch="..", label="睡覺（不扣配額）"),
                    Patch(color=INK, label="喚醒成本")], loc="lower right", fontsize=9, ncol=4, frameon=False,
           bbox_to_anchor=(1.0, -0.42))
ax1.set_title("① 做完的執行緒在等什麼：空轉還是睡覺（示意圖，不是量測）", fontsize=11, loc="left")

# ---- panel 2: measured split of the 600 ms quota per 100 ms period ----
parts = [("JIT 矩陣運算", 276, TEAL), ("其他推論計算", 119, "#5fa8b3"), ("OMP 空轉", 92, ORANGE),
         ("yield 忙等", 55, "#e39a5f"), ("排程器 Python", 56, GREY)]
left = 0
for name, ms, color in parts:
    ax2.barh(0, ms, left=left, color=color, edgecolor="white", height=0.5)
    ax2.text(left + ms / 2, 0, f"{name}\n{ms} ms", ha="center", va="center", fontsize=9,
             color="white" if color in (TEAL, ORANGE, GREY, "#5fa8b3") else INK)
    left += ms
ax2.axvline(600, color=RED, lw=2.5)
ax2.text(603, -0.42, "配額 600 ms\n（6 顆 × 100 ms）", fontsize=9, color=RED, va="top")
ax2.annotate("", xy=(395, 0.42), xytext=(598, 0.42), arrowprops=dict(arrowstyle="<->", color=ORANGE, lw=1.5))
ax2.text(496, 0.5, "約 24% 在「等」= 147 ms", ha="center", va="top", fontsize=9.5, color=ORANGE)
ax2.set_xlim(0, 700)
ax2.set_ylim(0.95, -0.6)
ax2.set_yticks([])
ax2.set_xlabel("每個 100 ms CFS 週期裡，pod 用掉的 CPU 時間（ms，§5.2 實測 5.97 顆 ≈ 597 ms）")
for s in ("top", "right", "left"):
    ax2.spines[s].set_visible(False)
ax2.set_title("② 實測：配額幾乎每個週期都被用滿，其中四分之一不是在計算", fontsize=11, loc="left")

fig.tight_layout(h_pad=2.5)
fig.savefig("docs/labs/img/aws/27-spin-vs-quota.png")
