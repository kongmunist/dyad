#!/usr/bin/env python3
"""Plot local input timing by time of day without exporting individual events."""

import argparse
from bisect import bisect_left, bisect_right
from collections import defaultdict
from datetime import datetime, timedelta
import math
from pathlib import Path
import sqlite3
import sys
from statistics import mean, median, stdev

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'viewer'))
from archive_storage import connect_readonly


FIRST_HOUR = 8
WINDOW_MINUTES = 10
METRICS = {
    "double_click_interval": {
        "title": "Time between clicks in a double-click",
        "unit": "Milliseconds",
        "color": "#a35336",
    },
    "mouse_speed": {
        "title": "Mouse pointer speed while moving",
        "unit": "Pixels per second",
        "color": "#196f77",
    },
    "key_interval": {
        "title": "Time between key presses",
        "unit": "Milliseconds",
        "color": "#5851a7",
    },
}


def percentile(values, percent):
    ordered = sorted(values)
    index = (len(ordered) - 1) * percent
    low = math.floor(index)
    high = math.ceil(index)
    return ordered[low] + (ordered[high] - ordered[low]) * (index - low)


def bucket(epoch_ms):
    local = datetime.fromtimestamp(epoch_ms / 1000)
    # An activity day runs from 08:00 to 07:59, keeping after-midnight
    # observations with the preceding evening for day-to-day comparisons.
    day = (local - timedelta(hours=FIRST_HOUR)).date()
    return day, local.hour


def measurements(db, start_ms):
    data = {name: defaultdict(list) for name in METRICS}
    raw = {name: defaultdict(list) for name in METRICS}
    previous_move = {}
    previous_click = {}
    previous_key = {}
    rows = db.execute(
        """SELECT e.session_id,e.epoch_ms,e.source_ns,e.kind,e.is_repeat,
                  m.x,m.y,m.button,m.click_count
           FROM events e LEFT JOIN mouse_events m ON m.event_id=e.id
           WHERE e.epoch_ms >= ? AND e.kind IN (2,10,11)
           ORDER BY e.session_id,e.source_ns,e.id""",
        (start_ms,),
    )
    for session, epoch, source, kind, repeat, x, y, button, click_count in rows:
        if source is None:
            continue
        day_hour = bucket(epoch)
        if kind == 10:
            old = previous_move.get(session)
            if old is not None:
                seconds = (source - old[0]) / 1e9
                distance = math.hypot(x - old[1], y - old[2])
                if 0.01 <= seconds <= 0.2 and 0 < distance <= 2000:
                    speed = distance / seconds
                    data["mouse_speed"][day_hour].append(speed)
                    raw["mouse_speed"][day_hour[0]].append((epoch, speed))
            previous_move[session] = (source, x, y)
        elif kind == 11:
            key = (session, button)
            old = previous_click.get(key)
            if click_count == 2 and old is not None:
                milliseconds = (source - old[0]) / 1e6
                distance = math.hypot(x - old[1], y - old[2])
                if 50 <= milliseconds <= 1000 and distance <= 20:
                    data["double_click_interval"][day_hour].append(milliseconds)
                    raw["double_click_interval"][day_hour[0]].append((epoch, milliseconds))
            previous_click[key] = (source, x, y)
        elif not repeat:
            old = previous_key.get(session)
            if old is not None:
                milliseconds = (source - old) / 1e6
                if 40 <= milliseconds <= 2000:
                    data["key_interval"][day_hour].append(milliseconds)
                    raw["key_interval"][day_hour[0]].append((epoch, milliseconds))
            previous_key[session] = source
    return data, raw


