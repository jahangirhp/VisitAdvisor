# ruff: noqa: E501 — HTML/SVG template strings read better unwrapped.
"""Before/after report for a training run: `python -m ml.training report <run>`.

Reads the run's history (baseline = the untouched model, then every epoch on
the held-out test venue) and writes `report.html` next to it: a verdict, the
scores before and after, a chart per epoch, which objects got better or worse,
and the most common mix-ups before and after.
"""

from __future__ import annotations

import html
import json
from pathlib import Path
from typing import Any

# (key, label, higher_is_better, explanation)
METRICS = [
    ("wrong_decided", "Wrong announcements", False, "App names the wrong object"),
    ("clip_top1", "Right object per clip", True, "Majority of a clip's frames"),
    ("top1", "Right object per frame", True, "Best match is the right object"),
    ("top5", "Right object in top 5", True, "Close enough to fix with more photos"),
    ("decided", "Announces an object", True, "Above floor and margin"),
    (
        "background_accepted",
        "Background triggers",
        False,
        "Non-exhibit frame names an object",
    ),
]
TOLERANCE = 0.005  # half a percentage point counts as "no change"


def load(run: Path) -> dict[str, Any]:
    history = json.loads((run / "history.json").read_text())
    config = (
        json.loads((run / "config.json").read_text())
        if (run / "config.json").exists()
        else {}
    )
    saved = [e for e in history.get("epochs", []) if e.get("saved")]
    return {"history": history, "config": config, "best": saved[-1] if saved else None}


def verdict(before: dict[str, Any], after: dict[str, Any] | None) -> tuple[str, str]:
    """(level, sentence): level is ship | mixed | keep."""
    if after is None:
        return (
            "keep",
            "No epoch beat the current model on the test venue. Keep the current model.",
        )
    wrong = after["wrong_decided"] - before["wrong_decided"]
    clip = after["clip_top1"] - before["clip_top1"]
    background = after.get("background_accepted", 0) - before.get(
        "background_accepted", 0
    )
    if wrong <= -TOLERANCE and clip >= -TOLERANCE and background <= 2 * TOLERANCE:
        return (
            "ship",
            "Better: fewer wrong announcements and no loss elsewhere. Worth shipping.",
        )
    if wrong >= TOLERANCE or clip <= -2 * TOLERANCE:
        return "keep", "Worse on the scores that matter most. Keep the current model."
    return (
        "mixed",
        "Not clearly better. Film more, or try another setting, before shipping.",
    )


def pct(value: float | None) -> str:
    return "–" if value is None else f"{value:.1%}"


def change_cell(
    before: float | None, after: float | None, higher_is_better: bool
) -> str:
    if before is None or after is None:
        return "<td>–</td>"
    delta = after - before
    if abs(delta) < TOLERANCE:
        return '<td class="same">no change</td>'
    good = (delta > 0) == higher_is_better
    sign = "+" if delta > 0 else "−"
    return (
        f'<td class="{"good" if good else "bad"}">{sign}{abs(delta) * 100:.1f} pts</td>'
    )


