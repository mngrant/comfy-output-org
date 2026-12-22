"""Group similar prompts and derive a readable subject for each image."""
from __future__ import annotations

import re
from collections import Counter
from pathlib import PurePath

STOP = set("a an the of in on at to for with and or but by from as is are be was were it its this that these those her his "
           "she he they them their you your i my me we our into onto over under very".split())
QUALITY = re.compile(
    r"\b(masterpiece|(?:master|top|best|high|highest|good) quality|highly detailed|ultra[- ]?(?:realistic|detailed|hd)|(?:photo|hyper)[- ]?realistic|"
    r"realistic|4k|8k|uhd|hdr|raw photo|professional|cinematic|sharp focus|award[- ]winning|absurdres|score_\d\w*)\b,?", re.I)
# "photo of X", "character portrait of X", "prompt for X". The part that follows names the subject.
PICTURE_OF = re.compile(
    r"\b(?:photo(?:graph)?|image|picture|portrait|shot|illustration|painting|render(?:ing)?|drawing|sketch|depiction|artwork|scene|"
    r"close[- ]?up|prompt|description|caption)\s+(?:(?:of|showing|depicting|for|about)\s+|(?=(?:a|an|the)\s))", re.I)
# Orders to a prompt-writing model, not a description of the picture.
ORDER = re.compile(r"^(?:please\s+)?(?:describe|write|generate|create|make|draw|imagine|compose|expand|rewrite|depict|show|give)\b(?:\s+me\b)?\s*", re.I)
RULE = re.compile(r"^(?:you are|you're|act as|your (?:task|job|role)|limit|do not|don't|only|output|respond|return|reply|answer|avoid|no more|maximum|max|keep)\b", re.I)
CREDIT = re.compile(r"^(?:photo\w*|art|artwork|illustration|painting|shot|directed|style|in the style)\s+(?:by|of)\b(?!\s+(?:a|an|the)\b)|^by\s", re.I)
CUT = re.compile(
    r"\s(?:with|in|on|at|by|from|for|under|inside|near|beside|against|into|through|over|during|while|who|that|which|is|are|has|and is|next to|"
    r"wearing|holding|standing|sitting|walking|running|looking|smelling|carrying|riding|flying|posing|dressed|surrounded|featuring|piloting|placing|"
    r"smiling|lying|leaning|dancing|eating|drinking|playing|fighting|floating)\s", re.I)
# Alone, these say too little to be a subject, so more of the prompt is kept.
VAGUE = set("woman man girl boy person people couple women men lady guy child kid female male model character young old adult beautiful pretty "
            "cute handsome attractive gorgeous stunning little year years".split())
TRAIL = STOP | {"along", "very", "near", "through", "over", "while", "who", "which"}
GENERIC = re.compile(
    r"^(?:image|img|pasted|clipspace|comfyui|download|unnamed|untitled|screenshot|screen shot|photo|picture|output|input|temp|"
    r"example|dsc|dscf|pxl|mvimg|z-image|flux|qwen)?[\s_\-.()\d:]*(?:at[\s\d.:]*(?:am|pm)?)?$", re.I)
HASHLIKE = re.compile(r"^(?:[0-9a-f]{16,}|[0-9a-f]{8}-[0-9a-f-]{20,}|(?=[\w-]*\d)[\w-]{28,})$", re.I)
SIMILAR = 0.55


def tokens(prompt: str) -> frozenset[str]:
    return frozenset(w for w in re.findall(r"[^\W_]+", prompt.lower()) if w not in STOP)


def _plain(prompt: str) -> str:
    text = re.sub(r"<[^<>]+>|https?://\S+", " ", prompt[:4000])  # the subject is always near the start
    for _ in range(3):  # (word:1.2) weights, which can be nested
        text = re.sub(r"\(([^():]+)(?::[\d.]+)?\)", r"\1", text)
    return QUALITY.sub(" ", text)


def _tidy(text: str, words: int) -> str:
    text = re.sub(r"^\s*(?:(?:a|an|the|this|very|some)\s+)+", "", text, flags=re.I)
    picked = re.findall(r"[^\W_][\w'’&-]*", text)[:words]
    while picked and picked[-1].lower() in TRAIL:
        picked.pop()
    label = " ".join(picked)
    return (label[:1].upper() + label[1:])[:60]


def _head(text: str) -> str:
    """'paper crane in a glass jar' -> 'Paper crane', but 'woman in a red coat' stays whole."""
    if m := CUT.search(text):
        short = _tidy(text[: m.start()], 8)
        if any(t not in VAGUE and not t.isdigit() for t in tokens(short)):
            return short
    return _tidy(text, 6)


