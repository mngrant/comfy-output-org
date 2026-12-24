import json
from pathlib import Path

import pytest
from conftest import make_png, swap_graph
from PIL import Image

from imageorg import grouping, workflow

SAMPLES = Path(__file__).parents[2] / "samples"


def test_head_swap_graph():
    r = workflow.parse(swap_graph(), "swap_00001_.png")
    assert r["positive_prompt"].startswith("A woman walks")
    assert r["negative_prompt"] is None
    assert (r["seed"], r["steps"], r["cfg"], r["sampler"], r["scheduler"]) == (7, 8, 1.0, "euler", "simple")
    assert (r["model_name"], r["model_family"]) == ("qwen-image-edit-2511", "Qwen Image Edit")
    assert r["has_likeness_transfer"] == 1 and r["likeness_method"].startswith("bfs_head_v5")
    assert {s["role"] for s in r["sources"]} == {"face", "body"}
    assert r["is_composite"] == 0


def test_comparison_sheet_is_told_apart_from_the_output():
    assert workflow.parse(swap_graph(), "sheet_00001_.png")["is_composite"] == 1
    same = swap_graph(prefix="ComfyUI", sheet_prefix="ComfyUI")
    assert workflow.parse(same, "ComfyUI_00001_.png")["is_composite"] is None


@pytest.mark.parametrize("name", ["InpaintStitch", "InpaintStitchImproved", "Inpaint Stitch (custom)"])
def test_an_inpainted_part_put_back_is_no_comparison_sheet(name):
    g = swap_graph()
    save = next(n for n in g.values() if n["inputs"].get("filename_prefix") == "swap")
    g["back"] = {"class_type": name, "inputs": {"stitcher": ["99", 0], "inpainted_image": save["inputs"]["images"]}}
    save["inputs"]["images"] = ["back", 0]
    assert workflow.parse(g, "swap_00001_.png")["is_composite"] == 0


@pytest.mark.parametrize("name", ["StringConcatenate", "Text Concatenate"])
def test_text_put_together_for_a_file_name_is_no_comparison_sheet(name):
    g = swap_graph()
    save = next(n for n in g.values() if n["inputs"].get("filename_prefix") == "swap")
    g["name"] = {"class_type": name, "inputs": {"string_a": "swap", "string_b": "_a", "delimiter": ""}}
    save["inputs"]["filename_prefix"] = ["name", 0]
    assert workflow.parse(g, "swap_a_00001_.png")["is_composite"] == 0


def test_switch_follows_only_the_chosen_branch():
    g = swap_graph()
    g["1b"] = {"class_type": "UNETLoader", "inputs": {"unet_name": "flux2_dev_fp8mixed.safetensors"}}
    g["s"] = {"class_type": "ComfySwitchNode", "inputs": {"switch": ["b", 0], "on_true": ["1b", 0], "on_false": ["1", 0]}}
    g["b"] = {"class_type": "PrimitiveBoolean", "inputs": {"value": True}}
    g["2"]["inputs"]["model"] = ["s", 0]
    assert workflow.parse(g, "swap_1.png")["model_name"] == "flux2_dev"
    g["b"]["inputs"]["value"] = False
    assert workflow.parse(g, "swap_1.png")["model_name"] == "qwen-image-edit-2511"


def test_power_lora_loader_skips_disabled():
    g = swap_graph()
    g["2"] = {"class_type": "Power Lora Loader (rgthree)", "inputs": {"model": ["1", 0],
              "lora_1": {"on": True, "lora": "a.safetensors", "strength": 0.6}, "lora_2": {"on": False, "lora": "b.safetensors", "strength": 1}}}
    loras = [(m["name"], m["strength"]) for m in workflow.parse(g, "swap_1.png")["models"] if m["kind"] == "lora"]
    assert loras == [("a.safetensors", 0.6)]


def test_api_image_node():
    g = {"1": {"class_type": "GeminiNanoBanana2V2", "inputs": {"prompt": "a red bicycle", "model": "nano-banana-2", "seed": 3}},
         "2": {"class_type": "SaveImage", "inputs": {"filename_prefix": "x", "images": ["1", 0]}}}
    r = workflow.parse(g, "x_1.png")
    assert (r["model_name"], r["model_family"], r["positive_prompt"], r["seed"]) == ("nano-banana-2", "Gemini Image", "a red bicycle", 3)


@pytest.mark.parametrize("bad", [None, {}, {"1": None}, {"1": {"class_type": "X"}}, {"1": {"class_type": "KSampler", "inputs": {"model": ["1", 0], "positive": ["1", 0], "latent_image": ["1", 0]}}}])
def test_odd_graphs_do_not_crash(bad):
    assert workflow.parse(bad, "a.png")["sources"] == []


