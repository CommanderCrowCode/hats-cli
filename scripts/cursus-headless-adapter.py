#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = [
#   "nats-py>=2.7",
#   "requests>=2.31",
# ]
# ///
"""Cursus headless adapter — broker-NATS-to-harness-stdin bridge.

Spawned by `hats <provider> headless start <cred>`. One process per
credential. Lives alongside the harness daemon (claude/codex/opencode
running with --print --bare etc), translating between:

  Broker (NATS data plane) → adapter (this script) → harness daemon stdin

Two control-plane calls via the HTTP-MCP gateway configured with
--mcp-url or CURSUS_MCP_URL:

  - mesh_register_transport on startup (writes the transport_id back
    to the cred dir's .cursus.daemon.transport_id marker)
  - mesh_unregister_transport on graceful shutdown (SIGTERM)

NATS data plane:

  - subscribes: relay.transport.wake.<agent_id>.<kind>
  - publishes:  relay.transport.wake_ack.<agent_id>

ACK contract (Shape A-ack v1, MSH-1003): publish within 5s of receiving
a wake; status=delivered on successful FIFO write, status=endpoint_unreachable
if FIFO is gone, etc.

Per-cred-class wake formatting: claude-code stream-json wraps the wake
body in {"type":"user","message":...}; codex app-server uses JSON-RPC
turn/start; opencode uses ACP message; kimi-cli wire mode similar to
codex. Phase-2.1 ships claude-code only — others land alongside their
respective daemon adapters.

Args:
  --agent-id ag-XXXX
  --kind headless|tui|notify|...
  --endpoint /path/to/stdin.fifo
  --harness claude-code|codex|opencode|kimi-cli
  --cred-class oauth|api_key
  --nats-url nats://127.0.0.1:4222
  --mcp-url https://mcp.example.test/mcp
  --transport-id-out /path/to/.cursus.daemon.transport_id
  --log-prefix /path/to/.cursus.daemon (stderr/stdout already redirected
    by hats's launcher.sh; this prefix is for adapter-internal logs)
"""

import argparse
import asyncio
import json
import logging
import os
import signal
import sys
import uuid
from typing import Any, Dict, Optional

try:
    import nats
    from nats.aio.client import Client as NATSClient
except ImportError:
    print("FATAL: nats-py not installed. Install: uv add nats-py OR pip install nats-py", file=sys.stderr)
    sys.exit(1)

try:
    import requests
except ImportError:
    print("FATAL: requests not installed. Install: uv add requests OR pip install requests", file=sys.stderr)
    sys.exit(1)

LOG = logging.getLogger("cursus-adapter")


class MCPClient:
    """Minimal HTTP-MCP gateway client. Initialize handshake + tools/call."""

    def __init__(self, url: str):
        self.url = url
        self.session_id: Optional[str] = None
        self._headers_base = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }

    def _headers(self) -> Dict[str, str]:
        h = dict(self._headers_base)
        if self.session_id:
            h["Mcp-Session-Id"] = self.session_id
        return h

    def initialize(self) -> None:
        """MCP initialize handshake — establish session_id."""
        body = {
            "jsonrpc": "2.0",
            "id": str(uuid.uuid4()),
            "method": "initialize",
            "params": {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "cursus-headless-adapter", "version": "0.1.0"},
            },
        }
        r = requests.post(self.url, json=body, headers=self._headers(), timeout=10)
        r.raise_for_status()
        sid = r.headers.get("Mcp-Session-Id") or r.headers.get("mcp-session-id")
        if not sid:
            raise RuntimeError(f"MCP server did not return Mcp-Session-Id header (status {r.status_code})")
        self.session_id = sid
        # MCP also requires a notifications/initialized after init.
        notify = {"jsonrpc": "2.0", "method": "notifications/initialized"}
        requests.post(self.url, json=notify, headers=self._headers(), timeout=5)

    def call(self, tool: str, args: Dict[str, Any]) -> Dict[str, Any]:
        """Invoke a tool via tools/call. Parses single JSON or SSE stream response.
        Auto-reinitializes on 401/404 (broker reaps idle sessions ~30min default,
        per task-engineer msg-91f15a20970b6f06)."""
        body = {
            "jsonrpc": "2.0",
            "id": str(uuid.uuid4()),
            "method": "tools/call",
            "params": {"name": tool, "arguments": args},
        }
        r = requests.post(self.url, json=body, headers=self._headers(), timeout=15)
        if r.status_code in (401, 404):
            LOG.info("MCP session expired or invalid — reinitializing")
            self.session_id = None
            self.initialize()
            r = requests.post(self.url, json=body, headers=self._headers(), timeout=15)
        r.raise_for_status()
        # Response may be a single JSON document or text/event-stream SSE frames.
        ctype = r.headers.get("Content-Type", "")
        if "text/event-stream" in ctype:
            # SSE: find the first `data:` line that parses as JSON-RPC response.
            for line in r.text.splitlines():
                if not line.startswith("data:"):
                    continue
                payload = line[len("data:"):].strip()
                if not payload:
                    continue
                try:
                    return json.loads(payload)
                except json.JSONDecodeError:
                    continue
            raise RuntimeError("MCP SSE response had no parseable JSON-RPC frame")
        return json.loads(r.text)


