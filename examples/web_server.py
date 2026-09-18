"""Small HTTP service used by the sample service verbs.
由示例服务动词使用的小型 HTTP 服务。
"""

import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import tempfile


def write_json_atomic(path, value):
    """Write one private JSON file without exposing partial contents.
    以私有权限原子写入一个 JSON 文件，不暴露部分内容。
    """
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, temporary = tempfile.mkstemp(prefix=".state-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(value, stream, sort_keys=True, separators=(",", ":"))
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class SampleHandler(BaseHTTPRequestHandler):
    """Serve only the read-only root and health resources.
    只提供只读的根资源与健康资源。
    """

    server_version = "FouettesSample/1.0"

    def do_GET(self):
        if self.path not in ("/", "/healthy"):
            self.send_error(404)
            return
        body = json.dumps(
            {
                "message": self.server.sample_message,
                "ok": True,
                "version": self.server.sample_version,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, _format, *_args):
        return


def main():
    """Run the configured loopback HTTP listener and publish its bound state.
    运行配置的回环 HTTP 监听器并发布实际绑定状态。
    """
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--state", required=True, type=Path)
    arguments = parser.parse_args()
    configuration = json.loads(arguments.config.read_text(encoding="utf-8"))
    server = HTTPServer(
        ("127.0.0.1", configuration["port"]),
        SampleHandler,
    )
    server.sample_version = configuration["version"]
    server.sample_message = configuration["message"]
    write_json_atomic(
        arguments.state,
        {
            "pid": os.getpid(),
            "port": server.server_address[1],
            "version": configuration["version"],
        },
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
