"""Synthetic gate regressions. They do not substitute for Apple execution."""
import copy
from pathlib import Path
import plistlib
import struct
import tempfile
import unittest
import zipfile

from checks import QUALITY_TARGET, inspect_ipa, macho, validate_settings, validate_tests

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


if __name__ == "__main__":
    unittest.main()
