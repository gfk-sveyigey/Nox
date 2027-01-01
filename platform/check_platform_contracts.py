#!/usr/bin/env python3
"""Host-only checks of production configuration; no builds or mutations."""
from pathlib import Path
import json
import plistlib
import re
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]


def parse_openstep(source):
    pattern = re.compile(r'\s+|//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|[{}()=;,]|[^\s{}()=;,"]+', re.S)
    tokens = [m.group() for m in pattern.finditer(source)
              if not m.group().isspace() and not m.group().startswith(("//", "/*"))]
    cursor = 0

    def consume(expected=None):
        nonlocal cursor
        token = tokens[cursor]
        cursor += 1
        if expected is not None and token != expected:
            raise ValueError(f"Expected {expected}, got {token}")
        return token

    def value():
        token = consume()
        if token == "{":
            result = {}
            while tokens[cursor] != "}":
                key = consume()
                consume("=")
                if key in result:
                    raise ValueError(f"Duplicate key {key}")
                result[key] = value()
                consume(";")
            consume("}")
            return result
        if token == "(":
            result = []
            while tokens[cursor] != ")":
                result.append(value())
                if tokens[cursor] != ")":
                    consume(",")
            consume(")")
            return result
        return json.loads(token) if token.startswith('"') else token

    parsed = value()
    if cursor != len(tokens):
        raise ValueError("Trailing project tokens")
    return parsed


EXPECTED = {
    "NoxQualityRegressionTests": {"NoxCore", "NoxDownload", "NoxState", "NoxParsing"},
    "NoxDownloadRegressionTests": {"NoxCore", "NoxDownload", "NoxState"},
    "NoxBrowserRegressionTests": {"NoxCore", "NoxParsing", "NoxBrowser"},
    "NoxPlatformRegressionTests": {"NoxActivity", "NoxKeepAlive", "NoxCore", "NoxParsing"},
}


class PlatformContracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.project = parse_openstep((ROOT / "Nox.xcodeproj/project.pbxproj").read_text())
        cls.objects = cls.project["objects"]

    def test_project_references_resolve(self):
        def visit(value):
            if isinstance(value, dict):
                for item in value.values():
                    visit(item)
            elif isinstance(value, list):
                for item in value:
                    visit(item)
            elif re.fullmatch(r"[A-Z0-9]{24}", value):
                self.assertIn(value, self.objects)
        visit(self.project)

    def test_regression_targets_use_live_source_directories_and_package_products(self):
        targets = {obj["name"]: obj for obj in self.objects.values() if obj.get("isa") == "PBXNativeTarget"}
        for name, dependencies in EXPECTED.items():
            target = targets[name]
            self.assertEqual(target["productType"], "com.apple.product-type.bundle.unit-test")
            groups = [self.objects[key] for key in target["fileSystemSynchronizedGroups"]]
            self.assertEqual([group["path"] for group in groups], ["NoxKit/Tests/" + name])
            self.assertTrue((ROOT / groups[0]["path"]).is_dir())
            self.assertEqual({self.objects[key]["productName"] for key in target["packageProductDependencies"]}, dependencies)
            manifest = (ROOT / "NoxKit/Package.swift").read_text()
            self.assertRegex(manifest, r'name:\s*"' + name + r'"[\s\S]*?path:\s*"Tests/' + name + r'"')

    def test_shared_schemes_resolve_exact_targets(self):
        names = list(EXPECTED)
        for name in names + ["NoxRegressionTests"]:
            scheme = ET.parse(ROOT / "Nox.xcodeproj/xcshareddata/xcschemes" / (name + ".xcscheme"))
            actual = []
            for ref in scheme.findall("./TestAction/Testables/TestableReference/BuildableReference"):
                target = self.objects[ref.attrib["BlueprintIdentifier"]]
                self.assertEqual(ref.attrib["BlueprintName"], target["name"])
                self.assertEqual(ref.attrib["BuildableName"], self.objects[target["productReference"]]["path"])
                actual.append(target["name"])
            self.assertEqual(actual, names if name == "NoxRegressionTests" else [name])

    def test_platform_routes_compile_the_actual_app_entry_and_coordinator_sources(self):
        target = next(obj for obj in self.objects.values()
                      if obj.get("name") == "NoxPlatformRegressionTests" and obj.get("isa") == "PBXNativeTarget")
        sources = next(self.objects[key] for key in target["buildPhases"]
                       if self.objects[key]["isa"] == "PBXSourcesBuildPhase")
        references = [self.objects[self.objects[key]["fileRef"]] for key in sources["files"]]
        self.assertEqual({ref["path"] for ref in references}, {
            "Nox/IncomingURLRouter.swift", "Nox/SharedPluginInbox.swift", "Nox/PluginImportCoordinator.swift"
        })
        for reference in references:
            self.assertEqual(reference["sourceTree"], "SOURCE_ROOT")
            self.assertTrue((ROOT / reference["path"]).is_file())
        # SwiftPM cannot compile app-target sources outside the package root.
        # This suite must be discovered by the existing native Xcode scheme.
        self.assertTrue((ROOT / "NoxKit/Tests/NoxPlatformRegressionTests/IncomingURLRoutingTests.swift").is_file())

    def test_share_remains_extension_safe_and_links_transport_contract(self):
        target = next(obj for obj in self.objects.values() if obj.get("name") == "NoxShare" and obj.get("isa") == "PBXNativeTarget")
        for key in self.objects[target["buildConfigurationList"]]["buildConfigurations"]:
            self.assertEqual(self.objects[key]["buildSettings"]["APPLICATION_EXTENSION_API_ONLY"], "YES")
        self.assertIn("NoxActivity", [self.objects[key]["productName"] for key in target["packageProductDependencies"]])
        source = (ROOT / "NoxShare/ShareViewController.swift").read_text()
        self.assertNotIn("UIApplication", source)
        self.assertNotIn("openUsingResponderChain", source)
        self.assertNotIn("data.first", source)
        self.assertIn("extensionContext.open", source)

    def test_pip_uses_public_sample_buffer_without_private_hooks(self):
        source = (ROOT / "NoxKit/Sources/NoxKeepAlive/PictureInPictureKeepAlive.swift").read_text()
        self.assertIn("sampleBufferDisplayLayer: displayLayer, playbackDelegate: self", source)
        self.assertNotIn("activeVideoCallSourceView", source)
        for path in (ROOT / "NoxKit/Sources/NoxKeepAlive").glob("*.swift"):
            for forbidden in ["setValue(", "NSSelectorFromString", "unsafeBitCast", "import ObjectiveC",
                              "method_setImplementation", "class_replaceMethod", "pegasusProxy"]:
                self.assertNotIn(forbidden, path.read_text(), str(path))

    def test_plist_background_and_group_declarations(self):
        info = plistlib.loads((ROOT / "Info.plist").read_bytes())
        self.assertEqual(set(info["BGTaskSchedulerPermittedIdentifiers"]),
                         {"com.aholic.nox.refresh", "com.aholic.nox.processing", "com.aholic.nox.continued-processing.*"})
        for name in ["Nox.entitlements", "NoxShare.entitlements"]:
            self.assertEqual(plistlib.loads((ROOT / name).read_bytes())["com.apple.security.application-groups"], ["group.com.aholic.nox"])
        for name in ["NoxShare-Info.plist", "NoxLiveActivity-Info.plist"]:
            plistlib.loads((ROOT / name).read_bytes())

    def test_lifecycle_assembly_uses_locked_contracts(self):
        app = (ROOT / "Nox/NoxApp.swift").read_text()
        start = app.index("handleEventsForBackgroundURLSession")
        body = app[start:app.index("    func application(", start)]
        self.assertLess(body.index("BackgroundSessionEvents.shared.store"), body.index("AppServices.shared"))
        services = (ROOT / "Nox/AppServices.swift").read_text()
        self.assertIn("await downloadManager.attachBackgroundSession(identifier: identifier)", services)
        self.assertIn("guard let manager else { return false }", services)
        self.assertIn("return manager.revokeCredentials()", services)
        self.assertIn("await manager.performBackgroundRecoveryAndWait()", (ROOT / "Nox/BackgroundRecovery.swift").read_text())
        view = (ROOT / "Nox/ContentView.swift").read_text()
        self.assertEqual(view.count("pluginImport.updateScenePhase("), 2)
        self.assertIn("title: Text(confirmation.title)", view)
        self.assertIn("Text(confirmation.confirmButtonTitle)", view)

    def test_disclosures_cover_current_manifest_and_existing_languages(self):
        manifest = json.loads((ROOT / "browser-p1-verification/localization-keys.json").read_text())
        catalog = json.loads((ROOT / manifest["catalog"]).read_text())
        info = plistlib.loads((ROOT / "Info.plist").read_bytes())
        self.assertEqual(catalog["sourceLanguage"], manifest["sourceLanguage"])
        languages = set(info["CFBundleLocalizations"]) - {catalog["sourceLanguage"]}
        placeholders = r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?[a-zA-Z@%]"
        licenses = (ROOT / "Nox/Views/Settings/LicensesView.swift").read_text()
        keys = set(manifest["keys"]) | set(re.findall(r'\bL\("([^"\n]+)"\)', licenses))
        for key in keys:
            translations = catalog["strings"][key]["localizations"]
            self.assertEqual(set(translations), languages, key)
            for translation in translations.values():
                unit = translation["stringUnit"]
                self.assertEqual(unit["state"], "translated", key)
                self.assertTrue(unit["value"].strip(), key)
                self.assertEqual(sorted(re.findall(placeholders, key)),
                                 sorted(re.findall(placeholders, unit["value"])), key)


if __name__ == "__main__":
    unittest.main(verbosity=2)
