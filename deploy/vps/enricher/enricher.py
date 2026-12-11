# SPDX-License-Identifier: MIT
from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime
import json
import os
import re
import sys
import threading
import time
from typing import Callable, Literal
from urllib.error import HTTPError
from urllib.parse import quote, urlencode

from enricher_http import KeepAliveJSONClient
from enricher_prompt import (
    PLACES_PROMPT,
    PLACES_PROMPT_EN,
    SYSTEM_PROMPT,
    SYSTEM_PROMPT_EN,
    _build_chat_completion_payload,
    _parse_ai_json,
    build_enriched_content,
)
from enricher_webhook import create_http_server, verify_webhook_signature

SummaryLanguage = Literal["zh-Hans", "en", "auto"]

CONTEXT_MARKER = "<!-- rewind-context-v1 -->"
PLACE_TAG = "#rewind/place"
PLACE_CACHE_SECONDS = 300.0
DEFAULT_POLL_INTERVAL_SECONDS = 5.0
DEFAULT_WEBHOOK_POLL_INTERVAL_SECONDS = 60.0
PENDING_MEMO_FILTER = 'tag in ["rewind/pending"]'
PLACE_MEMO_FILTER = 'tag in ["rewind/place"]'
FALLBACK_SCAN_MAX_PAGES = 4
PLACE_SCAN_MAX_PAGES = 10
PENDING_SCAN_MAX_PAGES = 100
FILTER_RETRY_SECONDS = 300.0
MAX_PLACES_PER_CLIP = 3
MAX_PLACE_SLUG_LENGTH = 28
MAX_ENRICH_ATTEMPTS = 5

_PLACE_REF_RE = re.compile(r"(?:project|topic|person)/[a-z0-9]+(?:-[a-z0-9]+)*")
_PLACE_HEADER_RE = re.compile(r"^> \*\*(Title|Aliases|Ref|Status):\*\*[ \t]*(.*?)[ \t]*$")
_LINK_LINE_RE = re.compile(
    r"^> \*\*Link:\*\*[ \t]+(?:supports|contradicts|answers|supersedes|derives-from)"
    r"[ \t]+`[A-Za-z0-9](?:[A-Za-z0-9-]{0,34}[A-Za-z0-9])?`(?:[ \t]+·.*)?$"
)

_FENCED_CODE_RE = re.compile(r"(`{3,}|~{3,})[\s\S]*?(?:\1|$)")
_INLINE_CODE_RE = re.compile(r"`[^`\n]+`")
_URL_RE = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://\S+")
_CONTEXT_SECTION_SPLIT_RE = re.compile(
    r"(?m)^(?=### (?:Session Opening|Page Lead|Prompt|Recent Turns)\b)"
)
_CONTEXT_LABEL_RE = re.compile(
    r"(?m)^(?:Session ID:[^\n]*|Session Title:|Step Index:[^\n]*|Turn Index:[^\n]*|Message Role:[^\n]*|Prompt:|### (?:Session Opening|Page Lead|Prompt|Recent Turns)\b|User:|Assistant:)[ \t]*"
)
_CJK_RE = re.compile(r"[\u4e00-\u9fff]")
_ASCII_WORD_RE = re.compile(r"[A-Za-z]{3,}")

_DEFAULT_HTTP_CLIENT = KeepAliveJSONClient()


def _strip_code_and_urls(text: str | None, *, strip_context_labels: bool = False) -> str:
    if not text:
        return ""
    cleaned = text.replace(CONTEXT_MARKER, " ")
    if strip_context_labels:
        cleaned = "\n".join(
            _FENCED_CODE_RE.sub(" ", part)
            for part in _CONTEXT_SECTION_SPLIT_RE.split(cleaned)
        )
    else:
        cleaned = _FENCED_CODE_RE.sub(" ", cleaned)
    cleaned = _INLINE_CODE_RE.sub(" ", cleaned)
    cleaned = _URL_RE.sub(" ", cleaned)
    if strip_context_labels:
        cleaned = _CONTEXT_LABEL_RE.sub(" ", cleaned)
    return cleaned


def _dominant_prose_lang(prose: str) -> str | None:
    cjk = len(_CJK_RE.findall(prose))
    latin = len(_ASCII_WORD_RE.findall(prose))
    if cjk == 0 and latin < 2:
        return None
    if cjk > 0 and cjk * 3 >= latin:
        return "zh-Hans"
    if latin >= 2:
        return "en"
    return "zh-Hans"