def draw_raw(name, daily, first_date, last_date, output):
    """One plotted point per measurement, positioned by its event timestamp."""
    setting = METRICS[name]
    days = sorted(daily)
    fig, axes = plt.subplots(len(days), 1, figsize=(18, 2.05 * len(days) + 2.4),
                             dpi=160, sharex=True, sharey=True)
    fig.patch.set_facecolor("#f8f7f3")
    if len(days) == 1:
        axes = [axes]
    for ax, day in zip(axes, days):
        points = sorted(daily[day])
        start_seconds = datetime.combine(day, datetime.min.time()).timestamp() + FIRST_HOUR * 3600
        hours = [(epoch / 1000 - start_seconds) / 3600 for epoch, _ in points]
        values = [value for _, value in points]
        opacity = max(0.14, min(0.7, 1500 / len(points)))
        marker_size = 3 if len(points) < 1000 else 1.1
        ax.scatter(hours, values, s=marker_size, alpha=opacity,
                   color=setting["color"], linewidths=0, rasterized=True)
        # Keep every raw point. These narrow whiskers summarize local spread
        # without replacing timestamps with an hourly aggregate.
        centers, medians, low_errors, high_errors = [], [], [], []
        for center in range(1, 24):
            lo = bisect_left(hours, center - 0.5)
            hi = bisect_right(hours, center + 0.5)
            if hi - lo < 10:
                continue
            window = values[lo:hi]
            middle = median(window)
            centers.append(center)
            medians.append(middle)
            low_errors.append(middle - percentile(window, 0.25))
            high_errors.append(percentile(window, 0.75) - middle)
        if centers:
            ax.errorbar(centers, medians, yerr=[low_errors, high_errors],
                        fmt="o", color="#232d2a", ecolor="#232d2a",
                        capsize=2, markersize=2.5, linewidth=0.8, alpha=0.8,
                        zorder=4)
        ax.text(-0.015, 0.5, day.strftime("%b %-d") + f"\n{len(points):,} points",
                transform=ax.transAxes, ha="right", va="center", fontsize=10,
                color="#434341")
        ax.set_facecolor("#f8f7f3")
        ax.set_yscale("log")
        ax.set_xlim(0, 24)
        ax.set_xticks(range(0, 25, 1))
        ax.grid(axis="x", color="#e3e1da", linewidth=0.7)
        ax.grid(axis="y", color="#ebe9e2", linewidth=0.6)
        ax.axvline(16, color="#aaa79f", linestyle="--", linewidth=1.1)
        ax.spines[["top", "right", "left"]].set_visible(False)
        ax.spines["bottom"].set_color("#d0cec7")
        ax.tick_params(axis="both", length=0, pad=5, labelsize=9, colors="#585b57")
        ax.tick_params(labelbottom=False)
    axes[-1].tick_params(labelbottom=True)
    axes[-1].set_xticklabels([datetime(2000, 1, 1, (FIRST_HOUR + i) % 24)
                             .strftime("%I %p").lstrip("0") if i % 2 == 0 else ""
                             for i in range(25)])
    axes[-1].set_xlabel("Local clock time · each point uses its original millisecond timestamp",
                        labelpad=12, fontsize=12, color="#434341")
    fig.text(0.09, 0.981, setting["title"], va="top", fontsize=24,
             weight="bold", color="#202724")
    fig.text(0.09, 0.956,
             f"Every qualifying observation · 8 AM to next 8 AM · {first_date}–{last_date}",
             va="top", fontsize=12, color="#616560")
    fig.text(0.09, 0.017,
             f"{sum(map(len, daily.values())):,} raw measurements · Horizontal lines show {setting['unit'].lower()} on a log scale. "
             "Small black whiskers: median and IQR in a centered 1-hour window. Vertical lines mark hours.",
             fontsize=10, color="#555b57")
    fig.subplots_adjust(left=0.13, right=0.985, top=0.925, bottom=0.075, hspace=0.16)
    fig.savefig(output, facecolor=fig.get_facecolor())
    plt.close(fig)
    return len(days), sum(map(len, daily.values()))


