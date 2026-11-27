"""Fixed operating-system and SQLite primitives for the sample Gleam verbs.
供示例 Gleam 动词使用的固定操作系统与 SQLite 原语。
"""

import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import sys
import time
from urllib.request import urlopen

from web_server import write_json_atomic

VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")
EXIT_INVALID = 10
EXIT_SERVICE = 14
EXIT_DATABASE = 15


def read_json(path):
    """Read one local JSON object without accepting a scalar or array.
    读取一个本地 JSON object，不接受标量或数组。
    """
    value = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise ValueError("JSON state must be an object")
    return value


def paths(root):
    """Return the fixed private layout below the configured sample root.
    返回配置示例根目录下的固定私有布局。
    """
    return {
        "current": root / "current",
        "releases": root / "releases",
        "runtime": root / "runtime",
        "state": root / "runtime" / "web.json",
    }


def configuration(root):
    current = paths(root)["current"]
    return read_json(current / "config.json")


def process_is_running(pid):
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def probe(root):
    """Require a real loopback HTTP health response from the running service.
    要求运行中的服务返回真实回环 HTTP 健康响应。
    """
    state = read_json(paths(root)["state"])
    if not process_is_running(state.get("pid")):
        raise OSError("sample process is not running")
    port = state["port"]
    if not isinstance(port, int) or not 0 < port <= 65535:
        raise ValueError("invalid bound port")
    with urlopen(f"http://127.0.0.1:{port}/healthy", timeout=1) as response:
        if response.status != 200:
            raise OSError("health status is not successful")
        body = json.loads(response.read(16384))
        if body.get("ok") is not True:
            raise OSError("health payload is not successful")


