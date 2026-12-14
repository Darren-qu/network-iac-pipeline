#!/usr/bin/env python3
"""A fake Arista EOS switch over SSH, for the offline end-to-end test (tests/check_eos_e2e.sh).

It speaks just enough EOS for Ansible's own arista.eos network_cli plugin and the playbooks in this repo:
privileged exec, configuration sessions, 'commit timer' with a pending commit that 'configure session <name> commit'
keeps and 'configure session <name> abort' rolls back, 'copy running-config startup-config', 'show running-config
diffs'. State (running, saved, the pending commit, every command received) is kept in a JSON file, so the test
can set it up and check it. The commit timer never runs out by itself here; on a real switch it does (proven on
vEOS, see docs/test-report.md).

Test hooks, all in the state file or the addresses used:
  - 192.0.2.250 is rejected as a real switch rejects an invalid line ('% Invalid input').
  - 192.0.2.99 is accepted but never applied, so the convergence check after the push fails.
  - "save_fails": true makes the save report success without saving.

    python3 tests/fake_eos.py <port> <state.json> <host key file> [address]
"""
import json
import socket
import sys
import threading
from pathlib import Path

import paramiko

PORT, STATE, KEY = int(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
ADDR = sys.argv[4] if len(sys.argv) > 4 else "127.0.0.1"
NAME = "Leaf01"
REJECTED, IGNORED = "192.0.2.250", "192.0.2.99"
lock = threading.Lock()


def load():
    return json.loads(STATE.read_text())


def save(state):
    STATE.write_text(json.dumps(state, indent=1))


def config(lines):
    head = ["! Command: show running-config", "! device: %s (vEOS-lab, EOS-4.33.1F)" % NAME, "!",
            "no aaa root", "!", "username admin privilege 15 role network-admin secret sha512 $6$FAKE$fakefakefake",
            "!", "hostname " + NAME, "!"]
    tail = ["!", "interface Management1", "   ip address 192.0.2.11/24", "!", "end"]
    return "\r\n".join(head + lines + tail)


def invalid():
    return "\r\n% Invalid input"


def apply(running, lines):
    """The lines of a session applied to a running config (owned lines only: ntp server)."""
    running = list(running)
    for line in lines:
        if line.startswith("no "):
            if line[3:] in running:
                running.remove(line[3:])
        elif IGNORED not in line:
            words = line.split()
            # The same server again (other options) replaces the old line, as on EOS.
            running = [l for l in running if l.split()[:len(words) - 1] != words[:-1] or l.split()[-1] != words[-1]]
            if line not in running:
                running.append(line)
    return running


def session_line(state, name, cmd):
    """One line inside 'configure session <name>'. Returns (output, still in the session)."""
    if cmd.startswith("commit timer "):
        state["pending"] = {"session": name, "point": list(state["running"])}
        state["running"] = apply(state["running"], state["sessions"].pop(name, []))
        return "", False
    if cmd == "abort":
        state["sessions"].pop(name, None)
        return "", False
    if cmd in ("end", "exit"):
        return "", False
    line = cmd[3:] if cmd.startswith("no ") else cmd
    if not line.startswith("ntp server ") or REJECTED in line:
        return invalid(), True
    state["sessions"].setdefault(name, []).append(cmd)
    return "", True


def exec_line(state, cmd):
    """One line in privileged exec. Returns (output, session name or None)."""
    if cmd in ("terminal length 0", "terminal width 512", "enable"):
        return ("\r\nPagination disabled." if cmd == "terminal length 0" else ""), None
    if cmd == "show version | json":
        return "\r\n" + json.dumps({"modelName": "vEOS-lab", "version": "4.33.1F", "serialNumber": "FAKE"}), None
    if cmd == "show hostname | json":
        return "\r\n" + json.dumps({"hostname": NAME, "fqdn": NAME}), None
    if cmd == "bash timeout 5 cat /mnt/flash/boot-config":
        return "\r\nSWI=flash:/vEOS-lab.swi", None
    if cmd == "show configuration sessions":
        return "\r\nMaximum number of completed sessions: 1\r\nMaximum number of pending sessions: 5", None
    if cmd == "show running-config":
        return "\r\n" + config(state["running"]), None
    if cmd == "show running-config diffs":
        gone = [l for l in state["saved"] if l not in state["running"]]
        new = [l for l in state["running"] if l not in state["saved"]]
        if not gone and not new:
            return "", None
        return "\r\n--- flash:/startup-config\r\n+++ system:/running-config\r\n" + "\r\n".join(
            ["-" + l for l in gone] + ["+" + l for l in new]), None
    if cmd == "copy running-config startup-config":
        if not state.get("save_fails"):
            state["saved"] = list(state["running"])
        return "\r\nCopy completed successfully.", None
    words = cmd.split()
    if words[:2] == ["configure", "session"] and len(words) == 3:
        return "", words[2]
    if words[:2] == ["configure", "session"] and len(words) == 4 and words[3] in ("commit", "abort"):
        name, action = words[2], words[3]
        pending = state.get("pending")
        if pending and pending["session"] == name:
            if action == "abort":  # a pending commit is rolled back
                state["running"] = pending["point"]
            state["pending"] = None
        elif name in state["sessions"]:
            lines = state["sessions"].pop(name)
            if action == "commit":
                state["running"] = apply(state["running"], lines)
        elif action == "commit":
            return "\r\n% Session %s does not exist" % name, None
        return "", None
    return invalid(), None


class Server(paramiko.ServerInterface):
    def check_auth_password(self, username, password):
        return paramiko.AUTH_SUCCESSFUL if password == "fake" else paramiko.AUTH_FAILED

    def get_allowed_auths(self, username):
        return "password"

    def check_channel_request(self, kind, chanid):
        return paramiko.OPEN_SUCCEEDED

    def check_channel_pty_request(self, *args):
        return True

    def check_channel_shell_request(self, channel):
        return True


def readline(chan):
    buf = b""
    while True:
        c = chan.recv(1)
        if not c:
            return None
        if c in (b"\r", b"\n"):
            if buf or c == b"\r":
                return buf.decode()
            continue
        chan.send(c)  # echo
        buf += c


def prompt(session):
    return "%s(config-s-%s)#" % (NAME, session[:6]) if session else NAME + "#"


def serve(conn):
    t = paramiko.Transport(conn)
    t.add_server_key(paramiko.ECDSAKey(filename=KEY))
    try:
        t.start_server(server=Server())
    except (paramiko.SSHException, EOFError):  # the host-key check hangs up before logging in
        return
    chan = t.accept(30)
    if chan is None:
        return
    session = None
    chan.send("\r\nLast login: never\r\n" + prompt(None))
    while True:
        cmd = readline(chan)
        if cmd is None:
            break
        cmd = cmd.strip()
        with lock:
            state = load()
            state["log"].append(cmd)
            if cmd == "":
                out = ""
            elif session is None and cmd in ("exit", "logout", "quit", "disable"):
                save(state)
                break
            elif session is None:
                out, session = exec_line(state, cmd)
            elif cmd.split()[:2] == ["configure", "session"] and cmd.split()[-1] in ("commit", "abort"):
                # EOS runs 'configure session <name> abort|commit' from inside a session too (the rescue does this)
                out, _ = exec_line(state, cmd)
                session = None
            else:
                out, stay = session_line(state, session, cmd)
                session = session if stay else None
            save(state)
        chan.send(out + "\r\n" + prompt(session))
    try:
        chan.close()
        t.close()
    except EOFError:
        pass


sock = socket.socket()
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind((ADDR, PORT))
sock.listen(5)
while True:
    c, _ = sock.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
