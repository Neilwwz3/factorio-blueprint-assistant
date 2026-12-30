"""Source RCON client for the Factorio <-> LLM bridge.

Pure standard-library implementation of the Source RCON protocol
(https://developer.valvesoftware.com/wiki/Source_RCON_Protocol), which
Factorio implements exactly.  The bridge uses this to send a single
``rcon.print(...)`` command per request and read back the JSON the mod
prints to the RCON stream.

Wire format (all integers little-endian)::

    | 4 bytes : int32 size   -- number of bytes AFTER this field
    | 4 bytes : int32 id
    | 4 bytes : int32 type
    | N bytes : body (command / response text)
    | 1 byte  : NUL  (body null terminator)
    | 1 byte  : NUL  (empty-string terminator)

``size`` therefore equals ``4 (id) + 4 (type) + len(body) + 2 (NULs)``.

Packet types:
    0 = SERVERDATA_RESPONSE_VALUE
    2 = SERVERDATA_EXECCOMMAND
    3 = SERVERDATA_AUTH
"""

import socket
import struct


# ---- exceptions ---------------------------------------------------

class RconError(Exception):
    """Base class for all RCON errors."""


class RconAuthError(RconError):
    """Raised when the RCON password is rejected."""


class RconTimeout(RconError):
    """Raised when a socket recv() exceeds the configured timeout."""


class RconConnectionClosed(RconError):
    """Raised when the peer closes the connection mid-packet."""


# ---- constants ----------------------------------------------------

_TYPE_RESPONSE = 0     # SERVERDATA_RESPONSE_VALUE
_TYPE_EXECCOMMAND = 2  # SERVERDATA_EXECCOMMAND (client -> server)
_TYPE_AUTH = 3         # SERVERDATA_AUTH (client -> server)
# SERVERDATA_AUTH_RESPONSE is the *server -> client* reply to SERVERDATA_AUTH.
# Per the Source RCON protocol its type value is 2 (same numeric value as
# EXECCOMMAND, but in the server->client direction it is the auth response).
_TYPE_AUTH_RESPONSE = 2

_AUTH_FAIL_ID = -1      # Factorio/Source sends id -1 on auth failure


# ---- client -------------------------------------------------------