def draw(name, samples, first_date, last_date, output):
    """Draw daily means in ten-minute clock windows on one 24-hour axis."""
    setting = METRICS[name]
    windows = defaultdict(lambda: defaultdict(list))
    for day, observations in samples.items():
        for epoch, value in observations:
            local = datetime.fromtimestamp(epoch / 1000)
            minute = ((local.hour - FIRST_HOUR) % 24) * 60 + local.minute
            windows[minute // WINDOW_MINUTES][day].append(value)

    count = 24 * 60 // WINDOW_MINUTES
    centers = [math.nan] * count
    deviations = [math.nan] * count
    days_per_window = []
    event_count = 0
    for index, per_day in windows.items():
        if len(per_day) < 2:
            continue
        daily_means = [mean(values) for values in per_day.values()]
        centers[index] = mean(daily_means)
        deviations[index] = stdev(daily_means)
        days_per_window.append(len(per_day))
        event_count += sum(map(len, per_day.values()))

    fig, ax = plt.subplots(figsize=(16, 7.5), dpi=160)
    fig.patch.set_facecolor("#f8f7f3")
    ax.set_facecolor("#f8f7f3")
    hours = [(index + 0.5) * WINDOW_MINUTES / 60 for index in range(count)]
    ax.plot(hours, centers, color=setting["color"], linewidth=1.5, alpha=0.85)
    valid = [index for index, center in enumerate(centers) if not math.isnan(center)]
    ax.errorbar([hours[index] for index in valid], [centers[index] for index in valid],
                yerr=[deviations[index] for index in valid], fmt="o",
                color=setting["color"], ecolor=setting["color"],
                elinewidth=0.7, capsize=1.5, markersize=2.8, alpha=0.78)
    ax.axvline(16, color="#aaa79f", linestyle="--", linewidth=1)
    ax.text(16.1, 0.98, "midnight", transform=ax.get_xaxis_transform(),
            va="top", color="#6d6d6d", fontsize=10)
    ax.set_xlim(0, 24)
    ax.set_xticks(range(0, 25, 1))
    ax.set_xticklabels([datetime(2000, 1, 1, (FIRST_HOUR + i) % 24)
                        .strftime("%I %p").lstrip("0") if i % 2 == 0 else ""
                        for i in range(25)])
    ax.grid(axis="x", color="#e3e1da", linewidth=0.7)
    ax.grid(axis="y", color="#dfded8", linewidth=0.8)
    ax.spines[["top", "right", "left"]].set_visible(False)
    ax.spines["bottom"].set_color("#c8c6bf")
    ax.tick_params(axis="both", length=0, pad=9, colors="#434341")
    ax.set_ylabel(setting["unit"], labelpad=14, color="#434341")
    ax.set_xlabel("Local clock time · 8 AM to next 8 AM", labelpad=12, color="#434341")
    fig.text(0.08, 0.94, setting["title"], fontsize=24, weight="bold", color="#202724")
    fig.text(0.08, 0.895,
             f"One clock-day timeline · 10-minute averages across {first_date}–{last_date}",
             fontsize=12, color="#616560")
    fig.text(0.08, 0.055,
             "Each point is the mean of daily averages for that 10-minute clock window. "
             "Error bars: ±1 standard deviation across days.",
             fontsize=10, color="#555b57")
    fig.text(0.08, 0.027,
             f"{event_count:,} measurements in {len(valid)} plotted windows; "
             f"{min(days_per_window, default=0)}–{max(days_per_window, default=0)} days per window. "
             "Gaps have fewer than 2 days. These are input dynamics, not reaction time.",
             fontsize=10, color="#555b57")
    fig.subplots_adjust(left=0.08, right=0.97, top=0.84, bottom=0.17)
    fig.savefig(output, facecolor=fig.get_facecolor())
    plt.close(fig)
    return {"windows": len(valid), "measurements": event_count,
            "days_per_window": (min(days_per_window), max(days_per_window))}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", type=Path, required=True,
                        help="a monthly file, e.g. ~/Library/Application Support/ActivityTracker/devices/<name>-<uuid8>/2026-09.sqlite")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--raw", action="store_true", help="Plot every measurement, one activity day per row")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    db = connect_readonly(args.database,kinds=(10,11,12))
    first = db.execute("""SELECT MIN(epoch_ms) FROM events
                          WHERE kind=10 AND source_ns IS NOT NULL""").fetchone()[0]
    if first is None:
        raise SystemExit("No mouse movement records found")
    first_date = datetime.fromtimestamp(first / 1000).date()
    start = int((datetime.combine(first_date, datetime.min.time()).timestamp()
                 + FIRST_HOUR * 3600) * 1000) if args.raw else int(
                     datetime.combine(first_date, datetime.min.time()).timestamp() * 1000)
    last = db.execute("SELECT MAX(epoch_ms) FROM events").fetchone()[0]
    last_date = datetime.fromtimestamp(last / 1000).date()
    data, raw = measurements(db, start)
    db.close()
    for name in METRICS:
        output = args.output / (f"{name}_raw_by_day.png" if args.raw else f"{name}_10min_clock_day.png")
        summary = (draw_raw(name, raw[name], first_date, last_date, output)
                   if args.raw else draw(name, raw[name], first_date, last_date, output))
        print(f"{output}: {summary}")


if __name__ == "__main__":
    main()
