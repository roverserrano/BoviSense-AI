import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from secure_protocol import SecureProtocol, sign, response_frame
from trusted_clock import TrustedClock, ClockHandshake, device_tag, worker_clock

KEY = bytes.fromhex("11" * 32)
REQUEST = "a" * 32
UTC = 1796074451.0


class ClockTests(unittest.TestCase):
    def setUp(self):
        self.tick = 100.0
        self.wall = 1.0  # Linux date intentionally wrong by decades.
        self.clock = TrustedClock(lambda: self.tick, lambda: self.wall)
        self.handshake = ClockHandshake(KEY, self.clock, "jetson-01")
        self.tag = device_tag("jetson-01")

    def signed(self, payload):
        return payload + "|" + sign(payload, KEY)

    def begin(self):
        return self.signed(f"A1|{REQUEST}|{self.tag}")

    def grant(self):
        challenge = self.handshake.handle(self.begin()).split("|")
        return self.signed(f"F1|{REQUEST}|{self.tag}|{challenge[3]}|{int(UTC * 1000)}")

    def test_bootstrap_ignores_wall_clock_and_preserves_c1_and_persisted_result(self):
        grant = self.grant()
        self.tick += 2
        self.assertEqual(self.handshake.handle(grant).split("|")[4], "OK")
        self.assertEqual(self.clock.now(), UTC + 1)
        self.assertTrue(self.clock.ready)
        self.wall = -100000.0
        self.tick += 1
        self.assertEqual(self.clock.now(), UTC + 2)
        with tempfile.TemporaryDirectory() as directory:
            protocol = SecureProtocol(KEY, Path(directory) / "state.db", clock=self.clock)
            self.addCleanup(protocol.close)
            command = self.signed(f"C1|{REQUEST}|{int(UTC + 62)}|H|-")
            replies = [protocol.handle(command, lambda *_: {"status": "IDLE"}) for _ in range(2)]
            self.assertEqual(replies[0], replies[1])
            self.assertEqual(int(replies[0].split("|")[5]), int(UTC + 2))
            result = {"session": REQUEST, "status": "RESULT", "count": 0, "completed": int(UTC)}
            protocol.save_result(result)
            self.tick += 100
            self.assertEqual(protocol.result(REQUEST)["completed"], int(UTC))

    def test_duplicate_grant_returns_same_ack_without_resetting_anchor(self):
        grant = self.grant()
        self.tick += 2
        ack = self.handshake.handle(grant)
        anchor = self.clock.anchor_mono
        self.tick += 3
        self.assertEqual(self.handshake.handle(grant), ack)
        self.assertEqual(self.clock.anchor_mono, anchor)

    def test_old_grant_cannot_survive_receiver_restart(self):
        grant = self.grant()
        restarted = ClockHandshake(KEY, self.clock, "jetson-01")
        with self.assertRaisesRegex(ValueError, "missing or consumed"):
            restarted.handle(grant)

    def test_tampering_and_wrong_device_are_rejected_before_setting_time(self):
        grant = self.grant()
        for frame in [grant[:-1] + ("0" if grant[-1] != "0" else "1"),
                      grant.replace(self.tag, "0" * 16)]:
            with self.assertRaises(ValueError):
                self.handshake.handle(frame)
        self.assertFalse(self.clock.ready)

    def test_delayed_exchange_requests_retry_and_consumes_challenge(self):
        grant = self.grant()
        self.tick += 7
        self.assertEqual(self.handshake.handle(grant).split("|")[4], "RETRY")
        self.assertFalse(self.clock.ready)
        self.tick += 31
        with self.assertRaises(ValueError):
            self.handshake.handle(grant)

    def test_expired_challenge_is_rejected(self):
        grant = self.grant()
        self.tick += 31
        with self.assertRaisesRegex(ValueError, "expired"):
            self.handshake.handle(grant)

    def test_running_count_keeps_original_anchor(self):
        self.clock.set(UTC, 0.1)
        anchor = self.clock.anchor_mono
        grant = self.grant()
        self.tick += 2
        self.assertEqual(self.handshake.handle(grant, active=True).split("|")[4], "OK")
        self.assertEqual(self.clock.anchor_mono, anchor)

    def test_running_count_rejects_large_change(self):
        self.clock.set(UTC - 3600, 0.1)
        grant = self.grant()
        self.tick += 2
        self.assertEqual(self.handshake.handle(grant, active=True).split("|")[4], "BUSY")
        self.assertLess(self.clock.now(), UTC - 3000)

    def test_repeated_begin_keeps_nonce_and_original_deadline(self):
        challenge = self.handshake.handle(self.begin())
        self.tick += 6
        self.assertEqual(self.handshake.handle(self.begin()), challenge)
        self.assertEqual(self.handshake.pending[2], 100)

    def test_reference_requires_refresh_and_worker_uses_same_anchor(self):
        self.clock.set(UTC, 0.1)
        env = self.clock.worker_environment()
        self.assertEqual(float(env["BOVISENSE_CLOCK_UTC"]), UTC)
        self.tick += 1801
        self.assertFalse(self.clock.ready)


    def test_worker_imports_same_reference_without_using_system_utc(self):
        self.clock.set(UTC, 0.1)
        with patch.dict('os.environ', self.clock.worker_environment()), \
                patch('trusted_clock.elapsed_clock', return_value=102.0):
            worker = worker_clock()
            self.assertEqual(worker.now(), UTC + 2)

    def test_worker_rejects_an_invalid_anchor(self):
        with patch.dict('os.environ', {'BOVISENSE_CLOCK_UTC': 'nan',
                                     'BOVISENSE_CLOCK_MONOTONIC': '0'}):
            self.assertIsNone(worker_clock().anchor_utc)


    def test_resync_cannot_put_final_response_before_its_preserved_completion(self):
        completed = int(UTC + 3)
        frame = response_frame(REQUEST, REQUEST, 'RESULT', 0, completed, KEY, int(UTC - 3))
        self.assertEqual(int(frame.split('|')[5]), completed)
        self.assertEqual(int(frame.split('|')[6]), completed)


