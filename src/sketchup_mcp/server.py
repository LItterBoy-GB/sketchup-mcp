from mcp.server.fastmcp import FastMCP, Context
from mcp.types import CallToolResult, TextContent
import socket
import json
import asyncio
import logging
import os
import threading
import time
import weakref
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from contextlib import asynccontextmanager, contextmanager
from typing import AsyncIterator, Dict, Any, Iterator, List, Optional, Tuple

from . import instance_registry, modal_guard, startup

# Configure logging
logging.basicConfig(level=logging.INFO, 
                   format='%(asctime)s - %(name)s - %(levelname)s - %(message)s')
logger = logging.getLogger("SketchupMCPServer")

# Define version directly to avoid pkg_resources dependency
__version__ = "0.2.0"
logger.info(f"SketchupMCP Server version {__version__} starting up")

DEFAULT_SKETCHUP_HOST = "localhost"
DEFAULT_SKETCHUP_PORT = 9876
SKETCHUP_PORT_ENV = "SKETCHUP_MCP_PORT"
DEFAULT_REQUEST_TIMEOUT_MS = 15_000
DISCOVERY_REQUEST_TIMEOUT_MS = 2_000
DISCOVERY_MAX_WORKERS = 16
REQUEST_TIMEOUT_ENV = "SKETCHUP_MCP_REQUEST_TIMEOUT_MS"
DEFAULT_IDLE_TIMEOUT_SEC = 0.0
IDLE_TIMEOUT_ENV = "SKETCHUP_MCP_IDLE_TIMEOUT_SEC"
CONTENT_LENGTH_PREFIX = b"Content-Length:"
# 仅这些读取操作允许重发；任意 Ruby 和未知工具均按可能修改模型处理。
REPLAY_SAFE_TOOLS = frozenset({"ping", "get_instance_info", "get_selection"})


class RequestOutcomeUnknown(ConnectionError):
    """A request may have executed; callers must inspect state before retrying."""


class RubyToolError(Exception):
    def __init__(self, error: Dict[str, Any]):
        self.details = error
        super().__init__(error.get("message", "SketchUp operation failed"))

@dataclass
class _ServiceDefaults:
    """Process configuration shared by one launched MCP service.

    These are launch-time defaults, not mutable client preferences. A tool's
    ``set_connection_port`` and temporary autostart consent live in the
    corresponding MCP session below.
    """

    sketchup_port: Optional[int] = None
    allow_autostart: bool = False
    sketchup_executable: Optional[str] = None
    startup_timeout: Optional[float] = None
    request_timeout_ms: Optional[int] = None


@dataclass
class _SessionState:
    sketchup_port: Optional[int] = None


_service_defaults = _ServiceDefaults()
_service_defaults_lock = threading.RLock()
_session_states: "weakref.WeakKeyDictionary[Any, _SessionState]" = weakref.WeakKeyDictionary()
_session_states_lock = threading.RLock()

# Kept only for direct callers of the old public helper API. MCP tools use
# ctx.session state and never read or write this process-wide compatibility
# value.
_sketchup_port_override: Optional[int] = None
_port_override_lock = threading.RLock()
_port_locks: Dict[Tuple[str, int], threading.RLock] = {}
_port_locks_lock = threading.Lock()
_last_activity_monotonic = time.monotonic()
_active_request_count = 0
_activity_lock = threading.Lock()
_idle_watchdog_started = False

def _frame_json_payload(payload: bytes) -> bytes:
    return f"Content-Length: {len(payload)}\r\n\r\n".encode("ascii") + payload

def _looks_like_framed_response(data: bytes) -> bool:
    prefix = CONTENT_LENGTH_PREFIX.lower()
    lowered = data.lower()
    return lowered.startswith(prefix) or prefix.startswith(lowered)

def _extract_framed_body(data: bytes) -> bytes | None:
    header_end = data.find(b"\r\n\r\n")
    if header_end == -1:
        return None

    header = data[:header_end].decode("ascii", errors="replace")
    content_length = None
    for line in header.split("\r\n"):
        name, separator, value = line.partition(":")
        if separator and name.strip().lower() == "content-length":
            content_length = int(value.strip())
            break

    if content_length is None or content_length < 0:
        raise ValueError("Missing or invalid Content-Length header")

    body_start = header_end + len(b"\r\n\r\n")
    body_end = body_start + content_length
    if len(data) < body_end:
        return None

    return data[body_start:body_end]

def _request_prevents_modal_hang(request: Dict[str, Any]) -> bool:
    if request.get("method") != "tools/call":
        return False

    params = request.get("params")
    if not isinstance(params, dict) or params.get("name") != "eval_ruby":
        return False

    arguments = params.get("arguments")
    return isinstance(arguments, dict) and arguments.get("prevent_modal_hang") is True

def mark_activity_started() -> None:
    global _active_request_count, _last_activity_monotonic
    with _activity_lock:
        _active_request_count += 1
        _last_activity_monotonic = time.monotonic()

def mark_activity_finished() -> None:
    global _active_request_count, _last_activity_monotonic
    with _activity_lock:
        _active_request_count = max(0, _active_request_count - 1)
        _last_activity_monotonic = time.monotonic()

def _server_is_idle_too_long(now: float, timeout_sec: float) -> bool:
    if timeout_sec <= 0:
        return False

    with _activity_lock:
        if _active_request_count > 0:
            return False
        return now - _last_activity_monotonic > timeout_sec

