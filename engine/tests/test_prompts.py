"""Prompts from images, workflows filled with them, and handing those to ComfyUI. The ComfyUI here is a pretend one on this Mac."""
import io
import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest
from conftest import make_png, swap_graph
from PIL import Image, PngImagePlugin
from test_analysis import MODEL, fake  # noqa: F401  (a fixture)
from test_library import scan

from imageorg import cli, comfy, common, recipes, remix, workflow
from imageorg.analysis import describe
from imageorg.common import EngineError

NEW = "A man in a blue boat"
DESCRIBED = {"style": "A candid film photo", "character": "A tall woman with short red hair.", "clothing": "none", "setting": "A sunny beach",
             "composition": "", "lighting": "Low warm sun from the left", "look": "Soft grain"}


# ---------- writing ----------

@pytest.fixture
def picture(tmp_path):
    return make_png(tmp_path / "out/swap_1.png", swap_graph())


def test_a_description_has_every_part_and_stays_one_text(picture, fake):
    fake.replies = [DESCRIBED]
    assert describe.write(picture, MODEL, "text", "sentences") == \
        "A candid film photo. A tall woman with short red hair. A sunny beach. Low warm sun from the left. Soft grain."
    (chat,) = fake.chats
    assert len(chat["messages"][1]["images"]) == 1 and "sunny beach" not in json.dumps(chat["messages"])  # it isn't told the old prompt


def test_tags_are_not_repeated(picture, fake):
    fake.replies = [{**DESCRIBED, "setting": "beach, sunny\nwaves", "look": "sunny, soft grain."}]
    assert describe.write(picture, MODEL, "text", "tags").endswith("beach, sunny, waves, Low warm sun from the left, soft grain")


def test_an_edit_names_what_goes_what_comes_and_what_stays(picture, fake):
    fake.replies = [{"now": "the sunny beach", "new": "a snowy street at night.", "keep": "Keep her face and pose", "blend": "match the light"}]
    assert describe.write(picture, MODEL, "edit", "instruction", "background", wish="a snowy street") == \
        "Replace the sunny beach with a snowy street at night. Keep her face and pose exactly the same. Match the light."
    asked = fake.chats[0]["messages"][1]["content"]
    assert "the background" in asked and "a snowy street" in asked


@pytest.mark.parametrize("change", [{"wish": " "}, {"replace": "item"}, {"replace": ""}, {"style": "poem"}, {"mode": "video"}])
def test_an_unclear_edit_is_never_asked(picture, fake, change):
    with pytest.raises(EngineError):
        describe.write(picture, MODEL, **{"mode": "edit", "style": "instruction", "replace": "clothing", "wish": "a red coat", **change})
    assert not fake.chats


@pytest.mark.parametrize("reply", ["no JSON", {"now": "", "new": ""}, {}])
def test_a_useless_answer_is_no_prompt(picture, fake, reply):
    fake.replies = [reply]
    for mode, style, more in (("edit", "instruction", {"replace": "clothing", "wish": "a coat"}), ("text", "sentences", {})):
        with pytest.raises(EngineError, match="No prompt was written"):
            describe.write(picture, MODEL, mode, style, **more)


# ---------- filling in ----------

def editor_for(graph, **changes):
    """What ComfyUI's window would have saved: the same nodes, with their typed values in a list."""
    nodes = [{"id": int(k), "type": n["class_type"], "widgets_values": [v for v in n["inputs"].values() if not isinstance(v, list)]} for k, n in graph.items()]
    return json.dumps({"nodes": nodes, "version": 0.4, **changes})


def fill(graph, editor=None, filename="swap_1.png"):
    return remix.Remix(json.dumps(graph), editor or editor_for(graph), filename)


def values(editor, node):
    return next(n for n in json.loads(editor)["nodes"] if n["id"] == node)["widgets_values"]


def test_the_prompt_goes_where_the_old_one_was_and_nothing_else_changes():
    graph = swap_graph()
    work = fill(graph)
    work.set_prompt(NEW)
    done = work.texts()
    api = json.loads(done["api"])
    assert workflow.parse(api, "swap_1.png")["positive_prompt"] == NEW
    assert {k for k in graph if api[k] != graph[k]} == {"6"} and api["6"]["inputs"]["image1"] == ["4", 0]
    assert values(done["editor"], 5) == [NEW]  # typed in another node, which stays linked in the editor
    assert done["editor"].count(NEW) == 1


