#!/usr/bin/env python3
"""Actions-only Apple execution. Portable validation lives in checks.py."""
import argparse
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


def command(args, name, cwd=ROOT, stream=False):
    print("+ " + shlex.join(map(str, args)), flush=True)
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    if stream:
        with (EVIDENCE / (name + ".log")).open("w") as log:
            process = subprocess.Popen(list(map(str, args)), cwd=cwd, text=True, encoding="utf-8", errors="replace",
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            for line in process.stdout:
                log.write(line)
                print(line, end="", flush=True)
            status = process.wait()
        stdout = (EVIDENCE / (name + ".log")).read_text()
    else:
        result = subprocess.run(list(map(str, args)), cwd=cwd, text=True, capture_output=True)
        stdout, status = result.stdout, result.returncode
        (EVIDENCE / (name + ".stdout")).write_text(stdout)
        (EVIDENCE / (name + ".stderr")).write_text(result.stderr)
        if result.stderr:
            print(result.stderr, end="", file=sys.stderr)
    save(name + "-command.json", {"argv": list(map(str, args)), "cwd": str(cwd), "exit_code": status, "utc": now()})
    return status, stdout


def checked_command(args, name, cwd=ROOT, stream=False):
    status, output = command(args, name, cwd, stream)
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
    devices = json.loads(checked_command(["xcrun", "simctl", "list", "devices", "available", "--json"], "simulators"))
    save("simulators.json", devices)
    candidates = []
    for runtime, values in devices.get("devices", {}).items():
        match = re.search(r"\.iOS-(\d+)(?:-(\d+))?(?:-(\d+))?$", runtime)
        if not match or int(match[1]) < 17:
            continue
        version = tuple(int(part or 0) for part in match.groups())
        for device in values:
            if device.get("isAvailable") is True and device.get("name", "").startswith("iPhone"):
                candidates.append((version, device["name"], device["udid"], runtime, device))
    require(candidates, "No available iOS 17+ iPhone Simulator on this runner")
    _, _, udid, runtime, device = sorted(candidates, key=lambda item: item[:3])[-1]
    require(re.fullmatch(r"[0-9A-Fa-f-]{36}", udid), "Invalid Simulator identifier")
    destination = "platform=iOS Simulator,id=" + udid
    available = checked_command([*common, "-showdestinations"], "test-destinations")
    require(udid in available, "Selected installed Simulator is not a destination for this scheme")
    save("test-destination.json", {"scheme": args.scheme, "project": args.project, "runtime": runtime,
                                   "device": device, "destination": destination})
    if device.get("state") != "Booted":
        checked_command(["xcrun", "simctl", "boot", udid], "simulator-boot")
    checked_command(["xcrun", "simctl", "bootstatus", udid, "-b"], "simulator-ready", stream=True)
    bundle = EVIDENCE / "NoxKitTests.xcresult"
    status, _ = command([*common, "-configuration", "Debug", "-destination", destination,
                         "-derivedDataPath", ROOT / "build/TestDerivedData", "-resultBundlePath", bundle,
                         "-parallel-testing-enabled", "NO", *SIGNING, "test"], "apple-tests", ROOT, True)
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