def start_idle_watchdog() -> None:
    global _idle_watchdog_started
    if _idle_watchdog_started:
        return

    timeout_sec = get_idle_timeout_sec()
    if timeout_sec <= 0:
        logger.info("MCP idle watchdog disabled")
        return

    _idle_watchdog_started = True

    def watch_idle_timeout() -> None:
        interval = min(60.0, max(1.0, timeout_sec / 4.0))
        while True:
            time.sleep(interval)
            if _server_is_idle_too_long(time.monotonic(), timeout_sec):
                logger.info("MCP server idle for %.1f seconds; exiting", timeout_sec)
                os._exit(0)

    thread = threading.Thread(target=watch_idle_timeout, name="sketchup-mcp-idle-watchdog", daemon=True)
    thread.start()

@dataclass
class SketchupConnection:
    host: str
    port: int
    sock: socket.socket = None
    session: Any = None
    service_preapproved_autostart: bool = False
    sketchup_executable: Optional[str] = None
    startup_timeout: Optional[float] = None
    
    def connect(self, allow_autostart: bool = True) -> bool:
        """Connect to the Sketchup extension socket server"""
        if self.sock:
            try:
                # Test if connection is still alive
                self.sock.settimeout(0.1)
                self.sock.send(b'')
                return True
            except (socket.error, BrokenPipeError, ConnectionResetError):
                # Connection is dead, close it and reconnect
                logger.info("Connection test failed, reconnecting...")
                self.disconnect()

        if self._connect_once():
            return True

        autostart_started = False
        if allow_autostart:
            if self.session is None and not self.service_preapproved_autostart and self.sketchup_executable is None:
                autostart_started = startup.maybe_start_sketchup(self.port)
            else:
                autostart_started = startup.maybe_start_sketchup(
                    self.port,
                    session=self.session,
                    service_preapproved=self.service_preapproved_autostart,
                    sketchup_exe=self.sketchup_executable,
                )

        if allow_autostart and autostart_started:
            logger.info("Sketchup autostart requested; waiting for port %s", self.port)
            if self._connect_once():
                return True

            startup_timeout = self.startup_timeout
            if startup_timeout is None:
                startup_timeout = startup.get_startup_timeout()
            if startup_timeout <= 0:
                return False

            deadline = time.monotonic() + startup_timeout
            while time.monotonic() <= deadline:
                time.sleep(0.5)
                if self._connect_once():
                    return True

        return False

    def _connect_once(self) -> bool:
        try:
            self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            self.sock.connect((self.host, self.port))
            logger.info(f"Connected to Sketchup at {self.host}:{self.port}")
            return True
        except Exception as e:
            logger.error(f"Failed to connect to Sketchup: {str(e)}")
            self.sock = None
            return False
    
    def disconnect(self):
        """Disconnect from the Sketchup extension"""
        if self.sock:
            try:
                self.sock.close()
            except Exception as e:
                logger.error(f"Error disconnecting from Sketchup: {str(e)}")
            finally:
                self.sock = None

    def receive_full_response(self, sock, buffer_size=8192, timeout_ms: Optional[int] = None):
        """Receive the complete response, potentially in multiple chunks"""
        chunks = []
        effective_timeout_ms = get_request_timeout_ms() if timeout_ms is None else timeout_ms
        deadline = time.monotonic() + effective_timeout_ms / 1000
        
        try:
            while True:
                try:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise socket.timeout("Response deadline exceeded")
                    sock.settimeout(remaining)
                    chunk = sock.recv(buffer_size)
                    if not chunk:
                        if not chunks:
                            raise ConnectionError("Connection closed before receiving any data")
                        break
                    
                    chunks.append(chunk)
                    
                    try:
                        data = b''.join(chunks)
                        if _looks_like_framed_response(data):
                            body = _extract_framed_body(data)
                            if body is None:
                                continue
                            logger.info(f"Received complete framed response ({len(body)} bytes)")
                            return body

                        json.loads(data.decode('utf-8'))
                        logger.info(f"Received complete response ({len(data)} bytes)")
                        return data
                    except (json.JSONDecodeError, UnicodeDecodeError):
                        continue
                except socket.timeout:
                    logger.warning("Socket timeout during chunked receive")
                    if not chunks:
                        raise
                    break
                except (ConnectionError, BrokenPipeError, ConnectionResetError) as e:
                    logger.error(f"Socket connection error during receive: {str(e)}")
                    raise
        except socket.timeout:
            logger.warning("Socket timeout during chunked receive")
            raise
        except Exception as e:
            logger.error(f"Error during receive: {str(e)}")
            raise
            
        if chunks:
            data = b''.join(chunks)
            logger.info(f"Returning data after receive completion ({len(data)} bytes)")
            if _looks_like_framed_response(data):
                body = _extract_framed_body(data)
                if body is None:
                    raise ConnectionError("Incomplete framed response received")
                return body

            try:
                json.loads(data.decode('utf-8'))
                return data
            except (json.JSONDecodeError, UnicodeDecodeError):
                raise ConnectionError("Incomplete JSON response received")
        else:
            raise ConnectionError("No data received")

    def send_command(
        self,
        method: str,
        params: Dict[str, Any] = None,
        request_id: Any = None,
        *,
        allow_autostart: bool = True,
        request_timeout_ms: Optional[int] = None,
        max_retries: int = 2,
    ) -> Dict[str, Any]:
        """Send a JSON-RPC request to Sketchup and return the response"""
        mark_activity_started()
        try:
            return self._send_command(
                method,
                params,
                request_id,
                allow_autostart=allow_autostart,
                request_timeout_ms=request_timeout_ms,
                max_retries=max_retries,
            )
        finally:
            mark_activity_finished()

    def _send_command(
        self,
        method: str,
        params: Dict[str, Any] = None,
        request_id: Any = None,
        *,
        allow_autostart: bool = True,
        request_timeout_ms: Optional[int] = None,
        max_retries: int = 2,
    ) -> Dict[str, Any]:
        """Send a JSON-RPC request to Sketchup and return the response"""
        effective_timeout_ms = get_request_timeout_ms() if request_timeout_ms is None else int(request_timeout_ms)
        if effective_timeout_ms <= 0:
            raise ValueError("request_timeout_ms must be a positive integer")
        if max_retries < 0:
            raise ValueError("max_retries must be non-negative")

        # Try to connect if not connected
        if not self.connect(allow_autostart=allow_autostart):
            raise ConnectionError("Not connected to Sketchup")
        
        # Ensure we're sending a proper JSON-RPC request
        if method == "tools/call" and params and "name" in params and "arguments" in params:
            # This is already in the correct format
            request = {
                "jsonrpc": "2.0",
                "method": method,
                "params": params,
                "id": request_id
            }
        else:
            # This is a direct command - convert to JSON-RPC
            command_name = method
            command_params = params or {}
            
            # Log the conversion
            logger.info(f"Converting direct command '{command_name}' to JSON-RPC format")
            
            request = {
                "jsonrpc": "2.0",
                "method": "tools/call",
                "params": {
                    "name": command_name,
                    "arguments": command_params
                },
                "id": request_id
            }
        
        replay_safe = request["params"]["name"] in REPLAY_SAFE_TOOLS
        if not replay_safe:
            max_retries = 0
        retry_count = 0
        
        while retry_count <= max_retries:
            send_started = False
            try:
                request["_mcp"] = {
                    "sent_at_ms": int(time.time() * 1000),
                    "timeout_ms": effective_timeout_ms,
                }
                logger.info(f"Sending JSON-RPC request: {request}")
                
                # Log the exact bytes being sent
                request_body = json.dumps(request).encode('utf-8')
                request_bytes = _frame_json_payload(request_body)
                logger.info(f"Raw bytes being sent: {request_bytes}")
                
                self.sock.settimeout(effective_timeout_ms / 1000)
                send_started = True
                self.sock.sendall(request_bytes)
                logger.info(f"Request sent, waiting for response...")
                
                self.sock.settimeout(effective_timeout_ms / 1000)
                
                response_data = self.receive_full_response(self.sock, timeout_ms=effective_timeout_ms)
                logger.info(f"Received {len(response_data)} bytes of data")
                
                response = json.loads(response_data.decode('utf-8'))
                logger.info(f"Response parsed: {response}")

                if not isinstance(response, dict):
                    raise ValueError("SketchUp returned a non-object response")
                if "id" in response and response["id"] != request_id:
                    raise ValueError("SketchUp response ID does not match the request")

                if "error" in response:
                    logger.error(f"Sketchup error: {response['error']}")
                    raise RubyToolError(response["error"])

                if "result" not in response:
                    raise ValueError("SketchUp response did not contain a result")
                result = response["result"]
                if not isinstance(result, dict):
                    raise ValueError("SketchUp tool result must be an object")
                if result.get("isError") or result.get("success") is False:
                    raise RubyToolError({"message": str(result.get("content", "SketchUp operation failed"))})
                return result
                
            except OSError as e:
                logger.warning(f"Connection error (attempt {retry_count+1}/{max_retries+1}): {str(e)}")
                if isinstance(e, socket.timeout) and _request_prevents_modal_hang(request):
                    try:
                        modal = modal_guard.interrupt_modal_for_port(self.host, self.port, request_id=request_id)
                    except Exception as guard_error:
                        self.disconnect()
                        raise RequestOutcomeUnknown(
                            "Request may still be executing; modal inspection failed. It was not replayed."
                        ) from guard_error
                    if modal:
                        self.disconnect()
                        raise modal_guard.ModalGuardInterrupted(modal)

                if send_started and not replay_safe:
                    self.disconnect()
                    raise RequestOutcomeUnknown(
                        "Request may have executed in SketchUp; it was not replayed. "
                        "Inspect the target model before retrying. " + str(e)
                    ) from e

                retry_count += 1
                
                if retry_count <= max_retries:
                    logger.info(f"Retrying connection...")
                    self.disconnect()
                    if not self.connect(allow_autostart=allow_autostart):
                        logger.error("Failed to reconnect")
                        raise ConnectionError("Failed to reconnect to SketchUp") from e
                else:
                    logger.error(f"Max retries reached, giving up")
                    self.disconnect()
                    raise Exception(f"Connection to Sketchup lost after {max_retries+1} attempts: {str(e)}")
            
            except (ValueError, UnicodeDecodeError) as e:
                self.disconnect()
                if send_started and not replay_safe:
                    raise RequestOutcomeUnknown(
                        "SketchUp returned an invalid response; request may have executed. "
                        "It was not replayed. " + str(e)
                    ) from e
                raise

            except RubyToolError:
                self.disconnect()
                raise
            
            except Exception as e:
                logger.error(f"Error communicating with Sketchup: {str(e)}")
                self.disconnect()
                if send_started and not replay_safe:
                    raise RequestOutcomeUnknown(
                        "Request may have executed; response processing failed. It was not replayed. " + str(e)
                    ) from e
                raise Exception(f"Communication error with Sketchup: {str(e)}")

