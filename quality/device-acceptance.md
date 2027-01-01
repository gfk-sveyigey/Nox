# 未签名候选后的设备专属验收

此表全部待执行，不是代码 P1 的延后理由。任何仍可受控复现的代码缺口继续保留在 [P1 台账](p1-ledger.json)；Simulator、构建、未签名结构检查也不能推出签名安装或系统行为正确。

每次执行先填：完整源码 SHA、run/attempt、artifact ID、ZIP SHA-256、IPA SHA-256、manifest SHA-256、签名/安装方式、app 与两扩展实际 bundle ID/entitlements、设备型号、真实 iOS 版本/build、UTC。没有这些值就记未执行，不沿用旧包。使用自有无音轨素材或合成响应，单独的测试账号/合成 Cookie，日志仅记 Cookie 名/域/有无，不记录值。

| ID / 旧矩阵 | 前置与动作 | 必须取得的结果 | 当前状态 |
| --- | --- | --- | --- |
| DEV-01 / Q04/Q11/Q18 | 平台合法重签同一候选，干净/升级安装；普通完整响应/Range、已支持 TS/fMP4 用自有素材下载和播放 | 三 bundle 版本一致；文件与记录对应、摘要/容器/后缀/时长一致，播放正常。无强 ETag HTTP 可完整重下；HLS 无不可变身份跨 run 全取，不能误报续传 | 待签名安装及真机 |
| DEV-02 / Q12/Q13/Q18 | Safari/另一来源 App，冷/热宿主；App Group 双端可用/单端缺失/都不可用；新安装无 Documents/Inbox，多附件部分失败；拒绝或无回调后手动开 App | 每件确收或可恢复失败，未确收不静默删；失败保留、取消/主动丢弃各有定义；网页提示/剪贴板兜底可见；同件重复输入按合同处理。静态收件箱测试先独立通过 | 待真实能力与跨进程验证 |
| DEV-03 / Q05/Q07/Q14 | 无 Scene 的后台 URLSession 唤醒；系统模式普通/HLS，挂起/系统回收/重开；强退另记；BGTask expiration，切模式时旧 session 回调 | 时间线含 identifier、session/task/record/run、接管、I/O、记录可靠保存、handler main 恰一次、最终状态/摘要；无重复任务/抢槽/永久 downloading。BGTask success 不能当 finished，强退不承诺自动恢复 | 待系统时间线 |
| DEV-04 / Q15/Q16 | iOS 17 与支持 continuedProcessing 的设备；PiP possible=false/拒绝/显示/挂起、外部 PiP/音频共存；submitted未started、取消和降级；活动权限拒绝及恢复 | starting/submitted/running/interrupted 与系统回调一致；只有实际执行依据才启动后台补位；无误判活动、旧回调污染或遗留；录真实字节增长和系统画面，不能只看内存 isLive | 待真机系统/共存 |
| DEV-05 / Q09/Q10/Q15/Q16 | Files 外删/替换、独立测试数据清理；Wi-Fi/蜂窝切换、仅Wi-Fi、低空间恢复、通知偏好/撤权、锁屏长稳 | 文件状态与操作反馈一致；禁止流量不走蜂窝、空间/队列错误可恢复；授权/偏好/送达分开记录；时长及能耗给真实测量，未执行不填通过 | 待设备网络/Files/能耗 |

候选交付可明确携带本表待真机状态，但不得把代码 P1、Actions 编译/测试失败、缺产物或错 SHA 改写成待设备。任何失败都关联原稳定 P1 ID；保留受控证据并交原唯一主责修复。
