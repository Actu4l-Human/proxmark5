#!/usr/bin/env python3
"""Read PM5 identification and BWM telemetry over USB using only the standard library.

Sends only the nonce ping, version, capabilities and, when the running OS reports
BWM support, the read-only battery and BWM version queries. It does not enable RF,
change device settings, or flash firmware. update.py owns this reader: `device`,
`verify` and the `flash-bwm` preflight all call `query`.
"""
from __future__ import annotations

import fcntl
import os
import re
import select
import struct
import termios
import time
import tty

ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
BATTERY_FIELDS = ("present", "gauge_ok", "charge_percent", "voltage_mv", "current_ma",
                  "remaining_mah", "full_charge_mah", "design_capacity_mah", "temperature_c10",
                  "charger_fault", "charge_status", "health_percent")


class DeviceStatusError(ValueError):
    """The device answered a command with a non-zero status."""

    def __init__(self, command, status, reason):
        super().__init__(f"Command {command:04x}: status={status}, reason={reason}")
        self.command = command
        self.status = status
        self.reason = reason


def crc_a(data):
    crc = 0x6363
    for byte in data:
        value = byte ^ (crc & 0xFF)
        value = (value ^ (value << 4)) & 0xFF
        crc = (crc >> 8) ^ (value << 8) ^ (value << 3) ^ (value >> 4)
    return crc


def request(fd, command, payload=b""):
    frame = b"PM3a" + struct.pack("<HH", 0x8000 | len(payload), command) + payload
    frame += struct.pack(">H", crc_a(frame))
    deadline = time.monotonic() + 5
    pending = memoryview(frame)
    while pending:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([], [fd], [], remaining)[1]:
            raise TimeoutError("USB write timed out")
        try:
            count = os.write(fd, pending)
        except BlockingIOError:
            continue
        if count == 0:
            raise OSError("USB disconnected during write")
        pending = pending[count:]

    buffer = b""
    received = 0
    while time.monotonic() < deadline:
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            break
        try:
            chunk = os.read(fd, 8192)
        except BlockingIOError:
            continue
        if not chunk:
            raise OSError("USB disconnected during read")
        received += len(chunk)
        if received > 65536:
            raise ValueError("Response exceeded diagnostic byte limit")
        buffer += chunk
        while len(buffer) >= 4:
            start = buffer.find(b"PM3b")
            if start < 0:
                buffer = buffer[-3:]
                break
            buffer = buffer[start:]
            if len(buffer) < 10:
                break
            length, status, reason, reply = struct.unpack("<HbbH", buffer[4:10])
            size = length & 0x7FFF
            if not length & 0x8000 or size > 4064:
                raise ValueError("Unsupported response framing")
            if len(buffer) < size + 12:
                break
            packet, buffer = buffer[:size + 12], buffer[size + 12:]
            if packet[-2:] not in (b"b3", struct.pack(">H", crc_a(packet[:-2]))):
                raise ValueError("Response checksum mismatch")
            if reply != command:
                continue  # Ignore asynchronous device debug messages.
            if status != 0:
                raise DeviceStatusError(command, status, reason)
            return packet[10:-2]
    raise TimeoutError(f"No reply to command {command:04x}; no retry was sent")


def decode_version_text(payload: bytes) -> str:
    if len(payload) < 12:
        raise ValueError("Version reply is shorter than its header")
    length = struct.unpack_from("<I", payload, 8)[0]
    if not 0 < length <= len(payload) - 12:
        raise ValueError("Version reply has an invalid text length")
    return payload[12:12 + length].split(b"\0", 1)[0].decode("utf-8", errors="replace")


def decode_capabilities(payload: bytes) -> dict | None:
    """Capability version 13 in its 18-byte layout; any other shape is None."""
    if len(payload) != 18 or payload[0] != 13:
        return None
    flags = struct.unpack_from("<I", payload, 9)[0]
    return {
        "is_pm5": bool(flags & (1 << 28)),
        "has_bwm": bool(payload[17] & 2),
        "has_hf_a": bool(flags & (1 << 14)),
        "has_iso15693": bool(flags & (1 << 16)),
        "has_lf": bool(flags & (1 << 7)),
        "maximum_payload": struct.unpack_from("<H", payload, 13)[0],
    }


def decode_battery(payload: bytes) -> dict:
    """Unpack the packed 19-byte bwm_battery_info_t reply."""
    if len(payload) != 19:
        raise ValueError("Battery reply is not the 19-byte packed layout")
    battery = dict(zip(BATTERY_FIELDS, struct.unpack("<??HHhHHHhBBB", payload)))
    battery["temperature_c"] = battery.pop("temperature_c10") / 10
    return battery


def _version_line(version_text: str, name: str) -> str | None:
    found = []
    for line in ANSI.sub("", version_text).splitlines():
        match = re.match(rf"\s*{name}\.+\s", line)
        if match:
            found.append(line[match.end():])
    return found[0] if len(found) == 1 else None


def os_line(version_text: str) -> str | None:
    """The text after the single OS line: label, build time and source hash."""
    return _version_line(version_text, "OS")


def bootrom_line(version_text: str) -> str | None:
    """The text after the single Bootrom line."""
    return _version_line(version_text, "Bootrom")


def query(port: str) -> dict:
    """Read identification, capabilities and BWM telemetry; nothing on the device changes."""
    fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    original = None
    try:
        fcntl.ioctl(fd, termios.TIOCEXCL)
        original = termios.tcgetattr(fd)
        tty.setraw(fd)
        nonce = os.urandom(16)
        if request(fd, 0x0109, nonce) != nonce:
            raise ValueError("Ping did not echo the fresh challenge")
        version_text = decode_version_text(request(fd, 0x0107))
        capabilities = request(fd, 0x0112)
        result = {
            "port": port,
            "nonce_ping_verified": True,
            "version_text": version_text,
            "os_line": os_line(version_text),
            "bootrom_line": bootrom_line(version_text),
            "capabilities_hex": capabilities.hex(),
            "capabilities_version": capabilities[0] if capabilities else None,
            "capabilities_v13": decode_capabilities(capabilities),
            "battery": None,
            "battery_error": None,
            "bwm_version": None,
            "bwm_version_error": None,
        }
        # Only an OS that reports BWM support can forward the BWM queries; a failing
        # BWM read is reported, never aborting the identification above.
        if result["capabilities_v13"] and result["capabilities_v13"]["has_bwm"]:
            try:
                result["battery"] = decode_battery(request(fd, 0x0184))
            except (TimeoutError, ValueError) as error:
                result["battery_error"] = str(error)
            try:
                reply = request(fd, 0x017E, b"\x04")
                result["bwm_version"] = reply.split(b"\0", 1)[0].decode("utf-8", errors="replace").strip()
            except (TimeoutError, ValueError) as error:
                result["bwm_version_error"] = str(error)
        return result
    finally:
        try:
            if original is not None:
                termios.tcsetattr(fd, termios.TCSANOW, original)
        finally:
            os.close(fd)