# Request-scoped connection routing
def get_sketchup_host() -> str:
    return DEFAULT_SKETCHUP_HOST


def configure_service_defaults(
    *,
    sketchup_port: Any = None,
    allow_autostart: bool = False,
    sketchup_executable: Optional[str] = None,
    startup_timeout: Optional[float] = None,
    request_timeout_ms: Optional[int] = None,
) -> None:
    """Configure launch-time defaults for one MCP service instance."""
    parsed_port = None if sketchup_port is None else _parse_sketchup_port(sketchup_port, "sketchup_port")
    if startup_timeout is not None and startup_timeout <= 0:
        raise ValueError("startup_timeout must be a positive number")
    if request_timeout_ms is not None and request_timeout_ms <= 0:
        raise ValueError("request_timeout_ms must be a positive integer")

    with _service_defaults_lock:
        _service_defaults.sketchup_port = parsed_port
        _service_defaults.allow_autostart = bool(allow_autostart)
        _service_defaults.sketchup_executable = sketchup_executable
        _service_defaults.startup_timeout = startup_timeout
        _service_defaults.request_timeout_ms = request_timeout_ms


def reset_service_defaults() -> None:
    """Reset launch-time defaults; intended for isolated test processes."""
    configure_service_defaults()


def _service_defaults_snapshot() -> _ServiceDefaults:
    with _service_defaults_lock:
        return _ServiceDefaults(
            sketchup_port=_service_defaults.sketchup_port,
            allow_autostart=_service_defaults.allow_autostart,
            sketchup_executable=_service_defaults.sketchup_executable,
            startup_timeout=_service_defaults.startup_timeout,
            request_timeout_ms=_service_defaults.request_timeout_ms,
        )


