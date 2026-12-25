"""Image analysis on this Mac. Nothing here sends an image or a result anywhere, with one exception that is off
until the person turns it on: remote.py can send close-ups, or whole images, to a GPU they rent."""
from .doctor import doctor_checks, preflight
from .facemodels import setup_models
from .ollama import list_vision_models
from .pipeline import Ahead, analyze_image, finish_image

__all__ = ["Ahead", "analyze_image", "doctor_checks", "finish_image", "list_vision_models", "preflight", "setup_models"]
