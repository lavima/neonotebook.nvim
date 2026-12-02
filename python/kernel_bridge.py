"""Bridge between neonotebook.nvim and a Jupyter kernel.

Started by lua/neonotebook/kernel.lua. Talks JSON, one message per line:

  stdin   {"type": "execute", "id": 1, "code": "..."}
          {"type": "interrupt"} | {"type": "restart"} | {"type": "shutdown"}

  stdout  {"type": "ready"} | {"type": "restarted"}
          {"type": "fatal", "message": "..."}
          {"type": "output", "id": 1, "output": {<nbformat output>}}
          {"type": "clear", "id": 1, "wait": false}
          {"type": "done", "id": 1, "status": "ok" | "error" | "aborted" | "dead",
           "execution_count": 3}

Executions run one at a time, in the order they arrive. The kernel is shut
down when stdin is closed or the bridge is terminated.
"""

import argparse
import collections
import json
import os
import queue
import signal
import sys
import threading
import time

# Keep stdout for the protocol: anything else printing to it (libraries, the
# kernel process, which inherits our file descriptors) goes to stderr instead.
_protocol = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8")
os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
sys.stdout = sys.stderr
_protocol_lock = threading.Lock()


def emit(msg):
    with _protocol_lock:
        _protocol.write(json.dumps(msg) + "\n")
        _protocol.flush()


try:
    from jupyter_client.manager import KernelManager
except ImportError as exc:
    emit({
        "type": "fatal",
        "message": "jupyter_client is not available for {} ({}); install it with "
                   "'{} -m pip install jupyter_client ipykernel'".format(sys.executable, exc, sys.executable),
    })
    sys.exit(1)

# Mime types nbformat stores as a list of lines (besides text/*).
SPLIT_MIMES = ("application/javascript", "image/svg+xml")


def split_lines(text):
    return text.splitlines(keepends=True)


def nb_data(data):
    result = {}
    for mime, value in data.items():
        if isinstance(value, str) and (mime.startswith("text/") or mime in SPLIT_MIMES):
            value = split_lines(value)
        result[mime] = value
    return result


def to_output(msg_type, content):
    """Convert an iopub message to an nbformat v4 output, or None."""
    if msg_type == "stream":
        return {"output_type": "stream", "name": content["name"], "text": split_lines(content["text"])}
    if msg_type in ("display_data", "execute_result"):
        output = {
            "output_type": msg_type,
            "data": nb_data(content.get("data", {})),
            "metadata": content.get("metadata", {}),
        }
        if msg_type == "execute_result":
            output["execution_count"] = content.get("execution_count")
        return output
    if msg_type == "error":
        return {
            "output_type": "error",
            "ename": content.get("ename", ""),
            "evalue": content.get("evalue", ""),
            "traceback": content.get("traceback", []),
        }
    return None


class Bridge:
    def __init__(self, kernel_name, cwd):
        self.inbox = queue.Queue()
        self.pending = collections.deque()  # commands deferred while executing
        self.closed = False
        self.km = KernelManager(kernel_name=kernel_name)
        self.km.start_kernel(cwd=cwd or None)
        self.kc = self.km.client()
        self.kc.start_channels()
        self.kc.wait_for_ready(timeout=60)

    def next_command(self):
        if self.pending:
            return self.pending.popleft()
        return self.inbox.get()

    def run(self):
        while True:
            cmd = self.next_command()
            kind = cmd.get("type")
            if kind == "execute":
                self.execute(cmd)
            elif kind == "interrupt":
                self.km.interrupt_kernel()
            elif kind == "restart":
                self.km.restart_kernel(now=True)
                self.kc.wait_for_ready(timeout=60)
                emit({"type": "restarted"})
            elif kind == "shutdown":
                return

    def execute(self, cmd):
        rid = cmd.get("id")
        msg_id = self.kc.execute(cmd.get("code", ""), allow_stdin=False, store_history=True)
        count = None
        last_check = time.monotonic()
        while True:
            # Commands that arrive while the cell runs.
            while True:
                try:
                    other = self.inbox.get_nowait()
                except queue.Empty:
                    break
                if other.get("type") == "interrupt":
                    self.km.interrupt_kernel()
                elif other.get("type") in ("restart", "shutdown"):
                    self.pending.append(other)
                    emit({"type": "done", "id": rid, "status": "aborted", "execution_count": count})
                    return
                else:
                    self.pending.append(other)

            try:
                msg = self.kc.get_iopub_msg(timeout=0.05)
            except queue.Empty:
                if time.monotonic() - last_check > 1:
                    last_check = time.monotonic()
                    if not self.km.is_alive():
                        emit({"type": "done", "id": rid, "status": "dead", "execution_count": count})
                        return
                continue
            if msg.get("parent_header", {}).get("msg_id") != msg_id:
                continue
            msg_type, content = msg["msg_type"], msg["content"]
            if msg_type == "status":
                if content.get("execution_state") == "idle":
                    break
            elif msg_type == "execute_input":
                count = content.get("execution_count", count)
            elif msg_type == "clear_output":
                emit({"type": "clear", "id": rid, "wait": bool(content.get("wait"))})
            else:
                output = to_output(msg_type, content)
                if output is not None:
                    emit({"type": "output", "id": rid, "output": output})

        status = "ok"
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                reply = self.kc.get_shell_msg(timeout=0.1)
            except queue.Empty:
                continue
            if reply.get("parent_header", {}).get("msg_id") == msg_id:
                status = reply["content"].get("status", "ok")
                count = reply["content"].get("execution_count", count)
                break
        emit({"type": "done", "id": rid, "status": status, "execution_count": count})

    def shutdown(self):
        if self.closed:
            return
        self.closed = True
        try:
            self.kc.stop_channels()
        finally:
            self.km.shutdown_kernel(now=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--kernel", default="python3")
    parser.add_argument("--cwd", default=None)
    args = parser.parse_args()

    try:
        bridge = Bridge(args.kernel, args.cwd)
    except Exception as exc:  # noqa: BLE001 - reported to the editor
        emit({"type": "fatal", "message": "could not start kernel '{}': {}".format(args.kernel, exc)})
        sys.exit(1)

    def read_stdin():
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                bridge.inbox.put(json.loads(line))
            except ValueError:
                print("neonotebook: invalid message: " + line, file=sys.stderr)
        bridge.inbox.put({"type": "shutdown"})

    def terminate(*_):
        raise SystemExit(0)

    for name in ("SIGTERM", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), terminate)

    threading.Thread(target=read_stdin, daemon=True).start()
    emit({"type": "ready"})
    try:
        bridge.run()
    finally:
        bridge.shutdown()


if __name__ == "__main__":
    main()