def _session_from_context(ctx: Any) -> Any:
    if ctx is None:
        return None
    try:
        return ctx.session
    except (AttributeError, ValueError):
        return None


def _session_state(ctx: Any, *, create: bool = False) -> Optional[_SessionState]:
    session = _session_from_context(ctx)
    if session is None:
        return None
    with _session_states_lock:
        try:
            state = _session_states.get(session)
            if state is None and create:
                state = _SessionState()
                _session_states[session] = state
            return state
        except TypeError:
            # Never make an unrecognised context process-global. The real MCP
            # ServerSession is weak-referenceable; simple fake contexts retain
            # the historical direct-call behavior in tests and integrations.
            return None


def clear_session_state(ctx: Any) -> None:
    """Remove state for a terminated MCP session when explicit cleanup is needed."""
    session = _session_from_context(ctx)
    if session is not None:
        with _session_states_lock:
            _session_states.pop(session, None)
        startup.clear_session_autostart_allowed(session)


def get_sketchup_port(port: Any = None, *, ctx: Any = None) -> int:
    """Resolve explicit port, then current MCP session, then service/environment."""
    if port is not None:
        return _parse_sketchup_port(port, "port")

    state = _session_state(ctx)
    if state is not None and state.sketchup_port is not None:
        return state.sketchup_port

    defaults = _service_defaults_snapshot()
    if defaults.sketchup_port is not None:
        return defaults.sketchup_port

    # Compatibility for callers that pre-date Context-based MCP sessions.
    if _session_from_context(ctx) is None:
        with _port_override_lock:
            if _sketchup_port_override is not None:
                return _sketchup_port_override

    raw_port = os.environ.get(SKETCHUP_PORT_ENV)
    if raw_port is None or raw_port.strip() == "":
        return DEFAULT_SKETCHUP_PORT

    return _parse_sketchup_port(raw_port, SKETCHUP_PORT_ENV)

def get_request_timeout_ms(*, ctx: Any = None) -> int:
    defaults = _service_defaults_snapshot()
    if defaults.request_timeout_ms is not None:
        return defaults.request_timeout_ms

    raw_timeout = os.environ.get(REQUEST_TIMEOUT_ENV)
    if raw_timeout is None or raw_timeout.strip() == "":
        return DEFAULT_REQUEST_TIMEOUT_MS

    try:
        timeout_ms = int(raw_timeout)
    except (TypeError, ValueError) as exc:
        raise ValueError(f"{REQUEST_TIMEOUT_ENV} must be a positive integer") from exc

    if timeout_ms <= 0:
        raise ValueError(f"{REQUEST_TIMEOUT_ENV} must be a positive integer")
    return timeout_ms

def get_idle_timeout_sec() -> float:
    raw_timeout = os.environ.get(IDLE_TIMEOUT_ENV)
    if raw_timeout is None or raw_timeout.strip() == "":
        return DEFAULT_IDLE_TIMEOUT_SEC

    try:
        timeout_sec = float(raw_timeout)
    except (TypeError, ValueError) as exc:
        raise ValueError(f"{IDLE_TIMEOUT_ENV} must be a non-negative number") from exc

    if timeout_sec < 0:
        raise ValueError(f"{IDLE_TIMEOUT_ENV} must be a non-negative number")
    return timeout_sec

