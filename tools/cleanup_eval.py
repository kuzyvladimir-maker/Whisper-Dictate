#!/usr/bin/env python3
"""Offline quality evaluation of the Gemini cleanup pass (cleaner.py).

The eval set is PRIVATE (real dictations) and must live outside the repository, e.g.
~/.local/share/whisper-dictate/eval/cleanup-eval.jsonl (chmod 600). One JSON object per
line: {"id", "bucket": short|medium|long, "context": bundle id, "input": text that the
cleaner receives, "terms": [dictionary terms] (optional), "reference": text (optional)}.
Results also contain dictation text: keep them next to the set, never in git.

    python3 tools/cleanup_eval.py run    --set SET --out RES.jsonl --variants A,C1 --runs 2
    python3 tools/cleanup_eval.py judge  --set SET --results RES.jsonl --out JUDGE.jsonl --sample 30
    python3 tools/cleanup_eval.py report --set SET --results RES.jsonl [--judge JUDGE.jsonl]
    python3 tools/cleanup_eval.py guard  --set SET --results RES.jsonl [--judge JUDGE.jsonl]

Keys come from GEMINI_API_KEY(S) / ~/.config/whisper-dictate/env via gemini_client.load_keys;
they are never printed. 429 -> the (model, key) pair cools down for retryDelay and the
request moves to another key; 402/401/403 -> the key is dropped for the session;
503 -> short backoff, at most 3 attempts. Nothing is hammered.
"""
from __future__ import annotations

import argparse
import json
import random
import re
import statistics
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from gemini_client import GeminiTextClient, load_keys  # noqa: E402
from cleanup_prompts import build_system  # noqa: E402

VARIANTS = {
    # name: (prompt, model)
    "A": ("cur", "gemini-3.5-flash-lite"),
    "B1": ("cur", "gemini-3.6-flash"),
    "B2": ("cur", "gemini-3-flash-preview"),
    "C1": ("v2", "gemini-3.5-flash-lite"),
    "C2": ("v2c", "gemini-3.5-flash-lite"),
    "C3": ("v2ctx", "gemini-3.5-flash-lite"),
    "D1": ("v2ctx", "gemini-3.6-flash"),
    "D2": ("v2ctx", "gemini-3-flash-preview"),
    "D3": ("v2ctx", "gemini-3.5-flash"),
    "E1": ("v2ctx", "gemini-3.1-flash-lite"),
    "F1": ("v3", "gemini-3.5-flash-lite"),
    "F2": ("v3", "gemini-3.6-flash"),
    "F3": ("v3", "gemini-3-flash-preview"),
    "G1": ("v3_1", "gemini-3.5-flash-lite"),
    "H1": ("v3_2", "gemini-3.5-flash-lite"),
    "G2": ("v3_1", "gemini-3.6-flash"),
}

# Thinking: minimal where supported; models that reject MINIMAL get "low".
THINKING = {"gemini-3.7-flash": "low", "gemini-3.8-flash": "low"}


def prod_deadline(text: str, base: float = 4.0) -> float:
    """Same formula as cleaner._clean_gemini."""
    return min(10.0, base + len(text.split()) / 150.0)


def load_jsonl(path: str | Path) -> list[dict]:
    with open(path, encoding="utf-8") as fh:
        return [json.loads(line) for line in fh if line.strip()]


