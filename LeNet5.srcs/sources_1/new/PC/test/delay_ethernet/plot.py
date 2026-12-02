import argparse
import csv
from collections import defaultdict
from pathlib import Path
from random import Random
from statistics import median, quantiles

import matplotlib.pyplot as plt

def main():
    parser = argparse.ArgumentParser(description="Plot a current DDR descriptor-ring CSV")
    parser.add_argument("input", type=Path, help="Result directory or delay.csv")
    parser.add_argument("--show", action="store_true", help="Open the interactive plot window")
    args = parser.parse_args()
    source = args.input / "delay.csv" if args.input.is_dir() else args.input
    data = defaultdict(lambda: [[], [], []])
    with source.open(
            newline="", encoding="utf-8-sig") as delay:
        reader = csv.DictReader(delay)
        required = {"image", "result", "expected", "rx_us", "pl_us", "pc_us",
                    "qmax", "qfull", "errmem", "retry", "desc", "hold_max_us", "axierr"}
        if not required.issubset(reader.fieldnames or ()):
            parser.error("CSV lacks current descriptor-ring statistics; do not reuse historical data")
        for row in reader:
            if int(row["axierr"]) or (row["expected"] and row["result"] != row["expected"]):
                parser.error("CSV contains failed frames; inspect the capture failure before plotting performance")
            for values, field in zip(data[row["image"]],
                                     ("rx_us", "pl_us", "pc_us")):
                values.append(float(row[field]) / 1000)

    if not data:
        parser.error("CSV contains no completed frames")

    plt.rcParams["font.sans-serif"] = ["Microsoft YaHei"]
    plt.rcParams["axes.unicode_minus"] = False
    fig, axes = plt.subplots(1, len(data), figsize=(13, 5), squeeze=False)
    rng = Random(0)
    for ax, (name, groups) in zip(axes[0], data.items()):
        pc = groups[2]
        p95 = quantiles(pc, n=100, method="inclusive")[94] if len(pc) > 1 else pc[0]
        print(f"{name}: n={len(pc)}, PC ms min={min(pc):.3f}, median={median(pc):.3f}, "
              f"p95={p95:.3f}, max={max(pc):.3f}")
        boxes = ax.boxplot(groups, patch_artist=True, showfliers=False,
                           medianprops={"color": "#273444"})
        for i, (values, box, color) in enumerate(zip(
                groups, boxes["boxes"], ("#347fba", "#db8a36", "#3b8e75")), 1):
            box.set_facecolor(color)
            box.set_alpha(0.3)
            ax.scatter([i + rng.uniform(-0.12, 0.12) for _ in values],
                       values, color=color, s=22, alpha=0.75, zorder=3)
        ax.set_title(f"{name} · n={len(groups[0])}")
        ax.set_xticks([1, 2, 3], ["PS 收帧 rx", "PL 处理 pl", "PC 总耗时 pc"])
        ax.set_ylabel("时间（ms）")
        ax.set_ylim(bottom=0)
        ax.set_axisbelow(True)
        ax.grid(axis="y", alpha=0.3)

    fig.suptitle("耗时箱线图与散点（各子图纵轴独立）")
    fig.tight_layout()
    target = source.with_suffix(".png")
    fig.savefig(target, dpi=180)
    print(f"Plot: {target.resolve()}")
    if args.show:
        plt.show()
    plt.close(fig)


if __name__ == "__main__":
    main()
