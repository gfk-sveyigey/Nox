"""Portable, fail-closed checks used by the Apple CI and artifact review."""
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import struct
import zipfile
import stat

from xcresult import QUALITY_TARGET, validate_tests


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def inventory(root):
    result = []
    for path in sorted((root / "NoxKit/Tests/NoxQualityRegressionTests").glob("*.swift")):
        text = path.read_text()
        classes = re.findall(r"final class (\w+)\s*:\s*XCTestCase", text)
        methods = re.findall(r"\bfunc (test\w+)\s*\(", text)
        require(len(classes) == 1 and methods, f"No unambiguous XCTest inventory: {path}")
        for name in methods:
            result.append({"target": QUALITY_TARGET, "class": classes[0], "method": name,
                           "file": str(path.relative_to(root)), "source_sha256": sha256(path.read_bytes())})
    require(result, "The required quality test inventory is empty")
    return result


def validate_settings(entries):
    required = {"Nox", "NoxShare", "NoxLiveActivity"}
    verified = {}
    for entry in entries:
        target = entry.get("target")
        if target not in required:
            continue
        values = entry["buildSettings"]
        require(values.get("CODE_SIGNING_ALLOWED") == "NO", f"{target}: CODE_SIGNING_ALLOWED is not NO")
        require(values.get("CODE_SIGNING_REQUIRED") == "NO", f"{target}: CODE_SIGNING_REQUIRED is not NO")
        for key in ("CODE_SIGN_IDENTITY", "EXPANDED_CODE_SIGN_IDENTITY", "DEVELOPMENT_TEAM"):
            require(not values.get(key), f"{target}: {key} is not empty")
        verified[target] = {key: values.get(key) for key in (
            "CODE_SIGNING_ALLOWED", "CODE_SIGNING_REQUIRED", "CODE_SIGN_IDENTITY", "EXPANDED_CODE_SIGN_IDENTITY",
            "DEVELOPMENT_TEAM", "PRODUCT_BUNDLE_IDENTIFIER", "MARKETING_VERSION", "CURRENT_PROJECT_VERSION",
            "SDKROOT", "SDK_VERSION", "PLATFORM_NAME", "IPHONEOS_DEPLOYMENT_TARGET", "CONFIGURATION", "ARCHS")}
    require(set(verified) == required, "Actual signing settings are missing one or more app/extension targets")
    return {"status": "passed", "targets": verified}


def macho(data, allowed_types=(2, 6, 8)):
    """Read Mach-O load commands; a missing directory alone does not prove unsigned."""
    require(len(data) >= 28, "Executable is too short")
    magic = data[:4]
    fat = {b"\xca\xfe\xba\xbe": (">", False), b"\xbe\xba\xfe\xca": ("<", False),
           b"\xca\xfe\xba\xbf": (">", True), b"\xbf\xba\xfe\xca": ("<", True)}
    if magic in fat:
        endian, wide = fat[magic]
        count = struct.unpack_from(endian + "I", data, 4)[0]
        width = 32 if wide else 20
        require(0 < count <= 32 and 8 + width * count <= len(data), "Invalid universal executable")
        slices = []
        for index in range(count):
            offset = 8 + width * index
            start, size = struct.unpack_from(endian + ("QQ" if wide else "II"), data, offset + 8)
            require(size > 0 and start + size <= len(data), "Invalid executable slice")
            slices.extend(macho(data[start:start + size], allowed_types))
        return slices
    thin = {b"\xcf\xfa\xed\xfe": ("<", 32), b"\xce\xfa\xed\xfe": ("<", 28),
            b"\xfe\xed\xfa\xcf": (">", 32), b"\xfe\xed\xfa\xce": (">", 28)}
    require(magic in thin, "Bundle executable is not Mach-O")
    endian, header_size = thin[magic]
    cpu, _, filetype, count, size = struct.unpack_from(endian + "IIIII", data, 4)
    require(filetype in allowed_types and count < 10000 and header_size + size <= len(data), "Invalid Mach-O executable header")
    cursor = header_size
    for _ in range(count):
        require(cursor + 8 <= header_size + size, "Truncated Mach-O command")
        command, length = struct.unpack_from(endian + "II", data, cursor)
        require(length >= 8 and cursor + length <= header_size + size, "Invalid Mach-O command size")
        require(command != 0x1D, "LC_CODE_SIGNATURE present: binary is signed")
        cursor += length
    require(cursor == header_size + size, "Inconsistent Mach-O command table")
    return [{"cpu_type": cpu, "file_type": filetype, "load_commands": count, "code_signature_load_command": False}]


