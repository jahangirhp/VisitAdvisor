"""VisitAdvisor recognition fine-tuning (offline tool, not part of the API).

Steps, each one command (see ml/training/README.md):

    python -m ml.training pull      # clips + reference photos from the API/bucket
    python -m ml.training frames    # sharp, de-duplicated frames per clip
    python -m ml.training eval      # score a model on the held-out (test) venue
    python -m ml.training train     # LoRA fine-tune on the training venues
    python -m ml.training report    # before/after comparison (report.html)
    python -m ml.training export    # merged weights, ONNX and Core ML
"""
