#!/usr/bin/env python3
"""M5 Offline Auto-Harvest: Pull verified active entries from an online iPhone's
dynamic_lexicon.json via ios-mcp HTTP /mcp, deduplicate, and merge into
core_engine/Library/Application Support/AgentOS/lexicon_en_zh_15k.json.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request
from typing import Any

DEFAULT_DEVICE_PATHS = [
    "/var/mobile/Media/ios-deb/lexicon/dynamic_lexicon.json",
    "/var/mobile/Library/Preferences/ios-deb/lexicon/dynamic_lexicon.json",
    "/var/tmp/ios-deb/lexicon/dynamic_lexicon.json",
]

ASCII_LETTER_RE = re.compile(r"[A-Za-z]")
SINGLE_CJK_RE = re.compile(r"^[\u4e00-\u9fff]$")
WHITESPACE_RE = re.compile(r"\s+")


def normalize_english_word(raw: Any) -> str:
    if not isinstance(raw, str):
        return ""
    s = WHITESPACE_RE.sub(" ", raw.strip()).lower()
    if not (1 <= len(s) <= 64):
        return ""
    if not ASCII_LETTER_RE.search(s):
        return ""
    return s


def normalize_meaning(raw: Any) -> str:
    if not isinstance(raw, str):
        return ""
    s = WHITESPACE_RE.sub(" ", raw.strip())
    if len(s) == 1 and SINGLE_CJK_RE.match(s):
        return s
    if not (2 <= len(s) <= 60):
        return ""
    return s


def parse_mcp_json_response(raw_bytes: bytes) -> dict[str, Any]:
    text = raw_bytes.decode("utf-8", errors="replace").strip()
    if not text:
        return {}
    try:
        parsed = json.loads(text)
        if isinstance(parsed, dict):
            return parsed
    except json.JSONDecodeError:
        pass
    for line in text.splitlines():
        if line.startswith("data:"):
            payload = line[5:].strip()
            if not payload:
                continue
            try:
                parsed = json.loads(payload)
                if isinstance(parsed, dict):
                    return parsed
            except json.JSONDecodeError:
                continue
    return {}


class MCPClient:
    def __init__(self, url: str, timeout: float = 3.0) -> None:
        self.url = url.rstrip("/")
        if not self.url.endswith("/mcp"):
            self.url = f"{self.url}/mcp"
        self.timeout = timeout
        self.session_id: str | None = None
        self._req_id = 1

    def _post(self, payload: dict[str, Any]) -> tuple[dict[str, Any], str | None]:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id
        req = urllib.request.Request(self.url, data=body, headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            sid = resp.headers.get("Mcp-Session-Id") or resp.headers.get("mcp-session-id")
            raw = resp.read()
            return parse_mcp_json_response(raw), sid

    def initialize(self) -> None:
        payload = {
            "jsonrpc": "2.0",
            "id": self._req_id,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "agentos-harvest", "version": "2.1.8-beta.2"},
            },
        }
        self._req_id += 1
        data, sid = self._post(payload)
        if sid:
            self.session_id = sid
        if "error" in data:
            raise RuntimeError(f"MCP initialize failed: {data['error']}")

    def call_tool(self, name: str, arguments: dict[str, Any]) -> str:
        if not self.session_id:
            self.initialize()
        payload = {
            "jsonrpc": "2.0",
            "id": self._req_id,
            "method": "tools/call",
            "params": {"name": name, "arguments": arguments},
        }
        self._req_id += 1
        data, _ = self._post(payload)
        if "error" in data:
            raise RuntimeError(f"MCP tool {name} failed: {data['error']}")
        result = data.get("result") or {}
        if result.get("isError"):
            text_err = extract_text_from_result(result)
            raise RuntimeError(f"MCP tool {name} returned error: {text_err}")
        return extract_text_from_result(result)


def extract_text_from_result(result: dict[str, Any]) -> str:
    content = result.get("content")
    if isinstance(content, list):
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                txt = item.get("text")
                if isinstance(txt, str):
                    return txt
    structured = result.get("structuredContent")
    if structured is not None:
        return json.dumps(structured, ensure_ascii=False)
    return ""


def parse_dynamic_payload(raw_text: str) -> dict[str, Any] | None:
    text = raw_text.strip()
    if not text:
        return None
    try:
        obj = json.loads(text)
    except json.JSONDecodeError:
        return None
    if isinstance(obj, dict) and isinstance(obj.get("content"), str):
        # Some read_file wrappers wrap JSON inside {"content": "..."}
        try:
            inner = json.loads(obj["content"])
            if isinstance(inner, dict):
                return inner
        except json.JSONDecodeError:
            pass
    return obj if isinstance(obj, dict) else None


def fetch_from_endpoints(
    urls: list[str],
    device_paths: list[str],
    target_device: str | None,
    timeout: float,
) -> tuple[dict[str, Any] | None, str]:
    online_devices: list[tuple[str, MCPClient, str]] = []
    for url in urls:
        url = url.strip()
        if not url:
            continue
        client = MCPClient(url, timeout=timeout)
        try:
            client.initialize()
            info_text = client.call_tool("get_device_info", {})
            dev_id = info_text.strip() or url
            label = info_text.splitlines()[0] if info_text else url
            try:
                info_json = json.loads(info_text)
                if isinstance(info_json, dict):
                    dev_id = str(
                        info_json.get("udid")
                        or info_json.get("serial")
                        or info_json.get("deviceName")
                        or info_json.get("name")
                        or url
                    )
                    dev_name = info_json.get("deviceName") or info_json.get("name") or dev_id
                    ios_ver = info_json.get("systemVersion") or ""
                    label = f"{dev_name} (iOS {ios_ver})".strip() if ios_ver else str(dev_name)
            except json.JSONDecodeError:
                pass
            online_devices.append((dev_id, client, label))
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError):
            continue

    if not online_devices:
        return None, "offline"

    distinct_ids = {d[0] for d in online_devices}
    if len(distinct_ids) > 1 and not target_device:
        names = ", ".join(sorted(distinct_ids))
        raise RuntimeError(f"检测到多台在线 iOS 设备 ({names})，请使用 --target-device 指定唯一设备后再收割")

    chosen_client = None
    chosen_label = ""
    for dev_id, client, label in online_devices:
        if not target_device or target_device in dev_id or target_device in label:
            chosen_client = client
            chosen_label = label
            break

    if chosen_client is None:
        raise RuntimeError(f"未匹配到目标设备: {target_device}")

    for path in device_paths:
        try:
            content = chosen_client.call_tool("read_file", {"path": path})
            parsed = parse_dynamic_payload(content)
            if parsed is not None:
                return parsed, f"{chosen_label} ({path})"
        except RuntimeError:
            continue

    return {"entries": [], "blocked": [], "baseMasks": []}, f"{chosen_label} (no dynamic_lexicon.json yet)"


def merge_dynamic_into_base(
    base_path: str,
    dynamic_payload: dict[str, Any],
    dry_run: bool = False,
) -> dict[str, Any]:
    with open(base_path, "r", encoding="utf-8") as f:
        base_data = json.load(f)

    words = base_data.get("words")
    if not isinstance(words, dict):
        raise ValueError(f"Invalid base lexicon format at {base_path}")

    blocked_pairs: set[tuple[str, str]] = set()
    for blk in dynamic_payload.get("blocked") or []:
        if isinstance(blk, dict):
            w = normalize_english_word(blk.get("word"))
            m = normalize_meaning(blk.get("meaning"))
            if w and m:
                blocked_pairs.add((w, m))
    for msk in dynamic_payload.get("baseMasks") or []:
        if isinstance(msk, dict):
            w = normalize_english_word(msk.get("word"))
            m = normalize_meaning(msk.get("meaning"))
            if w and m:
                blocked_pairs.add((w, m))

    raw_entries = dynamic_payload.get("entries") or dynamic_payload.get("activeEntries") or []
    new_words = 0
    appended_meanings = 0
    already_covered = 0
    skipped_non_active = 0
    skipped_invalid = 0
    skipped_blocked = 0
    preview_items: list[tuple[str, str]] = []

    for entry in raw_entries:
        if not isinstance(entry, dict):
            skipped_invalid += 1
            continue
        status = entry.get("status", "active")
        if status != "active":
            skipped_non_active += 1
            continue

        word = normalize_english_word(entry.get("word"))
        meaning = normalize_meaning(entry.get("meaning"))
        if not word or not meaning:
            skipped_invalid += 1
            continue

        if (word, meaning) in blocked_pairs:
            skipped_blocked += 1
            continue

        existing = words.get(word)
        if existing is None:
            words[word] = {"m": [meaning], "t": meaning, "p": ""}
            new_words += 1
            preview_items.append((word, meaning))
        else:
            m_list = list(existing.get("m") or [])
            if meaning in m_list:
                already_covered += 1
                continue
            m_list.append(meaning)
            existing["m"] = m_list
            if not existing.get("t"):
                existing["t"] = meaning
            appended_meanings += 1
            preview_items.append((word, meaning))

    changed = (new_words + appended_meanings) > 0
    if changed and not dry_run:
        base_data["total_words"] = len(words)
        tmp_path = f"{base_path}.tmp.{os.getpid()}"
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(base_data, f, ensure_ascii=False, separators=(",", ":"))
        os.replace(tmp_path, base_path)

    return {
        "new_words": new_words,
        "appended_meanings": appended_meanings,
        "already_covered": already_covered,
        "skipped_non_active": skipped_non_active,
        "skipped_invalid": skipped_invalid,
        "skipped_blocked": skipped_blocked,
        "total_words_after": len(words),
        "preview": preview_items,
        "written": changed and not dry_run,
    }


def main() -> int:
    script_dir = os.path.dirname(os.path.abspath(__file__))
    default_base = os.path.normpath(
        os.path.join(
            script_dir,
            "..",
            "core_engine",
            "Library",
            "Application Support",
            "AgentOS",
            "lexicon_en_zh_15k.json",
        )
    )

    parser = argparse.ArgumentParser(description="Harvest active learned words from iOS device into base lexicon.")
    parser.add_argument("--base-lexicon", default=default_base, help="Path to lexicon_en_zh_15k.json")
    parser.add_argument(
        "--mcp-url",
        default=os.environ.get("AGENTOS_MCP_URL", "http://192.168.0.103:8090/mcp"),
        help="Comma-separated ios-mcp URLs to probe (default: http://192.168.0.103:8090/mcp)",
    )
    parser.add_argument("--target-device", default=None, help="Device UDID or name when multiple devices exist")
    parser.add_argument("--import-file", default=None, help="Offline JSON file exported from device or M4 share sheet")
    parser.add_argument("--timeout", type=float, default=2.5, help="HTTP probe timeout seconds")
    parser.add_argument("--auto-merge", action="store_true", help="Write changes without interactive confirmation")
    parser.add_argument("--dry-run", action="store_true", help="Preview changes without modifying base lexicon")
    args = parser.parse_args()

    if not os.path.isfile(args.base_lexicon):
        print(f"[harvest] Base lexicon not found: {args.base_lexicon}", file=sys.stderr)
        return 1

    if args.import_file:
        with open(args.import_file, "r", encoding="utf-8") as f:
            payload = parse_dynamic_payload(f.read())
        if payload is None:
            print(f"[harvest] Invalid JSON in import file: {args.import_file}", file=sys.stderr)
            return 1
        source_desc = f"file:{args.import_file}"
    else:
        urls = [u.strip() for u in args.mcp_url.split(",") if u.strip()]
        try:
            payload, source_desc = fetch_from_endpoints(
                urls, DEFAULT_DEVICE_PATHS, args.target_device, args.timeout
            )
        except RuntimeError as exc:
            print(f"[harvest] ⚠ {exc}", file=sys.stderr)
            return 2

        if payload is None:
            print("[harvest] iOS 设备当前不在线或 MCP 未就绪，跳过自动收割。")
            return 0

    preview = merge_dynamic_into_base(args.base_lexicon, payload, dry_run=True)
    delta = preview["new_words"] + preview["appended_meanings"]
    print(
        f"[harvest] 来源: {source_desc} | 新增词头 {preview['new_words']} | "
        f"增补释义 {preview['appended_meanings']} | 已内置 {preview['already_covered']} | "
        f"忽略非正式 {preview['skipped_non_active']}"
    )
    if delta == 0:
        print("[harvest] 暂无需要合流到基础词库的新词。")
        return 0

    for w, m in preview["preview"][:12]:
        print(f"   + {w} -> {m}")
    if len(preview["preview"]) > 12:
        print(f"   ... 等共 {len(preview['preview'])} 条")

    if args.dry_run:
        print("[harvest] dry-run 模式，未修改本地基础词库。")
        return 0

    if not args.auto_merge:
        if not sys.stdin.isatty():
            print("[harvest] 非交互终端且未指定 --auto-merge，已跳过写入（仅预览）。")
            return 0
        ans = input(f"是否将以上 {delta} 条正式词库合流进本地基础词库? [y/N]: ").strip().lower()
        if ans not in ("y", "yes"):
            print("[harvest] 用户取消合流。")
            return 0

    result = merge_dynamic_into_base(args.base_lexicon, payload, dry_run=False)
    print(
        f"[harvest] ✅ 已合流 {result['new_words'] + result['appended_meanings']} 条进入 "
        f"{os.path.basename(args.base_lexicon)} (当前总词条: {result['total_words_after']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