class RconClient:
    """Minimal, robust Source RCON client."""

    def __init__(self, host, port, password, timeout=30.0):
        self.host = host
        self.port = int(port)
        self.password = password
        self.timeout = float(timeout)
        self.sock = None
        self._authed = False
        self._id_counter = 0

    # -- id generation ---------------------------------------------

    def _next_id(self):
        # Keep ids positive and well within int32 range.
        self._id_counter = (self._id_counter + 1) % (2 ** 31 - 1)
        return self._id_counter

    # -- packet (de)serialization ----------------------------------

    @staticmethod
    def _encode(id_, type_, body):
        """Build one RCON packet as bytes."""
        if isinstance(body, str):
            body = body.encode("utf-8")
        # size counts everything after the 4-byte size field:
        # id(4) + type(4) + body + 2 terminating NULs
        size = 4 + 4 + len(body) + 2
        return struct.pack("<iii", size, id_, type_) + body + b"\x00\x00"

    def _send_packet(self, id_, type_, body=""):
        self.sock.sendall(self._encode(id_, type_, body))

    def _recv_exact(self, n):
        """Read exactly ``n`` bytes, raising on EOF or timeout."""
        if n <= 0:
            return b""
        buf = b""
        while len(buf) < n:
            try:
                chunk = self.sock.recv(n - len(buf))
            except socket.timeout:
                raise RconTimeout("Timed out reading %d bytes from socket" % n)
            if not chunk:
                raise RconConnectionClosed(
                    "Peer closed connection while reading packet")
            buf += chunk
        return buf

    def _recv_packet(self):
        """Read one RCON packet and return (id, type, body_bytes)."""
        (size,) = struct.unpack("<i", self._recv_exact(4))
        if size < 10:
            raise RconError("Malformed RCON packet: size=%d (< 10)" % size)
        rest = self._recv_exact(size)
        id_, type_ = struct.unpack("<ii", rest[:8])
        # body sits between the 8-byte header and the 2 trailing NULs
        body = rest[8:size - 2]
        return id_, type_, body

    # -- public API -------------------------------------------------

    def connect(self):
        """Open the TCP socket and perform the Source RCON AUTH handshake."""
        if self.sock is not None:
            raise RconError("Already connected")

        try:
            self.sock = socket.create_connection(
                (self.host, self.port), timeout=self.timeout)
        except OSError as e:
            raise RconError("Cannot connect to %s:%s: %s"
                            % (self.host, self.port, e))
        self.sock.settimeout(self.timeout)

        auth_id = self._next_id()
        self._send_packet(auth_id, _TYPE_AUTH, self.password)

        # Factorio/Source replies with a SERVERDATA_AUTH_RESPONSE (type 2).
        # On failure it sends id -1 -- sometimes preceded by an empty
        # RESPONSE_VALUE (type 0) with id -1.  Read until we see the auth
        # response (type 2); only id -1 signals failure.
        while True:
            try:
                id_, type_, _body = self._recv_packet()
            except (socket.timeout, RconTimeout):
                raise RconTimeout("Timed out waiting for AUTH response")
            if type_ == _TYPE_AUTH_RESPONSE:  # 2
                if id_ == _AUTH_FAIL_ID:
                    self.close()
                    raise RconAuthError("RCON authentication failed "
                                        "(bad password)")
                break  # success
            # Failure may arrive as an empty RESPONSE_VALUE with id -1 first.
            if type_ == _TYPE_RESPONSE and id_ == _AUTH_FAIL_ID:
                self.close()
                raise RconAuthError("RCON authentication failed "
                                    "(bad password)")
            # Any other stray packet is ignored.

        self._authed = True

    def exec_command(self, cmd):
        """Send one EXECCOMMAND and return the response text.

        Wire behaviour (Factorio 2.1.24, verified empirically):

        * the reply is one SERVERDATA_RESPONSE_VALUE (type 0) packet carrying
          the request id and the output body -- a 50KB ``rcon.print`` arrives
          as a *single* packet;
        * Factorio does **not** send the Source-style empty terminator
          packet, so we must not wait for one (that used to deadlock until
          timeout and then discard the output);
        * an empty body means the command produced no output (e.g. the 2.0+
          ``/sc`` "repeat to proceed" achievement confirmation swallow).

        We therefore read packets with the request id until either an empty
        body arrives or a short inter-packet gap expires after real output
        (covers multiple ``rcon.print`` calls inside one command).
        """
        if not self._authed:
            raise RconError("Not authenticated; call connect() first")

        cmd_id = self._next_id()
        try:
            self._send_packet(cmd_id, _TYPE_EXECCOMMAND, cmd)
        except socket.timeout:
            raise RconTimeout("Timed out sending command")

        chunks = []
        gap = 0.75  # seconds; trailing-packet drain once output has started
        while True:
            try:
                rid, type_, body = self._recv_packet()
            except (socket.timeout, RconTimeout):
                if chunks:
                    break  # quiet gap after output -> response complete
                raise RconTimeout(
                    "Timed out reading RCON response (no packet arrived)")
            if type_ != _TYPE_RESPONSE:  # 0
                continue
            if rid != cmd_id:
                continue  # stray packet from another request
            if not body:
                break  # empty body: Source terminator OR no-output reply
            chunks.append(body)
            self.sock.settimeout(gap)
        self.sock.settimeout(self.timeout)  # restore full timeout
        return b"".join(chunks).decode("utf-8", errors="replace")

    def close(self):
        """Close the socket and reset auth state."""
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        self._authed = False
