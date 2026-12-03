"""PostgreSQL pgbench -S on the m7a agent: Burstable (shared cores 0-7) vs Guaranteed (exclusive 1-4), quota 4 CPUs."""
import csv
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager as fm

for f in fm.findSystemFonts():
    if "NotoSansCJK-Regular" in f:
        fm.fontManager.addfont(f)
plt.rcParams["font.family"] = "Noto Sans CJK JP"

rows = list(csv.DictReader(open("bench/results/pgbench.csv")))
series = {}
for r in rows:
    series.setdefault(r["config"], []).append(r)
style = {"burstable": ("Burstable：共享 8 顆核（0-7）", "#c4621a", "o"),
         "guaranteed": ("Guaranteed：獨佔 4 顆核（1-4）", "#0e6f7c", "s")}

fig, axes = plt.subplots(1, 3, figsize=(14, 4.3), dpi=180)
for cfg, rs in series.items():
    name, color, marker = style[cfg]
    c = [int(r["clients"]) for r in rs]
    axes[0].plot(c, [float(r["tps"]) / 1000 for r in rs], marker=marker, color=color, label=name)
    axes[1].plot(c, [float(r["latency_avg_ms"]) for r in rs], marker=marker, color=color, label=name)
    axes[2].plot(c, [float(r["throttled_share"]) * 100 for r in rs], marker=marker, color=color, label=name)
titles = ["吞吐量（千筆交易/秒）", "平均延遲（ms，越低越好）", "throttling（被暫停的週期 %）"]
for ax, t in zip(axes, titles):
    ax.set_xscale("log", base=2)
    ax.set_xticks([1, 2, 4, 8, 16, 32])
    ax.set_xticklabels(["1", "2", "4", "8", "16", "32"])
    ax.set_xlabel("pgbench clients（並行連線數）")
    ax.set_title(t, fontsize=11)
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)
axes[0].annotate("+10.2%", xy=(32, 98.7), xytext=(13, 97), fontsize=11, color="#0e6f7c",
                 arrowprops=dict(arrowstyle="->", color="#0e6f7c"))
axes[2].text(1, 60, "32 clients 時兩邊都用滿\n4 顆配額（4.0 顆 CPU）", color="#18232f", fontsize=9)
axes[0].legend(fontsize=9, frameon=False, loc="upper left")
fig.suptitle("PostgreSQL 在 EPYC 9R14 上：連線數超過配額後，獨佔核用同樣的 CPU 多做 10% 的工作", fontsize=12)
fig.tight_layout()
fig.savefig("docs/labs/img/aws/29-pgbench-burstable-vs-guaranteed.png")