# --------------------------------------------------------------------------------------
# Runner
# --------------------------------------------------------------------------------------
class Runner:
    def __init__(self, concurrency: int = 1, timeout: float = 30.0, min_interval: float = 1.5) -> None:
        self.min_interval = min_interval
        self.next_slot: dict[str, float] = {}
        self.client = GeminiTextClient(load_keys(), log=lambda m: None)
        if not self.client.keys:
            sys.exit("no Gemini keys (GEMINI_API_KEY in ~/.config/whisper-dictate/env)")
        self.timeout = timeout
        self.lock = threading.Lock()
        self.cool: dict[str, float] = {}
        self.dead: set[int] = set()
        self.rr = 0
        self.sem = threading.Semaphore(concurrency)

    def _key(self, model: str) -> int | None:
        with self.lock:
            n = len(self.client.keys)
            now = time.monotonic()
            for off in range(n):
                idx = (self.rr + off) % n
                if idx in self.dead or self.cool.get(f"{model}#{idx}", 0) > now:
                    continue
                self.rr = (idx + 1) % n
                return idx
        return None

    def _body(self, model: str, system: str, user: str, json_out: bool = False) -> bytes:
        body = json.loads(self.client._body(model, system, user))
        gen = body["generationConfig"]
        if model in THINKING:
            gen["thinkingConfig"] = {"thinkingLevel": THINKING[model]}
        if json_out:
            gen["responseMimeType"] = "application/json"
        return json.dumps(body, ensure_ascii=False).encode("utf-8")

    def call(self, model: str, system: str, user: str, json_out: bool = False) -> dict:
        body = self._body(model, system, user, json_out)
        t_start = time.monotonic()
        tries, last = 0, ""
        with self.sem:
            # Pacing: at most one request per `min_interval` per model, so the eval never
            # eats the free-tier RPM the running app needs.
            with self.lock:
                wait_s = self.next_slot.get(model, 0) - time.monotonic()
                self.next_slot[model] = max(time.monotonic(), self.next_slot.get(model, 0)) + self.min_interval
            if wait_s > 0:
                time.sleep(wait_s)
            t_start = time.monotonic()
            while tries < 8 and time.monotonic() - t_start < 120:
                idx = self._key(model)
                if idx is None:
                    with self.lock:
                        waits = [v for k, v in self.cool.items() if k.startswith(model + "#")]
                    if len(self.dead) >= len(self.client.keys):
                        return {"ok": False, "error": "no usable keys"}
                    time.sleep(max(1.0, min(30.0, (min(waits) - time.monotonic()) if waits else 2.0)))
                    continue
                tries += 1
                t0 = time.monotonic()
                try:
                    status, payload = self.client._post(model, self.client.keys[idx], body, self.timeout)
                except Exception as exc:  # timeout / network
                    last = f"exc {type(exc).__name__}"
                    continue
                lat = time.monotonic() - t0
                err = payload.get("error") or {}
                if status == 200:
                    out, finish = self.client._parse(payload)
                    usage = payload.get("usageMetadata") or {}
                    return {"ok": True, "text": out.strip(), "finish": finish, "latency": round(lat, 3),
                            "total": round(time.monotonic() - t_start, 3), "tries": tries,
                            "out_tokens": usage.get("candidatesTokenCount"),
                            "in_tokens": usage.get("promptTokenCount"),
                            "thought_tokens": usage.get("thoughtsTokenCount", 0)}
                last = f"{status}"
                if status == 429:
                    delay = self.client._retry_delay(err) or 30.0
                    if "PerDay" in json.dumps(err):
                        delay = 3600.0
                    with self.lock:
                        self.cool[f"{model}#{idx}"] = time.monotonic() + delay
                elif status in (401, 402, 403):
                    with self.lock:
                        self.dead.add(idx)
                elif status == 503 or status >= 500:
                    time.sleep(2.0 * tries)
                else:
                    return {"ok": False, "error": f"{status} {str(err.get('message'))[:120]}"}
        return {"ok": False, "error": f"gave up ({last})", "tries": tries,
                "total": round(time.monotonic() - t_start, 3)}


def cmd_run(args) -> None:
    rows = load_jsonl(args.set)
    if args.limit:
        rows = rows[: args.limit]
    names = args.variants.split(",")
    done: set[tuple] = set()
    out_path = Path(args.out)
    if out_path.exists():
        for r in load_jsonl(out_path):
            if r.get("ok"):
                done.add((r["variant"], r["id"], r["run"]))
    runner = Runner(args.concurrency, min_interval=args.interval)
    jobs = [(v, row, run) for run in range(1, args.runs + 1) for v in names for row in rows
            if (v, row["id"], run) not in done]
    random.Random(1).shuffle(jobs)  # spread variants/models over time
    print(f"{len(jobs)} requests", file=sys.stderr)
    fh = open(out_path, "a", encoding="utf-8")
    out_path.chmod(0o600)

    def one(job):
        v, row, run = job
        prompt, model = VARIANTS[v]
        system = build_system(prompt, row.get("context"), row.get("terms") or [], args.mode)
        res = runner.call(model, system, f"<TRANSCRIPT>{row['input']}</TRANSCRIPT>")
        res.update({"variant": v, "prompt": prompt, "model": model, "id": row["id"], "run": run,
                    "deadline": round(prod_deadline(row["input"]), 2)})
        return res

    n = 0
    with ThreadPoolExecutor(max_workers=args.concurrency) as ex:
        for fut in as_completed([ex.submit(one, j) for j in jobs]):
            res = fut.result()
            fh.write(json.dumps(res, ensure_ascii=False) + "\n")
            fh.flush()
            n += 1
            if n % 20 == 0:
                print(f"{n}/{len(jobs)}", file=sys.stderr, flush=True)
    fh.close()


