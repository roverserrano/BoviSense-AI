"""Contrato real Node -> C++ -> Python y Python -> C++ -> Node, sin equipos/red."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "jetson"))
from trusted_clock import TrustedClock, ClockHandshake
SPEC = importlib.util.spec_from_file_location("protocol", ROOT / "jetson/secure_protocol.py")
PROTOCOL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROTOCOL)
KEY = bytes.fromhex("11" * 32)  # Clave publica exclusiva de prueba.
NOW = 2000000000


class ContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.directory.cleanup)
        cls.binary = str(Path(cls.directory.name) / "bridge-tests")
        subprocess.run(["g++", "-std=c++11", "-Wall", "-Wextra", "-Werror", "-pedantic",
                        str(ROOT / "comunicacion-iot/tests/test_bridge_protocol.cpp"), "-o", cls.binary], check=True)

    def test_firmware_transport_logic(self):
        subprocess.run([self.binary], check=True, capture_output=True, text=True)

    def test_lcd_progress_and_optional_nonblocking_driver(self):
        binary = str(Path(self.directory.name) / 'lcd-tests')
        subprocess.run(['g++', '-std=c++11', '-Wall', '-Wextra', '-Werror', '-pedantic',
                        str(ROOT / 'comunicacion-iot/tests/test_bridge_display.cpp'), '-o', binary], check=True)
        subprocess.run([binary], check=True, capture_output=True, text=True)

    def test_six_commands_and_all_receiver_states_across_three_languages(self):
        source = """
const p = require('./backend/src/services/iotProtocol');
const key = Buffer.alloc(32, 17);
console.log(JSON.stringify(Object.values(p.COMMANDS).map((command, i) => {
 const requestId = (i + 1).toString(16).repeat(32);
 const sessionId = ['H','P'].includes(command) ? '-' : 'a'.repeat(32);
 return p.commandFrame({requestId, sessionId, command, expires: 2000000060}, key);
})));
"""
        frames = json.loads(subprocess.run(["node", "-e", source], cwd=ROOT, check=True, capture_output=True, text=True).stdout)
        responses, vectors = [], []
        for frame in frames:
            request, _, command, session = PROTOCOL.parse_command(frame, KEY, NOW)
            statuses = ["READY", "IDLE", "RUNNING"] if command in {"H", "P"} else sorted(PROTOCOL.STATES)
            for status in statuses:
                count = 27 if session != "-" and status in {"RUNNING", "STOPPED", "RESULT"} else None
                completed = NOW if status in {"STOPPED", "RESULT"} else None
                reply = PROTOCOL.response_frame(request, session, status, count, completed, KEY, NOW)
                vectors.append(frame + "\t" + reply)
                responses.append(reply)
        subprocess.run([self.binary, "--frames"], input="\n".join(vectors), check=True, capture_output=True, text=True)
        node = """
const fs = require('node:fs');
const {responseFrame} = require('./backend/src/services/iotProtocol');
const frames = JSON.parse(fs.readFileSync(0, 'utf8'));
for (const frame of frames) responseFrame(frame, Buffer.alloc(32, 17));
console.log(frames.length);
"""
        result = subprocess.run(["node", "-e", node], cwd=ROOT, input=json.dumps(responses), check=True, capture_output=True, text=True)
        self.assertEqual(int(result.stdout), len(responses))

    def test_retried_command_never_executes_twice_on_jetson(self):
        with tempfile.TemporaryDirectory() as directory:
            protocol = PROTOCOL.SecureProtocol(KEY, Path(directory) / "state.db")
            self.addCleanup(protocol.close)
            for index, command in enumerate("HPSTQR", 1):
                request = format(index, "x") * 32
                session = "-" if command in "HP" else "a" * 32
                payload = f"C1|{request}|{NOW + 60}|{command}|{session}"
                frame = payload + "|" + PROTOCOL.sign(payload, KEY)
                executions = []
                def execute(code, session):
                    executions.append(code)
                    return {"status": "RUNNING"}
                replies = [protocol.handle(frame, execute, NOW + delay) for delay in (0, 6, 12)]
                self.assertEqual(executions, [command])
                self.assertEqual(len(set(replies)), 1)

    def test_authenticated_clock_bootstrap_node_cpp_python_then_normal_command(self):
        # Real server service, simulated Firestore only; no network/hardware.
        source = """
const fs = require('node:fs');
const input = JSON.parse(fs.readFileSync(0, 'utf8'));
process.env.IOT_SHARED_SECRET = '11'.repeat(32);
process.env.IOT_DEVICE_ID = 'jetson-01';
const { createClockSyncService } = require('./backend/src/services/clockSyncService');
const docs = new Map(input.docs || []);
const db = {
 collection: name => ({doc: id => ({path: name + '/' + id})}),
 runTransaction: async fn => fn({
   get: async ref => ({ref, exists: docs.has(ref.path), data: () => docs.get(ref.path)}),
   create: (ref, value) => docs.set(ref.path, value),
   update: (ref, value) => docs.set(ref.path, {...docs.get(ref.path), ...value})
 })
};
Date.now = () => input.now;
const iot = require('./backend/src/services/iotService').createIotService(db);
const operation = input.body.action === 'command' ? iot.issue('user', input.body)
 : input.body.action === 'response' ? iot.verify('user', input.body.frame)
 : createClockSyncService(db, () => input.now).synchronize('user', input.body);
operation
 .then(result => process.stdout.write(JSON.stringify({result, docs: [...docs]})))
 .catch(error => { console.error(error); process.exitCode = 1; });
"""
        docs = []

        def server(body, now=2000000000000):
            nonlocal docs
            output = subprocess.run(["node", "-e", source], cwd=ROOT,
                                    input=json.dumps({"body": body, "docs": docs, "now": now}),
                                    text=True, capture_output=True, check=True)
            data = json.loads(output.stdout)
            docs = data["docs"]
            return data["result"]

        ticks = [100.0]
        clock = TrustedClock(lambda: ticks[0], lambda: 1.0)
        handshake = ClockHandshake(KEY, clock, "jetson-01")
        begin = server({"action": "begin", "request_id": "a" * 32})["frame"]
        challenge = handshake.handle(begin)
        grant = server({"action": "grant", "frame": challenge})["frame"]
        ticks[0] += 2
        ack = handshake.handle(grant)
        verified = server({"action": "verify", "frame": ack}, 2000000002000)
        self.assertTrue(verified["synchronized"])
        self.assertEqual(len(docs), 1)  # No count, inventory or lease writes.
        vectors = f"{begin}\t{challenge}\n{grant}\t{ack}\n"
        subprocess.run([self.binary, "--frames"], input=vectors, text=True, capture_output=True, check=True)
        ticket = server({"action": "command", "command": "ESTADO", "request_id": "b" * 32}, 2000000002000)
        PROTOCOL.parse_command(ticket["frame"], KEY, int(clock.now()))
        reply = PROTOCOL.response_frame("b" * 32, "-", "IDLE", None, None, KEY, int(clock.now()))
        self.assertEqual(server({"action": "response", "frame": reply}, 2000000003000)["status"], "IDLE")


if __name__ == "__main__":
    unittest.main()
