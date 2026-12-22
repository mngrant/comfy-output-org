import json

import pytest
from PIL import Image, PngImagePlugin

from imageorg import db


@pytest.fixture(autouse=True)
def isolated_home(tmp_path, monkeypatch, request):
    """Tests never touch the real library."""
    if "live" not in request.keywords:
        monkeypatch.setenv("IMAGEORG_HOME", str(tmp_path / "home"))
    monkeypatch.delenv("IMAGEORG_DB", raising=False)


@pytest.fixture
def conn(tmp_path):
    c = db.connect(tmp_path / "lib.sqlite")
    yield c
    c.close()


def swap_graph(face="jane_doe_face.png", body="beach-pose.jpg", prompt="A woman walks along a sunny beach at sunset", seed=7, prefix="swap", sheet_prefix="sheet"):
    """Head swap with labelled references and a side-by-side comparison save."""
    return {
        "1": {"class_type": "UnetLoaderGGUF", "inputs": {"unet_name": "qwen-image-edit-2511-F16.gguf"}},
        "2": {"class_type": "LoraLoaderModelOnly", "inputs": {"lora_name": "bfs_head_v5_2511_merged_version_rank_16_fp16.safetensors", "strength_model": 1.0, "model": ["1", 0]}},
        "3": {"class_type": "LoadImage", "inputs": {"image": face}, "_meta": {"title": "Face Reference"}},
        "4": {"class_type": "LoadImage", "inputs": {"image": body}, "_meta": {"title": "Body Reference"}},
        "5": {"class_type": "PrimitiveStringMultiline", "inputs": {"value": prompt}},
        "6": {"class_type": "TextEncodeQwenImageEditPlus", "inputs": {"prompt": ["5", 0], "image1": ["4", 0], "image2": ["3", 0]}},
        "7": {"class_type": "ConditioningZeroOut", "inputs": {"conditioning": ["6", 0]}},
        "8": {"class_type": "KSamplerSelect", "inputs": {"sampler_name": "euler"}},
        "9": {"class_type": "BasicScheduler", "inputs": {"scheduler": "simple", "steps": ["20", 0], "model": ["2", 0]}},
        "10": {"class_type": "SamplerCustom", "inputs": {"noise_seed": seed, "cfg": 1.0, "model": ["2", 0], "positive": ["6", 0], "negative": ["7", 0], "sampler": ["8", 0], "sigmas": ["9", 0], "latent_image": ["11", 0]}},
        "11": {"class_type": "EmptySD3LatentImage", "inputs": {"width": 64, "height": 64}},
        "12": {"class_type": "VAEDecode", "inputs": {"samples": ["10", 0]}},
        "13": {"class_type": "SaveImage", "inputs": {"filename_prefix": prefix, "images": ["12", 0]}},
        "14": {"class_type": "ImageConcanate", "inputs": {"image1": ["3", 0], "image2": ["12", 0]}},
        "15": {"class_type": "SaveImage", "inputs": {"filename_prefix": sheet_prefix, "images": ["14", 0]}},
        "20": {"class_type": "PrimitiveInt", "inputs": {"value": 8}},
    }


def make_png(path, graph=None, color=(120, 60, 30), size=(64, 48)):
    path.parent.mkdir(parents=True, exist_ok=True)
    info = PngImagePlugin.PngInfo()
    if graph:
        info.add_text("prompt", json.dumps(graph))
        info.add_text("workflow", json.dumps({"nodes": []}))
    Image.new("RGB", size, color).save(path, pnginfo=info)
    return path


@pytest.fixture
def events(capsys):
    def read():
        return [json.loads(x) for x in capsys.readouterr().out.splitlines()]
    return read