def chart(baseline: dict[str, Any], epochs: list[dict[str, Any]], venue: str) -> str:
    series = [
        ("clip_top1", "Right per clip", "#2563eb"),
        ("top1", "Right per frame", "#16a34a"),
        ("wrong_decided", "Wrong", "#dc2626"),
    ]
    points = [baseline] + [e.get("test", {}).get(venue, {}) for e in epochs]
    width, height, pad = 640, 240, 36
    n = max(1, len(points) - 1)

    def xy(i: int, value: float) -> str:
        return f"{pad + i * (width - 2 * pad) / n:.1f},{height - pad - value * (height - 2 * pad):.1f}"

    lines = []
    for key, _label, colour in series:
        coords = [xy(i, p[key]) for i, p in enumerate(points) if key in p]
        lines.append(
            f'<polyline fill="none" stroke="{colour}" stroke-width="2.5" points="{" ".join(coords)}"/>'
        )
        lines += [
            f'<circle cx="{c.split(",")[0]}" cy="{c.split(",")[1]}" r="3.5" fill="{colour}"/>'
            for c in coords
        ]
    grid = "".join(
        f'<line x1="{pad}" x2="{width - pad}" y1="{height - pad - v * (height - 2 * pad)}" y2="{height - pad - v * (height - 2 * pad)}" class="grid"/>'
        f'<text x="{pad - 6}" y="{height - pad - v * (height - 2 * pad) + 4}" text-anchor="end">{int(v * 100)}%</text>'
        for v in (0, 0.25, 0.5, 0.75, 1)
    )
    labels = "".join(
        f'<text x="{pad + i * (width - 2 * pad) / n:.1f}" y="{height - 12}" text-anchor="middle">{"before" if i == 0 else i}</text>'
        for i in range(len(points))
    )
    saved = [i for i, e in enumerate(epochs, 1) if e.get("saved")]
    mark = ""
    if saved:
        x = pad + saved[-1] * (width - 2 * pad) / n
        mark = f'<line x1="{x:.1f}" x2="{x:.1f}" y1="{pad - 10}" y2="{height - pad}" class="kept"/><text x="{x:.1f}" y="{pad - 14}" text-anchor="middle" class="kept-label">kept</text>'
    legend = " ".join(
        f'<span><i style="background:{c}"></i>{label}</span>' for _, label, c in series
    )
    return f'<svg viewBox="0 0 {width} {height}" role="img" aria-label="Scores per epoch">{grid}{mark}{"".join(lines)}{labels}</svg><div class="legend">{legend} · x axis: epoch</div>'


def object_changes(
    before: dict[str, Any], after: dict[str, Any], limit: int = 10
) -> tuple[list[Any], list[Any]]:
    rows = []
    for name, (hits, total) in after.get("objects", {}).items():
        old = before.get("objects", {}).get(name)
        if old and total and old[1]:
            rows.append((name, old[0] / old[1], hits / total, total))
    rows.sort(key=lambda r: r[2] - r[1])
    worse = [r for r in rows if r[2] - r[1] <= -0.1][:limit]
    better = [r for r in reversed(rows) if r[2] - r[1] >= 0.1][:limit]
    return better, worse


def confusion_table(rows: list[Any]) -> str:
    if not rows:
        return "<p class='muted'>None.</p>"
    body = "".join(
        f"<tr><td>{html.escape(str(a))}</td><td>→ {html.escape(str(b))}</td><td>{n}</td></tr>"
        for a, b, n in rows[:8]
    )
    return (
        f"<table><tr><th>Shown</th><th>Taken for</th><th>Frames</th></tr>{body}</table>"
    )


def venue_section(
    venue: str,
    before: dict[str, Any],
    after: dict[str, Any] | None,
    epochs: list[dict[str, Any]],
) -> str:
    name = html.escape(str(before.get("name", venue)))
    rows = "".join(
        f"<tr><td><b>{label}</b><br><span class='muted'>{hint}</span></td><td>{pct(before.get(key))}</td>"
        f"<td>{pct(after.get(key)) if after else '–'}</td>{change_cell(before.get(key), after.get(key) if after else None, up)}</tr>"
        for key, label, up, hint in METRICS
    )
    parts = [
        f"<h2>{name}</h2>",
        f"<p class='muted'>{before.get('frames', 0)} frames from {before.get('clips', 0)} clips, {before.get('background_frames', 0)} background frames.</p>",
        f"<table class='scores'><tr><th>Score</th><th>Before</th><th>After</th><th>Change</th></tr>{rows}</table>",
        "<h3>Per epoch</h3>",
        chart(before, epochs, venue),
    ]
    if after:
        better, worse = object_changes(before, after)

        def listing(items: list[Any]) -> str:
            if not items:
                return "<p class='muted'>None.</p>"
            return (
                "<table>"
                + "".join(
                    f"<tr><td>{html.escape(n)}</td><td>{b:.0%} → {a:.0%}</td><td class='muted'>{t} frames</td></tr>"
                    for n, b, a, t in items
                )
                + "</table>"
            )

        parts += [
            "<div class='two'>",
            f"<div><h3>Got better</h3>{listing(better)}</div>",
            f"<div><h3>Got worse</h3>{listing(worse)}</div>",
            "</div><div class='two'>",
            f"<div><h3>Mix-ups before</h3>{confusion_table(before.get('confusions', []))}</div>",
            f"<div><h3>Mix-ups after</h3>{confusion_table(after.get('confusions', []))}</div>",
            "</div>",
        ]
    return "<section>" + "".join(parts) + "</section>"


