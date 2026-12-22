"""Local image analysis. Nothing in this package sends an image or a result off this Mac."""
from .doctor import doctor_checks, preflight
from .facemodels import setup_models
from .ollama import list_vision_models
from .pipeline import analyze_image

__all__ = ["analyze_image", "doctor_checks", "list_vision_models", "preflight", "setup_models"]