def test_signature_ignores_ids_and_settings():
    a = swap_graph(seed=1)
    b = json.loads(json.dumps(swap_graph(seed=2, prompt="other")).replace('"10"', '"99"'))
    assert workflow.parse(a, "a")["workflow_sig"] == workflow.parse(b, "a")["workflow_sig"]
    b["99"]["class_type"] = "KSampler"
    assert workflow.parse(a, "a")["workflow_sig"] != workflow.parse(b, "a")["workflow_sig"]


def test_reads_png_and_webp_metadata(tmp_path):
    g = swap_graph()
    assert workflow.read_embedded(make_png(tmp_path / "a.png", g))["prompt"] == g
    exif = Image.Exif()
    exif[0x0110] = "prompt:" + json.dumps(g)
    Image.new("RGB", (8, 9)).save(tmp_path / "a.webp", exif=exif)
    m = workflow.read_embedded(tmp_path / "a.webp")
    assert m["prompt"] == g and (m["width"], m["height"]) == (8, 9)


@pytest.mark.parametrize("name,clean", [
    ("krea 2/krea2_raw_bf16.safetensors", "krea2_raw"), ("flux2-dev-q8_0.gguf", "flux2-dev"),
    ("qwen_image_edit_2511_int8_convrot.safetensors", "qwen_image_edit_2511"), ("qwen-image-edit-2511-Q5_K_M.gguf", "qwen-image-edit-2511"),
    ("cyberrealisticZImage_v70.safetensors", "cyberrealisticZImage_v70")])
def test_quantized_names_group(name, clean):
    assert workflow.clean_model_name(name) == clean


def test_similar_prompts_cluster_and_different_do_not():
    p = "A woman in a red coat walks through a snowy forest at dawn, soft light, film grain"
    out = grouping.cluster([(1, p), (2, p.replace("red", "blue")), (3, "A robot repairs a vintage motorcycle in a cluttered garage")])
    assert out[1] == out[2] and out[3][0] != out[1][0]


@pytest.mark.parametrize("prompt,expected", [
    ("Describe a detailed storybook animal photo of a Badger. Only describe what is visible. Use 60 words.", "Badger"),
    ("Describe a watercolor picture of a Old grey heron. Use 60 words.", "Old grey heron"),
    ("You are a prompt engineer. Write a prompt for a red vintage motorcycle, in 50 words.", "Red vintage motorcycle"),
    ("high quality, 4k, realistic, A detailed studio photo of a tall green robot gardener, painted steel", "Tall green robot gardener"),
    ("(painting by Some Artist:1.3),  composition, very tall stack of warm blueberry pancakes on a white plate", "Tall stack of warm blueberry pancakes"),
    ("(best quality, sharp focus:1.2), a realistic paper crane, approximately 3 inches wide", "Paper crane"),
    ("photograph, detailed photo of a wind up tin robot in a rowing boat", "Wind up tin robot"),
    ("cheerful cartoon astronaut with enormous striped mittens and a scarf", "Cheerful cartoon astronaut"),
    ("A photo of a woman in a red coat, standing in snow", "Woman in a red coat"),
    ("Describe a foggy harbor at dawn", "Foggy harbor"), ("robot", "Robot")])
def test_subject_from_prompt(prompt, expected):
    assert grouping.short_label(prompt) == expected


def test_one_template_for_many_subjects_keeps_them_apart():
    text = "Describe a detailed storybook animal photo of a {}. Only describe what is visible. Use 60 words."
    prompts = [text.format(n) for n in ("Badger", "Otter", "Heron", "Hedgehog")]
    out = grouping.cluster(list(enumerate(prompts, 1)))
    assert len({gid for gid, _ in out.values()}) == 1                      # still one group of similar prompts
    assert out[1][1] == "Detailed storybook animal photo"       # not named after just one of them
    assert [grouping.named_subject(p) for p in prompts] == ["Badger", "Otter", "Heron", "Hedgehog"]


@pytest.mark.parametrize("name,expected", [
    ("people/jane_doe_face.png [input]", "Jane Doe"), ("ComfyUI_00012_.png", None), ("image (3).png", None), ("IMG_2931.jpg", None),
    ("0f3a9c1e5b7d2468a0c1e5b7d2468a0c.png", None), ("Screenshot 2026-08-01 at 9.15.02 AM.png", None)])