def detect_clip_language(excerpt: str, context: str | None = None) -> str:
    excerpt_lang = _dominant_prose_lang(_strip_code_and_urls(excerpt))
    if excerpt_lang is not None:
        return excerpt_lang
    context_lang = _dominant_prose_lang(_strip_code_and_urls(context, strip_context_labels=True))
    if context_lang is not None:
        return context_lang
    raw_cjk = len(_CJK_RE.findall(excerpt or ""))
    raw_latin = len(_ASCII_WORD_RE.findall(excerpt or ""))
    if raw_cjk > 0 and raw_cjk * 3 >= raw_latin:
        return "zh-Hans"
    if raw_latin >= 2:
        return "en"
    return "zh-Hans"


def resolve_summary_language(mode: str, excerpt: str, context: str | None = None) -> str:
    normalized = (mode or "").strip().lower()
    if normalized in ("zh", "zh-cn", "zh-hans"):
        return "zh-Hans"
    if normalized == "en" or normalized.startswith("en-"):
        return "en"
    if normalized in ("", "auto"):
        return detect_clip_language(excerpt, context)
    return "zh-Hans"


def resolve_poll_interval(raw_value: str | None, webhook_secret: str) -> float:
    cleaned = (raw_value or "").strip()
    if cleaned:
        return max(1.0, float(cleaned))
    if (webhook_secret or "").strip():
        return DEFAULT_WEBHOOK_POLL_INTERVAL_SECONDS
    return DEFAULT_POLL_INTERVAL_SECONDS


def parse_iso_utc(value: str | None) -> float | None:
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp() if value else None
    except ValueError:
        return None


def _strip_single_newline(text: str) -> str:
    if text.startswith("\r\n"):
        return text[2:]
    if text.startswith("\n"):
        return text[1:]
    return text


def parse_raw_memo(content: str) -> dict | None:
    first_line, sep, rest = content.partition("\n")
    tags = first_line.removesuffix("\r").split()
    if "#rewind/pending" not in tags or "#rewind/ready" in tags or "#rewind/synthesized" in tags or PLACE_TAG in tags:
        return None
    out_tags: list[str] = []
    for tok in tags:
        mapped = "#rewind/ready" if tok == "#rewind/pending" else tok
        if mapped != "#rewind/has-ctx" and mapped not in out_tags:
            out_tags.append(mapped)
    body, source_line, link_lines = rest, None, []
    if sep:
        after_blanks = re.sub(r"^(?:[ \t]*\r?\n)+", "", rest)
        cursor = after_blanks
        matched_header = False
        while True:
            raw_line, nl, after = cursor.partition("\n")
            stripped_line = raw_line.removesuffix("\r")
            if _LINK_LINE_RE.match(stripped_line):
                link_lines.append(stripped_line)
                matched_header = True
                cursor = after if nl else ""
                continue
            if stripped_line.startswith("> **Source:**"):
                source_line = stripped_line
                matched_header = True
                cursor = after if nl else ""
                continue
            break
        body = _strip_single_newline(cursor) if matched_header else _strip_single_newline(rest)
    return {
        "has_ctx": "#rewind/has-ctx" in tags,
        "ready_tag_line": " ".join(out_tags),
        "link_lines": link_lines,
        "source_line": source_line,
        "verbatim_body": body,
    }


def _place_ref(text: str) -> str | None:
    ref = text.strip().removeprefix("#").lower()
    if not _PLACE_REF_RE.fullmatch(ref) or len(ref.split("/", 1)[1]) > MAX_PLACE_SLUG_LENGTH:
        return None
    return ref


def parse_place_memo(content: str) -> dict | None:
    first_line, _, rest = content.partition("\n")
    tags = first_line.removesuffix("\r").split()
    if PLACE_TAG not in tags:
        return None
    refs = [tok[1:] for tok in tags if tok.startswith("#") and _place_ref(tok) == tok[1:]]
    if len(refs) != 1:
        return None
    headers: dict[str, str] = {}
    for line in rest.splitlines():
        if not line.strip() and not headers:
            continue
        match = _PLACE_HEADER_RE.match(line)
        if not match:
            break
        headers.setdefault(match.group(1), match.group(2))
    place = {
        "place": refs[0],
        "title": headers.get("Title", ""),
        "aliases": [a.strip() for a in headers.get("Aliases", "").split(",") if a.strip()],
        "active": headers.get("Status", "active").lower() != "archived",
    }
    if ref := headers.get("Ref"):
        place["ref"] = ref
    return place


