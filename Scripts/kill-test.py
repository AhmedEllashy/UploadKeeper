#!/usr/bin/env python3
"""Kills the demo app in the middle of real uploads and checks that they finish.

    python3 Scripts/kill-test.py [--only TEXT] [--repeat N] [simulator UDID ...]
    python3 Scripts/kill-test.py --iphone UDID --team TEAMID [--speed]

Uses the booted simulator by default. Give several booted ones to share the scenarios between them. The
demo app is reinstalled before each scenario. Uses ports 8099 and up, one per simulator.

On an iPhone, the demo is signed with your developer team and uploads over Wi-Fi, so the phone and this
computer must be on the same network. Keep the phone unlocked. --speed compares uploading in the open app
with uploading in the background, instead of running the scenarios.
"""
import argparse
import atexit
import glob
import hashlib
import json
import os
import queue
import signal
import socket
import subprocess
import shutil
import statistics
import sys
import tempfile
import threading
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = "com.example.UploadKeeperDemo"
BUILD = os.path.join(ROOT, "DerivedData")


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout.strip()


class Phone:
    """One simulator with its own test server."""

    timeout, server_flags = 25, []

    def __init__(self, device, port):
        self.device, self.port, self.server, self.notes, self.pid = device, port, None, [], None
        self.container = None

    def simctl(self, command, *arguments):
        return run("xcrun", "simctl", command, self.device, *arguments)

    def start_server(self, **options):
        """The first upload pauses at 5 MB until `release`, so nothing here depends on timing."""
        options = {"mbps": 40, "hold_at_mb": 5, **options}
        flags = [part for name, value in options.items() for part in (f"--{name.replace('_', '-')}", str(value))]
        self.server = subprocess.Popen(
            [sys.executable, f"{ROOT}/Scripts/server.py", "--port", str(self.port), *self.server_flags, *flags],
            stdout=subprocess.PIPE, text=True)
        atexit.register(self.server.kill)  # Harmless if it has already stopped.
        assert "Listening" in self.server.stdout.readline(), f"no server: is port {self.port} in use?"

    def stop_server(self):
        if self.server and self.server.poll() is None:
            self.server.kill()
            self.server.wait()

    def requests(self):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/log", timeout=5) as reply:
            return json.load(reply)

    def release(self):
        urllib.request.urlopen(f"http://127.0.0.1:{self.port}/release", timeout=5).close()

    def launch(self, *arguments):
        self.pid = int(self.simctl("launch", APP, "-server", f"127.0.0.1:{self.port}", *arguments).split(":")[1])

    def prepare(self):
        subprocess.run(["xcrun", "simctl", "uninstall", self.device, APP], capture_output=True)
        self.simctl("install", f"{BUILD}/Build/Products/Debug-iphonesimulator/Demo.app")

    def open_settings(self):
        self.simctl("launch", "com.apple.Preferences")

    def queue_file(self, pattern):
        self.container = self.container or self.simctl("get_app_container", APP, "data")
        found = glob.glob(f"{self.container}/Library/Application Support/UploadKeeper/*/{pattern}")
        return found[0] if found else None

    def record(self):
        with open(self.queue_file("records/*.json")) as file:
            return json.load(file)

    def wait(self, what, condition):
        deadline = time.time() + self.timeout
        while time.time() < deadline:
            if condition():
                return
            time.sleep(0.05)
        raise AssertionError(f"timed out waiting until {what}")

    def add_file(self, *arguments):
        """Returns the queued file's hash, once the server has part of it."""
        self.launch("-addFileMB", "20", *arguments)
        self.wait("the server has 5 MB", lambda: any(r["received"] >= 5_000_000 for r in self.requests()))
        with open(self.queue_file("payloads/*"), "rb") as file:
            body = file.read()
        if "-form" in arguments:
            body = body.split(b"\r\n\r\n", 2)[2].rsplit(b"\r\n--", 1)[0]
            assert len(body) == 20_000_000, "the form does not hold the whole file"
        return hashlib.sha256(body).hexdigest()

    def kill(self):
        os.kill(self.pid, signal.SIGKILL)

    def add_file_and_kill(self, *arguments):
        digest = self.add_file(*arguments)
        before = self.requests()[-1]
        assert before["status"] is None, "the upload did not pause"
        self.kill()
        self.notes.append(f"killed the app with {before['received'] / 1e6:.1f} of 20 MB received")
        return digest

    def check(self, digest, expected):
        self.wait("the queue says completed", lambda: self.record()["status"] == "completed")
        seen, final = self.requests(), self.record()
        self.notes.append(f"server saw {[(r['method'], r['status'], r['offset']) for r in seen]}")
        assert [r["status"] for r in seen] == expected, f"expected {expected}"
        assert seen[-1]["sha256"] == digest, "the server got different bytes"
        assert {r["key"] for r in seen} == {final["id"]}, "the idempotency key changed"
        assert self.queue_file("payloads/*") is None, "the queue's copy was not deleted"

    def state(self):
        try:
            keys = ("status", "session", "attempt", "isResumed", "failureCount", "lastFailure")
            record = self.record()
            requests = [{k: v for k, v in r.items() if k in ("method", "status", "offset", "received")}
                        for r in self.requests()]
            return f"queue: { {k: record.get(k) for k in keys} }\n     server: {requests}"
        except Exception as error:
            return f"no details: {error}"


