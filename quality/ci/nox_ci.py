#!/usr/bin/env python3
"""Actions-only Apple execution. Portable validation lives in checks.py."""
import argparse
from contextlib import contextmanager
import datetime
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import subprocess
import sys

from checks import inspect_ipa, inventory, require, sha256, validate_settings, validate_tests

ROOT = Path(__file__).resolve().parents[2]
EVIDENCE = ROOT / "build/quality"
SIGNING = ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM="]


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def save(name, value):
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    (EVIDENCE / name).write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def read(name):
    return json.loads((EVIDENCE / name).read_text())


def command(args, name, cwd=ROOT, stream=False, timeout=None):
    print("+ " + shlex.join(map(str, args)), flush=True)
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    timed_out = False
    if stream:
        with (EVIDENCE / (name + ".log")).open("w") as log:
            process = subprocess.Popen(list(map(str, args)), cwd=cwd, text=True, encoding="utf-8", errors="replace",
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if timeout is None:
                for line in process.stdout:
                    log.write(line)
                    print(line, end="", flush=True)
            else:
                try:
                    output, _ = process.communicate(timeout=timeout)
                except subprocess.TimeoutExpired:
                    process.kill()
                    output, _ = process.communicate()
                    timed_out = True
                log.write(output)
                print(output, end="", flush=True)
            status = 124 if timed_out else process.wait()
        stdout = (EVIDENCE / (name + ".log")).read_text()
    else:
        try:
            result = subprocess.run(list(map(str, args)), cwd=cwd, text=True, encoding="utf-8", errors="replace",
                                    capture_output=True, timeout=timeout)
            stdout, stderr, status = result.stdout, result.stderr, result.returncode
        except subprocess.TimeoutExpired as error:
            stdout, stderr = [value.decode("utf-8", errors="replace") if isinstance(value, bytes) else value or ""
                              for value in (error.stdout, error.stderr)]
            status, timed_out = 124, True
        (EVIDENCE / (name + ".stdout")).write_text(stdout)
        (EVIDENCE / (name + ".stderr")).write_text(stderr)
        if stderr:
            print(stderr, end="", file=sys.stderr)
    save(name + "-command.json", {"argv": list(map(str, args)), "cwd": str(cwd), "exit_code": status,
                                  "timeout_seconds": timeout, "timed_out": timed_out, "utc": now()})
    return status, stdout


def checked_command(args, name, cwd=ROOT, stream=False, timeout=None):
    status, output = command(args, name, cwd, stream, timeout)
    require(status == 0, f"Command {name} failed with exit code {status}")
    return output


def context(args):
    event, ref, expected = [os.environ.get(key, "") for key in ("GITHUB_EVENT_NAME", "GITHUB_REF", "NOX_EXPECTED_SHA")]
    head = checked_command(["git", "rev-parse", "HEAD"], "checkout-head").strip()
    require(re.fullmatch(r"[0-9a-f]{40}", expected), "Missing full expected source SHA")
    require(head == expected, "Actual checkout does not match the event's target SHA")
    if args.channel == "dev":
        require(event in ("push", "workflow_dispatch") and ref == "refs/heads/dev", "Build (dev) requires ref=dev")
        require(expected == os.environ.get("GITHUB_SHA"), "dev target does not equal event SHA")
    else:
        payload = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
        pr = payload.get("pull_request", {})
        require(event == "pull_request" and payload.get("action") == "closed" and pr.get("merged") is True
                and pr.get("base", {}).get("ref") == "main" and pr.get("merge_commit_sha") == head,
                "Release checkout must equal the merged main PR commit")
    version = "".join((ROOT / "VERSION").read_text().split())
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?", version), "Invalid VERSION")
    run, attempt = os.environ["GITHUB_RUN_NUMBER"], os.environ["GITHUB_RUN_ATTEMPT"]
    require(run.isdecimal() and attempt.isdecimal(), "Invalid run number/attempt")
    for name in ("Info.plist", "NoxShare-Info.plist", "NoxLiveActivity-Info.plist"):
        with (ROOT / name).open("rb") as file:
            info = plistlib.load(file)
        if name == "Info.plist":
            require(info.get("UIFileSharingEnabled") is True and info.get("LSSupportsOpeningDocumentsInPlace") is True,
                    "Source Info.plist Files support flags must be boolean true")
    label = f"Nox-{version}-{args.channel}{run}-a{attempt}-{head[:12]}"
    data = {"schema": 1, "captured_at_utc": now(), "channel": args.channel,
            "event": event, "event_ref": ref, "event_sha": os.environ.get("GITHUB_SHA"),
            "expected_source_sha": expected, "checkout_sha": head,
            "repository": os.environ["GITHUB_REPOSITORY"], "workflow": os.environ.get("GITHUB_WORKFLOW"),
            "run_id": os.environ["GITHUB_RUN_ID"], "run_number": run, "run_attempt": attempt,
            "run_url": f'{os.environ["GITHUB_SERVER_URL"]}/{os.environ["GITHUB_REPOSITORY"]}/actions/runs/{os.environ["GITHUB_RUN_ID"]}',
            "version": version, "build_number": run, "configuration": "Debug" if args.channel == "dev" else "Release",
            "artifact_name": label, "ipa_name": label + "-unsigned.ipa", "retention_days": 14}
    save("context.json", data)
    save("quality-test-inventory.json", inventory(ROOT))
    print(json.dumps(data, indent=2), flush=True)
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        for key, value in {"version": version, "tag": "v" + version, "source_sha": head,
                           "artifact_name": label, "ipa_name": data["ipa_name"]}.items():
            output.write(f"{key}={value}\n")


def environment(_):
    data = {"captured_at_utc": now(), "runner": {key: os.environ.get(key) for key in
            ("RUNNER_OS", "RUNNER_ARCH", "RUNNER_NAME", "ImageOS", "ImageVersion")}, "tools": {}}
    for name, args in {"macos": ["sw_vers"], "architecture": ["uname", "-m"],
                       "xcode": ["xcodebuild", "-version"], "swift": ["xcrun", "swift", "--version"],
                       "sdks": ["xcodebuild", "-showsdks"], "developer_directory": ["xcode-select", "-p"]}.items():
        data["tools"][name] = checked_command(args, "environment-" + name).strip()
        print(name + ": " + data["tools"][name], flush=True)
    save("environment.json", data)


def bootstatus_facts(status, output):
    # simctl can exit 0 for terminal failure (ACT531-B02). Require its positive
    # completion record as well as a healthy, responsive device before testing.
    output = output.replace("\r\n", "\n")
    matches = list(re.finditer(r"(?m)^\[[^\]\n]+\] Status=(\d+), isTerminal=(YES|NO), Elapsed=[^\n]+\n", output))
    states = [{"status": int(match[1]), "is_terminal": match[2] == "YES"} for match in matches]
    failed = any(state["is_terminal"] and state["status"] != 4294967295 for state in states)
    failed = failed or bool(re.search(r"(?im)^\s*Data Migration Failed\s*$", output))
    finished = bool(matches and re.fullmatch(r"\s*Finished\s*", output[matches[-1].end():]))
    successful_terminal = bool(states and states[-1] == {"status": 4294967295, "is_terminal": True})
    return {"exit_code": status, "states": states, "failure_detected": failed, "finished": finished,
            "successful_terminal": successful_terminal,
            "accepted": status == 0 and not failed and finished and successful_terminal}


def initial_simulator_devices():
    # Only this initial read-only query gets one recovery opportunity. An empty
    # timeout gives no basis for resetting services or touching existing devices.
    enumeration = {"status": "enumerating", "max_attempts": 2, "timeout_seconds": 60, "attempts": [],
                   "recovery_policy": "Retry only a confirmed initial command timeout, once; no service or device changes."}
    for attempt, name in enumerate(("simulators", "simulators-retry"), 1):
        record = {"attempt": attempt, "started_at_utc": now(), "decision": "pending",
                  "command_evidence": name + "-command.json", "stdout": name + ".stdout", "stderr": name + ".stderr"}
        enumeration["attempts"].append(record)
        save("simulator-enumeration.json", enumeration)
        try:
            status, output = command(["xcrun", "simctl", "list", "devices", "--json"], name, timeout=60)
            facts = read(name + "-command.json")
            record.update(exit_code=status, timed_out=facts["timed_out"], finished_at_utc=facts["utc"])
            if attempt == 1 and status == 124 and facts["timed_out"] is True:
                record["decision"] = "retry_once_after_timeout"
                enumeration["status"] = "retrying"
                save("simulator-enumeration.json", enumeration)
                continue
            require(status == 0 and facts["timed_out"] is False, f"Command {name} failed with exit code {status}")
            devices = json.loads(output)
            require(isinstance(devices, dict) and isinstance(devices.get("devices"), dict),
                    "Initial Simulator enumeration must contain a devices object")
            for values in devices["devices"].values():
                require(isinstance(values, list), "Initial Simulator runtime devices must be an array")
                for device in values:
                    require(isinstance(device, dict) and isinstance(device.get("udid"), str)
                            and re.fullmatch(r"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}", device["udid"]),
                            "Initial Simulator device must have a valid identifier")
        except (ValueError, OSError, KeyError) as error:
            record.update(decision="fail", error=str(error), finished_at_utc=now())
            enumeration.update(status="failed", error=str(error))
            save("simulator-enumeration.json", enumeration)
            raise
        record["decision"] = "accept_current_valid_enumeration"
        enumeration.update(status="passed", recovered=attempt == 2, authoritative_command=name + "-command.json")
        save("simulator-enumeration.json", enumeration)
        return devices


def simulator_destination_facts(output, udid):
    section, matches = None, []
    for line in output.splitlines():
        heading = line.strip()
        if heading.startswith('Available destinations for '):
            section = "available"
        elif heading.startswith('Ineligible destinations for '):
            section = "ineligible"
        elif heading.startswith('{'):
            identifier = re.search(r"(?:\{|,)\s*id:\s*([^,}]+)", heading)
            if identifier and identifier[1].strip().upper() == udid.upper():
                platform = re.search(r"(?:\{|,)\s*platform:\s*([^,}]+)", heading)
                matches.append({"section": section, "platform": platform[1].strip() if platform else None,
                                "has_error": bool(re.search(r"(?:\{|,)\s*error:", heading)), "record": heading})
    available = [item for item in matches if item["section"] == "available"
                 and item["platform"] == "iOS Simulator" and not item["has_error"]]
    return {"selected_udid": udid, "selected_uuid_mentioned": udid.upper() in output.upper(),
            "matches": matches, "eligible": bool(available) and not any(item["section"] == "ineligible" for item in matches)}


def simulator_test_command(common, destination):
    return [*common, "-configuration", "Debug", "-destination", destination,
            "-derivedDataPath", ROOT / "build/TestDerivedData", "-resultBundlePath", EVIDENCE / "NoxKitTests.xcresult",
            "-parallel-testing-enabled", "NO", "ONLY_ACTIVE_ARCH=YES", *SIGNING, "test"]


def simulator_destination_diagnostics(common, destination, udid, primary_error):
    # Secondary observations never authorize testing after the original gate failed.
    planned = simulator_test_command(common, destination)
    aligned = planned[:-1]
    for option in ("-destination", "-resultBundlePath"):
        index = aligned.index(option)
        del aligned[index:index + 2]
    report = {"status": "collecting", "primary_error": primary_error, "selected_udid": udid,
              "planned_test_argv": list(map(str, planned)), "DEVELOPER_DIR": os.environ.get("DEVELOPER_DIR"),
              "xcodebuild_on_PATH": shutil.which("xcodebuild"), "xcrun_on_PATH": shutil.which("xcrun"),
              "policy": "One bounded pass of read-only probes; never retry or replace the failed destination gate.",
              "maximum_command_seconds": 180, "commands": []}
    save("simulator-destination-diagnostics.json", report)
    probes = [("destination-xcode-select", ["xcode-select", "-p"], 10),
              ("destination-xcodebuild-path", ["xcrun", "--find", "xcodebuild"], 10),
              ("destination-simctl-path", ["xcrun", "--find", "simctl"], 10),
              ("destination-sdk-path", ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], 10),
              ("destination-xcode-devices", ["xcrun", "xcdevice", "list", "--timeout", "10"], 20),
              ("destination-aligned", [*aligned, "-showdestinations"], 60),
              ("destination-build-settings", [*aligned, "-destination", destination, "-showBuildSettings", "-json"], 60)]
    for name, argv, timeout in probes:
        record = {"name": name, "command_evidence": name + "-command.json"}
        try:
            status, output = command(argv, name, timeout=timeout)
            record.update(exit_code=status, timed_out=read(name + "-command.json")["timed_out"])
            if name == "destination-aligned":
                record["destination_facts"] = simulator_destination_facts(output, udid)
            elif name == "destination-xcode-devices" and status == 0:
                devices = json.loads(output)
                record["selected_device_entries"] = [item for item in devices
                    if isinstance(item, dict) and str(item.get("identifier", "")).upper() == udid.upper()]
        except Exception as error:
            # Diagnostic tool, parsing and evidence errors must not replace the first failure.
            record["diagnostic_error"] = type(error).__name__ + ": " + str(error)
            if not (EVIDENCE / (name + "-command.json")).exists():
                save(name + "-command.json", {"argv": list(map(str, argv)), "cwd": str(ROOT), "exit_code": None,
                                             "timeout_seconds": timeout, "timed_out": False, "utc": now(),
                                             "error": record["diagnostic_error"]})
        report["commands"].append(record)
        save("simulator-destination-diagnostics.json", report)
    report.update(status="complete", gate_remains_failed=True)
    save("simulator-destination-diagnostics.json", report)