def format_wake_for_harness(wake: Dict[str, Any], harness: str, cred_class: str) -> str:
    """Build the line(s) to write to the harness daemon's stdin FIFO.

    Schema awareness — broker emits two wake-envelope shapes both carrying
    the same surface fields:
      relay.transport.message_wake.v1  (immediate, WakeManager first delivery)
      cursus.transport.wake.v1         (MSH-989 stale-task L0/L1/L2 escalation)
    The fields we read (wake_id, body_preview, priority) are present in both.
    Schema confirmed by relay-mesh-lead msg-62e2ee656475734d.

    Priority pass-through: broker.Push.Message.Priority enum is
    {normal, urgent, blocking, low}. Forward-compat: adapter emits priority
    in the harness envelope so future harness-side schedulers can act on it.
    First-ship semantics for ACP harnesses (kimi-cli, opencode): always-queue
    (envelope-only hint; no inject-vs-queue divergence) — relay-mesh-lead
    confirmed this fallback is acceptable; tmux L2 fallback retains the C-s
    inject path for urgent/blocking on transport failure."""
    body_preview = wake.get("body_preview", "")
    wake_id = wake.get("wake_id", "")
    priority = wake.get("priority", "normal") or "normal"
    if harness == "claude-code":
        # stream-json input expects {"type":"user","message":{"role":"user","content":...}}
        # Priority forwarded as top-level field (sister to opencode + kimi-cli
        # ACP frames F-2 added). claude-code stream-json schema tolerates
        # extra top-level keys per its permissive JSONL contract; forward-compat
        # if claude harness ever grows scheduler semantics.
        msg = {
            "type": "user",
            "message": {
                "role": "user",
                "content": (
                    f"[Cursus wake {wake_id}] You have new mesh inbox. "
                    f"Body preview: {body_preview!r}. "
                    f"Call mcp__relay-mesh__fetch_messages on your agent_id to drain."
                ),
            },
            "priority": priority,
        }
        return json.dumps(msg)
    if harness == "codex":
        # codex app-server JSON-RPC: turn/start with thread_id
        # phase-2.1: stub — codex adapter wiring lands alongside codex daemon work.
        # AMENDMENT-86-MARKER: when phase-2.1 actually invokes `codex`, that
        # invocation MUST route through `hats codex swap` (or set CODEX_HOME
        # to a per-pane spawn dir per A-27 sub-case (b)). Direct `codex`
        # invocation here would bypass per-pane CODEX_HOME isolation and
        # re-introduce the D-12 shared-session collision. See hats:_run_provider_command_codex.
        # Priority forwarded as param field (sister to opencode + kimi-cli
        # ACP frames F-2 added + claude-code top-level F-5 added). codex
        # app-server JSON-RPC params is a free-form object; extra keys are
        # ignored by current codex but enable forward-compat if the harness
        # grows priority-aware scheduling.
        #
        # SCHEMA-DRIFT WARNING (F-6 audit 2026-05-26 against share/codex/cursus-codex-app-server-schema.json):
        # This stub is STRUCTURALLY INVALID per codex 0.133.0 canonical v2 schema.
        # The schema requires:
        #   {
        #     "id": <RequestId>,                                  # JSON-RPC envelope id
        #     "method": "turn/start",
        #     "params": {
        #       "threadId": "<string>",                            # REQUIRED
        #       "input": [{"type": "text", "text": "..."}, ...]    # REQUIRED, array of UserInput
        #     }
        #   }
        # Current stub emits `params.message` (not in schema; silently ignored) instead
        # of `params.input[].text`; missing `params.threadId` (REQUIRED, no thread-state
        # tracking yet); missing envelope `id` (REQUIRED). When/if RELAY_TASKS_ENABLED
        # ships, codex app-server will REJECT the request — wake-class falls through to
        # L2 tmux paste-buffer per the §7 L0→L1→L2 ladder in cursus-design.md.
        #
        # Refactor gated on first live wake-roundtrip exercise post-operator I-flip
        # (per F-6 audit + hats-lead msg-57941ee3afca2fb6 ratification of recommendation
        # B = document + queue refactor). When refactor lands, `priority` field needs
        # re-homing (likely params.input[].metadata.priority or top-level params.metadata
        # — pending live exercise). Refactor tracked in MSH-1249 (parent MSH-647).
        return json.dumps({
            "jsonrpc": "2.0",
            "method": "turn/start",
            "params": {
                "message": f"[Cursus wake {wake_id}] {body_preview}",
                "priority": priority,
            },
        })
    if harness == "opencode":
        # ACP message frame — priority forwarded as top-level field for
        # forward-compat with broker Shape-2.
        return json.dumps({
            "role": "user",
            "content": f"[Cursus wake {wake_id}] {body_preview}",
            "priority": priority,
        })
    if harness == "kimi-cli":
        # kimi-cli ACP — kimi 1.44.0 ships `kimi-cli acp` (Agent Client Protocol),
        # same protocol family as opencode. Mirror opencode's message envelope
        # for parity. The wake-prompt prepends the standard Cursus directive so
        # the daemon drains its mesh inbox via mcp__relay-mesh__fetch_messages
        # rather than treating the wake body as a free-text user turn.
        # Priority forwarded as top-level field per Shape-2; first-ship
        # always-queue semantics (no inject-vs-queue divergence in ACP); tmux
        # L2 fallback retains C-s urgent-inject path on headless transport
        # failure per relay-mesh-lead nuance flag.
        return json.dumps({
            "role": "user",
            "content": (
                f"[Cursus wake {wake_id}] You have new mesh inbox. "
                f"Body preview: {body_preview!r}. "
                f"Call mcp__relay-mesh__fetch_messages on your agent_id to drain."
            ),
            "priority": priority,
        })
    return json.dumps({"raw": body_preview})