def select_places(raw: object, vocabulary: list[dict]) -> list[str]:
    if not isinstance(raw, list):
        return []
    known = {entry["place"] for entry in vocabulary}
    chosen: list[str] = []
    for item in raw:
        ref = _place_ref(item) if isinstance(item, str) else None
        if ref in known and ref not in chosen:
            chosen.append(ref)
        if len(chosen) == MAX_PLACES_PER_CLIP:
            break
    return chosen


def append_place_tags(tag_line: str, places: list[str]) -> str:
    tokens = tag_line.split()
    present = {tok.lower() for tok in tokens}
    for ref in places:
        if f"#{ref}" not in present:
            tokens.append(f"#{ref}")
            present.add(f"#{ref}")
    return " ".join(tokens)


def _has_place_tag(tag_line: str) -> bool:
    return any(tok.startswith("#") and _place_ref(tok) for tok in tag_line.split())


def extract_context_comment(payload: dict) -> str | None:
    for comment in payload.get("memos") or payload.get("comments") or []:
        content = comment.get("content") or ""
        if content.lstrip().startswith(CONTEXT_MARKER):
            return content
    return None


def _json_req(method: str, url: str, token: str, payload: dict | None = None, timeout: float = 20.0) -> dict:
    return _DEFAULT_HTTP_CLIENT.request_json(method, url, token, payload=payload, timeout=timeout)


_ORIGINAL_JSON_REQ = _json_req