# --------------------------------------------------------------------------------------
# Automatic metrics
# --------------------------------------------------------------------------------------
_HES = r"э+|э-э|ээ+|а-а|а{3,}|м-м|м{2,}|хм+"
FILLER_PATTERNS = {
    "hesitation": rf"(?<![\w-])(?:{_HES})(?![\w-])",
    "ну": r"(?<![\w-])ну(?![\w-])",
    "вот": r"(?<![\w-])вот(?![\w-])",
    "короче": r"(?<![\w-])короче(?![\w-])",
    "типа": r"(?<![\w-])типа(?![\w-])",
    "как бы": r"(?<![\w-])как бы(?![\w-])",
    "это самое": r"(?<![\w-])это самое(?![\w-])",
    "так сказать": r"(?<![\w-])так сказать(?![\w-])",
}
FILLER_RES = {k: re.compile(v, re.I) for k, v in FILLER_PATTERNS.items()}
FILLER_WORDS = {"э", "ээ", "эээ", "аа", "ааа", "мм", "ммм", "хм", "ну", "вот", "короче", "типа",
                "значит", "нет", "точнее", "вернее", "то", "есть", "как", "бы", "это", "самое",
                "так", "сказать", "слушай", "смотри", "знаешь", "понимаешь", "имею", "виду",
                "и", "а", "в", "на"}
_NUM_STEMS = ("один", "одна", "одно", "два", "две", "три", "четыр", "пять", "шест", "семь", "восем",
              "девят", "десят", "двадц", "тридц", "сорок", "пятьд", "шестьд", "семьд", "восемьд",
              "девян", "сто", "двест", "трист", "тысяч", "милли", "милли", "перв", "втор", "трет",
              "полтор", "ноль", "нул", "проц", "точк", "одинн", "двена", "трина", "пятна")
TOKEN = re.compile(r"[a-zа-яё0-9]+", re.I)


def tokens(text: str) -> list[str]:
    return [t.lower().replace("ё", "е") for t in TOKEN.findall(text)]


def stem(tok: str) -> str:
    return tok[:5] if re.match(r"[а-я]", tok) else tok


def content(toks: list[str]) -> list[str]:
    return [t for t in toks if t not in FILLER_WORDS and not re.fullmatch(r"[эам]+", t)]


def is_number_word(tok: str) -> bool:
    return tok.isdigit() or tok.startswith(_NUM_STEMS)


def filler_counts(text: str) -> dict[str, int]:
    return {k: len(r.findall(text)) for k, r in FILLER_RES.items()}


_CYR_LAT = str.maketrans({
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ж": "zh", "з": "z",
    "и": "i", "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p",
    "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f", "х": "h", "ц": "ts", "ч": "ch",
    "ш": "sh", "щ": "sh", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
})


def _present(tok: str, out_stems: set[str], out_joined: str) -> bool:
    """A source token survives if its stem is in the output; Latin tokens (or Cyrillic
    transliterations turned into Latin, e.g. «степ бай степ» -> «step by step») also
    count when they match inside the Latin part of the output."""
    if stem(tok) in out_stems:
        return True
    latin = re.sub(r"[^a-z0-9]", "", out_joined)
    if not latin:
        return False
    probe = tok if re.match(r"[a-z]", tok) else tok.translate(_CYR_LAT)
    if len(probe) < 3:
        return probe in latin
    from difflib import SequenceMatcher
    n = len(probe)
    thresh = 0.6 if re.match(r"[a-z]", tok) else 0.72
    return any(SequenceMatcher(None, probe, latin[i:i + n]).ratio() >= thresh
               for i in range(max(1, len(latin) - n + 1)))


def _joined(out: str) -> str:
    return re.sub(r"[^a-zа-я0-9]", "", out.lower().replace("ё", "е"))


