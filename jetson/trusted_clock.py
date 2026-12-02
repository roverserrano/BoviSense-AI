"""UTC authenticated by the backend, advanced without changing Linux's clock.

Bootstrap messages are purpose separated from C1/R1 and never execute commands.
The phone and ESP32 only relay them; neither needs the shared secret.
"""
import hashlib
import hmac
import math
import os
import re
import secrets
import time

ID = re.compile(r"^[a-f0-9]{32}$")
DEVICE = re.compile(r"^[a-f0-9]{16}$")
MAX_EXCHANGE_SECONDS = 6.0
CHALLENGE_SECONDS = 30.0
MAX_CLOCK_AGE_SECONDS = 1800.0


def elapsed_clock():
    # Linux BOOTTIME also advances during suspend; CLOCK_MONOTONIC does not.
    if hasattr(time, "CLOCK_BOOTTIME"):
        return time.clock_gettime(time.CLOCK_BOOTTIME)
    return time.monotonic()


def mac(payload, key):
    return hmac.new(key, payload.encode("ascii"), hashlib.sha256).hexdigest()[:32]


def device_tag(device_id):
    return hashlib.sha256(device_id.encode("ascii")).hexdigest()[:16]


class TrustedClock:
    def __init__(self, monotonic=None, wall=None):
        self.monotonic = monotonic or elapsed_clock
        self.wall = wall or time.time
        self.anchor_utc = None
        self.anchor_mono = None
        self.uncertainty = None

    def now(self):
        if self.anchor_utc is None:
            # Legacy C1 clients retain the original system-clock validation.
            return self.wall()
        return self.anchor_utc + self.monotonic() - self.anchor_mono

    @property
    def ready(self):
        return (self.anchor_mono is not None
                and 0 <= self.monotonic() - self.anchor_mono <= MAX_CLOCK_AGE_SECONDS
                and self.uncertainty + (self.monotonic() - self.anchor_mono) * 0.0001 <= 4.0)

    def set(self, utc, uncertainty):
        if not math.isfinite(utc) or not 0 <= uncertainty <= MAX_EXCHANGE_SECONDS / 2:
            raise ValueError("invalid time sample")
        self.anchor_utc = utc
        self.anchor_mono = self.monotonic()
        self.uncertainty = uncertainty

    def worker_environment(self):
        if self.anchor_utc is None:
            return {}
        return {"BOVISENSE_CLOCK_UTC": repr(self.anchor_utc),
                "BOVISENSE_CLOCK_MONOTONIC": repr(self.anchor_mono)}


def worker_clock():
    clock = TrustedClock()
    try:
        utc = float(os.environ["BOVISENSE_CLOCK_UTC"])
        mono = float(os.environ["BOVISENSE_CLOCK_MONOTONIC"])
        if math.isfinite(utc) and math.isfinite(mono) and 0 <= clock.monotonic() - mono <= MAX_CLOCK_AGE_SECONDS:
            clock.anchor_utc, clock.anchor_mono, clock.uncertainty = utc, mono, 0.0
    except (KeyError, ValueError):
        pass
    return clock


class ClockHandshake:
    def __init__(self, key, clock, device_id=None):
        self.key, self.clock = key, clock
        self.device = device_tag(device_id or os.environ.get("IOT_DEVICE_ID", "jetson-01"))
        self.pending = None
        self.accepted = None

    def signed(self, *fields):
        payload = "|".join(fields)
        return payload + "|" + mac(payload, self.key)

    def handle(self, frame, active=False):
        if not isinstance(frame, str) or len(frame) > 180 or not frame.isascii():
            raise ValueError("invalid time envelope")
        fields = frame.split("|")
        if len(fields) not in (4, 6) or fields[0] not in {"A1", "F1"}:
            raise ValueError("invalid time envelope")
        if not ID.fullmatch(fields[1]) or fields[2] != self.device or not ID.fullmatch(fields[-1]):
            raise ValueError("invalid time device or identifier")
        if not hmac.compare_digest(mac("|".join(fields[:-1]), self.key), fields[-1]):
            raise ValueError("invalid time signature")
        now = self.clock.monotonic()
        request = fields[1]
        if fields[0] == "A1":
            if len(fields) != 4:
                raise ValueError("invalid time request")
            if self.pending and self.pending[0] == request and now - self.pending[2] <= CHALLENGE_SECONDS:
                return self.pending[3]
            if self.pending and now - self.pending[2] < 1.0:
                raise ValueError("time bootstrap rate limited")
            nonce = secrets.token_hex(16)
            reply = self.signed("B1", request, self.device, nonce)
            self.pending = (request, nonce, now, reply)
            return reply
        if len(fields) != 6 or not ID.fullmatch(fields[3]) or not re.fullmatch(r"[0-9]{13}", fields[4]):
            raise ValueError("invalid time grant")
        # Retransmission recovers a lost ACK, never applies a grant twice.
        if self.accepted and self.accepted[0] == frame and now - self.accepted[2] <= CHALLENGE_SECONDS:
            return self.accepted[1]
        if not self.pending or fields[1:4] != [self.pending[0], self.device, self.pending[1]]:
            raise ValueError("time challenge missing or consumed")
        elapsed = now - self.pending[2]
        self.pending = None
        if elapsed < 0 or elapsed > CHALLENGE_SECONDS:
            raise ValueError("time challenge expired")
        utc = int(fields[4]) / 1000.0 + elapsed / 2.0
        status = "OK"
        if elapsed > MAX_EXCHANGE_SECONDS:
            status = "RETRY"
        elif active:
            # Never move a running count's UTC anchor or worker ordering.
            if not self.clock.ready or abs(self.clock.now() - utc) > 4.0:
                status = "BUSY"
        else:
            self.clock.set(utc, elapsed / 2.0)
        timestamp = str(int(self.clock.now() * 1000)) if status == "OK" else "0"
        reply = self.signed("K1", request, self.device, fields[3], status, timestamp)
        self.accepted = (frame, reply, now)
        return reply
