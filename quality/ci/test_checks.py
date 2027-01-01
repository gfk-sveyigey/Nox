"""Synthetic gate regressions. They do not substitute for Apple execution."""
import copy
from contextlib import redirect_stdout, redirect_stderr
import io
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

from checks import QUALITY_TARGET, inspect_ipa, macho, validate_settings, validate_tests
import nox_ci

TARGETS = (QUALITY_TARGET, "NoxDownloadRegressionTests", "NoxBrowserRegressionTests", "NoxPlatformRegressionTests")


class DeliveryGateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="nox-ci-checks-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.required = [{"class": "FixtureTests", "method": "testRequired"}]
        self.summary = self.counts(1)
        self.tree = {"testNodes": [self.bundle(QUALITY_TARGET, "FixtureTests", "testRequired")]}

    @staticmethod
    def counts(count):
        return {"totalTestCount": count, "passedTests": count, "failedTests": 0, "skippedTests": 0, "expectedFailures": 0}

    @staticmethod
    def bundle(target, klass, method):
        return {"name": target, "nodeType": "Unit test bundle", "result": "Passed", "children": [
            {"name": klass, "nodeType": "Test Suite", "result": "Passed", "children": [
                {"name": method + "()", "nodeType": "Test Case", "nodeIdentifier": klass + "/" + method + "()", "result": "Passed"}
            ]}
        ]}

    def four_targets(self):
        return {"testNodes": [self.tree["testNodes"][0], *[
            self.bundle(target, "DomainFixtureTests", "testDomainFixture") for target in TARGETS[1:]
        ]]}

    @staticmethod
    def leaf(tree):
        return tree["testNodes"][0]["children"][0]["children"][0]

    def test_zero_or_all_skipped_tests_cannot_pass(self):
        for summary in [self.counts(0), dict(self.counts(1), passedTests=0, skippedTests=1)]:
            with self.subTest(summary=summary), self.assertRaises(ValueError):
                validate_tests(summary, self.tree, self.required)

    def test_mixed_passed_and_skipped_tests_cannot_pass(self):
        tree = self.four_targets()
        tree["testNodes"][1]["children"][0]["children"].append(
            {"name": "testUnexecutedRegression()", "nodeType": "Test Case", "result": "Skipped"})
        with self.assertRaises(ValueError):
            validate_tests(dict(self.counts(5), passedTests=4, skippedTests=1), tree, self.required, TARGETS)
        # A lying all-passed summary cannot hide the skipped leaf either.
        with self.assertRaises(ValueError):
            validate_tests(self.counts(5), tree, self.required, TARGETS)

    def test_required_case_must_be_reported_passed(self):
        self.assertEqual(validate_tests(self.summary, self.tree, self.required)["required_quality_count"], 1)
        for outcome in ("Skipped", "Failed", "Expected Failure", "Unknown", "Success", "passed", None, False):
            tree = copy.deepcopy(self.tree)
            self.leaf(tree)["result"] = outcome
            with self.subTest(outcome=outcome), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)
        tree = copy.deepcopy(self.tree)
        del self.leaf(tree)["result"]
        with self.assertRaises(ValueError):
            validate_tests(self.summary, tree, self.required)

    def test_failed_or_unknown_summary_is_rejected_despite_passing_tree(self):
        for summary in [dict(self.counts(2), passedTests=1, failedTests=1),
                        dict(self.summary, result="Unknown"), dict(self.summary, expectedFailures=1),
                        dict(self.summary, testFailures=[{"message": "fixture failure"}])]:
            with self.subTest(summary=summary), self.assertRaises(ValueError):
                validate_tests(summary, self.tree, self.required)

    def test_summary_counts_must_equal_actual_logical_cases(self):
        with self.assertRaisesRegex(ValueError, "Summary counts"):
            validate_tests(self.counts(1), self.four_targets(), self.required, TARGETS)
        with self.assertRaisesRegex(ValueError, "Summary counts"):
            validate_tests(self.counts(2), self.tree, self.required)
        for bad in (None, True, -1, "1"):
            with self.subTest(count=bad), self.assertRaises(ValueError):
                validate_tests(dict(self.summary, totalTestCount=bad), self.tree, self.required)

    def test_shadow_target_names_are_never_accepted(self):
        tree = self.four_targets()
        for bundle in tree["testNodes"]:
            bundle["name"] = "Shadow" + bundle["name"]
        with self.assertRaisesRegex(ValueError, "bundle"):
            validate_tests(self.counts(4), tree, self.required, TARGETS)

    def test_shadow_class_names_are_not_quality_classes(self):
        suite = self.tree["testNodes"][0]["children"][0]
        suite["name"] = "ShadowFixtureTests"
        self.leaf(self.tree)["nodeIdentifier"] = "ShadowFixtureTests/testRequired()"
        with self.assertRaisesRegex(ValueError, "exact quality"):
            validate_tests(self.summary, self.tree, self.required)

    def test_quality_case_cannot_be_claimed_from_another_bundle(self):
        tree = self.four_targets()
        quality = self.leaf(tree)
        quality.update(name="testOther()", nodeIdentifier="FixtureTests/testOther()")
        tree["testNodes"][1] = self.bundle(TARGETS[1], "FixtureTests", "testRequired")
        with self.assertRaisesRegex(ValueError, "exact quality"):
            validate_tests(self.counts(4), tree, self.required, TARGETS)

    def test_required_target_cannot_be_empty_or_only_skipped(self):
        report = validate_tests(self.counts(4), self.four_targets(), self.required, TARGETS)
        self.assertEqual(report["target_passed_case_counts"], dict.fromkeys(TARGETS, 1))
        with self.assertRaises(ValueError):
            validate_tests(self.summary, self.tree, self.required, TARGETS)

    def test_case_identifier_and_typed_ancestry_must_agree_exactly(self):
        for identifier in ("OtherClass/testRequired()", "FixtureTests/testOther()", "FixtureTests/testRequired()/1"):
            tree = copy.deepcopy(self.tree)
            self.leaf(tree)["nodeIdentifier"] = identifier
            with self.subTest(identifier=identifier), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)
        tree = copy.deepcopy(self.tree)
        self.leaf(tree)["nodeType"] = "Test Suite"
        with self.assertRaises(ValueError):
            validate_tests(self.summary, tree, self.required)

    def test_recorded_plan_bundle_suite_case_layout_and_identity_urls(self):
        plan = "NoxRegressionTests"
        bundle = self.tree["testNodes"][0]
        suite = bundle["children"][0]
        case = self.leaf(self.tree)
        root_url = "test://com.apple.xcode/" + plan + "/" + QUALITY_TARGET
        bundle["nodeIdentifierURL"] = root_url
        suite["nodeIdentifierURL"] = root_url + "/FixtureTests"
        case["nodeIdentifierURL"] = root_url + "/FixtureTests/testRequired"
        tree = {"testNodes": [{"nodeType": "Test Plan", "name": plan, "result": "Passed", "children": [bundle]}]}
        self.assertEqual(validate_tests(self.summary, tree, self.required)["normalized_case_count"], 1)
        for wrong in (root_url + "/ShadowFixtureTests/testRequired", root_url + "/FixtureTests/testOther",
                      root_url.replace(QUALITY_TARGET, "Shadow" + QUALITY_TARGET) + "/FixtureTests/testRequired",
                      root_url.replace(plan, "OtherPlan") + "/FixtureTests/testRequired"):
            case["nodeIdentifierURL"] = wrong
            with self.subTest(url=wrong), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)

    def test_duplicate_logical_cases_are_not_silently_counted_or_deduplicated(self):
        suite = self.tree["testNodes"][0]["children"][0]
        suite["children"].append(copy.deepcopy(suite["children"][0]))
        for count in (1, 2):
            with self.subTest(summary_count=count), self.assertRaisesRegex(ValueError, "Duplicate logical"):
                validate_tests(self.counts(count), self.tree, self.required)

    def test_explicit_repetitions_normalize_to_one_logical_case_and_must_all_pass(self):
        self.leaf(self.tree)["children"] = [
            {"nodeType": "Repetition", "name": "Repetition 1", "result": "Passed"},
            {"nodeType": "Repetition", "name": "Repetition 2", "result": "Passed"}]
        report = validate_tests(self.summary, self.tree, self.required)
        self.assertEqual((report["normalized_case_count"], report["explicit_repetition_count"]), (1, 2))
        with self.assertRaisesRegex(ValueError, "Summary counts"):
            validate_tests(self.counts(3), self.tree, self.required)
        self.leaf(self.tree)["children"][1]["result"] = "Skipped"
        with self.assertRaises(ValueError):
            validate_tests(self.summary, self.tree, self.required)

    def test_unknown_structure_missing_identity_and_duplicate_iterations_fail_closed(self):
        bad_trees = [{}, {"testNodes": []}, {"testNodes": [dict(self.tree["testNodes"][0], nodeType="Unknown")]},
                     {"testNodes": self.tree["testNodes"], "unknownChildren": []}]
        for tree in bad_trees:
            with self.subTest(tree=tree), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)
        for kind in ("Test Case Run", "Failure Message", None):
            tree = copy.deepcopy(self.tree)
            self.leaf(tree)["children"] = [{"name": "opaque", "nodeType": kind, "result": "Passed"}]
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)
        self.leaf(self.tree)["children"] = [
            {"nodeType": "Repetition", "name": "same", "result": "Passed"},
            {"nodeType": "Repetition", "name": "same", "result": "Passed"}]
        with self.assertRaisesRegex(ValueError, "Duplicate repetition"):
            validate_tests(self.summary, self.tree, self.required)

    def test_nonpassing_aggregate_and_missing_repetition_result_are_rejected(self):
        for state in ("Skipped", "Failed", "Unknown", None):
            tree = copy.deepcopy(self.tree)
            tree["testNodes"][0]["result"] = state
            with self.subTest(state=state), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)
        self.leaf(self.tree)["children"] = [{"nodeType": "Repetition", "name": "Repetition 1"}]
        with self.assertRaises(ValueError):
            validate_tests(self.summary, self.tree, self.required)

    def test_malformed_typed_node_values_are_rejected(self):
        for key, value in (("nodeType", {}), ("name", []), ("children", {}), ("unexpected", {"result": "Passed"})):
            tree = copy.deepcopy(self.tree)
            self.leaf(tree)[key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                validate_tests(self.summary, tree, self.required)

    def test_actual_settings_need_all_three_unsigned_targets(self):
        entries = [{"target": target, "buildSettings": {"CODE_SIGNING_ALLOWED": "NO", "CODE_SIGNING_REQUIRED": "NO",
                    "CODE_SIGN_IDENTITY": "", "DEVELOPMENT_TEAM": ""}} for target in ("Nox", "NoxShare", "NoxLiveActivity")]
        self.assertEqual(validate_settings(entries)["status"], "passed")
        with self.assertRaises(ValueError):
            validate_settings(entries[:2])
        entries[2]["buildSettings"]["CODE_SIGNING_ALLOWED"] = "YES"
        with self.assertRaises(ValueError):
            validate_settings(entries)

    @staticmethod
    def executable(signed=False, filetype=2, cpu=0x100000C):
        commands = struct.pack("<IIII", 0x1D, 16, 48, 4) if signed else b""
        return struct.pack("<IIIIIIII", 0xFEEDFACF, cpu, 0, filetype, int(signed), len(commands), 0, 0) + commands

    def fixture(self, omit_extension=False, signed=False, version="1.2.3", changed_resource=False):
        resources = {"Nox/Resources/MediaSniffer.js": b"// owned synthetic fixture\n",
                     "Nox/Resources/BuiltinPlugins/fixture.nxp": b"owned synthetic plugin bytes",
                     "Nox/Resources/Localizable.xcstrings": b'{"strings":{"fixture":{"localizations":{"en":{}}}}}',
                     "NoxShare/Localizable.xcstrings": b'{"strings":{"fixture":{"localizations":{"en":{}}}}}'}
        for name, data in resources.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        prefix = "Payload/Nox.app/"
        entries = {prefix + "MediaSniffer.js": b"changed" if changed_resource else resources["Nox/Resources/MediaSniffer.js"],
                   prefix + "BuiltinPlugins/fixture.nxp": resources["Nox/Resources/BuiltinPlugins/fixture.nxp"]}
        for suffix, identifier, point in [("", "com.aholic.nox", None),
                ("PlugIns/NoxShare.appex/", "com.aholic.nox.ShareExtension", "com.apple.share-services"),
                ("PlugIns/NoxLiveActivity.appex/", "com.aholic.nox.liveactivity", "com.apple.widgetkit-extension")]:
            if omit_extension and "NoxShare" in suffix:
                continue
            info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": "Fixture", "CFBundleShortVersionString": version,
                    "CFBundleVersion": "7", "UIFileSharingEnabled": True, "LSSupportsOpeningDocumentsInPlace": True}
            if point:
                info["NSExtension"] = {"NSExtensionPointIdentifier": point}
            entries[prefix + suffix + "Info.plist"] = plistlib.dumps(info)
            entries[prefix + suffix + "Fixture"] = self.executable(signed)
        for resource in ("Assets.car", "en.lproj/Localizable.strings", "PlugIns/NoxShare.appex/en.lproj/Localizable.strings",
                         "PlugIns/NoxLiveActivity.appex/Assets.car", "PlugIns/NoxLiveActivity.appex/zh-Hans.lproj/Localizable.strings"):
            if not (omit_extension and "NoxShare" in resource):
                entries[prefix + resource] = b"synthetic resource"
        path = self.root / "fixture.ipa"
        with zipfile.ZipFile(path, "w") as archive:
            for name, data in entries.items():
                archive.writestr(name, data)
        return path

    def test_signature_load_command_is_rejected_for_every_supported_native_type(self):
        for kind in (2, 6, 8):
            self.assertFalse(macho(self.executable(filetype=kind))[0]["code_signature_load_command"])
            with self.subTest(filetype=kind), self.assertRaisesRegex(ValueError, "LC_CODE_SIGNATURE"):
                macho(self.executable(signed=True, filetype=kind))

    def test_complete_synthetic_structure_is_accepted(self):
        report = inspect_ipa(self.fixture(), "1.2.3", "7", self.root)
        self.assertEqual(len(report["bundles"]), 3)
        self.assertEqual(len(report["native_code"]), 3)
        self.assertEqual(report["status"], "passed")

    def test_missing_extension_cannot_satisfy_product_gate(self):
        with self.assertRaisesRegex(ValueError, "extension"):
            inspect_ipa(self.fixture(omit_extension=True), "1.2.3", "7", self.root)

    def test_wrong_version_or_source_resource_cannot_satisfy_product_gate(self):
        with self.assertRaisesRegex(ValueError, "Version/build mismatch"):
            inspect_ipa(self.fixture(version="9.9.9"), "1.2.3", "7", self.root)
        with self.assertRaisesRegex(ValueError, "Resource differs from checkout"):
            inspect_ipa(self.fixture(changed_resource=True), "1.2.3", "7", self.root)

    def test_nested_signed_framework_in_any_allowed_bundle_is_rejected(self):
        for bundle in ("Payload/Nox.app", "Payload/Nox.app/PlugIns/NoxShare.appex", "Payload/Nox.app/PlugIns/NoxLiveActivity.appex"):
            ipa = self.fixture()
            with zipfile.ZipFile(ipa, "a") as archive:
                archive.writestr(bundle + "/Frameworks/Fixture.framework/Fixture", self.executable(signed=True, filetype=6))
            with self.subTest(bundle=bundle), self.assertRaisesRegex(ValueError, "LC_CODE_SIGNATURE"):
                inspect_ipa(ipa, "1.2.3", "7", self.root)

    def test_nested_extra_app_or_appex_even_empty_directory_is_rejected(self):
        for extra in ("Payload/Nox.app/PlugIns/NoxShare.appex/PlugIns/Extra.appex/Info.plist",
                      "Payload/Nox.app/Resources/Extra.app/Info.plist", "Payload/Nox.app/Extra.APPEX/"):
            ipa = self.fixture()
            with zipfile.ZipFile(ipa, "a") as archive:
                archive.writestr(extra, b"extra")
            with self.subTest(path=extra), self.assertRaisesRegex(ValueError, "recursive"):
                inspect_ipa(ipa, "1.2.3", "7", self.root)

    def test_all_embedded_native_code_must_be_declared_even_when_unsigned(self):
        additions = [
            ("Payload/Nox.app/Frameworks/Fixture.framework/Fixture", self.executable(filetype=6)),
            ("Payload/Nox.app/Resources/HiddenBinary", self.executable()),
            ("Payload/Nox.app/Frameworks/Empty.framework/Info.plist", b"not a permitted framework"),
            ("Payload/Nox.app/Unknown.dylib", b"not Mach-O")]
        for name, binary in additions:
            ipa = self.fixture()
            with zipfile.ZipFile(ipa, "a") as archive:
                archive.writestr(name, binary)
            with self.subTest(path=name), self.assertRaisesRegex(ValueError, "[Uu]n(declared|known)"):
                inspect_ipa(ipa, "1.2.3", "7", self.root)

    def test_allowed_debug_dylib_is_inspected_and_must_be_unsigned_mh_dylib(self):
        name = "Payload/Nox.app/Fixture.debug.dylib"
        ipa = self.fixture()
        with zipfile.ZipFile(ipa, "a") as archive:
            archive.writestr(name, self.executable(filetype=6))
        report = inspect_ipa(ipa, "1.2.3", "7", self.root)
        self.assertEqual(len(report["native_code"]), 4)
        self.assertEqual(report["native_code"][name]["architectures"][0]["file_type"], 6)
        for signed, kind in ((True, 6), (False, 2)):
            ipa = self.fixture()
            with zipfile.ZipFile(ipa, "a") as archive:
                archive.writestr(name, self.executable(signed=signed, filetype=kind))
            with self.subTest(signed=signed, kind=kind), self.assertRaises(ValueError):
                inspect_ipa(ipa, "1.2.3", "7", self.root)

    def test_signed_universal_dylib_slice_cannot_hide_behind_unsigned_slice(self):
        first = self.executable(filetype=6)
        second = self.executable(signed=True, filetype=6, cpu=0x1000007)
        offset = 8 + 2 * 20
        header = struct.pack(">II", 0xCAFEBABE, 2)
        header += struct.pack(">IIIII", 0x100000C, 0, offset, len(first), 0)
        header += struct.pack(">IIIII", 0x1000007, 0, offset + len(first), len(second), 0)
        ipa = self.fixture()
        with zipfile.ZipFile(ipa, "a") as archive:
            archive.writestr("Payload/Nox.app/Fixture.debug.dylib", header + first + second)
        with self.assertRaisesRegex(ValueError, "LC_CODE_SIGNATURE"):
            inspect_ipa(ipa, "1.2.3", "7", self.root)


