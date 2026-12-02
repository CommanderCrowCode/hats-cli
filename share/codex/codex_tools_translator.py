"""LiteLLM pre-call hook that translates Codex's `type: custom` tool
entries to OpenAI-flavored `type: function` so Kimi's /chat/completions
endpoint accepts the request.

Background
----------
Codex (OpenAI CLI) uses the new Responses API "custom tools" format for
its FREEFORM patch tool (`apply_patch`), shipped with a Lark grammar
constraint:

    {"type": "custom",
     "name": "apply_patch",
     "description": "Use the `apply_patch` tool to edit files. ...",
     "format": {"type": "grammar", "syntax": "lark", "definition": "..."}}

Moonshot Kimi's `/v1/chat/completions` endpoint only accepts
`type: function | plugin` — `custom` 400s the entire request before the
model sees the prompt. LiteLLM's /responses → /chat/completions bridge
passes the tool definitions through unchanged; this hook intercepts the
data before LiteLLM dispatches and rewrites the custom-typed tools.

Translation strategy
--------------------
- `apply_patch` (grammar-constrained custom): convert to a standard
  function-tool with a single `patch` string parameter. We lose the
  grammar constraint (Kimi doesn't support grammar-mode generation),
  but the description retains the format spec so the model can still
  produce a syntactically correct patch.
- Any other future `type: custom` tool: best-effort generic conversion —
  promote to `type: function` with an empty parameters schema and the
  original description preserved.

All other Kimi-compatible tool entries (`type: function`, `type: plugin`)
pass through untouched. Codex-only dialects (`type: tool_search`,
`type: custom`, `type: namespace`, and any future nonstandard type) are
normalized to function-shaped tools before LiteLLM validates the request.

Wired into the proxy via litellm.yaml:
    litellm_settings:
      callbacks: codex_tools_translator.proxy_handler_instance

Operator override: set HATS_KIMI_CODEX_TOOLS_TRANSLATE_OFF=1 in the
proxy env to disable the translation entirely (useful for debugging
upstream changes — operator can confirm 400s reproduce without the
hook in the way).
"""

import os
from typing import Any, Dict, List, Optional

from litellm.integrations.custom_logger import CustomLogger


_APPLY_PATCH_DESCRIPTION = (
    "Use the `apply_patch` tool to edit files. Pass the patch as a "
    "single string argument named `patch`. The patch must use codex's "
    "Lark grammar:\n\n"
    "    *** Begin Patch\n"
    "    *** Add File: <path>\n"
    "    +<line>\n"
    "    ...\n"
    "    *** End Patch\n\n"
    "Supports add_file / delete_file / update_file hunks. See codex "
    "documentation for the full grammar. Do NOT JSON-wrap the patch "
    "body — just pass the raw grammar text in the `patch` argument."
)

_APPLY_PATCH_PARAMETERS = {
    "type": "object",
    "properties": {
        "patch": {
            "type": "string",
            "description": (
                "The patch text in codex's Lark grammar format. Begins "
                "with `*** Begin Patch` and ends with `*** End Patch`."
            ),
        },
    },
    "required": ["patch"],
}


def _translate_one_custom(tool: Dict[str, Any]) -> Dict[str, Any]:
    """Translate a `type: custom` tool entry to `type: function`."""
    name = tool.get("name", "")
    description = tool.get("description", "")

    # apply_patch is the only `type: custom` tool codex ships in practice.
    # Build a canonical function shape with a single `patch` string arg.
    if name == "apply_patch":
        return {
            "type": "function",
            "name": "apply_patch",
            "description": _APPLY_PATCH_DESCRIPTION,
            "strict": False,
            "parameters": _APPLY_PATCH_PARAMETERS,
        }
    # Generic fallback — promote with empty params; description carries
    # the calling convention.
    return {
        "type": "function",
        "name": name,
        "description": description,
        "strict": False,
        "parameters": {"type": "object", "properties": {}, "additionalProperties": True},
    }


def _generic_function_tool(tool: Dict[str, Any]) -> Dict[str, Any]:
    """Promote a Codex-specific tool dialect to Kimi-compatible function shape."""
    original_type = str(tool.get("type") or "tool")
    name = str(tool.get("name") or original_type)
    description = str(
        tool.get("description")
        or f"Codex {original_type} tool bridged through the hats LiteLLM proxy."
    )
    parameters = (
        tool.get("parameters")
        or tool.get("input_schema")
        or tool.get("schema")
        or {"type": "object", "properties": {}, "additionalProperties": True}
    )
    if not isinstance(parameters, dict):
        parameters = {"type": "object", "properties": {}, "additionalProperties": True}
    return {
        "type": "function",
        "name": name,
        "description": description,
        "strict": bool(tool.get("strict", False)),
        "parameters": parameters,
    }


def _flatten_namespace(tool: Dict[str, Any], out: List[Dict[str, Any]]) -> None:
    """Codex groups MCP tools under `type: namespace` entries:
        {"type": "namespace", "name": "mcp__foo__", "description": "...",
         "tools": [{"type": "function", ...}, ...]}
    Kimi doesn't know `namespace`; flatten by appending each inner tool
    to the top-level list. Prefixing the namespace into the inner tool's
    name is unnecessary since codex already namespaces (mcp__foo__bar).
    """
    inner = tool.get("tools")
    if isinstance(inner, list):
        for t in inner:
            translated = _translate_one_tool(t)
            if isinstance(translated, list):
                out.extend(translated)
            else:
                out.append(translated)


def _translate_one_tool(tool: Dict[str, Any]):
    """Translate a single tool entry. Returns the entry unchanged when
    no translation is needed, or a list when flattening a namespace."""
    if not isinstance(tool, dict):
        return tool
    t_type = tool.get("type")
    if t_type == "custom":
        return _translate_one_custom(tool)
    if t_type == "namespace":
        flattened: List[Dict[str, Any]] = []
        _flatten_namespace(tool, flattened)
        return flattened
    if t_type not in ("function", "plugin"):
        return _generic_function_tool(tool)
    return tool


def _translate_tools(tools: Optional[List[Any]]) -> Optional[List[Any]]:
    if not tools or not isinstance(tools, list):
        return tools
    out: List[Any] = []
    for t in tools:
        translated = _translate_one_tool(t)
        if isinstance(translated, list):
            out.extend(translated)
        else:
            out.append(translated)
    return out


class CodexToolsTranslator(CustomLogger):
    """LiteLLM custom hook that rewrites Codex `type: custom` tools."""

    async def async_pre_call_hook(
        self,
        user_api_key_dict: Any,
        cache: Any,
        data: Dict[str, Any],
        call_type: str,
    ) -> Optional[Dict[str, Any]]:
        if os.environ.get("HATS_KIMI_CODEX_TOOLS_TRANSLATE_OFF") == "1":
            return data
        # Tools can appear at the top level (Chat Completions shape) or
        # nested under `input` (Responses API shape). Handle both.
        if "tools" in data:
            data["tools"] = _translate_tools(data["tools"])
        if isinstance(data.get("input"), dict) and "tools" in data["input"]:
            data["input"]["tools"] = _translate_tools(data["input"]["tools"])
        return data


# LiteLLM expects this exact symbol name in the `callbacks:` config line.
proxy_handler_instance = CodexToolsTranslator()