def named_subject(prompt: str) -> str | None:
    """What a prompt says the picture is of, or None when it does not say so directly."""
    for part in re.split(r"[.\n;:!?,]", _plain(prompt)):
        if RULE.match(part.strip()):
            continue
        if (m := PICTURE_OF.search(part)) and (label := _head(part[m.end():])):
            return label
    return None


def short_label(prompt: str) -> str:
    if label := named_subject(prompt):
        return label
    parts = [p.strip() for p in re.split(r"[.\n;:!?,]", _plain(prompt))]
    useful = [p for p in parts if not RULE.match(p) and not CREDIT.match(p)]
    text = next((p for p in useful if len(tokens(p)) >= 2), None) or next((p for p in useful if p), "") or prompt.strip()
    return _head(ORDER.sub("", text))


def content_name(name: str) -> str | None:
    """The SHA-256 in a name such as Comfy Cloud's, which calls every file by a fingerprint of its contents."""
    stem = PurePath(bare_filename(name)).stem.lower()
    return stem if re.fullmatch(r"[0-9a-f]{64}", stem) else None


def bare_filename(name: str) -> str:
    """'sub/face.png [input]' -> 'face.png'"""
    return re.split(r"[\\/]", re.sub(r"\s*\[(?:input|output|temp)\]\s*$", "", name))[-1]


def is_generic(name: str) -> bool:
    return bool(GENERIC.match(PurePath(bare_filename(name)).stem))


def source_stem(name: str) -> str | None:
    """A readable name from a source filename, or None when the name says nothing."""
    stem = PurePath(bare_filename(name)).stem
    if GENERIC.match(stem) or HASHLIKE.match(stem):
        return None
    label = re.sub(r"[\s_.\-]+", " ", stem).strip()
    label = re.sub(r"\b(?:face|head|headshot|body|ref|reference|source|input|crop(?:ped)?|final|copy|v?\d{1,5})\b", " ", label, flags=re.I)
    label = re.sub(r"\s+", " ", label).strip(" ()[]")
    return label.title() if len(label) >= 2 and re.search(r"[^\W\d_]", label) else None


def _group_label(texts: list[str]) -> str:
    labels = Counter(short_label(t) for t in texts)
    label, n = labels.most_common(1)[0]
    if n * 2 <= len(texts) and len(texts) > 2:  # one template used for many subjects
        label = _tidy(ORDER.sub("", _plain(texts[0]).strip()), 6)
    return label or "Untitled prompt"


def cluster(prompts: list[tuple[int, str]]) -> dict[int, tuple[int, str]]:
    """image id -> (group id, label). The group id is the lowest image id in the group."""
    by_text: dict[str, list[int]] = {}
    for iid, text in sorted(prompts):
        by_text.setdefault(re.sub(r"\s+", " ", text).strip(), []).append(iid)
    leaders: list[tuple[frozenset[str], int, list[str], list[int]]] = []
    for text, ids in sorted(by_text.items(), key=lambda kv: kv[1][0]):
        toks = tokens(text)
        best, score = None, SIMILAR
        for lead in leaders:
            small, big = sorted((len(toks), len(lead[0])))
            if big and small / big < score:
                continue
            union = len(toks | lead[0])
            s = len(toks & lead[0]) / union if union else 1.0
            if s >= score:
                best, score = lead, s
        if best:
            best[2].append(text)
            best[3].extend(ids)
        else:
            leaders.append((toks, ids[0], [text], list(ids)))
    out, used = {}, {}
    for _, gid, texts, ids in leaders:
        label = _group_label(texts)
        n = used[label.lower()] = used.get(label.lower(), 0) + 1
        if n > 1:
            label = f"{label} ({n})"
        out.update({i: (gid, label) for i in ids})
    return out


def sources_key(sources: list[dict]) -> tuple[str | None, str | None]:
    if not sources:
        return None, None
    order = {"face": 0, "body": 1, "reference": 2, "unknown": 3}
    ranked = sorted(sources, key=lambda s: (order[s["role"]], bare_filename(s["filename"]).lower()))
    names = list(dict.fromkeys(bare_filename(s["filename"]) for s in ranked))
    key = "|".join(sorted(n.lower() for n in names))
    real = {bare_filename(s["filename"]): s.get("original") for s in ranked}
    labels = [source_stem(real[n] or n) or PurePath(real[n] or n).stem[:24] for n in names]
    return key, " + ".join(labels[:3]) + (f" + {len(labels) - 3} more" if len(labels) > 3 else "")


def subject_from_sources(sources: list[dict]) -> str | None:
    for role in ("face", "reference", "unknown"):
        for s in sources:
            if s["role"] == role and (name := source_stem(s.get("original") or s["filename"])):
                return name
    return None
