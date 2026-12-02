"""Offline ARAN tool tests. Fixtures only: no distro, network, X3 or live config."""
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import threading
import types
import unittest


def load(name):
    path = str(Path(__file__).resolve().parents[1] / "bin" / name)
    spec = importlib.util.spec_from_loader(name, importlib.machinery.SourceFileLoader(name, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


api, agent = load("ddistro_api"), load("ddistro_agent")
TOKEN = "ab" * 24


def registry(state="ready", folder="/var/www/html/AranServer", server="AranServer"):
    return json.dumps({"id": "aran", "state": state, "server_folder": server, "folder": folder,
                       "setup": {"config_path": "config/config.php"}})


def config(token=TOKEN):
    return "<?php\nreturn array('token' => '%s');\n" % token


def install(**changes):
    value = {"host": "127.0.0.1", "port": 19000, "token": TOKEN}
    value.update(changes)
    return value


class FakeResponse:
    def __init__(self, status, body):
        self.status = status
        self.body = body if isinstance(body, bytes) else body.encode()

    def read(self, count):
        chunk, self.body = self.body[:count], self.body[count:]
        return chunk


class FakeConnection:
    def __init__(self, script, record):
        self.script = script
        self.record = record
        self.response = None

    def request(self, method, path, body=None, headers=None):
        self.record.append({"method": method, "path": path, "body": body, "headers": headers or {}})
        status, payload = self.script
        self.response = FakeResponse(status, payload)

    def getresponse(self):
        return self.response

    def close(self):
        self.record.append("closed")


def connect_to(status, body, record):
    def opener(host, port, timeout):
        record.append((host, port, timeout))
        return FakeConnection((status, body), record)
    return opener


class Installation(unittest.TestCase):
    def test_trusted_texts_pin_loopback_and_reject_other_shapes(self):
        found = agent.aran_install_from_texts(registry(), 'CUSTOM_MODS_PORT="19001"\n', config())
        self.assertEqual(found, {"host": "127.0.0.1", "port": 19001, "token": TOKEN})
        self.assertEqual(agent.aran_install_from_texts(registry(), "", config())["port"], 19000)
        for texts in (
            (registry(server="OtherServer"), "", config()),
            (registry(folder="/tmp/AranServer"), "", config()),
            (registry(state="unregistered"), "", config()),
            (registry(), "CUSTOM_MODS_PORT=80\n", config()),
            (registry(), "", config("CHANGE_ME_TOKEN")),
            (registry(), "", config() + config()),
        ):
            with self.assertRaises(agent.AranFailure):
                agent.aran_install_from_texts(*texts)
        with self.assertRaises(agent.AranFailure) as error:
            agent.aran_install_from_texts(registry(state="installing"), "", config())
        self.assertEqual(error.exception.code, "not_ready")

    def test_plan_uses_fixed_paths_and_rejects_a_supplied_url(self):
        census = agent.aran_plan({"operation": "census"})
        self.assertEqual((census["method"], census["path"], census["body"], census["write"]),
                         ("GET", "/AranServer/empire.php", None, False))
        preview = agent.aran_plan({"operation": "route_preview", "routeId": "route-1"})
        self.assertEqual(preview["path"], "/AranServer/trade-preview.php?routeId=route-1")
        with self.assertRaises(agent.PolicyError):
            agent.aran_plan({"operation": "census", "url": "http://10.0.0.8/empire.php"})
        with self.assertRaises(agent.PolicyError):
            agent.aran_plan({"operation": "queue_trade", "requestId": "run-1", "generation": 1, "sequence": 1,
                             "routeId": "route-1", "revision": 1, "shipId": "SHIP-1", "requestedCycles": 9,
                             "reason": "queue it"})


class Transport(unittest.TestCase):
    def plan(self, operation="census"):
        if operation == "queue_dock":
            return agent.aran_plan({"operation": "queue_dock", "generation": 3, "sequence": 4, "stationId": "station-1",
                                    "sectorId": "1:2", "ships": [{"shipId": "SHIP-1", "requestId": "req-1"}],
                                    "reason": "queue the dock"})
        return agent.aran_plan({"operation": operation})

    def test_read_returns_the_body_without_the_token_or_a_redirect(self):
        record = []
        body = json.dumps({"generation": 3, "note": TOKEN, "token": "present"})
        result = agent.aran_perform(install(), self.plan(), connect_to(200, body, record))
        self.assertEqual(result, {"generation": 3, "note": "[redacted]"})
        self.assertNotIn(TOKEN, json.dumps(result))
        self.assertEqual(record[0], ("127.0.0.1", 19000, agent.ARAN_TIMEOUT))
        self.assertEqual(record[1]["path"], "/AranServer/empire.php")
        self.assertEqual(record[1]["headers"]["Authorization"], "Bearer " + TOKEN)
        self.assertEqual(record[-1], "closed")

    def test_redirect_is_not_followed_and_a_foreign_host_never_connects(self):
        record = []
        with self.assertRaises(agent.AranFailure) as error:
            agent.aran_perform(install(), self.plan(), connect_to(302, "", record))
        self.assertEqual(error.exception.code, "redirect_refused")
        self.assertEqual([item for item in record if isinstance(item, dict)],
                         [item for item in record if isinstance(item, dict)][:1])
        self.assertEqual(record[1]["path"], "/AranServer/empire.php")
        self.assertNotIn(TOKEN, error.exception.message)

        def boom(host, port, timeout):
            raise AssertionError((host, port, timeout))

        for bad in (install(host="10.0.0.8"), install(port=80), install(port=True)):
            with self.assertRaises(agent.AranFailure) as error:
                agent.aran_perform(bad, self.plan(), connect=boom)
            self.assertEqual(error.exception.code, "untrusted_install")

    def test_conflict_and_transport_errors_keep_their_codes(self):
        record = []
        with self.assertRaises(agent.AranFailure) as error:
            agent.aran_perform(install(), self.plan("queue_dock"), connect_to(409, '{"error":"conflict"}', record))
        self.assertEqual((error.exception.code, error.exception.unknown), ("conflict", False))
        self.assertEqual(json.loads(record[1]["body"]), {
            "operation": "queue-dock-batch", "generation": 3, "sequence": 4, "stationId": "station-1",
            "sectorId": "1:2", "ships": [{"shipId": "SHIP-1", "requestId": "req-1"}]})
        mutated = self.plan()
        mutated["path"] = "/AranServer/../secret"
        with self.assertRaises(agent.AranFailure) as error:
            agent.aran_perform(install(), mutated, connect=lambda *args: (_ for _ in ()).throw(AssertionError(args)))
        self.assertEqual(error.exception.code, "invalid_arguments")
        with self.assertRaises(agent.AranFailure) as error:
            agent.aran_perform(install(), self.plan("queue_dock"), connect_to(200, b"x" * (agent.ARAN_RESPONSE_LIMIT + 1), record))
        self.assertEqual((error.exception.code, error.exception.unknown), ("response_too_large", True))


class BrokerTool(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self.threads = agent.ThreadStore(None)
        self.client = io.BytesIO()
        self.broker = agent.Broker(types.SimpleNamespace(stdin=io.BytesIO()), None, self.client, self.threads,
                                   run_tool=lambda argv: (True, {"probe": "fixture"}))
        self.broker.aran_exchange = self.exchange
        self.seq = 0

    def exchange(self, plan):
        self.calls.append(plan)
        if plan["operation"] == "trade_history":
            raise agent.AranFailure("conflict", "ARAN refused the request")
        if plan["operation"] == "census":
            return {"generation": 3, "sequence": 4, "ships": [{"id": "SHIP-1"}]}
        if plan["operation"] == "queue_dock":
            body = plan["body"]
            row = {key: body[key] for key in ("generation", "sequence", "sectorId", "stationId")}
            return {"commands": [dict(row, **ship, status="queued") for ship in body["ships"]]}
        if plan["operation"] == "queue_trade":
            return dict(plan["body"], status="queued")
        return {"generation": 3, "sequence": 4, "commands": []}

    def send(self, method, params=None):
        self.seq += 1
        self.broker._handle_client(json.dumps({"id": self.seq, "method": method, "params": params or {}}).encode())
        return self.seq

    def messages(self):
        return [json.loads(line) for line in self.client.getvalue().splitlines()]

    def wait_for(self, match):
        for _ in range(500):
            found = [item for item in self.messages() if match(item)]
            if found:
                return found[0]
            threading.Event().wait(0.01)
        self.fail("no matching broker message")

    def reply(self, request_id):
        return self.wait_for(lambda item: item.get("id") == request_id and "method" not in item)

    def start(self):
        self.send("initialize", {"capabilities": {"experimentalApi": True, "ddistroEngine": "claude"}})
        started = self.reply(self.send("ddistro/external/thread/start", {"engine": "claude"}))["result"]
        turn = self.reply(self.send("ddistro/external/turn/start", {"threadId": started["threadId"]}))["result"]
        return started, turn["turn"]["id"]

    def call(self, thread, turn, arguments, call_id="call-1"):
        return self.send("ddistro/external/tool/call", {"threadId": thread, "turnId": turn, "callId": call_id,
                                                        "tool": "ddistro_aran", "arguments": arguments})

    def document(self, request_id):
        return json.loads(self.reply(request_id)["result"]["contentItems"][0]["text"])

    def test_declaration_is_launcher_only_and_public_api_stays_chat(self):
        started, _turn = self.start()
        declared = [tool["name"] for tool in started["tools"]]
        self.assertEqual(declared[-1], "ddistro_aran")
        self.assertIn("queue_dock", started["tools"][-1]["inputSchema"]["properties"]["operation"]["enum"])
        game = agent.Broker(types.SimpleNamespace(stdin=io.BytesIO()), None, io.BytesIO(), self.threads,
                            client_kind="game")
        self.assertEqual(game._declared_tools(), [])
        replies = []
        game._tool_reply = lambda *args: replies.append(args)
        game._start_tool({"id": 1, "params": {"tool": "ddistro_aran", "arguments": {"operation": "census"}}})
        self.assertEqual(replies[0][3]["code"], "permission_denied")
        handler = api.Handler.__new__(api.Handler)
        handler.server = types.SimpleNamespace(app=None)
        public = handler.route("GET", "/v1/capabilities", {}, "mod", "game")
        self.assertEqual(public["permissions"], ["chat"])
        self.assertFalse(public["game_actions"])

    def test_read_and_preview_do_not_queue(self):
        started, turn = self.start()
        census = self.document(self.call(started["threadId"], turn, {"operation": "census"}))
        self.assertEqual(census["data"]["ships"], [{"id": "SHIP-1"}])
        self.assertFalse(census["queued"])
        self.assertFalse(census["executed"])
        preview = {"operation": "dock_preview", "generation": 3, "sequence": 4, "stationId": "station-1",
                   "sectorId": "1:2", "ships": [{"shipId": "SHIP-1", "requestId": "req-1"}]}
        queued = self.document(self.call(started["threadId"], turn, preview, "preview"))
        self.assertEqual(queued["state"], "read")
        self.assertEqual(self.calls[-1]["body"]["operation"], "preview-dock-batch")
        self.assertFalse(any(item.get("method") == "ddistro/action/proposed" for item in self.messages()))

    def test_queue_runs_only_after_approval_and_cancel_sends_nothing(self):
        started, turn = self.start()
        thread = started["threadId"]
        arguments = {"operation": "queue_dock", "generation": 3, "sequence": 4, "stationId": "station-1",
                     "sectorId": "1:2", "ships": [{"shipId": "SHIP-1", "requestId": "req-1"}],
                     "reason": "queue the dock"}
        denied = self.call(thread, turn, arguments, "deny")
        proposal = self.wait_for(lambda item: item.get("method") == "ddistro/action/proposed")["params"]
        self.assertEqual(proposal["action"], "aran")
        self.assertNotIn(TOKEN, json.dumps(proposal))
        self.assertNotIn("authorization", json.dumps(proposal).lower())
        self.reply(self.send("ddistro/action/decide", {"proposalId": proposal["proposalId"], "threadId": thread,
                                                       "decision": "cancel"}))
        cancelled = self.document(denied)
        self.assertEqual(cancelled["state"], "cancelled")
        self.assertFalse(cancelled["queued"])
        self.assertFalse(self.calls)
        self.assertFalse(any(item.get("method") == "ddistro/action/updated" for item in self.messages()))
        self.reply(self.send("ddistro/external/turn/end", {"threadId": thread, "turnId": turn, "status": "completed"}))
        turn = self.reply(self.send("ddistro/external/turn/start", {"threadId": thread}))["result"]["turn"]["id"]
        approved = self.call(thread, turn, arguments, "allow")
        proposal = self.wait_for(lambda item: item.get("method") == "ddistro/action/proposed"
                                  and item["params"]["proposalId"] != proposal["proposalId"])["params"]
        self.reply(self.send("ddistro/action/decide", {"proposalId": proposal["proposalId"], "threadId": thread,
                                                       "decision": "approve"}))
        queued = self.document(approved)
        self.assertTrue(queued["queued"])
        self.assertFalse(queued["executed"])
        self.assertEqual(queued["x3"], "manual")
        self.assertEqual(self.calls[-1]["body"]["operation"], "queue-dock-batch")
        self.assertNotIn("token", self.calls[-1]["body"])

    def test_trade_approval_queues_the_exact_payload_once(self):
        started, turn = self.start()
        thread = started["threadId"]
        arguments = {"operation": "queue_trade", "generation": 3, "sequence": 4, "routeId": "route-1",
                     "shipId": "SHIP-1", "requestId": "run-1", "revision": 2, "requestedCycles": 3,
                     "reason": "queue the route"}
        queued_id = self.call(thread, turn, arguments, "trade")
        proposal = self.wait_for(lambda item: item.get("method") == "ddistro/action/proposed")["params"]
        self.assertEqual(self.calls, [])
        decision = {"proposalId": proposal["proposalId"], "threadId": thread, "decision": "approve"}
        self.reply(self.send("ddistro/action/decide", decision))
        result = self.document(queued_id)
        self.assertEqual(result["state"], "queued")
        self.assertFalse(result["executed"])
        self.assertEqual([item["body"] for item in self.calls], [proposal["change"]["body"]])
        self.assertIn("error", self.reply(self.send("ddistro/action/decide", decision)))

    def test_custom_mod_install_uses_only_its_fixed_loopback_route(self):
        settings = agent.aran_install_from_texts(registry(folder=agent.ARAN_CUSTOM_ROOT, server=""), "", config())
        calls = []
        agent.aran_perform(settings, agent.aran_plan({"operation": "census"}), connect_to(200, '{}', calls))
        self.assertEqual(calls[1]["path"], "/custom-mods/aran/empire.php")

    def test_server_conflict_reaches_the_model_without_a_secret(self):
        started, turn = self.start()
        result = self.document(self.call(started["threadId"], turn, {"operation": "trade_history"}))
        self.assertEqual(result["error"]["code"], "conflict")
        self.assertNotIn(TOKEN, json.dumps(result))
        self.assertFalse(result["queued"])
        self.assertFalse(result["executed"])


if __name__ == "__main__":
    unittest.main()