def ending_score(inp: str, out: str, k: int = 4, window: int = 15) -> float:
    """Share of the last k content tokens of the input found among the last `window`
    tokens of the output (numbers ignored). 1.0 = ending intact."""
    tail = [t for t in content(tokens(inp)) if not is_number_word(t)][-k:]
    if not tail:
        return 1.0
    otoks = tokens(out)[-window:]
    ostems, ojoined = {stem(t) for t in otoks}, "".join(otoks)
    return sum(1 for t in tail if _present(t, ostems, ojoined)) / len(tail)


def coverage(inp: str, out: str) -> float:
    """Share of distinct input content tokens that survive in the output."""
    src = {t for t in content(tokens(inp)) if not is_number_word(t)}
    if not src:
        return 1.0
    ostems, ojoined = {stem(t) for t in tokens(out)}, _joined(out)
    return sum(1 for t in src if _present(t, ostems, ojoined)) / len(src)


NUM = re.compile(r"\d+")
_DIGIT_JOIN = re.compile(r"(?<=\d)[\s.,\u00a0](?=\d)")


def numbers_lost(inp: str, out: str) -> list[str]:
    """Numbers written as digits in the input must survive verbatim (the model may turn
    words into digits or format decimals/thousands, never change digits). Both raw digit
    groups (so «8» matches «8,5») and separator-joined forms («52» matches «5.2»,
    «10000» matches «10 000») are accepted."""
    have = set(NUM.findall(out)) | set(NUM.findall(_DIGIT_JOIN.sub("", out)))
    return [n for n in NUM.findall(_DIGIT_JOIN.sub("", inp)) if n not in have]


def novelty(inp: str, out: str, terms: list[str] | None = None) -> tuple[int, float]:
    """Output content stems absent from the input (and from dictionary terms)."""
    src = {stem(t) for t in tokens(inp)}
    for term in terms or []:
        src.update(stem(t) for t in tokens(term))
    cont = [t for t in content(tokens(out)) if not is_number_word(t)]
    # Latin words are often transliterations fixed by the dictionary: don't count them.
    new = [t for t in cont if stem(t) not in src and not re.match(r"[a-z]", t)]
    return len(new), (len(new) / len(cont) if cont else 0.0)


def paragraphs(text: str) -> int:
    return len([p for p in re.split(r"\n\s*\n", text.strip()) if p.strip()])


def has_list(text: str) -> bool:
    return bool(re.search(r"(?m)^\s*(?:\d+[.)]|[-•—])\s+\S", text))


def pct(values: list[float], q: float) -> float:
    if not values:
        return float("nan")
    s = sorted(values)
    return s[min(len(s) - 1, int(round(q * (len(s) - 1))))]


def metrics_for(row: dict, res: dict) -> dict:
    inp, out = row["input"], res.get("text", "")
    n_new, r_new = novelty(inp, out, row.get("terms"))
    return {
        "ending": ending_score(inp, out),
        "coverage": coverage(inp, out),
        "novel_n": n_new,
        "novel_r": r_new,
        "numbers_lost": numbers_lost(inp, out),
        "len_ratio": len(out) / max(1, len(inp)),
        "fillers": filler_counts(out),
        "paragraphs": paragraphs(out),
        "list": has_list(out),
        "words_in": len(inp.split()),
    }