async def run_adapter(args: argparse.Namespace) -> int:
    LOG.info("starting adapter agent_id=%s kind=%s endpoint=%s harness=%s class=%s",
             args.agent_id, args.kind, args.endpoint, args.harness, args.cred_class)

    # 1. MCP control plane: register transport.
    mcp = MCPClient(args.mcp_url)
    try:
        mcp.initialize()
    except Exception as e:
        LOG.error("MCP initialize failed: %s", e)
        return 2
    transport_id = None
    try:
        result = mcp.call("mesh_register_transport", {
            "agent_id": args.agent_id,
            "kind": args.kind,
            "endpoint": args.endpoint,
            "preference_rank": 0,
        })
        # Result may be {"error": {...}} when tool not in broker surface
        # (RELAY_TASKS_ENABLED=0 OR pre-Phase-2 broker without the tool).
        if "error" in result:
            LOG.warning("mesh_register_transport unavailable on broker (likely "
                        "RELAY_TASKS_ENABLED=0 or pre-Phase-2 broker): %s",
                        result.get("error"))
        else:
            res_content = (result.get("result") or {}).get("content") or []
            for item in res_content:
                if item.get("type") == "text":
                    try:
                        parsed = json.loads(item.get("text") or "{}")
                        transport_id = parsed.get("transport_id")
                        if transport_id:
                            break
                    except Exception:
                        pass
    except Exception as e:
        LOG.warning("mesh_register_transport failed (continuing NATS-only): %s", e)

    # Fallback: derive transport_id locally so synthetic-wake tests still work
    # even when broker-side registry isn't live yet. transport_id derivation
    # matches broker contract (msg-c79967de1ddcc61c) — deterministic + idempotent.
    if not transport_id:
        import hashlib
        transport_id = "headless-" + hashlib.sha256(args.endpoint.encode()).hexdigest()[:8]
        LOG.info("transport_id derived locally (broker registration pending): %s", transport_id)
    else:
        LOG.info("transport registered with broker id=%s", transport_id)

    if args.transport_id_out:
        try:
            with open(args.transport_id_out, "w") as f:
                f.write(transport_id)
        except Exception as e:
            LOG.warning("could not write transport_id to %s: %s", args.transport_id_out, e)

    # 2. NATS data plane: subscribe + dispatch + ACK.
    nc: NATSClient = await nats.connect(args.nats_url, max_reconnect_attempts=10)
    LOG.info("NATS connected to %s", args.nats_url)

    wake_subject = f"relay.transport.wake.{args.agent_id}.{args.kind}"
    ack_subject = f"relay.transport.wake_ack.{args.agent_id}"

    async def on_wake(msg) -> None:
        recv_ms = int(asyncio.get_event_loop().time() * 1000)
        try:
            wake = json.loads(msg.data.decode())
        except Exception as e:
            LOG.error("could not parse wake payload: %s", e)
            return
        wake_id = wake.get("wake_id", "")
        LOG.info("wake received id=%s task=%s", wake_id, wake.get("task_id"))

        status = "delivered"
        error_message = ""
        try:
            line = format_wake_for_harness(wake, args.harness, args.cred_class)
            # Open FIFO non-blocking — write the formatted line + newline.
            fd = os.open(args.endpoint, os.O_WRONLY | os.O_NONBLOCK)
            try:
                os.write(fd, (line + "\n").encode())
            finally:
                os.close(fd)
        except FileNotFoundError:
            status = "endpoint_unreachable"
            error_message = "FIFO not found"
        except BrokenPipeError:
            status = "endpoint_unreachable"
            error_message = "harness daemon not reading FIFO"
        except Exception as e:
            status = "unknown_error"
            error_message = str(e)[:200]

        ack = {
            "payload_schema": "cursus.transport.wake_ack.v1",
            "wake_id": wake_id,
            "task_id": wake.get("task_id", ""),
            "agent_id": args.agent_id,
            "transport_id": transport_id,
            "status": status,
            "latency_ms": int(asyncio.get_event_loop().time() * 1000) - recv_ms,
            "completed_at": "",  # broker stamps
            "error_message": error_message,
        }
        await nc.publish(ack_subject, json.dumps(ack).encode())
        await nc.flush(timeout=2)
        LOG.info("ACK published id=%s status=%s", wake_id, status)

    sub = await nc.subscribe(wake_subject, cb=on_wake)
    LOG.info("subscribed subject=%s", wake_subject)

    # 3. SIGTERM handler → graceful unregister + NATS close.
    stop = asyncio.Event()

    # 4. MCP keepalive — ping every 25min (well under default 30min reap)
    # to prevent broker session-idle expiry. Per task-engineer
    # msg-91f15a20970b6f06.
    async def keepalive() -> None:
        while not stop.is_set():
            try:
                await asyncio.wait_for(stop.wait(), timeout=1500)
                return  # stop set
            except asyncio.TimeoutError:
                pass  # 25min elapsed
            try:
                body = {"jsonrpc": "2.0", "id": str(uuid.uuid4()),
                        "method": "tools/list", "params": {}}
                r = await asyncio.to_thread(
                    requests.post, mcp.url, json=body, headers=mcp._headers(), timeout=10)
                if r.status_code in (401, 404):
                    await asyncio.to_thread(mcp.initialize)
                    LOG.info("MCP session refreshed via keepalive")
            except Exception as e:
                LOG.warning("MCP keepalive failed: %s", e)

    keepalive_task = asyncio.create_task(keepalive())

    def _signal_handler() -> None:
        LOG.info("received shutdown signal")
        stop.set()

    loop = asyncio.get_event_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, _signal_handler)
        except NotImplementedError:
            pass

    await stop.wait()

    LOG.info("draining + unregistering transport_id=%s", transport_id)
    keepalive_task.cancel()
    try:
        await keepalive_task
    except asyncio.CancelledError:
        pass
    try:
        await sub.unsubscribe()
    except Exception:
        pass
    try:
        await nc.drain()
    except Exception:
        pass
    try:
        unreg = mcp.call("mesh_unregister_transport", {
            "agent_id": args.agent_id,
            "transport_id": transport_id,
        })
        if "error" in unreg:
            LOG.info("mesh_unregister_transport unavailable on broker (likely "
                     "RELAY_TASKS_ENABLED=0 or pre-Phase-2 broker)")
    except Exception as e:
        LOG.warning("mesh_unregister_transport failed: %s", e)
    LOG.info("adapter shutdown complete")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Cursus headless adapter")
    parser.add_argument("--agent-id", required=True)
    parser.add_argument("--kind", default="headless")
    parser.add_argument("--endpoint", required=True, help="harness daemon stdin FIFO path")
    parser.add_argument("--harness", required=True, choices=["claude-code", "codex", "opencode", "kimi-cli"])
    parser.add_argument("--cred-class", default="oauth", choices=["oauth", "api_key"])
    parser.add_argument("--nats-url", default=os.environ.get("CURSUS_NATS_URL", "nats://127.0.0.1:4222"))
    parser.add_argument("--mcp-url", default=os.environ.get("CURSUS_MCP_URL") or os.environ.get("HATS_RELAY_MESH_MCP_URL"))
    parser.add_argument("--transport-id-out", default="")
    parser.add_argument("--log-level", default=os.environ.get("CURSUS_LOG_LEVEL", "INFO"))
    args = parser.parse_args()
    if not args.mcp_url:
        parser.error("set CURSUS_MCP_URL or pass --mcp-url")

    logging.basicConfig(
        level=getattr(logging, args.log_level.upper(), logging.INFO),
        format="%(asctime)s cursus-adapter %(levelname)s %(message)s",
    )
    return asyncio.run(run_adapter(args))


if __name__ == "__main__":
    sys.exit(main())