def stop(root):
    """Stop only the process recorded in the local sample runtime state.
    只停止本地示例运行状态中记录的进程。
    """
    state_path = paths(root)["state"]
    try:
        state = read_json(state_path)
    except (FileNotFoundError, ValueError, json.JSONDecodeError):
        return
    pid = state.get("pid")
    if process_is_running(pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        deadline = time.monotonic() + 5
        while process_is_running(pid) and time.monotonic() < deadline:
            time.sleep(0.05)
        if process_is_running(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            deadline = time.monotonic() + 2
            while process_is_running(pid) and time.monotonic() < deadline:
                time.sleep(0.05)
        if process_is_running(pid):
            raise OSError("sample process did not stop")
    try:
        state_path.unlink()
    except FileNotFoundError:
        pass


def start(root, server):
    """Start the actual configured HTTP server and wait for its health endpoint.
    启动实际配置的 HTTP 服务并等待其健康端点。
    """
    state_path = paths(root)["state"]
    try:
        probe(root)
        return
    except (FileNotFoundError, OSError, ValueError, json.JSONDecodeError):
        pass
    stop(root)
    settings = configuration(root)
    log_path = paths(root)["runtime"] / "web.log"
    log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with log_path.open("ab") as log:
        process = subprocess.Popen(
            [
                sys.executable,
                str(server),
                "--config",
                str(paths(root)["current"] / "config.json"),
                "--state",
                str(state_path),
            ],
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            close_fds=True,
        )
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise OSError("sample server exited during startup")
        try:
            probe(root)
            return
        except (FileNotFoundError, OSError, ValueError, json.JSONDecodeError):
            time.sleep(0.05)
    stop(root)
    raise OSError("sample server did not become healthy")


def deploy(root, server, version, port, message):
    """Render an immutable release, switch current atomically and restart the service.
    渲染不可变版本、原子切换 current 并重启服务。
    """
    if VERSION.fullmatch(version) is None or not 0 <= port <= 65535:
        raise ValueError("invalid release or port")
    if len(message.encode("utf-8")) > 4096:
        raise ValueError("message is too large")
    layout = paths(root)
    release = layout["releases"] / version
    release.mkdir(parents=True, exist_ok=True, mode=0o700)
    layout["runtime"].mkdir(parents=True, exist_ok=True, mode=0o700)
    settings = {"message": message, "port": port, "version": version}
    config_path = release / "config.json"
    if config_path.exists() and read_json(config_path) != settings:
        raise ValueError("release already exists with different configuration")
    write_json_atomic(config_path, settings)
    temporary = root / ".current-new"
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
    temporary.symlink_to(Path("releases") / version, target_is_directory=True)
    os.replace(temporary, layout["current"])
    stop(root)
    start(root, server)


def checkpoint(connection):
    """Complete a TRUNCATE checkpoint or reject an unstable SQLite state.
    完成 TRUNCATE checkpoint，否则拒绝不稳定的 SQLite 状态。
    """
    busy, wal_frames, checkpointed = connection.execute(
        "PRAGMA wal_checkpoint(TRUNCATE)"
    ).fetchone()
    if busy != 0 or wal_frames != 0 or checkpointed != 0:
        raise sqlite3.Error("SQLite checkpoint did not fully truncate")


def database_healthy(database):
    """Read the fixed data-service table through a read-only SQLite connection.
    通过只读 SQLite 连接读取固定数据服务表。
    """
    if not database.is_file() or database.is_symlink():
        raise ValueError("database source must be a regular non-link file")
    connection = sqlite3.connect(f"{database.as_uri()}?mode=ro", uri=True)
    try:
        connection.execute("SELECT value FROM items LIMIT 1").fetchone()
    finally:
        connection.close()


def database_write(database, intent_id, value):
    """Insert one item and its Intent marker in one transaction and print proof integers.
    在一个事务中插入一个条目及其 Intent 标记，并打印证明整数。
    """
    identifier = bytes.fromhex(intent_id)
    if len(identifier) != 16 or len(value.encode("utf-8")) > 4096:
        raise ValueError("invalid Intent identifier or value")
    if not database.is_file() or database.is_symlink():
        raise ValueError("database source must be a regular non-link file")
    connection = sqlite3.connect(database, timeout=5, isolation_level=None)
    try:
        connection.execute("PRAGMA busy_timeout = 5000")
        checkpoint(connection)
        before_data_version = connection.execute("PRAGMA data_version").fetchone()[0]
        before_size = database.stat().st_size
        connection.execute("BEGIN IMMEDIATE")
        try:
            connection.execute("INSERT INTO items(value) VALUES (?)", (value,))
            connection.execute(
                "INSERT OR REPLACE INTO _fouettes_write_attribution(intent_id) VALUES (?)",
                (identifier,),
            )
            connection.execute("COMMIT")
        except Exception:
            connection.execute("ROLLBACK")
            raise
        checkpoint(connection)
        after_data_version = connection.execute("PRAGMA data_version").fetchone()[0]
        after_size = database.stat().st_size
        print(
            before_size,
            0,
            before_data_version,
            after_size,
            0,
            after_data_version,
            sep="\n",
        )
    finally:
        connection.close()


def main():
    """Dispatch only fixed primitive commands; no SQL or shell input is accepted.
    只分发固定原语命令，不接受 SQL 或 shell 输入。
    """
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    try:
        if command == "web-deploy" and len(sys.argv) == 7:
            deploy(
                Path(sys.argv[2]),
                Path(sys.argv[3]),
                sys.argv[4],
                int(sys.argv[5]),
                sys.argv[6],
            )
        elif command == "web-stop" and len(sys.argv) == 3:
            stop(Path(sys.argv[2]))
        elif command == "web-start" and len(sys.argv) == 4:
            start(Path(sys.argv[2]), Path(sys.argv[3]))
        elif command == "web-healthy" and len(sys.argv) == 3:
            probe(Path(sys.argv[2]))
        elif command == "db-healthy" and len(sys.argv) == 3:
            database_healthy(Path(sys.argv[2]))
        elif command == "db-write" and len(sys.argv) == 5:
            database_write(Path(sys.argv[2]), sys.argv[3], sys.argv[4])
        else:
            return EXIT_INVALID
        return 0
    except (ValueError, UnicodeError):
        return EXIT_INVALID
    except (OSError, sqlite3.Error, json.JSONDecodeError, subprocess.SubprocessError):
        if command == "db-write":
            return EXIT_DATABASE
        return EXIT_SERVICE


if __name__ == "__main__":
    sys.exit(main())