def test_the_image_goes_to_the_body_and_never_to_the_face_unless_chosen():
    work = fill(swap_graph())
    assert [s["file"] for s in work.slots()] == ["beach-pose.jpg", "jane_doe_face.png"]
    work.set_image(work.slot(None), "mine.png")
    done = work.texts()
    assert json.loads(done["api"])["4"]["inputs"]["image"] == "mine.png" and values(done["editor"], 4) == ["mine.png"]
    assert json.loads(done["api"])["3"]["inputs"]["image"] == "jane_doe_face.png"
    assert work.slot("3") == "3"
    with pytest.raises(EngineError, match="no input image|takes no"):
        work.slot("99")


def test_both_texts_of_flux_and_a_second_pass_are_filled():
    graph = swap_graph()
    graph["6"] = {"class_type": "CLIPTextEncodeFlux", "inputs": {"clip_l": "beach", "t5xxl": "A woman on a beach", "guidance": 3.5}}
    graph["30"] = {"class_type": "CLIPTextEncodeFlux", "inputs": {"clip_l": "beach", "t5xxl": "A woman on a beach", "guidance": 3.5}}
    graph["31"] = {**graph["10"], "inputs": {**graph["10"]["inputs"], "positive": ["30", 0], "latent_image": ["10", 0]}}
    graph["12"]["inputs"]["samples"] = ["31", 0]
    work = fill(graph)
    work.set_prompt(NEW)
    api = json.loads(work.texts()["api"])
    assert [api[n]["inputs"][k] for n in ("6", "30") for k in ("clip_l", "t5xxl")] == [NEW] * 4
    assert values(work.texts()["editor"], 30) == [NEW, NEW, 3.5]


def test_joined_and_switched_texts():
    graph = swap_graph()
    graph["40"] = {"class_type": "StringConcatenate", "inputs": {"string_a": "photo of", "string_b": ["41", 0], "delimiter": " "}}
    graph["41"] = {"class_type": "ComfySwitchNode", "inputs": {"switch": False, "on_true": "not used at all", "on_false": ["5", 0]}}
    graph["6"]["inputs"]["prompt"] = ["40", 0]
    work = fill(graph)
    work.set_prompt(NEW)
    editor = work.texts()["editor"]
    assert values(editor, 5) == [NEW] and values(editor, 40) == ["", " "] and values(editor, 41) == [False, "not used at all"]


def test_a_text_another_model_rewrites_is_run_but_not_shown_in_the_editor():
    graph = swap_graph()
    graph["40"] = {"class_type": "OllamaGenerate", "inputs": {"prompt": ["5", 0]}}
    graph["6"]["inputs"]["prompt"] = ["40", 0]
    work = fill(graph)
    work.set_prompt(NEW)
    done = work.texts()
    assert json.loads(done["api"])["6"]["inputs"]["prompt"] == NEW and done["editor"] is None


def test_a_prompt_inside_a_subgraph():
    graph = {("50:5" if k == "5" else "50:6" if k == "6" else k): v for k, v in swap_graph().items()}
    text = json.dumps(graph).replace('["6", 0]', '["50:6", 0]').replace('["5", 0]', '["50:5", 0]')
    prompt = graph["50:5"]["inputs"]["value"]
    for outside, inside in (([prompt], [""]), ([], [prompt])):  # the value can be shown on the subgraph's own node instead
        editor = {"nodes": [{"id": 50, "type": "sub", "widgets_values": outside}],
                  "definitions": {"subgraphs": [{"id": "sub", "nodes": [{"id": 5, "type": "PrimitiveStringMultiline", "widgets_values": inside}]}]}}
        work = remix.Remix(text, json.dumps(editor), "swap_1.png")
        work.set_prompt(NEW)
        assert work.texts()["editor"].count(NEW) == 1


def test_a_new_seed_also_behind_a_link():
    graph = swap_graph()
    graph["10"]["inputs"]["noise_seed"] = ["20", 0]
    for g, node, key in ((swap_graph(), "10", "noise_seed"), (graph, "20", "value")):
        work = fill(g)
        work.new_seed()
        api = json.loads(work.texts()["api"])
        assert api[node]["inputs"][key] > 100 and api[node]["inputs"][key] in values(work.texts()["editor"], int(node))


@pytest.mark.parametrize("api, editor", [(None, None), ("{}", None), ("[1]", "{}"), (json.dumps({"1": {"class_type": "LoadImage", "inputs": {"image": "a.png"}}}), None)])
def test_files_without_a_usable_workflow_say_so(api, editor):
    with pytest.raises(EngineError):
        remix.Remix(api, editor, "a.png").set_prompt(NEW)


@pytest.mark.parametrize("editor", ['{"nodes": 5}', '{"nodes": [1, null, {"id": 5}]}', '{"nodes": [{"id": 5, "widgets_values": 3}], "definitions": 7}', "nonsense"])
def test_an_odd_editor_file_is_left_out(editor):
    work = remix.Remix(json.dumps(swap_graph()), editor, "swap_1.png")
    work.set_prompt(NEW)
    assert work.texts()["editor"] is None