def _parse_sketchup_port(value: Any, source: str) -> int:
    try:
        port = int(value)
    except (TypeError, ValueError) as exc:
        raise ValueError(f"{source} must be an integer from 1 to 65535") from exc

    if port < 1 or port > 65535:
        raise ValueError(f"{source} must be an integer from 1 to 65535")
    return port

def set_sketchup_port_override(port: Any, *, ctx: Any = None) -> int:
    global _sketchup_port_override

    parsed_port = _parse_sketchup_port(port, "port")

    state = _session_state(ctx, create=True)
    if state is not None:
        state.sketchup_port = parsed_port
        return parsed_port

    with _port_override_lock:
        _sketchup_port_override = parsed_port
    return parsed_port


def clear_sketchup_port_override() -> None:
    global _sketchup_port_override
    with _port_override_lock:
        _sketchup_port_override = None


def _connection_lock(host: str, port: int) -> threading.RLock:
    key = (host, port)
    with _port_locks_lock:
        lock = _port_locks.get(key)
        if lock is None:
            lock = threading.RLock()
            _port_locks[key] = lock
        return lock


def _autostart_allowed_for_context(ctx: Any = None) -> bool:
    defaults = _service_defaults_snapshot()
    return startup.autostart_allowed(
        _session_from_context(ctx),
        service_preapproved=defaults.allow_autostart,
    )


def _connection_error(host: str, port: int, *, allow_autostart: bool, ctx: Any = None) -> ConnectionError:
    permission_hint = ""
    if allow_autostart and not _autostart_allowed_for_context(ctx):
        permission_hint = (
            " Ask the user whether to start SketchUp. If the user agrees, call "
            "`allow_sketchup_autostart` and retry the SketchUp tool call."
        )
    return ConnectionError(
        "Could not connect to Sketchup at "
        f"{host}:{port}. Make sure the Sketchup extension is running.{permission_hint}"
    )


def _new_connection(host: str, port: int, *, ctx: Any = None) -> SketchupConnection:
    """Instantiate through the long-standing two-argument constructor shape."""
    connection = SketchupConnection(host=host, port=port)
    defaults = _service_defaults_snapshot()
    # Assign settings after construction so integrations that substitute the
    # historical ``SketchupConnection(host, port)`` test double keep working.
    connection.session = _session_from_context(ctx)
    connection.service_preapproved_autostart = defaults.allow_autostart
    connection.sketchup_executable = defaults.sketchup_executable
    connection.startup_timeout = defaults.startup_timeout
    return connection


def get_sketchup_connection(allow_autostart: bool = True, port: Any = None, *, ctx: Any = None) -> SketchupConnection:
    """Create a non-cached connection for compatibility with direct callers."""
    host = get_sketchup_host()
    target_port = get_sketchup_port(port, ctx=ctx)
    connection = _new_connection(host, target_port, ctx=ctx)
    if not connection.connect(allow_autostart=allow_autostart):
        connection.disconnect()
        raise _connection_error(host, target_port, allow_autostart=allow_autostart, ctx=ctx)
    return connection


@contextmanager
def _request_connection(
    port: Any = None,
    *,
    allow_autostart: bool = True,
    ctx: Any = None,
) -> Iterator[Tuple[SketchupConnection, Dict[str, Any]]]:
    """Open exactly one serialized Ruby TCP connection for a resolved target."""
    host = get_sketchup_host()
    target_port = get_sketchup_port(port, ctx=ctx)
    target = {"host": host, "port": target_port}

    with _connection_lock(host, target_port):
        connection = _new_connection(host, target_port, ctx=ctx)
        if not connection.connect(allow_autostart=allow_autostart):
            connection.disconnect()
            raise _connection_error(host, target_port, allow_autostart=allow_autostart, ctx=ctx)
        try:
            yield connection, target
        finally:
            connection.disconnect()


