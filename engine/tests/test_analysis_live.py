"""Uses the real local models. Skips when they are not on this Mac."""
import json
import sqlite3
import time
from collections import Counter
from pathlib import Path

import numpy as np
import pytest
from PIL import Image, ImageDraw

import imageorg
from imageorg.analysis import analyze_image, doctor_checks, facemodels, likeness, ollama
from imageorg.common import DEFAULTS, EngineError

pytestmark = pytest.mark.live


@pytest.fixture
def vision_model():
    try:
        ollama.require_model(DEFAULTS["vision_model"], refresh=True)
    except EngineError as e:
        pytest.skip(str(e))


@pytest.fixture
def face_models():
    if not facemodels.ready():
        pytest.skip("face models are not installed")


@pytest.mark.parametrize("size,box", [((768, 1152), (460, 800, 650, 1040)), ((1152, 640), (80, 360, 320, 600))])
def test_model_boxes_use_the_expected_coordinates(vision_model, size, box):
    """0..1000, top-left origin, x before y. Everything on screen depends on this."""
    from imageorg.analysis.images import jpeg
    from imageorg.analysis.prompts import SYSTEM, _object

    im = Image.new("RGB", size, (200, 205, 210))
    ImageDraw.Draw(im).rectangle(box, fill=(200, 30, 30))
    edge = {"type": "integer", "minimum": 0, "maximum": 1000}
    answer = ollama.ask(DEFAULTS["vision_model"], SYSTEM, "Return the box of the red rectangle.", jpeg(im),
                        _object(box=_object(x1=edge, y1=edge, x2=edge, y2=edge)))
    want = [v / s * 1000 for v, s in zip(box, size * 2)]
    assert [answer["box"][k] for k in ("x1", "y1", "x2", "y2")] == pytest.approx(want, abs=15)


def test_synthetic_image_end_to_end(vision_model, face_models, tmp_path):
    im = Image.effect_noise((800, 600), 30).convert("RGB")
    ImageDraw.Draw(im).ellipse((200, 100, 600, 500), fill=(30, 90, 200))
    im.save(tmp_path / "a.png")
    conn = sqlite3.connect(":memory:")
    conn.row_factory = sqlite3.Row
    conn.executescript((Path(imageorg.__file__).parent / "schema.sql").read_text())
    conn.execute("INSERT INTO roots VALUES (1, '/x', 0, 0)")
    conn.execute("INSERT INTO images (root_id, path, filename, folder, ext, mtime, created_at, indexed_at) "
                 "VALUES (1, ?, 'a.png', '/x', 'png', 0, 0, 0)", (str(tmp_path / "a.png"),))
    row = conn.execute("SELECT * FROM images").fetchone()
    a = analyze_image(conn, row, dict(DEFAULTS), False)["analysis"]
    assert a["error"] is None and 0 <= a["grade"] <= 100 and a["likeness_verdict"] == "not_graded"
    assert json.loads(a["raw_json"])["subject"]

    told = []
    watched = analyze_image(conn, row, dict(DEFAULTS), False, lambda **f: told.append(f))["analysis"]
    assert watched["grade"] == a["grade"] and json.loads(watched["raw_json"])["full"] == json.loads(a["raw_json"])["full"]
    assert [t["kind"] for t in told][:3] == ["open", "plan", "look"] and told[-1]["kind"] == "graded"
    assert any(t.get("text", "").startswith("Main subject") for t in told)


def test_embedder_accelerator_matches_cpu(face_models):
    import onnxruntime as ort

    models = likeness.models()
    assert "AzureExecutionProvider" not in models.session.get_providers()
    cpu = ort.InferenceSession(str(facemodels.models_dir() / facemodels.EMBEDDER.name), providers=["CPUExecutionProvider"])
    x = np.random.default_rng(0).uniform(-1, 1, (1, 3, 112, 112)).astype(np.float32)
    a, b = (s.run(None, {models.input: x})[0][0] for s in (cpu, models.session))
    assert a.shape == (512,) and a @ b / np.linalg.norm(a) / np.linalg.norm(b) > 0.999


def test_doctor_is_happy(vision_model, face_models):
    assert [c for c in doctor_checks(dict(DEFAULTS)) if not c["ok"]] == []


@pytest.mark.parametrize("half", ["a", "b"])
def test_text_alone_tells_what_the_prompt_asked_for(vision_model, half):
    """Invented prompts and remarks. The wording was settled on half "a"; "b" is for checking, so don't adjust anything to it.
    The mistake that matters is dropping a complaint that the prompt doesn't explain."""
    from imageorg.analysis import wanted

    cases = [c for c in json.loads((Path(__file__).parent / "data/asked_for.json").read_text()) if c["half"] == half]
    pairs, took = [], []
    for c in cases:
        started = time.monotonic()
        said = wanted.verdicts(DEFAULTS["vision_model"], c["prompt"], [text for _, text, _ in c["issues"]])
        took.append(time.monotonic() - started)
        pairs += [(label, verdict, c["prompt"], text) for (_, text, label), verdict in zip(c["issues"], said)]
    counts = Counter(p[:2] for p in pairs)
    right = {"asked": "asked_for", "not": "not_asked_for"}
    for p in pairs:
        if p[1] != right.get(p[0]):
            print(*p, sep=" | ")
    print(half, dict(counts), f"prompts settled {sum('unclear' not in [v for _, v, q, _ in pairs if q == c['prompt']] for c in cases)}/{len(cases)}",
          f"seconds: median {sorted(took)[len(took) // 2]:.2f}, first {took[0]:.2f}, longest after that {max(took[1:]):.2f}")
    assert counts["not", "asked_for"] <= 0.02 * sum(n for (label, _), n in counts.items() if label == "not")
    assert sum(n for (_, verdict), n in counts.items() if verdict != "unclear") >= 0.7 * len(pairs)
