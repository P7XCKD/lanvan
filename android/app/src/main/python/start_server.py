import sys
import os
import re
import uvicorn
import asyncio
from datetime import datetime
from app.core.logger import logger

# Inject paths so python can resolve local imports properly inside Android environment
sys.path.append(os.path.dirname(__file__))

def sanitize_log_message(message: str) -> str:
    """
    Sanitizes log messages at write-time to prevent sensitive file names,
    file paths, request URLs, and raw user clipboard content from appearing in app logs.
    """
    if not message:
        return message

    sanitized = message

    # 1. Sanitize raw clipboard content & payloads
    sanitized = re.sub(r'(?i)(clipboard[\s_\-:=]+)[^\r\n]+', r'\1[Clipboard Data]', sanitized)
    sanitized = re.sub(r'(?i)(clipboard_data["\']?\s*:\s*["\']?)[^"\'\r\n]+', r'\1[Clipboard Data]', sanitized)
    sanitized = re.sub(r'(?i)("clipboard"\s*:\s*"?[^",\}\r\n]+)', r'"clipboard": "[Clipboard Data]"', sanitized)

    # 2. Sanitize file names & explicit file paths
    sanitized = re.sub(r'(?i)((?:filename|file_name|path|full_path|filepath|target_dir|parent_path)[\s=:]+)([^\s;,\r\n]+)', r'\1[Sanitized File]', sanitized)
    sanitized = re.sub(r'(?i)(data/(?:uploads|clipboard|temp_chunks)/)([^\s;,\r\n]+)', r'\1[Sanitized File]', sanitized)
    sanitized = re.sub(r'(?i)([a-zA-Z]:\\(?:[^\\[\r\n]+\\)+)([^\s;,\r\n]+)', r'\1[Sanitized Path]', sanitized)
    sanitized = re.sub(r'(?i)(/(?:sdcard|storage|data/data|data/user)/[^\s;,\r\n]+)', r'[Sanitized Android Path]', sanitized)

    # 3. Sanitize raw HTTP access log lines if any leak through
    sanitized = re.sub(r'(?i)("?(?:GET|POST|PUT|DELETE|HEAD|OPTIONS)\s+)(/download/[^\s?"]+|/download-folder/[^\s?"]+)([^\r\n]*)', r'\1/download/[Sanitized File]\3', sanitized)

    return sanitized

import threading
import time

class LogWriter:
    """
    High-performance buffered log writer for Android.
    Buffers normal log lines to reduce flash I/O lockups and wear.
    Flushes automatically on high-severity logs (WARN/ERROR/CRITICAL),
    when buffer exceeds size threshold, on a 2-second timer, or on shutdown.
    """
    def __init__(self, filepath, terminal):
        self.file = open(filepath, 'a', encoding='utf-8')
        self.terminal = terminal
        self._lock = threading.Lock()
        self._buffer = []
        self._buffer_size = 0
        self._max_buffer_bytes = 8192  # 8KB buffer threshold
        self._last_flush = time.time()
        self._stop_flush_thread = False
        
        # Periodic background flusher (every 2 seconds)
        self._flusher = threading.Thread(target=self._periodic_flush_worker, daemon=True, name="LogWriter-Flusher")
        self._flusher.start()

    def _periodic_flush_worker(self):
        while not self._stop_flush_thread:
            time.sleep(2.0)
            self.flush()

    def write(self, message):
        if not message:
            return
        sanitized_msg = sanitize_log_message(message)
        if self.terminal:
            try:
                self.terminal.write(sanitized_msg)
            except Exception:
                pass

        # Check for high severity requiring immediate synchronous flush
        is_high_severity = any(tag in sanitized_msg for tag in ["[ERROR]", "[CRITICAL]", "[WARN]", "Traceback", "Exception", "Error:"])

        with self._lock:
            self._buffer.append(sanitized_msg)
            self._buffer_size += len(sanitized_msg)
            should_flush = is_high_severity or (self._buffer_size >= self._max_buffer_bytes) or (time.time() - self._last_flush >= 2.0)

        if should_flush:
            self.flush()

    def flush(self):
        with self._lock:
            if not self._buffer:
                if self.terminal:
                    try:
                        self.terminal.flush()
                    except Exception:
                        pass
                return
            to_write = "".join(self._buffer)
            self._buffer.clear()
            self._buffer_size = 0
            self._last_flush = time.time()

        try:
            self.file.write(to_write)
            self.file.flush()
        except Exception:
            pass

        if self.terminal:
            try:
                self.terminal.flush()
            except Exception:
                pass

    def close(self):
        self._stop_flush_thread = True
        self.flush()
        try:
            self.file.close()
        except Exception:
            pass

    def isatty(self):
        return False