def test_subject_from_source_name(name, expected):
    assert grouping.source_stem(name) == expected


@pytest.mark.skipif(not SAMPLES.is_dir(), reason="public samples not downloaded")
def test_public_samples():
    files = [p for p in SAMPLES.iterdir() if p.suffix in (".png", ".webp")]
    assert files
    for p in files:
        r = workflow.parse(workflow.read_embedded(p)["prompt"], p.name)
        assert r["positive_prompt"] and r["model_name"] and r["seed"] is not None, p.name
        assert r["negative_prompt"] != r["positive_prompt"], p.name


def test_hostile_graphs_finish_quickly():
    import time
    g = {str(n): {"class_type": "StringConcatenate", "inputs": {"string_a": [str(n + 1), 0], "string_b": [str(n + 1), 0], "delimiter": ""}} for n in range(30)}
    g["30"] = {"class_type": "PrimitiveString", "inputs": {"value": "x" * 1000}}
    g["40"] = {"class_type": "CLIPTextEncode", "inputs": {"text": ["12", 0]}}
    g["41"] = {"class_type": "KSampler", "inputs": {"positive": ["40", 0], "latent_image": ["42", 0], "seed": 1}}
    started = time.monotonic()
    assert len(workflow.parse(g, "a.png")["positive_prompt"]) == workflow.MAX_PROMPT
    g["30"]["inputs"] = {"text": ["0", 0]}  # a loop
    workflow.parse(g, "a.png")
    grouping.short_label("<" * 200_000)
    assert time.monotonic() - started < 2


def test_compressed_metadata_is_limited(tmp_path):
    import struct
    import zlib
    def chunk(kind, data):
        return struct.pack(">I4s", len(data), kind) + data + b"0000"
    bomb = zlib.compress(b" " * (workflow.MAX_TEXT * 4))
    f = tmp_path / "a.png"
    f.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">II", 5, 6) + b"\0" * 5)
                  + chunk(b"zTXt", b"other\0\0" + bomb) + chunk(b"tEXt", b'prompt\0{"1": 2}') + chunk(b"zTXt", b"workflow\0\0" + bomb)
                  + chunk(b"zTXt", b"prompt\0\0" + bomb) + chunk(b"IEND", b""))
    w, h, text = workflow._png_text(f)
    assert (w, h) == (5, 6) and text["prompt"] == '{"1": 2}' and sum(map(len, text.values())) <= workflow.MAX_TEXT


def test_huge_names_and_many_text_nodes_stay_cheap():
    import time
    long = "a" * 2_000_000
    g = {str(n): {"class_type": "PrimitiveString", "inputs": {"value": "x" * 150_000}} for n in range(200)}
    g |= {f"s{n}": {"class_type": "SaveImage", "inputs": {"filename_prefix": [str(n), 0], "images": ["k", 0]}} for n in range(200)}
    g["k"] = {"class_type": "KSampler" + long, "inputs": {"model": long + ".safetensors", "prompt": "a fox", "latent_image": ["1", 0]}, "_meta": {"title": long}}
    started = time.monotonic()
    graph = workflow.Graph(g)
    for n in range(200):
        graph.text([str(n), 0])
    assert sum(len(t or "") for t in graph._texts.values()) <= workflow.MAX_ALL_TEXT + workflow.MAX_PROMPT
    assert workflow.parse(g, "a.png")["positive_prompt"] == "a fox"
    assert len(workflow.Graph({str(n): {"class_type": "X"} for n in range(9000)}).nodes) == workflow.MAX_NODES
    assert time.monotonic() - started < 2


def test_damaged_compressed_text_uses_up_the_budget(tmp_path):
    import struct
    import zlib
    def chunk(kind, data):
        return struct.pack(">I4s", len(data), kind) + data + b"0000"
    broken = zlib.compress(b" " * 5_000_000)[:-4] + b"\0\0\0\0"  # unpacks fully, then fails its checksum
    f = tmp_path / "a.png"
    f.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"zTXt", b"prompt\0\0" + broken) + chunk(b"tEXt", b"workflow\0{}") + chunk(b"IEND", b""))
    assert workflow._png_text(f)[2] == {}


def test_tangled_graph_is_given_up_on_quickly():
    import time
    layers = {f"{a}.{b}": {"class_type": "Mix", "inputs": {f"i{c}": [f"{a + 1}.{c}", 0] for c in range(40)}} for a in range(40) for b in range(40)}
    saves = {f"s{n}": {"class_type": "SaveImage", "inputs": {"images": ["0.0", 0], "filename_prefix": "a"}} for n in range(3000)}
    started = time.monotonic()
    with pytest.raises(ValueError):
        workflow.parse(layers | saves, "a.png")
    assert time.monotonic() - started < 5