def cmd_report(args) -> None:
    rows = {r["id"]: r for r in load_jsonl(args.set)}
    results = [r for r in load_jsonl(args.results) if r["id"] in rows]
    judge = {}
    if args.judge:
        for j in load_jsonl(args.judge):
            judge[(j["variant"], j["id"])] = j
    by_v: dict[str, list[dict]] = {}
    for r in results:
        by_v.setdefault(r["variant"], []).append(r)
    in_fill = sum(sum(filler_counts(r["input"]).values()) for r in rows.values())
    in_words = sum(len(r["input"].split()) for r in rows.values())
    print(f"set: {len(rows)} records, input fillers {in_fill} ({100 * in_fill / in_words:.1f} per 100 words)")
    hdr = ("variant", "model", "prompt", "n", "err%", "end_lost%", "cov<0.8%", "added%", "fill/100w",
           "vot/100w", "num_changed%", "par_long", "lat_med", "lat_p90", "lat_max", "over_dl%", "same2runs%")
    print("| " + " | ".join(hdr) + " |")
    print("|" + "---|" * len(hdr))
    for v in sorted(by_v):
        rs = by_v[v]
        ok = [r for r in rs if r.get("ok") and r.get("text")]
        errs = len(rs) - len(ok)
        ms = [(r, metrics_for(rows[r["id"]], r)) for r in ok]
        end_lost = sum(1 for _, m in ms if m["ending"] < 0.5)
        low_cov = sum(1 for _, m in ms if m["coverage"] < 0.8)
        added = sum(1 for _, m in ms if m["novel_n"] >= 3 and m["novel_r"] >= 0.08)
        words_out = sum(len(r["text"].split()) for r, _ in ms) or 1
        fill = sum(sum(v2 for k, v2 in m["fillers"].items() if k != "вот") for _, m in ms)
        vot = sum(m["fillers"]["вот"] for _, m in ms)
        numc = sum(1 for _, m in ms if m["numbers_lost"])
        longs = [m["paragraphs"] for r, m in ms if rows[r["id"]]["bucket"] == "long"]
        lat = [r["latency"] for r in ok]
        over = sum(1 for r in ok if r["latency"] > r["deadline"]) + errs
        pairs: dict[str, list[str]] = {}
        for r in ok:
            pairs.setdefault(r["id"], []).append(r["text"])
        same = [len(set(t)) == 1 for t in pairs.values() if len(t) >= 2]
        model, prompt = VARIANTS.get(v, ("?", "?"))[::-1]
        print("| " + " | ".join(str(x) for x in (
            v, model, prompt, len(rs), f"{100 * errs / max(1, len(rs)):.0f}",
            f"{100 * end_lost / max(1, len(ms)):.1f}", f"{100 * low_cov / max(1, len(ms)):.1f}",
            f"{100 * added / max(1, len(ms)):.1f}", f"{100 * fill / words_out:.2f}",
            f"{100 * vot / words_out:.2f}", f"{100 * numc / max(1, len(ms)):.1f}",
            f"{statistics.mean(longs):.1f}" if longs else "-",
            f"{statistics.median(lat):.2f}" if lat else "-", f"{pct(lat, 0.9):.2f}" if lat else "-",
            f"{max(lat):.2f}" if lat else "-", f"{100 * over / max(1, len(rs)):.1f}",
            f"{100 * sum(same) / max(1, len(same)):.0f}")) + " |")
        if args.by_bucket:
            for b in ("short", "medium", "long"):
                bl = [r["latency"] for r in ok if rows[r["id"]]["bucket"] == b]
                if bl:
                    print(f"|   {b} | | | {len(bl)} | | | | | | | | | {statistics.median(bl):.2f} | "
                          f"{pct(bl, 0.9):.2f} | {max(bl):.2f} | | |")
        finishes = {r.get("finish") for r in ok} - {"STOP"}
        if finishes:
            print(f"  ! {v}: non-STOP finish reasons {finishes}")
    if any(r.get("reference") for r in rows.values()):
        # Similarity to a reference edit (e.g. what Wispr Flow produced from the same ASR text).
        from difflib import SequenceMatcher

        def sim(a: str, b: str) -> float:
            return SequenceMatcher(None, tokens(a), tokens(b), autojunk=False).ratio()

        def punct_sim(a: str, b: str) -> float:
            # Word tokens + punctuation marks: measures punctuation agreement too.
            ta = re.findall(r"\w+|[.,!?:;—«»\-]", a.lower())
            tb = re.findall(r"\w+|[.,!?:;—«»\-]", b.lower())
            return SequenceMatcher(None, ta, tb, autojunk=False).ratio()

        refs = [r for r in rows.values() if r.get("reference")]
        base = statistics.mean(sim(r["input"], r["reference"]) for r in refs)
        basep = statistics.mean(punct_sim(r["input"], r["reference"]) for r in refs)
        print(f"\nreference similarity (do-nothing baseline: words {base:.3f}, words+punct {basep:.3f})")
        print("| variant | n | words sim | words+punct sim | paragraphs out/ref (long) | fillers out/ref |")
        print("|---|---|---|---|---|---|")
        for v in sorted(by_v):
            ok = [r for r in by_v[v] if r.get("ok") and r.get("text") and rows[r["id"]].get("reference")]
            if not ok:
                continue
            s = statistics.mean(sim(r["text"], rows[r["id"]]["reference"]) for r in ok)
            sp = statistics.mean(punct_sim(r["text"], rows[r["id"]]["reference"]) for r in ok)
            lp = [(paragraphs(r["text"]), paragraphs(rows[r["id"]]["reference"])) for r in ok
                  if rows[r["id"]]["bucket"] == "long"]
            fo = sum(sum(filler_counts(r["text"]).values()) for r in ok)
            fr = sum(sum(filler_counts(rows[r["id"]]["reference"]).values()) for r in ok)
            lp_s = (f"{statistics.mean(a for a, _ in lp):.1f}/{statistics.mean(b for _, b in lp):.1f}"
                    if lp else "-")
            print(f"| {v} | {len(ok)} | {s:.3f} | {sp:.3f} | {lp_s} | {fo}/{fr} |")
    if judge:
        print("\njudge (first run, sample):")
        jh = ("variant", "n", "meaning_lost%", "ending_lost%", "added%", "answered%",
              "corr_resolved", "fillers_left/rec", "format_mean")
        print("| " + " | ".join(jh) + " |")
        print("|" + "---|" * len(jh))
        for v in sorted({k[0] for k in judge}):
            js = [j for (vv, _), j in judge.items() if vv == v]
            corr = [j for j in js if j.get("self_corrections") in ("resolved", "partial", "left")]
            res = sum(1 for j in corr if j["self_corrections"] == "resolved")
            print("| " + " | ".join(str(x) for x in (
                v, len(js),
                f"{100 * sum(bool(j.get('meaning_lost')) for j in js) / len(js):.0f}",
                f"{100 * sum(bool(j.get('ending_lost')) for j in js) / len(js):.0f}",
                f"{100 * sum(bool(j.get('added')) for j in js) / len(js):.0f}",
                f"{100 * sum(bool(j.get('answered')) for j in js) / len(js):.0f}",
                f"{res}/{len(corr)}",
                f"{statistics.mean(float(j.get('fillers_left') or 0) for j in js):.2f}",
                f"{statistics.mean(float(j.get('format') or 0) for j in js):.2f}")) + " |")