@dataclass
class EnricherService:
    memos_url: str
    memos_token: str
    ai_base_url: str
    ai_api_key: str
    ai_model: str
    webhook_secret: str = ""
    poll_interval: float = DEFAULT_POLL_INTERVAL_SECONDS
    ctx_wait_seconds: float = 15.0
    clock: Callable[[], float] = time.time
    summary_language: str = "auto"
    place_cache_seconds: float = PLACE_CACHE_SECONDS
    fallback_scan_max_pages: int = FALLBACK_SCAN_MAX_PAGES
    place_scan_max_pages: int = PLACE_SCAN_MAX_PAGES
    http_client: KeepAliveJSONClient | None = None
    _wake: threading.Event = field(default_factory=threading.Event, init=False, repr=False)
    _stop: threading.Event = field(default_factory=threading.Event, init=False, repr=False)
    _state_lock: threading.Lock = field(default_factory=threading.Lock, init=False, repr=False)
    _places_cache: tuple[float, list[dict]] | None = field(default=None, init=False, repr=False)
    _filter_disabled_until: float = field(default=0.0, init=False, repr=False)
    _failures: dict[str, tuple[str | None, int, float]] = field(default_factory=dict, init=False, repr=False)
    _http: KeepAliveJSONClient = field(init=False, repr=False)
    _owns_http: bool = field(init=False, repr=False)

    def __post_init__(self) -> None:
        self._owns_http = self.http_client is None
        self._http = self.http_client if self.http_client is not None else KeepAliveJSONClient()

    def close(self) -> None:
        if self._owns_http:
            self._http.close()

    def _req(self, method: str, url: str, token: str, payload: dict | None = None, timeout: float = 20.0) -> dict:
        if _json_req is not _ORIGINAL_JSON_REQ:
            if payload is None:
                return _json_req(method, url, token)
            return _json_req(method, url, token, payload)
        return self._http.request_json(method, url, token, payload=payload, timeout=timeout)

    def _base_url(self) -> str:
        return re.sub(r"/api(?:/v1)?(?:/memos)?$", "", self.memos_url.strip().rstrip("/"), flags=re.IGNORECASE).rstrip("/")

    def _list_pages(self, first_page_url: str, *, max_pages: int | None = None):
        url = first_page_url
        seen_tokens: set[str] = set()
        pages_fetched = 0
        while True:
            page = self._req("GET", url, self.memos_token)
            pages_fetched += 1
            yield page
            if max_pages is not None and pages_fetched >= max_pages:
                return
            page_token = page.get("nextPageToken")
            if not page_token:
                return
            if page_token in seen_tokens:
                raise ValueError("Repeated Memos pagination token")
            seen_tokens.add(page_token)
            url = f"{first_page_url}&{urlencode({'pageToken': page_token})}"

    def _list_memos_with_filter(self, filter_expr: str, *, filtered_max_pages: int) -> list[dict]:
        base = self._base_url()
        now = self.clock()
        with self._state_lock:
            use_filter = now >= self._filter_disabled_until

        if use_filter:
            filtered_url = f"{base}/api/memos?pageSize=50&{urlencode({'filter': filter_expr})}"
            try:
                memos: list[dict] = []
                for page in self._list_pages(filtered_url, max_pages=filtered_max_pages):
                    memos.extend(page.get("memos", []))
                return memos
            except HTTPError as exc:
                if exc.code != 400:
                    raise
                exc.close()
                with self._state_lock:
                    self._filter_disabled_until = self.clock() + FILTER_RETRY_SECONDS

        fallback_url = f"{base}/api/memos?pageSize=50"
        recent: list[dict] = []
        for page in self._list_pages(fallback_url, max_pages=max(1, self.fallback_scan_max_pages)):
            recent.extend(page.get("memos", []))
        return recent

    def _store_places(self, place_memos: list[dict]) -> list[dict]:
        by_ref: dict[str, dict] = {}
        for p in place_memos:
            if p["active"]:
                entry = {key: p[key] for key in ("place", "title", "aliases", "ref") if key in p}
                by_ref.setdefault(p["place"], entry)
        vocabulary = [by_ref[ref] for ref in sorted(by_ref)]
        with self._state_lock:
            self._places_cache = (self.clock(), vocabulary)
        return vocabulary

    def invalidate_places_cache(self) -> None:
        with self._state_lock:
            self._places_cache = None

    def places_vocabulary(self) -> list[dict]:
        with self._state_lock:
            cached = self._places_cache
        if cached is not None and self.clock() - cached[0] < self.place_cache_seconds:
            return cached[1]
        memos = self._list_memos_with_filter(PLACE_MEMO_FILTER, filtered_max_pages=max(1, self.place_scan_max_pages))
        return self._store_places([p for m in memos if (p := parse_place_memo(m.get("content", ""))) is not None])

    def process_memo(self, memo: dict) -> str:
        parsed, name = parse_raw_memo(memo.get("content", "")), memo.get("name", "")
        if parsed is None or "/" not in name:
            self._failures.pop(name, None)
            return "skipped"
        update_time = memo.get("updateTime")
        failed_at_version, failures, retry_at = self._failures.get(name, (update_time, 0, 0.0))
        if failed_at_version != update_time:
            self._failures.pop(name, None)
            failures = 0
        elif failures >= MAX_ENRICH_ATTEMPTS:
            return "skipped"
        elif failures and self.clock() < retry_at:
            return "deferred"

        url = f"{self._base_url()}/api/memos/{quote(name.split('/', 1)[1], safe='')}"
        try:
            result = self._enrich_memo(url, memo, parsed)
        except Exception:
            failures += 1
            delay = min(30 * (2 ** (failures - 1)), 3600)
            self._failures[name] = (update_time, failures, self.clock() + delay)
            raise
        if result != "deferred":
            self._failures.pop(name, None)
        return result

    def _enrich_memo(self, url: str, memo: dict, parsed: dict) -> str:
        ctx_text = ""
        if parsed["has_ctx"]:
            found = next(
                (ctx for page in self._list_pages(f"{url}/comments?pageSize=50") if (ctx := extract_context_comment(page)) is not None),
                None,
            )
            if found is None:
                created_at = parse_iso_utc(memo.get("createTime"))
                if created_at is not None and (self.clock() - created_at) < self.ctx_wait_seconds:
                    return "deferred"
            else:
                ctx_text = found.lstrip().removeprefix(CONTEXT_MARKER).strip()
        lang = resolve_summary_language(self.summary_language, parsed["verbatim_body"], ctx_text or None)
        sys_prompt = SYSTEM_PROMPT_EN if lang == "en" else SYSTEM_PROMPT
        user_input = {
            "selected_excerpt": parsed["verbatim_body"][:6000],
            "captured_chat_context": ctx_text[:4000] or None,
            "source": parsed["source_line"] or None,
        }
        vocabulary = [] if _has_place_tag(parsed["ready_tag_line"]) else self.places_vocabulary()
        if vocabulary:
            sys_prompt += PLACES_PROMPT_EN if lang == "en" else PLACES_PROMPT
            user_input["place_vocabulary"] = vocabulary
        prompt = json.dumps(user_input, ensure_ascii=False)
        req_payload = _build_chat_completion_payload(self.ai_base_url, self.ai_model, sys_prompt, prompt)
        ai_resp = self._req("POST", f"{self.ai_base_url.rstrip('/')}/chat/completions", self.ai_api_key, req_payload)
        try:
            fresh_memo = self._req("GET", url, self.memos_token)
        except HTTPError as exc:
            if exc.code != 404:
                raise
            exc.close()
            return "skipped"
        fresh = parse_raw_memo(fresh_memo.get("content", ""))
        if fresh is None:
            return "skipped"
        ai_meta = _parse_ai_json(ai_resp["choices"][0]["message"].get("content") or "")
        if not _has_place_tag(fresh["ready_tag_line"]):
            places = select_places(ai_meta.get("places"), vocabulary)
            fresh["ready_tag_line"] = append_place_tags(fresh["ready_tag_line"], places)
        self._req(
            "PATCH",
            f"{url}?updateMask=content",
            self.memos_token,
            {"content": build_enriched_content(fresh, ai_meta, language=lang)},
        )
        return "enriched"

    def reconcile_once(self) -> int:
        candidates: dict[str, dict] = {}
        for memo in self._list_memos_with_filter(PENDING_MEMO_FILTER, filtered_max_pages=PENDING_SCAN_MAX_PAGES):
            if parse_raw_memo(memo.get("content", "")) is not None:
                candidates[memo.get("name", "")] = memo

        enriched = 0
        for memo in candidates.values():
            try:
                enriched += int(self.process_memo(memo) == "enriched")
            except Exception as exc:
                print(f"[rewind-enricher] memo {memo.get('name')} error: {exc}", file=sys.stderr)
        return enriched

    def on_webhook(self, raw_body: bytes = b"") -> None:
        should_invalidate_places = True
        if raw_body:
            try:
                body = json.loads(raw_body.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                body = None
            if isinstance(body, dict):
                memo_obj = body.get("memo")
                memo_content = memo_obj.get("content") if isinstance(memo_obj, dict) else None
                activity = str(body.get("activityType") or "").lower()
                if isinstance(memo_content, str):
                    should_invalidate_places = (
                        PLACE_TAG in memo_content or "update" in activity or "delete" in activity
                    )
        if should_invalidate_places:
            self.invalidate_places_cache()
        self.wake()

    def wake(self) -> None:
        self._wake.set()

    def stop(self) -> None:
        self._stop.set()
        self._wake.set()
        self.close()

    def run_loop(self) -> None:
        while not self._stop.is_set():
            self._wake.clear()
            try:
                self.reconcile_once()
            except Exception as exc:
                print(f"[rewind-enricher] poll error: {exc}", file=sys.stderr)
            self._wake.wait(timeout=self.poll_interval)


def main() -> None:
    webhook_secret = os.environ.get("REWIND_WEBHOOK_SECRET", "")
    raw_ctx_wait = (os.environ.get("CTX_WAIT_SECONDS") or "").strip()
    raw_place_cache = (os.environ.get("PLACE_CACHE_SECONDS") or "").strip()
    raw_port = (os.environ.get("PORT") or "").strip()
    svc = EnricherService(
        memos_url=os.environ.get("MEMOS_BASE_URL") or os.environ.get("CODING_REWIND_MEMOS_URL") or "http://memos:5230",
        memos_token=os.environ["MEMOS_ACCESS_TOKEN"],
        ai_base_url=os.environ.get("AI_BASE_URL", "https://api.deepseek.com"),
        ai_api_key=os.environ["AI_API_KEY"],
        ai_model=os.environ.get("AI_MODEL", "deepseek-flash"),
        webhook_secret=webhook_secret,
        poll_interval=resolve_poll_interval(os.environ.get("POLL_INTERVAL_SECONDS"), webhook_secret),
        ctx_wait_seconds=float(raw_ctx_wait) if raw_ctx_wait else 15.0,
        summary_language=os.environ.get("REWIND_SUMMARY_LANGUAGE", "auto"),
        place_cache_seconds=max(0.0, float(raw_place_cache)) if raw_place_cache else PLACE_CACHE_SECONDS,
    )
    threading.Thread(target=svc.run_loop, daemon=True).start()
    try:
        create_http_server(svc, port=int(raw_port) if raw_port else 8090).serve_forever()
    finally:
        svc.stop()


if __name__ == "__main__":
    main()
