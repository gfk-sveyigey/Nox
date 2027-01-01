Browser P1 verification — dispatch ctx_7dd49bb8b291

All fixtures use reserved .test domains, synthetic bytes, an isolated UserDefaults suite, temporary plugin directories, and nonpersistent WebKit stores. No real website, user cookie, third-party plugin, audio, workflow, or device was exercised.

Local evidence:

- node --test browser-p1-verification/bridge-tests.cjs reads and executes the actual production injected JavaScript in controlled VM contexts. It covers A→B→A, route reset before delayed completion, old performance entries, rule resets at the same URL, sniffer pending batches, native bridge envelope identity, and script syntax.
- node browser-p1-verification/swift-syntax.cjs parses 59 Swift source files through a Swift tree-sitter grammar. This checks syntax only, not types, module linkage, WebKit behavior, or an Apple build. The optional tool directory can be passed as the first argument.
- The syntax tool was installed outside the repository in /tmp/nox-browser-swift-parser using web-tree-sitter 0.27.3 and tree-sitter-swift 0.7.8. No project dependencies were added. It uses the WASM parser; package install scripts remained blocked. Reproduce the tool directory with npm install --prefix /tmp/nox-browser-swift-parser --no-save web-tree-sitter@0.27.3 tree-sitter-swift@0.7.8.
- GIT_OPTIONAL_LOCKS=0 git diff --check checks whitespace in the shared worktree. The final scoped and full status are in final-workspace.json.

Apple execution remains pending. The platform owner added the NoxBrowserRegressionTests package/native target and shared scheme; the implementation worker did not edit project files or run CI. The 31 tests in NoxKit/Tests/NoxBrowserRegressionTests exercise actual production code:

| File | Behaviors |
| --- | --- |
| PageIdentityTests.swift | Slow completion, cancellation, A→B→A identity, Core origin normalization |
| CredentialFenceTests.swift | Slow Cookie/filename capture revoked forever, overlapping deletion gate |
| CookieSnapshotTests.swift | Nonpersistent WK store, unrelated domains, host-only/subdomain, path/Secure/expiry, HLS child-path snapshot, per-request Core filtering |
| BrowserLifecycleTests.swift | Controlled slow parser, A→B→A/cache, same-ID version update, actual registry move, disable before UI callback, home, SPA identity |
| PluginImportReviewTests.swift | Synthetic encrypted package inspection, new-ID approval, cancellation without installation, immutable approval digest, mixed batch failure, changed update permissions |
| PluginImportScanStateTests.swift | Repeated startup scans, cancellation/failure deferral, inactive/active, real background/active, explicit retry and new arrivals |
| PluginNetworkTests.swift | Allowed→forbidden redirect before contact, Location-only result, cross-origin header/body stripping, permission/scope refusal, navigation cancellation, same-origin Cookie recomputation, hop budget, scheme/port, streamed response cap through URLProtocol |
| PluginRuntimeTests.swift | Synthetic permission failures, same-origin Cookie access, destruction of late bridge callbacks, navigation during page.eval |

Quality may execute the already configured scheme on an available iOS simulator, for example xcodebuild test -project Nox.xcodeproj -scheme NoxBrowserRegressionTests -destination 'platform=iOS Simulator,id=<quality-selected simulator>' CODE_SIGNING_ALLOWED=NO. This is an unexecuted integration instruction, not a passing result.

UI/device checks still required:

1. Browse A, begin slow parsing, navigate B and back A; no old result, filename alert, Cookie context, or automatic parse state may reappear. Repeat for history, failed provisional navigation, refresh, and home.
2. Select a media/sniffer/attachment candidate, delay Cookie completion and filename confirmation, clear one Cookie/domain/all through settings, then confirm. No old request may enter the queue. Verify missing/failed revocation blocks WK deletion and shows the error; restart/retry persistence is owned by the download domain.
3. Import a new synthetic plugin, cancel, and allow all startup delayed scans to fire; no repeated alert in the same round. Inactive/active caused by an alert must not reset the round. Background/active and Settings → parser menu → retry pending plugins must present again. Failed inspection/installation retains the source.
4. Review the source label, ID/version, claimed author, unverified publisher warning, complete capability/network list, page.eval strength, and update permission changes. Cancelling never installs. Mixed batches acknowledge only successful items; acknowledgement failure stays visible and retryable.
5. Independently omit Documents/Inbox, Group entitlement, or one inbox and verify the other private/shared inbox still scans. Confirm external provider originals are never removed. Confirm cold/warm repeated import-plugin callbacks are recoverable.
6. Run network/redirect tests against synthetic handlers only. Native HTTP domain restrictions do not constrain explicitly approved page.eval code running as the webpage; the confirmation states that distinction.
7. Verify the shared catalog increment from localization-keys.json in every existing supported language. Platform owns that file; the browser worker never writes it.

Conservative behavior to review: media Cookies are authorized only for the source document origin; attachment Cookies only for the final response origin. Cross-origin authentication is not inferred. Native plugin networking permits declared HTTP(S) hosts on default ports only. Cross-origin nonempty 307/308 request bodies are rejected. Cross-origin iframe injection is disabled; main-frame scanning can still inspect accessible same-origin frames. Single-Cookie deletion uses the agreed global download-credential revocation API.

Final cross-domain status: platform reports the strengthened 31-key disclosure set has en/de/fr/ko coverage, and local catalog reads confirm 31/31 in each language. Actual UI rendering remains untested. Download session-cookie persistence is separately agreed: strip nil-expiry and expired Cookies from the persisted copy and every startup/legacy/previous-snapshot load, keep live same-process contexts unchanged, and filter persistent expiry on every request. Final download implementation/restart evidence remains pending and is not a passing browser result.
