"""Strict XCTest subset of xcresulttool get test-results summary/tests JSON.

Read the typed Test Plan -> Unit test bundle -> Test Suite -> Test Case hierarchy.
Do not search serialized text, infer missing outcomes, or count aggregate nodes as tests.
Unknown node types/structures stop delivery until the raw CI output is reviewed.
"""
import re
from urllib.parse import unquote, urlsplit

QUALITY_TARGET = "NoxQualityRegressionTests"
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z_0-9]*")
NODE_FIELDS = {"name", "nodeType", "nodeIdentifier", "nodeIdentifierURL", "result", "children",
               "duration", "durationInSeconds"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def method_name(value, *, url=False):
    require(isinstance(value, str), "Missing XCTest method identity")
    if value.endswith("()"):
        value = value[:-2]
    else:
        require(url, "XCTest method must identify a zero-argument method with ()")
    require(IDENTIFIER.fullmatch(value) is not None, "Unsupported XCTest method identity: " + value)
    return value


def children_of(node):
    children = node.get("children", [])
    require(isinstance(children, list), "xcresult children must be an array")
    return children


def validate_tests(summary, tree, required, required_targets=()):
    require(isinstance(summary, dict) and isinstance(tree, dict), "xcresult roots must be objects")
    total, passed, failed, skipped = [summary.get(key) for key in
                                      ("totalTestCount", "passedTests", "failedTests", "skippedTests")]
    require(all(type(n) is int and n >= 0 for n in (total, passed, failed, skipped)), "Missing xcresult test counts")
    require(total > 0 and passed == total and failed == 0 and skipped == 0,
            "Every Apple test must pass; skipped, failed, or zero tests cannot satisfy delivery")
    require(type(summary.get("expectedFailures", 0)) is int and summary.get("expectedFailures", 0) == 0,
            "Expected failures cannot satisfy delivery")
    require(isinstance(summary.get("testFailures", []), list) and not summary.get("testFailures", []),
            "xcresult reports test failures")
    if "result" in summary:
        require(summary["result"] == "Passed", "Unknown or unsuccessful summary result")
    require(set(tree).issubset({"testNodes", "devices", "testPlanConfigurations"}), "Unknown xcresult root structure")
    roots = tree.get("testNodes")
    require(isinstance(roots, list) and roots, "Missing typed xcresult testNodes")
    require(isinstance(required_targets, (list, tuple)), "Required targets must be an explicit array")
    targets = tuple(required_targets) or (QUALITY_TARGET,)
    require(all(isinstance(t, str) and IDENTIFIER.fullmatch(t) for t in targets)
            and len(set(targets)) == len(targets),
            "Invalid required target identities")
    require(QUALITY_TARGET in targets and isinstance(required, list) and required, "The quality target and inventory are required")
    expected = set()
    for item in required:
        require(isinstance(item, dict) and item.get("target", QUALITY_TARGET) == QUALITY_TARGET,
                "Quality inventory belongs to a different target")
        klass, method = item.get("class"), item.get("method")
        require(isinstance(klass, str) and IDENTIFIER.fullmatch(klass) is not None,
                "Invalid quality class identity")
        require(isinstance(method, str) and IDENTIFIER.fullmatch(method) is not None,
                "Invalid quality method identity")
        identity = (QUALITY_TARGET, klass, method)
        require(identity not in expected, "Duplicate quality inventory identity")
        expected.add(identity)
    cases = {}
    repetitions = 0

    def identifier_url(node, parts, plan):
        if "nodeIdentifierURL" not in node:
            return
        value = node["nodeIdentifierURL"]
        require(isinstance(value, str), "Invalid test identity URL")
        parsed = urlsplit(value)
        require(parsed.scheme == "test" and parsed.netloc == "com.apple.xcode" and not parsed.query and not parsed.fragment,
                "Invalid test identity URL authority")
        components = [unquote(part) for part in parsed.path.split("/")[1:]]
        require(len(components) == len(parts) + 1 and all(part and "/" not in part for part in components),
                "Invalid test identity URL hierarchy")
        if plan is not None:
            require(components[0] == plan, "Test identity URL belongs to a different plan")
        if len(parts) == 3:
            components[-1] = method_name(components[-1], url=True)
        require(tuple(components[1:]) == parts, "Test identity URL disagrees with bundle/class/method")

    def visit(node, parent=None, plan=None, bundle=None, klass=None):
        nonlocal repetitions
        require(isinstance(node, dict) and set(node).issubset(NODE_FIELDS), "Unknown xcresult node structure")
        kind, name = node.get("nodeType"), node.get("name")
        require(isinstance(name, str) and name, "Missing typed xcresult node name")
        require(isinstance(kind, str) and kind in {"Test Plan", "Unit test bundle", "Test Suite", "Test Case", "Repetition"},
                "Unknown xcresult node type: " + str(kind))
        if "result" in node:
            require(node["result"] == "Passed", "Non-passing or unknown xcresult node result: " + str(node["result"]))
        children = children_of(node)
        if kind == "Test Plan":
            require(parent is None and children, "Invalid Test Plan hierarchy")
            require("nodeIdentifier" not in node and "nodeIdentifierURL" not in node, "Unsupported plan identity structure")
            for child in children:
                require(isinstance(child, dict) and child.get("nodeType") == "Unit test bundle", "Test Plan must contain bundles")
                visit(child, kind, name)
        elif kind == "Unit test bundle":
            require(parent in (None, "Test Plan") and name in targets and children, "Unknown or empty test bundle: " + name)
            if "nodeIdentifier" in node:
                require(node["nodeIdentifier"] == name, "Bundle identifier disagrees with its exact name")
            identifier_url(node, (name,), plan)
            for child in children:
                require(isinstance(child, dict) and child.get("nodeType") == "Test Suite", "Bundle must contain XCTest class suites")
                visit(child, kind, plan, name)
        elif kind == "Test Suite":
            require(parent == "Unit test bundle" and IDENTIFIER.fullmatch(name) is not None and children,
                    "Invalid or unsupported XCTest class hierarchy")
            if "nodeIdentifier" in node:
                require(node["nodeIdentifier"] == name, "Class identifier disagrees with its exact name")
            identifier_url(node, (bundle, name), plan)
            for child in children:
                require(isinstance(child, dict) and child.get("nodeType") == "Test Case", "Class suite must contain Test Case nodes")
                visit(child, kind, plan, bundle, name)
        elif kind == "Test Case":
            require(parent == "Test Suite" and node.get("result") == "Passed", "Test Case lacks an actual Passed result")
            method = method_name(name)
            if "nodeIdentifier" in node:
                require(node["nodeIdentifier"] == klass + "/" + method + "()", "Case identifier disagrees with exact class/method")
            identifier_url(node, (bundle, klass, method), plan)
            identity = (bundle, klass, method)
            require(identity not in cases, "Duplicate logical Test Case identity; repetitions must be explicit children")
            cases[identity] = node
            seen_repetitions = set()
            for child in children:
                require(isinstance(child, dict) and child.get("nodeType") == "Repetition", "Unsupported Test Case execution structure")
                require(isinstance(child.get("name"), str) and child["name"], "Missing explicit repetition identity")
                require(child.get("name") not in seen_repetitions, "Duplicate repetition identity")
                seen_repetitions.add(child.get("name"))
                visit(child, kind, plan, bundle, klass)
        else:
            require(parent == "Test Case" and node.get("result") == "Passed" and not children,
                    "Unknown, skipped, or failed repetition")
            require("nodeIdentifier" not in node and "nodeIdentifierURL" not in node, "Unsupported repetition identifier structure")
            repetitions += 1

    for node in roots:
        visit(node)
    require(len(cases) == total == passed, "Summary counts disagree with normalized logical Test Case identities")
    missing = expected - cases.keys()
    require(not missing, "Required exact quality cases not passed: " + ", ".join("/".join(case) for case in sorted(missing)))
    counts = {target: sum(case[0] == target for case in cases) for target in targets}
    require(all(counts.values()), "Required regression target ran zero cases: " + str(counts))
    return {"status": "passed", "total": total, "passed": passed, "failed": failed, "skipped": skipped,
            "required_quality_count": len(expected), "required_quality_cases": required,
            "target_passed_case_counts": counts, "normalized_case_count": len(cases), "explicit_repetition_count": repetitions,
            "passed_case_identities": [{"target": target, "class": klass, "method": method} for target, klass, method in sorted(cases)]}