@contextmanager
def prepared_simulator(common, args):
    devices = initial_simulator_devices()
    save("simulators.json", devices)
    preexisting = {device["udid"].upper() for values in devices.get("devices", {}).values() for device in values}
    runtimes = json.loads(checked_command(["xcrun", "simctl", "list", "runtimes", "--json"], "simulator-runtimes", timeout=60))
    save("simulator-runtimes.json", runtimes)
    candidates = []
    for runtime in runtimes.get("runtimes", []):
        match = re.fullmatch(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-(\d+)(?:-(\d+))?(?:-(\d+))?", runtime.get("identifier", ""))
        if not match or int(match[1]) < 17 or runtime.get("isAvailable") is not True:
            continue
        version = tuple(int(part or 0) for part in match.groups())
        for device_type in runtime.get("supportedDeviceTypes", []):
            if device_type.get("name", "").startswith("iPhone") and device_type.get("identifier"):
                candidates.append((version, device_type["name"], device_type["identifier"], runtime, device_type))
    require(candidates, "No available iOS 17+ runtime with a supported iPhone Simulator type")
    _, _, _, runtime, device_type = sorted(candidates, key=lambda item: item[:3])[-1]
    reason = "Fresh dedicated device avoids preinstalled device migration state; latest available iOS 17+ runtime and supported iPhone type, ordered by version/name/identifier."
    save("simulator-selection.json", {"reason": reason, "runtime": runtime, "device_type": device_type})
    readiness = {"status": "preparing", "phase": "core_simulator", "core_simulator_status": "preparing",
                 "scheme_destination": {"status": "not_checked"},
                 "max_attempts": 2, "selection_reason": reason, "attempts": []}
    owned = {}

    def cleanup(udid):
        require(udid in owned and udid not in preexisting, "Refusing to clean up an unowned Simulator")
        record = owned[udid]
        results = {}
        for action in ("shutdown", "delete"):
            try:
                results[action], _ = command(["xcrun", "simctl", action, udid], record["prefix"] + "-" + action, timeout=60)
            except OSError as error:
                results[action] = str(error)
        record["cleanup"] = results
        if results["delete"] == 0:
            del owned[udid]
        save("simulator-readiness.json", readiness)
        return results["delete"] == 0

    save("simulator-readiness.json", readiness)
    try:
        selected = None
        for attempt in (1, 2):
            prefix = f"simulator-{attempt}"
            record = {"attempt": attempt, "prefix": prefix, "status": "creating",
                      "runtime": runtime["identifier"], "device_type": device_type["identifier"],
                      "reason": "initial dedicated device" if attempt == 1 else "single replacement after readiness failure"}
            readiness["attempts"].append(record)
            save("simulator-readiness.json", readiness)
            name = f'Nox-CI-{os.environ.get("GITHUB_RUN_ID", "unknown")}-{os.environ.get("GITHUB_RUN_ATTEMPT", "unknown")}-{attempt}'
            udid = checked_command(["xcrun", "simctl", "create", name, device_type["identifier"], runtime["identifier"]],
                                   prefix + "-create", timeout=60).strip().upper()
            require(re.fullmatch(r"[0-9A-F]{8}-(?:[0-9A-F]{4}-){3}[0-9A-F]{12}", udid), "Invalid created Simulator identifier")
            require(udid not in preexisting and all(item.get("udid") != udid for item in readiness["attempts"]),
                    "Simulator creation did not return a new dedicated device")
            record.update(udid=udid, name=name, status="checking")
            owned[udid] = record
            save("simulator-readiness.json", readiness)
            try:
                status, output = command(["xcrun", "simctl", "bootstatus", udid, "-b"], prefix + "-ready", stream=True, timeout=600)
                record["bootstatus"] = bootstatus_facts(status, output)
                require(record["bootstatus"]["accepted"], "Simulator bootstatus lacks a successful terminal Finished record")
                state = json.loads(checked_command(["xcrun", "simctl", "list", "devices", "--json"], prefix + "-state", timeout=60))
                matches = [device for device in state.get("devices", {}).get(runtime["identifier"], [])
                           if device.get("udid", "").upper() == udid]
                record["device_states"] = matches
                require(len(matches) == 1 and matches[0].get("state") == "Booted" and matches[0].get("isAvailable") is True,
                        "Dedicated Simulator is not available and Booted in the selected runtime")
                health_status, health_output = command(["xcrun", "simctl", "spawn", udid, "launchctl", "print", "system"],
                                                       prefix + "-health", timeout=60)
                record["health"] = {"exit_code": health_status, "system_domain_reported": bool(re.search(r"(?m)^system\s*=\s*\{", health_output))}
                require(health_status == 0 and record["health"]["system_domain_reported"], "Dedicated Simulator launchd health probe failed")
            except (ValueError, OSError) as error:
                record.update(status="failed", error=str(error))
            else:
                record["status"] = "ready"
                selected = record
            save("simulator-readiness.json", readiness)
            if selected:
                break
            require(cleanup(udid), "Cannot remove failed dedicated Simulator; refusing replacement")
        require(selected is not None, "Both dedicated Simulator readiness attempts failed; see simulator-readiness.json")
        destination = "platform=iOS Simulator,id=" + selected["udid"]
        readiness.update(core_simulator_status="ready", selected_udid=selected["udid"], phase="scheme_destination",
                         scheme_destination={"status": "checking", "command_evidence": "test-destinations-command.json"})
        save("simulator-readiness.json", readiness)
        available = checked_command([*common, "-showdestinations"], "test-destinations", timeout=60)
        facts = simulator_destination_facts(available, selected["udid"])
        readiness["scheme_destination"].update(facts)
        require(facts["eligible"], "Ready dedicated Simulator is not a destination for this scheme")
        readiness["scheme_destination"]["status"] = "passed"
        readiness.update(status="ready", phase="prepared")
        save("simulator-readiness.json", readiness)
        save("test-destination.json", {"scheme": args.scheme, "project": args.project, "runtime": runtime["identifier"],
                                       "device": selected["device_states"][0], "destination": destination,
                                       "selection_reason": reason, "readiness_evidence": "simulator-readiness.json"})
        yield destination
    except (ValueError, OSError) as error:
        if readiness["status"] != "ready":
            readiness.update(status="failed", error=str(error))
            if readiness["phase"] == "scheme_destination":
                readiness["scheme_destination"].update(status="failed", error=str(error))
                save("simulator-readiness.json", readiness)
                try:
                    simulator_destination_diagnostics(common, destination, selected["udid"], str(error))
                except Exception as diagnostic_error:
                    readiness["diagnostics_error"] = type(diagnostic_error).__name__ + ": " + str(diagnostic_error)
                    try:
                        save("simulator-readiness.json", readiness)
                    except OSError:
                        pass
            else:
                readiness["core_simulator_status"] = "failed"
        raise
    finally:
        for udid in list(owned):
            if "cleanup" not in owned[udid]:
                cleanup(udid)
        readiness.update(cleanup_complete=not owned, unremoved_owned_udids=sorted(owned))
        save("simulator-readiness.json", readiness)
    require(not owned, "Cannot remove job-owned Simulator; see simulator-readiness.json")


def tests(args):
    project = ROOT / args.project
    require(project.is_dir(), "The explicit test project does not exist")
    common = ["xcodebuild", "-project", project, "-scheme", args.scheme]
    listing = json.loads(checked_command(["xcodebuild", "-project", project, "-list", "-json"], "test-schemes"))
    save("test-schemes.json", listing)
    project_info = listing.get("project", {})
    schemes = listing.get("workspace", project_info).get("schemes", [])
    require(args.scheme in schemes, f"Required project scheme {args.scheme} absent; available: {schemes}")
    required_targets = ("NoxQualityRegressionTests", "NoxDownloadRegressionTests", "NoxBrowserRegressionTests", "NoxPlatformRegressionTests")
    require(set(required_targets).issubset(project_info.get("targets", [])), "Actual project listing is missing a required regression target")
    with prepared_simulator(common, args) as destination:
        bundle = EVIDENCE / "NoxKitTests.xcresult"
        status, _ = command(simulator_test_command(common, destination), "apple-tests", ROOT, True)
        save("test-execution.json", {"xcodebuild_exit_code": status, "scheme": args.scheme, "destination": destination,
                                  "result_bundle": "NoxKitTests.xcresult", "utc": now()})
        # Extraction is attempted after failed tests as well, so the diagnostic artifact retains the failures.
        summary_status, summary_text = command(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle], "xcresult-summary")
        tree_status, tree_text = command(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle], "xcresult-tests")
        require(summary_status == 0 and tree_status == 0, "Cannot extract actual xcresult counts/cases")
        summary, tree = json.loads(summary_text), json.loads(tree_text)
        save("xcresult-summary.json", summary)
        save("xcresult-tests.json", tree)
        require(status == 0, f"xcodebuild test failed ({status}); see Apple log and xcresult")
        report = validate_tests(summary, tree, read("quality-test-inventory.json"), required_targets)
        save("test-report.json", report)
        print(json.dumps({key: value for key, value in report.items() if key != "required_quality_cases"}, indent=2))


