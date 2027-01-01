# Nox 独立质量与未签名候选交付

本批准备基线为 dev@459c76913cb5583281626836d2f47d4a62bf268e。逐项 P1 见 [台账](p1-ledger.md) 和机器可读的 [完整记录](p1-ledger.json)。旧报告、历史绿色 run 和接口回报只作为输入；本批修复须绑定集成后的完整 SHA 重新取证。

质量只能修改 workflows、本目录及 NoxQualityRegressionTests。Package、工程、生产代码和其他测试目录由各唯一负责人维护。提交、推送、触发 Actions 需要协调人收齐三域冻结、独立审查并明确解除集成门槛。本准备阶段不执行这些动作。

## 本地与 Actions 的边界

Linux 只运行隔离的交付门槛测试、Python/YAML/bash/XML 结构检查；不安装或模拟 Apple 工具链：

~~~sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s quality/ci -p test_checks.py -v
~~~

当前 26 项合成门槛测试覆盖混合跳过、未知结果、精确 target/class/method 归属、summary 与逐例数量矛盾、重复/迭代、签名设置、递归嵌套代码和 appex、错误版本/资源。它们不是 Swift 编译或应用行为测试。

Apple 测试只在 Actions 执行。平台提供原生工程汇总入口：

~~~sh
xcodebuild -project Nox.xcodeproj -scheme NoxRegressionTests \
  -destination 'platform=iOS Simulator,id=<runner上实际可用UDID>' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= test
~~~

workflow 实际调用 ci/nox_ci.py tests，先对工程执行 -list -json 并要求四个回归 targets 与汇总 scheme 存在；读取 simctl 可用设备和对应 scheme 的 destinations，选择已安装的 iOS 17+ iPhone Simulator。缺 scheme、target 或可用设备均失败，不能跳过变绿。xcresulttool 提取的原始 summary/tests JSON 与 xcresult 一并留存。summary 必须 total=passed>0、failed=skipped=0；逐例树及明确的重复执行也必须全部 Passed。任何部分跳过、失败或未知结果均拒绝候选。

ci/xcresult.py 按 Test Plan、Unit test bundle、Test Suite、Test Case 的类型层级读取精确的 target/class/method 身份，并核对存在的 nodeIdentifier 与 nodeIdentifierURL。四个真实域 target 各须至少一例，质量清单当前 34 个方法只能由 NoxQualityRegressionTests 下的精确 class/method 满足，Shadow 前缀不能代领。summary 数量必须等于规范化后的逻辑 Test Case 数；重复逻辑身份拒绝，明确的 Repetition 子节点只计一次逻辑 case 且每次均须通过。未知节点、结构或相互矛盾的身份直接失败；真实 CI 出现未支持格式时须复核保留的原始 JSON，不能为使候选通过而猜测放宽。

质量 XCTest 直接调用 Core/State/Parsing 的真实公开 API。所有文件根来自每例 UUID 临时目录，AppState 同时注入独立 UserDefaults suite 与下载存储目录；只用合成 Cookie、请求和字节，不访问外网或生产数据，不调用 AppServices、DownloadCommitStore.live 或默认 AppState 初始化。其余 P1 的领域真实回归与最终接线审查按台账分工，helper 通过不等于调用链通过。

恢复 fixture 遵守 AppState 的先 epoch fence、后记录、两者成功才更新 defaults 的顺序。已有 snapshot 时，磁盘 fence 必须可解码且与调用方持久 generation 一致；缺失、损坏或冲突须换新代次、保全记录并撤去旧认证。primary/previous/legacy 不得越过该边界。会话与过期 Cookie 只从持久化副本剥离，运行内存不突变；实际 save/load、旧 primary/previous/legacy、新 AppState 实例均有回归，未过期持久 Cookie 仍保留并逐请求再验。quarantine JSON 按 JSON 验脱敏，sealed 证据按二进制 Data 验存在及不泄合成明文。所有这些 Apple 断言目前仍待 Actions 执行。

## 构建与产物门槛

Build (dev) 保留 dev push（VERSION-only 仍排除）和手动 ref=dev，同 ref 只留最新 run。手动选择其他 ref 会明确失败。checkout 使用事件完整 SHA，并对实际 git rev-parse HEAD、事件/ref/目标 SHA 做一致性断言。构建配置为 Debug，CFBundleShortVersionString 使用 VERSION 原值，CFBundleVersion 为 run number；dev/run/attempt/SHA 在 IPA 文件名与 manifest 中表达，不塞进版本字符串。

流程先打印实际 runner image、macOS、Xcode、Swift、SDK，再运行四域 Simulator 回归。设备构建先保存实际 xcodebuild -showBuildSettings -json，要求 Nox、NoxShare、NoxLiveActivity 的签名允许和签名要求均为 NO、identity/team 为空，随后以同一组参数执行 build。动作是 **build 加 Payload ZIP 打包**，不能称 archive/exportArchive 成功。

