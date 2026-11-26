#!/usr/bin/env python3
"""Serve an existing static DocC archive on the host loopback interface."""

import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class DocumentationHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args, module, **kwargs):
        self.module = module
        super().__init__(*args, **kwargs)

    def do_GET(self):
        if self.path == "/":
            self.send_response(302)
            self.send_header("Location", f"/documentation/{self.module.lower()}/")
            self.end_headers()
        else:
            super().do_GET()

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--module", default="Criterion")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    if not args.module.isidentifier():
        parser.error("--module must be a module name")
    if not 0 <= args.port <= 65535:
        parser.error("port must be in 0...65535")
    archive = args.archive.resolve()
    if not (archive / "documentation" / args.module.lower() / "index.html").is_file():
        parser.error(f"missing static documentation for {args.module}: {archive}")
    handler = partial(DocumentationHandler, module=args.module, directory=str(archive))
    with ThreadingHTTPServer(("127.0.0.1", args.port), handler) as server:
        host, port = server.server_address
        print(f"Documentation: http://{host}:{port}/documentation/{args.module.lower()}/", flush=True)
        print("Press Ctrl-C to stop. Rebuild to update the documentation.", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