def build(_):
    source = read("context.json")
    require(read("test-report.json")["status"] == "passed", "Apple regressions must pass before device build")
    settings = ["MARKETING_VERSION=" + source["version"], "CURRENT_PROJECT_VERSION=" + source["build_number"], *SIGNING]
    common = ["xcodebuild", "-project", "Nox.xcodeproj", "-scheme", "Nox", "-sdk", "iphoneos", "-configuration", source["configuration"],
              "-destination", "generic/platform=iOS", "-derivedDataPath", ROOT / "build/DerivedData", *settings]
    actual = json.loads(checked_command([*common, "-showBuildSettings", "-json"], "device-build-settings"))
    save("device-build-settings.json", actual)
    signing = validate_settings(actual)
    save("signing-settings.json", signing)
    print(json.dumps(signing, indent=2))
    status, _ = command([*common, "-resultBundlePath", EVIDENCE / "DeviceBuild.xcresult", "build"], "device-build", stream=True)
    save("build-report.json", {"status": "passed" if status == 0 else "failed", "exit_code": status,
                               "action": "build", "sdk": "iphoneos", "utc": now()})
    require(status == 0, f"Unsigned device build failed ({status})")


def package(_):
    source = read("context.json")
    for name in ("test-report.json", "build-report.json", "signing-settings.json"):
        require(read(name)["status"] == "passed", "Missing successful quality gate: " + name)
    actual = checked_command(["git", "rev-parse", "HEAD"], "package-source-head").strip()
    require(actual == source["expected_source_sha"], "Source changed since checkout validation")
    original = ROOT / "build/DerivedData/Build/Products" / (source["configuration"] + "-iphoneos") / "Nox.app"
    require(original.is_dir(), "Device build did not produce Nox.app")
    destination = ROOT / "build/package/Payload/Nox.app"
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(original, destination, symlinks=True)
    signatures = {}
    for index, bundle in enumerate([destination, destination / "PlugIns/NoxShare.appex", destination / "PlugIns/NoxLiveActivity.appex"]):
        status, output = command(["codesign", "--display", "--verbose=4", bundle], "codesign-" + str(index), stream=True)
        require(status != 0 and "code object is not signed at all" in output, "Product has a signature or codesign inspection failed unexpectedly")
        signatures[str(bundle.relative_to(destination.parent))] = {"exit_code": status, "unsigned_diagnostic": True}
    save("codesign-report.json", signatures)
    delivery = ROOT / "build/delivery"
    delivery.mkdir(exist_ok=False)
    ipa = delivery / source["ipa_name"]
    checked_command(["/usr/bin/zip", "-qry", ipa, "Payload"], "payload-package", ROOT / "build/package")
    product = inspect_ipa(ipa, source["version"], source["build_number"], ROOT)
    save("product-report.json", product)
    (delivery / "SHA256.txt").write_text(product["ipa_sha256"] + "  " + ipa.name + "\n")
    evidence_files = ("context.json", "environment.json", "signing-settings.json", "test-destination.json",
                      "xcresult-summary.json", "test-report.json", "build-report.json", "product-report.json", "codesign-report.json")
    attached = {}
    for name in evidence_files:
        shutil.copyfile(EVIDENCE / name, delivery / name)
        attached[name] = sha256((delivery / name).read_bytes())
    manifest = {"schema": 1, "source": source, "build_action": "build then Payload ZIP packaging",
                "quality_gate": {"status": "passed", "scope": "automated tests, build and product checks",
                                 "independent_p1_review": "separate coordinator integration gate",
                                 "device_acceptance": "not_run_by_workflow",
                                 "apple_tests": read("test-report.json"), "product_checks": "product-report.json"},
                "ipa": {"filename": ipa.name, "sha256": product["ipa_sha256"], "bytes": product["ipa_bytes"]},
                "evidence_sha256": attached,
                "artifact_archive": {"sha256": None, "reason": "The enclosing artifact ZIP is created after this manifest.",
                                     "receipt": "upload-receipt.json in the matching Actions diagnostic artifact"},
                "limitations": [
                    "Unsigned candidate; signing, installation, entitlements/App Group and device behavior require separate evidence.",
                    "HTTP without a strong validator restarts as one complete response; separate responses/runs are not spliced.",
                    "HLS without immutable resource validation refetches all segments across runs; previous bytes are not valid progress.",
                    "Unsupported changing KEY/MAP, BYTERANGE and separate audio renditions must fail explicitly.",
                    "Validated TS retains its .ts container; MP4 export and HLS cross-run resume are not promised."]}
    (delivery / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    print(json.dumps({"ipa": manifest["ipa"], "quality_gate": "passed", "source_sha": actual}, indent=2))


def receipt(_):
    source = read("context.json")
    artifact_id, digest, url = [os.environ.get(key, "") for key in ("NOX_ARTIFACT_ID", "NOX_ARTIFACT_DIGEST", "NOX_ARTIFACT_URL")]
    require(artifact_id.isdecimal() and int(artifact_id) > 0, "Upload did not return an artifact ID")
    require(re.fullmatch(r"(?:sha256:)?[0-9a-fA-F]{64}", digest), "Upload did not return its artifact ZIP digest")
    require(url.endswith("/artifacts/" + artifact_id), "Upload returned an inconsistent artifact URL")
    manifest = ROOT / "build/delivery/manifest.json"
    save("upload-receipt.json", {"schema": 1, "source_sha": source["checkout_sha"], "run_id": source["run_id"],
                                 "run_attempt": source["run_attempt"], "artifact_id": artifact_id,
                                 "artifact_name": source["artifact_name"], "artifact_url": url,
                                 "artifact_archive_sha256": digest.removeprefix("sha256:").lower(),
                                 "ipa_sha256": json.loads(manifest.read_text())["ipa"]["sha256"],
                                 "manifest_sha256": sha256(manifest.read_bytes()), "utc": now()})
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
        summary.write(f'Unsigned candidate source: {source["checkout_sha"]}\n\n')
        summary.write(f'Artifact ZIP SHA-256: {digest}\n\nIPA SHA-256: {read("upload-receipt.json")["ipa_sha256"]}\n\n')
        summary.write("Apple test counts and bundle/resource/signature checks are in manifest.json; device acceptance remains separate.\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    first = commands.add_parser("context")
    first.add_argument("--channel", choices=("dev", "release"), required=True)
    first.set_defaults(handler=context)
    second = commands.add_parser("tests")
    second.add_argument("--scheme", required=True)
    second.add_argument("--project", required=True)
    second.set_defaults(handler=tests)
    for name, handler in [("environment", environment), ("build", build), ("package", package), ("receipt", receipt)]:
        commands.add_parser(name).set_defaults(handler=handler)
    args = parser.parse_args()
    require(os.environ.get("GITHUB_ACTIONS") == "true", "Apple execution is restricted to Actions; use portable checks locally")
    args.handler(args)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, json.JSONDecodeError) as error:
        print("::error::" + str(error), file=sys.stderr)
        sys.exit(1)