def render(run: Path) -> str:
    data = load(run)
    history, config, best = data["history"], data["config"], data["best"]
    baseline = history.get("baseline") or {}
    epochs = history.get("epochs", [])
    venues = [v for v, r in baseline.items() if "top1" in r]
    if not venues:
        raise SystemExit(
            "This run has no test-venue scores (trained with --skip-eval)."
        )
    first = venues[0]
    level, sentence = verdict(
        baseline[first], best["test"].get(first) if best else None
    )
    sections = "".join(
        venue_section(v, baseline[v], best["test"].get(v) if best else None, epochs)
        for v in venues
    )
    settings = ", ".join(
        f"{k} {config[k]}" for k in ("epochs", "rank", "lr", "p", "k") if k in config
    )
    kept = f"epoch {best['epoch']} of {len(epochs)}" if best else "none"
    return f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Fine-tuning report – {html.escape(run.name)}</title>
<style>
body{{font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#1f2937;max-width:860px;margin:32px auto;padding:0 20px}}
h1{{font-size:24px;margin:0 0 4px}} h2{{font-size:19px;margin:32px 0 4px}} h3{{font-size:15px;margin:20px 0 6px}}
.muted{{color:#6b7280;font-size:13px}} table{{border-collapse:collapse;width:100%}}
th,td{{text-align:left;padding:7px 10px;border-bottom:1px solid #e5e7eb;vertical-align:top}} th{{font-size:12px;text-transform:uppercase;color:#6b7280}}
.scores td:nth-child(n+2){{font-variant-numeric:tabular-nums;white-space:nowrap}}
.good{{color:#15803d;font-weight:600}} .bad{{color:#b91c1c;font-weight:600}} .same{{color:#6b7280}}
.verdict{{border-radius:10px;padding:14px 18px;margin:18px 0;font-size:16px}}
.ship{{background:#dcfce7;color:#14532d}} .mixed{{background:#fef3c7;color:#78350f}} .keep{{background:#fee2e2;color:#7f1d1d}}
svg{{width:100%;height:auto}} svg text{{font-size:11px;fill:#6b7280}} .grid{{stroke:#e5e7eb}}
.kept{{stroke:#9ca3af;stroke-dasharray:4 4}} .kept-label{{fill:#374151}}
.legend span{{margin-right:14px;font-size:13px}} .legend i{{display:inline-block;width:10px;height:10px;border-radius:2px;margin-right:5px}}
.two{{display:grid;grid-template-columns:1fr 1fr;gap:24px}} @media(max-width:640px){{.two{{grid-template-columns:1fr}}}}
</style></head><body>
<h1>Fine-tuning report</h1>
<div class="muted">Run {html.escape(run.name)} · kept: {kept} · {html.escape(str(config.get("objects", "?")))} training objects, {html.escape(str(config.get("images", "?")))} images · {html.escape(settings)}</div>
<div class="verdict {level}">{html.escape(sentence)}</div>
<p class="muted">Scored on the held-out test venue, which training never sees. "Before" is today's model; "After" is the kept epoch.</p>
{sections}
</body></html>
"""


def text_summary(run: Path) -> str:
    data = load(run)
    baseline = data["history"].get("baseline") or {}
    best = data["best"]
    lines = []
    for venue, before in baseline.items():
        if "top1" not in before:
            continue
        after = best["test"].get(venue) if best else None
        level, sentence = verdict(before, after)
        lines.append(f"{before.get('name', venue)}: {sentence}")
        for key, label, _, _ in METRICS:
            lines.append(
                f"  {label:<26} {pct(before.get(key)):>7} -> {pct(after.get(key)) if after else '–':>7}"
            )
    return "\n".join(lines)


def main(args: Any) -> None:
    target = args.run / "report.html"
    target.write_text(render(args.run))
    print(text_summary(args.run))
    print(f"Report: {target}")