def inspect_ipa(path, version, build_number, source_root):
    base = "Payload/Nox.app/"
    expected = {"": ("com.aholic.nox", None),
                "PlugIns/NoxShare.appex/": ("com.aholic.nox.ShareExtension", "com.apple.share-services"),
                "PlugIns/NoxLiveActivity.appex/": ("com.aholic.nox.liveactivity", "com.apple.widgetkit-extension")}
    result = {"status": "passed", "bundles": {}, "resources": {}, "signature_paths": []}
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        require(len(set(names)) == len(names), "Duplicate IPA entries")
        require(all(not PurePosixPath(name).is_absolute() and ".." not in PurePosixPath(name).parts and "\\" not in name
                    for name in names), "Unsafe IPA entry path")
        require(all(str(PurePosixPath(name)) == name.rstrip("/") for name in names), "Noncanonical IPA entry path")
        require(not any(stat.S_ISLNK(info.external_attr >> 16) for info in archive.infolist()), "Unexpected IPA symbolic link")
        files = {name for name in names if not name.endswith("/")}
        require(files and all(name.startswith(base) for name in files), "IPA must contain exactly Payload/Nox.app")
        signatures = [n for n in names if "_CodeSignature" in PurePosixPath(n).parts or n.endswith("embedded.mobileprovision")]
        require(not signatures, "Signed bundle/profile found in unsigned IPA")
        bundle_paths = set()
        framework_paths = set()
        for name in names:
            parts = PurePosixPath(name).parts
            for index, part in enumerate(parts):
                prefix = "/".join(parts[:index + 1])
                if part.lower().endswith((".app", ".appex")):
                    bundle_paths.add(prefix)
                if part.lower().endswith(".framework"):
                    framework_paths.add(prefix)
        allowed_bundles = {base.rstrip("/"), *(base + suffix.rstrip("/") for suffix in expected if suffix)}
        require(bundle_paths == allowed_bundles, "Missing or unexpected recursive app/extension bundle paths")
        main_paths = set()
        optional_debug_paths = set()
        for suffix, (identifier, extension_point) in expected.items():
            info = plistlib.loads(archive.read(base + suffix + "Info.plist"))
            require(info.get("CFBundleIdentifier") == identifier, f"Unexpected bundle ID: {suffix}")
            require(info.get("CFBundleShortVersionString") == version and str(info.get("CFBundleVersion")) == str(build_number),
                    f"Version/build mismatch: {suffix}")
            if extension_point:
                require(info.get("NSExtension", {}).get("NSExtensionPointIdentifier") == extension_point,
                        f"Unexpected extension point: {suffix}")
            else:
                require(info.get("UIFileSharingEnabled") is True and info.get("LSSupportsOpeningDocumentsInPlace") is True,
                        "Files support flags are missing from product")
            executable = info.get("CFBundleExecutable", "")
            require(executable and PurePosixPath(executable).name == executable, "Invalid executable name")
            executable_path = base + suffix + executable
            main_paths.add(executable_path)
            optional_debug_paths.add(executable_path + ".debug.dylib")
            binary = archive.read(executable_path)
            arches = macho(binary, allowed_types=(2,))
            require(any(arch["cpu_type"] == 0x100000C for arch in arches), "No arm64 device executable")
            result["bundles"][suffix or "Nox.app"] = {
                "identifier": identifier, "version": version, "build": str(build_number),
                "executable": executable, "executable_sha256": sha256(binary), "architectures": arches}

        # Native-code allowlist: three entry points, plus their optional Xcode Debug companion dylibs.
        # Frameworks/other native payload require an explicit reviewed policy change, even if unsigned.
        code = {}
        magic = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce",
                 b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}
        for name in sorted(files):
            with archive.open(name) as member:
                prefix = member.read(4)
            if prefix in magic:
                binary = archive.read(name)
                arches = macho(binary)
                require(name in main_paths | optional_debug_paths, "Undeclared embedded native code: " + name)
                required_type = 2 if name in main_paths else 6
                require(all(arch["file_type"] == required_type for arch in arches), "Unexpected embedded Mach-O file type: " + name)
                require(any(arch["cpu_type"] == 0x100000C for arch in arches), "Embedded code lacks arm64: " + name)
                code[name] = {"sha256": sha256(binary), "bytes": len(binary), "architectures": arches}
            else:
                info = archive.getinfo(name)
                require(name not in optional_debug_paths and not name.lower().endswith((".dylib", ".so"))
                        and not ((info.external_attr >> 16) & 0o111), "Unknown executable/native code payload: " + name)
        require(not framework_paths, "Undeclared embedded framework bundle")
        require(main_paths.issubset(code), "Missing main executable from recursive native code inspection")
        result["bundle_paths"] = sorted(bundle_paths)
        result["native_code"] = code
        result["native_code_policy"] = {"required_entrypoints": sorted(main_paths),
                                        "optional_debug_dylibs": sorted(optional_debug_paths),
                                        "other_native_code": "rejected"}

        resources = {"MediaSniffer.js": source_root / "Nox/Resources/MediaSniffer.js"}
        plugins = sorted((source_root / "Nox/Resources/BuiltinPlugins").glob("*.nxp"))
        require(plugins, "No source bundled plugins to verify")
        resources.update({"BuiltinPlugins/" + p.name: p for p in plugins})
        for relative, original in resources.items():
            data = archive.read(base + relative)
            require(data and sha256(data) == sha256(original.read_bytes()), "Resource differs from checkout: " + relative)
            result["resources"][relative] = {"bytes": len(data), "sha256": sha256(data)}
        required = ["Assets.car", "PlugIns/NoxLiveActivity.appex/Assets.car", "PlugIns/NoxLiveActivity.appex/zh-Hans.lproj/Localizable.strings"]
        for suffix, catalog in [("", "Nox/Resources/Localizable.xcstrings"), ("PlugIns/NoxShare.appex/", "NoxShare/Localizable.xcstrings")]:
            strings = json.loads((source_root / catalog).read_text())
            locales = {language for entry in strings.get("strings", {}).values() for language in entry.get("localizations", {})}
            required += [suffix + locale + ".lproj/Localizable.strings" for locale in sorted(locales)]
        for relative in required:
            data = archive.read(base + relative)
            require(data, "Empty resource: " + relative)
            result["resources"][relative] = {"bytes": len(data), "sha256": sha256(data)}
        result["entries"] = names
    result.update({"ipa_name": path.name, "ipa_sha256": sha256(path.read_bytes()), "ipa_bytes": path.stat().st_size})
    return result
