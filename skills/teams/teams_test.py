"""Hermetic tests of the read-only guard and the link parser of teams.py (no network, no token)."""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import teams  # noqa: E402


def call(tool, parameters=None):
    return {"name": "execute-tool", "arguments": {"tool_name": tool, "parameters": parameters or {}}}


def refused(method, params):
    try:
        teams.check(method, params)
    except teams.Refused:
        return True
    return False


def test_guard():
    for tool in sorted(teams.READ_TOOLS - {"search-query"}):
        assert not refused("tools/call", call(tool, {"chatId": "19:x"})), tool
    assert not refused("initialize", {})
    assert not refused("notifications/initialized", {})
    for tool in ("send-chat-message", "reply-to-channel-message", "send-mail", "delete-team-channel", "create-chat",
                 "set-chat-message-reaction", "download-bytes", "pin-chat-message"):
        assert refused("tools/call", call(tool)), tool
    assert refused("tools/list", {})
    assert refused("tools/call", {"name": "search-tools", "arguments": {"query": "x"}})
    assert refused("tools/call", {"name": "execute-tool", "arguments": {"tool_name": "list-chats"}})
    ok = {"body": {"requests": [{"entityTypes": ["chatMessage"], "query": {"queryString": "x"}}]}}
    assert not refused("tools/call", call("search-query", ok))
    for bad in ({"body": {"requests": [{"entityTypes": ["driveItem"]}]}},
                {"body": {"requests": [{"entityTypes": ["chatMessage", "message"]}]}},
                {"body": {"requests": []}},
                {"body": {"requests": [{"entityTypes": ["chatMessage"]}]}, "extra": 1}):
        assert refused("tools/call", call("search-query", bad)), bad


def test_links():
    channel = "19:abc@thread.tacv2"
    base = f"https://teams.microsoft.com/l/message/{channel}"
    root = teams.parse_link(f"{base}/111?tenantId=t&groupId=g&parentMessageId=111")
    assert root == {"kind": "channel", "team": "g", "channel": channel, "message": "111"}
    reply = teams.parse_link(f"{base}/222?groupId=g&parentMessageId=111")
    assert reply["message"] == "111"
    assert teams.parse_link(f"https://teams.microsoft.com/l/channel/{channel}/Name?groupId=g") == {
        "kind": "channel", "team": "g", "channel": channel}
    chat = teams.parse_link("https://teams.microsoft.com/l/message/19%3Axyz%40thread.v2/333?context=%7B%7D")
    assert chat == {"kind": "chat", "chat": "19:xyz@thread.v2", "message": "333"}
    assert teams.parse_link("https://teams.microsoft.com/l/chat/19:xyz@unq.gbl.spaces/0") == {
        "kind": "chat", "chat": "19:xyz@unq.gbl.spaces"}
    for bad in ("https://example.com/x", "https://teams.microsoft.com/l/message/nothread/1"):
        try:
            teams.parse_link(bad)
        except teams.Failure:
            continue
        raise AssertionError(bad)


if __name__ == "__main__":
    test_guard()
    test_links()
    print("teams: guard and links ok")
