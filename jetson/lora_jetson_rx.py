#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import time
import subprocess
import argparse
import fcntl
import json
import math
import os
import signal
import tempfile
import uuid
from pathlib import Path
import spidev

from secure_protocol import HEX_ID, STATES, SecureProtocol
from trusted_clock import TrustedClock, ClockHandshake

application_clock = TrustedClock()
clock_handshake = None

# =========================================================
# CONFIGURACIÓN
# =========================================================
SPI_BUS = 0
SPI_DEV = 0
SPI_SPEED_HZ = 10000
# El servicio se ejecuta como el usuario no privilegiado `cow`: /run no es
# escribible para ese usuario. Mantener el bloqueo junto al estado privado evita
# depender de un archivo creado previamente por root y sobrevive a reinicios.
SPI_LOCK_DIRECTORY = os.environ.get(
    "BOVISENSE_SPI_LOCK_DIRECTORY",
    str(Path.home() / ".local" / "state" / "bovisense"),
)

# Cableado confirmado (Jetson Orin Nano <-> SX1278), numeracion fisica:
#   pin 17 (3.3 V) -> VCC y RST   (RST puenteado a 3.3 V de forma permanente)
#   GND            -> GND
#   pin 19 -> MOSI, pin 21 -> MISO, pin 23 -> SCK, pin 24 -> NSS/CS
#   pin 31 -> DIO0
#
# El RST del SX1278 NO se controla por software: va fijo a 3.3 V. Este proceso
# no reclama ningun GPIO para reset y el pin 29 queda libre; no volver a
# cablear RST al 29 ni a manejarlo desde el receptor.
PIN_DIO0 = 31

FREQUENCY_HZ = 433_000_000
SYNC_WORD = 0xF3
SPREADING_FACTOR = 7
SIGNAL_BANDWIDTH_HZ = 125_000
CODING_RATE_DENOMINATOR = 5
CRC_ENABLED = True
TX_POWER_DBM = 17
DEBUG_INTERVAL_S = 5.0
STATUS_REPLY_REPEATS = 2
STATUS_REPLY_REPEAT_DELAY_S = 0.35
REGISTER_VERIFY_RETRIES = 4
LORA_INIT_ATTEMPTS = 3
COUNT_PROJECT_DIR = "/home/cow/Documents/Script"
COUNT_VENV_PYTHON = "/home/cow/Documents/Script/env_detection/bin/python3"
COUNT_SCRIPT_PATH = "/home/cow/Documents/Script/run_bovino.py"
COUNT_ENGINE_PATH = "/home/cow/Documents/proyecto/modelos/model_fp32.engine"
COUNT_SOURCE_URL = "csi://0"
COUNT_CSI_SENSOR_ID = 0
COUNT_CSI_WIDTH = 1920
COUNT_CSI_HEIGHT = 1080
COUNT_CSI_FPS = 30
COUNT_CSI_FLIP = 0
COUNT_NO_DISPLAY = True
COUNT_DISPLAY_WIDTH = 960
COUNT_DISPLAY_HEIGHT = 540
COUNT_LOG_PATH = "/home/cow/Documents/Script/run_bovino_lora.log"
COUNT_MAX_DURATION_SEC = 600
COUNT_STOP_TIMEOUT_SEC = 8
COUNT_WORKER_OPTIONS = []

# =========================================================
# REGISTROS SX127x
# =========================================================
REG_FIFO = 0x00
REG_OP_MODE = 0x01
REG_PA_CONFIG = 0x09
REG_FRF_MSB = 0x06
REG_FRF_MID = 0x07
REG_FRF_LSB = 0x08
REG_LNA = 0x0C
REG_FIFO_ADDR_PTR = 0x0D
REG_FIFO_TX_BASE_ADDR = 0x0E
REG_FIFO_RX_BASE_ADDR = 0x0F
REG_FIFO_RX_CURRENT_ADDR = 0x10
REG_IRQ_FLAGS_MASK = 0x11
REG_IRQ_FLAGS = 0x12
REG_RX_NB_BYTES = 0x13
REG_PKT_SNR_VALUE = 0x19
REG_PKT_RSSI_VALUE = 0x1A
REG_RSSI_VALUE = 0x1B
REG_MODEM_CONFIG_1 = 0x1D
REG_MODEM_CONFIG_2 = 0x1E
REG_SYMB_TIMEOUT_LSB = 0x1F
REG_PREAMBLE_MSB = 0x20
REG_PREAMBLE_LSB = 0x21
REG_PAYLOAD_LENGTH = 0x22
REG_MODEM_CONFIG_3 = 0x26
REG_DETECTION_OPTIMIZE = 0x31
REG_DETECTION_THRESHOLD = 0x37
REG_SYNC_WORD = 0x39
REG_VERSION = 0x42

MODE_LONG_RANGE_MODE = 0x80
MODE_LOW_FREQUENCY_MODE = 0x08
MODE_SLEEP = 0x00
MODE_STDBY = 0x01
MODE_TX = 0x03
MODE_RX_CONTINUOUS = 0x05

IRQ_RX_DONE_MASK = 0x40
IRQ_PAYLOAD_CRC_ERROR_MASK = 0x20
IRQ_VALID_HEADER_MASK = 0x10
IRQ_TX_DONE_MASK = 0x08
IRQ_CAD_DONE_MASK = 0x04
IRQ_FHSS_CHANGE_CHANNEL_MASK = 0x02
IRQ_CAD_DETECTED_MASK = 0x01
IRQ_ALL_CLEAR = 0xFF

EXPECTED_VERSION = 0x12
MAX_LORA_PAYLOAD_LENGTH = 220
FIFO_RX_BASE_ADDR = 0x00
FIFO_TX_BASE_ADDR = 0x80
SECURE_COMMAND_LABELS = {
    "H": "ESTADO",
    "P": "PREPARARCONTEO",
    "S": "INICIARCONTEO",
    "T": "DETENERCONTEO",
    "Q": "ESTADOCONTEO",
    "R": "RESULTADOCONTEO",
}
SECURE_STATUS_ALIASES = {
    "STOPPING": "RUNNING",
}

# Centinela: distingue "usa el conteo actual" de "este estado no lleva conteo".
# Evita adjuntar el conteo de otra sesion a un ERROR o a un IDLE.
_NO_COUNT = object()


def format_hex(value):
    return f"0x{value:02X}"