class SimulatorReadinessTests(unittest.TestCase):
    # Verbatim tail of run 53122310926/attempt 1 simulator-ready.log (exit 0).
    # Full log SHA256: 0be6264a8237a07e58b56bcf12c1f8c2fb9ee15e2981dca8a31092a24bb1e547.
    FAILED_BOOT_LOG = (
        "[2027-01-01 10:03:15 +0000] Status=2, isTerminal=NO, Elapsed=05:53.\n"
        "\tWaiting on Data Migration\n"
        "\t\tReason:Running plugin com.apple.facetime.migrator (FaceTimeMigrator.migrator)\n"
        "\t\tMigration Elapsed:05:44 seconds\n\n"
        "[2027-01-01 10:03:17 +0000] Status=2, isTerminal=NO, Elapsed=05:55.\n"
        "\tWaiting on Data Migration\n"
        "\t\tReason:Running plugin com.apple.VideosMigrator (TVMigrator.migrator)\n"
        "\t\tMigration Elapsed:05:45 seconds\n\n"
        "[2027-01-01 10:03:18 +0000] Status=3, isTerminal=YES, Elapsed=05:56.\n"
        "\tData Migration Failed\n\n"
    )
    # Observed simctl success format from Stack Overflow answer 56267933.
    # This fixture does not execute a Simulator.
    HEALTHY_BOOT_LOG = (
        "[2019-05-23 03:51:12 +0000] Status=4, isTerminal=NO, Elapsed=00:16.\n"
        "\tWaiting on System App\n\n"
        "[2019-05-23 03:51:12 +0000] Status=4294967295, isTerminal=YES, Elapsed=00:17.\n"
        "\tFinished\n\n"
    )
    RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
    DEVICE_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
    PREEXISTING = "6021438A-F2FE-4FAB-8823-F0743BA54C91"
    CREATED = ("11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222")
    DEVICE_LIST = ["xcrun", "simctl", "list", "devices", "--json"]

    @classmethod
    def initial_enumeration_timeout(cls, output=b"", stderr=b""):
        # Run 53170453989/attempt 1: 60s, exit 124/timed_out, both outputs empty.
        return subprocess.TimeoutExpired(cls.DEVICE_LIST, 60, output=output, stderr=stderr)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="nox-simulator-replay-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "Nox.xcodeproj").mkdir()
        self.invocations = 0

    def document(self, name):
        return json.loads((self.evidence / name).read_text())

    def apple_test_commands(self):
        return [args for args in self.calls if args[0] == "xcodebuild" and args[-1] == "test"]

    def run_ci(self, boots, *, state="Booted", available=True, health=(0, "system = {\n\ttype = system\n}\n"),
               created=CREATED, apple_status=0, runtimes=None, delete_status=0, device_configuration=None, initial_devices=(),
               destinations=None, diagnostic_results=None):
        self.invocations += 1
        self.evidence = self.root / ("evidence-" + str(self.invocations))
        self.evidence.mkdir()
        (self.evidence / "quality-test-inventory.json").write_text(json.dumps([{"class": "FixtureTests", "method": "testRequired"}]))
        self.calls, self.command_options, live, created_ids = [], [], [], []
        initial_devices = list(initial_devices)
        runtime_data = runtimes if runtimes is not None else [{
            "identifier": self.RUNTIME, "isAvailable": True, "supportedDeviceTypes": [
                {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Pro", "name": "iPad Pro"},
                {"identifier": self.DEVICE_TYPE, "name": "iPhone 17"}]}]

        def probe(key, default):
            result = (diagnostic_results or {}).get(key, default)
            if isinstance(result, Exception):
                raise result
            return result

        def response(args):
            args = list(map(str, args))
            self.calls.append(args)
            if args == ["xcode-select", "-p"]:
                return probe("developer_directory", (0, "/Applications/FixtureXcode.app/Contents/Developer\n", ""))
            if args[:2] == ["xcrun", "--find"]:
                return probe(args[-1], (0, "/Applications/FixtureXcode.app/Contents/Developer/usr/bin/" + args[-1] + "\n", ""))
            if args == ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"]:
                return probe("sdk_path", (0, "/Applications/FixtureXcode.app/iphonesimulator.sdk\n", ""))
            if args[:3] == ["xcrun", "xcdevice", "list"]:
                return probe("xcode_devices", (0, json.dumps([{"identifier": udid, "simulator": True,
                    "available": True, "architecture": "arm64"} for udid in live]), ""))
            if args[:4] == ["xcrun", "simctl", "list", "devices"]:
                if not created_ids and initial_devices:
                    result = initial_devices.pop(0)
                    if isinstance(result, Exception):
                        raise result
                    return result
                devices = [{"udid": self.PREEXISTING, "name": "Preinstalled iPhone", "state": "Booted", "isAvailable": True}]
                devices += [{"udid": udid, "name": "Dedicated iPhone", "state": state, "isAvailable": available} for udid in live]
                return 0, json.dumps({"devices": {self.RUNTIME: devices}}), ""
            if args[:4] == ["xcrun", "simctl", "list", "runtimes"]:
                return 0, json.dumps({"runtimes": runtime_data}), ""
            if args[:3] == ["xcrun", "simctl", "create"]:
                self.assertLess(len(created_ids), 2, "Readiness recovery must be bounded")
                self.assertEqual(args[-2:], [self.DEVICE_TYPE, self.RUNTIME])
                udid = created[len(created_ids)]
                created_ids.append(udid)
                live.append(udid)
                return 0, udid + "\n", ""
            if args[:3] == ["xcrun", "simctl", "bootstatus"]:
                self.assertEqual(args[3:], [created_ids[-1], "-b"])
                status, output = boots[len(created_ids) - 1]
                return status, output, ""
            if args[:3] == ["xcrun", "simctl", "spawn"]:
                self.assertEqual(args[3:], [created_ids[-1], "launchctl", "print", "system"])
                return *health, ""
            if args[:2] == ["xcrun", "simctl"] and args[2] in ("shutdown", "delete"):
                self.assertIn(args[3], created_ids)
                self.assertNotEqual(args[3], self.PREEXISTING, "Never clean up an unknown device")
                if args[2] == "delete":
                    if delete_status == 0:
                        live.remove(args[3])
                    return delete_status, "", ""
                return 0, "", ""
            if args[0] == "xcodebuild":
                if "-list" in args:
                    return 0, json.dumps({"project": {"schemes": ["NoxRegressionTests"], "targets": TARGETS}}), ""
                if "-showdestinations" in args:
                    output = 'Available destinations for the "NoxRegressionTests" scheme:\n'
                    output += "\n".join("{ platform:iOS Simulator, arch:arm64, id:" + udid + ", OS:26.5, name:Dedicated iPhone }" for udid in live)
                    if "-configuration" in args:
                        return probe("aligned_destinations", (0, output, ""))
                    if isinstance(destinations, Exception):
                        raise destinations
                    return destinations if destinations is not None else (0, output, "")
                if "-showBuildSettings" in args:
                    if args[args.index("-scheme") + 1] == "NoxRegressionTests":
                        return probe("build_settings", (0, json.dumps([{"target": target, "buildSettings": {
                            "PLATFORM_NAME": "iphonesimulator", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
                            "IPHONEOS_DEPLOYMENT_TARGET": "17.0", "ARCHS": "arm64"}} for target in TARGETS]), ""))
                    return 0, json.dumps([{"target": target, "buildSettings": {"CODE_SIGNING_ALLOWED": "NO",
                        "CODE_SIGNING_REQUIRED": "NO", "CODE_SIGN_IDENTITY": "", "DEVELOPMENT_TEAM": ""}}
                        for target in ("Nox", "NoxShare", "NoxLiveActivity")]), ""
                if args[-1] == "build":
                    return 0, "Synthetic device build response; no Apple execution.\n", ""
                if args[-1] == "test":
                    return apple_status, "Synthetic xcodebuild response; no Apple execution.\n", ""
            if args[:2] == ["xcrun", "xcresulttool"]:
                if "summary" in args:
                    return 0, json.dumps(DeliveryGateTests.counts(4)), ""
                if "tests" in args:
                    return 0, json.dumps({"testNodes": [DeliveryGateTests.bundle(target, "FixtureTests", "testRequired") for target in TARGETS]}), ""
            self.fail("Unexpected external command: " + repr(args))

        def run(args, **options):
            self.command_options.append({"argv": list(args), "timeout": options.get("timeout")})
            status, output, error = response(args)
            return subprocess.CompletedProcess(args, status, output, error)

        def popen(args, **_):
            status, output, _ = response(args)
            process = mock.Mock()
            process.stdout = io.StringIO(output)
            process.communicate.return_value = (output, None)
            process.wait.return_value = status
            return process

        self.console = io.StringIO()
        with mock.patch.object(nox_ci, "ROOT", self.root), mock.patch.object(nox_ci, "EVIDENCE", self.evidence), \
                mock.patch.object(sys, "argv", ["nox_ci.py", "tests", "--project", "Nox.xcodeproj", "--scheme", "NoxRegressionTests"]), \
                mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "GITHUB_RUN_ID": "53122310926", "GITHUB_RUN_ATTEMPT": "1"}), \
                mock.patch.object(nox_ci.subprocess, "run", side_effect=run), \
                mock.patch.object(nox_ci.subprocess, "Popen", side_effect=popen), \
                redirect_stdout(self.console), redirect_stderr(self.console):
            nox_ci.main()
            if device_configuration:
                (self.evidence / "context.json").write_text(json.dumps({"version": "1.2.3", "build_number": "7", "configuration": device_configuration}))
                with mock.patch.object(sys, "argv", ["nox_ci.py", "build"]):
                    nox_ci.main()

    def test_active_arch_is_scoped_to_full_simulator_scheme_command(self):
        for selected, configuration in zip(self.CREATED, ("Debug", "Release")):
            with self.subTest(selected=selected, configuration=configuration):
                self.run_ci([(0, self.HEALTHY_BOOT_LOG)], created=(selected,), device_configuration=configuration)
                self.assertEqual(self.apple_test_commands(), [[
                    "xcodebuild", "-project", str(self.root / "Nox.xcodeproj"), "-scheme", "NoxRegressionTests",
                    "-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + selected,
                    "-derivedDataPath", str(self.root / "build/TestDerivedData"),
                    "-resultBundlePath", str(self.evidence / "NoxKitTests.xcresult"),
                    "-parallel-testing-enabled", "NO", "ONLY_ACTIVE_ARCH=YES", "CODE_SIGNING_ALLOWED=NO",
                    "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM=", "test"]])
                device = ["xcodebuild", "-project", "Nox.xcodeproj", "-scheme", "Nox", "-sdk", "iphoneos",
                          "-configuration", configuration, "-destination", "generic/platform=iOS",
                          "-derivedDataPath", str(self.root / "build/DerivedData"),
                          "MARKETING_VERSION=1.2.3", "CURRENT_PROJECT_VERSION=7", "CODE_SIGNING_ALLOWED=NO",
                          "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM="]
                self.assertEqual([args for args in self.calls if args[0] == "xcodebuild" and "-sdk" in args], [
                    [*device, "-showBuildSettings", "-json"],
                    [*device, "-resultBundlePath", str(self.evidence / "DeviceBuild.xcresult"), "build"]])

    def test_initial_enumeration_timeout_retries_once_and_preserves_both_results(self):
        current = {"devices": {self.RUNTIME: [{"udid": self.PREEXISTING}]}}
        self.run_ci([(0, self.HEALTHY_BOOT_LOG)], initial_devices=(
            self.initial_enumeration_timeout(), (0, json.dumps(current), "")))
        report = self.document("simulator-enumeration.json")
        self.assertEqual(report["status"], "passed")
        self.assertTrue(report["recovered"])
        self.assertEqual(report["max_attempts"], 2)
        self.assertEqual(report["authoritative_command"], "simulators-retry-command.json")
        self.assertEqual([item["decision"] for item in report["attempts"]],
                         ["retry_once_after_timeout", "accept_current_valid_enumeration"])
        first, second = [self.document(name + "-command.json") for name in ("simulators", "simulators-retry")]
        self.assertEqual((first["exit_code"], first["timed_out"], first["timeout_seconds"]), (124, True, 60))
        self.assertEqual((second["exit_code"], second["timed_out"], second["timeout_seconds"]), (0, False, 60))
        for name, facts, attempt in zip(("simulators", "simulators-retry"), (first, second), report["attempts"]):
            self.assertEqual(facts["argv"], self.DEVICE_LIST)
            self.assertEqual(attempt["finished_at_utc"], facts["utc"])
            self.assertLessEqual(attempt["started_at_utc"], facts["utc"])
            self.assertEqual(attempt["command_evidence"], name + "-command.json")
            self.assertTrue((self.evidence / attempt["stdout"]).is_file())
            self.assertTrue((self.evidence / attempt["stderr"]).is_file())
        self.assertEqual((self.evidence / "simulators.stdout").read_bytes(), b"")
        self.assertEqual((self.evidence / "simulators.stderr").read_bytes(), b"")
        self.assertEqual(json.loads((self.evidence / "simulators-retry.stdout").read_text()), current)
        self.assertEqual(self.document("simulators.json"), current)
        self.assertEqual(self.calls[1:4], [self.DEVICE_LIST, self.DEVICE_LIST, ["xcrun", "simctl", "list", "runtimes", "--json"]])
        self.assertEqual([item["timeout"] for item in self.command_options if item["argv"] == self.DEVICE_LIST], [60, 60, 60])
        readiness = self.document("simulator-readiness.json")
        self.assertTrue(readiness["attempts"][0]["bootstatus"]["accepted"])
        self.assertEqual(readiness["attempts"][0]["health"]["exit_code"], 0)
        self.assertIn("platform=iOS Simulator,id=" + self.CREATED[0], self.apple_test_commands()[0])

    def test_initial_enumeration_recovery_exhaustion_blocks_before_device_ownership(self):
        retries = [self.initial_enumeration_timeout(),
                   self.initial_enumeration_timeout(b"retry partial\n", b"retry stalled\n"),
                   (1, "retry failed\n", "retry error\n")]
        for retry in retries:
            with self.subTest(retry=retry), self.assertRaises(ValueError):
                self.run_ci([], initial_devices=(self.initial_enumeration_timeout(), retry))
            report = self.document("simulator-enumeration.json")
            self.assertEqual(report["status"], "failed")
            self.assertEqual([item["decision"] for item in report["attempts"]], ["retry_once_after_timeout", "fail"])
            self.assertEqual([args for args in self.calls if args[:2] == ["xcrun", "simctl"]], [self.DEVICE_LIST] * 2)
            self.assertEqual((self.evidence / "simulators.stdout").read_bytes(), b"")
            self.assertEqual((self.evidence / "simulators.stderr").read_bytes(), b"")
            expected = (retry.stdout or b"", retry.stderr or b"") if isinstance(retry, subprocess.TimeoutExpired) else (retry[1].encode(), retry[2].encode())
            self.assertEqual(((self.evidence / "simulators-retry.stdout").read_bytes(),
                              (self.evidence / "simulators-retry.stderr").read_bytes()), expected)
            self.assertFalse((self.evidence / "simulators.json").exists())
            self.assertFalse((self.evidence / "simulator-readiness.json").exists())
            self.assertFalse((self.evidence / "test-execution.json").exists())
            self.assertFalse(self.apple_test_commands())

    def test_invalid_initial_enumeration_never_becomes_an_empty_or_cached_device_list(self):
        invalid = ["", "not json", "null", "[]", "{}", '{"devices": []}',
                   json.dumps({"devices": {self.RUNTIME: {}}}),
                   *[json.dumps({"devices": {self.RUNTIME: [device]}}) for device in
                     (None, {}, {"udid": 1}, {"udid": "not-a-uuid"})]]
        for retrying in (False, True):
            for output in invalid:
                responses = ([self.initial_enumeration_timeout()] if retrying else []) + [(0, output, "")]
                with self.subTest(retrying=retrying, output=output), self.assertRaises(ValueError):
                    self.run_ci([], initial_devices=responses)
                report = self.document("simulator-enumeration.json")
                self.assertEqual(report["status"], "failed")
                self.assertEqual(len(report["attempts"]), 2 if retrying else 1)
                self.assertEqual(report["attempts"][-1]["decision"], "fail")
                self.assertEqual([args for args in self.calls if args[:2] == ["xcrun", "simctl"]], [self.DEVICE_LIST] * len(responses))
                self.assertFalse((self.evidence / "simulators.json").exists())
                self.assertFalse((self.evidence / "simulator-readiness.json").exists())
                self.assertFalse(self.apple_test_commands())

    def test_initial_enumeration_non_timeout_failure_has_no_recovery(self):
        for result in ((124, "", ""), (1, "", "list error\n"), FileNotFoundError("xcrun unavailable")):
            with self.subTest(result=result), self.assertRaises((ValueError, OSError)):
                self.run_ci([], initial_devices=(result,))
            report = self.document("simulator-enumeration.json")
            self.assertEqual(report["status"], "failed")
            self.assertEqual(len(report["attempts"]), 1)
            self.assertEqual(report["attempts"][0]["decision"], "fail")
            self.assertEqual([args for args in self.calls if args[:2] == ["xcrun", "simctl"]], [self.DEVICE_LIST])
            self.assertFalse(self.apple_test_commands())
            self.assertFalse((self.evidence / "simulator-readiness.json").exists())

    def test_recovered_initial_enumeration_still_requires_all_device_health_gates(self):
        for boot, kwargs in ((self.FAILED_BOOT_LOG, {}), (self.HEALTHY_BOOT_LOG, {"health": (1, "")})):
            with self.subTest(boot=boot, kwargs=kwargs), self.assertRaisesRegex(ValueError, "Both dedicated Simulator readiness attempts failed"):
                self.run_ci([(0, boot)] * 2, initial_devices=(self.initial_enumeration_timeout(),), **kwargs)
            self.assertEqual(self.document("simulator-enumeration.json")["status"], "passed")
            readiness = self.document("simulator-readiness.json")
            self.assertEqual(readiness["status"], "failed")
            self.assertEqual(len(readiness["attempts"]), 2)
            self.assertTrue(readiness["cleanup_complete"])
            self.assertFalse(self.apple_test_commands())

    def test_exit_zero_terminal_failure_blocks_the_production_test_entry(self):
        with self.assertRaisesRegex(ValueError, "Both dedicated Simulator readiness attempts failed"):
            self.run_ci([(0, self.FAILED_BOOT_LOG)] * 2)
        report = self.document("simulator-readiness.json")
        self.assertEqual(report["status"], "failed")
        self.assertTrue(report["cleanup_complete"])
        self.assertEqual(len(report["attempts"]), 2)
        for attempt in report["attempts"]:
            self.assertEqual(attempt["status"], "failed")
            self.assertEqual(attempt["bootstatus"]["exit_code"], 0)
            self.assertTrue(attempt["bootstatus"]["failure_detected"])
            self.assertEqual((self.evidence / (attempt["prefix"] + "-ready.log")).read_text(), self.FAILED_BOOT_LOG)
            self.assertEqual(self.document(attempt["prefix"] + "-ready-command.json")["exit_code"], 0)
        self.assertFalse(self.apple_test_commands())
        self.assertFalse(any("-showdestinations" in args for args in self.calls))
        self.assertFalse((self.evidence / "test-execution.json").exists())
        self.assertFalse((self.evidence / "test-report.json").exists())

    def test_healthy_terminal_state_and_launchd_probe_allow_exact_destination(self):
        for log in (self.HEALTHY_BOOT_LOG, self.HEALTHY_BOOT_LOG.replace("\n", "\r\n")):
            with self.subTest(crlf="\r" in log):
                self.run_ci([(0, log)])
                enumeration = self.document("simulator-enumeration.json")
                self.assertFalse(enumeration["recovered"])
                self.assertEqual(len(enumeration["attempts"]), 1)
                report = self.document("simulator-readiness.json")
                self.assertEqual((report["status"], report["phase"], report["core_simulator_status"]), ("ready", "prepared", "ready"))
                self.assertEqual(report["scheme_destination"]["status"], "passed")
                self.assertTrue(report["scheme_destination"]["eligible"])
                self.assertFalse((self.evidence / "simulator-destination-diagnostics.json").exists())
                self.assertEqual(report["selected_udid"], self.CREATED[0])
                self.assertEqual(len(report["attempts"]), 1)
                self.assertTrue(report["cleanup_complete"])
                self.assertEqual(self.document("test-report.json")["status"], "passed")
                tests = self.apple_test_commands()
                self.assertEqual(len(tests), 1)
                self.assertEqual(tests[0][tests[0].index("-destination") + 1], "platform=iOS Simulator,id=" + self.CREATED[0])
                health = next(args for args in self.calls if args[:3] == ["xcrun", "simctl", "spawn"])
                self.assertLess(self.calls.index(health), self.calls.index(tests[0]))

    def test_missing_destination_keeps_failure_even_when_aligned_diagnostic_finds_it(self):
        # Run 53207526708/attempt 1 showed this placeholder without concrete Simulators.
        output = ('Available destinations for the "NoxRegressionTests" scheme:\n'
                  '{ platform:iOS Simulator, id:dvtdevice-DVTiOSDeviceSimulatorPlaceholder-iphonesimulator:placeholder, name:Any iOS Simulator Device }\n')
        with self.assertRaisesRegex(ValueError, "Ready dedicated Simulator is not a destination for this scheme"):
            self.run_ci([(0, self.HEALTHY_BOOT_LOG)], destinations=(0, output, ""))
        readiness = self.document("simulator-readiness.json")
        self.assertEqual((readiness["status"], readiness["phase"], readiness["core_simulator_status"]),
                         ("failed", "scheme_destination", "ready"))
        self.assertEqual(readiness["scheme_destination"]["status"], "failed")
        self.assertFalse(readiness["scheme_destination"]["eligible"])
        self.assertEqual((self.evidence / "test-destinations.stdout").read_text(), output)
        self.assertFalse(self.apple_test_commands())
        self.assertFalse((self.evidence / "test-destination.json").exists())
        report = self.document("simulator-destination-diagnostics.json")
        self.assertEqual(report["primary_error"], readiness["error"])
        self.assertTrue(report["gate_remains_failed"])
        self.assertEqual(len(report["commands"]), 7)
        facts = [self.document(item["command_evidence"]) for item in report["commands"]]
        self.assertEqual(sum(item["timeout_seconds"] for item in facts), report["maximum_command_seconds"])
        self.assertTrue(all(0 < item["timeout_seconds"] <= 60 for item in facts))
        aligned = next(item for item in report["commands"] if item["name"] == "destination-aligned")
        self.assertTrue(aligned["destination_facts"]["eligible"], "Later visibility is secondary evidence, never recovery")
        expected = report["planned_test_argv"][:-1]
        for option in ("-destination", "-resultBundlePath"):
            index = expected.index(option)
            del expected[index:index + 2]
        actual = self.document("destination-aligned-command.json")["argv"]
        self.assertEqual(actual, [*expected, "-showdestinations"])
        self.assertNotIn("-sdk", actual)
        settings = self.document("destination-build-settings-command.json")["argv"]
        self.assertEqual(settings, [*expected, "-destination", "platform=iOS Simulator,id=" + self.CREATED[0], "-showBuildSettings", "-json"])
        self.assertEqual(len([args for args in self.calls if "-showdestinations" in args]), 2)
        self.assertEqual(len([args for args in self.calls if args[:3] == ["xcrun", "simctl", "create"]]), 1)
        self.assertEqual([args[3] for args in self.calls if args[:3] == ["xcrun", "simctl", "delete"]], [self.CREATED[0]])
        self.assertTrue(readiness["cleanup_complete"])

    def test_ineligible_error_mentions_wrong_platform_and_partial_uuid_never_qualify(self):
        available = 'Available destinations for the "NoxRegressionTests" scheme:\n'
        ineligible = 'Ineligible destinations for the "NoxRegressionTests" scheme:\n'
        udid = self.CREATED[0]
        cases = [ineligible + '{ platform:iOS Simulator, id:' + udid + ', error:Unavailable }',
                 available + '{ platform:iOS Simulator, id:other, error:Missing ' + udid + ' }',
                 available + '{ platform:macOS, id:' + udid + ', name:Wrong platform }',
                 available + '{ platform:iOS Simulator, id:' + udid + '-suffix, name:Partial ID }',
                 available + '{ platform:iOS Simulator, id:' + udid + ', error:Unavailable }', udid]
        for output in cases:
            with self.subTest(output=output), self.assertRaisesRegex(ValueError, "Ready dedicated Simulator is not a destination"):
                self.run_ci([(0, self.HEALTHY_BOOT_LOG)], destinations=(0, output, ""))
            report = self.document("simulator-readiness.json")
            self.assertFalse(report["scheme_destination"]["eligible"])
            self.assertTrue(report["scheme_destination"]["selected_uuid_mentioned"])
            self.assertFalse(self.apple_test_commands())
            self.assertTrue(report["cleanup_complete"])

    def test_destination_diagnostics_record_tool_timeout_and_parse_failures_without_masking_primary(self):
        results = {"developer_directory": FileNotFoundError("missing diagnostic tool"),
                   "xcodebuild": (1, "partial path\n", "path error\n"),
                   "sdk_path": subprocess.TimeoutExpired(["xcrun"], 10, output=b"partial SDK\n"),
                   "xcode_devices": (0, "not JSON\n", ""),
                   "aligned_destinations": subprocess.TimeoutExpired(["xcodebuild"], 60, output=b"partial destinations\n"),
                   "build_settings": (65, "", "No matching destination\n")}
        with self.assertRaisesRegex(ValueError, "Ready dedicated Simulator is not a destination for this scheme"):
            self.run_ci([(0, self.HEALTHY_BOOT_LOG)], destinations=(0, "No concrete destination\n", ""), diagnostic_results=results)
        report = self.document("simulator-destination-diagnostics.json")
        self.assertEqual((report["status"], len(report["commands"])), ("complete", 7))
        self.assertIsNone(self.document("destination-xcode-select-command.json")["exit_code"])
        for name in ("destination-sdk-path", "destination-aligned"):
            self.assertEqual(self.document(name + "-command.json")["exit_code"], 124)
            self.assertTrue(self.document(name + "-command.json")["timed_out"])
        malformed = next(item for item in report["commands"] if item["name"] == "destination-xcode-devices")
        self.assertIn("JSONDecodeError", malformed["diagnostic_error"])
        self.assertEqual(self.document("destination-build-settings-command.json")["exit_code"], 65)
        self.assertEqual((self.evidence / "destination-aligned.stdout").read_text(), "partial destinations\n")
        self.assertTrue(self.document("simulator-readiness.json")["cleanup_complete"])
        self.assertFalse(self.apple_test_commands())

    def test_diagnostic_collector_error_preserves_destination_failure_and_owned_cleanup(self):
        with mock.patch.object(nox_ci, "simulator_destination_diagnostics", side_effect=OSError("diagnostic write failed")), \
                self.assertRaisesRegex(ValueError, "Ready dedicated Simulator is not a destination for this scheme"):
            self.run_ci([(0, self.HEALTHY_BOOT_LOG)], destinations=(0, "No destination\n", ""))
        report = self.document("simulator-readiness.json")
        self.assertEqual(report["status"], "failed")
        self.assertIn("diagnostic write failed", report["diagnostics_error"])
        self.assertTrue(report["cleanup_complete"])
        self.assertFalse(self.apple_test_commands())

    def test_original_destination_command_timeout_is_preserved_as_first_failure(self):
        timeout = subprocess.TimeoutExpired(["xcodebuild"], 60, output=b"partial original list\n", stderr=b"original timeout\n")
        with self.assertRaisesRegex(ValueError, "Command test-destinations failed with exit code 124"):
            self.run_ci([(0, self.HEALTHY_BOOT_LOG)], destinations=timeout)
        report = self.document("simulator-readiness.json")
        self.assertEqual((report["status"], report["core_simulator_status"]), ("failed", "ready"))
        self.assertEqual(report["scheme_destination"]["status"], "failed")
        self.assertTrue(self.document("test-destinations-command.json")["timed_out"])
        self.assertEqual((self.evidence / "test-destinations.stdout").read_text(), "partial original list\n")
        self.assertEqual(self.document("simulator-destination-diagnostics.json")["primary_error"], report["error"])
        self.assertTrue(report["cleanup_complete"])
        self.assertFalse(self.apple_test_commands())

    def test_single_fresh_replacement_preserves_failure_and_only_tests_healthy_device(self):
        self.run_ci([(0, self.FAILED_BOOT_LOG), (0, self.HEALTHY_BOOT_LOG)])
        report = self.document("simulator-readiness.json")
        self.assertEqual([item["status"] for item in report["attempts"]], ["failed", "ready"])
        self.assertEqual(report["selected_udid"], self.CREATED[1])
        tests = self.apple_test_commands()
        self.assertEqual(len(tests), 1)
        self.assertIn("platform=iOS Simulator,id=" + self.CREATED[1], tests[0])
        first_delete = ["xcrun", "simctl", "delete", self.CREATED[0]]
        second_boot = ["xcrun", "simctl", "bootstatus", self.CREATED[1], "-b"]
        self.assertLess(self.calls.index(first_delete), self.calls.index(second_boot))
        self.assertLess(self.calls.index(second_boot), self.calls.index(tests[0]))
        self.assertEqual(self.document("simulator-1-ready-command.json")["exit_code"], 0)
        self.assertEqual(self.document("simulator-2-ready-command.json")["timeout_seconds"], 600)

    def test_nonzero_exit_incomplete_or_unknown_readiness_never_runs_tests(self):
        bad_results = [(1, self.HEALTHY_BOOT_LOG), (0, "Device already booted, nothing to do.\n"),
                       (0, "Booted\nFinished\n"), (0, self.HEALTHY_BOOT_LOG.replace("\tFinished\n\n", "")),
                       (0, self.HEALTHY_BOOT_LOG.replace("Status=4294967295", "Status=7")),
                       (0, self.HEALTHY_BOOT_LOG.replace("isTerminal=YES", "isTerminal=NO")),
                       (0, self.FAILED_BOOT_LOG + self.HEALTHY_BOOT_LOG)]
        for result in bad_results:
            with self.subTest(result=result), self.assertRaises(ValueError):
                self.run_ci([result] * 2)
            self.assertFalse(self.apple_test_commands())
            self.assertEqual(len(self.document("simulator-readiness.json")["attempts"]), 2)

    def test_terminal_success_still_requires_booted_available_device_and_healthy_launchd(self):
        for kwargs in ({"state": "Shutdown"}, {"available": False}, {"health": (1, "system = {\n}\n")},
                       {"health": (0, "")}):
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                self.run_ci([(0, self.HEALTHY_BOOT_LOG)] * 2, **kwargs)
            self.assertFalse(self.apple_test_commands())
            self.assertTrue(self.document("simulator-readiness.json")["cleanup_complete"])

    def test_runtime_selection_uses_available_runtime_supported_types(self):
        valid = {"identifier": self.RUNTIME, "isAvailable": True, "supportedDeviceTypes": [{"name": "iPhone 17", "identifier": self.DEVICE_TYPE}]}
        unavailable = dict(valid, identifier="com.apple.CoreSimulator.SimRuntime.iOS-99-0", isAvailable=False)
        too_old = dict(valid, identifier="com.apple.CoreSimulator.SimRuntime.iOS-16-4")
        non_ios = dict(valid, identifier="com.apple.CoreSimulator.SimRuntime.tvOS-99-0")
        self.run_ci([(0, self.HEALTHY_BOOT_LOG)], runtimes=[unavailable, too_old, non_ios, valid])
        selection = self.document("simulator-selection.json")
        self.assertEqual(selection["runtime"]["identifier"], self.RUNTIME)
        self.assertEqual(selection["device_type"]["identifier"], self.DEVICE_TYPE)
        with self.assertRaisesRegex(ValueError, "No available iOS 17"):
            self.run_ci([], runtimes=[unavailable, too_old, non_ios])
        self.assertFalse(any(args[:3] == ["xcrun", "simctl", "create"] for args in self.calls))

    def test_preexisting_or_invalid_create_response_is_never_cleaned_up(self):
        for returned in (self.PREEXISTING, "not-a-uuid"):
            with self.subTest(returned=returned), self.assertRaises(ValueError):
                self.run_ci([], created=(returned,))
            self.assertFalse(any(args[:3] in (["xcrun", "simctl", "delete"], ["xcrun", "simctl", "shutdown"]) for args in self.calls))
            self.assertFalse(self.apple_test_commands())

    def test_test_failure_keeps_xcresult_extraction_and_cleans_only_owned_device(self):
        with self.assertRaisesRegex(ValueError, "xcodebuild test failed \(65\)"):
            self.run_ci([(0, self.HEALTHY_BOOT_LOG)], apple_status=65)
        self.assertEqual(self.document("test-execution.json")["xcodebuild_exit_code"], 65)
        self.assertTrue((self.evidence / "xcresult-summary.json").exists())
        self.assertTrue((self.evidence / "xcresult-tests.json").exists())
        self.assertTrue(self.document("simulator-readiness.json")["cleanup_complete"])
        self.assertEqual([args[3] for args in self.calls if args[:3] == ["xcrun", "simctl", "delete"]], [self.CREATED[0]])

    def test_cleanup_failure_stops_recovery_without_repeated_delete(self):
        with self.assertRaisesRegex(ValueError, "Cannot remove failed dedicated Simulator"):
            self.run_ci([(0, self.FAILED_BOOT_LOG)], delete_status=1)
        report = self.document("simulator-readiness.json")
        self.assertFalse(report["cleanup_complete"])
        self.assertEqual(report["unremoved_owned_udids"], [self.CREATED[0]])
        self.assertEqual(len(report["attempts"]), 1)
        self.assertEqual(len([args for args in self.calls if args[:3] == ["xcrun", "simctl", "delete"]]), 1)
        self.assertFalse(self.apple_test_commands())

    def test_stream_timeout_preserves_partial_log_and_command_facts(self):
        evidence = self.root / "timeout-evidence"
        process = mock.Mock()
        process.communicate.side_effect = [subprocess.TimeoutExpired(["xcrun"], 600), (self.FAILED_BOOT_LOG, None)]
        with mock.patch.object(nox_ci, "EVIDENCE", evidence), mock.patch.object(nox_ci.subprocess, "Popen", return_value=process), redirect_stdout(io.StringIO()):
            status, output = nox_ci.command(["xcrun", "simctl", "bootstatus", self.CREATED[0], "-b"], "boot-timeout", stream=True, timeout=600)
        self.assertEqual((status, output), (124, self.FAILED_BOOT_LOG))
        process.kill.assert_called_once()
        self.assertEqual((evidence / "boot-timeout.log").read_text(), self.FAILED_BOOT_LOG)
        facts = json.loads((evidence / "boot-timeout-command.json").read_text())
        self.assertTrue(facts["timed_out"])
        self.assertEqual(facts["timeout_seconds"], 600)
        self.assertEqual(facts["exit_code"], 124)

    def test_nonstream_timeout_preserves_stdout_stderr_and_command_facts(self):
        evidence = self.root / "probe-timeout-evidence"
        error = subprocess.TimeoutExpired(["xcrun"], 60, output=b"partial output\n", stderr=b"probe stalled\n")
        with mock.patch.object(nox_ci, "EVIDENCE", evidence), mock.patch.object(nox_ci.subprocess, "run", side_effect=error), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            status, output = nox_ci.command(["xcrun", "simctl", "spawn", self.CREATED[0], "launchctl", "print", "system"], "probe-timeout", timeout=60)
        self.assertEqual((status, output), (124, "partial output\n"))
        self.assertEqual((evidence / "probe-timeout.stderr").read_text(), "probe stalled\n")
        self.assertTrue(json.loads((evidence / "probe-timeout-command.json").read_text())["timed_out"])


if __name__ == "__main__":
    unittest.main()