产品门槛递归枚举完整 bundle 路径，只允许 Payload/Nox.app 及其 PlugIns/NoxShare.appex、PlugIns/NoxLiveActivity.appex；更深、空目录或其他 app/appex 均拒绝。核对 bundle ID、扩展点、三者版本/构建号与 arm64 执行文件。实际 codesign 检查应报告未签名；IPA 所有成员均按 magic 扫描 Mach-O，通用二进制每个 slice 的 load commands 都不得含 LC_CODE_SIGNATURE。原生代码清单仅允许三个 MH_EXECUTE 入口和各自可选的同名 .debug.dylib（MH_DYLIB），其他 framework/原生代码即使无签名也拒绝，未知可执行载荷、符号链接、_CodeSignature 和 embedded.mobileprovision 同样拒绝。product-report.json 记录递归 bundle_paths、完整 native_code 摘要与允许清单。MediaSniffer.js 与全部 bundled .nxp 必须和该 checkout 的源字节一致，同时检查主应用/Widget Assets.car、现有翻译语言和 Widget 本地化非空。

这些门槛全部成功后才上传 build/delivery。失败仅上传 build/quality 中日志/xcresult/诊断，不把未达门槛 IPA 当成功候选。缺 IPA、manifest、校验结果或上传产物均失败。

## 交付结构和摘要链

~~~text
候选 artifact: Nox-<version>-dev<run>-a<attempt>-<sha12>
  Nox-<version>-dev<run>-a<attempt>-<sha12>-unsigned.ipa
  manifest.json
  SHA256.txt                         # 内层 IPA 字节摘要
  context.json / environment.json
  signing-settings.json / codesign-report.json
  test-destination.json / xcresult-summary.json / test-report.json
  build-report.json / product-report.json

诊断 artifact: Nox-dev-evidence-<run_id>-a<attempt>
  完整命令状态、构建/测试日志、实际 build settings
  NoxKitTests.xcresult / DeviceBuild.xcresult（如已产生）
  测试逐例树和质量源文件摘要清单
  upload-receipt.json（候选上传成功后）
~~~

候选与诊断均 retention 14 天。manifest 记录内层 IPA SHA-256、源码、版本、实际环境/测试/产物 sidecar 摘要。外层 artifact ZIP 在 upload-artifact 时才生成，其 digest 无法写入被它包裹的同一 manifest；对应 upload-receipt.json 放在诊断 artifact，绑定候选 artifact ID/name/URL、ZIP SHA-256、IPA SHA-256、manifest SHA-256、run/attempt/完整 SHA。独立核验时下载精确 artifact ID 的原始 ZIP 字节计算摘要，分别与 API digest 和 receipt 比较；再对 ZIP 内 IPA 单独计算摘要并核 manifest/SHA256.txt。禁止把 artifact digest 当 IPA 摘要。

Release 路径仍只响应合并到 main 的 PR closed 事件，配置为 Release、可创建正式 Release。它 checkout 并验证 merge_commit_sha，串行发布，已有版本 tag 明确失败而不产生“跳过 build 的成功”；target_commitish 指向相同 SHA。Release 也使用同一回归与产物门槛。本批不触发它、不创建 PR、不操作 main/tag/Release；其配置修改尚未实际运行。

## 旧矩阵对应与结案门槛

| 旧质量场景 | 本批跟踪/主要证据 |
| --- | --- |
| Q01 浏览/解析 | B01/B02、请求上下文及捕获 fence；浏览实际生命周期测试 |
| Q02/Q03 插件 | B03，浏览导入确认、原生网络/运行时回归 |
| Q04/Q05 普通下载/迟到回调 | D02/D03/D04，响应完整性、代次、session 归属 |
| Q06/Q07 同名/提交中断 | D01/D05，生产提交故障点与真实临时文件 |
| Q08 记录迁移 | D06/B01，metadata、逐条恢复、defaults 写失败及撤回 |
| Q09/Q10 文件/清理/网络空间 | 下载域状态/清理/网络回归及 Files、蜂窝/空间专项，未执行项保留 |
| Q11 HLS | D07/D08，下载域真实合成请求和支持边界 |
| Q12/Q13 分享 | P01/P02/P05，独立收件源/逐件确收/能力专项 |
| Q14 后台 | P03/D04，受控 completion 屏障与真机系统时间线 |
| Q15/Q16 保活/活动 | P04，真实状态 publisher 及真机显示/共存/权限 |
| Q17 构建/工件 | Q01/Q02，精确 SHA Actions、manifest、ZIP/IPA 双摘要 |
| Q18 签名安装/真机 | 见独立设备验收表，未签名候选不宣称已安装 |

后续须先收三域完整文件与冻结报告，独立复核实际调用链、隔离、失败/恢复和测试断言，再由协调人明确解锁集成。本 worker 才能在实际 dev 统一提交推送、绑定未来精确 run，核对真实日志与下载产物。编译、产物、签名安装、真机行为分别给结论；设备专属项见 [设备验收表](device-acceptance.md)，代码 P1 不因候选 IPA 允许待真机而降级。
