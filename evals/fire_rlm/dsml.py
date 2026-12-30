"""Parse DeepSeek DSML tool-call markup emitted through the gateway route."""
from __future__ import annotations

import html
import json
import re
from typing import Any

_INVOKE_RE = re.compile(r'<\s*[^<>]*DSML[^<>]*invoke\s+name="([^"]+)"\s*>')
_PARAM_RE = re.compile(
    r'<\s*[^<>]*DSML[^<>]*parameter\s+name="([^"]+)"([^>]*)>(.*?)<\s*/\s*[^<>]*parameter\s*>',
    re.S,
)


def parse_dsml_tool_calls(content: str, start_id: int = 0) -> list[dict[str, Any]]:
    """Convert DSML invoke/parameter markup in message.content into tool_calls."""
    calls: list[dict[str, Any]] = []
    matches = list(_INVOKE_RE.finditer(content))
    for index, match in enumerate(matches):
        name = html.unescape(match.group(1)).strip()
        end = matches[index + 1].start() if index + 1 < len(matches) else len(content)
        body = content[match.end():end]
        args: dict[str, Any] = {}
        for param in _PARAM_RE.finditer(body):
            key = html.unescape(param.group(1)).strip()
            attrs = param.group(2) or ""
            raw = html.unescape(param.group(3)).strip()
            value: Any = raw
            explicit_string = re.search(r'string\s*=\s*"?(true|false)"?', attrs)
            if (explicit_string is None or explicit_string.group(1) == "false") or raw[:1] in "[{":
                try:
                    value = json.loads(raw)
                except json.JSONDecodeError:
                    value = raw
            args[key] = value
        calls.append({
            "id": f"dsml_{start_id + index}",
            "type": "function",
            "function": {"name": name, "arguments": json.dumps(args)},
        })
    return calls
