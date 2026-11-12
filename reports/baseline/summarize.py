#!/usr/bin/env python3
import csv, json, math, statistics as st, sys
from collections import defaultdict

rows = list(csv.DictReader(open(sys.argv[1])))
meas = [r for r in rows if int(r["round"]) >= 0]
groups = defaultdict(list)
for r in meas:
    if r["valid"] == "1":
        groups[(r["tool"], r["case"])].append(r)


def q(xs):
    xs = sorted(xs)
    q1, med, q3 = st.quantiles(xs, n=4, method="inclusive")
    return dict(median=med, q1=q1, q3=q3, min=xs[0], max=xs[-1])


summary = {"runs_total": len(rows), "runs_warmup": len(rows) - len(meas), "runs_measured": len(meas),
           "runs_invalid": sum(r["valid"] != "1" for r in rows), "cases": {}}
for (tool, case), rs in sorted(groups.items()):
    s = {"n": len(rs), "classification": rs[0]["classification"]}
    for k, scale in (("wall_us", 1000), ("user_us", 1000), ("sys_us", 1000), ("maxrss_kb", 1024)):
        name = {"wall_us": "wall_ms", "user_us": "user_ms", "sys_us": "sys_ms", "maxrss_kb": "maxrss_mib"}[k]
        s[name] = {a: round(b / scale, 3) for a, b in q([int(r[k]) for r in rs]).items()}
    summary["cases"].setdefault(case, {})[tool] = s

ratios = {}
for case, t in summary["cases"].items():
    if "ok" in t and case != "startup":
        ref = {r["round"]: r for r in groups[("ref", case)]}
        ok = {r["round"]: r for r in groups[("ok", case)]}
        pw = [int(ok[k]["wall_us"]) / int(ref[k]["wall_us"]) for k in ok if k in ref]
        pr = [int(ok[k]["maxrss_kb"]) / int(ref[k]["maxrss_kb"]) for k in ok if k in ref]
        ratios[case] = {
            "wall_median_ratio": round(t["ok"]["wall_ms"]["median"] / t["ref"]["wall_ms"]["median"], 3),
            "wall_paired_ratio": {a: round(b, 3) for a, b in q(pw).items()},
            "maxrss_median_ratio": round(t["ok"]["maxrss_mib"]["median"] / t["ref"]["maxrss_mib"]["median"], 3),
            "maxrss_paired_ratio": {a: round(b, 3) for a, b in q(pr).items()},
        }
summary["okcircom_ratios"] = ratios
g = [v["wall_median_ratio"] for v in ratios.values()]
summary["okcircom_wall_ratio_geomean"] = round(math.exp(sum(map(math.log, g)) / len(g)), 3)
json.dump(summary, open(sys.argv[2], "w"), indent=1)