def _send_ruby_tool_sync(
    name: str,
    arguments: Dict[str, Any],
    request_id: Any,
    *,
    port: Any = None,
    allow_autostart: bool = True,
    request_timeout_ms: Optional[int] = None,
    max_retries: int = 2,
    ctx: Any = None,
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    effective_timeout_ms = get_request_timeout_ms(ctx=ctx) if request_timeout_ms is None else request_timeout_ms
    with _request_connection(port, allow_autostart=allow_autostart, ctx=ctx) as (connection, target):
        result = connection.send_command(
            method="tools/call",
            params={"name": name, "arguments": arguments},
            request_id=request_id,
            allow_autostart=allow_autostart,
            request_timeout_ms=effective_timeout_ms,
            max_retries=max_retries,
        )
    return result, target


async def _send_ruby_tool(
    name: str,
    arguments: Dict[str, Any],
    request_id: Any,
    *,
    port: Any = None,
    allow_autostart: bool = True,
    request_timeout_ms: Optional[int] = None,
    max_retries: int = 2,
    ctx: Any = None,
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    return await asyncio.to_thread(
        _send_ruby_tool_sync,
        name,
        arguments,
        request_id,
        port=port,
        allow_autostart=allow_autostart,
        request_timeout_ms=request_timeout_ms,
        max_retries=max_retries,
        ctx=ctx,
    )


async def _send_ruby_tool_for_context(
    ctx: Any,
    name: str,
    arguments: Dict[str, Any],
    request_id: Any,
    *,
    port: Any = None,
    allow_autostart: bool = True,
    request_timeout_ms: Optional[int] = None,
    max_retries: int = 2,
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    """Pass state only for an actual MCP Context, retaining direct-call ABI."""
    kwargs: Dict[str, Any] = {"port": port}
    if allow_autostart is not True:
        kwargs["allow_autostart"] = allow_autostart
    if request_timeout_ms is not None:
        kwargs["request_timeout_ms"] = request_timeout_ms
    if max_retries != 2:
        kwargs["max_retries"] = max_retries
    if _session_from_context(ctx) is not None:
        kwargs["ctx"] = ctx
    return await _send_ruby_tool(name, arguments, request_id, **kwargs)


def _tool_result(payload: Dict[str, Any]) -> CallToolResult:
    """Expose the same JSON object to text and structured MCP consumers."""
    return CallToolResult(
        content=[TextContent(type="text", text=json.dumps(payload, ensure_ascii=False))],
        structuredContent=payload,
        isError=payload.get("success") is False,
    )


def _error_payload(exc: BaseException, host: str, port: Any) -> Dict[str, Any]:
    unknown = isinstance(exc, (RequestOutcomeUnknown, modal_guard.ModalGuardInterrupted))
    details = exc.details if isinstance(exc, RubyToolError) else {}
    data = details.get("data", {})
    if not isinstance(data, dict):
        data = {}
    state = "unknown" if unknown else data.get("execution_state", "failed" if details else "not_started")
    error = {
        "code": "execution_unknown" if unknown else (
            "ruby_error" if details else "invalid_argument" if isinstance(exc, ValueError) else "connection_error"
        ),
        "type": data.get("type", type(exc).__name__),
        "message": str(exc),
        "execution_state": state,
        "retryable": state == "not_started" and not isinstance(exc, ValueError),
    }
    if "backtrace" in data:
        error["backtrace"] = data["backtrace"]
    payload = {"success": False, "result": None, "error": error, "target": {"host": host, "port": port}}
    if isinstance(exc, modal_guard.ModalGuardInterrupted):
        payload.update(exc.to_payload())
        payload["error"] = error
    return payload


def _tool_error(exc: BaseException, port: Any = None, *, ctx: Any = None) -> CallToolResult:
    try:
        target_port = get_sketchup_port(port, ctx=ctx)
    except ValueError:
        target_port = port
    return _tool_result(_error_payload(exc, get_sketchup_host(), target_port))


def _request_id(ctx: Context) -> Any:
    return getattr(ctx, "request_id", None)


def _result_text(result: Dict[str, Any]) -> Any:
    if "value" in result:
        return result["value"]
    content = result.get("content")
    if not isinstance(content, list) or not content:
        raise RequestOutcomeUnknown("SketchUp response did not contain tool content; inspect execution before retrying")
    first = content[0]
    if not isinstance(first, dict) or "text" not in first:
        raise RequestOutcomeUnknown("SketchUp response did not contain text content; inspect execution before retrying")
    return first["text"]


def _ruby_result(result: Dict[str, Any], target: Dict[str, Any]) -> CallToolResult:
    payload = {"success": True, "result": _result_text(result), "target": target}
    for key in ("ui_events", "resourceId"):
        if result.get(key) is not None:
            payload[key] = result[key]
    return _tool_result(payload)


def _get_instance_info_sync(port: Any = None, *, ctx: Any = None) -> Dict[str, Any]:
    result, target = _send_ruby_tool_sync(
        "get_instance_info",
        {},
        request_id="instance-info",
        port=port,
        allow_autostart=False,
        request_timeout_ms=DISCOVERY_REQUEST_TIMEOUT_MS,
        max_retries=0,
        ctx=ctx,
    )
    raw_info = _result_text(result)
    info = json.loads(raw_info) if isinstance(raw_info, str) else raw_info
    if not isinstance(info, dict):
        raise ValueError("SketchUp instance info must be an object")
    return {**info, **target}


def _discovery_candidates(ports: Optional[List[int]]) -> Dict[int, Dict[str, Any]]:
    candidates: Dict[int, Dict[str, Any]] = {}
    for entry in instance_registry.load_registered_instances():
        candidates[entry["port"]] = entry

    for port in ports or []:
        parsed_port = _parse_sketchup_port(port, "ports")
        candidates.setdefault(parsed_port, {"port": parsed_port})
    return candidates


def _list_sketchup_instances_sync(ports: Optional[List[int]]) -> Dict[str, Any]:
    instances: List[Dict[str, Any]] = []
    unavailable: List[Dict[str, Any]] = []

    candidates = sorted(_discovery_candidates(ports).items())
    if not candidates:
        return {"success": True, "instances": [], "unavailable": []}

    def probe(candidate: Tuple[int, Dict[str, Any]]) -> Tuple[str, Dict[str, Any]]:
        port, registry_entry = candidate
        try:
            info = _get_instance_info_sync(port)
            return "ready", {"status": "ready", "registered": "registry_path" in registry_entry, **info}
        except Exception as exc:
            return "unavailable", {
                "port": port,
                "pid": registry_entry.get("pid"),
                "registered": "registry_path" in registry_entry,
                "status": "unavailable",
                "error": str(exc),
            }

    with ThreadPoolExecutor(
        max_workers=min(len(candidates), DISCOVERY_MAX_WORKERS),
        thread_name_prefix="sketchup-discovery",
    ) as executor:
        for status, payload in executor.map(probe, candidates):
            (instances if status == "ready" else unavailable).append(payload)

    return {"success": True, "instances": instances, "unavailable": unavailable}

@asynccontextmanager
async def server_lifespan(server: FastMCP) -> AsyncIterator[Dict[str, Any]]:
    """Manage the MCP process without binding it to one SketchUp listener."""
    try:
        logger.info("SketchupMCP server starting up")
        yield {}
    finally:
        logger.info("SketchupMCP server shut down")

# Create MCP server with lifespan support
mcp = FastMCP(
    "SketchupMCP",
    instructions=(
        "SketchUp integration through the Model Context Protocol. If the user specifies "
        "a SketchUp listener port, pass that port directly to every SketchUp tool call. "
        "Explicit tool port takes precedence over the session default and environment. "
        "If the target instance is unclear, call list_sketchup_instances before any "
        "model-changing tool. Never fall back to another port after an explicit-port "
        "failure. Transport closed refers to the MCP stdio bridge, not a Ruby TCP-port response."
    ),
    lifespan=server_lifespan
)

# Tool endpoints
@mcp.tool()
def allow_sketchup_autostart(ctx: Context, allowed: bool = True) -> CallToolResult:
    """Allow only this MCP session to start SketchUp when its Ruby port is unreachable."""
    session = _session_from_context(ctx)
    startup.set_session_autostart_allowed(allowed, session=session)
    return _tool_result({
        "success": True,
        "autostart_allowed": _autostart_allowed_for_context(ctx),
        "session_autostart_allowed": bool(allowed),
    })

@mcp.tool()
def set_connection_port(ctx: Context, port: int) -> CallToolResult:
    """Set the default port used only when a SketchUp tool call omits port."""
    try:
        target_port = set_sketchup_port_override(port, ctx=ctx)
        return _tool_result({
            "success": True,
            "host": get_sketchup_host(),
            "port": target_port,
        })
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def get_instance_info(ctx: Context, port: int | None = None) -> CallToolResult:
    """Read a target SketchUp listener's identity and active-model fingerprint."""
    try:
        info = await asyncio.to_thread(_get_instance_info_sync, port, ctx=ctx)
        return _tool_result({"success": True, "instance": info})
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def list_sketchup_instances(ctx: Context, ports: List[int] | None = None) -> CallToolResult:
    """List registered local SketchUp listeners and explicitly supplied ports only."""
    try:
        return _tool_result(await asyncio.to_thread(_list_sketchup_instances_sync, ports))
    except Exception as e:
        return _tool_error(e, ctx=ctx)


@mcp.tool()
async def get_modal_state(ctx: Context, port: int | None = None) -> CallToolResult:
    """Inspect a target listener's SketchUp modal state without sending Ruby code."""
    try:
        target_port = get_sketchup_port(port, ctx=ctx)
        result = await asyncio.to_thread(
            modal_guard.modal_state_for_port,
            get_sketchup_host(),
            target_port,
            request_id=_request_id(ctx),
        )
        result["target"] = {"host": get_sketchup_host(), "port": target_port}
        return _tool_result(result)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)


@mcp.tool()
async def close_modal(ctx: Context, port: int | None = None) -> CallToolResult:
    """Close a target listener's detected modal window without waiting for Ruby TCP work."""
    try:
        target_port = get_sketchup_port(port, ctx=ctx)
        result = await asyncio.to_thread(
            modal_guard.close_modal_for_port,
            get_sketchup_host(),
            target_port,
            request_id=_request_id(ctx),
        )
        result["target"] = {"host": get_sketchup_host(), "port": target_port}
        return _tool_result(result)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def create_component(
    ctx: Context,
    type: str = "cube",
    position: List[float] = None,
    dimensions: List[float] = None,
    port: int | None = None,
) -> CallToolResult:
    """Create a component in the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx,
            "create_component",
            {"type": type, "position": position or [0, 0, 0], "dimensions": dimensions or [1, 1, 1]},
            _request_id(ctx),
            port=port,
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def delete_component(
    ctx: Context,
    id: str,
    port: int | None = None,
) -> CallToolResult:
    """Delete a component from the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx, "delete_component", {"id": id}, _request_id(ctx), port=port
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def transform_component(
    ctx: Context,
    id: str,
    position: List[float] = None,
    rotation: List[float] = None,
    scale: List[float] = None,
    port: int | None = None,
) -> CallToolResult:
    """Transform a component in the requested SketchUp listener."""
    try:
        arguments = {"id": id}
        if position is not None:
            arguments["position"] = position
        if rotation is not None:
            arguments["rotation"] = rotation
        if scale is not None:
            arguments["scale"] = scale
        result, target = await _send_ruby_tool_for_context(
            ctx, "transform_component", arguments, _request_id(ctx), port=port
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def get_selection(ctx: Context, port: int | None = None) -> CallToolResult:
    """Get the selection from the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(ctx, "get_selection", {}, _request_id(ctx), port=port)
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def open_model(ctx: Context, path: str, port: int | None = None) -> CallToolResult:
    """Open a .skp file on the SketchUp host after saving the active model to a temporary recovery file."""
    try:
        result, target = await _send_ruby_tool_for_context(ctx, "open_model", {"path": path}, _request_id(ctx), port=port)
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)


@mcp.tool()
async def close_model(ctx: Context, port: int | None = None) -> CallToolResult:
    """Close the active model after saving it to a temporary recovery file. On Windows, this creates a new model."""
    try:
        result, target = await _send_ruby_tool_for_context(ctx, "close_model", {}, _request_id(ctx), port=port)
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)


@mcp.tool()
async def set_material(
    ctx: Context,
    id: str,
    material: str,
    port: int | None = None,
) -> CallToolResult:
    """Set material in the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx, "set_material", {"id": id, "material": material}, _request_id(ctx), port=port
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def export_scene(
    ctx: Context,
    format: str = "skp",
    port: int | None = None,
) -> CallToolResult:
    """Export the scene from the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx, "export", {"format": format}, _request_id(ctx), port=port
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def capture_review_views(
    ctx: Context,
    persistent_id: int,
    output_dir: str = "",
    hide_others: bool = True,
    width: int = 1600,
    height: int = 1200,
    port: int | None = None,
) -> CallToolResult:
    """Capture review views from the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx,
            "capture_review_views",
            {
                "persistent_id": persistent_id,
                "output_dir": output_dir,
                "hide_others": hide_others,
                "width": width,
                "height": height,
            },
            _request_id(ctx),
            port=port,
        )
        response = {
            "success": True,
            "result": _result_text(result),
            "target": target,
        }
        return _tool_result(response)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def create_mortise_tenon(
    ctx: Context,
    mortise_id: str,
    tenon_id: str,
    width: float = 1.0,
    height: float = 1.0,
    depth: float = 1.0,
    offset_x: float = 0.0,
    offset_y: float = 0.0,
    offset_z: float = 0.0,
    port: int | None = None,
) -> CallToolResult:
    """Create a mortise and tenon joint in the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx,
            "create_mortise_tenon",
            {
                "mortise_id": mortise_id,
                "tenon_id": tenon_id,
                "width": width,
                "height": height,
                "depth": depth,
                "offset_x": offset_x,
                "offset_y": offset_y,
                "offset_z": offset_z,
            },
            _request_id(ctx),
            port=port,
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def create_dovetail(
    ctx: Context,
    tail_id: str,
    pin_id: str,
    width: float = 1.0,
    height: float = 1.0,
    depth: float = 1.0,
    angle: float = 15.0,
    num_tails: int = 3,
    offset_x: float = 0.0,
    offset_y: float = 0.0,
    offset_z: float = 0.0,
    port: int | None = None,
) -> CallToolResult:
    """Create a dovetail joint in the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx,
            "create_dovetail",
            {
                "tail_id": tail_id,
                "pin_id": pin_id,
                "width": width,
                "height": height,
                "depth": depth,
                "angle": angle,
                "num_tails": num_tails,
                "offset_x": offset_x,
                "offset_y": offset_y,
                "offset_z": offset_z,
            },
            _request_id(ctx),
            port=port,
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def create_finger_joint(
    ctx: Context,
    board1_id: str,
    board2_id: str,
    width: float = 1.0,
    height: float = 1.0,
    depth: float = 1.0,
    num_fingers: int = 5,
    offset_x: float = 0.0,
    offset_y: float = 0.0,
    offset_z: float = 0.0,
    port: int | None = None,
) -> CallToolResult:
    """Create a finger joint in the requested SketchUp listener."""
    try:
        result, target = await _send_ruby_tool_for_context(
            ctx,
            "create_finger_joint",
            {
                "board1_id": board1_id,
                "board2_id": board2_id,
                "width": width,
                "height": height,
                "depth": depth,
                "num_fingers": num_fingers,
                "offset_x": offset_x,
                "offset_y": offset_y,
                "offset_z": offset_z,
            },
            _request_id(ctx),
            port=port,
        )
        return _ruby_result(result, target)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)

@mcp.tool()
async def eval_ruby(
    ctx: Context,
    code: str,
    prevent_modal_hang: bool = False,
    port: int | None = None,
) -> CallToolResult:
    """Evaluate Ruby in the requested SketchUp listener."""
    try:
        arguments = {"code": code}
        if prevent_modal_hang:
            arguments["prevent_modal_hang"] = True
        result, target = await _send_ruby_tool_for_context(
            ctx, "eval_ruby", arguments, _request_id(ctx), port=port
        )
        response = {
            "success": True,
            "result": _result_text(result),
            "target": target,
        }
        if "ui_events" in result:
            response["ui_events"] = result["ui_events"]
        return _tool_result(response)
    except modal_guard.ModalGuardInterrupted as e:
        return _tool_error(e, port, ctx=ctx)
    except Exception as e:
        return _tool_error(e, port, ctx=ctx)


def main(argv: Optional[List[str]] = None):
    """Keep stdio as the default while exposing the Streamable HTTP CLI path."""
    import sys

    arguments = list(sys.argv[1:] if argv is None else argv)
    http_option_prefixes = (
        "--http-port",
        "--sketchup-port",
        "--allow-autostart",
        "--sketchup-executable",
        "--startup-timeout",
        "--request-timeout-ms",
        "--session-idle-timeout",
        "--host",
    )
    if any(argument == prefix or argument.startswith(f"{prefix}=") for argument in arguments for prefix in http_option_prefixes):
        from . import http_server

        return http_server.main(arguments)

    start_idle_watchdog()
    return mcp.run()

if __name__ == "__main__":
    main()
