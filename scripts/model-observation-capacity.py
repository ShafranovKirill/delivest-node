#!/usr/bin/env python3
"""Deterministic capacity thought experiment, separate from the real Docker benchmark."""

import argparse
import json
import math


PERIOD_S = 30.0
CYCLES = 120
LOCK_CYCLES = {20, 62}
DISCONNECTED_CYCLES = set(range(30, 35))
HEAVY_CYCLES = set(range(60, 68))


def nominal_seconds(version, projects, saturation):
    # Approximate warm wall time through the 4- and 10-project measured ranges.
    if version == "394d3fb":
        return 0.02 + 0.45 * projects
    return max(0.1, -0.18 + 0.078 * projects) + saturation * max(0, projects - 20) ** 2


def simulate(version, projects, heavy_factor, saturation):
    next_start = 0.0
    last_local = None
    last_delivery = None
    local_intervals = []
    delivery_intervals = []
    missed_local = 0
    missed_delivery = 0
    peak_duration = 0.0
    for cycle in range(CYCLES):
        start = next_start
        connected = cycle not in DISCONNECTED_CYCLES
        if version == "394d3fb" and not connected:
            # Old heartbeat runs only on the connected channel.
            missed_local += 1
            missed_delivery += 1
            next_start += PERIOD_S
            continue
        duration = nominal_seconds(version, projects, saturation)
        if cycle in HEAVY_CYCLES:
            duration *= heavy_factor
        if cycle in LOCK_CYCLES:
            # Old collector is sequential; new collector times out one task at 4 s.
            duration += 8.0 if version == "394d3fb" else 4.0
        finished = start + duration
        if last_local is not None:
            local_intervals.append(finished - last_local)
        last_local = finished
        if connected:
            if last_delivery is not None:
                delivery_intervals.append(finished - last_delivery)
            last_delivery = finished
        else:
            missed_delivery += 1
        if version == "394d3fb":
            next_start = finished + PERIOD_S
        else:
            next_start = start + max(PERIOD_S, duration + 1.0)
        peak_duration = max(peak_duration, duration)
    def percentile(values):
        ordered = sorted(values)
        return ordered[math.ceil(0.95 * len(ordered)) - 1]
    return {
        "version": version,
        "projects": projects,
        "nominal_s": round(nominal_seconds(version, projects, saturation), 3),
        "p95_local_interval_s": round(percentile(local_intervals), 3),
        "max_local_interval_s": round(max(local_intervals), 3),
        "local_intervals_over_35": sum(value > 35.0 for value in local_intervals),
        "local_intervals_over_60": sum(value > 60.0 for value in local_intervals),
        "max_delivery_interval_s": round(max(delivery_intervals), 3),
        "delivery_intervals_over_60": sum(value > 60.0 for value in delivery_intervals),
        "missed_local_samples": missed_local,
        "missed_delivery_samples": missed_delivery,
        "peak_collect_s": round(peak_duration, 3),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--heavy-factor", type=float, default=2.5)
    parser.add_argument("--saturation", type=float, default=0.015,
                        help="assumed seconds per squared project above 20")
    args = parser.parse_args()
    if args.heavy_factor < 1 or args.saturation < 0:
        parser.error("heavy factor must be >=1 and saturation >=0")
    for count in (4, 10, 20, 50):
        for version in ("394d3fb", "e710a5d"):
            print(json.dumps(simulate(version, count, args.heavy_factor, args.saturation), sort_keys=True))


if __name__ == "__main__":
    main()