class SX1278Receiver:
    def __init__(self, crc_enabled=CRC_ENABLED, debug_interval_s=DEBUG_INTERVAL_S):
        self.spi = spidev.SpiDev()
        self.spi_lock_fd = None
        self.crc_enabled = crc_enabled
        self.debug_interval_s = debug_interval_s
        self.last_debug_at = 0.0

    def read_reg(self, reg):
        return self.spi.xfer2([reg & 0x7F, 0x00])[1]

    def write_reg(self, reg, value):
        self.spi.xfer2([reg | 0x80, value & 0xFF])

    def write_reg_checked(
        self,
        reg,
        value,
        label=None,
        retries=REGISTER_VERIFY_RETRIES,
    ):
        expected = value & 0xFF
        name = label or format_hex(reg)

        for attempt in range(1, retries + 1):
            self.write_reg(reg, expected)
            time.sleep(0.003)
            actual = self.read_reg(reg)
            if actual == expected:
                return True
            print(
                f"[SPI] Escritura no verificada en {name} "
                f"intento {attempt}/{retries}: "
                f"esperado={format_hex(expected)} leido={format_hex(actual)}"
            )

        return False

    def burst_read(self, reg, length):
        data = self.spi.xfer2([reg & 0x7F] + [0x00] * length)
        return data[1:]

    def burst_write(self, reg, data):
        self.spi.xfer2([reg | 0x80] + [value & 0xFF for value in data])

    def fifo_write_bytes(self, data):
        for value in data:
            self.write_reg(REG_FIFO, value)

    def set_frequency(self, frequency_hz):
        frf = int((frequency_hz << 19) / 32_000_000)
        self.write_reg(REG_FRF_MSB, (frf >> 16) & 0xFF)
        self.write_reg(REG_FRF_MID, (frf >> 8) & 0xFF)
        self.write_reg(REG_FRF_LSB, frf & 0xFF)

    def set_sleep(self):
        return self.write_reg_checked(
            REG_OP_MODE,
            MODE_LONG_RANGE_MODE | MODE_LOW_FREQUENCY_MODE | MODE_SLEEP,
            "OP_MODE sleep LoRa",
        )

    def set_standby(self):
        return self.write_reg_checked(
            REG_OP_MODE,
            MODE_LONG_RANGE_MODE | MODE_LOW_FREQUENCY_MODE | MODE_STDBY,
            "OP_MODE standby LoRa",
        )

    def set_rx_continuous(self):
        self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
        self.write_reg(REG_FIFO_ADDR_PTR, FIFO_RX_BASE_ADDR)
        return self.write_reg_checked(
            REG_OP_MODE,
            MODE_LONG_RANGE_MODE | MODE_LOW_FREQUENCY_MODE | MODE_RX_CONTINUOUS,
            "OP_MODE RX continuo",
        )

    def current_mode(self):
        return self.read_reg(REG_OP_MODE) & 0x07

    def modem_config_1(self):
        # BW 125 kHz = 0x70, CR 4/5 = 0x02, explicit header = 0x00
        return 0x70 | ((CODING_RATE_DENOMINATOR - 4) << 1)

    def modem_config_2(self):
        # SF7 = 0x70, CRC bit = 0x04 when enabled, timeout MSB = 0
        crc_bit = 0x04 if self.crc_enabled else 0x00
        return (SPREADING_FACTOR << 4) | crc_bit

    def modem_config_3(self):
        # LowDataRateOptimize off for SF7/BW125, AGC auto on.
        return 0x04

    def packet_rssi(self):
        return self.read_reg(REG_PKT_RSSI_VALUE) - 164

    def packet_snr(self):
        raw = self.read_reg(REG_PKT_SNR_VALUE)
        if raw > 127:
            raw -= 256
        return raw / 4.0

    def current_rssi(self):
        return self.read_reg(REG_RSSI_VALUE) - 164

    def read_version_stable(self, tries=5, delay=0.05):
        values = []
        for _ in range(tries):
            values.append(self.read_reg(REG_VERSION))
            time.sleep(delay)
        return values

    def acquire_spi_lock(self):
        lock_path = f"{SPI_LOCK_DIRECTORY}/bovisense-spidev{SPI_BUS}.{SPI_DEV}.lock"
        try:
            os.makedirs(SPI_LOCK_DIRECTORY, mode=0o700, exist_ok=True)
            lock_fd = os.open(
                lock_path,
                os.O_CREAT | os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW,
                0o600,
            )
        except OSError as exc:
            print(f"[SPI] No se pudo abrir bloqueo exclusivo {lock_path}: {exc}")
            return False
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("[SPI] Otro receptor BoviSense ya controla el SX1278. Deten esta segunda instancia.")
            os.close(lock_fd)
            return False
        except OSError as exc:
            print(f"[SPI] No se pudo bloquear {lock_path}: {exc}")
            os.close(lock_fd)
            return False
        self.spi_lock_fd = lock_fd
        print(f"[SPI] Acceso exclusivo al SX1278 adquirido (PID {os.getpid()}).")
        return True

    def begin(self):
        if not self.acquire_spi_lock():
            return False
        self.spi.open(SPI_BUS, SPI_DEV)
        self.spi.max_speed_hz = SPI_SPEED_HZ
        self.spi.mode = 0
        self.spi.bits_per_word = 8
        self.spi.lsbfirst = False
        self.spi.no_cs = False
        self.spi.cshigh = False

        print(
            f"[SPI] Usando /dev/spidev{SPI_BUS}.{SPI_DEV} "
            f"a {SPI_SPEED_HZ} Hz, mode=0, CS activo en LOW"
        )

        print(
            "[GPIO] Cableado confirmado: VCC y RST del SX1278 a 3.3 V (pin 17), "
            f"DIO0 en pin {PIN_DIO0}."
        )
        print(
            "[GPIO] El RST va puenteado a 3.3 V: no se controla por GPIO, "
            "el pin 29 no se usa y DIO0 no es necesario (RX por REG_IRQ_FLAGS)."
        )

        for attempt in range(1, LORA_INIT_ATTEMPTS + 1):
            versions = self.read_version_stable()
            print("Lecturas REG_VERSION:", [f"0x{v:02X}" for v in versions])

            if not all(v == EXPECTED_VERSION for v in versions):
                print("[SPI] REG_VERSION inestable; reintentando inicializacion.")
                continue

            if self.configure_lora_registers() and self.set_rx_continuous():
                self.print_radio_config()
                return True

            print(
                "[LoRa] Inicializacion incompleta; "
                f"reintentando configuracion ({attempt}/{LORA_INIT_ATTEMPTS})."
            )

        return False

    def configure_lora_registers(self):
        # LongRangeMode can only change in Sleep. Keep it set when leaving LoRa RX.
        op_mode = self.read_reg(REG_OP_MODE)
        if not op_mode & MODE_LONG_RANGE_MODE:
            if not self.write_reg_checked(
                REG_OP_MODE,
                MODE_LOW_FREQUENCY_MODE | MODE_SLEEP,
                "OP_MODE sleep FSK",
            ):
                print("[LoRa] No se pudo entrar en sleep FSK.")
                return False
        if not self.set_sleep():
            print("[LoRa] No se pudo entrar en modo LoRa sleep.")
            return False
        time.sleep(0.01)

        self.set_frequency(FREQUENCY_HZ)

        self.write_reg(REG_FIFO_RX_BASE_ADDR, FIFO_RX_BASE_ADDR)
        self.write_reg(REG_FIFO_TX_BASE_ADDR, FIFO_TX_BASE_ADDR)
        self.write_reg(REG_FIFO_ADDR_PTR, FIFO_RX_BASE_ADDR)

        self.write_reg(REG_LNA, self.read_reg(REG_LNA) | 0x03)
        self.write_reg(REG_PA_CONFIG, 0x80 | min(max(TX_POWER_DBM - 2, 0), 15))
        self.write_reg(REG_IRQ_FLAGS_MASK, 0x00)

        self.write_reg(REG_MODEM_CONFIG_1, self.modem_config_1())
        self.write_reg(REG_MODEM_CONFIG_2, self.modem_config_2())
        self.write_reg(REG_MODEM_CONFIG_3, self.modem_config_3())
        self.write_reg(REG_DETECTION_OPTIMIZE, 0xC3)
        self.write_reg(REG_DETECTION_THRESHOLD, 0x0A)

        self.write_reg(REG_SYMB_TIMEOUT_LSB, 0x64)
        self.write_reg(REG_PREAMBLE_MSB, 0x00)
        self.write_reg(REG_PREAMBLE_LSB, 0x08)
        self.write_reg(REG_PAYLOAD_LENGTH, 0x00)
        self.write_reg(REG_SYNC_WORD, SYNC_WORD)
        self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)

        if not self.set_standby():
            print("[LoRa] No se pudo entrar en standby LoRa.")
            return False
        time.sleep(0.01)
        return True

    def ensure_lora_mode(self):
        op_mode = self.read_reg(REG_OP_MODE)
        if op_mode & MODE_LONG_RANGE_MODE:
            return

        print(f"[WARN] LongRangeMode apagado (OP_MODE={format_hex(op_mode)}); reconfigurando LoRa.")
        self.configure_lora_registers()

    def print_radio_config(self):
        regs = {
            "OP_MODE": self.read_reg(REG_OP_MODE),
            "FRF_MSB": self.read_reg(REG_FRF_MSB),
            "FRF_MID": self.read_reg(REG_FRF_MID),
            "FRF_LSB": self.read_reg(REG_FRF_LSB),
            "MODEM_CONFIG_1": self.read_reg(REG_MODEM_CONFIG_1),
            "MODEM_CONFIG_2": self.read_reg(REG_MODEM_CONFIG_2),
            "MODEM_CONFIG_3": self.read_reg(REG_MODEM_CONFIG_3),
            "SYNC_WORD": self.read_reg(REG_SYNC_WORD),
            "IRQ_MASK": self.read_reg(REG_IRQ_FLAGS_MASK),
            "IRQ_FLAGS": self.read_reg(REG_IRQ_FLAGS),
        }
        print("Configuracion LoRa aplicada:")
        print(f"  Frecuencia: {FREQUENCY_HZ / 1_000_000:.3f} MHz")
        print(
            "  Radio: "
            f"SF={SPREADING_FACTOR} BW={SIGNAL_BANDWIDTH_HZ // 1000}kHz "
            f"CR=4/{CODING_RATE_DENOMINATOR} CRC={'ON' if self.crc_enabled else 'OFF'} "
            f"SyncWord={format_hex(SYNC_WORD)} TX={TX_POWER_DBM}dBm"
        )
        print("  Registros:", " ".join(f"{k}={format_hex(v)}" for k, v in regs.items()))

    def print_debug_status(self, force=False):
        now = time.monotonic()
        if not force and now - self.last_debug_at < self.debug_interval_s:
            return
        self.last_debug_at = now

        op_mode = self.read_reg(REG_OP_MODE)
        irq_flags = self.read_reg(REG_IRQ_FLAGS)
        fifo_addr = self.read_reg(REG_FIFO_ADDR_PTR)
        rx_current = self.read_reg(REG_FIFO_RX_CURRENT_ADDR)
        rx_bytes = self.read_reg(REG_RX_NB_BYTES)
        print(
            "[DBG] "
            f"op={format_hex(op_mode)} mode={op_mode & 0x07} "
            f"irq={format_hex(irq_flags)} fifo={format_hex(fifo_addr)} "
            f"rx_current={format_hex(rx_current)} rx_bytes={rx_bytes} "
            f"rssi={self.current_rssi()} dBm"
        )

        if self.current_mode() != MODE_RX_CONTINUOUS:
            print("[DBG] Radio no estaba en RX continuo; reactivando RX.")
            self.set_rx_continuous()

    def transmit_text(self, text, timeout=3.0):
        payload = text.encode("utf-8")
        if not payload:
            print("TX omitido: payload vacio")
            return False
        if len(payload) > MAX_LORA_PAYLOAD_LENGTH:
            print(f"TX omitido: payload demasiado largo ({len(payload)} bytes)")
            return False

        if not self.set_standby():
            print("TX omitido: el SX1278 no salio de RX continuo.")
            return False

        time.sleep(0.01)
        if not self.write_reg_checked(REG_FIFO_ADDR_PTR, FIFO_TX_BASE_ADDR, "FIFO_ADDR_PTR TX"):
            print("TX omitido: no se pudo posicionar FIFO TX.")
            print("DIAGNOSTICO: el SX1278 no acepta escrituras SPI criticas para transmitir.")
            print("DIAGNOSTICO: comprobar SPI y estado OP_MODE antes de otro intento.")
            self.set_rx_continuous()
            return False

        self.write_reg(REG_PAYLOAD_LENGTH, 0x00)
        self.fifo_write_bytes(payload)
        if not self.write_reg_checked(REG_PAYLOAD_LENGTH, len(payload), "PAYLOAD_LENGTH TX"):
            print("TX omitido: el SX1278 no acepto PAYLOAD_LENGTH.")
            print(
                "DIAGNOSTICO: el FIFO TX no quedo configurado; revisa NSS/CS, MOSI y "
                "alimentacion 3.3V, y confirma que RST del SX1278 esta puenteado a 3.3V (pin 17)."
            )
            self.set_rx_continuous()
            return False

        self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
        if self.read_reg(REG_IRQ_FLAGS) & IRQ_TX_DONE_MASK:
            print("TX omitido: TxDone anterior no se pudo limpiar.")
            self.set_rx_continuous()
            return False
        payload_len = self.read_reg(REG_PAYLOAD_LENGTH)
        if payload_len != len(payload):
            print(f"TX omitido: PAYLOAD_LENGTH cambio a {payload_len}; esperado={len(payload)}.")
            self.set_rx_continuous()
            return False
        print(
            "TX preparando: "
            f"len={len(payload)} base={format_hex(FIFO_TX_BASE_ADDR)} "
            f"payload_len={payload_len} "
            f"op={format_hex(self.read_reg(REG_OP_MODE))}"
        )
        if not self.write_reg_checked(
            REG_OP_MODE,
            MODE_LONG_RANGE_MODE | MODE_LOW_FREQUENCY_MODE | MODE_TX,
            "OP_MODE TX",
        ):
            print("TX omitido: no se pudo entrar en modo TX LoRa.")
            self.set_rx_continuous()
            return False

        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            irq_flags = self.read_reg(REG_IRQ_FLAGS)
            if irq_flags & IRQ_TX_DONE_MASK:
                self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
                if not self.set_standby() or not self.set_rx_continuous():
                    print("[LoRa] TX completado; no se pudo restablecer RX continuo.")
                return True
            time.sleep(0.01)

        self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
        if self.set_standby():
            self.set_rx_continuous()
        print("TX timeout: no se confirmo TxDone")
        return False

    def check_packet(self):
        self.ensure_lora_mode()
        if self.current_mode() != MODE_RX_CONTINUOUS:
            self.set_rx_continuous()

        irq_flags = self.read_reg(REG_IRQ_FLAGS)

        if not (irq_flags & IRQ_RX_DONE_MASK):
            interesting_flags = (
                IRQ_PAYLOAD_CRC_ERROR_MASK |
                IRQ_VALID_HEADER_MASK |
                IRQ_TX_DONE_MASK |
                IRQ_CAD_DONE_MASK |
                IRQ_FHSS_CHANGE_CHANNEL_MASK |
                IRQ_CAD_DETECTED_MASK
            )
            if irq_flags & interesting_flags:
                print(f"[IRQ] Sin RxDone, flags={format_hex(irq_flags)}; limpiando y siguiendo en RX.")
                self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
                self.set_rx_continuous()
            return None

        if irq_flags & IRQ_PAYLOAD_CRC_ERROR_MASK:
            rssi = self.packet_rssi()
            snr = self.packet_snr()
            self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
            self.set_rx_continuous()
            return {
                "ok": False,
                "error": "CRC",
                "irq": irq_flags,
                "rssi": rssi,
                "snr": snr,
            }

        current_addr = self.read_reg(REG_FIFO_RX_CURRENT_ADDR)
        packet_len = self.read_reg(REG_RX_NB_BYTES)
        self.write_reg(REG_FIFO_ADDR_PTR, current_addr)

        raw = self.burst_read(REG_FIFO, packet_len)

        try:
            text = bytes(raw).decode("utf-8", errors="replace")
        except Exception:
            text = str(raw)

        rssi = self.packet_rssi()
        snr = self.packet_snr()
        self.write_reg(REG_IRQ_FLAGS, IRQ_ALL_CLEAR)
        self.set_rx_continuous()

        return {
            "ok": True,
            "payload_text": text,
            "payload_raw": raw,
            "length": packet_len,
            "rssi": rssi,
            "snr": snr,
            "irq": irq_flags,
        }

    def close(self):
        try:
            self.spi.close()
        except Exception:
            pass
        if self.spi_lock_fd is not None:
            try:
                fcntl.flock(self.spi_lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(self.spi_lock_fd)
                self.spi_lock_fd = None


class CountSessionController:
    def __init__(self):
        self.session = None
        self.last_result = None
        self.process = None
        self.log_file = None
        self.pending_results = {}
        self.result_lookup_failed = False

    def validate_runtime(self):
        required_paths = [
            ("proyecto", Path(COUNT_PROJECT_DIR)),
            ("python env", Path(COUNT_VENV_PYTHON)),
            ("script", Path(COUNT_SCRIPT_PATH)),
            ("engine", Path(COUNT_ENGINE_PATH)),
        ]
        for label, path in required_paths:
            if not path.exists():
                return f"no existe {label}: {path}"
        return None

    def prepare(self):
        self.sync_worker_state()
        if self.is_worker_alive():
            self.log("PREPARARCONTEO rechazado: sesion activa")
            return self.response_fields(
                "BUSY",
                detail="already_running",
                session=self.session_id(),
            )

        runtime_error = self.validate_runtime()
        if runtime_error is not None:
            self.log(f"PREPARARCONTEO error: {runtime_error}")
            return self.response_fields("ERROR", detail=runtime_error, session="none")

        self.log("PREPARARCONTEO listo")
        return self.response_fields("READY", detail="ok", session="none")

    def start(self, session_id=None):
        self.sync_worker_state()
        if self.is_worker_alive():
            self.log("INICIARCONTEO rechazado: sesion activa")
            return self.response_fields(
                "BUSY",
                detail="already_running",
                session=self.session_id(),
            )

        if self.pending_results:
            return self.response_fields("ERROR", detail="result_persistence_failed", count=None)
        if session_id and (self.result_matches_requested_session(session_id) or self.recover_stored_result(session_id)):
            # Un nuevo request-id no permite ejecutar de nuevo la misma sesion.
            return self.result_response(status="RESULT")
        if self.result_lookup_failed:
            return self.response_fields("ERROR", detail="result_lookup_failed", count=None)

        runtime_error = self.validate_runtime()
        if runtime_error is not None:
            self.log(f"INICIARCONTEO error: {runtime_error}")
            self.last_result = self.new_result(
                session_id="none",
                status="ERROR",
                reason="runtime_validation_failed",
                detail=runtime_error,
            )
            return self.response_fields("ERROR", detail=runtime_error, session="none")

        session_id = session_id or self.new_session_id()
        now = application_clock.now()
        self.session = {
            "id": session_id,
            "status": "RUNNING",
            "start_time": now,
            "end_time": None,
            "pid": None,
            "count": None,
            "reason": "",
            "detail": "starting_worker",
            "started_monotonic": time.monotonic(),
            "log_offset": 0,
        }

        try:
            hook_dir = Path(tempfile.mkdtemp(prefix="bovisense-count-"))
            status_file = str(hook_dir / "status.json")
            result_file = str(hook_dir / "result.json")
            self.session.update(status_file=status_file, result_file=result_file)
            command = self.build_shell_command()
            log_path = Path(COUNT_LOG_PATH)
            log_path.parent.mkdir(parents=True, exist_ok=True)
            self.log_file = open(log_path, "a", encoding="utf-8")
            self.log_file.write(
                f"\n--- INICIARCONTEO session={session_id} desde LoRa ---\n"
            )
            self.log_file.flush()
            self.session["log_offset"] = log_path.stat().st_size

            env = os.environ.copy()
            env.update(application_clock.worker_environment())
            env.update(
                {
                    "BOVISENSE_SESSION_ID": session_id,
                    "BOVISENSE_STATUS_FILE": status_file,
                    "BOVISENSE_RESULT_FILE": result_file,
                }
            )

            self.log("[Conteo] Ejecutando worker:")
            self.log(f"[Conteo] {' '.join(command)}")
            self.log(f"[Conteo] Log: {COUNT_LOG_PATH}")
            self.process = subprocess.Popen(
                command,
                stdout=self.log_file,
                stderr=self.log_file,
                cwd=COUNT_PROJECT_DIR,
                env=env,
                start_new_session=True,
            )
            self.session["pid"] = self.process.pid
            self.session["detail"] = "worker_started"
            self.log(f"Sesion {session_id} RUNNING pid={self.process.pid}")
            return self.response_fields(
                "STARTED",
                detail="worker_started",
                session=session_id,
            )
        except Exception as exc:
            detail = f"launch_failed:{exc}"
            self.log(f"ERROR al lanzar run_bovino.py: {exc}")
            self.finish_session("launch_failed", status="ERROR", detail=detail)
            return self.response_fields("ERROR", detail=detail, session=session_id)

    def stop(self, reason="stopped_by_app", requested_session=None):
        self.sync_worker_state(skip_timeout=True)

        if self.session is None or (not self.is_worker_alive() and not self.matches_requested_session(requested_session)):
            if self.result_matches_requested_session(
                requested_session
            ) or self.recover_stored_result(requested_session):
                return self.result_response(status="STOPPED")

            # Sin sesion en memoria no hay conflicto que resolver: el equipo
            # simplemente esta inactivo. Responder ERROR aqui hacia que la app
            # mostrara una falla de hardware y no pudiera recuperarse.
            self.log(
                f"DETENERCONTEO sin sesion activa (solicitada={requested_session}); "
                "se responde IDLE"
            )
            return self.idle_fields()

        if not self.matches_requested_session(requested_session):
            self.log(
                f"DETENERCONTEO rechazado: sesion solicitada={requested_session} "
                f"sesion_actual={self.session_id()}"
            )
            return self.response_fields(
                "ERROR",
                detail="session_mismatch",
                session=requested_session or "none",
                alive=self.is_worker_alive(),
                count=None,
            )

        if not self.is_worker_alive():
            self.log("DETENERCONTEO sin worker activo")

            if self.result_matches_requested_session(requested_session) or self.recover_stored_result(requested_session or self.session_id()):
                return self.result_response(status="STOPPED")

            return self.response_fields(
                "ERROR",
                detail="no_active_session",
                session="none",
                alive=False,
                count=None,
            )

        session_id = self.session_id()
        if self.session.get("status") != "ERROR":
            self.session["status"] = "STOPPING"
        self.session["detail"] = reason
        self.log(f"Sesion {session_id} STOPPING reason={reason}")

        killed = False
        try:
            try:
                os.killpg(os.getpgid(self.process.pid), signal.SIGTERM)
                self.process.wait(timeout=COUNT_STOP_TIMEOUT_SEC)
            except subprocess.TimeoutExpired:
                killed = True
                self.log(f"Sesion {session_id} no termino con SIGTERM; usando SIGKILL")
                os.killpg(os.getpgid(self.process.pid), signal.SIGKILL)
                self.process.wait(timeout=3)
        except ProcessLookupError:
            pass
        except Exception as exc:
            self.log(f"Error deteniendo sesion {session_id}: {exc}")
            self.finish_session("stop_error", status="ERROR", detail=str(exc))
            return self.response_fields("ERROR", detail=str(exc), session=session_id)

        if killed:
            # Terminacion forzada: el worker no confirmo ningun final. El
            # ultimo acumulado no es confiable y no debe viajar como STOPPED,
            # porque la app podria guardarlo como resultado final valido.
            self.session["count"] = None
            self.finish_session(
                "killed_after_timeout",
                status="ERROR",
                detail="forced_termination",
            )
            return self.result_response(status="ERROR")

        self.read_worker_hooks()
        if self.is_worker_alive():
            self.finish_session("stop_incomplete", status="ERROR")
        elif reason in ("timeout", "controller_shutdown"):
            self.finish_session(reason, status="ERROR", detail=reason)
        else:
            self.sync_worker_state(skip_timeout=True)
        return self.result_response(status="STOPPED")

    def status(self, requested_session=None):
        self.sync_worker_state()

        if requested_session is None:
            self.result_lookup_failed = False
            # H: disponibilidad del equipo, nunca un resultado de sesion. Antes
            # respondia el ultimo STOPPED con su conteo (y R1 con sesion '-'),
            # trama que el backend rechaza porque un final necesita sesion y
            # fecha de cierre. Tampoco se filtra el conteo en curso a quien
            # solo consulta el estado.
            if self.session is None:
                return self.idle_fields()
            if self.is_worker_alive():
                return self.response_fields(
                    "RUNNING",
                    detail=self.session.get("detail", ""),
                    session=self.session_id(),
                    count=None,
                )
            return self.response_fields(
                "READY",
                detail="available",
                session="none",
                alive=False,
                count=None,
            )

        # Q: estado de una sesion concreta (el backend ya verifico propiedad).
        if self.session is None or (not self.is_worker_alive() and not self.matches_requested_session(requested_session)):
            if self.result_matches_requested_session(
                requested_session
            ) or self.recover_stored_result(requested_session):
                return self.result_response(status="STOPPED")
            # El equipo no tiene sesion ni resultado de lo solicitado: esta
            # disponible. Devolver ERROR haria parecer una falla del hardware.
            return self.idle_fields()

        if not self.matches_requested_session(requested_session):
            return self.response_fields(
                "ERROR",
                detail="session_mismatch",
                session=requested_session or "none",
                alive=self.is_worker_alive(),
                count=None,
            )
        if self.is_worker_alive():
            # El conteo en curso pertenece a esta sesion: se puede mostrar.
            return self.response_fields(
                self.session["status"],
                detail=self.session.get("detail", ""),
                session=self.session_id(),
            )
        if self.result_matches_requested_session(requested_session) or self.recover_stored_result(requested_session or self.session_id()):
            # Finalizado: se responde con la fecha de cierre original, no con
            # una fabricada al momento de responder.
            return self.result_response(status="STOPPED")
        return self.response_fields(
            "ERROR",
            detail="result_not_available_yet",
            session=self.session_id(),
            count=None,
        )

    def result(self, requested_session=None):
        self.sync_worker_state()

        if self.session is None or (not self.is_worker_alive() and not self.matches_requested_session(requested_session)):
            if self.result_matches_requested_session(
                requested_session
            ) or self.recover_stored_result(requested_session):
                return self.result_response(status="RESULT")
            return self.idle_fields()

        if not self.matches_requested_session(requested_session):
            return self.response_fields(
                "ERROR",
                detail="session_mismatch",
                session=requested_session or "none",
                alive=self.is_worker_alive(),
                count=None,
            )
        if self.is_worker_alive():
            return self.response_fields(
                self.session["status"],
                detail="result_not_available_yet",
                session=self.session_id(),
            )
        if self.result_matches_requested_session(requested_session) or self.recover_stored_result(requested_session or self.session_id()):
            return self.result_response(status="RESULT")
        return self.response_fields(
            "ERROR",
            detail="result_not_available_yet",
            session=self.session_id(),
            count=None,
        )

    def sync_worker_state(self, skip_timeout=False):
        for result in list(self.pending_results.values()):
            self.persist_result(result)
        if self.session is None:
            return

        if self.session.get("status") in ("RUNNING", "STOPPING"):
            self.read_worker_hooks()

        if not skip_timeout and self.is_worker_alive():
            elapsed = self.elapsed_sec()
            if elapsed >= COUNT_MAX_DURATION_SEC:
                self.log(
                    f"Sesion {self.session_id()} excedio timeout "
                    f"{COUNT_MAX_DURATION_SEC}s"
                )
                self.stop(reason="timeout")
                return

        if self.process is None:
            return

        exit_code = self.process.poll()
        if exit_code is None:
            return

        if not self.session.get("end_time"):
            # Leer una ultima vez DESPUES del exit evita perder el JSON de cierre.
            self.read_worker_hooks()
            result = self.session.get("worker_result")
            if exit_code != 0:
                reason = (result or {}).get("reason") or "worker_exited_unexpectedly"
                self.finish_session(reason, status="ERROR", detail=f"exit_code={exit_code}")
            elif self.session.get("worker_error"):
                self.finish_session(self.session["worker_error"], status="ERROR")
            elif result:
                self.session["count"] = result.get("count")
                self.finish_session(result["reason"], status=result["status"])
            else:
                self.finish_session("missing_worker_result", status="ERROR")

    def read_worker_hooks(self):
        if self.session is None or self.session.get("end_time"):
            return
        # Un final validado prevalece incluso sobre un status con fecha mayor.
        self.read_worker_json(self.session.get("result_file"), final=True)
        if self.session.get("worker_result_source") == "json":
            return
        self.read_worker_json(self.session.get("status_file"), final=False)
        if self.session.get("worker_status_json"):
            return
        self.read_worker_log()

    def read_worker_json(self, path, final=False):
        if not path or self.session is None or self.session.get("end_time"):
            return False
        if not final and self.session.get("worker_result_source") == "json":
            return False
        file_path = Path(path)
        if not file_path.exists():
            return False
        try:
            data = json.loads(file_path.read_text(encoding="utf-8"))
        except Exception as exc:
            self.session["detail"] = f"invalid_worker_json:{exc}"
            return False

        if not isinstance(data, dict) or data.get("session") != self.session["id"]:
            self.session["detail"] = "worker_session_mismatch"
            return False

        source = "final_json" if final else "status_json"
        updated_at = data.get("updatedAt")
        timestamps = self.session.setdefault("worker_json_updated_at", {})
        previous_at = timestamps.get(source)
        if updated_at is not None:
            if (type(updated_at) not in (int, float) or updated_at < 0
                    or (type(updated_at) is float and not math.isfinite(updated_at))):
                self.session["detail"] = "invalid_worker_timestamp"
                return False
            if previous_at is not None and updated_at <= previous_at:
                return False
        elif previous_at is not None:
            return False  # No perder el orden al reaparecer un snapshot sin fecha.

        count = self.valid_count(data.get("count"))
        if not final and count is None and data.get("status") != "error":
            return False
        if updated_at is not None:
            timestamps[source] = updated_at
        detail = data.get("detail") or data.get("status")
        if detail:
            self.session["detail"] = str(detail)
        if final:
            reason = data.get("reason") or "worker_result"
            status = self.worker_final_status(data.get("status"), reason)
            frames = data.get("frames_processed")
            if status != "ERROR" and (type(frames) is not int or frames <= 0 or count is None):
                status, reason, count = "ERROR", "invalid_worker_result", None
            if status == "ERROR":
                count = None
            elif not self.apply_worker_count(count, source):
                status, reason, count = "ERROR", "worker_count_regression", None
            self.session["worker_result"] = {"status": status, "reason": str(reason), "count": count}
            self.session["worker_result_source"] = "json"
        else:
            self.session["worker_status_json"] = True
            # Un final heredado deja de ser evidencia al disponer de JSON.
            if self.session.get("worker_result_source") == "log":
                self.session.pop("worker_result", None)
                self.session.pop("worker_result_source", None)
            if count is not None:
                self.apply_worker_count(count, source)
            if data.get("status") == "error":
                self.session["worker_error"] = str(data.get("detail") or "worker_error")
        if self.session.get("count_diagnostic"):
            self.session["detail"] = "worker_count_regression"
        return True

    def apply_worker_count(self, count, source):
        previous = self.valid_count(self.session.get("count"))
        if previous is not None and count < previous:
            diagnostic = f"worker_count_regression:source={source},previous={previous},received={count}"
            if self.session.get("count_diagnostic") != diagnostic:
                self.log(f"Sesion {self.session_id()} {diagnostic}")
            self.session["count_diagnostic"] = diagnostic
            self.session["detail"] = "worker_count_regression"
            return False
        self.session["count"] = count
        return True

    def read_worker_log(self):
        if (self.session is None or self.session.get("end_time")
                or self.session.get("worker_status_json")
                or self.session.get("worker_result_source") == "json"):
            return
        log_path = Path(COUNT_LOG_PATH)
        if not log_path.exists():
            return
        try:
            offset = int(self.session.get("log_offset", 0))
            with open(log_path, "r", encoding="utf-8", errors="replace") as file:
                file.seek(offset)
                lines = file.readlines()
                self.session["log_offset"] = file.tell()
        except Exception:
            return

        for line in lines:
            line = line.strip()
            if line.startswith("COUNT_UPDATE|"):
                if self.session.get("worker_result"):
                    continue
                fields = self.parse_pipe_fields(line)
                count = self.valid_count(fields.get("count"))
                if count is not None and self.apply_worker_count(count, "log"):
                    self.session["detail"] = "count_update"
            elif line.startswith("COUNT_FINAL|"):
                if self.session.get("worker_result"):
                    continue  # Conservar el primer final; JSON se filtra arriba.
                fields = self.parse_pipe_fields(line)
                count = self.valid_count(fields.get("count"))
                reason = fields.get("reason", "worker_final")
                status = self.worker_final_status(fields.get("status"), reason)
                frames = fields.get("frames", "")
                valid_frames = frames.isascii() and frames.isdigit() and bool(frames.strip("0"))
                if status != "ERROR" and (not valid_frames or count is None):
                    status, reason, count = "ERROR", "invalid_worker_result", None
                if status == "ERROR":
                    count = None
                elif not self.apply_worker_count(count, "final_log"):
                    status, reason, count = "ERROR", "worker_count_regression", None
                self.session["worker_result"] = {"status": status, "reason": reason, "count": count}
                self.session["worker_result_source"] = "log"
            elif line.startswith("WORKER_STATUS|"):
                fields = self.parse_pipe_fields(line)
                if "status" in fields:
                    self.session["detail"] = f"worker_{fields['status']}"
        if self.session.get("count_diagnostic"):
            self.session["detail"] = "worker_count_regression"

    def finish_session(self, reason, status="STOPPED", detail=""):
        if self.session is None:
            return
        if self.session.get("end_time"):
            return  # Cierre idempotente: conservar la fecha y el resultado originales.
        if self.session.get("status") == "ERROR":
            status = "ERROR"
            reason = self.session.get("reason") or reason
        if status == "ERROR":
            self.session["count"] = None
        self.session["status"] = status
        self.session["end_time"] = application_clock.now()
        self.session["reason"] = reason
        self.session["detail"] = detail or reason
        self.last_result = self.new_result(
            session_id=self.session["id"],
            status=status,
            reason=reason,
            detail=self.session["detail"],
            pid=self.session.get("pid"),
            elapsed=self.elapsed_sec(),
            count=self.session.get("count"),
            completed=int(self.session["end_time"]),
        )
        self.persist_result()
        self.log(
            f"Sesion {self.session['id']} finalizada status={status} "
            f"reason={reason} elapsed={self.last_result['elapsed']}s "
            f"count={self.count_text(self.session.get('count'))}"
        )
        self.close_log_file()

    def persist_result(self, result=None):
        """Guarda el resultado final en SQLite antes de responder.

        Asi sobrevive un reinicio del receptor y RESULTADOCONTEO puede
        recuperarlo despues con su fecha original de cierre. La tabla
        `results` ya existia, pero no tenia llamadas operativas.
        """
        result = self.last_result if result is None else result
        if result is None:
            return False
        session = str(result.get("session", ""))
        if not HEX_ID.fullmatch(session):
            return False
        try:
            if secure_protocol is None:
                raise RuntimeError("protocolo persistente no configurado")
            secure_protocol.save_result(result)
            result["persisted"] = True
            self.pending_results.pop(session, None)
            self.log(
                f"Resultado persistido session={session} "
                f"status={result['status']}"
            )
            return True
        except Exception as exc:
            result["persisted"] = False
            self.pending_results[session] = result
            self.log(f"No se pudo persistir el resultado: {exc}")
            return False

    def recover_stored_result(self, requested_session):
        """Recupera de SQLite el resultado de una sesion perdida de memoria.

        Un reinicio del receptor borra `session`/`last_result`; sin esto, R/T
        respondian IDLE y el resultado firmado quedaba inaccesible.
        """
        self.result_lookup_failed = False
        if self.is_worker_alive():
            return False
        if not requested_session or requested_session == "-":
            return False
        if secure_protocol is None:
            return False
        if requested_session in self.pending_results:
            self.last_result = self.pending_results[requested_session]
            return True
        try:
            stored = secure_protocol.result(requested_session)
        except Exception as exc:
            self.result_lookup_failed = True
            self.log(f"No se pudo leer el resultado persistido: {exc}")
            return False
        if not stored:
            return False
        self.last_result = {
            "session": requested_session,
            "status": str(stored.get("status") or "ERROR").upper(),
            "reason": "persisted_result",
            "detail": "persisted_result",
            "pid": "none",
            "elapsed": 0,
            "count": stored.get("count"),
            "completed": stored.get("completed") or 0,
            "persisted": True,
        }
        self.log(
            f"Sesion {requested_session} recuperada de SQLite "
            f"status={self.last_result['status']}"
        )
        return True

    @staticmethod
    def worker_final_status(worker_status, reason):
        status_text = str(worker_status or "").strip().lower()
        reason_text = str(reason or "").strip().lower()
        if status_text == "error" or reason_text not in {"finished", "eof", "signal", "user_stop"}:
            return "ERROR"
        return "STOPPED"

    @staticmethod
    def valid_count(value):
        # Mismo limite que R1; no convertir strings enormes ni digitos Unicode.
        if type(value) is int and 0 <= value <= 1_000_000:
            return value
        if isinstance(value, str) and len(value) <= 7 and value.isascii() and value.isdigit():
            parsed = int(value)
            if parsed <= 1_000_000:
                return parsed
        return None

    def build_shell_command(self):
        args = [
            COUNT_VENV_PYTHON,
            COUNT_SCRIPT_PATH,
            "--engine",
            COUNT_ENGINE_PATH,
            "--source",
            COUNT_SOURCE_URL,
            "--csi-sensor-id",
            str(COUNT_CSI_SENSOR_ID),
            "--csi-width",
            str(COUNT_CSI_WIDTH),
            "--csi-height",
            str(COUNT_CSI_HEIGHT),
            "--csi-fps",
            str(COUNT_CSI_FPS),
            "--csi-flip",
            str(COUNT_CSI_FLIP),
            "--max-duration", str(COUNT_MAX_DURATION_SEC),
            "--shutdown-timeout", str(max(0.1, COUNT_STOP_TIMEOUT_SEC - 2)),
        ]
        args.extend(COUNT_WORKER_OPTIONS)
        if COUNT_NO_DISPLAY:
            args.append("--no-display")
        else:
            args.extend(
                [
                    "--display-width",
                    str(COUNT_DISPLAY_WIDTH),
                    "--display-height",
                    str(COUNT_DISPLAY_HEIGHT),
                ]
            )

        return [str(value) for value in args]

    def response_fields(
        self, status, detail="", session=None, alive=None, count=_NO_COUNT
    ):
        active_alive = self.is_worker_alive() if alive is None else alive
        current = self.current_count() if count is _NO_COUNT else count
        if status == "ERROR":
            current = None
        fields = {
            "status": status,
            "session": session or self.session_id(),
            "alive": str(active_alive).lower(),
            "elapsed": str(self.elapsed_sec()),
            "pid": str(self.pid_value()),
            "count": self.count_text(current),
        }
        if detail:
            fields["detail"] = detail
        reason = self.current_reason()
        if reason:
            fields["reason"] = reason
        return fields

    def idle_fields(self, detail="no_active_session"):
        """Respuesta de equipo sin sesion: nunca arrastra conteos anteriores."""
        return self.response_fields(
            "ERROR" if self.result_lookup_failed else "IDLE",
            detail="result_lookup_failed" if self.result_lookup_failed else detail,
            session="none",
            alive=False,
            count=None,
        )

    def result_response(self, status="RESULT"):
        result = self.last_result or {}
        stored_status = str(result.get("status", "")).upper()
        durable = result.get("persisted", True)
        response_status = "ERROR" if not result or stored_status == "ERROR" or not durable else status
        return {
            "status": response_status,
            "session": str(result.get("session", self.session_id())),
            "alive": "false",
            "elapsed": str(result.get("elapsed", self.elapsed_sec())),
            "pid": str(result.get("pid", self.pid_value())),
            "count": self.count_text(result.get("count")) if response_status != "ERROR" else "unknown",
            "reason": str(result.get("reason", self.current_reason() or "unknown")),
            "detail": str(result.get("detail", "result")) if durable else "result_persistence_failed",
            "completed": str(result.get("completed", "")),
        }

    def new_result(
        self,
        session_id,
        status,
        reason,
        detail,
        pid=None,
        elapsed=0,
        count=None,
        completed=None,
    ):
        return {
            "session": session_id,
            "status": status,
            "reason": reason,
            "detail": detail,
            "pid": pid,
            "elapsed": elapsed,
            "count": count,
            "completed": int(completed or application_clock.now()),
        }

    def is_worker_alive(self):
        return self.process is not None and self.process.poll() is None

    def elapsed_sec(self):
        if self.session is None:
            return 0
        if self.session.get("started_monotonic") is not None and not self.session.get("end_time"):
            return int(max(0, time.monotonic() - self.session["started_monotonic"]))
        end_time = self.session.get("end_time") or application_clock.now()
        return int(max(0, end_time - self.session["start_time"]))

    def current_count(self):
        if self.session is not None:
            return self.session.get("count")
        if self.last_result is not None:
            return self.last_result.get("count")
        return None

    def current_reason(self):
        if self.session is not None:
            return self.session.get("reason", "")
        if self.last_result is not None:
            return self.last_result.get("reason", "")
        return ""

    def matches_requested_session(self, requested_session):
        if not requested_session or requested_session == "-":
            return True
        current = self.session_id()
        if current != "none":
            return current == requested_session
        return self.result_matches_requested_session(requested_session)

    def result_matches_requested_session(self, requested_session):
        if self.last_result is None:
            return False
        if not requested_session or requested_session == "-":
            return True
        return str(self.last_result.get("session", "")) == requested_session

    def pid_value(self):
        if self.session is not None and self.session.get("pid"):
            return self.session["pid"]
        return "none"

    def session_id(self):
        if self.session is None:
            return "none"
        return self.session["id"]

    def close_log_file(self):
        if self.log_file is not None:
            try:
                self.log_file.flush()
                self.log_file.close()
            except Exception:
                pass
        self.log_file = None

    @staticmethod
    def new_session_id():
        return uuid.uuid4().hex

    @staticmethod
    def count_text(value):
        if value is None or value == "":
            return "unknown"
        return str(value)

    @staticmethod
    def parse_pipe_fields(line):
        fields = {}
        for segment in line.split("|")[1:]:
            if "=" not in segment:
                continue
            key, value = segment.split("=", 1)
            fields[key.strip()] = value.strip()
        return fields

    @staticmethod
    def log(message):
        print(f"[Conteo] {message}")


count_controller = CountSessionController()
secure_protocol = None


def configure_secure_protocol():
    global secure_protocol, clock_handshake
    secure_protocol = SecureProtocol(clock=application_clock)
    clock_handshake = ClockHandshake(secure_protocol.key, application_clock)
    print("[Seguridad] Protocolo C1/R1 autenticado activo.")
    print("[Seguridad] IOT_SHARED_SECRET cargado y replay protection persistente habilitado.")


def secure_count(value):
    if type(value) is int and 0 <= value <= 1_000_000:
        return value
    text = str(value or "").strip()
    if text.isdigit():
        parsed = int(text)
        if 0 <= parsed <= 1_000_000:
            return parsed
    return None


def secure_completed(fields, status, count):
    if status not in {"STOPPED", "RESULT"} or count is None:
        return None
    value = fields.get("completed")
    if type(value) is int and value > 0:
        return value
    text = str(value or "").strip()
    if text.isdigit() and int(text) > 0:
        return int(text)
    return int(application_clock.now())


def secure_status(fields):
    status = str(fields.get("status", "ERROR")).strip().upper()
    status = SECURE_STATUS_ALIASES.get(status, status)
    return status if status in STATES else "ERROR"


def normalize_secure_fields(fields):
    status = secure_status(fields)
    count = secure_count(fields.get("count"))
    return {
        "status": status,
        "count": count,
        "completed": secure_completed(fields, status, count),
    }


def active_session_conflicts(session):
    current = count_controller.session_id()
    return current != "none" and current != session and count_controller.is_worker_alive()


def execute_secure_command(command, session):
    label = SECURE_COMMAND_LABELS.get(command, command)
    print(f"[Seguro] Comando {label} recibido session={session}")
    count_controller.sync_worker_state()

    if command == "H":
        fields = count_controller.status()
    elif command == "P":
        fields = count_controller.prepare()
    elif command == "S":
        fields = count_controller.start(session_id=session)
    elif command in {"T", "Q", "R"} and active_session_conflicts(session):
        fields = count_controller.response_fields(
            "BUSY",
            detail="another_session_active",
            session=count_controller.session_id(),
        )
    elif command == "T":
        fields = count_controller.stop(requested_session=session)
    elif command == "Q":
        fields = count_controller.status(requested_session=session)
    elif command == "R":
        fields = count_controller.result(requested_session=session)
    else:
        fields = {"status": "ERROR", "detail": "unsupported_command"}

    secure_fields = normalize_secure_fields(fields)
    print(
        "[Seguro] Resultado "
        f"status={secure_fields['status']} "
        f"count={secure_fields['count'] if secure_fields['count'] is not None else '-'}"
    )
    return secure_fields


def maybe_reply_to_secure_command(rx, payload):
    if secure_protocol is None:
        print("[Seguro] C1 recibido, pero IOT_SHARED_SECRET/protocolo no esta configurado.")
        return True

    frame = payload.strip()
    try:
        response = secure_protocol.handle(frame, execute_secure_command)
    except ValueError as exc:
        print(f"[Seguro] Comando rechazado: {exc}")
        return True
    except Exception as exc:
        print(f"[Seguro] Error procesando comando: {exc}")
        return True

    send_response(rx, response, "C1/R1")
    return True


def send_response(rx, response, label):
    print(f"LoRa TX: {response}")
    sent_count = 0
    for attempt in range(STATUS_REPLY_REPEATS):
        if attempt > 0:
            time.sleep(STATUS_REPLY_REPEAT_DELAY_S)
        if rx.transmit_text(response):
            sent_count += 1
            print(
                f"Respuesta {label}: TxDone confirmado por SX1278 "
                f"({attempt + 1}/{STATUS_REPLY_REPEATS}); recepcion ESP32 sin confirmar."
            )
        else:
            print(f"No se pudo enviar la respuesta {label} ({attempt + 1}/{STATUS_REPLY_REPEATS}).")
    if sent_count == 0:
        print(f"Ninguna respuesta {label} fue transmitida.")


def maybe_reply_to_command(rx, payload):
    """Procesa un paquete LoRa recibido.

    Solo se ejecutan tramas C1 autenticadas. Cualquier otra trama se registra y
    se descarta: el enlace LoRa es alcanzable por cualquier emisor cercano, por
    lo que el equipo no debe aceptar comandos sin firma (tampoco del protocolo
    heredado `BRIDGE`/`CMD:` de la etapa ESP8266).
    """
    frame = payload.strip()
    if frame.startswith(("A1|", "F1|")):
        if clock_handshake is None:
            return
        try:
            count_controller.sync_worker_state()
            response = clock_handshake.handle(frame, active=count_controller.is_worker_alive())
            if response.startswith("K1|"):
                print(f"[Hora] Sincronizacion autenticada: {response.split('|')[4]}; reloj de Linux sin modificar.")
            send_response(rx, response, "hora autenticada")
        except ValueError as exc:
            print(f"[Hora] Intercambio rechazado: {exc}")
        return
    if frame.startswith("C1|"):
        maybe_reply_to_secure_command(rx, frame)
        return
    if frame.startswith("R1|"):
        print("[LoRa] Eco/respuesta propia ignorada.")
        return
    prefix = frame.split("|", 1)[0][:16]
    print(
        f"[Seguro] Trama sin firma C1 descartada (prefijo={prefix!r}); "
        "solo se aceptan comandos C1/R1 autenticados."
    )


def shutdown_signal_handler(signum, frame):
    """SIGTERM del servicio -> KeyboardInterrupt para limpiar en `finally`.

    Con el manejador por defecto el proceso moria de inmediato: el `finally`
    de `main` no se ejecutaba y el worker de conteo quedaba huerfano,
    reteniendo camara y GPU. Al convertirlo en KeyboardInterrupt, `main`
    detiene el worker y cierra el SPI antes de salir.
    """
    raise KeyboardInterrupt


def parse_args():
    parser = argparse.ArgumentParser(
        description="BoviSense Jetson Orin Nano LoRa SX1278 RX/TX bridge"
    )
    parser.add_argument(
        "--crc-off",
        action="store_true",
        help="Desactiva CRC solo para diagnosticar si el emisor no esta usando CRC.",
    )
    parser.add_argument(
        "--debug-interval",
        type=float,
        default=DEBUG_INTERVAL_S,
        help="Segundos entre trazas de registros mientras espera paquetes.",
    )
    parser.add_argument(
        "--spi-speed",
        type=int,
        default=SPI_SPEED_HZ,
        help="Velocidad SPI en Hz. Si hay lecturas inestables, prueba 10000.",
    )
    parser.add_argument(
        "--spi-bus",
        type=int,
        default=SPI_BUS,
        help="Bus SPI. En Jetson 40-pin normalmente es 0.",
    )
    parser.add_argument(
        "--spi-dev",
        type=int,
        default=SPI_DEV,
        help="Dispositivo SPI: 0 usa CE0/pin fisico 24, 1 usa CE1/pin fisico 26.",
    )
    parser.add_argument(
        "--tx-power",
        type=int,
        default=TX_POWER_DBM,
        help="Potencia TX LoRa en dBm para PA_BOOST. SX1278 acepta aprox. 2..17.",
    )
    parser.add_argument(
        "--count-script",
        default=COUNT_SCRIPT_PATH,
        help="Ruta de run_bovino.py para INICIARCONTEO.",
    )
    parser.add_argument(
        "--count-project-dir",
        default=COUNT_PROJECT_DIR,
        help="Directorio del proyecto bovino.",
    )
    parser.add_argument(
        "--count-python",
        default=COUNT_VENV_PYTHON,
        help="Python del entorno virtual env_detection.",
    )
    parser.add_argument(
        "--count-engine",
        default=COUNT_ENGINE_PATH,
        help="Ruta del engine TensorRT.",
    )
    parser.add_argument(
        "--count-source",
        default=COUNT_SOURCE_URL,
        help="Fuente de video para run_bovino.py. Para IMX219 usar csi://0 o csi://1.",
    )
    parser.add_argument(
        "--count-csi-sensor-id",
        type=int,
        default=COUNT_CSI_SENSOR_ID,
        help="sensor-id de nvarguscamerasrc para cámara CSI/IMX219.",
    )
    parser.add_argument(
        "--count-csi-width",
        type=int,
        default=COUNT_CSI_WIDTH,
        help="Ancho de captura CSI/IMX219.",
    )
    parser.add_argument(
        "--count-csi-height",
        type=int,
        default=COUNT_CSI_HEIGHT,
        help="Alto de captura CSI/IMX219.",
    )
    parser.add_argument(
        "--count-csi-fps",
        type=int,
        default=COUNT_CSI_FPS,
        help="FPS de captura CSI/IMX219.",
    )
    parser.add_argument(
        "--count-csi-flip",
        type=int,
        default=COUNT_CSI_FLIP,
        help="flip-method de nvvidconv para orientar la IMX219.",
    )
    parser.add_argument(
        "--count-display",
        action="store_true",
        help="Abre ventana OpenCV en el worker. Por defecto LoRa usa modo sin display.",
    )
    parser.add_argument(
        "--count-display-width",
        type=int,
        default=COUNT_DISPLAY_WIDTH,
        help="Ancho máximo de la ventana OpenCV cuando se usa --count-display. Usa 0 para no limitar.",
    )
    parser.add_argument(
        "--count-display-height",
        type=int,
        default=COUNT_DISPLAY_HEIGHT,
        help="Alto máximo de la ventana OpenCV cuando se usa --count-display. Usa 0 para no limitar.",
    )
    parser.add_argument(
        "--count-log",
        default=COUNT_LOG_PATH,
        help="Archivo donde se guardan stdout/stderr de run_bovino.py.",
    )
    parser.add_argument(
        "--count-max-duration",
        type=int,
        default=COUNT_MAX_DURATION_SEC,
        help="Timeout de seguridad de una sesion de conteo en segundos.",
    )
    parser.add_argument(
        "--count-stop-timeout",
        type=int,
        default=COUNT_STOP_TIMEOUT_SEC,
        help="Segundos para esperar SIGTERM antes de SIGKILL.",
    )
    parser.add_argument("--count-tracker", choices=["simple", "botsort", "bytetrack", "ocsort", "none"], default="botsort")
    parser.add_argument("--count-allow-tracker-fallback", action="store_true")
    parser.add_argument("--count-input-layout", choices=["auto", "nhwc", "nchw"], default="auto")
    parser.add_argument("--count-normalization", choices=["raw", "zero_one", "minus_one_one"], default="raw")
    parser.add_argument("--count-class-id", type=int, action="append")
    # Obsoletos: el RST del SX1278 va puenteado a 3.3 V (pin 17) y ya no se
    # controla por GPIO. Se siguen aceptando para no romper unidades systemd
    # existentes que aun los pasen, pero se ignoran por completo.
    parser.add_argument("--use-gpio-rst", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--rst-gpio-line", default=None, help=argparse.SUPPRESS)
    parser.add_argument("--rst-gpio-chip", default=None, help=argparse.SUPPRESS)
    parser.add_argument("--rst-gpio-offset", type=int, default=None, help=argparse.SUPPRESS)
    parser.add_argument(
        "--lora-init-attempts",
        type=int,
        default=LORA_INIT_ATTEMPTS,
        help="Cantidad de intentos de configuracion antes de fallar.",
    )
    args = parser.parse_args()
    if args.count_max_duration <= 0 or args.count_stop_timeout < 3:
        parser.error("count-max-duration debe ser positivo y count-stop-timeout al menos 3 segundos")
    return args


def main():
    args = parse_args()
    # Un SIGTERM del servicio debe pasar por la limpieza del `finally`:
    # detener el worker y liberar SPI. Sin manejador, Python terminaba el
    # proceso sin ejecutar la limpieza.
    signal.signal(signal.SIGTERM, shutdown_signal_handler)
    global SPI_SPEED_HZ, SPI_BUS, SPI_DEV
    global TX_POWER_DBM
    global LORA_INIT_ATTEMPTS
    global COUNT_PROJECT_DIR, COUNT_VENV_PYTHON, COUNT_SCRIPT_PATH
    global COUNT_ENGINE_PATH, COUNT_SOURCE_URL, COUNT_LOG_PATH
    global COUNT_CSI_SENSOR_ID, COUNT_CSI_WIDTH, COUNT_CSI_HEIGHT
    global COUNT_CSI_FPS, COUNT_CSI_FLIP, COUNT_NO_DISPLAY
    global COUNT_DISPLAY_WIDTH, COUNT_DISPLAY_HEIGHT
    global COUNT_MAX_DURATION_SEC, COUNT_STOP_TIMEOUT_SEC
    global COUNT_WORKER_OPTIONS
    if (
        args.use_gpio_rst
        or args.rst_gpio_line is not None
        or args.rst_gpio_chip is not None
        or args.rst_gpio_offset is not None
    ):
        print(
            "[GPIO] Aviso: --use-gpio-rst y --rst-gpio-* estan obsoletos y se ignoran. "
            "El RST del SX1278 va puenteado a 3.3 V (pin 17) y el pin 29 queda libre."
        )
    LORA_INIT_ATTEMPTS = max(1, args.lora_init_attempts)
    SPI_SPEED_HZ = args.spi_speed
    SPI_BUS = args.spi_bus
    SPI_DEV = args.spi_dev
    TX_POWER_DBM = min(max(args.tx_power, 2), 17)
    COUNT_SCRIPT_PATH = args.count_script
    COUNT_PROJECT_DIR = args.count_project_dir
    COUNT_VENV_PYTHON = args.count_python
    COUNT_ENGINE_PATH = args.count_engine
    COUNT_SOURCE_URL = args.count_source
    COUNT_CSI_SENSOR_ID = args.count_csi_sensor_id
    COUNT_CSI_WIDTH = args.count_csi_width
    COUNT_CSI_HEIGHT = args.count_csi_height
    COUNT_CSI_FPS = args.count_csi_fps
    COUNT_CSI_FLIP = args.count_csi_flip
    COUNT_NO_DISPLAY = not args.count_display
    COUNT_DISPLAY_WIDTH = args.count_display_width
    COUNT_DISPLAY_HEIGHT = args.count_display_height
    COUNT_LOG_PATH = args.count_log
    COUNT_MAX_DURATION_SEC = args.count_max_duration
    COUNT_STOP_TIMEOUT_SEC = args.count_stop_timeout
    COUNT_WORKER_OPTIONS = [
        "--tracker", args.count_tracker,
        "--input-layout", args.count_input_layout,
        "--normalization", args.count_normalization,
    ]
    for class_id in args.count_class_id or []:
        COUNT_WORKER_OPTIONS.extend(["--class-id", str(class_id)])
    if args.count_allow_tracker_fallback:
        COUNT_WORKER_OPTIONS.append("--allow-tracker-fallback")

    rx = SX1278Receiver(
        crc_enabled=not args.crc_off,
        debug_interval_s=args.debug_interval,
    )

    try:
        print("Iniciando receptor LoRa en Jetson...")
        try:
            configure_secure_protocol()
        except ValueError as exc:
            print(f"No se pudo activar la seguridad IoT: {exc}")
            print("Configura IOT_SHARED_SECRET con 64 caracteres hexadecimales.")
            return 1

        if not rx.begin():
            print("No se pudo inicializar el SX1278.")
            print("Revisa el mensaje [SPI], [GPIO] o [LoRa] anterior para conocer la causa.")
            return 1

        print("SX1278 inicializado correctamente.")
        print("Si no aparecen paquetes, revisa que el ESP32 imprima:")
        print("[LoRa] SF=7 BW=125kHz CR=4/5 CRC=ON")
        print("Para diagnostico rapido sin CRC: python3 lora_jetson_rx.py --crc-off")
        print("Esperando paquetes...\n")
        rx.print_debug_status(force=True)
        last_count_poll_at = 0.0

        while True:
            rx.print_debug_status()
            now = time.monotonic()
            if now - last_count_poll_at >= 1.0:
                count_controller.sync_worker_state()
                last_count_poll_at = now
            packet = rx.check_packet()

            if packet is not None:
                print("------------")
                if not packet["ok"]:
                    print(
                        f"Paquete con error: {packet['error']} "
                        f"| IRQ=0x{packet['irq']:02X} "
                        f"| RSSI={packet.get('rssi')} "
                        f"| SNR={packet.get('snr')}"
                    )
                else:
                    print(f"LoRa RX: {packet['payload_text']}")
                    print(f"Longitud: {packet['length']} bytes")
                    print(f"RSSI: {packet['rssi']}")
                    print(f"SNR: {packet['snr']}")
                    print(f"IRQ: 0x{packet['irq']:02X}")
                    print(f"RAW: {packet['payload_raw']}")
                    maybe_reply_to_command(rx, packet["payload_text"])

            time.sleep(0.05)

    except KeyboardInterrupt:
        print("\nSaliendo...")
    finally:
        # Señales repetidas no deben interrumpir la liberación del SPI.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        try:
            if count_controller.is_worker_alive():
                count_controller.stop(reason="controller_shutdown")
        finally:
            count_controller.close_log_file()
            try:
                if secure_protocol is not None:
                    secure_protocol.close()
            finally:
                rx.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
