"""VisitAdvisor recognition fine-tuning (offline tool, not part of the API).

Steps, each one command (see training/README.md):

    python -m training pull      # clips + reference photos from the API/bucket
    python -m training frames    # sharp, de-duplicated frames per clip
    python -m training eval      # score a model on the held-out (test) venue
    python -m training train     # LoRA fine-tune on the training venues
    python -m training report    # before/after comparison (report.html)
    python -m training export    # merged weights, ONNX and Core ML
"""