class ReceiverClockTests(unittest.TestCase):
    def test_receiver_dispatches_bootstrap_without_executing_count_commands(self):
        from test_secure_protocol import ControllerTests
        ControllerTests.setUpClass()
        receiver = ControllerTests.module
        ticks = [100.0]
        clock = TrustedClock(lambda: ticks[0], lambda: 1.0)
        handshake = ClockHandshake(KEY, clock, "jetson-01")
        radio = Mock()
        radio.transmit_text.return_value = True
        controller = Mock()
        controller.is_worker_alive.return_value = False
        execute = Mock(return_value={"status": "IDLE"})
        with tempfile.TemporaryDirectory() as directory:
            protocol = SecureProtocol(KEY, Path(directory) / 'state.db', clock=clock)
            self.addCleanup(protocol.close)
            with patch.multiple(receiver, application_clock=clock, clock_handshake=handshake,
                                secure_protocol=protocol, count_controller=controller,
                                execute_secure_command=execute, STATUS_REPLY_REPEATS=1):
                payload = f'A1|{REQUEST}|{handshake.device}'
                receiver.maybe_reply_to_command(radio, payload + '|' + sign(payload, KEY))
                challenge = radio.transmit_text.call_args.args[0].split('|')
                self.assertEqual(challenge[0], 'B1')
                ticks[0] += 2
                payload = f'F1|{REQUEST}|{handshake.device}|{challenge[3]}|{int(UTC * 1000)}'
                receiver.maybe_reply_to_command(radio, payload + '|' + sign(payload, KEY))
                self.assertIn('|OK|', radio.transmit_text.call_args.args[0])
                execute.assert_not_called()
                payload = f'C1|{REQUEST}|{int(clock.now()) + 60}|H|-'
                receiver.maybe_reply_to_command(radio, payload + '|' + sign(payload, KEY))
                execute.assert_called_once_with('H', '-')
                self.assertEqual(radio.transmit_text.call_args.args[0].split('|')[5], str(int(clock.now())))


if __name__ == "__main__":
    unittest.main()
