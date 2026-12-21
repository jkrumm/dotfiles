#!/usr/bin/env python3.14
"""Read Microsoft Teams read-only through the IU M365 MCP server, on the owner's personal grant (mini only).

    teams.py link URL                       # a channel thread, or a chat message plus the chat's newest messages
    teams.py chats [--top N] [--search W]   # my chats, newest activity first
    teams.py chat CHAT_ID [--top N] [--since ISO]
    teams.py channel TEAM_ID CHANNEL_ID [--top N] [--replies]
    teams.py thread TEAM_ID CHANNEL_ID MESSAGE_ID
    teams.py teams | channels TEAM_ID
    teams.py search "words" [--size N]      # chat and channel messages, Microsoft Search

Read-only by code. The grant behind the token carries the MCP app's full scope set (mail send, chat write, channel
delete). Every JSON-RPC call passes check() before any request: only initialize, notifications/initialized and
tools/call of execute-tool with a tool in READ_TOOLS; search-query only for chat messages.

The token chain has one writer. The token is the teamchat reader's (~/.local/state/athena/m365/tokens.json,
ATHENA_M365_DIR moves it). A valid access token is read without the lock (the file is replaced atomically); a refresh
goes through the installed m365_read.refresh under its exclusive flock, so this tool and the hourly teams-read job
never rotate the refresh token at the same time. TEAMS_M365_LIBEXEC moves the installed copy.

Output is JSON on stdout: message text and names of colleagues and students, so keep it out of every repository.
An error is one line on stderr and exit 1.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.parse
from collections.abc import Mapping
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

READ_TOOLS = frozenset({
    "list-joined-teams", "list-team-channels", "get-team-channel",
    "list-channel-messages", "list-channel-message-replies", "get-channel-message",
    "list-chats", "get-chat", "list-chat-members",
    "list-chat-messages", "get-chat-message", "list-chat-message-replies", "list-pinned-chat-messages",
    "search-query",
})
RPC_METHODS = frozenset({"initialize", "notifications/initialized", "tools/call"})
SEARCH_TYPES = frozenset({"chatMessage"})
MAX_TOP = 50
REPLY_PAGES = 10
TOKEN_MARGIN_SECONDS = 300
BUSY_TRIES = 20


class Refused(Exception):
    """A call outside the read allowlist; raised before any request."""


class Failure(Exception):
    """A failure to report as one line."""


def check(method: str, params: Mapping[str, Any]) -> None:
    if method not in RPC_METHODS:
        raise Refused(f"method {method}")
    if method != "tools/call":
        return
    if set(params) != {"name", "arguments"} or params["name"] != "execute-tool":
        raise Refused("only execute-tool")
    arguments = params["arguments"]
    if not isinstance(arguments, Mapping) or set(arguments) != {"tool_name", "parameters"}:
        raise Refused("arguments")
    tool, parameters = arguments["tool_name"], arguments["parameters"]
    if tool not in READ_TOOLS or not isinstance(parameters, Mapping):
        raise Refused(f"tool {tool}")
    if tool == "search-query":
        body = parameters.get("body")
        requests = body.get("requests") if isinstance(body, Mapping) else None
        if set(parameters) != {"body"} or not isinstance(requests, list) or not requests:
            raise Refused("search-query shape")
        for request in requests:
            types = request.get("entityTypes") if isinstance(request, Mapping) else None
            if not isinstance(types, list) or not types or not set(types) <= SEARCH_TYPES:
                raise Refused("search-query entity types")


# ------------------------------------------------------------------------------------------------------------ links


def parse_link(url: str) -> dict[str, str]:
    """A Teams link: {"kind": "channel", team, channel, message?} or {"kind": "chat", chat, message?}."""
    parts = urllib.parse.urlsplit(url.strip())
    query = {k: v[0] for k, v in urllib.parse.parse_qs(parts.query).items()}
    segments = [urllib.parse.unquote(s) for s in parts.path.split("/") if s]
    if len(segments) < 3 or segments[0] != "l" or segments[1] not in ("message", "channel", "chat"):
        raise Failure("not a Teams message, channel or chat link")
    thread = segments[2]
    message = segments[3] if segments[1] == "message" and len(segments) > 3 else None
    team = query.get("groupId")
    if team and thread.endswith(("@thread.tacv2", "@thread.skype")):
        found = {"kind": "channel", "team": team, "channel": thread}
        parent = query.get("parentMessageId")
        root = parent if parent and parent != "0" else message
        if root:
            found["message"] = root
        return found
    if thread.startswith("19:"):
        found = {"kind": "chat", "chat": thread}
        if message and message != "0":
            found["message"] = message
        return found
    raise Failure("link names neither a channel (groupId) nor a chat")


# ------------------------------------------------------------------------------------------------------------ client


def _m365() -> Any:
    libexec = Path(os.environ.get("TEAMS_M365_LIBEXEC") or Path.home() / ".local/libexec/teamchat-m365")
    if not (libexec / "m365_read.py").is_file():
        raise Failure(f"no m365_read.py in {libexec}: this runs on the mini, where the teamchat app installs it")
    sys.path.insert(0, str(libexec))
    import m365_read  # noqa: PLC0415

    return m365_read


def _valid_access(paths: Any) -> str | None:
    try:
        entry = json.loads(paths.tokens.read_bytes())["m365"]
    except (OSError, ValueError, KeyError, TypeError):
        return None
    token, expires = entry.get("accessToken"), entry.get("expiresAt")
    if isinstance(token, str) and token and isinstance(expires, int | float):
        if expires / 1000 > time.time() + TOKEN_MARGIN_SECONDS:
            return token
    return None


def access_token(m: Any) -> tuple[str, str]:
    paths = m.Paths.from_env(os.environ)
    try:
        base = m.base_url(None, paths)
    except m.ReadError as failure:
        raise Failure(f"no MCP base URL pinned in channel.json: {failure.code}") from None
    token = _valid_access(paths)
    if token:
        return base, token
    for _ in range(BUSY_TRIES):
        try:
            with m.exclusive(paths):
                token = _valid_access(paths)  # the job may have refreshed while we waited
                if token:
                    return base, token
                token = m.refresh(paths, base, m.http_post, lambda: datetime.now(UTC))
                m.Status(paths).save(token_refreshed_at=m.iso(datetime.now(UTC)), last_error=None)
                return base, token
        except m.ReadError as failure:
            if failure.code != "busy":
                raise Failure(f"token: {failure.code} (teamchat AGENTS.md, 'Recovering the token')") from None
            time.sleep(3)
    raise Failure("token: busy, the hourly teams-read job holds the lock; try again in a few minutes")


class Client:
    def __init__(self) -> None:
        self.m = _m365()
        self.base, self.token = access_token(self.m)
        self.session: str | None = None
        self.next_id = 0
        self._rpc("initialize", {"protocolVersion": self.m.PROTOCOL_VERSION, "capabilities": {},
                                 "clientInfo": {"name": "teams-skill", "version": "1"}})
        self._rpc("notifications/initialized", {}, notify=True)

    def _rpc(self, method: str, params: Mapping[str, Any], *, notify: bool = False) -> Any:
        check(method, params)
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   "Authorization": f"Bearer {self.token}", "MCP-Protocol-Version": self.m.PROTOCOL_VERSION}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        message: dict[str, Any] = {"jsonrpc": "2.0", "method": method, "params": dict(params)}
        if not notify:
            self.next_id += 1
            message["id"] = self.next_id
        try:
            response = self.m._checked(self.m.http_post(f"{self.base}/mcp", json.dumps(message).encode(), headers))
        except self.m.ReadError as failure:
            raise Failure(f"mcp: {failure.code}") from None
        self.session = response.headers.get("mcp-session-id") or self.session
        if notify:
            return None
        payload = self.m._jsonrpc_payload(response.body)
        if "error" in payload or not isinstance(payload.get("result"), dict):
            raise Failure(f"mcp: {str(payload.get('error'))[:300]}")
        return payload["result"]

    def tool(self, name: str, parameters: Mapping[str, Any]) -> dict[str, Any]:
        result = self._rpc("tools/call", {"name": "execute-tool",
                                          "arguments": {"tool_name": name, "parameters": dict(parameters)}})
        texts = [c.get("text") for c in result.get("content") or [] if isinstance(c, dict) and c.get("type") == "text"]
        if result.get("isError"):
            raise Failure(f"{name}: {' '.join(str(t) for t in texts)[:400]}")
        value = result.get("structuredContent")
        if value is None and texts and isinstance(texts[0], str):
            try:
                value = json.loads(texts[0])
            except ValueError:
                value = None
        if not isinstance(value, dict):
            raise Failure(f"{name}: unexpected answer")
        return value

    def pages(self, name: str, parameters: Mapping[str, Any], limit: int = REPLY_PAGES) -> tuple[list[dict[str, Any]], bool]:
        """Every page up to limit; True when pages were left unread (the caller says so in its output)."""
        items: list[dict[str, Any]] = []
        token = None
        for _ in range(limit):
            page = self.tool(name, {**parameters, **({"skipToken": token} if token else {})})
            items += [v for v in page.get("value") or [] if isinstance(v, dict)]
            token = self.m._skip_token(page.get("@odata.nextLink"))
            if not token:
                return items, False
        return items, True


# ------------------------------------------------------------------------------------------------------------ shapes


def _text(m: Any, message: Mapping[str, Any]) -> str:
    body = message.get("body") if isinstance(message.get("body"), dict) else {}
    content = body.get("content") if isinstance(body.get("content"), str) else ""
    if str(body.get("contentType", "html")).lower() == "text":
        return content.strip()
    return m.html_to_text(content)[0]


def message_row(m: Any, message: Mapping[str, Any]) -> dict[str, Any]:
    sender = message.get("from") if isinstance(message.get("from"), dict) else {}
    who = (sender.get("user") or sender.get("application") or {}) if sender else {}
    row: dict[str, Any] = {"id": message.get("id"), "at": message.get("createdDateTime"),
                           "from": who.get("displayName"), "text": _text(m, message)}
    if message.get("lastEditedDateTime"):
        row["edited"] = message["lastEditedDateTime"]
    if message.get("deletedDateTime"):
        row["deleted"] = True
    if message.get("messageType") not in (None, "message"):
        row["type"] = message.get("messageType")
    attachments = [a.get("name") or a.get("contentType") for a in message.get("attachments") or [] if isinstance(a, dict)]
    if attachments:
        row["attachments"] = attachments
    if message.get("replyToId"):
        row["replyTo"] = message["replyToId"]
    return row


def _rows(m: Any, messages: list[dict[str, Any]], *, system: bool) -> list[dict[str, Any]]:
    kept = [x for x in messages if system or x.get("messageType") in (None, "message")]
    return sorted((message_row(m, x) for x in kept), key=lambda r: r.get("at") or "")


def _values(page: Mapping[str, Any]) -> list[dict[str, Any]]:
    return [v for v in page.get("value") or [] if isinstance(v, dict)]


# ------------------------------------------------------------------------------------------------------------ commands


def cmd_thread(c: Client, team: str, channel: str, message: str, system: bool) -> dict[str, Any]:
    ids = {"teamId": team, "channelId": channel, "chatMessageId": message}
    root = c.tool("get-channel-message", ids)
    replies, cut = c.pages("list-channel-message-replies", ids)
    found = {"team": team, "channel": channel, "root": message_row(c.m, root), "replies": _rows(c.m, replies, system=system)}
    if cut:
        found["truncated"] = f"only the first {REPLY_PAGES} reply pages were read"
    return found


def cmd_channel(c: Client, team: str, channel: str, top: int, replies: bool, system: bool) -> dict[str, Any]:
    page = c.tool("list-channel-messages", {"teamId": team, "channelId": channel, "top": top})
    posts = _rows(c.m, _values(page), system=system)
    if replies:
        for post in posts:
            ids = {"teamId": team, "channelId": channel, "chatMessageId": post["id"]}
            replies, cut = c.pages("list-channel-message-replies", ids)
            post["replies"] = _rows(c.m, replies, system=system)
            if cut:
                post["truncated"] = f"only the first {REPLY_PAGES} reply pages were read"
    return {"team": team, "channel": channel, "posts": posts}


def cmd_chat(c: Client, chat: str, top: int, since: str | None, system: bool) -> dict[str, Any]:
    parameters: dict[str, Any] = {"chatId": chat, "top": top}
    if since:
        parameters |= {"orderby": ["lastModifiedDateTime desc"], "filter": f"lastModifiedDateTime gt {since}"}
    else:
        parameters["orderby"] = ["createdDateTime desc"]
    info = c.tool("get-chat", {"chatId": chat})
    page = c.tool("list-chat-messages", parameters)
    return {"chat": chat, "topic": info.get("topic"), "chatType": info.get("chatType"),
            "messages": _rows(c.m, _values(page), system=system)}


def cmd_chats(c: Client, top: int, search: str | None) -> dict[str, Any]:
    """The newest chats; with search, the chats Graph's topic filter returns (at most MAX_TOP) plus the newest chats
    with a member of that name. list-chats has no paging the server honours (skipToken returns the same page, skip is
    refused), so a match outside both can be missed: the output says what was searched."""
    parameters: dict[str, Any] = {"top": top, "expand": ["members", "lastMessagePreview"],
                                  "orderby": ["lastMessagePreview/createdDateTime desc"]}
    chats = _values(c.tool("list-chats", parameters))
    if search:
        quoted = search.replace("'", "''")
        by_topic = _values(c.tool("list-chats", {**parameters, "top": MAX_TOP, "filter": f"contains(topic, '{quoted}')"}))
        seen = {x.get("id") for x in chats}
        chats += [x for x in by_topic if x.get("id") not in seen]
    rows = []
    for chat in chats:
        members = [x.get("displayName") for x in chat.get("members") or [] if isinstance(x, dict)]
        preview = chat.get("lastMessagePreview") if isinstance(chat.get("lastMessagePreview"), dict) else {}
        sender = (preview.get("from") or {}).get("user") or {}
        row = {"id": chat.get("id"), "type": chat.get("chatType"), "topic": chat.get("topic"), "members": members,
               "last": preview.get("createdDateTime"), "lastFrom": sender.get("displayName"),
               "lastText": _text(c.m, preview)[:200] if preview else None}
        haystack = " ".join(str(v) for v in (row["topic"], *members)).lower()
        if not search or search.lower() in haystack:
            rows.append(row)
    found: dict[str, Any] = {"chats": rows}
    if search:
        found["searched"] = f"topic via Graph's filter (at most {MAX_TOP}), member names over the newest {top}; for a person, try search"
    return found


def cmd_search(c: Client, words: str, size: int) -> dict[str, Any]:
    body = {"requests": [{"entityTypes": ["chatMessage"], "query": {"queryString": words}, "from": 0, "size": size}]}
    answer = c.tool("search-query", {"body": body})
    hits = []
    for response in _values(answer)[:1]:
        for container in response.get("hitsContainers") or []:
            for hit in container.get("hits") or []:
                res = hit.get("resource") or {}
                channel = res.get("channelIdentity") or {}
                hits.append({"summary": hit.get("summary"), "at": res.get("createdDateTime"),
                             "from": ((res.get("from") or {}).get("emailAddress") or {}).get("name"),
                             "chat": res.get("chatId"), "team": channel.get("teamId"),
                             "channel": channel.get("channelId"), "message": res.get("id")})
    return {"query": words, "hits": hits}


def run(args: argparse.Namespace) -> Any:
    top = max(1, min(args.top, MAX_TOP)) if getattr(args, "top", None) else MAX_TOP
    if args.command == "link":
        where = parse_link(args.url)
        c = Client()
        if where["kind"] == "channel":
            if "message" in where:
                return cmd_thread(c, where["team"], where["channel"], where["message"], args.system)
            return cmd_channel(c, where["team"], where["channel"], top, False, args.system)
        found = cmd_chat(c, where["chat"], top, None, args.system)
        if "message" in where:
            linked = c.tool("get-chat-message", {"chatId": where["chat"], "chatMessageId": where["message"]})
            found["linked"] = message_row(c.m, linked)
        return found
    c = Client()
    match args.command:
        case "thread":
            return cmd_thread(c, args.team, args.channel, args.message, args.system)
        case "channel":
            return cmd_channel(c, args.team, args.channel, top, args.replies, args.system)
        case "chat":
            return cmd_chat(c, args.chat, top, args.since, args.system)
        case "chats":
            return cmd_chats(c, top, args.search)
        case "teams":
            teams = _values(c.tool("list-joined-teams", {}))
            return {"teams": [{"id": t.get("id"), "name": t.get("displayName")} for t in teams]}
        case "channels":
            channels = _values(c.tool("list-team-channels", {"teamId": args.team}))
            return {"team": args.team, "channels": [{"id": x.get("id"), "name": x.get("displayName")} for x in channels]}
        case "search":
            return cmd_search(c, args.words, max(1, min(args.size, 50)))
    raise Failure(f"unknown command {args.command}")


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="teams.py", description="Read Microsoft Teams, read-only (mini only).")
    sub = p.add_subparsers(dest="command", required=True)

    def add(name: str, help_text: str, *, top: int | None = None) -> argparse.ArgumentParser:
        s = sub.add_parser(name, help=help_text)
        if top is not None:
            s.add_argument("--top", type=int, default=top, help=f"messages, at most {MAX_TOP} (default {top})")
        s.add_argument("--system", action="store_true", help="keep system events (joins, renames, calls)")
        return s

    add("link", "a Teams link: channel thread, channel, or chat message", top=30).add_argument("url")
    s = add("thread", "a channel post with all replies")
    for name in ("team", "channel", "message"):
        s.add_argument(name)
    s = add("channel", "recent posts of a channel", top=20)
    s.add_argument("team")
    s.add_argument("channel")
    s.add_argument("--replies", action="store_true", help="fetch each post's replies")
    s = add("chat", "recent messages of a chat, oldest first", top=30)
    s.add_argument("chat")
    s.add_argument("--since", help="ISO time, e.g. 2026-12-01T00:00:00Z")
    s = add("chats", "my chats, newest activity first", top=30)
    s.add_argument("--search", help="keep chats whose topic or a member name contains this")
    add("teams", "joined teams")
    add("channels", "channels of a team").add_argument("team")
    s = add("search", "search chat and channel messages")
    s.add_argument("words")
    s.add_argument("--size", type=int, default=25)
    return p


def main(argv: list[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        result = run(args)
    except (Failure, Refused) as failure:
        print(f"teams: {failure}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