# ---------- ComfyUI ----------

class FakeComfy:
    def __init__(self):
        self.saved, self.jobs, self.uploads, self.asked, self.answers = {}, [], [], [], {}
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def send(self, status, body, **headers):
                data = json.dumps(body).encode()
                self.send_response(status)
                for k, v in headers.items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def answer(self):
                fake.asked.append(self.path)
                path = self.path.partition("?")[0]
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                if path in fake.answers:
                    status, answer, headers = (*fake.answers[path], {})[:3]
                    return self.send(status, answer, **headers)
                if path == "/api/system_stats":
                    return self.send(200, {"system": {"comfyui_version": "0.50.0"}, "devices": []})
                if path == "/api/upload/image":
                    fake.uploads.append(body)
                    return self.send(200, {"name": body.split(b'filename="')[1].split(b'"')[0].decode(), "subfolder": "", "type": "input"})
                if path.startswith("/api/userdata/"):
                    if path in fake.saved:
                        return self.send(409, "File already exists")
                    fake.saved[path] = json.loads(body)
                    return self.send(200, "ok")
                if path == "/api/prompt":
                    fake.jobs.append(json.loads(body))
                    return self.send(200, {"prompt_id": "p1", "number": 1, "node_errors": {}})
                self.send(404, {})

            do_GET = do_POST = answer

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()


@pytest.fixture
def server():
    s = FakeComfy()
    yield s
    s.server.shutdown()
    s.server.server_close()


@pytest.fixture
def ask(conn, tmp_path, events, monkeypatch):
    """Runs a command as the app does, with its question on standard input."""
    where = conn.execute("PRAGMA database_list").fetchone()["file"]

    def run(*command, **request):
        monkeypatch.setattr(common, "_read_keys", lambda wait: {"request": json.dumps(request)})
        code = cli.main(["--db", where, *command])
        last = events()[-1]
        assert last["event"] == ("error" if code else "result")
        return last["message"] if code else last
    return run


@pytest.fixture
def image(conn, tmp_path):
    graph = swap_graph()
    info = PngImagePlugin.PngInfo()
    info.add_text("prompt", json.dumps(graph))
    info.add_text("workflow", editor_for(graph))
    (tmp_path / "out").mkdir()
    Image.new("RGB", (64, 48), (120, 60, 30)).save(tmp_path / "out/swap_1.png", pnginfo=info)
    scan(conn, tmp_path / "out")
    return conn.execute("SELECT id FROM images").fetchone()[0]


@pytest.mark.parametrize("typed, tidy", [("localhost:8188", "http://127.0.0.1:8188"), (" 192.168.1.20 ", "http://192.168.1.20:8188"),
                                         ("https://name.example.net/", "https://name.example.net"), ("[::1]:9000", "http://[::1]:9000"),
                                         ("http://studio.local:8000/comfy/", "http://studio.local:8000/comfy")])
def test_addresses(typed, tidy):
    assert comfy.address(typed) == tidy
    assert comfy.is_here(tidy) == ("127.0" in tidy or "::1" in tidy)


@pytest.mark.parametrize("typed", ["", "ftp://a", "file:///etc", "http://me:secret@a.net", "http://a.net:port", "a b", "https://a.net/?token=1"])
def test_wrong_addresses(typed):
    with pytest.raises(EngineError):
        comfy.address(typed)


def test_a_running_comfyui_is_found(ask, server, monkeypatch):
    monkeypatch.setattr(comfy, "HERE", ("http://127.0.0.1:1", server.url))
    assert ask("comfy")["found"] == [{"address": server.url, "version": "0.50.0", "here": True}]
    assert ask("comfy", address=server.url.removeprefix("http://"))["found"][0]["address"] == server.url
    server.answers["/api/system_stats"] = (200, {"something": "else"})
    assert ask("comfy")["found"] == [] and "isn't ComfyUI" in ask("comfy", address=server.url)


def test_run_now_sends_the_filled_workflow_and_only_the_pixels(ask, image, server):
    result = ask("workflow", "run", image_id=image, prompt=f" {NEW} ", uses_image=True, address=server.url)
    assert result["prompt_id"] == "p1" and result["partly"] is None
    (job,), (sent,) = server.jobs, server.uploads
    name = job["prompt"]["4"]["inputs"]["image"]
    assert name.startswith("comfy-output-org-") and name.encode() in sent
    picture = Image.open(io.BytesIO(sent[sent.index(b"\x89PNG"):]))
    assert picture.size == (64, 48) and not picture.info and b"beach" not in sent and b"swap_1" not in sent
    assert job["prompt"]["6"]["inputs"]["prompt"] == NEW and job["prompt"]["10"]["inputs"]["noise_seed"] != 7
    assert NEW in json.dumps(job["extra_data"]["extra_pnginfo"]["workflow"])