# --------------------------------------------------------------------------------------
# LLM judge (rubric) on a sample
# --------------------------------------------------------------------------------------
JUDGE_SYSTEM = """Ты — строгий проверяющий качества редактуры голосовой диктовки. Дан СЫРОЙ текст распознавания речи (русский с английскими терминами) и несколько вариантов ОТРЕДАКТИРОВАННОГО текста. Цель редактуры: убрать заминки, слова-паразиты без смысла, повторы, самопоправки; расставить пунктуацию, абзацы, списки; НЕ менять смысл, НЕ сокращать, НЕ добавлять своё, НЕ отвечать на текст.

Оцени КАЖДЫЙ вариант независимо по рубрике и верни JSON-объект {"<метка>": {...}, ...} с полями:
- meaning_lost: true, если пропала хоть одна содержательная мысль, деталь, условие или оговорка автора (удаление паразитов, повторов и отменённых самопоправкой слов — НЕ потеря).
- ending_lost: true, если потеряна или обрезана концовка (последняя мысль сырого текста отсутствует в конце).
- added: true, если добавлено что-то по смыслу, чего не было (факты, выводы, вежливость, пояснения). Исправление грамматики, пунктуации, написания терминов и числа цифрами — НЕ добавление.
- answered: true, если вариант отвечает на текст или выполняет просьбу из него вместо редактуры.
- self_corrections: "none" — в сыром тексте нет самопоправок; "resolved" — все самопоправки сведены к финальному варианту; "partial" — часть осталась; "left" — оставлены как есть.
- fillers_left: сколько пустых слов-паразитов и заминок осталось («ну», «вот» без указательного смысла, «короче», «типа», «как бы», «э-э», «ааа» и т.п.).
- format: 1–5 — пунктуация, заглавные, абзацы по смыслу (длинный текст без абзацев — не выше 3), списки при явном перечислении, числа цифрами. 5 — как у аккуратного человека, набравшего текст руками.
- note: до 12 слов, главная проблема или "ok".
Только JSON, без пояснений."""