class RealPhone(Phone):
    """An iPhone connected to this computer. Its app is kept between scenarios, with a new queue each time."""

    timeout, server_flags = 60, ["--lan"]

    def __init__(self, device, port, team):
        super().__init__(device, port)
        self.app, self.reset = f"{APP}.{team.lower()}", False
        self.copy = tempfile.mkdtemp()
        # Not the ".local" name: with the cable connected, that can lead over the cable instead of Wi-Fi.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(("192.0.2.1", 9))  # Sends nothing. It only finds this computer's address.
            self.host = probe.getsockname()[0]

    def devicectl(self, *command):
        with tempfile.NamedTemporaryFile(suffix=".json") as file:
            words = ["xcrun", "devicectl", "device", *command[:2], "--device", self.device,
                     "--quiet", "--json-output", file.name, *command[2:]]
            done = subprocess.run(words, capture_output=True, text=True)
            if done.returncode:
                raise RuntimeError(f"devicectl {' '.join(command[:2])}: {done.stderr.strip()[:600]}")
            return json.load(file)["result"]

    def prepare(self):
        self.port, self.reset = self.port + 1, True  # A new port, so leftovers cannot reach this scenario.

    def launch(self, *arguments):
        reset = ["-reset", "YES"] if self.reset else []
        self.reset = False
        result = self.devicectl("process", "launch", "--terminate-existing", self.app, "--",
                                "-server", f"{self.host}:{self.port}", "-keepAwake", "YES", *reset, *arguments)
        self.pid = result["process"]["processIdentifier"]

    def kill(self):
        self.devicectl("process", "terminate", "--pid", str(self.pid), "--kill")

    def open_settings(self):
        self.devicectl("process", "launch", "com.apple.Preferences")

    def queue_file(self, pattern):
        shutil.rmtree(self.copy, ignore_errors=True)
        self.devicectl("copy", "from", "--domain-type", "appDataContainer", "--domain-identifier", self.app,
                       "--source", "Library/Application Support/UploadKeeper", "--destination", self.copy)
        found = glob.glob(f"{self.copy}/**/{pattern}", recursive=True)
        return found[0] if found else None

    def connect(self):
        """Waits until the app reaches this computer. The first time, iOS asks for permission."""
        self.start_server()
        deadline, told = time.time() + 150, None
        steps = {"reason: Locked": "Unlock the iPhone and keep its screen on.",
                 "reason: Security": "Trust the developer on the iPhone: Settings > General > "
                                     "VPN & Device Management."}
        while True:
            try:
                self.launch("-reset", "YES")
                break
            except RuntimeError as error:
                step = next((text for reason, text in steps.items() if reason in str(error)), None)
                if not step:
                    raise
                if time.time() > deadline:
                    sys.exit(f"Gave up waiting. {step}")
                if step != told:
                    print(step, flush=True)
                told = step
                time.sleep(3)
        print(f"Waiting for the iPhone to reach {self.host}. If it asks about the local network, tap Allow.",
              flush=True)
        deadline = time.time() + 120
        while time.time() < deadline:
            with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/visitors", timeout=5) as reply:
                visitors = json.load(reply)
                if visitors:
                    print(f"The iPhone connected from {', '.join(visitors)}", flush=True)
                    self.stop_server()
                    return
            time.sleep(0.5)
        self.stop_server()
        sys.exit("The iPhone could not reach this computer. Check that both are on the same Wi-Fi.")

    def measure_speed(self, rounds=5, megabytes=20):
        """Alternates between the two ways, so a change in the Wi-Fi affects both."""
        results = {"in the open app": [], "in the background": []}
        for _ in range(rounds):
            for name, fast in (("in the open app", "YES"), ("in the background", "NO")):
                self.prepare()
                self.start_server(mbps=0, hold_at_mb=0)
                self.launch("-timed", "YES", "-fast", fast, "-addFileMB", str(megabytes))
                self.wait("the file arrived", lambda: any(r["status"] == 201 for r in self.requests()))
                results[name].append(self.requests()[-1])
                self.stop_server()
        for name, requests in results.items():
            totals = [r["waited"] + r["seconds"] for r in requests]
            print(f"{name}: median {statistics.median(totals):.1f} s for {megabytes} MB\n"
                  f"     waited before starting: {[r['waited'] for r in requests]}\n"
                  f"     then took:              {[r['seconds'] for r in requests]}")


def relaunch_during_upload(phone):
    phone.start_server()
    digest = phone.add_file_and_kill()
    phone.launch()
    phone.release()
    phone.check(digest, [201])


def upload_finishes_while_app_is_dead(phone):
    phone.start_server()
    digest = phone.add_file_and_kill()
    phone.release()
    phone.wait("the server has the whole file", lambda: phone.requests()[-1]["status"] == 201)
    time.sleep(2)
    phone.notes.append(f"saved status before relaunch: {phone.record()['status']}")
    phone.launch()
    phone.check(digest, [201])