def run_fastapi_server(port="5000", use_https="false", files_dir=None, is_debug=False, block_dangerous=None, lan_ip=None):
    """
    Launches uvicorn server in Android JVM thread.
    - is_debug=False by default: APK runs in Production mode automatically.
    """
    if is_debug:
        os.environ['LANVAN_ENV'] = 'development'
        os.environ['PRODUCTION'] = 'false'
    else:
        os.environ['LANVAN_ENV'] = 'production'
        os.environ['PRODUCTION'] = 'true'

    if block_dangerous is not None:
        os.environ['BLOCK_DANGEROUS'] = 'true' if str(block_dangerous).lower() == 'true' else 'false'
    elif 'BLOCK_DANGEROUS' not in os.environ:
        os.environ['BLOCK_DANGEROUS'] = 'true' if str(use_https).lower() == 'true' else 'false'

    if files_dir:
        log_path = os.path.join(files_dir, "lanvan_app.log")
        try:
            if os.path.isfile(log_path) and os.path.getsize(log_path) > 5 * 1024 * 1024:
                old_log = log_path + ".old"
                if os.path.exists(old_log):
                    os.remove(old_log)
                os.replace(log_path, old_log)
        except Exception:
            pass
        
        # Redirect stdout and stderr to the single persistent log file if not already wrapped
        if not isinstance(sys.stdout, LogWriter):
            orig_stdout = getattr(sys, '__stdout__', sys.stdout) or sys.stdout
            orig_stderr = getattr(sys, '__stderr__', sys.stderr) or sys.stderr
            sys.stdout = LogWriter(log_path, orig_stdout)
            sys.stderr = LogWriter(log_path, orig_stderr)
        
        # Change working directory so relative resource directories (like app/static) resolve
        os.chdir(files_dir)
        sys.path.insert(0, files_dir)
        
        # Print a clear separator for this execution session
        timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        mode_label = "Development (python run.py / run.py https)" if is_debug else "Production (python run.py prod)"
        print(f"\n==========================================")
        print(f" SERVER STARTUP AT {timestamp}")
        print(f" Mode: {mode_label}")
        print(f" Working Directory: {os.getcwd()}")
        print(f"==========================================\n")

        
        # Clean up stale .tmp files and orphaned chunks while preserving recent resumable uploads
        try:
            import json as _json
            protected_tmps = set()
            protected_prefixes = set()
            temp_chunks_dir = os.path.join(files_dir, "data/temp_chunks")
            now_ts = time.time()
            if os.path.isdir(temp_chunks_dir):
                for mf in os.listdir(temp_chunks_dir):
                    if mf.endswith(".manifest.json"):
                        mfp = os.path.join(temp_chunks_dir, mf)
                        try:
                            with open(mfp, "r", encoding="utf-8") as mfh:
                                mdata = _json.load(mfh)
                            if now_ts - float(mdata.get("updated_at", 0)) < 86400:
                                if mdata.get("temp_path"):
                                    protected_tmps.add(os.path.abspath(mdata["temp_path"]))
                                protected_prefixes.add(mf[:-len(".manifest.json")])
                            else:
                                os.remove(mfp)
                        except Exception:
                            pass

            cleanup_count = 0
            cleanup_bytes = 0
            uploads_dir = os.path.join(files_dir, "data/uploads")
            if os.path.isdir(uploads_dir):
                for root, _, files in os.walk(uploads_dir):
                    for f in files:
                        if f.endswith(".tmp"):
                            fp = os.path.join(root, f)
                            if os.path.abspath(fp) not in protected_tmps:
                                cleanup_bytes += os.path.getsize(fp)
                                os.remove(fp)
                                cleanup_count += 1

            if os.path.isdir(temp_chunks_dir):
                for f in os.listdir(temp_chunks_dir):
                    fp = os.path.join(temp_chunks_dir, f)
                    if os.path.isfile(fp) and ".part" in f:
                        prefix = f.rsplit(".part", 1)[0]
                        if prefix not in protected_prefixes:
                            cleanup_bytes += os.path.getsize(fp)
                            os.remove(fp)
                            cleanup_count += 1

            if cleanup_count > 0:
                print(f"[CLEAN] Removed {cleanup_count} stale temp files ({cleanup_bytes / (1024*1024):.1f} MB)")
        except Exception as e:
            print(f"[WARN] Temp cleanup error: {e}")
        
    global _active_server
    
    # Import app module for Uvicorn runner
    try:
        import app.main
        app_instance = app.main.app
    except Exception as e:
        import traceback
        traceback.print_exc()
        raise e
    
    os.environ['PORT'] = str(port)
    os.environ['USE_HTTPS'] = str(use_https).lower()

    from app.core.network_state import ServerNetworkState

    # Probe the target port before touching any global state.
    # If port is already occupied (by our own running instance or another process),
    # skip startup entirely — do NOT modify ServerNetworkState, which would corrupt
    # the running server's status and trigger false "Server is Offline" overlays.
    import socket as _socket
    with _socket.socket(_socket.AF_INET, _socket.SOCK_STREAM) as _probe:
        _probe.setsockopt(_socket.SOL_SOCKET, _socket.SO_REUSEADDR, 1)
        if _probe.connect_ex(('127.0.0.1', int(port))) == 0:
            logger.info("SYSTEM", "Port already in use — server already running, skipping restart",
                        details={"Port": port})
            return

    current_status = ServerNetworkState.get_status()
    if current_status == "RUNNING" and _active_server is not None:
        logger.info("SYSTEM", "Server is already running, skipping duplicate initialization", details={"Status": current_status})
        return

    this_gen = ServerNetworkState.increment_generation()
    if lan_ip and str(lan_ip).strip() and str(lan_ip).strip() != "127.0.0.1":
        ServerNetworkState.set_pinned_lan_ip(str(lan_ip).strip())
    
    uvicorn_kwargs = {
        "app": app_instance,
        "host": "0.0.0.0",
        "port": int(port),
        "log_level": "warning" if not is_debug else "info",
        "access_log": False if not is_debug else True,
        "timeout_keep_alive": 5,
        "timeout_graceful_shutdown": 15
    }
    
    if str(use_https).lower() == "true":
        ssl_key = os.path.join(files_dir, "certs", "key.pem") if files_dir else "certs/key.pem"
        ssl_cert = os.path.join(files_dir, "certs", "cert.pem") if files_dir else "certs/cert.pem"
        if os.path.exists(ssl_key) and os.path.exists(ssl_cert):
            uvicorn_kwargs["ssl_keyfile"] = ssl_key
            uvicorn_kwargs["ssl_certfile"] = ssl_cert
            logger.info("LOCK", "SSL certificates configured on Android")
        else:
            logger.warn("LOCK", "HTTPS requested but SSL certificates missing")
            
    # Track whether this invocation successfully owned the server lifecycle
    _owned_lifecycle = False
    try:
        config = uvicorn.Config(**uvicorn_kwargs)
        _active_server = uvicorn.Server(config)
        # Mark RUNNING only after we have created the server object and are
        # about to block inside run(). This is the point of no return.
        ServerNetworkState.set_status("RUNNING")
        _owned_lifecycle = True
        _active_server.run()
    except SystemExit as e:
        logger.info("SYSTEM", "Server thread received SystemExit")
        raise e
    except Exception as e:
        import traceback
        traceback.print_exc()
        raise e
    finally:
        # Only update global state when we actually owned the lifecycle.
        # Guard against older shutdown loops overwriting a newer generation's RUNNING state.
        if _owned_lifecycle:
            current_gen = ServerNetworkState.get_generation()
            if current_gen == this_gen:
                ServerNetworkState.set_status("STOPPED")
        _active_server = None

_active_server = None

def get_active_server():
    global _active_server
    return _active_server

def force_stop_uvicorn_server():
    global _active_server
    from app.core.network_state import ServerNetworkState
    ServerNetworkState.set_status("STOPPING")
    if _active_server is not None:
        logger.info("SYSTEM", "Force-stopping Uvicorn server")
        _active_server.should_exit = True

def get_qr_matrix(data: str):
    """Generates and returns a 2D boolean matrix representing the QR Code."""
    import qrcode
    # Set ERROR_CORRECT_H to match backend error correction configuration
    qr = qrcode.QRCode(version=1, error_correction=qrcode.ERROR_CORRECT_H, box_size=1, border=1)
    qr.add_data(data)
    qr.make(fit=True)
    return qr.get_matrix()