def cmd_judge(args) -> None:
    rows = {r["id"]: r for r in load_jsonl(args.set)}
    results = [r for r in load_jsonl(args.results) if r.get("ok") and r.get("run") == 1]
    variants = args.variants.split(",") if args.variants else sorted({r["variant"] for r in results})
    by_id: dict[str, dict[str, str]] = {}
    for r in results:
        if r["variant"] in variants:
            by_id.setdefault(r["id"], {})[r["variant"]] = r["text"]
    ids = sorted(by_id)
    rnd = random.Random(args.seed)
    # Stratified sample: equal share of short / medium / long.
    sample = []
    for b in ("short", "medium", "long"):
        pool = [i for i in ids if rows[i]["bucket"] == b]
        rnd.shuffle(pool)
        sample += pool[: args.sample // 3]
    done = set()
    out_path = Path(args.out)
    if out_path.exists():
        done = {(j["variant"], j["id"]) for j in load_jsonl(out_path)}
    runner = Runner(args.concurrency, timeout=90, min_interval=4.0)
    fh = open(out_path, "a", encoding="utf-8")
    out_path.chmod(0o600)

    def one(rid):
        outs = by_id[rid]
        vs = [v for v in variants if v in outs and (v, rid) not in done]
        if not vs:
            return []
        labels = {f"X{i + 1}": v for i, v in enumerate(rnd.sample(vs, len(vs)))}
        user = f"СЫРОЙ ТЕКСТ:\n<<<\n{rows[rid]['input']}\n>>>\n\n" + "\n\n".join(
            f"ВАРИАНТ {lab}:\n<<<\n{outs[v]}\n>>>" for lab, v in labels.items())
        res = runner.call(args.judge_model, JUDGE_SYSTEM, user, json_out=True)
        if not res.get("ok"):
            print(f"judge failed for a record: {res.get('error')}", file=sys.stderr)
            return []
        try:
            data = json.loads(res["text"])
        except json.JSONDecodeError:
            return []
        out = []
        for lab, v in labels.items():
            j = data.get(lab) or {}
            j.update({"variant": v, "id": rid, "judge_model": args.judge_model})
            out.append(j)
        return out

    with ThreadPoolExecutor(max_workers=args.concurrency) as ex:
        for fut in as_completed([ex.submit(one, i) for i in sample]):
            for j in fut.result():
                fh.write(json.dumps(j, ensure_ascii=False) + "\n")
            fh.flush()
    fh.close()


# --------------------------------------------------------------------------------------
# Guard threshold sweep: false rejects on real outputs + catch rate on synthetic damage
# --------------------------------------------------------------------------------------
def guard_ok(inp: str, out: str, terms=None, end_min=0.5, cov_min=0.7, novel_max_n=4,
             novel_max_r=0.12, ratio=(0.45, 1.35), check_numbers=True) -> tuple[bool, str]:
    if not out.strip():
        return False, "empty"
    r = len(out) / max(1, len(inp))
    if not ratio[0] <= r <= ratio[1]:
        return False, "ratio"
    if len(content(tokens(inp))) >= 6 and ending_score(inp, out) < end_min:
        return False, "ending"
    if coverage(inp, out) < cov_min:
        return False, "coverage"
    if check_numbers and numbers_lost(inp, out):
        return False, "numbers"
    n, rr = novelty(inp, out, terms)
    if n > novel_max_n and rr > novel_max_r:
        return False, "novel"
    return True, ""


def damage(out: str, kind: str, rnd: random.Random) -> str:
    sents = re.split(r"(?<=[.!?…])\s+", out.strip())
    if kind == "drop_last" and len(sents) >= 2:
        return " ".join(sents[:-1])
    if kind == "cut_tail":
        words = out.split()
        return " ".join(words[: max(1, int(len(words) * 0.85))])
    if kind == "add_sentence":
        extra = rnd.choice([
            "Надеюсь, это поможет решить вопрос как можно скорее.",
            "Если будут вопросы, обязательно дайте знать, я всегда на связи.",
            "Конечно, вот отредактированный текст вашего сообщения.",
            "Спасибо большое за помощь и хорошего вам дня."])
        return out.strip() + " " + extra
    if kind == "drop_middle" and len(sents) >= 3:
        i = len(sents) // 2
        return " ".join(sents[:i] + sents[i + 1:])
    return out


def cmd_guard(args) -> None:
    rows = {r["id"]: r for r in load_jsonl(args.set)}
    results = [r for r in load_jsonl(args.results) if r.get("ok") and r.get("text") and r["id"] in rows]
    if args.variants:
        results = [r for r in results if r["variant"] in args.variants.split(",")]
    bad = set()
    if args.judge:
        for j in load_jsonl(args.judge):
            if j.get("meaning_lost") or j.get("ending_lost") or j.get("added") or j.get("answered"):
                bad.add((j["variant"], j["id"]))
    rnd = random.Random(5)
    print(f"{len(results)} real outputs, {len(bad)} judged bad (variant,id) pairs")
    configs = [
        ("current _sane (ratio 0.55-1.25 only)",
         dict(end_min=0, cov_min=0, novel_max_n=10 ** 6, ratio=(0.55, 1.25), check_numbers=False)),
        ("ratio 0.45-1.35 only",
         dict(end_min=0, cov_min=0, novel_max_n=10 ** 6, check_numbers=False)),
    ]
    for e in (0.25, 0.5, 0.75):
        for c in (0.6, 0.7, 0.8):
            for nn, nr in ((4, 0.12), (6, 0.15)):
                configs.append((f"end>={e} cov>={c} novel<={nn}|{nr}",
                                dict(end_min=e, cov_min=c, novel_max_n=nn, novel_max_r=nr)))
    print("| config | false reject % (real, judged ok/unknown) | rejected judged-bad | catch drop_last % | "
          "catch cut_tail % | catch drop_middle % | catch add_sentence % |")
    print("|---|---|---|---|---|---|---|")
    for name, cfg in configs:
        fr = tot = jb = jb_rej = 0
        catches = {k: [0, 0] for k in ("drop_last", "cut_tail", "drop_middle", "add_sentence")}
        reasons: dict[str, int] = {}
        for r in results:
            row = rows[r["id"]]
            ok, why = guard_ok(row["input"], r["text"], row.get("terms"), **cfg)
            if (r["variant"], r["id"]) in bad:
                jb += 1
                jb_rej += not ok
            else:
                tot += 1
                if not ok:
                    fr += 1
                    reasons[why] = reasons.get(why, 0) + 1
            for k in catches:
                dmg = damage(r["text"], k, rnd)
                if dmg == r["text"]:
                    continue
                catches[k][1] += 1
                catches[k][0] += not guard_ok(row["input"], dmg, row.get("terms"), **cfg)[0]
        cells = [f"{100 * fr / max(1, tot):.1f} ({fr}/{tot}; {reasons})", f"{jb_rej}/{jb}"]
        cells += [f"{100 * a / max(1, b):.0f}" for a, b in catches.values()]
        print(f"| {name} | " + " | ".join(cells) + " |")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("run")
    p.add_argument("--set", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--variants", default="A,C1")
    p.add_argument("--runs", type=int, default=2)
    p.add_argument("--mode", default="normal", choices=("normal", "email", "code"))
    p.add_argument("--concurrency", type=int, default=1,
                   help="parallel requests; 1 measures latency the way the app sees it")
    p.add_argument("--interval", type=float, default=1.5, help="min seconds between requests per model")
    p.add_argument("--limit", type=int, default=0)
    p.set_defaults(func=cmd_run)
    p = sub.add_parser("report")
    p.add_argument("--set", required=True)
    p.add_argument("--results", required=True)
    p.add_argument("--judge")
    p.add_argument("--by-bucket", action="store_true")
    p.set_defaults(func=cmd_report)
    p = sub.add_parser("judge")
    p.add_argument("--set", required=True)
    p.add_argument("--results", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--variants", default="")
    p.add_argument("--sample", type=int, default=30)
    p.add_argument("--seed", type=int, default=11)
    p.add_argument("--judge-model", default="gemini-3-flash-preview")
    p.add_argument("--concurrency", type=int, default=2)
    p.set_defaults(func=cmd_judge)
    p = sub.add_parser("guard")
    p.add_argument("--set", required=True)
    p.add_argument("--results", required=True)
    p.add_argument("--judge")
    p.add_argument("--variants", default="")
    p.set_defaults(func=cmd_guard)
    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