def test_saving_never_runs_and_never_replaces(ask, image, server):
    names = [ask("workflow", "save", image_id=image, prompt=NEW, address=server.url)["name"] for _ in range(2)]
    assert names == ["swap_1 new prompt", "swap_1 new prompt 2"] and not server.jobs and not server.uploads
    assert set(server.saved) == {f"/api/userdata/workflows%2Fswap_1%20new%20prompt{n}.json" for n in ("", "%202")}


def test_nothing_leaves_this_mac_without_a_yes(ask, image, monkeypatch):
    monkeypatch.setattr(comfy, "_call", lambda *a, **k: pytest.fail("contacted"))
    for action in ("save", "run"):
        assert "weren't asked" in ask("workflow", action, image_id=image, prompt=NEW, uses_image=True, address="192.168.1.20:8188")
        # a yes for the prompt is none for the image
        assert "image would leave" in ask("workflow", action, image_id=image, prompt=NEW, uses_image=True, may_leave=True, address="192.168.1.20:8188")


def test_a_redirect_is_not_followed(ask, image, server):
    server.answers["/api/prompt"] = (302, {}, {"Location": "http://127.0.0.1:1/elsewhere"})
    assert "error 302" in ask("workflow", "run", image_id=image, prompt=NEW, address=server.url)


def test_what_is_missing_in_comfyui_is_named(ask, image, server):
    missing = {"1": {"class_type": "UnetLoaderGGUF", "errors": [{"type": "value_not_in_list", "message": "Value not in list", "extra_info": {"received_value": "big.gguf"}}]}}
    server.answers["/api/prompt"] = (400, {"error": {"message": "Prompt outputs failed validation"}, "node_errors": missing})
    assert "“big.gguf” isn't there (UnetLoaderGGUF)." in ask("workflow", "run", image_id=image, prompt=NEW, address=server.url)
    server.answers["/api/prompt"] = (400, {"error": {"message": "Node 'Odd' not found"}, "node_errors": []})
    assert "Node 'Odd' not found" in ask("workflow", "run", image_id=image, prompt=NEW, address=server.url)
    server.answers["/api/prompt"] = (200, {"prompt_id": "p2", "node_errors": missing})
    assert "big.gguf" in ask("workflow", "run", image_id=image, prompt=NEW, address=server.url)["partly"]
    server.answers["/api/prompt"] = (401, {})
    assert "asks for a login" in ask("workflow", "run", image_id=image, prompt=NEW, address=server.url)


def test_export_and_look(ask, conn, image, tmp_path):
    look = ask("workflow", "look", image_id=image)
    assert look["opens"] and [s["role"] for s in look["slots"]] == ["body", "face"]
    done = ask("workflow", "export", image_id=image, prompt=NEW, uses_image=True)
    assert json.loads(done["api"])["4"]["inputs"]["image"] == "swap_1.png" and NEW in done["editor"] and done["name"] == "swap_1 new prompt"
    assert "no prompt yet" in ask("workflow", "export", image_id=image, prompt=" ")
    # A recipe lends its workflow, also to an image that has none, and after its own image is gone.
    recipes.save(conn, [image], lambda: False)
    make_png(tmp_path / "out/bare.png", color=(1, 2, 3))
    scan(conn, tmp_path / "out")
    (tmp_path / "out/swap_1.png").unlink()
    bare = conn.execute("SELECT id FROM images WHERE filename='bare.png'").fetchone()[0]
    recipe = conn.execute("SELECT id FROM recipes").fetchone()[0]
    assert "no workflow" in ask("workflow", "look", image_id=bare)
    done = ask("workflow", "export", image_id=bare, recipe_id=recipe, prompt=NEW, uses_image=True)
    assert json.loads(done["api"])["4"]["inputs"]["image"] == "bare.png"
    assert "no longer where it was" in ask("workflow", "look", image_id=image)


def test_describe_as_the_app_asks(ask, conn, image, fake):
    conn.execute("INSERT OR REPLACE INTO settings VALUES ('vision_model', ?)", (MODEL,))
    fake.replies = [DESCRIBED]
    assert ask("describe", image_id=image, mode="text", style="sentences")["prompt"].startswith("A candid film photo.")
    assert "Say what to replace" in ask("describe", image_id=image, mode="edit", style="instruction", replace="background")
    assert "no longer where it was" in ask("describe", image_id=999, mode="text", style="sentences")
