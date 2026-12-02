# Recognition fine-tuning

Offline tool that teaches the recognition model (DINOv2-small) the difference
between *your* exhibits, from the clips VA Capture uploads. It never runs on the
API server.

## Setup (once)

```bash
cd ~/Projects/visitadvisor
python3 -m venv .venv-train && source .venv-train/bin/activate
pip install -e . -r ml/training/requirements.txt
gcloud auth application-default login           # read access to the clips bucket
export ADMIN_TOKEN=...                           # same token as VA Admin (never commit it)
export DATASET_BUCKET=visitadvisor-joan-20260920-training-clips
```

On a GPU machine (Colab, a cloud GPU) do the same after `git clone`.

## The steps

| Step | Command | Where | Time |
|---|---|---|---|
| 1. Pull | `python -m ml.training pull` | anywhere | minutes |
| 2. Frames | `python -m ml.training frames` | anywhere | minutes |
| 3. Baseline | `python -m ml.training eval --model base --download` | Mac is fine | minutes |
| 4. Train | `python -m ml.training train --download` | **GPU** | ~1–2 h |
| 5. Report | `python -m ml.training report .local/training/runs/<run>` | anywhere | seconds |
| 6. Export | `python -m ml.training export .local/training/runs/<run>` | anywhere | minutes |

Then Core ML for the phones, on a Mac:
`python -m scripts.convert_dinov2_coreml --weights <run>/merged --output <run>/coreml`

Everything lands in `.local/training/` (git-ignored): clips, frames, reports, runs.

## What it does

- **pull** — venues with a recorded data agreement only; uploaded clips from the
  bucket, reference photos from the admin API. Safe to re-run after each visit.
- **frames** — ~2 frames per second, blurry and near-identical frames dropped.
- **eval** — per venue, each clip frame is matched against the reference photos,
  exactly like the phone does (best view per object, floor 0.55, margin 0.04).
- **train** — LoRA (small add-on matrices, under 1% of the weights) on the
  attention layers. Batches of 16 objects × 4 images + background frames;
  views of one object are pulled together, other objects and background pushed
  away. Training venues only. After every epoch the test venue is scored and
  only an epoch that beats the base model is kept.
- **report** — `report.html` in the run folder (also written at the end of
  `train`): a verdict, before/after scores on the test venue, a chart per
  epoch, objects that got better or worse, and the most common mix-ups.
- **export** — LoRA folded into the weights; same input/output as today's model
  (`pixel_values[1,3,224,224] → embedding[1,384]`, L2-normalised).

## Reading the scores

| Score | Meaning | Want |
|---|---|---|
| top1 | right object ranked first, per frame | up |
| clip | right object by majority over a clip | up |
| decided | app would announce an object | up |
| **wrong** | app would announce the **wrong** object | **down — most important** |
| background accepted | a non-exhibit frame triggers an object | down |

## Rules

- Mark exactly one venue **Test (held out)** in VA Capture and never train on it.
  Its score is the only honest one.
- Compare a fine-tuned run with the baseline on the same test venue; ship only if
  *wrong* goes down and *clip* goes up.
- A fine-tuned model is a new embedding space: all reference photos must be
  re-embedded, and phones and server switch together (model id
  `dinov2-small-cls-l2-ft-<run>`). Shipping it is a separate step, not done here.