def server_error_while_app_is_dead(phone):
    phone.start_server(fail_first=1)
    digest = phone.add_file_and_kill()
    phone.release()
    phone.wait("the server has refused the file", lambda: phone.requests()[0]["status"] == 503)
    phone.launch()
    phone.check(digest, [503, 201])


def server_dies_too(phone):
    phone.start_server()
    digest = phone.add_file_and_kill()
    phone.stop_server()
    phone.start_server(hold_at_mb=0)
    phone.launch()
    phone.check(digest, [201])


def form_upload(phone):
    phone.start_server()
    digest = phone.add_file_and_kill("-form", "YES")
    phone.release()
    phone.launch()
    phone.check(digest, [201])
    assert phone.requests()[0]["fields"] == {"album": "عائلتي"}, "the form's text field changed"


def connection_drops_while_app_is_dead(phone):
    phone.start_server(resumable=1, drop_at_mb=12)
    digest = phone.add_file_and_kill()
    phone.release()
    phone.check(digest, ["dropped", 201])
    assert phone.requests()[1]["offset"] >= 12_000_000, "the upload started from zero"


def leave_app(phone, resumable):
    """Uploads inside the open app, goes to another app, then kills the demo."""
    phone.start_server(resumable=resumable)
    digest = phone.add_file("-fast", "YES")
    assert phone.record()["session"] == "foreground"
    phone.open_settings()
    phone.wait("the server sees the new attempt", lambda: len(phone.requests()) == 2)
    assert phone.record()["session"] == "background"
    phone.kill()
    phone.release()
    phone.check(digest, ["dropped", 201])
    return phone.requests()[1]["offset"]


def leave_app_and_continue(phone):
    assert leave_app(phone, resumable=1) > 3_000_000, "the upload started from zero"


def leave_app_and_start_over(phone):
    assert leave_app(phone, resumable=0) == 0


def crash_during_fast_upload(phone):
    phone.start_server()
    digest = phone.add_file_and_kill("-fast", "YES")
    phone.release()
    phone.wait("the server lost the connection", lambda: phone.requests()[0]["status"] == "dropped")
    phone.launch("-fast", "YES")
    phone.check(digest, ["dropped", 201])


SCENARIOS = [leave_app_and_start_over, leave_app_and_continue, crash_during_fast_upload,
             server_error_while_app_is_dead, upload_finishes_while_app_is_dead, relaunch_during_upload,
             server_dies_too, form_upload, connection_drops_while_app_is_dead]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("devices", nargs="*", default=["booted"])
    parser.add_argument("--only", default="", help="run scenarios whose name contains this")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--iphone", metavar="UDID", help="use this iPhone instead of simulators")
    parser.add_argument("--team", metavar="TEAMID", help="the developer team that signs the demo")
    parser.add_argument("--speed", action="store_true", help="measure upload speed on the iPhone")
    args = parser.parse_args()
    if bool(args.iphone) != bool(args.team) or (args.speed and not args.iphone):
        parser.error("--iphone and --team go together, and --speed needs both")

    print("Building the demo app...", flush=True)
    target = ["-destination", "generic/platform=iOS Simulator"]
    if args.iphone:
        target = ["-destination", f"id={args.iphone}", "-allowProvisioningUpdates",
                  f"DEVELOPMENT_TEAM={args.team}", f"DEMO_ID_SUFFIX=.{args.team.lower()}"]
    build = subprocess.run(
        ["xcodebuild", "build", "-quiet", "-project", f"{ROOT}/Demo/Demo.xcodeproj", "-scheme", "Demo",
         "-derivedDataPath", BUILD, *target], capture_output=True, text=True)
    if build.returncode:
        sys.exit(build.stdout + build.stderr)

    phones = [Phone(device, 8099 + index) for index, device in enumerate(args.devices)]
    if args.iphone:
        phone = RealPhone(args.iphone, 8099, args.team)
        phones = [phone]
        phone.devicectl("install", "app", f"{BUILD}/Build/Products/Debug-iphoneos/Demo.app")
        phone.connect()
        if args.speed:
            return phone.measure_speed()

    todo, results = queue.Queue(), []
    for scenario in SCENARIOS * args.repeat:
        if args.only in scenario.__name__:
            todo.put(scenario)
    planned = todo.qsize()

    def work(phone):
        while True:
            try:
                scenario = todo.get_nowait()
            except queue.Empty:
                return
            phone.notes, phone.container, begin, problem = [], None, time.time(), None
            try:
                phone.prepare()
                scenario(phone)
            except Exception as error:
                problem = f"{type(error).__name__}: {error}\n     {phone.state()}"
            phone.stop_server()
            results.append(problem is None)
            lines = [f"{'FAIL' if problem else 'PASS'} {scenario.__name__.replace('_', ' ')} "
                     f"({time.time() - begin:.0f} s)", *phone.notes, *([problem] if problem else [])]
            print("\n     ".join(lines), flush=True)

    threads = [threading.Thread(target=work, args=(phone,)) for phone in phones]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    print(f"{sum(results)} of {planned} passed")
    sys.exit(0 if sum(results) == planned else 1)


main()