def test_public_samples_stay_far_below_the_limits():
    for p in SAMPLES.iterdir() if SAMPLES.is_dir() else ():
        if p.suffix in (".png", ".webp"):
            seen = []
            real = workflow.Graph
            class Counted(real):
                def __init__(self, prompt):
                    super().__init__(prompt)
                    seen.append(self)
            workflow.Graph = Counted
            try:
                workflow.parse(workflow.read_embedded(p)["prompt"], p.name)
            finally:
                workflow.Graph = real
            assert seen[0]._lookups < workflow.MAX_LOOKUPS / 100, p.name


def test_huge_values_where_a_node_id_belongs_stay_cheap():
    import time
    big = [[0] * 1_000_000, 0]
    g = {f"s{n}": {"class_type": "SaveImage", "inputs": {"images": ["k", 0], "filename_prefix": "a"}} for n in range(3000)}
    g["k"] = {"class_type": "KSampler", "inputs": {"model": big, "positive": big, "latent_image": big, "seed": 1}}
    deep = []
    for _ in range(500):
        deep = [deep]
    g["d"] = {"class_type": "X", "inputs": {"v": deep}}
    started = time.monotonic()
    graph = workflow.Graph(g)
    assert len(graph.nodes["k"]["inputs"]["model"][0]) == workflow.MAX_ENTRIES
    assert graph.link(big) is None and graph.link(["k", 0]) == "k"
    workflow.parse(g, "a.png")
    assert time.monotonic() - started < 2


def test_labels_that_are_not_text_are_ignored():
    nested = [[["x"] * 900] * 900]
    g = swap_graph()
    g["odd"] = {"class_type": nested, "inputs": {}}
    g["empty"] = {"class_type": "", "inputs": {}}
    first = next(iter(g))
    g[first]["_meta"] = {"title": nested}
    graph = workflow.Graph(g)
    assert "odd" not in graph.nodes and "empty" not in graph.nodes and graph.title(first) == ""


def test_whole_workflow_has_a_value_limit():
    g = {str(n): {"class_type": "X", "inputs": {str(k): 0 for k in range(900)}} for n in range(300)}
    with pytest.raises(ValueError):
        workflow.Graph(g)


def _hostile():
    save = lambda src: {"class_type": "SaveImage", "inputs": {"images": [src, 0], "filename_prefix": "zzz"}}
    yield "nested class shared by saves", {"k": {"class_type": [[["x"] * 900] * 900], "inputs": {}}} | {f"s{n}": save("k") for n in range(4900)}
    yield "slow names", {str(n): {"class_type": "save" * 250, "_meta": {"title": "load image" * 100}, "inputs": {"images": [str(n + 1), 0]}} for n in range(4900)}
    chain = {str(n): {"class_type": "ModelPatch", "inputs": {"model": [str(n + 1), 0]} | {f"vae{k}": f"{n}.{k}.safetensors" for k in range(35)}} for n in range(4900)}
    yield "many models", chain | {"g": {"class_type": "KSampler", "inputs": {"model": ["0", 0], "latent_image": 1}}, "s": save("g")}
    yield "many saves on a chain", {str(n): {"class_type": "loadimage" * 20, "inputs": {"a": [str(n + 1), 0]}} for n in range(2000)} | {f"s{n}": save("0") for n in range(2900)}
    yield "many swaps", {str(n): {"class_type": "ReActor", "inputs": {"source_image": [str(n + 1), 0]}} for n in range(4900)}


@pytest.mark.parametrize("graph", [pytest.param(g, id=name) for name, g in _hostile()])
def test_hostile_shapes_end_in_time(graph):
    import time
    started = time.monotonic()
    try:
        workflow.parse(graph, "a.png")
    except ValueError:
        pass
    assert time.monotonic() - started < workflow.MAX_SECONDS + 2


def test_oversized_metadata_in_other_formats_is_ignored():
    assert workflow._loads('{"a": "' + "x" * workflow.MAX_TEXT + '"}') is None


def test_prompt_that_asks_to_keep_a_face():
    for text in ("Put the man on a boat, keep his face the same.", "A chef. Do not change the facial features.", "The face stays identical to the photo"):
        assert workflow.wants_likeness(text, 1) and not workflow.wants_likeness(text, 0)
    for text in ("A clock face on a tower", "Keep the bicycle red. A smiling face.", "", None):
        assert not workflow.wants_likeness(text, 1)
