import Cocoa
import ApplicationServices
import Darwin
import Foundation

// MARK: - Exit codes
// 0: success
// 10: missing Accessibility permission
// 11: Gemini.app not installed or failed to launch / no main window
// 12: failed to switch to Task mode / start new task
// 13: failed to connect folder (or target outside connected roots / no idle mounted conversation)
// 14: failed to input prompt or submit
// 2: invalid CLI arguments

let kGeminiBundleID = "com.google.GeminiMacOS" // 依据: /Applications/Gemini.app/Contents/Info.plist CFBundleIdentifier; 实测: v1.153.4.1690 一致
let kGeminiAppPath = "/Applications/Gemini.app" // 依据: 本机安装路径; 实测: 存在且可执行
let kDefaultPlistRelPath = "Library/Preferences/com.google.GeminiMacOS.plist" // 依据: Gemini.app UserDefaults 域 com.google.GeminiMacOS; 实测: 按账号别名存 <user_alias>_connected_folders_bookmarks
let kDefaultAccountConfigRelPath = "Library/Application Support/com.google.GeminiMacOS/account_config" // 依据: Gemini.app argo.auth.AccountManagerConfig protobuf; 实测: field 4 为 active_user_alias（如 user1/user2/user3）
let kConnectedFoldersPlistKeySuffix = "_connected_folders_bookmarks" // 依据: 实测多账号 plist 确认按账号别名分键存储 (<user_alias>_connected_folders_bookmarks)
let kRecommendedRoots: [String] = { // 依据: 默认推荐父目录，可用 GEMINI_APP_RUN_PARENT_ROOTS 覆盖
    if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PARENT_ROOTS"], !raw.isEmpty {
        let parts = raw.split { $0 == ":" || $0 == "," }.map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !parts.isEmpty { return parts }
    }
    return [
        NSHomeDirectory() + "/work",
        NSHomeDirectory() + "/Projects",
    ]
}() // 默认推荐父目录，可用 GEMINI_APP_RUN_PARENT_ROOTS 覆盖

let kDefaultMaxAXDepth = 25 // 依据: 继承原 ax_helper.swift 对 Gemini v1.153 AX 树深度预留; 实测: 目标控件均在 depth<=18 命中; 未验证: 大版本 UI 改版后是否需调大
let kDefaultPollIntervalMs: UInt32 = 80 // 依据: 兼顾 AX IPC 开销与响应速度; 实测: 正常负载下每轮查询 <30ms; 未验证: 15 槽并发高负载下是否需微调
let kMenuPollIntervalMs: UInt32 = 25 // 依据: 仅在显式 prepare-pool / --allow-folder-menu 建槽时轮询 AXMenu; 实测: 20-30ms 轮询可快速点选关闭; 未验证: 满载时最优间隔
let kFolderMenuPressTimeoutSec: Float = 4.0 // 依据: ConnectedFolderNSMenu 走同步 NSMenu.popUp 会阻塞 AXPress 返回,仅限显式建槽路径使用; 实测: 点选后 0.34-0.61s 返回; 未验证: 目录 >50 个时耗时
let kFolderMenuAppearTimeoutSec: Double = 2.5 // 依据: 显式建槽路径等待 AXMenu 出现上限; 实测: 0.16-0.33s 出现; 未验证: 极高负载首次弹窗上限
let kMenuCloseWaitSec: Double = 3.0 // 依据: 显式建槽路径点选或取消菜单后等待异步 AXPress 收尾; 实测: 0.16-0.27s 返回; 未验证: 异常卡死场景
let kMainWindowMinHeight: CGFloat = 200 // 依据: 过滤迷你对话/工具浮层窗口; 实测: 主窗口高度 882-893px; 未验证: 极小缩放窗口
let kAppLaunchTimeoutSec: Double = 15.0 // 依据: 冷启动 Gemini.app 预留; 实测: 已运行时 0s; 未验证: 冷机首次启动耗时
let kWindowAppearTimeoutSec: Double = 5.0 // 依据: 无主窗口时后台重建主窗口等待上限; 实测: 已有窗口 0s; 未验证: 关窗重建极限耗时
let kModeSwitchTimeoutSec: Double = 4.0 // 依据: 新建对话与切任务模式等待 AX 树刷新; 实测: 0.25-0.35s 完成; 未验证: 慢网/高负载上限
let kSendEnableTimeoutSec: Double = 3.0 // 依据: AXValue 写入后等待 send_button 启用; 实测: 0.2-0.3s 启用; 未验证: 超长提示词场景
let kSubmitVerifyHalfTimeoutSec: Double = 2.5 // 依据: 首次按发送后确认已提交,超时后台重试一次(总 5s); 实测: 0.5-0.8s 出现 stop_button 且输入框清空; 未验证: 网络抖动场景
let kBackupPromptPostDispatchWaitSec: Double = 1.5 // 依据: 派发后短窗检测立即弹出的备份上限提示卡片,同时不拖慢并发派发锁; 实测: 晚弹卡片由轮询阶段 dismiss-backup-prompt 兜底; 未验证: 不同体量目录首次弹窗延迟分布
let kSkipPostWaitSettleUs: UInt32 = 150_000 // 依据: 12-11 并发锁优化，--skip-post-wait 模式下点击发送后仅等待 150ms 让 SwiftUI 接收点击即放锁，其余等生成开始与晚弹备份卡片移到锁外轮询阶段处理
let kSkipPostWaitQuickVerifySec: Double = 0.3 // 依据: 12-11 并发锁优化，--skip-post-wait 模式下锁内快速确认窗口上限 0.3s，不阻塞后续高优状态查询与停对话
let kBackupPromptDismissWaitSec: Double = 2.0 // 依据: 后台 AXPress「继续」后等待备份上限卡片消失确认; 实测: AXPress 后 SwiftUI 卡片 0.2-0.5s 移除; 未验证: 高负载极限刷新耗时
let kMaxReuseScanCandidates = 15 // 依据: 侧边栏复用扫描候选上限,平衡冷启动发现成功率与派发耗时; 实测: 15 条以内扫描 <2s; 未验证: 超长历史列表场景
let kSidebarToggleTimeoutSec: Double = 1.5 // 依据: 侧边栏折叠时后台按 sidebar_toggle 等待会话列表出现; 实测: 0.2-0.4s 展开; 未验证: 高负载极限耗时
let kConvSwitchTimeoutSec: Double = 1.5 // 依据: 侧边栏 AXPress 切换会话后等待输入区与挂载标签就绪; 实测: 0.25-0.5s 渲染完成; 未验证: 长对话渲染上限
let kSidebarScrollParentMaxHops = 12 // 依据: 从 sidebar.conversation 按钮沿 AXParent 向上找侧栏 AXScrollArea 的最大层数; 未验证: 大版本嵌套加深时需调大
let kSidebarScrollStep: Double = 0.08 // 依据: 侧栏懒加载每屏约 20 条,按 0.08 步进约 13 步覆盖全表且相邻屏有重叠不漏项; 未验证: 超过 300 条会话时需调小步长
let kSidebarMaxScrollSteps = 25 // 依据: 侧栏滚动查找最大步数上限,防止异常滚动条死循环并控制单次查询耗时在 4s 内; 未验证: 超长历史列表场景
let kSidebarScrollSettleUs: UInt32 = 150_000 // 依据: 调整 AXVerticalScrollBar 后等待 SwiftUI 懒加载列表渲染新行的时间(150ms); 未验证: 高负载下是否需加长
let kSidebarScrollRestoreUs: UInt32 = 100_000 // 依据: 还原侧栏滚动位置后等待 AXValue 稳定再读回确认的时间(100ms); 未验证: 高负载下是否需加长
let kRenameMenuAppearTimeoutSec: Double = 2.0 // 依据: 侧栏会话打开菜单等待 AXMenu 出现上限，避免无菜单时拖慢派发
let kRenameFieldAppearTimeoutSec: Double = 4.5 // 依据: 点击重命名菜单项后等待标题输入框(AXTextField)出现上限，兼容刚派发消息渲染高峰
let kRenameConfirmWaitSec: Double = 1.5 // 依据: 提交新标题后等待输入框收起与侧栏标题刷新上限
let kRenameMenuScanDepth = 16 // 依据: 扫描主窗口与侧栏内 AXMenu 的深度上限，与 listSidebarConversations 一致
let kRenameMenuItemDepth = 8 // 依据: AXMenu 内部扫描 AXMenuItem 的深度上限，与 withBackgroundFolderMenu 一致
let kRenameParentMaxHops = 3 // 依据: 从 sidebar.conversation 按钮沿 AXParent 向上找行容器与更多按钮的最大层数
let kRenamePollIntervalMs: UInt32 = 40 // 依据: 侧栏重命名菜单与输入框轮询间隔 40ms，兼顾响应速度与 AX IPC 开销

let kPostSendVerifyTimeoutSec: Double = 3.0 // 依据: 每次发送动作后校验输入框清空并进入生成态(stop_button/侧栏忙态)的等待上限(3.0s); 实测: 0.5-1.5s 生效; 未验证: 高延迟网络上限
let kInProgressComposerClearWaitSec: Double = 3.0 // 依据: 检测到 stop_button 后等待输入框读回清空的上限(3.0s)，超时仍未清空按 SENT_BUT_COMPOSER_RESIDUAL 失败中止; 未验证: 极端卡顿场景
let kPostSendMaxRetries = 2 // 依据: 发送后若提示词仍残留输入框且未进入生成态，最多重试发送 2 次(共 3 次尝试)后快速失败，避免静默卡死; 未验证: 极端卡顿下是否需超过 2 次
let kPostSendRetryDelayUs: UInt32 = 2_500_000 // 依据: 重试发送前按拟人节奏等待 2.5s（严格 >= 2-3s，连同 3.0s 校验窗单次操作间隔 >= 5.5s，严禁高频机械连击）; 未验证: 高负载下最优拟人间隔
let kPostWriteSendSettleUs: UInt32 = 350_000 // 依据: AXValue 写入且 send_button 启用后额外等待 350ms 让 SwiftUI 输入框绑定与提交处理器就绪，避免首次 AXPress 被吞; 实测: 0.2-0.35s 稳定; 未验证: 超长提示词极端负载场景
let kPostSendFocusSettleUs: UInt32 = 200_000 // 依据: 重试前通过纯 AX 对输入框设焦点后等待 200ms 让 SwiftUI 同步响应链; 未验证: 后台高负载场景

let kToolConfirmAppearTimeoutSec: Double = 1.5 // 依据: 跨会话切到目标会话后 SwiftUI 确认卡节点可能延迟挂载到 AX 树，给 1.5s 短窗重试避免首探漏点; 实测: 同会话 <0.1s 命中，跨会话切换后 0.2-1.0s 出现; 未验证: 极高负载下确认卡挂载上限

struct JSONResult: Codable {
    var ok: Bool
    var code: Int
    var message: String?
    var error: String?
    var fail_reason: String? = nil
    var fail_stage: String? = nil
    var folder_mode: String?
    var mount_dir: String?
    var target_dir: String?
    var foreground_sec: Double?
    var prev_app: String?
    var window_title: String?
    var trusted: Bool?
    var gemini_running: Bool?
    var gemini_installed: Bool?
    var connected_folders: [String]?
    var active_user_alias: String?
    var recommended_roots: [String: Bool]?
    var backup_skipped: Bool?
    var conv_id: String?
    var dispatch_mode: String?
    var pool_all_busy: Bool?
    var invalid_convs: [String]?
    var desktop_restored: Bool?
    var gemini_prev_state: String?
    var restore_steps: [String]?
    var restore_sec: Double?
    var conv_found: Bool?
    var in_progress: Bool?
    var needs_attention: Bool?
    var sidebar_busy: Bool?
    var has_stop_button: Bool?
    var sidebar_desc: String?
    var continued: Bool?
    var sidebar_scrolled: Bool?
    var sidebar_scroll_before: Double?
    var sidebar_scroll_after: Double?
    var press_fallback_selected: Bool?
    var stopped: Bool?
    var tool_allowed: String?
    var confirm_card: String? = nil
    var confirm_button: String? = nil
    var confirm_deny_button: String? = nil
    var confirm_reason: String? = nil
    var renamed: Bool?
    var conv_title: String?
    var model_tier: String?
    var model_readable: Bool?
    var model_changed: Bool?
    var available_models: [String]?
    var composer_ready: Bool?
    var composer_has_draft: Bool?
    var composer_draft_len: Int?
    var composer_draft_text: String?
    var slot_idle_ready: Bool?
    var step_timings_ms: [String: Double]?
    var screen_locked: Bool?
    var display_asleep: Bool?
    var password_required: Bool?
    var keybag_lock_state: Int?
    var grace_remaining_sec: Int?
    var screen_saver_running: Bool?
    var send_verified: Bool? = nil
    var composer_cleared: Bool? = nil
    var send_attempts: Int? = nil
    var selected_conv_id: String? = nil
    var pre_send_fresh_ok: Bool? = nil
    var composer_cleaned_on_fail: Bool? = nil
    var composer_residual_after_stop: String? = nil
}


var gLastNewTaskOutcome: NewTaskOutcome? = nil
var gLastModelFailReason: String? = nil
var gLastModelAvailableItems: [String] = []
var gLastSendPromptResult: SendPromptResult? = nil
var gNewChatStartedInProcess: Bool = false
var gLastFreshSelectedConvId: String? = nil
var gLastFreshPreSendOk: Bool? = nil
var gLastConfirmOutcome: ConfirmationActionOutcome? = nil

func emitAndExit(_ res: JSONResult) -> Never {
    var out = res
    if let c = gLastConfirmOutcome {
        if out.confirm_card == nil { out.confirm_card = c.card }
        if out.confirm_button == nil { out.confirm_button = c.button }
        if out.confirm_deny_button == nil { out.confirm_deny_button = c.denyButton }
        if out.confirm_reason == nil { out.confirm_reason = c.reason }
    }
    if let s = gLastSendPromptResult {
        if out.send_verified == nil { out.send_verified = s.sendVerified }
        if out.composer_cleared == nil { out.composer_cleared = s.composerCleared }
        if out.has_stop_button == nil { out.has_stop_button = s.hasStopButton }
        if out.composer_cleaned_on_fail == nil { out.composer_cleaned_on_fail = s.composerCleanedOnFail }
        if out.send_attempts == nil { out.send_attempts = s.attempts }
    }
    if out.pre_send_fresh_ok == nil, let fOk = gLastFreshPreSendOk {
        out.pre_send_fresh_ok = fOk
    }
    if out.selected_conv_id == nil, let selCid = gLastFreshSelectedConvId {
        out.selected_conv_id = selCid
    }
    if !out.ok && out.code == 12 {
        if let mReason = gLastModelFailReason {
            if out.fail_reason == nil { out.fail_reason = mReason }
            if out.fail_stage == nil { out.fail_stage = "select_model" }
            if out.available_models == nil && !gLastModelAvailableItems.isEmpty {
                out.available_models = gLastModelAvailableItems
            }
        } else if let nt = gLastNewTaskOutcome, !nt.ok {
            if out.fail_reason == nil { out.fail_reason = nt.failReason ?? "NEW_TASK_SETUP_FAILED" }
            if out.fail_stage == nil { out.fail_stage = "start_new_task:\(nt.failStage ?? "unknown")" }
            if out.selected_conv_id == nil { out.selected_conv_id = nt.selectedConvId }
            if out.pre_send_fresh_ok == nil { out.pre_send_fresh_ok = nt.preSendFreshOk }
        } else if out.fail_reason == nil {
            let errText = out.error ?? ""
            if errText.contains("--allow-folder-menu") {
                out.fail_reason = "FOLLOWUP_MODEL_MISMATCH_NO_MENU"
                out.fail_stage = "continue_conv:next_model"
            } else if errText.contains("tab_stop_model_selector") || errText.contains("模型") {
                out.fail_reason = "MODEL_SELECTOR_NOT_FOUND"
                out.fail_stage = "model_check"
            }
        }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    if let data = try? encoder.encode(out), let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        print("{\"ok\":false,\"code\":15,\"error\":\"JSON encode failed\"}")
    }
    fflush(stdout)
    exit(Int32(out.code))
}

// MARK: - Path & Plist Connected Folder Helpers

func canonicalPath(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s == "~" {
        s = NSHomeDirectory()
    } else if s.hasPrefix("~/") {
        s = NSHomeDirectory() + String(s.dropFirst(1))
    }
    if let resolved = realpath(s, nil) {
        defer { free(resolved) }
        return String(cString: resolved)
    }
    let url = URL(fileURLWithPath: s).standardizedFileURL.resolvingSymlinksInPath()
    return url.path
}

func plistPath() -> String {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"], !custom.isEmpty {
        return canonicalPath(custom)
    }
    return NSHomeDirectory() + "/" + kDefaultPlistRelPath
}

func isAllowedMountRoot(_ path: String) -> Bool {
    if path == "/" || path == "/Users" || path == "/Volumes" || path == "/tmp" || path == "/private/tmp" {
        return false
    }
    return path.hasPrefix("/")
}

func isPath(_ targetCanonical: String, under rootCanonical: String) -> Bool {
    guard isAllowedMountRoot(rootCanonical) else { return false }
    if targetCanonical == rootCanonical { return true }
    let prefix = rootCanonical.hasSuffix("/") ? rootCanonical : (rootCanonical + "/")
    return targetCanonical.hasPrefix(prefix)
}

func accountConfigPath() -> String? {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_ACCOUNT_CONFIG"] {
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : canonicalPath(trimmed)
    }
    if let customPlist = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"],
       !customPlist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        // 测试或自定义 plist 未显式指定 GEMINI_APP_RUN_ACCOUNT_CONFIG 时，不读取宿主机真实 account_config，避免跨环境串扰
        return nil
    }
    return NSHomeDirectory() + "/" + kDefaultAccountConfigRelPath
}

func readProtobufVarint(_ bytes: [UInt8], offset: inout Int) -> UInt64? {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while offset < bytes.count {
        let byte = bytes[offset]
        offset += 1
        if shift == 63 && byte > 1 {
            return nil
        }
        result |= UInt64(byte & 0x7F) << shift
        if (byte & 0x80) == 0 {
            return result
        }
        shift += 7
        if shift > 63 {
            return nil
        }
    }
    return nil
}

/// 解析 Gemini.app `account_config`（protobuf `argo.auth.AccountManagerConfig`）中的 field 4 (`active_user_alias`)。
func parseActiveUserAliasFromAccountConfigData(_ data: Data) -> String? {
    let bytes = [UInt8](data)
    var offset = 0
    var activeAlias: String? = nil

    while offset < bytes.count {
        guard let tag = readProtobufVarint(bytes, offset: &offset) else { return nil }
        let fieldNumber = tag >> 3
        let wireType = tag & 0x7
        guard fieldNumber > 0 else { return nil }

        switch wireType {
        case 0: // varint
            guard readProtobufVarint(bytes, offset: &offset) != nil else { return nil }
        case 1: // 64-bit
            guard bytes.count - offset >= 8 else { return nil }
            offset += 8
        case 2: // length-delimited
            guard let lenU64 = readProtobufVarint(bytes, offset: &offset),
                  lenU64 <= UInt64(bytes.count - offset) else { return nil }
            let len = Int(lenU64)
            let start = offset
            offset += len
            if fieldNumber == 4 {
                if len == 0 {
                    activeAlias = nil
                } else {
                    guard let raw = String(bytes: bytes[start..<offset], encoding: .utf8) else { return nil }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          trimmed == raw,
                          trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                        return nil
                    }
                    activeAlias = trimmed
                }
            }
        case 5: // 32-bit
            guard bytes.count - offset >= 4 else { return nil }
            offset += 4
        default:
            return nil
        }
    }
    return activeAlias
}

func resolveActiveUserAlias() -> String? {
    if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_USER_ALIAS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !raw.isEmpty {
        return raw
    }
    if let cfgPath = accountConfigPath(),
       let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
       let alias = parseActiveUserAliasFromAccountConfigData(data) {
        return alias
    }
    return nil
}

func connectedFolderBookmarkDicts(in dict: NSDictionary, activeUserAlias: String?) -> [[String: Data]] {
    if let alias = activeUserAlias, !alias.isEmpty {
        let key = alias + kConnectedFoldersPlistKeySuffix
        if let bms = dict[key] as? [String: Data] {
            return [bms]
        }
        return []
    }
    var out: [[String: Data]] = []
    let keys = (dict.allKeys as? [String] ?? []).sorted()
    for key in keys {
        let isBookmarkKey = (key.count > kConnectedFoldersPlistKeySuffix.count && key.hasSuffix(kConnectedFoldersPlistKeySuffix))
            || key == "connected_folders_bookmarks"
        guard isBookmarkKey, let bms = dict[key] as? [String: Data] else { continue }
        out.append(bms)
    }
    return out
}

func readAuthorizedConnectedFolders(activeUserAlias: String? = resolveActiveUserAlias()) -> [String] {
    let path = plistPath()
    guard let dict = NSDictionary(contentsOfFile: path) else { return [] }
    var paths: Set<String> = []

    for bms in connectedFolderBookmarkDicts(in: dict, activeUserAlias: activeUserAlias) {
        for (_, data) in bms {
            // 优先通过 resourceValues 读取书签路径，避免在 macOS 27.3 下每次调用
            // URL(resolvingBookmarkData:) 消费 Gemini.app 应用沙盒扩展向 stderr 打印 sandbox_extension_consume failed: 22。
            if let vals = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
               let rawPath = vals.path, !rawPath.isEmpty {
                let p = canonicalPath(rawPath)
                if isAllowedMountRoot(p) && FileManager.default.fileExists(atPath: p) {
                    paths.insert(p)
                    continue
                }
            }
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), !isStale {
                let p = canonicalPath(url.path)
                if isAllowedMountRoot(p) {
                    paths.insert(p)
                }
            }
        }
    }
    if ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"] != nil,
       let testArr = dict["test_connected_folders"] as? [String] {
        for raw in testArr {
            let p = canonicalPath(raw)
            if isAllowedMountRoot(p) {
                paths.insert(p)
            }
        }
    }
    return paths.sorted()
}

func findBestConnectedRoot(targetCanonical: String, roots: [String]) -> String? {
    var best: String? = nil
    for raw in roots {
        let r = canonicalPath(raw)
        guard isPath(targetCanonical, under: r) else { continue }
        if best == nil || r.count > best!.count {
            best = r
        }
    }
    return best
}

func recommendedRootsStatus(connected: [String]) -> [String: Bool] {
    var out: [String: Bool] = [:]
    for r in kRecommendedRoots {
        let canon = canonicalPath(r)
        out[canon] = connected.contains(canon)
    }
    return out
}

// MARK: - AX Helpers

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
    return err == .success ? val : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String {
    return axAttr(el, name) as? String ?? ""
}

func axBool(_ el: AXUIElement, _ name: String) -> Bool? {
    if let b = axAttr(el, name) as? Bool { return b }
    if let n = axAttr(el, name) as? NSNumber { return n.boolValue }
    return nil
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    if AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] {
        return arr
    }
    return []
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return axAttr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard let pVal = axAttr(el, kAXPositionAttribute),
          let sVal = axAttr(el, kAXSizeAttribute) else { return nil }
    guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}

func axFind(_ el: AXUIElement, maxDepth: Int = kDefaultMaxAXDepth, depth: Int = 0, pred: (AXUIElement) -> Bool) -> AXUIElement? {
    if pred(el) { return el }
    if depth >= maxDepth { return nil }
    for c in axChildren(el) {
        if let f = axFind(c, maxDepth: maxDepth, depth: depth + 1, pred: pred) {
            return f
        }
    }
    return nil
}

func axFindAll(_ el: AXUIElement, maxDepth: Int = kDefaultMaxAXDepth, depth: Int = 0, pred: (AXUIElement) -> Bool, out: inout [AXUIElement]) {
    if pred(el) { out.append(el) }
    if depth >= maxDepth { return }
    for c in axChildren(el) {
        axFindAll(c, maxDepth: maxDepth, depth: depth + 1, pred: pred, out: &out)
    }
}

func axFindAllSkippingOutline(
    _ el: AXUIElement,
    maxDepth: Int = kDefaultMaxAXDepth,
    depth: Int = 0,
    pred: (AXUIElement) -> Bool,
    out: inout [AXUIElement]
) {
    if axString(el, kAXRoleAttribute) == "AXOutline" { return }
    if pred(el) { out.append(el) }
    if depth >= maxDepth { return }
    for c in axChildren(el) {
        axFindAllSkippingOutline(c, maxDepth: maxDepth, depth: depth + 1, pred: pred, out: &out)
    }
}

@discardableResult
func axPress(_ el: AXUIElement) -> AXError {
    return AXUIElementPerformAction(el, kAXPressAction as CFString)
}

@discardableResult
func axCancel(_ el: AXUIElement) -> AXError {
    return AXUIElementPerformAction(el, kAXCancelAction as CFString)
}

func waitUntil(timeoutSec: Double, intervalMs: UInt32 = kDefaultPollIntervalMs, _ cond: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSec)
    while Date() < deadline {
        if cond() { return true }
        usleep(intervalMs * 1000)
    }
    return cond()
}

// MARK: - Process Helper (Strictly Background, No Window Raising)

func runProcess(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

// MARK: - Gemini Window Helpers

func getGeminiApp() -> NSRunningApplication? {
    return NSRunningApplication.runningApplications(withBundleIdentifier: kGeminiBundleID).first
}

func ensureGeminiRunning() -> NSRunningApplication? {
    // 绝不恢复隐藏或激活窗口：实测隐藏/最小化状态下 AX 树和全部后台复用派发均可用。
    if let app = getGeminiApp() {
        return app
    }
    guard FileManager.default.fileExists(atPath: kGeminiAppPath) else { return nil }
    // -g 后台启动不激活，-j 隐藏启动不弹出窗口
    _ = runProcess("/usr/bin/open", ["-g", "-j", "-a", kGeminiAppPath])
    _ = waitUntil(timeoutSec: kAppLaunchTimeoutSec, intervalMs: 250) { getGeminiApp() != nil }
    usleep(800_000) // 依据: 冷启动后等待 AX 树初始化; 未验证: 极慢冷启是否需更久
    return getGeminiApp()
}

func getMainWindow(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let candidates = windows.filter { w in
        let sub = axString(w, kAXSubroleAttribute)
        let id = axString(w, "AXIdentifier")
        if sub != "AXStandardWindow" || id == "open-panel" { return false }
        if let f = axFrame(w), f.height < kMainWindowMinHeight { return false }
        return true
    }
    if let main = candidates.first(where: { let t = axString($0, kAXTitleAttribute); return t == "Gemini" || t.hasPrefix("Gemini -") || t.hasPrefix("Gemini –") }) {
        return main
    }
    return candidates.first
}

func getOpenPanel(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return windows.first { axString($0, "AXIdentifier") == "open-panel" }
}

func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber { return num.boolValue }
    return false
}

func isDisplayAsleep() -> Bool {
    return CGDisplayIsAsleep(CGMainDisplayID()) != 0
}

private typealias MKBGetDeviceLockStateFn = @convention(c) (CFDictionary?) -> Int32
private typealias NotifyRegisterCheckFn = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<Int32>) -> UInt32
private typealias NotifyGetStateFn = @convention(c) (Int32, UnsafeMutablePointer<UInt64>) -> UInt32
private typealias NotifyCancelFn = @convention(c) (Int32) -> UInt32
private typealias SACScreenSaverIsRunningFn = @convention(c) () -> Int32
private typealias SACScreenSaverStopNowFn = @convention(c) () -> Void

private enum LockStateBridge {
    static let mkbGetDeviceLockState: MKBGetDeviceLockStateFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag", RTLD_LAZY),
              let sym = dlsym(handle, "MKBGetDeviceLockState") else {
            return nil
        }
        return unsafeBitCast(sym, to: MKBGetDeviceLockStateFn.self)
    }()

    static let loginFrameworkHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY)
    }()

    static let sacScreenSaverIsRunning: SACScreenSaverIsRunningFn? = {
        guard let handle = loginFrameworkHandle,
              let sym = dlsym(handle, "SACScreenSaverIsRunning") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACScreenSaverIsRunningFn.self)
    }()

    static let sacScreenSaverStopNow: SACScreenSaverStopNowFn? = {
        guard let handle = loginFrameworkHandle,
              let sym = dlsym(handle, "SACScreenSaverStopNow") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACScreenSaverStopNowFn.self)
    }()

    // Darwin 的 RTLD_DEFAULT 在 C 头中定义为 (void *)-2，Swift 下通过 UnsafeMutableRawPointer 构造避免模块宏差异。
    static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    static let notifyRegisterCheck: NotifyRegisterCheckFn? = {
        guard let sym = dlsym(rtldDefault, "notify_register_check") else { return nil }
        return unsafeBitCast(sym, to: NotifyRegisterCheckFn.self)
    }()
    static let notifyGetState: NotifyGetStateFn? = {
        guard let sym = dlsym(rtldDefault, "notify_get_state") else { return nil }
        return unsafeBitCast(sym, to: NotifyGetStateFn.self)
    }()
    static let notifyCancel: NotifyCancelFn? = {
        guard let sym = dlsym(rtldDefault, "notify_cancel") else { return nil }
        return unsafeBitCast(sym, to: NotifyCancelFn.self)
    }()
}

/// 读取 CGSSessionScreenLockedTime（Unix 秒时间戳，兼容 Double/Int/NSNumber）；缺失返回 nil。
func getScreenLockedTime() -> Double? {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
          let raw = dict["CGSSessionScreenLockedTime"] else {
        return nil
    }
    if let d = raw as? Double { return d }
    if let i = raw as? Int { return Double(i) }
    if let num = raw as? NSNumber { return num.doubleValue }
    return nil
}

/// 返回免密宽限期剩余秒数（仅在锁屏态且存在时间戳时有值）。
func getGraceRemainingSec() -> Int? {
    guard isScreenLocked(), let lockedTime = getScreenLockedTime() else { return nil }
    return max(0, Int(floor(lockedTime - Date().timeIntervalSince1970)))
}

/// 查询屏保是否正在运行（login.framework 符号缺失时返回 false）。
func isScreenSaverRunning() -> Bool {
    guard let fn = LockStateBridge.sacScreenSaverIsRunning else { return false }
    return fn() != 0
}

/// 查询 macOS Keybag 锁状态：0=Unlocked，1=Locked（需密码），2=Locking（免密宽限期），3=Disabled（免密）；符号缺失返回 nil。
func getKeybagLockState() -> Int32? {
    guard let fn = LockStateBridge.mkbGetDeviceLockState else { return nil }
    return fn(nil)
}

/// 查询系统是否正在显示锁屏密码界面（Darwin notify 状态非 0 视为正在显示；符号缺失或查询失败返回 nil，调用方按 fail-safe 处理）。
func isScreenLockUIShowing() -> Bool? {
    guard let registerCheck = LockStateBridge.notifyRegisterCheck,
          let getState = LockStateBridge.notifyGetState,
          let cancel = LockStateBridge.notifyCancel else {
        return nil
    }
    var token: Int32 = 0
    let regStatus = "com.apple.sessionagent.screenLockUIIsShowing".withCString { cName in
        registerCheck(cName, &token)
    }
    guard regStatus == 0 else { return nil }
    defer { _ = cancel(token) }
    var state: UInt64 = 0
    guard getState(token, &state) == 0 else { return nil }
    return state != 0
}

/// 严格 fail-safe 判定是否需要密码解锁：未知/缺失/负值/宽限期已到期或余量 <=5s 一律按需要密码处理，宁可不唤醒也不误亮屏。
func isPasswordRequired() -> Bool {
    if !isScreenLocked() { return false }
    guard let lockUIShowing = isScreenLockUIShowing(), !lockUIShowing else {
        return true
    }
    guard let state = getKeybagLockState(), state == 0 || state == 2 || state == 3 else {
        return true
    }
    guard let lockedTime = getScreenLockedTime(), lockedTime > 0 else {
        return true
    }
    // 预留 5s 安全裕量：涵盖立即锁屏(⌘⌃Q)、“需要密码=立即”及宽限期临界到期场景。
    if Date().timeIntervalSince1970 + 5.0 >= lockedTime {
        return true
    }
    return false
}

/// 仅在已二次确认非真密码锁屏态后调用 SACScreenSaverStopNow 解除免密屏保护盾。
func stopScreenSaverIfSafe() {
    guard !isPasswordRequired(), let fn = LockStateBridge.sacScreenSaverStopNow else { return }
    fn()
}

/// 异步拉起 caffeinate -u -t <seconds>，重定向标准流避免阻塞调用方读取 stdout 管道或拖慢轮询首帧。
private func spawnCaffeinateWake(seconds: Int = 5) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    p.arguments = ["-u", "-t", String(seconds)]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

/// 统一安全唤醒：真密码锁屏绝不执行 caffeinate 或 SACScreenSaverStopNow；免密宽限期先唤醒显示器并按需停止屏保。
func wakeDisplayAndDismissGraceLockIfSafe(_ axApp: AXUIElement) -> AXUIElement? {
    guard !isPasswordRequired() else { return nil }
    if !isScreenLocked() && !isDisplayAsleep() {
        return getMainWindow(axApp)
    }
    spawnCaffeinateWake(seconds: 5)
    var triedStopSaver = false
    if isScreenLocked() && !isPasswordRequired() && isScreenSaverRunning() {
        stopScreenSaverIfSafe()
        triedStopSaver = true
    }
    let fallbackStopAt = Date().addingTimeInterval(0.6)
    let deadline = Date().addingTimeInterval(4.5)
    while Date() < deadline {
        if isPasswordRequired() { return nil }
        if !isScreenLocked(), let mw = getMainWindow(axApp) {
            return mw
        }
        if !triedStopSaver && isScreenLocked() && Date() >= fallbackStopAt {
            stopScreenSaverIfSafe()
            triedStopSaver = true
        }
        usleep(150 * 1000)
    }
    if isPasswordRequired() { return nil }
    return isScreenLocked() ? nil : getMainWindow(axApp)
}

/// 便捷封装：优先直接取主窗口；拿不到且处于免密护盾或显示器休眠时走安全唤醒。
func getMainWindowWithSafeWake(_ axApp: AXUIElement) -> AXUIElement? {
    if let mw = getMainWindow(axApp) { return mw }
    guard !isPasswordRequired(), isScreenLocked() || isDisplayAsleep() else { return nil }
    return wakeDisplayAndDismissGraceLockIfSafe(axApp)
}

func mainWindowUnavailableError(_ fallback: String) -> String {
    if isPasswordRequired() {
        let keybagState = getKeybagLockState()
        let stateText = keybagState.map { String($0) } ?? "nil"
        let detail: String = {
            let lockUI = isScreenLockUIShowing()
            if lockUI == true { return "锁屏密码界面已显示" }
            if lockUI == nil { return "无法读取锁屏界面状态" }
            guard let state = keybagState, state == 0 || state == 2 || state == 3 else {
                return "Keybag 处于需密码状态"
            }
            guard let lt = getScreenLockedTime(), lt > 0 else { return "宽限时间缺失" }
            return Date().timeIntervalSince1970 + 5.0 >= lt ? "宽限期已到期或为立即锁屏" : "Keybag 处于需密码状态"
        }()
        return "\(fallback)（macOS 当前处于真密码锁屏状态，keybag_lock_state=\(stateText)，\(detail)，已跳过自动唤醒；请解锁屏幕后重试）"
    }
    if isScreenLocked() {
        return "\(fallback)（macOS 当前处于免密屏保/熄屏护盾态，尝试安全唤醒后仍未恢复；请轻触屏幕或解锁后重试）"
    }
    if isDisplayAsleep() {
        return "\(fallback)（macOS 显示器当前处于休眠/息屏状态，请唤醒屏幕或运行 caffeinate -dimsu 后重试）"
    }
    return fallback
}

func ensureMainWindow(_ axApp: AXUIElement, app: NSRunningApplication) -> AXUIElement? {
    // 最小化、隐藏(⌘H)、压在别的窗口下、桌面最上但非前台四种状态均可直接拿到主窗口，严禁做任何恢复/抬升动作。
    if let mw = getMainWindow(axApp) { return mw }

    // 真密码锁屏绝不唤醒、不 open googlegemini://newchat，快速失败避免误亮屏或产生空草稿。
    if isPasswordRequired() { return nil }

    // 免密屏保护盾或显示器休眠时先尝试安全唤醒；若唤醒后仍处于锁屏护盾态，直接返回 nil 防止盲目建空草稿。
    if isScreenLocked() || isDisplayAsleep() {
        if let mw = wakeDisplayAndDismissGraceLockIfSafe(axApp) {
            return mw
        }
        if isScreenLocked() { return nil }
    }

    // 仅在真正完全没有主窗口（如用户 ⌘W 关窗或冷启动未建窗）时后台建窗，并立即保持隐藏或最小化，避免停留在屏幕上。
    let wasHidden = app.isHidden
    var created = false
    if let mb = axAttr(axApp, kAXMenuBarAttribute) {
        let openTitles = Set(["打开应用", "Open App", "Open Gemini"])
        if let openItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: { openTitles.contains(axString($0, kAXTitleAttribute)) }) {
            axPress(openItem)
            created = waitUntil(timeoutSec: kWindowAppearTimeoutSec, intervalMs: 120) { getMainWindow(axApp) != nil }
        }
    }
    if !created {
        _ = runProcess("/usr/bin/open", ["-g", "googlegemini://newchat"])
        created = waitUntil(timeoutSec: 8.0, intervalMs: 150) { getMainWindow(axApp) != nil }
    }
    guard let mw = getMainWindow(axApp) else { return nil }
    if wasHidden {
        _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue)
    } else {
        _ = AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    }
    return getMainWindow(axApp) ?? mw
}

func dismissStaleDialogs(_ axApp: AXUIElement) {
    if let mw = getMainWindow(axApp),
       let menu = axFind(mw, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
        axCancel(menu)
        _ = waitUntil(timeoutSec: 1.5, intervalMs: 50) {
            guard let w = getMainWindow(axApp) else { return true }
            return axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) == nil
        }
    }
    if let panel = getOpenPanel(axApp) {
        if let cancelBtn = axFind(panel, maxDepth: 6, pred: { axString($0, "AXIdentifier") == "CancelButton" }) {
            axPress(cancelBtn)
            _ = waitUntil(timeoutSec: 2.0) { getOpenPanel(axApp) == nil }
        }
    }
    if let mw = getMainWindow(axApp) {
        if let sheet = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            if let cancelBtn = axFind(sheet, maxDepth: 6, pred: {
                axString($0, "AXIdentifier") == "action-button-2" ||
                axString($0, kAXDescriptionAttribute) == "取消" ||
                axString($0, kAXDescriptionAttribute) == "Cancel"
            }) {
                axPress(cancelBtn)
                _ = waitUntil(timeoutSec: 2.0) {
                    axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) == nil
                }
            }
        }
    }
}

func findComposerTextArea(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 20 : 16
    let matchPreferred: (AXUIElement) -> Bool = { el in
        guard axString(el, kAXRoleAttribute) == "AXTextArea" else { return false }
        let desc = axString(el, kAXDescriptionAttribute)
        let help = axString(el, kAXHelpAttribute)
        return desc.contains("分配任务") || desc.contains("接下来做什么") || desc.contains("问问") ||
               desc.contains("Assign") || desc.contains("Ask") || desc.lowercased().contains("what's next") ||
               help.contains("Gemini") || !desc.isEmpty
    }
    if let hit = axFind(root, maxDepth: depthLimit, pred: matchPreferred)
        ?? axFind(root, maxDepth: depthLimit, pred: { axString($0, kAXRoleAttribute) == "AXTextArea" }) {
        return hit
    }
    if root !== mw {
        return axFind(mw, maxDepth: 20, pred: matchPreferred)
            ?? axFind(mw, maxDepth: 20, pred: { axString($0, kAXRoleAttribute) == "AXTextArea" })
    }
    return nil
}

func findStopButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 18 : 14
    return axFind(root, maxDepth: depthLimit, pred: { axString($0, "AXIdentifier") == "stop_button" })
}

func findSendButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 18 : 14
    return axFind(root, maxDepth: depthLimit, pred: { axString($0, "AXIdentifier") == "send_button" })
}

func findFolderButton(_ mw: AXUIElement) -> AXUIElement? {
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        return d == "文件夹" || d == "Folders" || d == "Folder"
    })
}

func hasRemoveFolderButton(_ mw: AXUIElement) -> Bool {
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let h = axString(el, kAXHelpAttribute)
        let d = axString(el, kAXDescriptionAttribute)
        return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
    }) != nil
}

func hasExactFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
    guard hasRemoveFolderButton(mw) else { return false }
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return d == expectedName && h == expectedName
    }) != nil
}

func hasSelectedFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return (d == expectedName && h == expectedName) || h == "移除此选择" || h == "Remove this selection"
    }) != nil
}

func isInTaskMode(_ mw: AXUIElement) -> Bool {
    if findFolderButton(mw) != nil { return true }
    if hasRemoveFolderButton(mw) { return true }
    if let ta = findComposerTextArea(mw) {
        let d = axString(ta, kAXDescriptionAttribute)
        if d.contains("分配任务") || d.lowercased().contains("assign") || d.lowercased().contains("task") {
            return true
        }
    }
    if let btn = axFind(mw, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
        let h = axString(btn, kAXHelpAttribute)
        if h.contains("切换到对话") || h.lowercased().contains("switch to chat") {
            return true
        }
    }
    return false
}

// MARK: - Zero-Popup Sidebar Mounted Conversation Reuse Engine

struct SidebarConvItem {
    var id: String
    var desc: String
    var element: AXUIElement
}

func findSplitGroupChildren(_ mw: AXUIElement) -> [AXUIElement] {
    guard let split = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSplitGroup" }) else {
        return []
    }
    return axChildren(split)
}

func findSplitGroupPanes(_ mw: AXUIElement) -> [AXUIElement] {
    // AXSplitGroup 子节点为 [Sidebar AXGroup, AXSplitter, Content AXGroup]；
    // 过滤掉 AXSplitter，避免把分割线误当成内容区容器（否则 ?? mw 兜底不生效且 stop_button 检测恒为 false）。
    return findSplitGroupChildren(mw).filter { axString($0, kAXRoleAttribute) != "AXSplitter" }
}

func findSidebarContainer(_ mw: AXUIElement) -> AXUIElement? {
    let panes = findSplitGroupPanes(mw)
    if panes.count >= 2 { return panes[0] }
    if let first = panes.first,
       axFind(first, maxDepth: 4, pred: {
           axString($0, kAXRoleAttribute) == "AXOutline" || axString($0, "AXIdentifier") == "sidebar_toggle"
       }) != nil {
        return first
    }
    return nil
}

func findContentContainer(_ mw: AXUIElement) -> AXUIElement? {
    let panes = findSplitGroupPanes(mw)
    if panes.count >= 2 { return panes.last }
    if let only = panes.first,
       axFind(only, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) == nil {
        return only
    }
    return nil
}

func listSidebarConversations(_ mw: AXUIElement) -> [SidebarConvItem] {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 16 : 12
    var buttons: [AXUIElement] = []
    axFindAll(root, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }, out: &buttons)
    return buttons.map { btn in
        SidebarConvItem(
            id: axString(btn, "AXIdentifier"),
            desc: axString(btn, kAXDescriptionAttribute),
            element: btn
        )
    }
}

func findSidebarConversationById(_ mw: AXUIElement, convId: String) -> SidebarConvItem? {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 16 : 12
    guard let btn = axFind(root, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier") == convId
    }) else {
        return nil
    }
    return SidebarConvItem(
        id: convId,
        desc: axString(btn, kAXDescriptionAttribute),
        element: btn
    )
}

func hasAnySidebarConversation(_ mw: AXUIElement) -> Bool {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 16 : 12
    return axFind(root, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }) != nil
}

func ensureSidebarVisible(_ axApp: AXUIElement) -> Bool {
    guard let mw = getMainWindow(axApp) else { return false }
    if hasAnySidebarConversation(mw) { return true }
    if let toggle = axFind(mw, maxDepth: 10, pred: { axString($0, "AXIdentifier") == "sidebar_toggle" }) {
        axPress(toggle)
        return waitUntil(timeoutSec: kSidebarToggleTimeoutSec, intervalMs: 80) {
            guard let w = getMainWindow(axApp) else { return false }
            return hasAnySidebarConversation(w)
        }
    }
    return false
}

func isSidebarItemNeedsAttention(_ desc: String) -> Bool {
    let lower = desc.lowercased()
    return desc.contains("需要注意") || lower.contains("needs attention")
}

func isSidebarItemBusy(_ desc: String) -> Bool {
    let lower = desc.lowercased()
    if desc.contains("进行中") || desc.contains("正在") {
        return true
    }
    if lower.contains("in progress") || lower.contains("running") {
        return true
    }
    return false
}

func isSidebarItemBusyOrNeedsAttention(_ desc: String) -> Bool {
    return isSidebarItemBusy(desc) || isSidebarItemNeedsAttention(desc)
}

// 未验证: maxDepth 20 沿用本文件其他 AX 遍历的深度,12-11 起看复用对话认错/漏认再调
func collectNonSidebarTexts(_ el: AXUIElement, maxDepth: Int = 20, depth: Int = 0, out: inout [String]) {
    if depth > maxDepth { return }
    let role = axString(el, kAXRoleAttribute)
    // 跳过侧边栏列表，避免把其他会话的标题误当成当前会话正文
    if role == "AXOutline" { return }
    if role == "AXHeading" || role == "AXStaticText" {
        let d = axString(el, kAXDescriptionAttribute)
        let v = axString(el, kAXValueAttribute)
        if !d.isEmpty { out.append(d) }
        if !v.isEmpty && v != d { out.append(v) }
    }
    for c in axChildren(el) {
        collectNonSidebarTexts(c, maxDepth: maxDepth, depth: depth + 1, out: &out)
    }
}

func conversationMatchesMountDir(_ mw: AXUIElement, mountCanonical: String, allConnected: [String]) -> Bool {
    let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
    guard hasExactFolderChip(mw, expectedName: mountBase) else { return false }

    var texts: [String] = []
    collectNonSidebarTexts(mw, maxDepth: 20, out: &texts)
    let joined = texts.joined(separator: "\n")

    // 严禁借用用户自己的普通聊天：仅允许复用带有 gemini-app-run 特征的自动化任务会话
    let isAutomatedTaskConv = joined.contains(".gemini-task/") ||
        joined.contains("项目工作目录是 ") ||
        joined.contains("[gapp-pool]") ||
        joined.contains("绝对路径 ")
    if !isAutomatedTaskConv {
        return false
    }

    // 检查是否存在同 basename 的其他已连接目录（如 ~/work 与 ~/Projects/work）
    let sameBaseOthers = allConnected.filter { other in
        other != mountCanonical && URL(fileURLWithPath: other).lastPathComponent == mountBase
    }

    let mountMarkers = [
        mountCanonical + "/",
        mountCanonical + "）",
        mountCanonical + ")",
        "mount=" + mountCanonical,
    ]
    let hasPositivePath = mountMarkers.contains { joined.contains($0) }

    for other in sameBaseOthers {
        let otherMarkers = [
            other + "/",
            other + "）",
            other + ")",
            "mount=" + other,
        ]
        if otherMarkers.contains(where: { joined.contains($0) }) && !hasPositivePath {
            return false
        }
    }

    if !sameBaseOthers.isEmpty {
        // 同名目录消歧：必须命中完整路径证据，防止挂错目录
        return hasPositivePath
    }
    return true
}

func conversationBodyHasMountPath(_ mw: AXUIElement, mountCanonical: String) -> Bool {
    var texts: [String] = []
    collectNonSidebarTexts(mw, maxDepth: 20, out: &texts)
    let joined = texts.joined(separator: "\n")
    let mountMarkers = [
        mountCanonical + "/",
        mountCanonical + "）",
        mountCanonical + ")",
        "mount=" + mountCanonical,
    ]
    return mountMarkers.contains { joined.contains($0) }
}

func isConversationIdleAndReady(_ mw: AXUIElement) -> Bool {
    // 若正在生成（存在 stop_button），绝不复用，防止串话
    if findStopButton(mw) != nil {
        return false
    }
    if findBackupLimitContinueButton(mw) != nil {
        return false
    }
    guard let ta = findComposerTextArea(mw) else { return false }
    if let enabled = axBool(ta, kAXEnabledAttribute), !enabled {
        return false
    }
    return true
}

func axDouble(_ el: AXUIElement, _ name: String) -> Double? {
    if let n = axAttr(el, name) as? NSNumber { return n.doubleValue }
    if let d = axAttr(el, name) as? Double { return d }
    if let s = axAttr(el, name) as? String, let d = Double(s) { return d }
    return nil
}

func axParent(_ el: AXUIElement) -> AXUIElement? {
    guard let obj = axAttr(el, kAXParentAttribute) else { return nil }
    return (obj as! AXUIElement)
}

func isElementOrRowSelected(_ btn: AXUIElement) -> (btnSelected: Bool, btnValueSelected: Bool, parentRowSelected: Bool) {
    let btnSel = (axBool(btn, kAXSelectedAttribute) == true)
    let valSel = (axBool(btn, kAXValueAttribute) == true) || (axString(btn, kAXValueAttribute) == "1")
    var rowSel = false
    var cur: AXUIElement? = btn
    for _ in 0..<3 {
        guard let parent = cur.flatMap({ axParent($0) }) else { break }
        let role = axString(parent, kAXRoleAttribute)
        if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
            if axBool(parent, kAXSelectedAttribute) == true {
                rowSel = true
                break
            }
        }
        if role == "AXOutline" || role == "AXScrollArea" { break }
        cur = parent
    }
    return (btnSel, valSel, rowSel)
}

/// 纯函数：当侧栏按钮 AXPress 失败（如 AXError -25205，常见于会话本就是当前选中项）时，判断是否已选中并可安全继续。
func shouldProceedAfterSidebarPressFailure(
    pressErrRaw: Int32,
    btnSelected: Bool,
    btnValueSelected: Bool,
    parentRowSelected: Bool,
    otherSidebarSelected: Bool,
    bodyMatchesMount: Bool
) -> Bool {
    if pressErrRaw == AXError.success.rawValue { return true }
    if btnSelected || btnValueSelected || parentRowSelected { return true }
    if !otherSidebarSelected && bodyMatchesMount { return true }
    return false
}

func isSidebarConversationAlreadySelected(
    _ btn: AXUIElement,
    convId: String,
    window mw: AXUIElement,
    mountCanonical: String,
    allConnected: [String]
) -> Bool {
    let sel = isElementOrRowSelected(btn)
    if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
        return true
    }
    let otherSelected = listSidebarConversations(mw).contains { item in
        if item.id == convId { return false }
        let other = isElementOrRowSelected(item.element)
        return other.btnSelected || other.btnValueSelected || other.parentRowSelected
    }
    let bodyMatches = findComposerTextArea(mw) != nil &&
        conversationMatchesMountDir(mw, mountCanonical: mountCanonical, allConnected: allConnected) &&
        conversationBodyHasMountPath(mw, mountCanonical: mountCanonical)
    return shouldProceedAfterSidebarPressFailure(
        pressErrRaw: AXError.actionUnsupported.rawValue,
        btnSelected: sel.btnSelected,
        btnValueSelected: sel.btnValueSelected,
        parentRowSelected: sel.parentRowSelected,
        otherSidebarSelected: otherSelected,
        bodyMatchesMount: bodyMatches
    )
}

func findSidebarScrollArea(_ mw: AXUIElement) -> AXUIElement? {
    if let sidebar = findSidebarContainer(mw) {
        if let area = axFind(sidebar, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXScrollArea" }) {
            return area
        }
    }
    return axFind(mw, maxDepth: 14, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXScrollArea" else { return false }
        return axFind(el, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) != nil
    })
}

func findSidebarVerticalScrollBar(_ mw: AXUIElement) -> AXUIElement? {
    guard let area = findSidebarScrollArea(mw) else { return nil }
    if let obj = axAttr(area, kAXVerticalScrollBarAttribute) {
        return (obj as! AXUIElement)
    }
    return axFind(area, maxDepth: 3, pred: { el in
        axString(el, kAXRoleAttribute) == "AXScrollBar" &&
        axString(el, kAXOrientationAttribute) == "AXVerticalOrientation"
    })
}

func readSidebarScrollPos(_ mw: AXUIElement) -> Double? {
    guard let sb = findSidebarVerticalScrollBar(mw) else { return nil }
    return axDouble(sb, kAXValueAttribute)
}

@discardableResult
func setSidebarScrollPos(_ mw: AXUIElement, value: Double) -> Bool {
    guard let sb = findSidebarVerticalScrollBar(mw) else { return false }
    let clamped = min(1.0, max(0.0, value))
    return AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped) as CFTypeRef) == .success
}

struct SidebarScrollSearchResult {
    var item: SidebarConvItem?
    var scrolled: Bool
    var scrollBefore: Double?
}

/// 在侧边栏查找目标会话：先查当前可视区；找不到时用 AXVerticalScrollBar 逐屏扫描（绝不截屏、不抢焦点、不切前台）。
/// 调用方结束操作后须调用 restoreSidebarScrollPosition 还原滚动位置。
func findSidebarConversationWithScroll(_ axApp: AXUIElement, convId: String) -> SidebarScrollSearchResult {
    guard let mw = getMainWindow(axApp) else {
        return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
    }
    let scrollBefore = readSidebarScrollPos(mw)
    if let direct = findSidebarConversationById(mw, convId: convId) {
        return SidebarScrollSearchResult(item: direct, scrolled: false, scrollBefore: scrollBefore)
    }
    guard let origPos = scrollBefore else {
        return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
    }

    // 生成全量扫描位置序列：先从当前位置向下到底，再从顶部回到当前位置，覆盖 [0.0, 1.0] 全范围
    var targets: [Double] = []
    var pos = origPos + kSidebarScrollStep
    while pos < 1.0 && targets.count < kSidebarMaxScrollSteps {
        targets.append(pos)
        pos += kSidebarScrollStep
    }
    if origPos < 1.0 && targets.count < kSidebarMaxScrollSteps {
        targets.append(1.0)
    }
    if origPos > 0.0 && targets.count < kSidebarMaxScrollSteps {
        var topPos = 0.0
        while topPos < origPos && targets.count < kSidebarMaxScrollSteps {
            targets.append(topPos)
            topPos += kSidebarScrollStep
        }
    }

    var didScroll = false
    for target in targets {
        guard let wNow = getMainWindow(axApp) else { break }
        if !setSidebarScrollPos(wNow, value: target) { break }
        didScroll = true
        usleep(kSidebarScrollSettleUs)
        guard let wAfter = getMainWindow(axApp) else { break }
        if let found = findSidebarConversationById(wAfter, convId: convId) {
            _ = AXUIElementPerformAction(found.element, "AXScrollToVisible" as CFString)
            return SidebarScrollSearchResult(item: found, scrolled: didScroll, scrollBefore: scrollBefore)
        }
    }
    return SidebarScrollSearchResult(item: nil, scrolled: didScroll, scrollBefore: scrollBefore)
}

func restoreSidebarScrollPosition(_ axApp: AXUIElement, scrollBefore: Double?, didScroll: Bool) -> Double? {
    guard let mw = getMainWindow(axApp) else { return nil }
    if didScroll, let orig = scrollBefore {
        _ = setSidebarScrollPos(mw, value: orig)
        usleep(kSidebarScrollRestoreUs)
        if let wAfter = getMainWindow(axApp) {
            return readSidebarScrollPos(wAfter)
        }
    }
    return readSidebarScrollPos(mw)
}

struct ReuseSelectionOutcome {
    var ok: Bool
    var convId: String?
    var skippedBusyCount: Int
    var preferredBusyCount: Int
    var invalidRegisteredConvIds: [String]
    var error: String?
}

/// 纯零弹窗复用已挂载指定父目录的空闲会话：只做 AXPress 侧边栏切换与 AX 校验，绝不触发 ConnectedFolderNSMenu。
func selectReusableMountedConversation(
    _ axApp: AXUIElement,
    mountCanonical: String,
    preferredConvIds: [String],
    excludedConvIds: Set<String>
) -> ReuseSelectionOutcome {
    guard ensureSidebarVisible(axApp), let mw = getMainWindow(axApp) else {
        return ReuseSelectionOutcome(
            ok: false,
            convId: nil,
            skippedBusyCount: 0,
            preferredBusyCount: 0,
            invalidRegisteredConvIds: [],
            error: "未能展开或读取 Gemini 侧边栏会话列表"
        )
    }

    let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
    let allConnected = readAuthorizedConnectedFolders()
    let allItems = listSidebarConversations(mw)
    var byId: [String: SidebarConvItem] = [:]
    for it in allItems { byId[it.id] = it }

    var skippedBusy = 0
    var preferredBusy = 0
    var invalidRegistered: [String] = []
    var orderedCandidates: [(item: SidebarConvItem, registered: Bool)] = []
    var seen: Set<String> = []

    // 1. 优先尝试池中已登记、空闲且轮数最少的会话
    for cid in preferredConvIds {
        if excludedConvIds.contains(cid) {
            continue
        }
        guard let it = byId[cid] else { continue }
        if isSidebarItemBusyOrNeedsAttention(it.desc) {
            skippedBusy += 1
            preferredBusy += 1
            continue
        }
        orderedCandidates.append((it, true))
        seen.insert(cid)
    }

    // 2. 其次扫描侧边栏其他未排除的空闲自动化会话（仅限最多 kMaxReuseScanCandidates 条）
    var extraCount = 0
    for it in allItems {
        if seen.contains(it.id) { continue }
        if excludedConvIds.contains(it.id) {
            continue
        }
        if isSidebarItemBusyOrNeedsAttention(it.desc) {
            skippedBusy += 1
            continue
        }
        orderedCandidates.append((it, false))
        seen.insert(it.id)
        extraCount += 1
        if extraCount >= kMaxReuseScanCandidates { break }
    }

    for cand in orderedCandidates {
        // 每次点击前重新定位该按钮，防止列表重排导致句柄失效
        guard let wNow = getMainWindow(axApp),
              let btnNow = axFind(wNow, maxDepth: 16, pred: {
                  axString($0, kAXRoleAttribute) == "AXButton" &&
                  axString($0, "AXIdentifier") == cand.item.id
              }) else {
            continue
        }
        if isSidebarItemBusyOrNeedsAttention(axString(btnNow, kAXDescriptionAttribute)) {
            skippedBusy += 1
            if cand.registered { preferredBusy += 1 }
            continue
        }
        let pressErr = axPress(btnNow)
        if pressErr != .success {
            let alreadySelected = isSidebarConversationAlreadySelected(
                btnNow,
                convId: cand.item.id,
                window: wNow,
                mountCanonical: mountCanonical,
                allConnected: allConnected
            )
            if !alreadySelected { continue }
        }

        let settled = waitUntil(timeoutSec: kConvSwitchTimeoutSec, intervalMs: 60) {
            guard let w2 = getMainWindow(axApp),
                  findComposerTextArea(w2) != nil else { return false }
            if let curBtn = findSidebarConversationById(w2, convId: cand.item.id) {
                let st = isElementOrRowSelected(curBtn.element)
                return st.btnSelected || st.btnValueSelected || st.parentRowSelected
            }
            return false
        }
        if !settled { continue }
        usleep(120_000) // 依据: 等待右侧正文与目录芯片完成渲染; 实测: 80-120ms 稳定

        guard let wCheck = getMainWindow(axApp) else { continue }
        if !isConversationIdleAndReady(wCheck) {
            skippedBusy += 1
            if cand.registered { preferredBusy += 1 }
            continue
        }
        if cand.registered {
            if hasExactFolderChip(wCheck, expectedName: mountBase) {
                return ReuseSelectionOutcome(
                    ok: true,
                    convId: cand.item.id,
                    skippedBusyCount: skippedBusy,
                    preferredBusyCount: preferredBusy,
                    invalidRegisteredConvIds: invalidRegistered,
                    error: nil
                )
            }
            invalidRegistered.append(cand.item.id)
        } else {
            if conversationMatchesMountDir(wCheck, mountCanonical: mountCanonical, allConnected: allConnected) &&
               conversationBodyHasMountPath(wCheck, mountCanonical: mountCanonical) {
                return ReuseSelectionOutcome(
                    ok: true,
                    convId: cand.item.id,
                    skippedBusyCount: skippedBusy,
                    preferredBusyCount: preferredBusy,
                    invalidRegisteredConvIds: invalidRegistered,
                    error: nil
                )
            }
        }
    }

    let invalidHint = invalidRegistered.isEmpty ? "" : "，已登记槽位目录不匹配 \(invalidRegistered.count) 个"
    return ReuseSelectionOutcome(
        ok: false,
        convId: nil,
        skippedBusyCount: skippedBusy,
        preferredBusyCount: preferredBusy,
        invalidRegisteredConvIds: invalidRegistered,
        error: "未找到已挂载 \(mountCanonical) 的空闲可复用会话（忙碌 \(skippedBusy) 个\(invalidHint)）。为避免弹出 ConnectedFolderNSMenu 导致浮窗与抢焦点，默认派发禁止弹窗建槽；请先一次性执行 `gemini-app-run prepare-pool --dir \(mountCanonical)` 预建会话槽位，或显式加 `--allow-folder-menu`。"
    )
}

// MARK: - Explicit Setup-Only New Task & Folder Menu (Never Called in Default Dispatch!)

struct FreshComposerObservation {
    let selectedConvId: String?
    let hasStopButton: Bool
    let hasStoppedResponseMarker: Bool
    let hasComposer: Bool
    let composerText: String?
    let sidebarReadable: Bool
}

/// Read kAXValueAttribute as String, returning nil when the AX read itself fails or is non-string
/// so callers can fail closed instead of mistaking an unreadable draft for an empty composer.
func axValueStringChecked(_ el: AXUIElement) -> String? {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &val)
    guard err == .success else { return nil }
    if let s = val as? String { return s }
    if let ns = val as? NSString { return ns as String }
    return nil
}

/// Pure evaluator verifying that the main window is on a fresh, empty new-conversation composer
/// (readable sidebar with no existing conversation selected, no active stop_button or stopped-response
/// history, and a readable empty composer text area). Used by runtime AX guards and self-tests.
func evaluateFreshEmptyComposerState(_ obs: FreshComposerObservation) -> (ok: Bool, reason: String?) {
    if !obs.sidebarReadable {
        return (false, "侧边栏不可读，无法确认未选中已有会话")
    }
    if let sid = obs.selectedConvId, !sid.isEmpty {
        return (false, "侧边栏仍选中已有会话(\(sid))")
    }
    if obs.hasStopButton {
        return (false, "内容区仍存在 stop_button（会话仍在生成）")
    }
    if obs.hasStoppedResponseMarker {
        return (false, "内容区存在历史回复/停止标记（非空白新会话）")
    }
    guard obs.hasComposer else {
        return (false, "未找到任务输入框(AXTextArea)")
    }
    guard let rawText = obs.composerText else {
        return (false, "输入框 AXValue 读取失败，拒绝将其视为空白")
    }
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
        return (false, "输入框非空（残留 \(trimmed.count) 字符）")
    }
    return (true, nil)
}

/// Return the AXIdentifier of the currently selected sidebar conversation, if any.
func findSelectedSidebarConvId(_ mw: AXUIElement) -> String? {
    for item in listSidebarConversations(mw) {
        let sel = isElementOrRowSelected(item.element)
        if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
            return item.id
        }
    }
    return nil
}

/// Check only inside the content container for stopped-response markers so sidebar titles cannot false-match.
func hasStoppedResponseMarkerInContent(_ mw: AXUIElement) -> Bool {
    guard let root = findContentContainer(mw) else { return false }
    let markers = [
        "you stopped this response",
        "你已停止此回答",
        "已停止生成",
        "response stopped",
    ]
    return axFind(root, maxDepth: 12, pred: { el in
        let role = axString(el, kAXRoleAttribute)
        guard role == "AXStaticText" || role == "AXHeading" else { return false }
        let combined = [
            axString(el, kAXValueAttribute),
            axString(el, kAXTitleAttribute),
            axString(el, kAXDescriptionAttribute),
        ].joined(separator: " ").lowercased()
        if combined.isEmpty { return false }
        return markers.contains { combined.contains($0) }
    }) != nil
}

/// Inspect the live Gemini main window and verify it is on a clean, unselected, empty new-session composer.
func isFreshEmptyComposerState(_ mw: AXUIElement) -> (ok: Bool, reason: String?) {
    var sidebarReadable = false
    if let sidebar = findSidebarContainer(mw) {
        var childrenRef: CFTypeRef?
        sidebarReadable = AXUIElementCopyAttributeValue(sidebar, kAXChildrenAttribute as CFString, &childrenRef) == .success
    }
    let selectedCid = sidebarReadable ? findSelectedSidebarConvId(mw) : nil
    let hasStop = findStopButton(mw) != nil
    let hasStoppedMarker = hasStoppedResponseMarkerInContent(mw)
    let ta = findComposerTextArea(mw)
    let composerText = ta.flatMap { axValueStringChecked($0) }
    return evaluateFreshEmptyComposerState(FreshComposerObservation(
        selectedConvId: selectedCid,
        hasStopButton: hasStop,
        hasStoppedResponseMarker: hasStoppedMarker,
        hasComposer: ta != nil,
        composerText: composerText,
        sidebarReadable: sidebarReadable
    ))
}

// MARK: - Explicit Setup-Only New Task & Folder Menu (Never Called in Default Dispatch!)

struct NewTaskSetupObservation {
    var triggered: Bool
    var windowAvailable: Bool
    var freshOk: Bool
    var freshReason: String?
    var selectedConvId: String?
    var inTaskMode: Bool
    var hasAssignModeControl: Bool
    var modeSwitched: Bool = true
    var postSetupWindowAvailable: Bool = true
    var postSetupFreshOk: Bool = true
    var postSetupFreshReason: String? = nil
    var postSetupSelectedConvId: String? = nil
}

struct NewTaskOutcome {
    var ok: Bool
    var failReason: String? = nil
    var failStage: String? = nil
    var error: String? = nil
    var selectedConvId: String? = nil
    var preSendFreshOk: Bool? = nil
}

func evaluateNewTaskSetupOutcome(_ obs: NewTaskSetupObservation) -> NewTaskOutcome {
    if !obs.triggered {
        return NewTaskOutcome(
            ok: false,
            failReason: "NEW_CHAT_TRIGGER_FAILED",
            failStage: "trigger_new_chat",
            error: "未能触发「发起新对话 / New Chat」菜单项或按钮（NEW_CHAT_TRIGGER_FAILED）",
            selectedConvId: obs.selectedConvId,
            preSendFreshOk: false
        )
    }
    if !obs.windowAvailable {
        return NewTaskOutcome(
            ok: false,
            failReason: "MAIN_WINDOW_LOST",
            failStage: "wait_fresh_session",
            error: "新建对话后主窗口句柄丢失（MAIN_WINDOW_LOST）",
            selectedConvId: obs.selectedConvId,
            preSendFreshOk: false
        )
    }
    if !obs.freshOk {
        let detail = obs.freshReason ?? "未进入空白新对话输入框状态"
        return NewTaskOutcome(
            ok: false,
            failReason: "FRESH_SESSION_NOT_READY",
            failStage: "wait_fresh_session",
            error: "新建对话后未就绪空白新会话（FRESH_SESSION_NOT_READY）：\(detail)",
            selectedConvId: obs.selectedConvId,
            preSendFreshOk: false
        )
    }
    if !obs.inTaskMode && !obs.hasAssignModeControl {
        return NewTaskOutcome(
            ok: false,
            failReason: "TASK_MODE_CONTROL_NOT_FOUND",
            failStage: "wait_task_mode_control",
            error: "新建对话后未找到任务模式切换控件 chat-input-mode-assign（TASK_MODE_CONTROL_NOT_FOUND）",
            selectedConvId: obs.selectedConvId,
            preSendFreshOk: true
        )
    }
    if !obs.modeSwitched {
        return NewTaskOutcome(
            ok: false,
            failReason: "TASK_MODE_SWITCH_FAILED",
            failStage: "switch_task_mode",
            error: "新建对话后切换到 Gemini 任务模式超时（TASK_MODE_SWITCH_FAILED）",
            selectedConvId: obs.selectedConvId,
            preSendFreshOk: obs.freshOk
        )
    }
    if !obs.postSetupWindowAvailable {
        return NewTaskOutcome(
            ok: false,
            failReason: "MAIN_WINDOW_LOST",
            failStage: "verify_post_setup",
            error: "切换到任务模式后主窗口句柄丢失（MAIN_WINDOW_LOST）",
            selectedConvId: obs.postSetupSelectedConvId ?? obs.selectedConvId,
            preSendFreshOk: false
        )
    }
    if !obs.postSetupFreshOk {
        let detail = obs.postSetupFreshReason ?? "任务模式就绪复核时已偏离空白新会话"
        return NewTaskOutcome(
            ok: false,
            failReason: "POST_SETUP_SESSION_DRIFT",
            failStage: "verify_post_setup",
            error: "切换到任务模式后空白新会话复核失败（POST_SETUP_SESSION_DRIFT）：\(detail)",
            selectedConvId: obs.postSetupSelectedConvId ?? obs.selectedConvId,
            preSendFreshOk: false
        )
    }
    return NewTaskOutcome(ok: true, preSendFreshOk: true)
}

func startNewTaskDetailed(_ axApp: AXUIElement, _ mw: AXUIElement) -> NewTaskOutcome {
    _ = ensureSidebarVisible(axApp)
    var triggered = false
    if let mb = axAttr(axApp, kAXMenuBarAttribute) {
        let titles = Set(["发起新对话", "New Chat", "New chat"])
        if let item = axFind(mb as! AXUIElement, maxDepth: 4, pred: { titles.contains(axString($0, kAXTitleAttribute)) }) {
            if axPress(item) == .success { triggered = true }
        }
    }
    if !triggered {
        if let btn = axFind(mw, maxDepth: 12, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let d = axString(el, kAXDescriptionAttribute)
            return d == "发起新对话" || d == "New chat" || d == "New Chat"
        }) {
            if axPress(btn) == .success { triggered = true }
        }
    }
    if !triggered {
        let selCid = findSelectedSidebarConvId(mw)
        return evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
            triggered: false,
            windowAvailable: true,
            freshOk: false,
            freshReason: nil,
            selectedConvId: selCid,
            inTaskMode: false,
            hasAssignModeControl: false
        ))
    }

    // Require BOTH a fresh empty composer state (no old sidebar conv selected, no stop_button/history,
    // empty input) AND task-mode readiness so an already-open old task conversation cannot false-pass at 0ms.
    var lastWinAvailable = false
    var lastFresh: (ok: Bool, reason: String?) = (false, nil)
    var lastSelectedCid: String? = nil
    var lastInTaskMode = false
    var lastHasAssignBtn = false
    let ready = waitUntil(timeoutSec: kWindowAppearTimeoutSec, intervalMs: 80) {
        guard let curWin = getMainWindow(axApp) else {
            lastWinAvailable = false
            return false
        }
        lastWinAvailable = true
        lastSelectedCid = findSelectedSidebarConvId(curWin)
        lastFresh = isFreshEmptyComposerState(curWin)
        lastInTaskMode = isInTaskMode(curWin)
        lastHasAssignBtn = axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) != nil
        guard lastFresh.ok else { return false }
        return lastInTaskMode || lastHasAssignBtn
    }
    if !ready {
        return evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
            triggered: true,
            windowAvailable: lastWinAvailable,
            freshOk: lastFresh.ok,
            freshReason: lastFresh.reason,
            selectedConvId: lastSelectedCid,
            inTaskMode: lastInTaskMode,
            hasAssignModeControl: lastHasAssignBtn
        ))
    }

    guard let curWin = getMainWindow(axApp) else {
        return evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
            triggered: true,
            windowAvailable: false,
            freshOk: false,
            freshReason: nil,
            selectedConvId: lastSelectedCid,
            inTaskMode: false,
            hasAssignModeControl: false
        ))
    }
    if !isInTaskMode(curWin) {
        if let taskBtn = axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
            axPress(taskBtn)
        } else if let mb = axAttr(axApp, kAXMenuBarAttribute),
                  let swItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: {
                      let t = axString($0, kAXTitleAttribute)
                      return t == "切换到任务" || t.lowercased().contains("switch to task")
                  }) {
            axPress(swItem)
        }
        let switched = waitUntil(timeoutSec: kModeSwitchTimeoutSec, intervalMs: 80) {
            guard let w = getMainWindow(axApp) else { return false }
            return isInTaskMode(w)
        }
        if !switched {
            let winNow = getMainWindow(axApp)
            let selNow = winNow.flatMap { findSelectedSidebarConvId($0) } ?? lastSelectedCid
            return evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
                triggered: true,
                windowAvailable: winNow != nil,
                freshOk: true,
                freshReason: nil,
                selectedConvId: selNow,
                inTaskMode: false,
                hasAssignModeControl: winNow != nil,
                modeSwitched: false
            ))
        }
    }

    if let w = getMainWindow(axApp),
       let rmBtn = axFind(w, maxDepth: 15, pred: { el in
           guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
           let h = axString(el, kAXHelpAttribute)
           let d = axString(el, kAXDescriptionAttribute)
           return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
       }) {
        axPress(rmBtn)
        _ = waitUntil(timeoutSec: 2.0, intervalMs: 60) {
            guard let w2 = getMainWindow(axApp) else { return false }
            return findFolderButton(w2) != nil
        }
    }

    // Re-check fresh empty state before returning in case foreground user interaction drifted away.
    guard let finalWin = getMainWindow(axApp) else {
        return evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
            triggered: true,
            windowAvailable: true,
            freshOk: true,
            freshReason: nil,
            selectedConvId: lastSelectedCid,
            inTaskMode: true,
            hasAssignModeControl: true,
            modeSwitched: true,
            postSetupWindowAvailable: false
        ))
    }
    let finalFresh = isFreshEmptyComposerState(finalWin)
    let finalSelCid = findSelectedSidebarConvId(finalWin)
    return evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
        triggered: true,
        windowAvailable: true,
        freshOk: true,
        freshReason: nil,
        selectedConvId: lastSelectedCid,
        inTaskMode: true,
        hasAssignModeControl: true,
        modeSwitched: true,
        postSetupWindowAvailable: true,
        postSetupFreshOk: finalFresh.ok,
        postSetupFreshReason: finalFresh.reason,
        postSetupSelectedConvId: finalSelCid
    ))
}

func startNewTask(_ axApp: AXUIElement, _ mw: AXUIElement) -> Bool {
    let outcome = startNewTaskDetailed(axApp, mw)
    gLastNewTaskOutcome = outcome
    gLastFreshPreSendOk = outcome.preSendFreshOk
    gLastFreshSelectedConvId = outcome.selectedConvId
    if outcome.ok {
        gNewChatStartedInProcess = true
    }
    return outcome.ok
}

// MARK: - Model Selector Helpers (Zero-Popup via AXMenuBar Next Model)

func findModelSelectorButton(_ window: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(window) ?? window
    let depthLimit = (root === window) ? 18 : 14
    let matchById: (AXUIElement) -> Bool = { el in
        axString(el, "AXIdentifier") == "tab_stop_model_selector"
    }
    let matchByLabel: (AXUIElement) -> Bool = { el in
        let role = axString(el, kAXRoleAttribute)
        guard role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" else { return false }
        let desc = axString(el, kAXDescriptionAttribute).lowercased()
        let help = axString(el, kAXHelpAttribute).lowercased()
        return desc.contains("选择模型") || desc.contains("select model") ||
            help.contains("下一个模型") || help.contains("next model")
    }
    if let hit = axFind(root, maxDepth: depthLimit, pred: matchById)
        ?? axFind(root, maxDepth: depthLimit, pred: matchByLabel) {
        return hit
    }
    if root !== window {
        return axFind(window, maxDepth: 18, pred: matchById)
            ?? axFind(window, maxDepth: 18, pred: matchByLabel)
    }
    return nil
}

func parseModelNameFromSelector(_ btn: AXUIElement) -> String {
    let raw = [
        axString(btn, kAXDescriptionAttribute),
        axString(btn, kAXTitleAttribute),
        axString(btn, kAXValueAttribute),
    ].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    let suffixes = ["，选择模型", ", 选择模型", "，Select model", ", Select model", "选择模型", "Select model"]
    for s in suffixes {
        if let r = trimmed.range(of: s, options: [.caseInsensitive]) {
            let head = String(trimmed[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,，\t\n"))
            if !head.isEmpty { return head }
        }
    }
    return trimmed
}

func readCurrentModelName(_ axApp: AXUIElement) -> String? {
    guard let mw = getMainWindow(axApp), let btn = findModelSelectorButton(mw) else { return nil }
    let name = parseModelNameFromSelector(btn)
    return name.isEmpty ? nil : name
}

func modelMatches(_ actual: String, target: String) -> Bool {
    let a = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if a.isEmpty || t.isEmpty { return false }
    return a == t || a.contains(t)
}

func findNextModelMenuItem(_ axApp: AXUIElement) -> AXUIElement? {
    guard let mbObj = axAttr(axApp, kAXMenuBarAttribute),
          CFGetTypeID(mbObj) == AXUIElementGetTypeID() else {
        return nil
    }
    let menuBar = mbObj as! AXUIElement
    return axFind(menuBar, maxDepth: 6, pred: { el in
        let t = axString(el, kAXTitleAttribute)
        return t == "下一个模型" || t == "Next Model"
    })
}

func pressNextModelAndWait(_ axApp: AXUIElement, nextItem: AXUIElement, prevModel: String) -> String {
    _ = axPress(nextItem)
    let deadline = CFAbsoluteTimeGetCurrent() + 1.5
    var cur = prevModel
    while CFAbsoluteTimeGetCurrent() < deadline {
        usleep(40_000)
        if let now = readCurrentModelName(axApp), !now.isEmpty {
            cur = now
            if now != prevModel {
                return now
            }
        }
    }
    return cur
}

func selectModelIfNeededImpl(
    _ axApp: AXUIElement,
    targetModel: String
) -> (ok: Bool, currentModel: String, changed: Bool, availableModels: [String], error: String?) {
    let target = targetModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let startModel = readCurrentModelName(axApp) ?? ""
    if target.isEmpty {
        return (true, startModel, false, [], nil)
    }
    if !startModel.isEmpty && modelMatches(startModel, target: target) {
        return (true, startModel, false, [], nil)
    }
    guard let nextItem = findNextModelMenuItem(axApp) else {
        return (false, startModel, false, [], "未在 Gemini 菜单栏找到「下一个模型 / Next Model」菜单项")
    }
    var seen: [String] = []
    if !startModel.isEmpty { seen.append(startModel) }
    var cur = startModel
    var matched = false
    for _ in 0..<8 {
        let nxt = pressNextModelAndWait(axApp, nextItem: nextItem, prevModel: cur)
        cur = nxt
        if !nxt.isEmpty && !seen.contains(nxt) {
            seen.append(nxt)
        }
        if !nxt.isEmpty && modelMatches(nxt, target: target) {
            matched = true
            break
        }
        if nxt.isEmpty || nxt == startModel {
            break
        }
    }
    if !matched {
        // 恢复原模型，避免残留状态变更
        for _ in 0..<8 where !startModel.isEmpty && cur != startModel {
            cur = pressNextModelAndWait(axApp, nextItem: nextItem, prevModel: cur)
        }
        let avail = seen.joined(separator: ", ")
        return (false, cur, false, seen, "当前模式/账号无法切换到模型「\(target)」，当前可切换模型：\(avail)")
    }
    return (true, cur, true, seen, nil)
}

func selectModelIfNeeded(
    _ axApp: AXUIElement,
    targetModel: String
) -> (ok: Bool, currentModel: String, changed: Bool, availableModels: [String], error: String?) {
    let res = selectModelIfNeededImpl(axApp, targetModel: targetModel)
    if !res.ok {
        gLastModelAvailableItems = res.availableModels
        if targetModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            gLastModelFailReason = "MODEL_TARGET_EMPTY"
        } else if res.availableModels.isEmpty {
            gLastModelFailReason = (readCurrentModelName(axApp) == nil) ? "MODEL_SELECTOR_NOT_FOUND" : "MODEL_NEXT_MENU_NOT_FOUND"
        } else {
            gLastModelFailReason = "MODEL_NEXT_CYCLE_MISMATCH"
        }
    } else {
        gLastModelFailReason = nil
        gLastModelAvailableItems = res.availableModels
    }
    return res
}

func withBackgroundFolderMenu<T>(
    _ axApp: AXUIElement,
    _ handler: (AXUIElement, [AXUIElement]) -> (result: T, keepOpenForOpenPanel: Bool)
) -> (ok: Bool, value: T?, error: String?) {
    guard let mw = getMainWindow(axApp) else {
        return (false, nil, "未找到 Gemini 主窗口")
    }
    guard let folderBtn = findFolderButton(mw) else {
        return (false, nil, "未在任务模式界面找到「文件夹」按钮")
    }

    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        AXUIElementSetMessagingTimeout(folderBtn, kFolderMenuPressTimeoutSec)
        _ = AXUIElementPerformAction(folderBtn, kAXPressAction as CFString)
        sem.signal()
    }

    var foundMenu: AXUIElement? = nil
    var items: [AXUIElement] = []
    let appeared = waitUntil(timeoutSec: kFolderMenuAppearTimeoutSec, intervalMs: kMenuPollIntervalMs) {
        guard let w = getMainWindow(axApp) else { return false }
        var menus: [AXUIElement] = []
        axFindAll(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
        for m in menus {
            var curItems: [AXUIElement] = []
            axFindAll(m, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &curItems)
            let hasFolderContent = curItems.contains { it in
                !axString(it, kAXValueAttribute).isEmpty || axString(it, "AXIdentifier") == "performAction"
            }
            if hasFolderContent {
                foundMenu = m
                items = curItems
                return true
            }
        }
        return false
    }

    guard appeared, let menu = foundMenu else {
        if let w = getMainWindow(axApp),
           let staleMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            axCancel(staleMenu)
        }
        _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
        return (false, nil, "点击「文件夹」按钮后未出现已填充的文件夹菜单(AXMenu)")
    }

    let (val, keepOpen) = handler(menu, items)
    if !keepOpen {
        if let w = getMainWindow(axApp),
           let stillMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            axCancel(stillMenu)
        }
    }
    _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
    return (true, val, nil)
}

func handleAllowSheetIfPresent(_ axApp: AXUIElement, expectedBase: String) -> (ok: Bool, error: String?) {
    var sheetEl: AXUIElement? = nil
    _ = waitUntil(timeoutSec: 3.0, intervalMs: 60) {
        guard let w = getMainWindow(axApp) else { return false }
        if hasSelectedFolderChip(w, expectedName: expectedBase) { return true }
        if let sh = axFind(w, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            sheetEl = sh
            return true
        }
        return false
    }

    if let sheet = sheetEl {
        var texts: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 5, pred: { axString($0, kAXRoleAttribute) == "AXStaticText" }, out: &texts)
        let msg = texts.map { axString($0, kAXValueAttribute) }.filter { !$0.isEmpty }.joined(separator: " ")

        if let allowBtn = axFind(sheet, maxDepth: 6, pred: { el in
            let id = axString(el, "AXIdentifier")
            let d = axString(el, kAXDescriptionAttribute)
            return (id == "action-button-1" && (d == "允许" || d == "Allow")) || d == "允许" || d == "Allow"
        }) {
            axPress(allowBtn)
            _ = waitUntil(timeoutSec: 3.0, intervalMs: 60) {
                guard let w = getMainWindow(axApp) else { return false }
                return hasSelectedFolderChip(w, expectedName: expectedBase)
            }
        } else {
            if let okAlertBtn = axFind(sheet, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXButton" }) {
                axPress(okAlertBtn)
            }
            return (false, "Gemini 拒绝挂载该文件夹：\(msg.isEmpty ? "未知弹窗提示" : msg)")
        }
    }

    guard let finalW = getMainWindow(axApp), hasSelectedFolderChip(finalW, expectedName: expectedBase) else {
        return (false, "选择文件夹「\(expectedBase)」后界面未确认挂载")
    }
    return (true, nil)
}

struct FolderConnectOutcome {
    var ok: Bool
    var mode: String
    var mountDir: String
    var foregroundSec: Double
    var prevAppName: String
    var error: String?
}

struct DesktopSnapshot {
    var geminiPrevState: String // minimized | hidden | behind | front
    var prevNonGeminiApp: NSRunningApplication?
    var prevFocusedElement: AXUIElement?
    var prevAppName: String
}

/// 捕获文件夹菜单建槽前的桌面状态：原前台非 Gemini 应用、其键盘焦点元素、Gemini 主窗口原态。
func captureDesktopSnapshot(app: NSRunningApplication, axApp: AXUIElement, mw: AXUIElement) -> DesktopSnapshot {
    let frontmost = NSWorkspace.shared.frontmostApplication
    let geminiState: String
    if axBool(mw, kAXMinimizedAttribute) == true {
        geminiState = "minimized"
    } else if app.isHidden {
        geminiState = "hidden"
    } else if frontmost?.bundleIdentifier == kGeminiBundleID || frontmost?.processIdentifier == app.processIdentifier {
        geminiState = "front"
    } else {
        geminiState = "behind"
    }

    var prevApp: NSRunningApplication? = nil
    var prevFocused: AXUIElement? = nil
    let prevName = frontmost?.localizedName ?? ""
    if let fm = frontmost,
       fm.bundleIdentifier != kGeminiBundleID,
       fm.processIdentifier != app.processIdentifier,
       !fm.isTerminated {
        prevApp = fm
        let prevAXApp = AXUIElementCreateApplication(fm.processIdentifier)
        if let focusedObj = axAttr(prevAXApp, kAXFocusedUIElementAttribute) {
            prevFocused = (focusedObj as! AXUIElement)
        }
    }
    return DesktopSnapshot(
        geminiPrevState: geminiState,
        prevNonGeminiApp: prevApp,
        prevFocusedElement: prevFocused,
        prevAppName: prevName
    )
}

/// 纯函数：根据原桌面快照计算需要执行的恢复步骤（便于单元测试覆盖全部 4 种窗口状态）。
func computeDesktopRestoreSteps(geminiPrevState: String, hasPrevNonGeminiApp: Bool, hasPrevFocus: Bool) -> [String] {
    var steps: [String] = []
    if geminiPrevState == "minimized" {
        steps.append("minimize_gemini")
    } else if geminiPrevState == "hidden" {
        steps.append("hide_gemini")
    }
    if hasPrevNonGeminiApp {
        steps.append("reactivate_prev_app")
        if hasPrevFocus {
            steps.append("restore_prev_focus")
        }
    }
    return steps
}

/// 唯一允许调用 activate 的隔离函数：严格校验目标绝非 Gemini.app 后，才把焦点还给原先的前台非 Gemini 应用。
func restorePreviousNonGeminiApp(_ prevApp: NSRunningApplication, geminiPID: pid_t) -> Bool {
    guard prevApp.bundleIdentifier != kGeminiBundleID,
          prevApp.processIdentifier != geminiPID,
          !prevApp.isTerminated else {
        return false
    }
    if #available(macOS 14.0, *) {
        return prevApp.activate()
    }
    // macOS 13 fallback (NSApplication.ActivationOptions.activateIgnoringOtherApps.rawValue == 2), avoids deprecation warning on macOS 14+
    return prevApp.activate(options: NSApplication.ActivationOptions(rawValue: 2))
}

/// 文件夹菜单建槽结束后立刻恢复桌面原状（目标打断 < 1s）：恢复 Gemini 原态 + 切回原非 Gemini 应用并恢复键盘焦点。
func restoreDesktopAfterFolderMenu(
    snapshot: DesktopSnapshot,
    app: NSRunningApplication,
    axApp: AXUIElement
) -> (restored: Bool, steps: [String], elapsedSec: Double) {
    let t0 = Date()
    let planned = computeDesktopRestoreSteps(
        geminiPrevState: snapshot.geminiPrevState,
        hasPrevNonGeminiApp: snapshot.prevNonGeminiApp != nil,
        hasPrevFocus: snapshot.prevFocusedElement != nil
    )
    var executed: [String] = []
    for step in planned {
        switch step {
        case "minimize_gemini":
            if let mw = getMainWindow(axApp) {
                if AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            }
        case "hide_gemini":
            if AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue) == .success {
                executed.append(step)
            }
        case "reactivate_prev_app":
            if let prevApp = snapshot.prevNonGeminiApp,
               restorePreviousNonGeminiApp(prevApp, geminiPID: app.processIdentifier) {
                executed.append(step)
            }
        case "restore_prev_focus":
            if let focusedEl = snapshot.prevFocusedElement {
                if AXUIElementSetAttributeValue(focusedEl, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            }
        default:
            break
        }
    }
    let elapsed = (Date().timeIntervalSince(t0) * 1000.0).rounded() / 1000.0
    return (!executed.isEmpty || planned.isEmpty, executed, elapsed)
}

/// 仅用于显式一次性 prepare-pool 建槽或显式传 --allow-folder-menu。
func formatFolderMenuMissingOutcome(
    targetCanonical: String,
    authorizedFolders: [String],
    menuPaths: [String],
    prevAppName: String
) -> FolderConnectOutcome {
    let authList = authorizedFolders.sorted().joined(separator: ", ")
    let menuList = menuPaths.joined(separator: ", ")
    let targetAuthorized = findBestConnectedRoot(targetCanonical: targetCanonical, roots: authorizedFolders) != nil
    if targetAuthorized && menuPaths.isEmpty {
        return FolderConnectOutcome(
            ok: false,
            mode: "menu_empty",
            mountDir: "",
            foregroundSec: 0,
            prevAppName: prevAppName,
            error: "目标目录 \(targetCanonical) 已在 Gemini 授权列表中（已授权：\(authList)），但文件夹菜单为空（菜单未就绪，常见于 Gemini.app 冷启动或主窗口尚未唤醒）。请切到 Gemini.app 主窗口激活一次界面（或手动点一次输入框/文件夹按钮）后重试。"
        )
    }
    if targetAuthorized {
        return FolderConnectOutcome(
            ok: false,
            mode: "menu_mismatch",
            mountDir: "",
            foregroundSec: 0,
            prevAppName: prevAppName,
            error: "目标目录 \(targetCanonical) 已在 Gemini 授权列表中（已授权：\(authList)），但当前文件夹菜单未出现匹配项（菜单项：\(menuList)）。请切到 Gemini.app 确认当前登录账号及「设置 -> 任务 -> 关联的文件夹」状态，必要时重启 Gemini.app 后重试。"
        )
    }
    return FolderConnectOutcome(
        ok: false,
        mode: "unconnected",
        mountDir: "",
        foregroundSec: 0,
        prevAppName: prevAppName,
        error: "目标目录 \(targetCanonical) 不在任何已连接父目录内（当前已授权：\(authList.isEmpty ? "无" : authList)；菜单项：\(menuList.isEmpty ? "空" : menuList)）。请先在 Gemini「设置 -> 任务 -> 关联的文件夹」添加父目录后重试。"
    )
}

func connectFolderViaMenu(_ axApp: AXUIElement, targetDir: String, preferredMountDir: String?) -> FolderConnectOutcome {
    let targetCanonical = canonicalPath(targetDir)
    let prevName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    let authorizedSet = Set(readAuthorizedConnectedFolders())

    struct MenuPick {
        var matchedPath: String?
        var pressErr: AXError = .failure
        var availablePaths: [String] = []
    }

    let menuRes = withBackgroundFolderMenu(axApp) { menu, items -> (MenuPick, Bool) in
        var pathToItem: [(path: String, item: AXUIElement)] = []
        for it in items {
            let val = axString(it, kAXValueAttribute)
            if val.isEmpty { continue }
            let canon = canonicalPath(val)
            pathToItem.append((canon, it))
        }

        var chosen: (path: String, item: AXUIElement)? = nil
        if let pref = preferredMountDir, !pref.isEmpty {
            let prefCanon = canonicalPath(pref)
            chosen = pathToItem.first(where: { $0.path == prefCanon })
        }
        if chosen == nil {
            let candidates: [(path: String, item: AXUIElement)] = pathToItem.filter { pair in
                guard isPath(targetCanonical, under: pair.path) else { return false }
                if !authorizedSet.isEmpty {
                    return authorizedSet.contains(pair.path)
                }
                return pair.path == targetCanonical
            }
            chosen = candidates.max(by: { $0.path.count < $1.path.count })
        }

        if let pick = chosen {
            let err = axPress(pick.item)
            return (MenuPick(matchedPath: pick.path, pressErr: err, availablePaths: pathToItem.map { $0.path }), true)
        } else {
            axCancel(menu)
            return (MenuPick(matchedPath: nil, pressErr: .failure, availablePaths: pathToItem.map { $0.path }), false)
        }
    }

    guard menuRes.ok, let pick = menuRes.value else {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: "", foregroundSec: 0, prevAppName: prevName, error: menuRes.error)
    }

    guard let matchedPath = pick.matchedPath else {
        return formatFolderMenuMissingOutcome(
            targetCanonical: targetCanonical,
            authorizedFolders: Array(authorizedSet),
            menuPaths: pick.availablePaths,
            prevAppName: prevName
        )
    }

    if pick.pressErr != .success {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, foregroundSec: 0, prevAppName: prevName, error: "点选文件夹菜单项失败（AXError \(pick.pressErr.rawValue)）")
    }

    let mountBase = URL(fileURLWithPath: matchedPath).lastPathComponent
    let confirm = handleAllowSheetIfPresent(axApp, expectedBase: mountBase)
    if !confirm.ok {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, foregroundSec: 0, prevAppName: prevName, error: confirm.error)
    }

    let mode = (matchedPath == targetCanonical) ? "exact" : "parent"
    return FolderConnectOutcome(ok: true, mode: mode, mountDir: matchedPath, foregroundSec: 0.0, prevAppName: prevName, error: nil)
}

// MARK: - Background Backup Limit Prompt Dismissal

func isContinueActionButton(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
    let id = axString(el, "AXIdentifier")
    let d = axString(el, kAXDescriptionAttribute)
    return id == "tab_stop_继续" || id == "tab_stop_Continue" ||
           d == "继续" || d == "Continue" ||
           d.hasPrefix("继续，") || d.hasPrefix("继续,") ||
           d.hasPrefix("Continue,") || d.hasPrefix("Continue，")
}

func textIndicatesBackupLimit(_ text: String) -> Bool {
    if text.isEmpty { return false }
    let lower = text.lowercased()
    if lower.contains("backup can’t be completed") ||
       lower.contains("backup can't be completed") ||
       lower.contains("backup limit") ||
       lower.contains("failed backups") ||
       lower.contains("continue without a backup") {
        return true
    }
    if text.contains("无法完成备份") ||
       text.contains("备份上限") ||
       text.contains("备份失败") ||
       text.contains("不备份继续") {
        return true
    }
    return false
}

func isBackupLimitCardGroup(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXGroup" else { return false }
    if textIndicatesBackupLimit(axString(el, kAXDescriptionAttribute)) {
        return true
    }
    let hasSettingsLink = axFind(el, maxDepth: 3, pred: { child in
        axString(child, kAXRoleAttribute) == "AXLink" &&
        axString(child, "AXIdentifier") == "gemini://settings/tasks"
    }) != nil
    if hasSettingsLink { return true }
    let hasBackupHeading = axFind(el, maxDepth: 2, pred: { child in
        let role = axString(child, kAXRoleAttribute)
        guard role == "AXHeading" || role == "AXStaticText" else { return false }
        return textIndicatesBackupLimit(axString(child, kAXDescriptionAttribute)) ||
               textIndicatesBackupLimit(axString(child, kAXValueAttribute))
    }) != nil
    return hasBackupHeading
}

func findBackupLimitContinueButton(_ mw: AXUIElement) -> AXUIElement? {
    var cards: [AXUIElement] = []
    axFindAll(mw, maxDepth: kDefaultMaxAXDepth, pred: { isBackupLimitCardGroup($0) }, out: &cards)
    for card in cards {
        if let btn = axFind(card, maxDepth: 3, pred: { isContinueActionButton($0) }) {
            return btn
        }
    }
    return nil
}

func dismissBackupLimitCardIfPresent(_ axApp: AXUIElement, waitTimeoutSec: Double = 0.0) -> Bool {
    var targetBtn: AXUIElement? = nil
    if waitTimeoutSec > 0 {
        _ = waitUntil(timeoutSec: waitTimeoutSec, intervalMs: kDefaultPollIntervalMs) {
            guard let w = getMainWindow(axApp) else { return false }
            if let btn = findBackupLimitContinueButton(w) {
                targetBtn = btn
                return true
            }
            return false
        }
    } else if let w = getMainWindow(axApp) {
        targetBtn = findBackupLimitContinueButton(w)
    }

    guard let btn = targetBtn else { return false }
    let err = axPress(btn)
    guard err == .success else { return false }

    _ = waitUntil(timeoutSec: kBackupPromptDismissWaitSec, intervalMs: kDefaultPollIntervalMs) {
        guard let w = getMainWindow(axApp) else { return true }
        return findBackupLimitContinueButton(w) == nil
    }
    return true
}

// MARK: - Background Prompt Input & Send

struct PostSendObservation {
    let composerText: String? // nil means composer absent/transitioned
    let hasStopButton: Bool
    let sidebarBusy: Bool
    let newConvAppeared: Bool // true when a new sidebar conversation already appeared after submit
}

enum PostSendCheckState: String {
    case verified        // composer cleared AND generation started (stop_button or sidebar busy)
    case inProgressOnly  // generation started even if composer readback lags (never retry)
    case clearedNotBusy  // composer cleared but generation not observed yet (never retry send)
    case stillInComposer // prompt still sits in composer and not generating (safe to retry)
}

struct SendPromptResult {
    var ok: Bool
    var backupSkipped: Bool
    var error: String?
    var sendVerified: Bool
    var composerCleared: Bool
    var hasStopButton: Bool
    var inProgress: Bool
    var attempts: Int
    var composerCleanedOnFail: Bool = false
}

/// Check whether the composer no longer holds the just-submitted prompt text.
func isComposerCleared(composerText: String?, submittedPrompt: String) -> Bool {
    guard let raw = composerText else { return true }
    let cur = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if cur.isEmpty { return true }
    let sub = submittedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if sub.isEmpty { return false }
    let prefix = String(sub.prefix(80))
    if cur == sub || cur.hasPrefix(prefix) || sub.hasPrefix(cur) {
        return false
    }
    return true
}

/// Classify a single post-send UI observation into a deterministic verification state.
func evaluatePostSendState(_ obs: PostSendObservation, submittedPrompt: String) -> PostSendCheckState {
    let cleared = isComposerCleared(composerText: obs.composerText, submittedPrompt: submittedPrompt)
    if cleared && (obs.hasStopButton || obs.sidebarBusy) {
        return .verified
    }
    // When the prompt is still sitting in the composer, only a direct stop_button in the current
    // conversation content pane proves generation started; unrelated/stale sidebarBusy must never
    // short-circuit retries with a false-positive inProgressOnly.
    if !cleared && obs.hasStopButton {
        return .inProgressOnly
    }
    // If a new conversation already appeared in the sidebar, never treat as stillInComposer
    // (prevents duplicate submission if composer text lags behind sidebar creation).
    if cleared || obs.newConvAppeared {
        return .clearedNotBusy
    }
    return .stillInComposer
}

enum SendActionStep: String {
    case focusComposer = "focus_composer"
    case pressSendButton = "press_send_button"
    case confirmSendButton = "confirm_send_button"
    case confirmComposer = "confirm_composer"
}

/// Deterministic pure-AX send escalation plan across attempts (zero activation, zero CGEvent).
/// Attempt 1 uses AXPress on send_button first; retries focus the composer and rotate through
/// AXConfirm(send_button) / AXConfirm(composer) / AXPress(send_button) so a silently-swallowed
/// AXPress does not repeat the same no-op action on every retry.
func planSendActionSteps(
    attempt: Int,
    sendButtonSupportsConfirm: Bool,
    composerSupportsConfirm: Bool
) -> [SendActionStep] {
    var steps: [SendActionStep] = []
    if attempt <= 1 {
        steps.append(.pressSendButton)
        if sendButtonSupportsConfirm {
            steps.append(.confirmSendButton)
        }
        if composerSupportsConfirm {
            steps.append(.confirmComposer)
        }
        return steps
    }
    steps.append(.focusComposer)
    if attempt == 2 {
        if sendButtonSupportsConfirm {
            steps.append(.confirmSendButton)
        }
        steps.append(.pressSendButton)
        if composerSupportsConfirm {
            steps.append(.confirmComposer)
        }
    } else {
        if composerSupportsConfirm {
            steps.append(.confirmComposer)
        }
        steps.append(.pressSendButton)
        if sendButtonSupportsConfirm {
            steps.append(.confirmSendButton)
        }
    }
    return steps
}

/// Pure-AX helper to trigger send_button (with focus + AXConfirm escalation on retries) without activating Gemini.app.
/// Scopes all send_button lookups to findContentContainer via findSendButton so sidebar elements are never scanned.
enum SendActionOutcome {
    case succeeded
    case abortedBeforePress
    case attemptedFailed
}

func pressSendAction(_ axApp: AXUIElement, attempt: Int = 1, verifyStillValid: (() -> Bool)? = nil) -> SendActionOutcome {
    guard let w = getMainWindow(axApp) else { return .abortedBeforePress }
    let sbInitial = findSendButton(w)
    let taInitial = findComposerTextArea(w)
    let sbSupportsConfirm = sbInitial.map { axActions($0).contains(kAXConfirmAction) } ?? false
    let taSupportsConfirm = taInitial.map { axActions($0).contains(kAXConfirmAction) } ?? false
    let steps = planSendActionSteps(
        attempt: attempt,
        sendButtonSupportsConfirm: sbSupportsConfirm,
        composerSupportsConfirm: taSupportsConfirm
    )
    var attemptedAnySend = false

    for step in steps {
        switch step {
        case .focusComposer:
            if let wNow = getMainWindow(axApp), let ta = findComposerTextArea(wNow) {
                _ = AXUIElementSetAttributeValue(ta, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                usleep(kPostSendFocusSettleUs)
                // Re-verify conversation ownership and prompt text after focus settle window.
                if let verify = verifyStillValid, !verify() {
                    return attemptedAnySend ? .attemptedFailed : .abortedBeforePress
                }
            }
        case .pressSendButton:
            if let verify = verifyStillValid, !verify() {
                return attemptedAnySend ? .attemptedFailed : .abortedBeforePress
            }
            if let wNow = getMainWindow(axApp),
               let sb = findSendButton(wNow),
               (axBool(sb, kAXEnabledAttribute) ?? false) {
                attemptedAnySend = true
                if axPress(sb) == .success {
                    return .succeeded
                }
            }
        case .confirmSendButton:
            if let verify = verifyStillValid, !verify() {
                return attemptedAnySend ? .attemptedFailed : .abortedBeforePress
            }
            if let wNow = getMainWindow(axApp),
               let sb = findSendButton(wNow),
               (axBool(sb, kAXEnabledAttribute) ?? false) {
                attemptedAnySend = true
                if AXUIElementPerformAction(sb, kAXConfirmAction as CFString) == .success {
                    return .succeeded
                }
            }
        case .confirmComposer:
            if let verify = verifyStillValid, !verify() {
                return attemptedAnySend ? .attemptedFailed : .abortedBeforePress
            }
            if let wNow = getMainWindow(axApp),
               let ta = findComposerTextArea(wNow),
               axActions(ta).contains(kAXConfirmAction) {
                attemptedAnySend = true
                if AXUIElementPerformAction(ta, kAXConfirmAction as CFString) == .success {
                    return .succeeded
                }
            }
        }
    }
    return attemptedAnySend ? .attemptedFailed : .abortedBeforePress
}

/// Strict empty-readback check for post-send residual waits: requires a readable composer whose
/// text no longer matches the submitted prompt (never treats a transient nil readback as cleared).
func isComposerExplicitlyCleared(composerText: String?, submittedPrompt: String) -> Bool {
    guard let raw = composerText else { return false }
    return isComposerCleared(composerText: raw, submittedPrompt: submittedPrompt)
}

/// Clear the composer only when its current text strictly equals the exact prompt string written
/// by this failed attempt (no trimming or prefix-matching, so even whitespace-only user edits stay safe).
func cleanupComposerDraftIfMatches(_ axApp: AXUIElement, expectedPrompt: String) -> Bool {
    guard let w = getMainWindow(axApp), let ta = findComposerTextArea(w) else { return false }
    guard let cur = axValueStringChecked(ta) else { return false }
    guard !expectedPrompt.isEmpty && cur == expectedPrompt else {
        return false
    }
    let err = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
    guard err == .success else { return false }
    usleep(150_000)
    guard let after = axValueStringChecked(ta) else { return false }
    return after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// Dismiss only verified backup-limit cards that can block prompt submission.
/// Never blindly press generic Continue/继续 buttons here so confirmation-card blacklists and caps cannot be bypassed.
func dismissBlockingPostSendCards(_ axApp: AXUIElement) -> Bool {
    return dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
}

func inputAndSendPromptBackgroundDetailed(
    _ axApp: AXUIElement,
    prompt: String,
    skipPostWait: Bool = false,
    targetConvId: String? = nil,
    beforeConvIds: Set<String>? = nil,
    requireFreshEmptyBeforeWrite: Bool = false
) -> SendPromptResult {
    guard let mw = getMainWindow(axApp), let ta = findComposerTextArea(mw) else {
        return SendPromptResult(
            ok: false, backupSkipped: false, error: "未找到任务输入框(AXTextArea)",
            sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0
        )
    }

    // Re-check fresh empty state on the exact window handle we are about to write to (eliminates
    // the window between dispatch's pre-send guard and inputAndSendPromptBackground's getMainWindow).
    if requireFreshEmptyBeforeWrite {
        let freshNow = isFreshEmptyComposerState(mw)
        if !freshNow.ok {
            return SendPromptResult(
                ok: false, backupSkipped: false,
                error: "发送前会话归属复核失败（PRE_SEND_SESSION_DRIFT）：\(freshNow.reason ?? "写入前窗口已偏离空白新会话")",
                sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0
            )
        }
    } else if let expectedCid = targetConvId, !expectedCid.isEmpty {
        // For continue-conv / followup writes, confirm the target conversation is still selected on
        // this exact window handle before writing the prompt to prevent cross-session clobbering.
        let curSel = findSelectedSidebarConvId(mw)
        if curSel != expectedCid {
            return SendPromptResult(
                ok: false, backupSkipped: false,
                error: "发送前会话归属复核失败（PRE_SEND_SESSION_DRIFT）：目标会话为 \(expectedCid)，当前选中为 \(curSel ?? "none")",
                sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0
            )
        }
    }

    // Refuse to overwrite or concatenate onto an unreadable or non-empty composer.
    guard let existingRaw = axValueStringChecked(ta) else {
        return SendPromptResult(
            ok: false, backupSkipped: false,
            error: "发送前无法读取输入框 AXValue（PRE_SEND_COMPOSER_NON_EMPTY），拒绝覆盖未知草稿",
            sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0
        )
    }
    let existingComposerText = existingRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    if !existingComposerText.isEmpty {
        return SendPromptResult(
            ok: false, backupSkipped: false,
            error: "发送前检测到输入框非空（PRE_SEND_COMPOSER_NON_EMPTY，残留 \(existingComposerText.count) 字符），拒绝覆盖或拼接发送",
            sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0
        )
    }

    var writeOk = false
    for _ in 0..<2 {
        let err = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, prompt as CFTypeRef)
        usleep(180_000) // 依据: 等待 SwiftUI 绑定同步到输入框; 实测: 150-200ms 同步完成
        let readback = axString(ta, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if err == .success && !readback.isEmpty {
            writeOk = true
            break
        }
        usleep(150_000)
    }
    if !writeOk {
        let cleaned = cleanupComposerDraftIfMatches(axApp, expectedPrompt: prompt)
        return SendPromptResult(
            ok: false, backupSkipped: false, error: "后台通过 AXValue 向 Gemini 任务输入框写入提示词失败",
            sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0,
            composerCleanedOnFail: cleaned
        )
    }

    let hasSend = waitUntil(timeoutSec: kSendEnableTimeoutSec, intervalMs: 60) {
        guard let w = getMainWindow(axApp),
              let sb = findSendButton(w) else {
            return false
        }
        return axBool(sb, kAXEnabledAttribute) ?? false
    }

    guard hasSend else {
        let cleaned = cleanupComposerDraftIfMatches(axApp, expectedPrompt: prompt)
        return SendPromptResult(
            ok: false, backupSkipped: false, error: "未找到可用的发送按钮(send_button)",
            sendVerified: false, composerCleared: false, hasStopButton: false, inProgress: false, attempts: 0,
            composerCleanedOnFail: cleaned
        )
    }

    // Allow SwiftUI composer binding and submit handler to settle after send_button enables.
    usleep(kPostWriteSendSettleUs)

    func observePostSend() -> PostSendObservation {
        guard let w2 = getMainWindow(axApp) else {
            return PostSendObservation(composerText: nil, hasStopButton: false, sidebarBusy: false, newConvAppeared: false)
        }
        let stopRoot = findContentContainer(w2) ?? w2
        let stopDepth = (stopRoot === w2) ? 18 : 14
        let hasStop = axFind(stopRoot, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil
        // When the composer AXTextArea exists but AXValue readback fails transiently, conservatively
        // report the submitted prompt instead of nil so evaluatePostSendState never mistakes an
        // unreadable residual draft for a cleared composer.
        let composerVal: String?
        if let ta2 = findComposerTextArea(w2) {
            composerVal = axValueStringChecked(ta2) ?? prompt
        } else {
            composerVal = nil
        }
        var sidebarBusy = false
        var newConvAppeared = false
        if let cid = targetConvId, !cid.isEmpty {
            if let item = findSidebarConversationById(w2, convId: cid) {
                sidebarBusy = isSidebarItemBusy(item.desc)
            }
        } else if let before = beforeConvIds {
            let addedItems = listSidebarConversations(w2).filter { !before.contains($0.id) }
            if let selectedAdded = addedItems.first(where: {
                let s = isElementOrRowSelected($0.element)
                return s.btnSelected || s.btnValueSelected || s.parentRowSelected
            }) {
                newConvAppeared = true
                sidebarBusy = isSidebarItemBusy(selectedAdded.desc)
            } else if addedItems.count == 1, let only = addedItems.first {
                newConvAppeared = true
                sidebarBusy = isSidebarItemBusy(only.desc)
            }
        }
        return PostSendObservation(composerText: composerVal, hasStopButton: hasStop, sidebarBusy: sidebarBusy, newConvAppeared: newConvAppeared)
    }

    /// Verify right before pressing send that the active window still holds our exact prompt (and
    /// has not drifted to a different conversation's draft during settle/retry waits).
    func verifyComposerStillHoldsOurPrompt(attempt: Int) -> Bool {
        guard let wNow = getMainWindow(axApp), let taNow = findComposerTextArea(wNow) else { return false }
        if requireFreshEmptyBeforeWrite && attempt == 1 {
            if let selCid = findSelectedSidebarConvId(wNow), !selCid.isEmpty {
                return false
            }
        } else if let expectedCid = targetConvId, !expectedCid.isEmpty {
            if let selCid = findSelectedSidebarConvId(wNow), !selCid.isEmpty, selCid != expectedCid {
                return false
            }
        }
        guard let cur = axValueStringChecked(taNow) else { return false }
        return cur.trimmingCharacters(in: .whitespacesAndNewlines) == prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var backupSkipped = false
    let maxAttempts = 1 + kPostSendMaxRetries
    var attemptsExecuted = 0
    var lastObs = PostSendObservation(composerText: prompt, hasStopButton: false, sidebarBusy: false, newConvAppeared: false)
    var lastState: PostSendCheckState = .stillInComposer

    for attempt in 1...maxAttempts {
        if attempt > 1 {
            usleep(kPostSendRetryDelayUs)
            // Re-check before retrying so we never double-send if the prior click took effect late.
            let preRetryObs = observePostSend()
            let preRetryState = evaluatePostSendState(preRetryObs, submittedPrompt: prompt)
            if preRetryState != .stillInComposer {
                lastObs = preRetryObs
                lastState = preRetryState
                break
            }
            if dismissBlockingPostSendCards(axApp) {
                backupSkipped = true
            }
            // Wait briefly for send_button to remain enabled before retrying.
            _ = waitUntil(timeoutSec: kSendEnableTimeoutSec, intervalMs: 60) {
                guard let w = getMainWindow(axApp),
                      let sb = findSendButton(w) else {
                    return false
                }
                return axBool(sb, kAXEnabledAttribute) ?? false
            }
        }

        if !verifyComposerStillHoldsOurPrompt(attempt: attempt) {
            // Never clear composer after drift (another conversation may be active).
            // Also check if generation already started or composer emptied during settle (e.g. manual send)
            // so we fail closed with MAYBE_SENT instead of retrying.
            let driftObs = observePostSend()
            let driftCleared = isComposerExplicitlyCleared(composerText: driftObs.composerText, submittedPrompt: prompt)
            let driftInProgress = driftObs.hasStopButton || driftObs.sidebarBusy
            if attempt == 1 && !driftInProgress && !driftCleared {
                return SendPromptResult(
                    ok: false,
                    backupSkipped: backupSkipped,
                    error: "点击发送前检测到会话或输入框已变化（PRE_SEND_SESSION_DRIFT），已中止提交避免误发其他草稿",
                    sendVerified: false,
                    composerCleared: false,
                    hasStopButton: false,
                    inProgress: false,
                    attempts: attemptsExecuted,
                    composerCleanedOnFail: false
                )
            }
            return SendPromptResult(
                ok: false,
                backupSkipped: backupSkipped,
                error: attempt == 1
                    ? "点击发送前检测到输入框已清空或进入生成态（MAYBE_SENT），已中止提交避免重复派发"
                    : "重试发送前检测到会话或输入框已变化（MAYBE_SENT），已中止重试避免误发其他草稿",
                sendVerified: false,
                composerCleared: driftCleared,
                hasStopButton: driftObs.hasStopButton,
                inProgress: driftInProgress,
                attempts: attemptsExecuted,
                composerCleanedOnFail: false
            )
        }

        attemptsExecuted = attempt
        let sendActionResult = pressSendAction(axApp, attempt: attempt, verifyStillValid: { verifyComposerStillHoldsOurPrompt(attempt: attempt) })
        if sendActionResult == .abortedBeforePress {
            let abortObs = observePostSend()
            let abortCleared = abortObs.composerText.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            let abortInProgress = abortObs.hasStopButton || abortObs.sidebarBusy
            let maybeSentNow = attempt > 1 || abortCleared || abortInProgress
            return SendPromptResult(
                ok: false,
                backupSkipped: backupSkipped,
                error: maybeSentNow
                    ? "点击发送前二次复核检测到会话或输入框已变化（MAYBE_SENT），已中止发送"
                    : "PRE_SEND_SESSION_DRIFT: 点击发送前二次复核检测到会话或输入框已变化，未点击发送",
                sendVerified: false,
                composerCleared: abortCleared,
                hasStopButton: abortObs.hasStopButton,
                inProgress: abortInProgress,
                attempts: maybeSentNow ? attemptsExecuted : 0,
                composerCleanedOnFail: false
            )
        }
        usleep(attempt == 1 ? kSkipPostWaitSettleUs : 250_000)
        if dismissBlockingPostSendCards(axApp) {
            backupSkipped = true
        }

        // Poll until both composer cleared AND generation state observed (stop_button / sidebar busy).
        // Latch everSawStop only on direct stop_button so a brief generation burst with laggy composer
        // readback never falls back to stillInComposer, while unrelated sidebarBusy cannot false-pass.
        var everSawStop = false
        let deadline = CFAbsoluteTimeGetCurrent() + kPostSendVerifyTimeoutSec
        repeat {
            lastObs = observePostSend()
            lastState = evaluatePostSendState(lastObs, submittedPrompt: prompt)
            if lastObs.hasStopButton {
                everSawStop = true
            }
            if lastState == .verified {
                break
            }
            if dismissBlockingPostSendCards(axApp) {
                backupSkipped = true
            }
            usleep(100_000)
        } while CFAbsoluteTimeGetCurrent() < deadline

        if lastState != .verified && everSawStop {
            lastState = .inProgressOnly
        }

        if lastState == .verified {
            if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
                backupSkipped = true
            }
            return SendPromptResult(
                ok: true,
                backupSkipped: backupSkipped,
                error: nil,
                sendVerified: true,
                composerCleared: true,
                hasStopButton: lastObs.hasStopButton,
                inProgress: true,
                attempts: attempt
            )
        }

        if lastState == .inProgressOnly {
            // Generation started (stop_button seen), but composer still shows prompt text.
            // Wait up to kInProgressComposerClearWaitSec (3.0s) for composer readback to clear;
            // if text still lingers, fail closed with SENT_BUT_COMPOSER_RESIDUAL (never auto-redispatch).
            var finalObs = lastObs
            _ = waitUntil(timeoutSec: kInProgressComposerClearWaitSec, intervalMs: 100) {
                finalObs = observePostSend()
                return isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
            }
            let finalCleared = isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
            let sawStop = finalObs.hasStopButton || lastObs.hasStopButton || everSawStop
            if !finalCleared {
                return SendPromptResult(
                    ok: false,
                    backupSkipped: backupSkipped,
                    error: "发送后虽检测到 stop_button，但等待 \(String(format: "%.1f", kInProgressComposerClearWaitSec))s 后提示词仍滞留输入框未清空（SENT_BUT_COMPOSER_RESIDUAL / MAYBE_SENT），为避免重复发送不再重试",
                    sendVerified: false,
                    composerCleared: false,
                    hasStopButton: sawStop,
                    inProgress: true,
                    attempts: attempt
                )
            }
            if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
                backupSkipped = true
            }
            return SendPromptResult(
                ok: true,
                backupSkipped: backupSkipped,
                error: nil,
                sendVerified: true,
                composerCleared: true,
                hasStopButton: sawStop,
                inProgress: true,
                attempts: attempt
            )
        }

        if lastState == .clearedNotBusy {
            // Composer cleared, so prompt left the input box; wait a grace window for stop_button / sidebar busy without re-sending.
            let graceDeadline = CFAbsoluteTimeGetCurrent() + kSubmitVerifyHalfTimeoutSec
            repeat {
                if dismissBlockingPostSendCards(axApp) {
                    backupSkipped = true
                }
                lastObs = observePostSend()
                lastState = evaluatePostSendState(lastObs, submittedPrompt: prompt)
                if lastState == .verified {
                    if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
                        backupSkipped = true
                    }
                    return SendPromptResult(
                        ok: true,
                        backupSkipped: backupSkipped,
                        error: nil,
                        sendVerified: true,
                        composerCleared: true,
                        hasStopButton: lastObs.hasStopButton,
                        inProgress: true,
                        attempts: attempt
                    )
                }
                if lastState == .inProgressOnly {
                    var finalObs = lastObs
                    _ = waitUntil(timeoutSec: kInProgressComposerClearWaitSec, intervalMs: 100) {
                        finalObs = observePostSend()
                        return isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
                    }
                    let finalCleared = isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
                    if !finalCleared {
                        return SendPromptResult(
                            ok: false,
                            backupSkipped: backupSkipped,
                            error: "发送后虽检测到 stop_button，但等待 \(String(format: "%.1f", kInProgressComposerClearWaitSec))s 后提示词仍滞留输入框未清空（SENT_BUT_COMPOSER_RESIDUAL / MAYBE_SENT），为避免重复发送不再重试",
                            sendVerified: false,
                            composerCleared: false,
                            hasStopButton: finalObs.hasStopButton || lastObs.hasStopButton,
                            inProgress: true,
                            attempts: attempt
                        )
                    }
                    if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
                        backupSkipped = true
                    }
                    return SendPromptResult(
                        ok: true,
                        backupSkipped: backupSkipped,
                        error: nil,
                        sendVerified: true,
                        composerCleared: true,
                        hasStopButton: finalObs.hasStopButton || lastObs.hasStopButton,
                        inProgress: true,
                        attempts: attempt
                    )
                }
                usleep(100_000)
            } while CFAbsoluteTimeGetCurrent() < graceDeadline

            return SendPromptResult(
                ok: false,
                backupSkipped: backupSkipped,
                error: "发送后校验未确认进入生成态：未检测到 stop_button 或侧栏进行中状态（MAYBE_SENT），为避免重复发送不再重试",
                sendVerified: false,
                composerCleared: isComposerCleared(composerText: lastObs.composerText, submittedPrompt: prompt),
                hasStopButton: false,
                inProgress: false,
                attempts: attempt
            )
        }
        // lastState == .stillInComposer -> safe to retry send on next loop iteration.
    }

    // Handle late transition observed right before a retry.
    if lastState == .verified {
        if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
            backupSkipped = true
        }
        return SendPromptResult(
            ok: true,
            backupSkipped: backupSkipped,
            error: nil,
            sendVerified: true,
            composerCleared: true,
            hasStopButton: lastObs.hasStopButton,
            inProgress: true,
            attempts: attemptsExecuted
        )
    }
    if lastState == .inProgressOnly {
        var finalObs = lastObs
        _ = waitUntil(timeoutSec: kInProgressComposerClearWaitSec, intervalMs: 100) {
            finalObs = observePostSend()
            return isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
        }
        let finalCleared = isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
        if !finalCleared {
            return SendPromptResult(
                ok: false,
                backupSkipped: backupSkipped,
                error: "发送后虽检测到 stop_button，但等待 \(String(format: "%.1f", kInProgressComposerClearWaitSec))s 后提示词仍滞留输入框未清空（SENT_BUT_COMPOSER_RESIDUAL / MAYBE_SENT），为避免重复发送不再重试",
                sendVerified: false,
                composerCleared: false,
                hasStopButton: finalObs.hasStopButton || lastObs.hasStopButton,
                inProgress: true,
                attempts: attemptsExecuted
            )
        }
        if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
            backupSkipped = true
        }
        return SendPromptResult(
            ok: true,
            backupSkipped: backupSkipped,
            error: nil,
            sendVerified: true,
            composerCleared: true,
            hasStopButton: finalObs.hasStopButton || lastObs.hasStopButton,
            inProgress: true,
            attempts: attemptsExecuted
        )
    }
    if lastState == .clearedNotBusy {
        let graceDeadline = CFAbsoluteTimeGetCurrent() + kSubmitVerifyHalfTimeoutSec
        repeat {
            if dismissBlockingPostSendCards(axApp) {
                backupSkipped = true
            }
            lastObs = observePostSend()
            lastState = evaluatePostSendState(lastObs, submittedPrompt: prompt)
            if lastState == .verified {
                if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
                    backupSkipped = true
                }
                return SendPromptResult(
                    ok: true,
                    backupSkipped: backupSkipped,
                    error: nil,
                    sendVerified: true,
                    composerCleared: true,
                    hasStopButton: lastObs.hasStopButton,
                    inProgress: true,
                    attempts: attemptsExecuted
                )
            }
            if lastState == .inProgressOnly {
                var finalObs = lastObs
                _ = waitUntil(timeoutSec: kInProgressComposerClearWaitSec, intervalMs: 100) {
                    finalObs = observePostSend()
                    return isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
                }
                let finalCleared = isComposerExplicitlyCleared(composerText: finalObs.composerText, submittedPrompt: prompt)
                if !finalCleared {
                    return SendPromptResult(
                        ok: false,
                        backupSkipped: backupSkipped,
                        error: "发送后虽检测到 stop_button，但等待 \(String(format: "%.1f", kInProgressComposerClearWaitSec))s 后提示词仍滞留输入框未清空（SENT_BUT_COMPOSER_RESIDUAL / MAYBE_SENT），为避免重复发送不再重试",
                        sendVerified: false,
                        composerCleared: false,
                        hasStopButton: finalObs.hasStopButton || lastObs.hasStopButton,
                        inProgress: true,
                        attempts: attemptsExecuted
                    )
                }
                if !skipPostWait && !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
                    backupSkipped = true
                }
                return SendPromptResult(
                    ok: true,
                    backupSkipped: backupSkipped,
                    error: nil,
                    sendVerified: true,
                    composerCleared: true,
                    hasStopButton: finalObs.hasStopButton || lastObs.hasStopButton,
                    inProgress: true,
                    attempts: attemptsExecuted
                )
            }
            usleep(100_000)
        } while CFAbsoluteTimeGetCurrent() < graceDeadline

        return SendPromptResult(
            ok: false,
            backupSkipped: backupSkipped,
            error: "发送后校验未确认进入生成态：未检测到 stop_button 或侧栏进行中状态（MAYBE_SENT），为避免重复发送不再重试",
            sendVerified: false,
            composerCleared: isComposerCleared(composerText: lastObs.composerText, submittedPrompt: prompt),
            hasStopButton: false,
            inProgress: false,
            attempts: attemptsExecuted
        )
    }

    // Confirmed unsent (stillInComposer): wipe our leftover prompt draft so it does not stay stuck in Gemini.app.
    let cleaned = cleanupComposerDraftIfMatches(axApp, expectedPrompt: prompt)
    return SendPromptResult(
        ok: false,
        backupSkipped: backupSkipped,
        error: "发送后校验失败：共尝试 \(attemptsExecuted) 次后提示词仍留在输入框且未进入生成态（无 stop_button）",
        sendVerified: false,
        composerCleared: false,
        hasStopButton: false,
        inProgress: false,
        attempts: attemptsExecuted,
        composerCleanedOnFail: cleaned
    )
}

func inputAndSendPromptBackground(_ axApp: AXUIElement, prompt: String, skipPostWait: Bool = false, targetConvId: String? = nil) -> (ok: Bool, backupSkipped: Bool, error: String?) {
    var beforeIds = Set<String>()
    if let mw = getMainWindow(axApp) {
        beforeIds = Set(listSidebarConversations(mw).map { $0.id })
        if gNewChatStartedInProcess {
            gLastFreshSelectedConvId = findSelectedSidebarConvId(mw)
            gLastFreshPreSendOk = isFreshEmptyComposerState(mw).ok
        }
    }
    let outcome = inputAndSendPromptBackgroundDetailed(
        axApp,
        prompt: prompt,
        skipPostWait: skipPostWait,
        targetConvId: targetConvId,
        beforeConvIds: beforeIds,
        requireFreshEmptyBeforeWrite: gNewChatStartedInProcess
    )
    gLastSendPromptResult = outcome
    return (outcome.ok, outcome.backupSkipped, outcome.error)
}

// MARK: - Dump AX Tree

func dumpAXTree(_ el: AXUIElement, depth: Int = 0, maxDepth: Int = 18) {
    if depth > maxDepth { return }
    let indent = String(repeating: "  ", count: depth)
    let role = axString(el, kAXRoleAttribute)
    let sub = axString(el, kAXSubroleAttribute)
    let id = axString(el, "AXIdentifier")
    let title = axString(el, kAXTitleAttribute)
    let desc = axString(el, kAXDescriptionAttribute)
    let help = axString(el, kAXHelpAttribute)
    let val = axAttr(el, kAXValueAttribute).map { "\($0)".replacingOccurrences(of: "\n", with: "\\n") } ?? ""
    var parts = [role]
    if !sub.isEmpty { parts.append("sub=\(sub)") }
    if !id.isEmpty { parts.append("id=\(id)") }
    if !title.isEmpty { parts.append("title=\(title.prefix(60))") }
    if !desc.isEmpty { parts.append("desc=\(desc.prefix(60))") }
    if !help.isEmpty { parts.append("help=\(help.prefix(40))") }
    if !val.isEmpty && !val.hasPrefix("<AX") { parts.append("val=\(val.prefix(60))") }
    let acts = axActions(el).filter { !$0.contains("\n") }
    if !acts.isEmpty { parts.append("acts=\(acts.joined(separator: ","))") }
    print("\(indent)- \(parts.joined(separator: " | "))")
    for c in axChildren(el) {
        dumpAXTree(c, depth: depth + 1, maxDepth: maxDepth)
    }
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    emitAndExit(JSONResult(
        ok: false,
        code: 2,
        error: "用法: gemini-ax-helper <check|dump|resolve-mount|plan-desktop-restore|connect-folder|prepare-pool-slot|dispatch|dismiss-backup-prompt|conv-status|continue-conv|stop-conv|rename-conv> [--dir <路径>] [--mount-dir <路径>] [--conv-id <会话ID>] [--title <标题>] [--prompt <内容>] [--wait-sec <秒>]"
    ))
}

if cmd == "self-test-folder-menu-error" {
    var targetDir = ""
    var authRaw = ""
    var menuRaw = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]; i += 2
        } else if args[i] == "--authorized", i + 1 < args.count {
            authRaw = args[i + 1]; i += 2
        } else if args[i] == "--menu", i + 1 < args.count {
            menuRaw = args[i + 1]; i += 2
        } else {
            i += 1
        }
    }
    let auths = authRaw.split(separator: ",").map { canonicalPath(String($0)) }.filter { !$0.isEmpty }
    let menus = menuRaw.split(separator: ",").map { canonicalPath(String($0)) }.filter { !$0.isEmpty }
    let out = formatFolderMenuMissingOutcome(
        targetCanonical: canonicalPath(targetDir),
        authorizedFolders: auths,
        menuPaths: menus,
        prevAppName: ""
    )
    emitAndExit(JSONResult(
        ok: out.ok,
        code: 13,
        error: out.error,
        folder_mode: out.mode,
        target_dir: canonicalPath(targetDir)
    ))
}

if cmd == "resolve-mount" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "resolve-mount 需要 --dir 参数"))
    }
    let absDir = canonicalPath(targetDir)
    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    if let best = findBestConnectedRoot(targetCanonical: absDir, roots: connected) {
        let mode = (best == absDir) ? "exact" : "parent"
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: mode == "exact" ? "目标目录已直接连接" : "已命中预连父目录：\(best)",
            folder_mode: mode,
            mount_dir: best,
            target_dir: absDir,
            connected_folders: connected,
            active_user_alias: activeUserAlias,
            recommended_roots: recommendedRootsStatus(connected: connected)
        ))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "目标目录不在任何已连接父目录内",
        folder_mode: "unconnected",
        mount_dir: "",
        target_dir: absDir,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        recommended_roots: recommendedRootsStatus(connected: connected)
    ))
}

if cmd == "plan-desktop-restore" {
    var geminiState = "behind"
    var hasPrevApp = false
    var hasPrevFocus = false
    var i = 1
    while i < args.count {
        if args[i] == "--gemini-state", i + 1 < args.count {
            geminiState = args[i + 1]
            i += 2
        } else if args[i] == "--has-prev-app" {
            hasPrevApp = true
            i += 1
        } else if args[i] == "--has-prev-focus" {
            hasPrevFocus = true
            i += 1
        } else {
            i += 1
        }
    }
    let validStates = Set(["minimized", "hidden", "behind", "front"])
    if !validStates.contains(geminiState) {
        emitAndExit(JSONResult(ok: false, code: 2, error: "无效的 --gemini-state：\(geminiState)"))
    }
    let steps = computeDesktopRestoreSteps(
        geminiPrevState: geminiState,
        hasPrevNonGeminiApp: hasPrevApp,
        hasPrevFocus: hasPrevFocus
    )
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "桌面恢复计划生成成功",
        desktop_restored: !steps.isEmpty,
        gemini_prev_state: geminiState,
        restore_steps: steps,
        restore_sec: 0.0
    ))
}

if cmd == "self-test-allow-button" {
    var btnId = ""
    var btnTitle = ""
    var btnDesc = ""
    var i = 1
    while i < args.count {
        if args[i] == "--id", i + 1 < args.count {
            btnId = args[i + 1]
            i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            btnTitle = args[i + 1]
            i += 2
        } else if args[i] == "--desc", i + 1 < args.count {
            btnDesc = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    let matched = isAllowConfirmationButton(id: btnId, title: btnTitle, desc: btnDesc)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: matched ? "matched" : "not_matched",
        tool_allowed: matched ? "matched" : nil
    ))
}

func isRenameMenuItem(title: String, desc: String) -> Bool {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let tl = t.lowercased()
    let dl = d.lowercased()
    return t == "重命名" || d == "重命名" || tl == "rename" || dl == "rename" ||
           t.contains("重命名") || d.contains("重命名") || tl.contains("rename") || dl.contains("rename")
}

func isRenameConfirmButton(id: String, title: String, desc: String, enabled: Bool?) -> Bool {
    if enabled == false { return false }
    let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines)
    if idTrim == "tab_stop_确认" || idTrim.lowercased() == "tab_stop_confirm" || idTrim.lowercased() == "tab_stop_save" {
        return true
    }
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let vals = Set([d, t, d.lowercased(), t.lowercased()])
    return !vals.isDisjoint(with: ["确认", "重命名", "确定", "保存", "完成", "confirm", "rename", "ok", "save", "done"])
}

func isMatchingConversationContextMenu(
    menuId: String,
    hasRenameItem: Bool,
    frameWidth: Double,
    targetConvId: String,
    inTargetCell: Bool
) -> Bool {
    if inTargetCell {
        if !menuId.isEmpty && menuId != targetConvId { return false }
        return menuId == targetConvId || hasRenameItem
    }
    if menuId == targetConvId && hasRenameItem { return true }
    return frameWidth > 0 && hasRenameItem
}

if cmd == "self-test-rename-fixture" {
    var mode = ""
    var convId = ""
    var menuId = ""
    var hasRename = false
    var frameW: Double = 0
    var inCell = false
    var btnId = ""
    var btnTitle = ""
    var btnDesc = ""
    var btnEnabled: Bool? = nil
    var i = 1
    while i < args.count {
        if args[i] == "--mode", i + 1 < args.count {
            mode = args[i + 1]; i += 2
        } else if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]; i += 2
        } else if args[i] == "--menu-id", i + 1 < args.count {
            menuId = args[i + 1]; i += 2
        } else if args[i] == "--has-rename", i + 1 < args.count {
            hasRename = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else if args[i] == "--frame-w", i + 1 < args.count {
            frameW = Double(args[i + 1]) ?? 0; i += 2
        } else if args[i] == "--in-cell", i + 1 < args.count {
            inCell = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else if args[i] == "--id", i + 1 < args.count {
            btnId = args[i + 1]; i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            btnTitle = args[i + 1]; i += 2
        } else if args[i] == "--desc", i + 1 < args.count {
            btnDesc = args[i + 1]; i += 2
        } else if args[i] == "--enabled", i + 1 < args.count {
            btnEnabled = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else {
            i += 1
        }
    }
    let matched: Bool
    if mode == "menu" {
        matched = isMatchingConversationContextMenu(
            menuId: menuId,
            hasRenameItem: hasRename,
            frameWidth: frameW,
            targetConvId: convId,
            inTargetCell: inCell
        )
    } else if mode == "confirm" {
        matched = isRenameConfirmButton(id: btnId, title: btnTitle, desc: btnDesc, enabled: btnEnabled)
    } else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "未知 self-test-rename-fixture mode: \(mode)", renamed: false))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: matched ? "matched" : "not_matched",
        renamed: matched
    ))
}

if cmd == "self-test-fresh-session-guard" {
    var selectedConv: String? = nil
    var hasStop = false
    var hasStoppedMarker = false
    var hasComposer = true
    var composerText: String? = ""
    var sidebarReadable = true
    var i = 1
    while i < args.count {
        if args[i] == "--selected-conv", i + 1 < args.count {
            selectedConv = args[i + 1]; i += 2
        } else if args[i] == "--has-stop" {
            hasStop = true; i += 1
        } else if args[i] == "--has-stopped-marker" {
            hasStoppedMarker = true; i += 1
        } else if args[i] == "--no-composer" {
            hasComposer = false; composerText = nil; i += 1
        } else if args[i] == "--composer-unreadable" {
            hasComposer = true; composerText = nil; i += 1
        } else if args[i] == "--sidebar-unreadable" {
            sidebarReadable = false; i += 1
        } else if args[i] == "--composer-text", i + 1 < args.count {
            composerText = args[i + 1]; hasComposer = true; i += 2
        } else {
            i += 1
        }
    }
    let obs = FreshComposerObservation(
        selectedConvId: selectedConv,
        hasStopButton: hasStop,
        hasStoppedResponseMarker: hasStoppedMarker,
        hasComposer: hasComposer,
        composerText: hasComposer ? composerText : nil,
        sidebarReadable: sidebarReadable
    )
    let res = evaluateFreshEmptyComposerState(obs)
    emitAndExit(JSONResult(
        ok: res.ok,
        code: res.ok ? 0 : 14,
        message: res.ok ? "fresh_empty_ok" : "PRE_SEND_SESSION_DRIFT",
        error: res.reason,
        selected_conv_id: selectedConv,
        pre_send_fresh_ok: res.ok
    ))
}

if cmd == "self-test-post-send-verify" {
    var submittedPrompt = ""
    var composerText: String? = nil
    var hasComposer = true
    var hasStop = false
    var sidebarBusy = false
    var newConvAppeared = false
    var i = 1
    while i < args.count {
        if args[i] == "--prompt", i + 1 < args.count {
            submittedPrompt = args[i + 1]; i += 2
        } else if args[i] == "--composer-text", i + 1 < args.count {
            composerText = args[i + 1]; hasComposer = true; i += 2
        } else if args[i] == "--composer-absent" {
            composerText = nil; hasComposer = false; i += 1
        } else if args[i] == "--has-stop" {
            hasStop = true; i += 1
        } else if args[i] == "--sidebar-busy" {
            sidebarBusy = true; i += 1
        } else if args[i] == "--new-conv-appeared" {
            newConvAppeared = true; i += 1
        } else {
            i += 1
        }
    }
    let obs = PostSendObservation(
        composerText: hasComposer ? (composerText ?? "") : nil,
        hasStopButton: hasStop,
        sidebarBusy: sidebarBusy,
        newConvAppeared: newConvAppeared
    )
    let state = evaluatePostSendState(obs, submittedPrompt: submittedPrompt)
    let cleared = isComposerCleared(composerText: obs.composerText, submittedPrompt: submittedPrompt)
    let verified = (state == .verified || state == .inProgressOnly)
    emitAndExit(JSONResult(
        ok: verified,
        code: verified ? 0 : 14,
        message: state.rawValue,
        in_progress: hasStop || sidebarBusy,
        sidebar_busy: sidebarBusy,
        has_stop_button: hasStop,
        send_verified: verified,
        composer_cleared: cleared
    ))
}

if cmd == "self-test-send-action-plan" {
    var attempt = 1
    var sendConfirm = false
    var composerConfirm = false
    var i = 1
    while i < args.count {
        if args[i] == "--attempt", i + 1 < args.count {
            attempt = Int(args[i + 1]) ?? 1; i += 2
        } else if args[i] == "--send-confirm" {
            sendConfirm = true; i += 1
        } else if args[i] == "--composer-confirm" {
            composerConfirm = true; i += 1
        } else {
            i += 1
        }
    }
    let steps = planSendActionSteps(
        attempt: attempt,
        sendButtonSupportsConfirm: sendConfirm,
        composerSupportsConfirm: composerConfirm
    )
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: steps.map(\.rawValue).joined(separator: ","),
        step_timings_ms: [
            "retry_delay_ms": Double(kPostSendRetryDelayUs) / 1000.0,
            "verify_timeout_ms": kPostSendVerifyTimeoutSec * 1000.0,
            "post_write_settle_ms": Double(kPostWriteSendSettleUs) / 1000.0,
            "focus_settle_ms": Double(kPostSendFocusSettleUs) / 1000.0,
            "max_retries": Double(kPostSendMaxRetries),
        ]
    ))
}

if cmd == "self-test-new-task-outcome" {
    var triggered = true
    var winAvailable = true
    var freshOk = true
    var freshReason: String? = nil
    var selectedConv: String? = nil
    var inTaskMode = true
    var hasAssignControl = true
    var modeSwitched = true
    var postWinAvailable = true
    var postFreshOk = true
    var postFreshReason: String? = nil
    var postSelectedConv: String? = nil
    var i = 1
    while i < args.count {
        if args[i] == "--not-triggered" {
            triggered = false; i += 1
        } else if args[i] == "--window-lost" {
            winAvailable = false; i += 1
        } else if args[i] == "--not-fresh" {
            freshOk = false; i += 1
        } else if args[i] == "--fresh-reason", i + 1 < args.count {
            freshReason = args[i + 1]; i += 2
        } else if args[i] == "--selected-conv", i + 1 < args.count {
            selectedConv = args[i + 1]; i += 2
        } else if args[i] == "--not-task-mode" {
            inTaskMode = false; i += 1
        } else if args[i] == "--no-assign-control" {
            hasAssignControl = false; i += 1
        } else if args[i] == "--switch-failed" {
            modeSwitched = false; i += 1
        } else if args[i] == "--post-window-lost" {
            postWinAvailable = false; i += 1
        } else if args[i] == "--post-not-fresh" {
            postFreshOk = false; i += 1
        } else if args[i] == "--post-fresh-reason", i + 1 < args.count {
            postFreshReason = args[i + 1]; i += 2
        } else if args[i] == "--post-selected-conv", i + 1 < args.count {
            postSelectedConv = args[i + 1]; i += 2
        } else {
            i += 1
        }
    }
    let out = evaluateNewTaskSetupOutcome(NewTaskSetupObservation(
        triggered: triggered,
        windowAvailable: winAvailable,
        freshOk: freshOk,
        freshReason: freshReason,
        selectedConvId: selectedConv,
        inTaskMode: inTaskMode,
        hasAssignModeControl: hasAssignControl,
        modeSwitched: modeSwitched,
        postSetupWindowAvailable: postWinAvailable,
        postSetupFreshOk: postFreshOk,
        postSetupFreshReason: postFreshReason,
        postSetupSelectedConvId: postSelectedConv
    ))
    emitAndExit(JSONResult(
        ok: out.ok,
        code: out.ok ? 0 : 12,
        message: out.ok ? "new_task_ready" : out.failReason,
        error: out.error,
        fail_reason: out.failReason,
        fail_stage: out.failStage,
        selected_conv_id: out.selectedConvId,
        pre_send_fresh_ok: out.preSendFreshOk
    ))
}

if cmd == "self-test-confirm-card" {
    var cardTitle = ""
    var staticTexts: [String] = []
    var buttons: [ConfirmButtonMeta] = []
    var hasWaitingContext = false
    var allowAllCards = false
    var i = 1
    while i < args.count {
        if args[i] == "--title", i + 1 < args.count {
            cardTitle = args[i + 1]
            i += 2
        } else if args[i] == "--text", i + 1 < args.count {
            staticTexts.append(args[i + 1])
            i += 2
        } else if args[i] == "--waiting-context" {
            hasWaitingContext = true
            i += 1
        } else if args[i] == "--manual-override" {
            allowAllCards = true
            i += 1
        } else if args[i] == "--button", i + 1 < args.count {
            // Format: id|title|desc|enabled(1/0)
            let parts = args[i + 1].components(separatedBy: "|")
            let bId = parts.count > 0 ? parts[0] : ""
            let bTitle = parts.count > 1 ? parts[1] : ""
            let bDesc = parts.count > 2 ? parts[2] : ""
            let bEnabled = parts.count > 3 ? (parts[3] != "0" && parts[3].lowercased() != "false") : true
            buttons.append(ConfirmButtonMeta(id: bId, title: bTitle, desc: bDesc, enabled: bEnabled))
            i += 2
        } else {
            i += 1
        }
    }
    switch evaluateConfirmationCard(
        cardTitle: cardTitle,
        staticTexts: staticTexts,
        buttons: buttons,
        hasWaitingContext: hasWaitingContext,
        allowAllCards: allowAllCards
    ) {
    case .matched(let m):
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: m.allowButtonLabel,
            tool_allowed: m.cardTitle,
            confirm_card: m.cardTitle,
            confirm_button: m.allowButtonLabel,
            confirm_deny_button: m.denyButtonLabel,
            confirm_reason: m.reason,
        ))
    case .blocked(let reason, let title, let denyLabel):
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "blocked",
            tool_allowed: nil,
            confirm_card: title.isEmpty ? nil : title,
            confirm_button: nil,
            confirm_deny_button: denyLabel.isEmpty ? nil : denyLabel,
            confirm_reason: reason
        ))
    case .noMatch:
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "not_matched",
            tool_allowed: nil
        ))
    }
}

func checkAccessibilityTrustedForGemini() -> Bool {
    if #available(macOS 27.3, *) {
        // macOS 27.3 引入按应用授权（系统与 App 保护覆盖 / 辅助功能）；
        // 仅授权 com.google.GeminiMacOS 时，全局 AXIsProcessTrusted() 会返回 false。
        // 用 dlsym(RTLD_DEFAULT = -2, ...) 动态解析符号，避免低版本 macOS SDK（如 27.2 或 CI runner）编译失败。
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "kAXTrustedCheckOptionTargetBundleIdentifier"),
           let keyRef = sym.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee {
            let key = keyRef.takeUnretainedValue() as String
            let options = [key: kGeminiBundleID] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
    }
    return AXIsProcessTrusted()
}

let trusted = checkAccessibilityTrustedForGemini()

if cmd == "check" {
    let installed = FileManager.default.fileExists(atPath: kGeminiAppPath)
    let running = getGeminiApp() != nil
    let locked = isScreenLocked()
    let asleep = isDisplayAsleep()
    let passwordRequired = isPasswordRequired()
    let keybagLockState = getKeybagLockState().map { Int($0) } ?? -1
    let graceRemainingSec = getGraceRemainingSec()
    let screenSaverRunning = isScreenSaverRunning()
    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    let recStatus = recommendedRootsStatus(connected: connected)
    if !trusted {
        emitAndExit(JSONResult(
            ok: false,
            code: 10,
            error: "缺少 macOS 辅助功能权限：请打开「系统设置 -> 隐私与安全性 -> 辅助功能」，启用当前终端/宿主应用以及 gemini-ax-helper 的权限后重试（macOS 27.3+ 请在「辅助功能」或「系统与 App 保护覆盖」中授权，支持仅限定给 Gemini.app）。",
            trusted: false,
            gemini_running: running,
            gemini_installed: installed,
            connected_folders: connected,
            active_user_alias: activeUserAlias,
            recommended_roots: recStatus,
            screen_locked: locked,
            display_asleep: asleep,
            password_required: passwordRequired,
            keybag_lock_state: keybagLockState,
            grace_remaining_sec: graceRemainingSec,
            screen_saver_running: screenSaverRunning
        ))
    }
    let checkMsg: String = {
        if !installed { return "未找到 /Applications/Gemini.app" }
        if passwordRequired { return "辅助功能权限正常，但当前 macOS 处于真密码锁屏状态（keybag_lock_state=\(keybagLockState)，已跳过自动唤醒，派发将返回退出码 11）" }
        if locked { return "辅助功能权限正常，但当前 macOS 处于免密屏保/熄屏宽限期护盾态（派发前将尝试安全唤醒解除护盾）" }
        if asleep { return "辅助功能权限正常，但显示器当前处于息屏状态（派发前将尝试唤醒）" }
        return "辅助功能权限与 Gemini.app 状态正常（纯后台零弹窗复用派发就绪）"
    }()
    emitAndExit(JSONResult(
        ok: installed,
        code: installed ? 0 : 11,
        message: checkMsg,
        error: installed ? nil : "未安装 /Applications/Gemini.app",
        trusted: true,
        gemini_running: running,
        gemini_installed: installed,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        recommended_roots: recStatus,
        screen_locked: locked,
        display_asleep: asleep,
        password_required: passwordRequired,
        keybag_lock_state: keybagLockState,
        grace_remaining_sec: graceRemainingSec,
        screen_saver_running: screenSaverRunning
    ))
}

if !trusted {
    emitAndExit(JSONResult(
        ok: false,
        code: 10,
        error: "缺少 macOS 辅助功能权限：请打开「系统设置 -> 隐私与安全性 -> 辅助功能」，允许当前终端或调用程序控制电脑后重试（macOS 27.3+ 请在「辅助功能」或「系统与 App 保护覆盖」中授权，支持仅限定给 Gemini.app）。",
        trusted: false
    ))
}

if cmd == "composer-ready" {
    let includeDraft = args.contains("--include-draft")
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: "Gemini.app 未运行",
            gemini_running: false,
            composer_ready: false,
            composer_has_draft: false,
            composer_draft_len: 0
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = getMainWindowWithSafeWake(axApp) else {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未找到 Gemini 主窗口"),
            gemini_running: true,
            composer_ready: false,
            composer_has_draft: false,
            composer_draft_len: 0,
            screen_locked: isScreenLocked(),
            display_asleep: isDisplayAsleep(),
            password_required: isPasswordRequired(),
            keybag_lock_state: getKeybagLockState().map { Int($0) } ?? -1,
            grace_remaining_sec: getGraceRemainingSec(),
            screen_saver_running: isScreenSaverRunning()
        ))
    }
    let contentRoot = findContentContainer(mw) ?? mw
    let composer = findComposerTextArea(contentRoot) ?? (contentRoot !== mw ? findComposerTextArea(mw) : nil)
    let hasComposer = (composer != nil)
    let draftRaw = composer.map { axString($0, kAXValueAttribute) } ?? ""
    let draftTrimmed = draftRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasDraft = !draftTrimmed.isEmpty
    emitAndExit(JSONResult(
        ok: hasComposer,
        code: hasComposer ? 0 : 11,
        message: hasComposer ? "主窗口输入框已就绪" : "主窗口输入框(AXTextArea)尚未就绪",
        error: hasComposer ? nil : "主窗口输入框(AXTextArea)尚未就绪",
        gemini_running: true,
        composer_ready: hasComposer,
        composer_has_draft: hasDraft,
        composer_draft_len: draftTrimmed.count,
        composer_draft_text: (includeDraft && hasDraft) ? draftRaw : nil
    ))
}

if cmd == "dump" {
    guard let app = ensureGeminiRunning() else {
        fputs("未找到或无法启动 /Applications/Gemini.app\n", stderr)
        exit(11)
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = ensureMainWindow(axApp, app: app) else {
        fputs("未找到 Gemini 主窗口\n", stderr)
        exit(11)
    }
    dumpAXTree(mw, depth: 0, maxDepth: 18)
    exit(0)
}

if cmd == "connect-folder" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "connect-folder 需要 --dir 参数"))
    }
    var isDir: ObjCBool = false
    let absDir = canonicalPath(targetDir)
    guard FileManager.default.fileExists(atPath: absDir, isDirectory: &isDir), isDir.boolValue else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "目标目录不存在：\(absDir)"))
    }

    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    if connected.contains(absDir) {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "目录已在 Gemini Connected folders 中，无需重复连接",
            folder_mode: "already_connected",
            mount_dir: absDir,
            target_dir: absDir,
            foreground_sec: 0.0,
            connected_folders: connected,
            active_user_alias: activeUserAlias
        ))
    }

    // 为彻底避免前景抢占与窗口抬升，不再在代码内拉起 NSOpenPanel 强制切前台
    emitAndExit(JSONResult(
        ok: false,
        code: 13,
        error: "目录 \(absDir) 尚未加入 Gemini「已连接的文件夹」。为防止切前台与窗口浮起，已禁用自动弹 NSOpenPanel；请手动在 Gemini「设置 -> 已连接的文件夹」添加 \(absDir) 一次，随后执行 `gemini-app-run prepare-pool --dir \(absDir)` 即可全程纯后台零弹窗派活。",
        folder_mode: "unconnected",
        target_dir: absDir,
        foreground_sec: 0.0,
        connected_folders: connected,
        active_user_alias: activeUserAlias
    ))
}

if cmd == "prepare-pool-slot" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "prepare-pool-slot 需要 --dir 参数"))
    }
    let absDir = canonicalPath(targetDir)
    let connected = readAuthorizedConnectedFolders()
    guard let bestRoot = findBestConnectedRoot(targetCanonical: absDir, roots: connected) else {
        emitAndExit(JSONResult(
            ok: false,
            code: 13,
            error: "目录 \(absDir) 未在 Gemini 已连接目录中，请先在 Gemini 设置里添加后再建槽。",
            folder_mode: "unconnected",
            target_dir: absDir
        ))
    }
    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app"))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = ensureMainWindow(axApp, app: app) else {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口"),
            screen_locked: isScreenLocked(),
            display_asleep: isDisplayAsleep(),
            password_required: isPasswordRequired(),
            keybag_lock_state: getKeybagLockState().map { Int($0) } ?? -1,
            grace_remaining_sec: getGraceRemainingSec(),
            screen_saver_running: isScreenSaverRunning()
        ))
    }
    dismissStaleDialogs(axApp)
    let beforeIds = Set(listSidebarConversations(mw).map { $0.id })
    let snapshot = captureDesktopSnapshot(app: app, axApp: axApp, mw: mw)
    var restoreOutcome: (restored: Bool, steps: [String], elapsedSec: Double)? = nil
    func ensureRestored() -> (restored: Bool, steps: [String], elapsedSec: Double) {
        if let existing = restoreOutcome { return existing }
        let r = restoreDesktopAfterFolderMenu(snapshot: snapshot, app: app, axApp: axApp)
        restoreOutcome = r
        return r
    }

    guard startNewTask(axApp, mw) else {
        let r = ensureRestored()
        emitAndExit(JSONResult(ok: false, code: 12, error: "未能新建对话或切换到任务模式", prev_app: snapshot.prevAppName, desktop_restored: r.restored, gemini_prev_state: snapshot.geminiPrevState, restore_steps: r.steps, restore_sec: r.elapsedSec))
    }
    let conn = connectFolderViaMenu(axApp, targetDir: bestRoot, preferredMountDir: bestRoot)
    let r = ensureRestored()
    if !conn.ok {
        emitAndExit(JSONResult(ok: false, code: 13, error: conn.error ?? "挂载父目录失败", target_dir: absDir, prev_app: snapshot.prevAppName, desktop_restored: r.restored, gemini_prev_state: snapshot.geminiPrevState, restore_steps: r.steps, restore_sec: r.elapsedSec))
    }
    let initPrompt = "[gapp-pool] 初始化后台复用会话槽位（mount=\(bestRoot)），请只回复 OK，不要修改任何文件。"
    let sent = inputAndSendPromptBackground(axApp, prompt: initPrompt)
    if !sent.ok {
        emitAndExit(JSONResult(ok: false, code: 14, error: sent.error ?? "初始化槽位发送失败", mount_dir: bestRoot, prev_app: snapshot.prevAppName, desktop_restored: r.restored, gemini_prev_state: snapshot.geminiPrevState, restore_steps: r.steps, restore_sec: r.elapsedSec))
    }
    var newConvId = ""
    _ = waitUntil(timeoutSec: 5.0, intervalMs: 120) {
        guard let w2 = getMainWindow(axApp) else { return false }
        let items = listSidebarConversations(w2)
        if let added = items.first(where: { !beforeIds.contains($0.id) }) {
            newConvId = added.id
            return true
        }
        return false
    }
    var slotIdleReady = false
    if !newConvId.isEmpty {
        let idleWaitSec: Double = {
            if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PREPARE_IDLE_WAIT_SEC"],
               let val = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               val >= 0.0 {
                return val
            }
            return 25.0
        }()
        // 等待 UI 将刚发出的初始化消息状态刷新到侧边栏 / stop_button，再轮询直至 "OK" 回复结束变为真正空闲
        if idleWaitSec > 0.0 {
            usleep(350_000)
            slotIdleReady = waitUntil(timeoutSec: idleWaitSec, intervalMs: 250) {
                guard let w3 = getMainWindow(axApp) else { return false }
                guard let item = findSidebarConversationById(w3, convId: newConvId) else { return false }
                if isSidebarItemBusyOrNeedsAttention(item.desc) { return false }
                let sel = isElementOrRowSelected(item.element)
                let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
                if isSelected {
                    let stopRoot = findContentContainer(w3) ?? w3
                    let stopDepth = (stopRoot === w3) ? 18 : 14
                    if axFind(stopRoot, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil {
                        return false
                    }
                }
                return true
            }
        }
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: slotIdleReady ? "已预建挂载 \(bestRoot) 的空闲复用会话槽位" : "已预建挂载 \(bestRoot) 的复用会话槽位（仍在等待初始化回复结束）",
        folder_mode: conn.mode,
        mount_dir: bestRoot,
        target_dir: absDir,
        foreground_sec: 0.0,
        prev_app: snapshot.prevAppName,
        conv_id: newConvId,
        dispatch_mode: "prepare_pool",
        desktop_restored: r.restored,
        gemini_prev_state: snapshot.geminiPrevState,
        restore_steps: r.steps,
        restore_sec: r.elapsedSec,
        slot_idle_ready: slotIdleReady
    ))
}

if cmd == "dismiss-backup-prompt" {
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "Gemini.app 未运行，无需处理备份上限提示",
            gemini_running: false,
            backup_skipped: false
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "Gemini 主窗口未打开，无需处理备份上限提示",
            gemini_running: true,
            backup_skipped: false
        ))
    }
    let skipped = dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: skipped ? "已后台点击备份上限提示卡片的「继续」按钮" : "未发现备份上限提示卡片",
        gemini_running: true,
        backup_skipped: skipped
    ))
}

if cmd == "dispatch" {
    var targetDir = ""
    var mountDir: String? = nil
    var prompt = ""
    var targetModel = ""
    var allowFolderMenu = false
    var skipPostWait = false
    var preferredConvIds: [String] = []
    var excludedConvIds: Set<String> = []
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else if args[i] == "--mount-dir", i + 1 < args.count {
            mountDir = args[i + 1]
            i += 2
        } else if args[i] == "--prompt", i + 1 < args.count {
            prompt = args[i + 1]
            i += 2
        } else if args[i] == "--model", i + 1 < args.count {
            targetModel = args[i + 1]
            i += 2
        } else if args[i] == "--preferred-conv", i + 1 < args.count {
            preferredConvIds.append(args[i + 1])
            i += 2
        } else if args[i] == "--exclude-conv", i + 1 < args.count {
            excludedConvIds.insert(args[i + 1])
            i += 2
        } else if args[i] == "--allow-folder-menu" {
            allowFolderMenu = true
            i += 1
        } else if args[i] == "--skip-post-wait" {
            skipPostWait = true
            i += 1
        } else if args[i] == "--allow-open-panel" {
            // 兼容旧 CLI 参数：不再走前台 open-panel
            i += 1
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty || prompt.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "dispatch 需要 --dir 与 --prompt 参数"))
    }
    var isDir: ObjCBool = false
    let absDir = canonicalPath(targetDir)
    guard FileManager.default.fileExists(atPath: absDir, isDirectory: &isDir), isDir.boolValue else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "目标项目文件夹不存在：\(absDir)"))
    }

    let connected = readAuthorizedConnectedFolders()
    let resolvedMount: String
    if let md = mountDir, !md.isEmpty {
        resolvedMount = canonicalPath(md)
    } else if let best = findBestConnectedRoot(targetCanonical: absDir, roots: connected) {
        resolvedMount = best
    } else {
        emitAndExit(JSONResult(
            ok: false,
            code: 13,
            error: "目标目录 \(absDir) 不在任何已连接父目录内。请先在 Gemini「设置 -> 已连接的文件夹」添加父目录，再执行 `gemini-app-run prepare-pool --dir <父目录>`。",
            folder_mode: "unconnected",
            target_dir: absDir,
            foreground_sec: 0.0
        ))
    }

    let prevName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app"))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = ensureMainWindow(axApp, app: app) else {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口"),
            screen_locked: isScreenLocked(),
            display_asleep: isDisplayAsleep(),
            password_required: isPasswordRequired(),
            keybag_lock_state: getKeybagLockState().map { Int($0) } ?? -1,
            grace_remaining_sec: getGraceRemainingSec(),
            screen_saver_running: isScreenSaverRunning()
        ))
    }

    dismissStaleDialogs(axApp)

    var selectedConvId: String? = nil
    var dispatchMode = "reuse"
    var folderMode = (resolvedMount == absDir) ? "exact" : "parent"

    // 默认走纯零弹窗复用已挂载目录的空闲会话，不触发 ConnectedFolderNSMenu
    let reuse = selectReusableMountedConversation(
        axApp,
        mountCanonical: resolvedMount,
        preferredConvIds: preferredConvIds,
        excludedConvIds: excludedConvIds
    )
    if reuse.ok, let cid = reuse.convId {
        selectedConvId = cid
        dispatchMode = "reuse"
    } else if allowFolderMenu {
        // 仅在显式允许 --allow-folder-menu 时才走新建对话 + 文件夹菜单建槽；建槽前先拍桌面快照，菜单收尾后立刻恢复桌面（目标打断 < 1s）
        let beforeIds = Set(listSidebarConversations(mw).map { $0.id })
        let snapshot = captureDesktopSnapshot(app: app, axApp: axApp, mw: mw)
        var restoreOutcome: (restored: Bool, steps: [String], elapsedSec: Double)? = nil
        func ensureRestored() -> (restored: Bool, steps: [String], elapsedSec: Double) {
            if let existing = restoreOutcome { return existing }
            let r = restoreDesktopAfterFolderMenu(snapshot: snapshot, app: app, axApp: axApp)
            restoreOutcome = r
            return r
        }
        guard startNewTask(axApp, mw) else {
            let r = ensureRestored()
            emitAndExit(JSONResult(
                ok: false,
                code: 12,
                error: "未能新建对话或切换到 Gemini 任务模式",
                prev_app: snapshot.prevAppName,
                desktop_restored: r.restored,
                gemini_prev_state: snapshot.geminiPrevState,
                restore_steps: r.steps,
                restore_sec: r.elapsedSec
            ))
        }
        let conn = connectFolderViaMenu(axApp, targetDir: absDir, preferredMountDir: resolvedMount)
        // 文件夹菜单选完即刻恢复桌面，再在后台写入提示词并发送，把窗口/焦点打断压到最低
        let r = ensureRestored()
        if !conn.ok {
            emitAndExit(JSONResult(
                ok: false,
                code: 13,
                error: conn.error ?? "连接项目文件夹失败",
                folder_mode: conn.mode,
                mount_dir: conn.mountDir,
                target_dir: absDir,
                foreground_sec: 0.0,
                prev_app: snapshot.prevAppName,
                desktop_restored: r.restored,
                gemini_prev_state: snapshot.geminiPrevState,
                restore_steps: r.steps,
                restore_sec: r.elapsedSec
            ))
        }
        folderMode = conn.mode
        dispatchMode = "new_menu"
        var finalModelNewMenu = readCurrentModelName(axApp) ?? ""
        if !targetModel.isEmpty {
            let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
            finalModelNewMenu = mRes.currentModel
            if !mRes.ok {
                emitAndExit(JSONResult(
                    ok: false,
                    code: 12,
                    error: mRes.error ?? "切换模型失败",
                    folder_mode: folderMode,
                    mount_dir: conn.mountDir,
                    target_dir: absDir,
                    foreground_sec: 0.0,
                    prev_app: snapshot.prevAppName,
                    dispatch_mode: dispatchMode,
                    desktop_restored: r.restored,
                    gemini_prev_state: snapshot.geminiPrevState,
                    restore_steps: r.steps,
                    restore_sec: r.elapsedSec,
                    model_tier: finalModelNewMenu,
                    model_readable: !finalModelNewMenu.isEmpty,
                    model_changed: false,
                    available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels
                ))
            }
        }
        let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: skipPostWait)
        if !sent.ok {
            emitAndExit(JSONResult(
                ok: false,
                code: 14,
                error: sent.error ?? "发送任务失败",
                folder_mode: folderMode,
                mount_dir: conn.mountDir,
                target_dir: absDir,
                foreground_sec: 0.0,
                prev_app: snapshot.prevAppName,
                backup_skipped: sent.backupSkipped,
                dispatch_mode: dispatchMode,
                desktop_restored: r.restored,
                gemini_prev_state: snapshot.geminiPrevState,
                restore_steps: r.steps,
                restore_sec: r.elapsedSec
            ))
        }
        var newCid = ""
        _ = waitUntil(timeoutSec: 3.0, intervalMs: 120) {
            guard let w2 = getMainWindow(axApp) else { return false }
            if let added = listSidebarConversations(w2).first(where: { !beforeIds.contains($0.id) }) {
                newCid = added.id
                return true
            }
            return false
        }
        let title = getMainWindow(axApp).map { axString($0, kAXTitleAttribute) } ?? ""
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "任务已通过显式菜单建槽派发到 Gemini.app",
            folder_mode: folderMode,
            mount_dir: conn.mountDir,
            target_dir: absDir,
            foreground_sec: 0.0,
            prev_app: snapshot.prevAppName,
            window_title: title,
            backup_skipped: sent.backupSkipped,
            conv_id: newCid.isEmpty ? nil : newCid,
            dispatch_mode: dispatchMode,
            desktop_restored: r.restored,
            gemini_prev_state: snapshot.geminiPrevState,
            restore_steps: r.steps,
            restore_sec: r.elapsedSec
        ))
    } else {
        // 仅当目标目录的已登记槽位真实忙碌时才标 pool_all_busy=true，避免因无关会话或坏槽位触发上层循环重扫
        let allBusy = !preferredConvIds.isEmpty && reuse.preferredBusyCount > 0
        emitAndExit(JSONResult(
            ok: false,
            code: 13,
            error: reuse.error ?? "未找到可复用的空闲已挂载会话",
            folder_mode: folderMode,
            mount_dir: resolvedMount,
            target_dir: absDir,
            foreground_sec: 0.0,
            prev_app: prevName,
            dispatch_mode: "reuse_failed",
            pool_all_busy: allBusy,
            invalid_convs: reuse.invalidRegisteredConvIds.isEmpty ? nil : reuse.invalidRegisteredConvIds
        ))
    }

    var finalModel = readCurrentModelName(axApp) ?? ""
    var modelChanged = false
    if !targetModel.isEmpty {
        let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
        finalModel = mRes.currentModel
        modelChanged = mRes.changed
        if !mRes.ok {
            emitAndExit(JSONResult(
                ok: false,
                code: 12,
                error: mRes.error ?? "切换模型失败",
                folder_mode: folderMode,
                mount_dir: resolvedMount,
                target_dir: absDir,
                foreground_sec: 0.0,
                prev_app: prevName,
                conv_id: selectedConvId,
                dispatch_mode: dispatchMode,
                model_tier: finalModel,
                model_readable: !finalModel.isEmpty,
                model_changed: false,
                available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels
            ))
        }
    }

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt, targetConvId: selectedConvId)
    if !sent.ok {
        emitAndExit(JSONResult(
            ok: false,
            code: 14,
            error: sent.error ?? "发送任务失败",
            folder_mode: folderMode,
            mount_dir: resolvedMount,
            target_dir: absDir,
            foreground_sec: 0.0,
            prev_app: prevName,
            backup_skipped: sent.backupSkipped,
            conv_id: selectedConvId,
            dispatch_mode: dispatchMode,
            model_tier: finalModel,
            model_readable: !finalModel.isEmpty,
            model_changed: modelChanged
        ))
    }

    let title = getMainWindow(axApp).map { axString($0, kAXTitleAttribute) } ?? ""
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: sent.backupSkipped ? "任务已零弹窗复用会话后台派发（已自动跳过备份上限提示）" : "任务已零弹窗复用会话后台派发",
        folder_mode: folderMode,
        mount_dir: resolvedMount,
        target_dir: absDir,
        foreground_sec: 0.0,
        prev_app: prevName,
        window_title: title,
        backup_skipped: sent.backupSkipped,
        conv_id: selectedConvId,
        dispatch_mode: dispatchMode,
        model_tier: finalModel,
        model_readable: !finalModel.isEmpty,
        model_changed: modelChanged
    ))
}

// 匹配工具运行确认的完整标题，避免把「允许」通用按钮当作工具授权。
func toolConfirmationName(_ text: String) -> String? {
    let patterns = [
        #"^要运行\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*吗\s*[?？]$"#,
        #"^(?:Do you want to run|Run)\s+[“"]([^”"\r\n]+)[”"]\s*[?？]$"#,
    ]
    let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for pattern in patterns {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let range = Range(match.range(at: 1), in: title) else { continue }
        return String(title[range])
    }
    return nil
}

func isConfirmationButtonLabel(_ text: String, prefixes: [String], caseInsensitive: Bool = false) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
    for prefix in prefixes {
        if trimmed.compare(prefix, options: options) == .orderedSame {
            return true
        }
        if let range = trimmed.range(of: prefix, options: options.union(.anchored)) {
            let rest = trimmed[range.upperBound...]
            if rest.hasPrefix("，") || rest.hasPrefix(",") {
                return true
            }
        }
    }
    return false
}

func isAllowConfirmationButtonLabel(_ text: String) -> Bool {
    return isConfirmationButtonLabel(text, prefixes: ["允许", "Allow"], caseInsensitive: false)
}

func isAllowConfirmationButton(id: String, title: String, desc: String) -> Bool {
    if id == "tab_stop_允许" || id == "tab_stop_Allow" {
        return true
    }
    return isAllowConfirmationButtonLabel(title) || isAllowConfirmationButtonLabel(desc)
}

// 依据: 2026-12-20 现场 AX dump 实测「运行命令」卡片拒绝按钮为 id=tab_stop_拒绝 desc=拒绝;
// 未验证: 英文 UI 等价按钮 id=tab_stop_Deny / desc=Deny 尚未在英文界面实测。
func isDenyConfirmationButton(id: String, title: String, desc: String) -> Bool {
    if id == "tab_stop_拒绝" || id.caseInsensitiveCompare("tab_stop_Deny") == .orderedSame {
        return true
    }
    return isConfirmationButtonLabel(title, prefixes: ["拒绝", "Deny"], caseInsensitive: true)
        || isConfirmationButtonLabel(desc, prefixes: ["拒绝", "Deny"], caseInsensitive: true)
}

// Button priority for run-command confirmation cards:
// 3 = persistent allow (e.g. 在此对话中允许 / 始终允许; 未验证: 仅按常见文案预留)
// 2 = regular allow (实测: tab_stop_允许 / 允许; 未验证: tab_stop_Allow / Allow)
// 1 = allow once (未验证: 允许一次 / Allow once)
// 0 = not an allow button
func allowConfirmationButtonPriority(id: String, title: String, desc: String) -> Int {
    let persistentIds = [
        "tab_stop_在此对话中允许",
        "tab_stop_始终允许",
        "tab_stop_总是允许",
        "tab_stop_Always allow",
        "tab_stop_Allow in this conversation",
    ]
    let onceIds = [
        "tab_stop_允许一次",
        "tab_stop_仅允许一次",
        "tab_stop_Allow once",
    ]
    // Check explicit button IDs before fallback labels so specific once/persistent IDs
    // are not misclassified by a generic "允许"/"Allow" description.
    if persistentIds.contains(where: { id.caseInsensitiveCompare($0) == .orderedSame }) {
        return 3
    }
    if onceIds.contains(where: { id.caseInsensitiveCompare($0) == .orderedSame }) {
        return 1
    }
    if id == "tab_stop_允许" || id == "tab_stop_Allow" {
        return 2
    }
    let persistentLabels = [
        "在此对话中允许",
        "始终允许",
        "总是允许",
        "一直允许",
        "Allow in this conversation",
        "Allow for this conversation",
        "Allow in this chat",
        "Always allow",
        "Allow always",
    ]
    if isConfirmationButtonLabel(title, prefixes: persistentLabels, caseInsensitive: true)
        || isConfirmationButtonLabel(desc, prefixes: persistentLabels, caseInsensitive: true) {
        return 3
    }
    let onceLabels = [
        "允许一次",
        "仅允许一次",
        "本次允许",
        "Allow once",
    ]
    if isConfirmationButtonLabel(title, prefixes: onceLabels, caseInsensitive: true)
        || isConfirmationButtonLabel(desc, prefixes: onceLabels, caseInsensitive: true) {
        return 1
    }
    if isAllowConfirmationButtonLabel(title) || isAllowConfirmationButtonLabel(desc) {
        return 2
    }
    return 0
}

func selectPreferredAllowButtonIndex(_ buttons: [(id: String, title: String, desc: String)]) -> Int? {
    var bestPriority = 0
    var bestIndices: [Int] = []
    for (idx, b) in buttons.enumerated() {
        let p = allowConfirmationButtonPriority(id: b.id, title: b.title, desc: b.desc)
        if p <= 0 { continue }
        if p > bestPriority {
            bestPriority = p
            bestIndices = [idx]
        } else if p == bestPriority {
            bestIndices.append(idx)
        }
    }
    // Require a unique winner within the highest matched priority tier to avoid guessing.
    guard bestPriority > 0, bestIndices.count == 1 else { return nil }
    return bestIndices[0]
}

// 依据: 2026-12-20 现场 AX dump 实测「需要网络访问权限的命令」确认卡标题为 AXHeading/AXGroup desc=运行命令;
// 未验证: 英文 UI 等价标题 "Run command" 尚未在英文界面实测。
func runCommandConfirmationTitle(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed == "运行命令" { return "运行命令" }
    if trimmed.caseInsensitiveCompare("Run command") == .orderedSame { return "Run command" }
    return nil
}

// 依据: 2026-12-20 现场 AX dump 实测「运行命令」确认卡命令区存在 AXStaticText val=命令;
// 未验证: 英文 UI 等价标签 "Command" 尚未在英文界面实测。
func isRunCommandSectionLabel(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == "命令" || trimmed.caseInsensitiveCompare("Command") == .orderedSame
}

struct RunCommandCardEvaluation {
    let matchedTitle: String
    let selectedButtonIndex: Int
}

func evaluateRunCommandCard(
    cardTitle: String,
    staticTexts: [String],
    buttons: [(id: String, title: String, desc: String, enabled: Bool)]
) -> RunCommandCardEvaluation? {
    guard let title = runCommandConfirmationTitle(cardTitle) else { return nil }
    guard staticTexts.contains(where: { isRunCommandSectionLabel($0) }) else { return nil }
    let enabledButtons = buttons.enumerated().filter { $0.element.enabled }
    // Partition Deny vs Allow strictly: a button matching Deny must never be treated as Allow,
    // and conflicting attributes (matching both Deny and Allow) fail closed.
    var denyCount = 0
    var allowIndexed: [(offset: Int, meta: (id: String, title: String, desc: String))] = []
    for entry in enabledButtons {
        let b = entry.element
        let isDeny = isDenyConfirmationButton(id: b.id, title: b.title, desc: b.desc)
        let allowPri = allowConfirmationButtonPriority(id: b.id, title: b.title, desc: b.desc)
        if isDeny && allowPri > 0 {
            return nil
        }
        if isDeny {
            denyCount += 1
        } else if allowPri > 0 {
            allowIndexed.append((offset: entry.offset, meta: (id: b.id, title: b.title, desc: b.desc)))
        }
    }
    guard denyCount == 1 else { return nil }
    guard let localIdx = selectPreferredAllowButtonIndex(allowIndexed.map { $0.meta }) else { return nil }
    return RunCommandCardEvaluation(
        matchedTitle: title,
        selectedButtonIndex: allowIndexed[localIdx].offset
    )
}

func allowRunCommandConfirmation(_ window: AXUIElement) -> String? {
    // 依据: 与 conv-status 会话正文 AX 扫描同深度；实测「运行命令」卡片位于 depth 10-11。
    let promptDepth = 18
    // 依据: 实测卡片内按钮与命令标签均在 depth 1，向下预留 depth 3 覆盖嵌套布局且不漏检同卡并列按钮。
    let cardChildScanDepth = 3
    let titleOf: (AXUIElement) -> String? = { el in
        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            if let matched = runCommandConfirmationTitle(axString(el, attr)) {
                return matched
            }
        }
        return nil
    }
    // Collect both AXHeading and AXGroup anchors in one pass so a stray heading never masks a valid group card,
    // while validMatches deduplicates by button element so a group and its child heading count as one card.
    var anchors: [AXUIElement] = []
    axFindAll(window, maxDepth: promptDepth, pred: { el in
        let role = axString(el, kAXRoleAttribute)
        return (role == "AXHeading" || role == "AXGroup") && titleOf(el) != nil
    }, out: &anchors)
    guard !anchors.isEmpty else { return nil }

    var validMatches: [(title: String, button: AXUIElement)] = []
    for anchor in anchors {
        guard let matchedTitle = titleOf(anchor) else { continue }
        let anchorRole = axString(anchor, kAXRoleAttribute)
        // Only inspect the card container itself (anchor for AXGroup, direct parent for AXHeading);
        // never walk up to higher ancestor groups that could join unrelated sibling sub-groups.
        guard let card = (anchorRole == "AXGroup") ? anchor : axParent(anchor),
              !CFEqual(card, window) else { continue }
        let role = axString(card, kAXRoleAttribute)
        let subrole = axString(card, kAXSubroleAttribute)
        if (role != "AXGroup" && role != "AXSheet") || subrole == "AXHostingView" { continue }
        var textEls: [AXUIElement] = []
        axFindAll(card, maxDepth: cardChildScanDepth, pred: { el in
            axString(el, kAXRoleAttribute) == "AXStaticText"
        }, out: &textEls)
        var staticTexts: [String] = []
        for t in textEls {
            for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                let s = axString(t, attr)
                if !s.isEmpty { staticTexts.append(s) }
            }
        }
        var btnEls: [AXUIElement] = []
        axFindAll(card, maxDepth: cardChildScanDepth, pred: { el in
            axString(el, kAXRoleAttribute) == "AXButton"
        }, out: &btnEls)
        let btnMeta = btnEls.map { el in
            (
                id: axString(el, kAXIdentifierAttribute),
                title: axString(el, kAXTitleAttribute),
                desc: axString(el, kAXDescriptionAttribute),
                enabled: axBool(el, kAXEnabledAttribute) == true
            )
        }
        if let eval = evaluateRunCommandCard(cardTitle: matchedTitle, staticTexts: staticTexts, buttons: btnMeta) {
            let targetBtn = btnEls[eval.selectedButtonIndex]
            if !validMatches.contains(where: { CFEqual($0.button, targetBtn) }) {
                validMatches.append((title: eval.matchedTitle, button: targetBtn))
            }
        }
    }
    guard validMatches.count == 1, let match = validMatches.first else { return nil }
    return axPress(match.button) == .success ? match.title : nil
}

struct ConfirmButtonMeta {
    let id: String
    let title: String
    let desc: String
    let enabled: Bool

    var auditLabel: String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedId.isEmpty { return trimmedId }
        let trimmedDesc = desc.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDesc.isEmpty { return trimmedDesc }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ConfirmationCardMatch {
    let cardTitle: String
    let selectedButtonIndex: Int
    let allowButtonLabel: String
    let denyButtonLabel: String
    let reason: String
    var allowAllOverride: Bool = false
}

enum ConfirmationCardEvaluation {
    case matched(ConfirmationCardMatch)
    case blocked(reason: String, cardTitle: String, denyButtonLabel: String)
    case noMatch
}

struct ConfirmationActionOutcome {
    let toolAllowed: String?
    let card: String?
    let button: String?
    let denyButton: String?
    let reason: String?
    var detail: String? = nil
    var allowAllOverride: Bool = false
}

// Normalize a string for security blacklist matching: NFKC compatibility folding (handles full-width
// Latin/punctuation) plus stripping zero-width/bidi/format characters so hidden separators cannot
// bypass credential directory or out-of-bounds command checks.
func normalizeSecurityText(_ raw: String) -> String {
    let zeroWidthAndBidi: Set<UInt32> = [
        0x00AD, // soft hyphen
        0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2060, // word joiner
        0x2066, 0x2067, 0x2068, 0x2069,
        0xFEFF, // BOM
    ]
    let folded = raw.precomposedStringWithCompatibilityMapping
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(folded.unicodeScalars.count)
    for sc in folded.unicodeScalars {
        if zeroWidthAndBidi.contains(sc.value) { continue }
        scalars.append(sc)
    }
    return String(scalars)
}

// Strip Unicode directional isolates/formatting characters (e.g. U+2068/U+2069 around dynamic folder names)
// and normalize quotes/whitespace for reliable cross-locale matching.
func normalizeConfirmText(_ raw: String) -> String {
    let bidiScalars: Set<UInt32> = [
        0x200E, 0x200F,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2066, 0x2067, 0x2068, 0x2069,
        // Also strip zero-width / soft-hyphen scalars before whitespace splitting so U+200B inside
        // sensitive keywords (e.g. "pass\u{200B}word") is never split into separate tokens.
        0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x00AD,
    ]
    let strippedScalars = raw.unicodeScalars.filter { !bidiScalars.contains($0.value) }
    let stripped = String(String.UnicodeScalarView(strippedScalars))
        .replacingOccurrences(of: "\u{2019}", with: "'")
        .replacingOccurrences(of: "\u{2018}", with: "'")
        .replacingOccurrences(of: "\u{201C}", with: "\"")
        .replacingOccurrences(of: "\u{201D}", with: "\"")
        .replacingOccurrences(of: "`", with: "'")
    return stripped
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}

func isButtonShortcutToken(_ rawTok: String) -> Bool {
    let shortcutSymbols: Set<Character> = [
        "\u{2318}", // ⌘
        "\u{2325}", // ⌥
        "\u{2303}", // ⌃
        "\u{21E7}", // ⇧
        "\u{21A9}", // ↩
        "\u{23CE}", // ⏎
        "\u{21B5}", // ↵
        "\u{2324}", // ⌤
        "\u{238B}", // ⎋
        "\u{232B}", // ⌫
        "\u{2326}", // ⌦
    ]
    let shortcutWords: Set<String> = [
        "esc", "escape", "return", "enter", "cmd+enter", "cmd+return",
    ]
    var inner = rawTok.lowercased()
    if (inner.hasPrefix("(") && inner.hasSuffix(")"))
        || (inner.hasPrefix("\u{FF08}") && inner.hasSuffix("\u{FF09}")) {
        if inner.count >= 3 {
            inner = String(inner.dropFirst().dropLast())
        }
    }
    if inner.isEmpty { return false }
    if inner.allSatisfy({ shortcutSymbols.contains($0) }) { return true }
    if shortcutWords.contains(inner) { return true }
    let parts = inner.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
    if parts.count >= 2 && parts.allSatisfy({ !$0.isEmpty }) {
        let prefixes = parts.dropLast()
        let lastPart = parts.last!
        let validMods = prefixes.allSatisfy { p in
            p.allSatisfy({ shortcutSymbols.contains($0) })
                || p == "cmd" || p == "ctrl" || p == "alt" || p == "opt" || p == "shift"
        }
        let validKey = lastPart.allSatisfy({ shortcutSymbols.contains($0) }) || shortcutWords.contains(lastPart)
        if validMods && validKey { return true }
    }
    var rest = inner[...]
    var strippedAny = false
    while let first = rest.first, shortcutSymbols.contains(first) {
        rest = rest.dropFirst()
        strippedAny = true
    }
    if strippedAny && !rest.isEmpty && shortcutWords.contains(String(rest)) {
        return true
    }
    return false
}

func stripButtonShortcutSuffix(_ raw: String) -> String {
    var text = normalizeConfirmText(raw)
    if text.isEmpty { return "" }
    // Strip VoiceOver comma-separated keyboard shortcut hints (e.g. "允许，键盘快捷键为 Command Return").
    for sep in ["，", ","] {
        if let idx = text.range(of: sep)?.lowerBound {
            let suffix = text[text.index(after: idx)...].lowercased()
            if suffix.contains("shortcut") || suffix.contains("快捷键") || suffix.contains("command") || suffix.contains("return") || suffix.contains("esc") {
                text = String(text[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
    }
    var tokens = text.split(separator: " ").map(String.init)
    while tokens.count >= 2, let last = tokens.last, isButtonShortcutToken(last) {
        tokens.removeLast()
    }
    return tokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
}

func isExcludedConfirmationButtonId(_ id: String) -> Bool {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return false }
    if trimmed.hasPrefix("sidebar.") { return true }
    let excluded: Set<String> = [
        "tab_stop_model_selector",
        "send_button",
        "stop_button",
        "mic_button",
        "more_button",
        "omnichatOverviewButton",
        "sidePanelToggle",
        "sidebar_header_search",
        "sidebar_toggle",
        "newNotebookButton",
    ]
    return excluded.contains(trimmed)
}

func isNegativeConfirmationButton(id: String, title: String, desc: String) -> Bool {
    if isExcludedConfirmationButtonId(id) { return false }
    let idNorm = normalizeConfirmText(id).lowercased()
    let negativeIds: Set<String> = [
        "tab_stop_拒绝",
        "tab_stop_deny",
        "tab_stop_cancel",
        "tab_stop_取消",
        "tab_stop_不允许",
        "tab_stop_don't allow",
        "tab_stop_do not allow",
        "tab_stop_reject",
        "tab_stop_decline",
        "tab_stop_以后再说",
        "tab_stop_not now",
        "tab_stop_skip",
        "tab_stop_跳过",
        "cancelbutton",
    ]
    if negativeIds.contains(idNorm) { return true }
    let negativeLabels: Set<String> = [
        "拒绝", "取消", "不允许", "以后再说", "暂不", "跳过", "暂不允许", "拒绝访问",
        "deny", "cancel", "reject", "don't allow", "do not allow", "decline", "not now", "skip", "dismiss",
    ]
    for raw in [title, desc] {
        let stripped = stripButtonShortcutSuffix(raw).lowercased()
        if !stripped.isEmpty && negativeLabels.contains(stripped) {
            return true
        }
    }
    return false
}

// Generic confirmation positive button priority:
// 3 = persistent allow (在此对话中允许 / 始终允许 / Allow in this conversation / Always allow)
// 2 = regular allow / confirm / continue / proceed (允许 / 确认 / 继续 / Allow / Confirm / Continue / Proceed)
// 1 = allow once (允许一次 / Allow once)
// 0 = not a positive confirmation button
func genericAllowButtonPriority(id: String, title: String, desc: String) -> Int {
    if isExcludedConfirmationButtonId(id) { return 0 }
    let idNorm = normalizeConfirmText(id).lowercased()
    let persistentIds: Set<String> = [
        "tab_stop_在此对话中允许",
        "tab_stop_始终允许",
        "tab_stop_总是允许",
        "tab_stop_一直允许",
        "tab_stop_always allow",
        "tab_stop_allow always",
        "tab_stop_allow in this conversation",
        "tab_stop_allow for this conversation",
        "tab_stop_allow in this chat",
        "tab_stop_allow for this chat",
    ]
    let onceIds: Set<String> = [
        "tab_stop_允许一次",
        "tab_stop_仅允许一次",
        "tab_stop_本次允许",
        "tab_stop_仅这一次",
        "tab_stop_allow once",
    ]
    let regularIds: Set<String> = [
        "tab_stop_允许",
        "tab_stop_allow",
        "tab_stop_确认",
        "tab_stop_confirm",
        "tab_stop_继续",
        "tab_stop_continue",
        "tab_stop_proceed",
        "tab_stop_继续执行",
        "tab_stop_放行",
    ]
    if persistentIds.contains(idNorm) { return 3 }
    if onceIds.contains(idNorm) { return 1 }
    if regularIds.contains(idNorm) { return 2 }

    let persistentLabels: Set<String> = [
        "在此对话中允许", "始终允许", "总是允许", "一直允许",
        "allow in this conversation", "allow for this conversation",
        "allow in this chat", "allow for this chat",
        "always allow", "allow always",
    ]
    let onceLabels: Set<String> = [
        "允许一次", "仅允许一次", "本次允许", "仅这一次", "allow once",
    ]
    let regularLabels: Set<String> = [
        "允许", "确认", "继续", "继续执行", "放行",
        "allow", "confirm", "continue", "proceed",
    ]
    let strippedLabels = [title, desc].map { stripButtonShortcutSuffix($0).lowercased() }.filter { !$0.isEmpty }
    if strippedLabels.contains(where: { persistentLabels.contains($0) }) { return 3 }
    if strippedLabels.contains(where: { onceLabels.contains($0) }) { return 1 }
    if strippedLabels.contains(where: { regularLabels.contains($0) }) { return 2 }
    return 0
}

func selectPreferredGenericAllowButtonIndex(_ buttons: [ConfirmButtonMeta]) -> Int? {
    var bestPriority = 0
    var bestIndices: [Int] = []
    for (idx, b) in buttons.enumerated() {
        let p = genericAllowButtonPriority(id: b.id, title: b.title, desc: b.desc)
        if p <= 0 { continue }
        if p > bestPriority {
            bestPriority = p
            bestIndices = [idx]
        } else if p == bestPriority {
            bestIndices.append(idx)
        }
    }
    guard bestPriority > 0, bestIndices.count == 1 else { return nil }
    return bestIndices[0]
}

func stripFolderAccessDynamicNames(_ text: String) -> String {
    let patterns = [
        #"^allow access to\s+.+\?$"#,
        #"^allow gemini to see and control\s+.+\s+to complete your task\?(?:\s*learn more)?$"#,
        #"^要授予对.+的访问权限吗[?？]$"#,
        #"^要允许\s*gemini\s*为完成任务而查看和控制.+吗[?？](?:\s*了解详情)?$"#,
    ]
    let trimmed = normalizeConfirmText(text)
    for pat in patterns {
        if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
           regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil {
            return ""
        }
    }
    return trimmed
}

func containsWordBoundedToken(_ text: String, token: String) -> Bool {
    let escaped = NSRegularExpression.escapedPattern(for: token)
    let pat = #"(?<![a-z0-9_])"# + escaped + #"(?![a-z0-9_])"#
    guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { return false }
    return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
}

func looksLikeSafetyWarningProse(_ text: String) -> Bool {
    let lower = normalizeSecurityText(normalizeConfirmText(text)).lowercased()
    if lower.isEmpty { return false }
    let prosePrefixes = [
        "sign in", "log in", "login", "warning", "caution", "this will", "are you sure",
        "open system settings", "grant ", "allow ", "your account", "certificate", "untrusted",
        "invalid certificate", "untrusted certificate", "certificate error",
        "certificate expired", "certificate has expired", "certificate warning",
        "certificate verification failed",
        "payment", "billing", "subscription", "subscribe", "purchase", "upgrade plan",
        "permanently delete", "delete ", "password", "two-factor", "2fa", "mfa",
        "请登录", "警告", "注意", "此操作将", "确定要", "打开系统设置", "证书", "不受信任",
        "证书不受信任", "证书无效", "证书错误", "证书已过期", "证书校验失败",
        "付款", "支付", "账单", "订阅", "购买", "升级方案", "永久删除", "密码",
    ]
    return prosePrefixes.contains(where: { lower.hasPrefix($0) })
}

// Safety exclusion blacklist: dialogs matching auth/login, OS privacy/TCC, billing/purchase,
// destructive delete/reset, or security warning / error retry MUST NEVER be auto-clicked.
func confirmationSafetyBlockReason(
    cardTitle: String,
    staticTexts: [String],
    buttons: [ConfirmButtonMeta],
    isRunCommandCard: Bool = false,
    isFolderAccessCard: Bool = false
) -> String? {
    let buttonLabels = buttons.flatMap { [$0.title, $0.desc] }
        .map { stripButtonShortcutSuffix($0).lowercased() }
        .filter { !$0.isEmpty }
    let rawCombined = ([normalizeConfirmText(cardTitle)] + staticTexts.map { normalizeConfirmText($0) } + buttonLabels)
        .map { normalizeSecurityText($0).lowercased() }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")

    // Fail-closed credential directory / file blacklist checked on UNSTRIPPED, NFKC-normalized
    // card text so folder-access name stripping, full-width chars, or zero-width chars cannot hide secrets.
    let credentialDirKeywords = [
        ".ssh", ".config/gh", "gh-cli", ".kube", ".aws",
        ".gnupg", ".netrc",
    ]
    if credentialDirKeywords.contains(where: { rawCombined.contains($0) }) {
        return "blocked:auth"
    }

    // Fail-closed out-of-bounds command check on UNSTRIPPED, NFKC-normalized text across all card
    // types (including legacy single-button cards and Run command cards lacking a Command label).
    // Normalize whitespace for regex matching so flags like `git -C /repo push` are still blocked.
    // Linear-time shell-aware detector for `git ... push` (respects single/double/embedded quotes,
    // subshells/parens/backticks, full `/path/to/git`, nested `sh -c '...'` scripts, and fail-closed
    // handling of unclosed apostrophes such as "Gemini's ..."), with zero regex backtracking.
    func containsGitPushCommand(_ text: String, depth: Int = 0) -> Bool {
        func isGitExecutable(_ tok: String) -> Bool {
            let lower = tok.lowercased()
            return lower == "git" || lower.hasSuffix("/git")
        }
        func isPushSubcommand(_ tok: String) -> Bool {
            let lower = tok.lowercased()
            if lower == "push" { return true }
            if lower.hasPrefix("push") {
                let rest = lower.dropFirst(4)
                // Only match trailing punctuation (e.g. `git push.`, `git push,`), never filenames like `push.txt` or `push.log`.
                if !rest.isEmpty && rest.allSatisfy({ !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
                    return true
                }
            }
            return false
        }
        func segmentHasGitPush(_ seg: [String]) -> Bool {
            var seenGit = false
            for tok in seg {
                if seenGit && isPushSubcommand(tok) {
                    return true
                }
                if isGitExecutable(tok) {
                    seenGit = true
                }
            }
            return false
        }
        func scan(_ input: String, respectQuotes: Bool) -> (matched: Bool, unclosedQuote: Bool, quotedPayloads: [String]) {
            var tokens: [String] = []
            var current = ""
            var inSingle = false
            var inDouble = false
            var escaped = false
            var quoteBuf = ""
            var payloads: [String] = []
            var prevNonEscaped: Character? = nil

            for ch in input {
                if escaped {
                    escaped = false
                    if !(inSingle || inDouble) && (ch == "\n" || ch == "\r") {
                        // POSIX line continuation (`\<newline>`) joins adjacent characters (e.g. `git pu\<nl>sh`).
                        continue
                    }
                    if !(inSingle || inDouble) && ch.isWhitespace {
                        // Normalized line continuation (`\ `) outside quotes splits tokens.
                        if !current.isEmpty {
                            tokens.append(current)
                            current = ""
                        }
                        prevNonEscaped = ch
                        continue
                    }
                    current.append(ch)
                    if inSingle || inDouble { quoteBuf.append(ch) }
                    prevNonEscaped = ch
                    continue
                }
                if respectQuotes && !inSingle && ch == "\\" {
                    escaped = true
                    continue
                }
                if respectQuotes && !inDouble && ch == "'" {
                    if inSingle {
                        if quoteBuf.contains(where: { $0.isWhitespace }) { payloads.append(quoteBuf) }
                        quoteBuf = ""
                    }
                    inSingle.toggle()
                    prevNonEscaped = ch
                    continue
                }
                if respectQuotes && !inSingle && ch == "\"" {
                    if inDouble {
                        if quoteBuf.contains(where: { $0.isWhitespace }) { payloads.append(quoteBuf) }
                        quoteBuf = ""
                    }
                    inDouble.toggle()
                    prevNonEscaped = ch
                    continue
                }
                if inSingle || inDouble {
                    current.append(ch)
                    quoteBuf.append(ch)
                    prevNonEscaped = ch
                    continue
                }
                if ch == "&" && (prevNonEscaped == ">" || prevNonEscaped == "<") {
                    // File-descriptor redirection (`2>&1`, `<&0`) stays inside the same command segment.
                    if !current.isEmpty {
                        tokens.append(current)
                        current = ""
                    }
                    prevNonEscaped = ch
                    continue
                }
                if ch == ";" || ch == "|" || ch == "&" || ch == "\n" || ch == "\r" {
                    if !current.isEmpty {
                        tokens.append(current)
                        current = ""
                    }
                    if segmentHasGitPush(tokens) { return (true, false, payloads) }
                    tokens.removeAll(keepingCapacity: true)
                    prevNonEscaped = ch
                    continue
                }
                if ch.isWhitespace || ch == "(" || ch == ")" || ch == "`" || ch == "$" || ch == "<" || ch == ">"
                    || (!respectQuotes && (ch == "'" || ch == "\"")) {
                    if !current.isEmpty {
                        tokens.append(current)
                        current = ""
                    }
                    prevNonEscaped = ch
                    continue
                }
                current.append(ch)
                prevNonEscaped = ch
            }
            if !current.isEmpty {
                tokens.append(current)
            }
            return (segmentHasGitPush(tokens), inSingle || inDouble, payloads)
        }

        let primary = scan(text, respectQuotes: true)
        if primary.matched { return true }
        // Handle POSIX intra-token line continuation (`git pu\<nl>sh`) after upstream whitespace normalization turns `\<nl>` into `\ `.
        if text.contains("\\ ") && scan(text.replacingOccurrences(of: "\\ ", with: ""), respectQuotes: true).matched {
            return true
        }
        if depth < 2 {
            for payload in primary.quotedPayloads {
                if containsGitPushCommand(payload, depth: depth + 1) {
                    return true
                }
            }
        }
        // Fail-closed: if prose/comments contain an unmatched apostrophe (e.g. "Gemini's" or "don't"),
        // re-scan treating quotes as whitespace so a trailing `git push` can never be masked.
        if primary.unclosedQuote && scan(text, respectQuotes: false).matched {
            return true
        }
        return false
    }

    if containsGitPushCommand(rawCombined)
        || staticTexts.contains(where: { containsGitPushCommand(normalizeSecurityText($0)) }) {
        return "blocked:unsafe_or_error"
    }

    let effectiveTitle = isFolderAccessCard ? stripFolderAccessDynamicNames(cardTitle) : normalizeConfirmText(cardTitle)
    let titleLower = normalizeSecurityText(effectiveTitle).lowercased()
    var bodyTexts: [String] = []
    if isRunCommandCard {
        // For run-command cards, skip only the single command snippet immediately following
        // the "命令"/"Command" section label (and never skip prose safety warnings).
        var skipNextCommandSnippet = false
        for t in staticTexts {
            if isRunCommandSectionLabel(t) {
                skipNextCommandSnippet = true
                continue
            }
            if skipNextCommandSnippet {
                skipNextCommandSnippet = false
                if !looksLikeSafetyWarningProse(t) {
                    continue
                }
            }
            bodyTexts.append(normalizeSecurityText(normalizeConfirmText(t)).lowercased())
        }
    } else if isFolderAccessCard {
        bodyTexts = staticTexts.map { normalizeSecurityText(stripFolderAccessDynamicNames($0)).lowercased() }.filter { !$0.isEmpty }
    } else {
        bodyTexts = staticTexts.map { normalizeSecurityText(normalizeConfirmText($0)).lowercased() }
    }
    let normalizedButtonLabels = buttonLabels.map { normalizeSecurityText($0).lowercased() }
    let combined = ([titleLower] + bodyTexts + normalizedButtonLabels).filter { !$0.isEmpty }.joined(separator: "\n")

    let authKeywords = [
        "sign in", "log in", "login", "sign out", "log out", "password", "passkey",
        "oauth", "two-factor", "2fa", "mfa", "verification code", "one-time code", "google sign-in",
        "登录", "账号登录", "退出登录", "密码", "通行密钥", "两步验证", "双重认证", "验证码",
    ]
    if authKeywords.contains(where: { combined.contains($0) }) {
        return "blocked:auth"
    }

    let systemPrivacyKeywords = [
        "system settings", "privacy & security", "full disk access", "screen recording",
        "background items", "accessibility (required)", "camera", "microphone", "media devices",
        "bluetooth", "keychain",
        "系统设置", "隐私与安全性", "完全磁盘访问", "屏幕录制", "后台项目", "辅助功能",
        "相机", "麦克风", "媒体设备", "通讯录", "联系人",
        "相册", "照片", "日历", "提醒事项", "定位", "蓝牙", "钥匙串",
    ]
    let systemPrivacyWordTokens = ["tcc", "accessibility", "contacts", "photos", "calendar", "reminders", "location"]
    if systemPrivacyKeywords.contains(where: { combined.contains($0) })
        || systemPrivacyWordTokens.contains(where: { containsWordBoundedToken(combined, token: $0) }) {
        return "blocked:system_privacy"
    }

    let billingKeywords = [
        "payment", "billing", "subscribe", "subscription", "purchase", "buy something",
        "buying products", "transfer funds", "transferring funds", "credit card", "checkout",
        "upgrade plan", "付款", "支付", "账单", "订阅", "购买", "转账", "信用卡", "结账", "升级方案",
    ]
    if billingKeywords.contains(where: { combined.contains($0) }) {
        return "blocked:billing"
    }

    let destructivePhrases = [
        "permanently delete", "delete this", "delete chat", "delete skill", "delete space",
        "delete account", "remove permission", "clear browsing data", "move to trash",
        "cannot be undone", "can't be undone", "erase", "uninstall",
        "永久删除", "要删除", "确定要删除", "删除此", "移除权限", "要移除",
        "清除浏览数据", "移至废纸篓", "无法撤销", "不可撤销", "抹掉", "卸载",
    ]
    let destructiveButtonLabels: Set<String> = [
        "delete", "erase", "uninstall", "clear", "reset", "remove",
        "删除", "抹掉", "卸载", "清除", "重置", "移除",
    ]
    let destructiveTitleWords = ["delete", "reset", "remove", "删除", "重置", "移除"]
    if destructivePhrases.contains(where: { combined.contains($0) })
        || buttonLabels.contains(where: { destructiveButtonLabels.contains($0) })
        || destructiveTitleWords.contains(where: { titleLower.contains($0) }) {
        return "blocked:destructive"
    }

    let unsafeOrErrorKeywords = [
        "proceed anyway", "(unsafe)", "untrusted", "try again", "retry",
        "invalid certificate", "untrusted certificate", "certificate error",
        "certificate expired", "certificate has expired", "certificate is expired",
        "certificate is invalid", "certificate is untrusted", "certificate is not trusted",
        "certificate warning", "certificate verification failed",
        "couldn't connect", "couldn't load",
        "不安全", "不受信任", "重试", "无法关联", "无法连接",
        "证书不受信任", "证书无效", "证书错误", "证书已过期", "证书校验失败",
    ]
    if unsafeOrErrorKeywords.contains(where: { combined.contains($0) }) {
        return "blocked:unsafe_or_error"
    }

    return nil
}

func classifyConfirmationCard(cardTitle: String, staticTexts: [String]) -> String? {
    let titleNorm = normalizeConfirmText(cardTitle)
    let titleLower = titleNorm.lowercased()
    let allLower = ([titleNorm] + staticTexts.map { normalizeConfirmText($0) })
        .joined(separator: "\n")
        .lowercased()

    if runCommandConfirmationTitle(titleNorm) != nil
        && (staticTexts.contains(where: { isRunCommandSectionLabel($0) })
            || allLower.contains("network access")
            || allLower.contains("网络访问权限")) {
        return "run_command"
    }
    if allLower.contains("remote computer") || allLower.contains("远程计算机") || allLower.contains("/working_dir/") {
        return "remote_sandbox"
    }
    if titleLower.contains("search your folders")
        || titleLower.contains("search folders")
        || titleLower.contains("搜索文件夹")
        || allLower.contains("search file and folder names")
        || allLower.contains("搜索文件和文件夹名称") {
        return "folder_search"
    }
    let hasWorkspaceFolderBody = allLower.contains("see and control")
        || allLower.contains("查看和控制")
        || allLower.contains("macos_workspace_folders")
    let titleHasOsPrivacyResource = [
        "camera", "microphone", "photos", "calendar", "reminders", "location", "bluetooth",
        "keychain", "full disk access", "screen recording", "background items", "system settings",
        "通讯录", "联系人", "相机", "麦克风", "照片", "日历", "提醒事项", "定位", "蓝牙", "钥匙串",
        "系统设置", "完全磁盘访问", "屏幕录制", "辅助功能",
    ].contains(where: { titleLower.contains($0) })
        || ["tcc", "accessibility", "contacts"].contains(where: { containsWordBoundedToken(titleLower, token: $0) })
    if hasWorkspaceFolderBody
        || ((titleLower.hasPrefix("allow access to ") || titleLower.contains("要授予对")) && !titleHasOsPrivacyResource) {
        return "folder_access"
    }
    if allLower.contains("mcp")
        || titleLower.hasPrefix("start local mcp server")
        || titleLower.hasPrefix("要启动本地 mcp 服务器")
        || titleLower.hasPrefix("let gemini connect to ")
        || titleLower.hasPrefix("允许 gemini 连接到") {
        return "mcp_consent"
    }
    if toolConfirmationName(titleNorm) != nil {
        return "tool_confirmation"
    }
    if titleLower.hasPrefix("allow gemini to use ")
        || titleLower.hasPrefix("let gemini use ")
        || titleLower.hasPrefix("let gemini work with ")
        || titleLower.hasPrefix("要允许 gemini 使用")
        || allLower.contains("computer control")
        || allLower.contains("电脑控制") {
        return "tool_auth"
    }
    if allLower.contains("let gemini take this action to complete your task")
        || allLower.contains("要让 gemini 执行此操作来完成任务")
        || allLower.contains("review actions and info you may consider sensitive")
        || allLower.contains("查看你可能认为敏感的操作和信息") {
        return "guardian_action"
    }
    return nil
}

func evaluateConfirmationCard(
    cardTitle: String,
    staticTexts: [String],
    buttons: [ConfirmButtonMeta],
    hasWaitingContext: Bool = false,
    allowAllCards: Bool = false
) -> ConfirmationCardEvaluation {
    let titleNorm = normalizeConfirmText(cardTitle)
    let nonEmptyTexts = staticTexts.map { normalizeConfirmText($0) }.filter { !$0.isEmpty }
    let displayTitle = !titleNorm.isEmpty ? titleNorm : (nonEmptyTexts.first ?? "")
    let totalTextLen = titleNorm.count + nonEmptyTexts.reduce(0) { $0 + $1.count }
    // Reject empty containers or huge chat transcript containers.
    guard !displayTitle.isEmpty, totalTextLen <= 2000 else { return .noMatch }

    let enabledButtons = buttons.enumerated().filter { $0.element.enabled && !isExcludedConfirmationButtonId($0.element.id) }
    var negativeEntries: [(offset: Int, meta: ConfirmButtonMeta)] = []
    var positiveEntries: [(offset: Int, meta: ConfirmButtonMeta)] = []

    for entry in enabledButtons {
        let b = entry.element
        let isNeg = isNegativeConfirmationButton(id: b.id, title: b.title, desc: b.desc)
        let posPri = genericAllowButtonPriority(id: b.id, title: b.title, desc: b.desc)
        if isNeg && posPri > 0 {
            return .noMatch
        }
        if isNeg {
            negativeEntries.append((offset: entry.offset, meta: b))
        } else if posPri > 0 {
            positiveEntries.append((offset: entry.offset, meta: b))
        }
    }

    // Require exactly one enabled negative button paired with a unique highest-priority positive button.
    guard negativeEntries.count == 1 else { return .noMatch }
    let denyMeta = negativeEntries[0].meta
    let denyLabel = denyMeta.auditLabel

    let semanticCategory = classifyConfirmationCard(cardTitle: titleNorm, staticTexts: nonEmptyTexts)
    let isRunCmd = (semanticCategory == "run_command")
    let isFolderAccess = (semanticCategory == "folder_access")

    let blockReason = confirmationSafetyBlockReason(
        cardTitle: titleNorm,
        staticTexts: nonEmptyTexts,
        buttons: buttons,
        isRunCommandCard: isRunCmd,
        isFolderAccessCard: isFolderAccess
    )
    if let blockReason = blockReason, !allowAllCards {
        return .blocked(reason: blockReason, cardTitle: displayTitle, denyButtonLabel: denyLabel)
    }

    guard let localPosIdx = selectPreferredGenericAllowButtonIndex(positiveEntries.map { $0.meta }) else {
        if let blockReason = blockReason {
            return .blocked(reason: blockReason, cardTitle: displayTitle, denyButtonLabel: denyLabel)
        }
        return .noMatch
    }
    let chosenEntry = positiveEntries[localPosIdx]

    let pairHasTabStop = normalizeConfirmText(denyMeta.id).lowercased().hasPrefix("tab_stop_")
        || normalizeConfirmText(chosenEntry.meta.id).lowercased().hasPrefix("tab_stop_")
    let allLower = ([titleNorm] + nonEmptyTexts).joined(separator: "\n").lowercased()
    let hasPermissionCue = allLower.contains("allow") || allLower.contains("permission")
        || allLower.contains("access") || allLower.contains("confirm")
        || allLower.contains("允许") || allLower.contains("权限")
        || allLower.contains("授权") || allLower.contains("确认")
        || titleNorm.hasSuffix("?") || titleNorm.hasSuffix("？")

    let structuralReason: String
    if let cat = semanticCategory {
        structuralReason = cat
    } else if pairHasTabStop || (hasWaitingContext && hasPermissionCue) {
        // Generic paired confirmation fallback requires either the matched button pair itself
        // to carry a Gemini tab_stop_* identifier, or an active waiting-for-input context plus
        // a permission/confirmation cue in the card text.
        structuralReason = "generic_paired_card"
    } else {
        return .noMatch
    }

    let reason = blockReason ?? structuralReason
    let overridden = (blockReason != nil && allowAllCards)
    return .matched(ConfirmationCardMatch(
        cardTitle: displayTitle,
        selectedButtonIndex: chosenEntry.offset,
        allowButtonLabel: chosenEntry.meta.auditLabel,
        denyButtonLabel: denyLabel,
        reason: reason,
        allowAllOverride: overridden
    ))
}

func isNeedsInputButtonElement(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
    for attr in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
        let text = normalizeConfirmText(axString(el, attr))
        if text.isEmpty { continue }
        let lower = text.lowercased()
        if lower == "needs input"
            || lower.hasPrefix("needs input:")
            || text == "需要输入内容"
            || text == "需要回应"
            || text.hasPrefix("需要回应：") {
            return true
        }
    }
    return false
}

func isWaitingForInputStaticText(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXStaticText" else { return false }
    for attr in [kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute] {
        let text = normalizeConfirmText(axString(el, attr))
        if text.isEmpty { continue }
        let lower = text.lowercased()
        if lower == "waiting for input" || text == "正在等待输入" || text == "等待输入" {
            return true
        }
    }
    return false
}

func hasEnabledNegativeButton(_ root: AXUIElement, maxDepth: Int) -> Bool {
    var found = false
    func walk(_ el: AXUIElement, depth: Int) {
        if found || depth > maxDepth { return }
        let role = axString(el, kAXRoleAttribute)
        if role == "AXOutline" { return }
        if role == "AXButton" && axBool(el, kAXEnabledAttribute) == true
            && isNegativeConfirmationButton(
                id: axString(el, kAXIdentifierAttribute),
                title: axString(el, kAXTitleAttribute),
                desc: axString(el, kAXDescriptionAttribute)
            ) {
            found = true
            return
        }
        for c in axChildren(el) {
            walk(c, depth: depth + 1)
            if found { return }
        }
    }
    walk(root, depth: 0)
    return found
}

func hasInlineWaitingForInput(_ root: AXUIElement, maxDepth: Int = 18) -> Bool {
    var found = false
    func walk(_ el: AXUIElement, depth: Int) {
        if found || depth > maxDepth { return }
        let role = axString(el, kAXRoleAttribute)
        if role == "AXOutline" { return }
        if isNeedsInputButtonElement(el) {
            found = true
            return
        }
        if isWaitingForInputStaticText(el) {
            // Require an enabled negative confirmation button inside the same local card/hosting
            // container (1-2 levels up, stopping at scroll/window boundaries) so quoted prose
            // "Waiting for input" cannot pair with an unrelated Cancel button elsewhere in the window.
            var cur = axParent(el)
            for _ in 0..<2 {
                guard let container = cur else { break }
                let cRole = axString(container, kAXRoleAttribute)
                if cRole == "AXWindow" || cRole == "AXScrollArea" || cRole == "AXOutline" || cRole == "AXSplitGroup" {
                    break
                }
                if hasEnabledNegativeButton(container, maxDepth: 4) {
                    found = true
                    return
                }
                cur = axParent(container)
            }
        }
        for c in axChildren(el) {
            walk(c, depth: depth + 1)
            if found { return }
        }
    }
    walk(root, depth: 0)
    return found
}

func cardHasLocalWaitingContext(_ card: AXUIElement) -> Bool {
    func hasIndicator(_ root: AXUIElement, maxDepth: Int) -> Bool {
        var found = false
        func walk(_ el: AXUIElement, depth: Int) {
            if found || depth > maxDepth { return }
            let role = axString(el, kAXRoleAttribute)
            if role == "AXOutline" { return }
            if isNeedsInputButtonElement(el) || isWaitingForInputStaticText(el) {
                found = true
                return
            }
            for c in axChildren(el) {
                walk(c, depth: depth + 1)
                if found { return }
            }
        }
        walk(root, depth: 0)
        return found
    }
    if hasIndicator(card, maxDepth: 4) { return true }
    // Check immediate parent container (e.g. AXHostingView holding sibling Needs input / Waiting for input).
    if let parent = axParent(card) {
        let pRole = axString(parent, kAXRoleAttribute)
        if pRole != "AXWindow" && pRole != "AXScrollArea" && pRole != "AXOutline" && pRole != "AXSplitGroup" {
            for sibling in axChildren(parent) {
                if CFEqual(sibling, card) { continue }
                if isNeedsInputButtonElement(sibling) || isWaitingForInputStaticText(sibling) {
                    return true
                }
            }
        }
    }
    return false
}

func confirmationScanRoots(_ window: AXUIElement) -> [AXUIElement] {
    var scanRoots: [AXUIElement] = []
    if let contentRoot = findContentContainer(window) {
        scanRoots.append(contentRoot)
    } else {
        scanRoots.append(window)
    }
    for child in axChildren(window) {
        if axString(child, kAXRoleAttribute) == "AXSheet" {
            if !scanRoots.contains(where: { CFEqual($0, child) }) {
                scanRoots.append(child)
            }
        }
    }
    return scanRoots
}

func allowGenericConfirmationCard(
    _ window: AXUIElement,
    dryRun: Bool = false,
    convId: String = "",
    blockedFingerprints: Set<String> = [],
    allowAllCards: Bool = false
) -> ConfirmationActionOutcome? {
    // 依据: 与 conv-status 正文扫描同深度，覆盖正文与窗口级 AXSheet，同时跳过侧边栏 AXOutline。
    let scanDepth = 18
    let cardParentLimit = 3
    let cardChildScanDepth = 4

    let scanRoots = confirmationScanRoots(window)

    var negButtons: [AXUIElement] = []
    for root in scanRoots {
        axFindAllSkippingOutline(root, maxDepth: scanDepth, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton",
                  axBool(el, kAXEnabledAttribute) == true else { return false }
            return isNegativeConfirmationButton(
                id: axString(el, kAXIdentifierAttribute),
                title: axString(el, kAXTitleAttribute),
                desc: axString(el, kAXDescriptionAttribute)
            )
        }, out: &negButtons)
    }
    guard !negButtons.isEmpty else { return nil }

    // Walk up from each negative button to the tightest card container (AXGroup/AXSheet)
    // that holds BOTH an enabled positive confirmation button AND card text (heading or static text),
    // continuing past a button-only bar group while the container still has exactly 1 negative button.
    var candidateCards: [AXUIElement] = []
    for negBtn in negButtons {
        var cur = axParent(negBtn)
        var bestContainer: AXUIElement? = nil
        for _ in 0..<cardParentLimit {
            guard let container = cur, !CFEqual(container, window) else { break }
            let role = axString(container, kAXRoleAttribute)
            let subrole = axString(container, kAXSubroleAttribute)
            if role == "AXWindow" || role == "AXScrollArea" || role == "AXOutline" || role == "AXSplitGroup" || subrole == "AXHostingView" {
                break
            }
            if role == "AXGroup" || role == "AXSheet" {
                var btns: [AXUIElement] = []
                axFindAllSkippingOutline(container, maxDepth: cardChildScanDepth, pred: { el in
                    axString(el, kAXRoleAttribute) == "AXButton" && axBool(el, kAXEnabledAttribute) == true
                }, out: &btns)
                let negCount = btns.filter { el in
                    isNegativeConfirmationButton(
                        id: axString(el, kAXIdentifierAttribute),
                        title: axString(el, kAXTitleAttribute),
                        desc: axString(el, kAXDescriptionAttribute)
                    )
                }.count
                if negCount > 1 { break }
                let hasPos = btns.contains { el in
                    genericAllowButtonPriority(
                        id: axString(el, kAXIdentifierAttribute),
                        title: axString(el, kAXTitleAttribute),
                        desc: axString(el, kAXDescriptionAttribute)
                    ) > 0
                }
                if hasPos {
                    var textNodes: [AXUIElement] = []
                    axFindAllSkippingOutline(container, maxDepth: cardChildScanDepth, pred: { el in
                        let r = axString(el, kAXRoleAttribute)
                        return r == "AXHeading" || r == "AXStaticText"
                    }, out: &textNodes)
                    let hasCardText = !textNodes.isEmpty
                        || !normalizeConfirmText(axString(container, kAXDescriptionAttribute)).isEmpty
                        || !normalizeConfirmText(axString(container, kAXTitleAttribute)).isEmpty
                    if hasCardText {
                        // Continue walking up to cardParentLimit (within structural boundaries and
                        // single-negative-button scope) so an inner action bar with a small hint
                        // AXStaticText never truncates outer sibling headings or safety warnings.
                        bestContainer = container
                    }
                }
            }
            cur = axParent(container)
        }
        if let chosen = bestContainer, !candidateCards.contains(where: { CFEqual($0, chosen) }) {
            candidateCards.append(chosen)
        }
    }
    guard !candidateCards.isEmpty else { return nil }

    var validMatches: [(match: ConfirmationCardMatch, button: AXUIElement, detail: String)] = []
    var blockedOutcome: ConfirmationActionOutcome? = nil

    for card in candidateCards {
        var headingEls: [AXUIElement] = []
        axFindAllSkippingOutline(card, maxDepth: cardChildScanDepth, pred: { el in
            axString(el, kAXRoleAttribute) == "AXHeading"
        }, out: &headingEls)
        var cardTitle = ""
        var extraTexts: [String] = []
        var seenTexts: Set<String> = []
        func appendUnique(_ raw: String, asTitleIfEmpty: Bool = false) {
            let s = normalizeConfirmText(raw)
            guard !s.isEmpty else { return }
            if asTitleIfEmpty && cardTitle.isEmpty {
                cardTitle = s
                seenTexts.insert(s)
            } else if !seenTexts.contains(s) {
                seenTexts.insert(s)
                extraTexts.append(s)
            }
        }
        for h in headingEls {
            for attr in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
                appendUnique(axString(h, attr), asTitleIfEmpty: true)
            }
        }
        for attr in [kAXDescriptionAttribute, kAXTitleAttribute] {
            appendUnique(axString(card, attr), asTitleIfEmpty: true)
        }

        var textEls: [AXUIElement] = []
        axFindAllSkippingOutline(card, maxDepth: cardChildScanDepth, pred: { el in
            axString(el, kAXRoleAttribute) == "AXStaticText"
        }, out: &textEls)
        for t in textEls {
            let primaryVal = normalizeConfirmText(axString(t, kAXValueAttribute))
            if isRunCommandSectionLabel(primaryVal) {
                appendUnique(primaryVal, asTitleIfEmpty: false)
                continue
            }
            for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                appendUnique(axString(t, attr), asTitleIfEmpty: false)
            }
        }

        var btnEls: [AXUIElement] = []
        axFindAllSkippingOutline(card, maxDepth: cardChildScanDepth, pred: { el in
            axString(el, kAXRoleAttribute) == "AXButton"
        }, out: &btnEls)
        let btnMeta = btnEls.map { el in
            ConfirmButtonMeta(
                id: axString(el, kAXIdentifierAttribute),
                title: axString(el, kAXTitleAttribute),
                desc: axString(el, kAXDescriptionAttribute),
                enabled: axBool(el, kAXEnabledAttribute) == true
            )
        }

        let localWaitingCtx = cardHasLocalWaitingContext(card)
        switch evaluateConfirmationCard(
            cardTitle: cardTitle,
            staticTexts: extraTexts,
            buttons: btnMeta,
            hasWaitingContext: localWaitingCtx,
            allowAllCards: allowAllCards
        ) {
        case .matched(let m):
            let targetBtn = btnEls[m.selectedButtonIndex]
            let detailSummary = extraTexts.joined(separator: " | ")
            if !validMatches.contains(where: { CFEqual($0.button, targetBtn) }) {
                validMatches.append((match: m, button: targetBtn, detail: detailSummary))
            }
        case .blocked(let reason, let title, let denyLabel):
            if blockedOutcome == nil {
                blockedOutcome = ConfirmationActionOutcome(
                    toolAllowed: nil,
                    card: title.isEmpty ? nil : title,
                    button: nil,
                    denyButton: denyLabel.isEmpty ? nil : denyLabel,
                    reason: reason
                )
            }
        case .noMatch:
            break
        }
    }

    if validMatches.count == 1, let chosen = validMatches.first {
        if dryRun {
            return ConfirmationActionOutcome(
                toolAllowed: chosen.match.cardTitle,
                card: chosen.match.cardTitle,
                button: chosen.match.allowButtonLabel,
                denyButton: chosen.match.denyButtonLabel,
                reason: chosen.match.reason,
                detail: chosen.detail,
                allowAllOverride: chosen.match.allowAllOverride
            )
        }
        if !dryRun && !convId.isEmpty {
            guard let cur = findSidebarConversationById(window, convId: convId) else { return nil }
            let st = isElementOrRowSelected(cur.element)
            guard st.btnSelected || st.btnValueSelected || st.parentRowSelected else { return nil }
        }
        if axPress(chosen.button) == .success {
            return ConfirmationActionOutcome(
                toolAllowed: chosen.match.cardTitle,
                card: chosen.match.cardTitle,
                button: chosen.match.allowButtonLabel,
                denyButton: chosen.match.denyButtonLabel,
                reason: chosen.match.reason,
                detail: chosen.detail,
                allowAllOverride: chosen.match.allowAllOverride
            )
        }
        return nil
    }
    return blockedOutcome
}

func allowToolConfirmationDetailed(
    _ window: AXUIElement,
    dryRun: Bool = false,
    convId: String = "",
    blockedFingerprints: Set<String> = [],
    allowAllCards: Bool = false
) -> ConfirmationActionOutcome {
    // Strategy 1: Unified structural confirmation card recognizer (paired negative + positive buttons,
    // semantic classification + generic fallback, with safety exclusion blacklist).
    if let genericOutcome = allowGenericConfirmationCard(
        window,
        dryRun: dryRun,
        convId: convId,
        blockedFingerprints: blockedFingerprints,
        allowAllCards: allowAllCards
    ) {
        if genericOutcome.toolAllowed != nil || (genericOutcome.reason?.hasPrefix("blocked:") == true) {
            return genericOutcome
        }
    }

    // Strategy 2: Legacy exact tool-name confirmation card ("要运行“X”吗？" / "Do you want to run \"X\"?")
    // kept as fallback ONLY for single-button tool cards that have no negative button,
    // still enforcing full card-text safety blacklist and button conflict checks.
    let promptDepth = 18
    let scanRoot = findContentContainer(window) ?? window
    let isPrompt: (AXUIElement) -> Bool = { el in
        let role = axString(el, kAXRoleAttribute)
        if role != "AXStaticText" && role != "AXHeading" { return false }
        return [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
            toolConfirmationName(axString(el, $0)) != nil
        }
    }
    var titles: [AXUIElement] = []
    axFindAllSkippingOutline(scanRoot, maxDepth: promptDepth, pred: isPrompt, out: &titles)
    if titles.count == 1, let title = titles.first,
       let name = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap({
           toolConfirmationName(axString(title, $0))
       }).first {
        var container = axParent(title)
        let cardParentLimit = 3
        for _ in 0..<cardParentLimit {
            guard let card = container, !CFEqual(card, window) else { break }
            let role = axString(card, kAXRoleAttribute)
            if role != "AXGroup" && role != "AXSheet" { break }
            var allBtns: [AXUIElement] = []
            axFindAllSkippingOutline(card, maxDepth: cardParentLimit, pred: { el in
                axString(el, kAXRoleAttribute) == "AXButton" && axBool(el, kAXEnabledAttribute) == true
            }, out: &allBtns)
            let allBtnMetas = allBtns.map { el in
                ConfirmButtonMeta(
                    id: axString(el, kAXIdentifierAttribute),
                    title: axString(el, kAXTitleAttribute),
                    desc: axString(el, kAXDescriptionAttribute),
                    enabled: true
                )
            }
            // If this card has any negative button or conflicting button attributes, Strategy 1
            // already adjudicated it — never bypass Strategy 1 here.
            if allBtnMetas.contains(where: { isNegativeConfirmationButton(id: $0.id, title: $0.title, desc: $0.desc) }) {
                break
            }
            let allowPairs = zip(allBtns, allBtnMetas).filter { _, m in
                isAllowConfirmationButton(id: m.id, title: m.title, desc: m.desc)
            }
            if allowPairs.count > 1 { break }
            if let (button, meta) = allowPairs.first {
                var textEls: [AXUIElement] = []
                axFindAllSkippingOutline(card, maxDepth: cardParentLimit, pred: { el in
                    let r = axString(el, kAXRoleAttribute)
                    return r == "AXStaticText" || r == "AXHeading"
                }, out: &textEls)
                var cardTexts: [String] = []
                for attr in [kAXDescriptionAttribute, kAXTitleAttribute] {
                    let s = normalizeConfirmText(axString(card, attr))
                    if !s.isEmpty { cardTexts.append(s) }
                }
                for t in textEls {
                    for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                        let s = normalizeConfirmText(axString(t, attr))
                        if !s.isEmpty { cardTexts.append(s) }
                    }
                }
                if let blockReason = confirmationSafetyBlockReason(
                    cardTitle: name,
                    staticTexts: cardTexts,
                    buttons: allBtnMetas
                ) {
                    return ConfirmationActionOutcome(
                        toolAllowed: nil,
                        card: name,
                        button: nil,
                        denyButton: nil,
                        reason: blockReason
                    )
                }
                let legacyDetail = cardTexts.joined(separator: " | ")
                if dryRun {
                    return ConfirmationActionOutcome(
                        toolAllowed: name,
                        card: name,
                        button: meta.auditLabel,
                        denyButton: nil,
                        reason: "tool_confirmation_legacy",
                        detail: legacyDetail
                    )
                }
                if !convId.isEmpty {
                    guard let cur = findSidebarConversationById(window, convId: convId) else {
                        return ConfirmationActionOutcome(toolAllowed: nil, card: nil, button: nil, denyButton: nil, reason: nil)
                    }
                    let st = isElementOrRowSelected(cur.element)
                    guard st.btnSelected || st.btnValueSelected || st.parentRowSelected else {
                        return ConfirmationActionOutcome(toolAllowed: nil, card: nil, button: nil, denyButton: nil, reason: nil)
                    }
                }
                if axPress(button) == .success {
                    return ConfirmationActionOutcome(
                        toolAllowed: name,
                        card: name,
                        button: meta.auditLabel,
                        denyButton: nil,
                        reason: "tool_confirmation_legacy"
                    )
                }
                return ConfirmationActionOutcome(toolAllowed: nil, card: nil, button: nil, denyButton: nil, reason: nil)
            }
            container = axParent(card)
        }
    }

    return ConfirmationActionOutcome(toolAllowed: nil, card: nil, button: nil, denyButton: nil, reason: nil)
}

func allowToolConfirmation(_ window: AXUIElement) -> String? {
    let res = allowToolConfirmationDetailed(window)
    gLastConfirmOutcome = res
    return res.toolAllowed
}



if cmd == "conv-status" {
    var convId = ""
    var allowTool = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--allow-tool-confirmation" {
            allowTool = true
            i += 1
        } else {
            i += 1
        }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "conv-status 需要 --conv-id 参数"))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "Gemini.app 未运行",
            gemini_running: false,
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            needs_attention: false
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let tSidebar0 = CFAbsoluteTimeGetCurrent()
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(ok: true, code: 0, message: "未能读取 Gemini 主窗口或侧边栏", gemini_running: true, conv_id: convId, conv_found: false, in_progress: false, needs_attention: false))
    }
    let ensureSidebarMs = round((CFAbsoluteTimeGetCurrent() - tSidebar0) * 10000.0) / 10.0
    let tFind0 = CFAbsoluteTimeGetCurrent()
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    let findConvMs = round((CFAbsoluteTimeGetCurrent() - tFind0) * 10000.0) / 10.0
    guard let item = search.item else {
        let tRestore0 = CFAbsoluteTimeGetCurrent()
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        let restoreMs = round((CFAbsoluteTimeGetCurrent() - tRestore0) * 10000.0) / 10.0
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏未找到该会话",
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            needs_attention: false,
            sidebar_scrolled: search.scrolled,
            sidebar_scroll_before: search.scrollBefore,
            sidebar_scroll_after: scrollAfter,
            step_timings_ms: [
                "ensure_sidebar_ms": ensureSidebarMs,
                "find_conv_ms": findConvMs,
                "restore_scroll_ms": restoreMs,
            ]
        ))
    }
    var needsAttention = isSidebarItemNeedsAttention(item.desc)
    let sidebarBusy = isSidebarItemBusy(item.desc)
    let sel = isElementOrRowSelected(item.element)
    let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
    if !needsAttention && isSelected, let mwCheck = getMainWindow(axApp) {
        if confirmationScanRoots(mwCheck).contains(where: { hasInlineWaitingForInput($0) }) {
            needsAttention = true
        }
    }
    var toolAllowed: String?
    if needsAttention && allowTool {
        if !isSelected { axPress(item.element) }
        let selected = waitUntil(timeoutSec: kConvSwitchTimeoutSec) {
            guard let window = getMainWindow(axApp),
                  let current = findSidebarConversationById(window, convId: convId) else { return false }
            let state = isElementOrRowSelected(current.element)
            return state.btnSelected || state.btnValueSelected || state.parentRowSelected
        }
        if selected {
            let isTargetStillSelected: (AXUIElement) -> Bool = { win in
                guard let current = findSidebarConversationById(win, convId: convId) else { return false }
                let state = isElementOrRowSelected(current.element)
                return state.btnSelected || state.btnValueSelected || state.parentRowSelected
            }
            var confirmOutcome = ConfirmationActionOutcome(toolAllowed: nil, card: nil, button: nil, denyButton: nil, reason: nil)
            if let window = getMainWindow(axApp), isTargetStillSelected(window) {
                confirmOutcome = allowToolConfirmationDetailed(window, convId: convId)
            }
            let isBlocked = confirmOutcome.reason?.hasPrefix("blocked:") == true
            if confirmOutcome.toolAllowed == nil && !isBlocked && !isSelected {
                let deadline = CFAbsoluteTimeGetCurrent() + kToolConfirmAppearTimeoutSec
                while CFAbsoluteTimeGetCurrent() < deadline {
                    usleep(kDefaultPollIntervalMs * 1000)
                    if CFAbsoluteTimeGetCurrent() >= deadline { break }
                    guard let window = getMainWindow(axApp), isTargetStillSelected(window) else { break }
                    let outcome = allowToolConfirmationDetailed(window, convId: convId)
                    if outcome.toolAllowed != nil || (outcome.reason?.hasPrefix("blocked:") == true) {
                        confirmOutcome = outcome
                        break
                    }
                }
            }
            gLastConfirmOutcome = confirmOutcome
            toolAllowed = confirmOutcome.toolAllowed
        }
    }
    let tStop0 = CFAbsoluteTimeGetCurrent()
    let mwNow = getMainWindow(axApp)
    let stopRoot = mwNow.flatMap { findContentContainer($0) } ?? mwNow
    let stopDepth = (mwNow != nil && stopRoot === mwNow!) ? 18 : 14
    let hasStop = (isSelected && stopRoot != nil) ? (axFind(stopRoot!, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil) : false
    let stopCheckMs = round((CFAbsoluteTimeGetCurrent() - tStop0) * 10000.0) / 10.0
    let inProgress = sidebarBusy || hasStop
    let tRestore0 = CFAbsoluteTimeGetCurrent()
    let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
    let restoreMs = round((CFAbsoluteTimeGetCurrent() - tRestore0) * 10000.0) / 10.0
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: needsAttention ? "会话需要注意(等待确认)" : (inProgress ? "会话进行中" : "会话已停止"),
        gemini_running: true,
        conv_id: convId,
        conv_found: true,
        in_progress: inProgress,
        needs_attention: needsAttention,
        sidebar_busy: sidebarBusy,
        has_stop_button: hasStop,
        sidebar_desc: item.desc,
        sidebar_scrolled: search.scrolled,
        sidebar_scroll_before: search.scrollBefore,
        sidebar_scroll_after: scrollAfter,
        tool_allowed: toolAllowed,
        step_timings_ms: [
            "ensure_sidebar_ms": ensureSidebarMs,
            "find_conv_ms": findConvMs,
            "stop_button_ms": stopCheckMs,
            "restore_scroll_ms": restoreMs,
        ]
    ))
}

if cmd == "continue-conv" {
    var convId = ""
    var mountDir = ""
    var prompt = ""
    var targetModel = ""
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--mount-dir", i + 1 < args.count {
            mountDir = args[i + 1]
            i += 2
        } else if args[i] == "--prompt", i + 1 < args.count {
            prompt = args[i + 1]
            i += 2
        } else if args[i] == "--model", i + 1 < args.count {
            targetModel = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if convId.isEmpty || mountDir.isEmpty || prompt.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "continue-conv 需要 --conv-id、--mount-dir 与 --prompt 参数"))
    }
    let mountCanonical = canonicalPath(mountDir)
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法续跑", conv_id: convId, continued: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    if getMainWindow(axApp) == nil {
        _ = getMainWindowWithSafeWake(axApp)
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法续跑", conv_id: convId, continued: false))
    }
    dismissStaleDialogs(axApp)

    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    func finishContinue(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        emitAndExit(out)
    }

    guard let foundItem = search.item else {
        finishContinue(JSONResult(
            ok: false,
            code: 13,
            error: "防串话护栏拦截：侧边栏未找到本件租用的会话 \(convId)",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: false,
            continued: false
        ))
    }
    let btnNow = foundItem.element

    let descNow = axString(btnNow, kAXDescriptionAttribute)
    if isSidebarItemNeedsAttention(descNow) {
        finishContinue(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏显示会话需要注意(等待确认)，跳过续跑",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            needs_attention: true,
            sidebar_busy: false,
            sidebar_desc: descNow,
            continued: false
        ))
    }
    if isSidebarItemBusy(descNow) {
        finishContinue(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏显示会话仍在进行中，跳过续跑",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: true,
            needs_attention: false,
            sidebar_busy: true,
            sidebar_desc: descNow,
            continued: false
        ))
    }

    let allConnected = readAuthorizedConnectedFolders()
    var pressFallbackSelected = false
    let pressErr = axPress(btnNow)
    if pressErr != .success {
        let alreadySelected: Bool
        if let wNow = getMainWindow(axApp) {
            alreadySelected = isSidebarConversationAlreadySelected(
                btnNow,
                convId: convId,
                window: wNow,
                mountCanonical: mountCanonical,
                allConnected: allConnected
            )
        } else {
            alreadySelected = false
        }
        if alreadySelected {
            pressFallbackSelected = true
        } else {
            finishContinue(JSONResult(
                ok: false,
                code: 14,
                error: "后台切换到会话 \(convId) 失败（AXError \(pressErr.rawValue)）",
                mount_dir: mountCanonical,
                conv_id: convId,
                conv_found: true,
                continued: false,
                press_fallback_selected: false
            ))
        }
    }

    let settled = waitUntil(timeoutSec: kConvSwitchTimeoutSec, intervalMs: 60) {
        guard let w2 = getMainWindow(axApp) else { return false }
        return findComposerTextArea(w2) != nil
    }
    guard settled else {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: "切换到会话 \(convId) 后等待输入框就绪超时",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }
    usleep(120_000) // 依据: 等待右侧正文与目录芯片完成渲染; 实测: 80-120ms 稳定

    guard let wCheck = getMainWindow(axApp) else {
        finishContinue(JSONResult(ok: false, code: 11, error: "切换会话后主窗口句柄失效", conv_id: convId, continued: false))
    }

    // 切入本件会话后二次核对正文 stop_button，防止侧边栏文案滞后导致向仍在跑的会话发续跑
    if findStopButton(wCheck) != nil {
        finishContinue(JSONResult(
            ok: true,
            code: 0,
            message: "正文检测到 stop_button，会话仍在进行中，跳过续跑",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: true,
            sidebar_busy: false,
            has_stop_button: true,
            sidebar_desc: descNow,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }

    if findBackupLimitContinueButton(wCheck) != nil {
        let skipped = dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
        if skipped {
            finishContinue(JSONResult(
                ok: true,
                code: 0,
                message: "切入本件会话发现备份上限提示并已后台点击继续，暂不消耗续跑次数",
                mount_dir: mountCanonical,
                backup_skipped: true,
                conv_id: convId,
                conv_found: true,
                in_progress: true,
                sidebar_busy: false,
                has_stop_button: false,
                sidebar_desc: descNow,
                continued: false,
                press_fallback_selected: pressFallbackSelected
            ))
        }
    }

    // 防串话护栏：核对目录芯片与正文均含本件 mount_dir 完整路径
    if !conversationMatchesMountDir(wCheck, mountCanonical: mountCanonical, allConnected: allConnected) ||
       !conversationBodyHasMountPath(wCheck, mountCanonical: mountCanonical) {
        finishContinue(JSONResult(
            ok: false,
            code: 13,
            error: "防串话护栏拦截：会话 \(convId) 正文未包含本件挂载路径 \(mountCanonical) 或目录标签不匹配，拒绝发送续跑提示",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }

    if !isConversationIdleAndReady(wCheck) {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: "会话 \(convId) 当前输入框不可用，无法发送续跑提示",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }

    var finalModel = readCurrentModelName(axApp) ?? ""
    var modelChanged = false
    if !targetModel.isEmpty {
        let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
        finalModel = mRes.currentModel
        modelChanged = mRes.changed
        if !mRes.ok {
            finishContinue(JSONResult(
                ok: false,
                code: 12,
                error: mRes.error ?? "在原会话切换模型失败",
                mount_dir: mountCanonical,
                conv_id: convId,
                conv_found: true,
                in_progress: false,
                continued: false,
                press_fallback_selected: pressFallbackSelected,
                model_tier: finalModel,
                model_readable: !finalModel.isEmpty,
                model_changed: false,
                available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels
            ))
        }
    }

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt, targetConvId: convId)
    if !sent.ok {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: sent.error ?? "在原会话发送续跑提示失败",
            mount_dir: mountCanonical,
            backup_skipped: sent.backupSkipped,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected,
            model_tier: finalModel,
            model_readable: !finalModel.isEmpty,
            model_changed: modelChanged
        ))
    }

    finishContinue(JSONResult(
        ok: true,
        code: 0,
        message: pressFallbackSelected ? "会话已处于选中态，已在原会话发送续跑提示" : "已在原会话发送续跑提示",
        mount_dir: mountCanonical,
        backup_skipped: sent.backupSkipped,
        conv_id: convId,
        conv_found: true,
        in_progress: false,
        sidebar_busy: false,
        has_stop_button: false,
        sidebar_desc: descNow,
        continued: true,
        press_fallback_selected: pressFallbackSelected,
        model_tier: finalModel,
        model_readable: !finalModel.isEmpty,
        model_changed: modelChanged
    ))
}

if cmd == "stop-conv" || cmd == "click-stop" {
    var convId = ""
    // 依据: 点击停止按钮后等待 Gemini.app 收起 stop_button 的默认上限 10 秒，兼顾响应速度与慢停场景。
    var waitSec: Double = 10.0
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--wait-sec", i + 1 < args.count {
            if let v = Double(args[i + 1]), v > 0 {
                waitSec = v
            }
            i += 2
        } else {
            i += 1
        }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "\(cmd) 需要 --conv-id 参数", stopped: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法停止会话", conv_id: convId, stopped: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    if getMainWindow(axApp) == nil {
        _ = getMainWindowWithSafeWake(axApp)
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法停止会话", conv_id: convId, stopped: false))
    }
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    func finishStop(_ res: JSONResult) -> Never {
        var out = res
        // Only read back composer text when stopping succeeded and target conversation is still selected.
        if out.ok, let mwStop = getMainWindow(axApp),
           findSelectedSidebarConvId(mwStop) == convId,
           let taStop = findComposerTextArea(mwStop),
           let residualRaw = axValueStringChecked(taStop) {
            let residual = residualRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !residual.isEmpty {
                out.composer_residual_after_stop = String(residual.prefix(200))
            }
        }
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        emitAndExit(out)
    }
    guard let foundItem = search.item else {
        finishStop(JSONResult(
            ok: false,
            code: 13,
            error: "侧边栏未找到会话 \(convId)，无法停止",
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            stopped: false
        ))
    }
    let btnNow = foundItem.element
    let sel0 = isElementOrRowSelected(btnNow)
    if !(sel0.btnSelected || sel0.btnValueSelected || sel0.parentRowSelected) {
        axPress(btnNow)
        let selected = waitUntil(timeoutSec: kConvSwitchTimeoutSec) {
            guard let mw = getMainWindow(axApp),
                  let current = listSidebarConversations(mw).first(where: { $0.id == convId }) else { return false }
            let state = isElementOrRowSelected(current.element)
            return state.btnSelected || state.btnValueSelected || state.parentRowSelected
        }
        guard selected else {
            finishStop(JSONResult(ok: false, code: 14, error: "未确认已切到目标会话", conv_id: convId, stopped: false))
        }
    }
    guard let mw = getMainWindow(axApp) else {
        finishStop(JSONResult(ok: false, code: 11, error: "切换会话后主窗口句柄失效", conv_id: convId, conv_found: true, stopped: false))
    }
    let stopBtn = findStopButton(mw)
    let descBefore = axString(btnNow, kAXDescriptionAttribute)
    if stopBtn == nil && !isSidebarItemBusy(descBefore) {
        finishStop(JSONResult(
            ok: true,
            code: 0,
            message: "会话已处于停止状态",
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            sidebar_busy: false,
            has_stop_button: false,
            sidebar_desc: descBefore,
            stopped: true
        ))
    }
    if let sbtn = stopBtn {
        let perr = axPress(sbtn)
        if perr != .success {
            finishStop(JSONResult(
                ok: false,
                code: 14,
                error: "点击 stop_button 失败（AXError \(perr.rawValue)）",
                conv_id: convId,
                conv_found: true,
                in_progress: true,
                has_stop_button: true,
                stopped: false
            ))
        }
    }
    // 依据: 每 200ms 轮询一次 stop_button 与侧边栏忙态，确认会话真正停下。
    let stoppedOk = waitUntil(timeoutSec: waitSec, intervalMs: 200) {
        guard let wNow = getMainWindow(axApp) else { return false }
        let hasStopNow = findStopButton(wNow) != nil
        let descNow = axString(btnNow, kAXDescriptionAttribute)
        return !hasStopNow && !isSidebarItemBusy(descNow)
    }
    let descAfter = axString(btnNow, kAXDescriptionAttribute)
    if stoppedOk {
        finishStop(JSONResult(
            ok: true,
            code: 0,
            message: "已点击停止并确认会话停下",
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            sidebar_busy: false,
            has_stop_button: false,
            sidebar_desc: descAfter,
            stopped: true
        ))
    }
    finishStop(JSONResult(
        ok: false,
        code: 14,
        error: "点击停止后等待 \(String(format: "%.1f", waitSec))s 超时，会话仍在运行",
        conv_id: convId,
        conv_found: true,
        in_progress: true,
        sidebar_busy: isSidebarItemBusy(descAfter),
        has_stop_button: true,
        sidebar_desc: descAfter,
        stopped: false
    ))
}

if cmd == "rename-conv" {
    var convId = ""
    var newTitle = ""
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            newTitle = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    newTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if convId.isEmpty || newTitle.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "rename-conv 需要 --conv-id 与 --title 参数", renamed: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法重命名会话", conv_id: convId, renamed: false))
    }
    if app.isHidden {
        emitAndExit(JSONResult(
            ok: false,
            code: 14,
            error: "Gemini.app 当前处于最小化或隐藏状态，跳过重命名以避免 macOS 滞后弹出 AXSheet（保持普通后台窗口即可正常静默重命名）",
            conv_id: convId,
            renamed: false
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    // 先尝试安全唤醒再校验最小化，防止免密护盾解除后暴露出的最小化窗口绕过 AXSheet 保护直接触发重命名。
    let mwPre = getMainWindowWithSafeWake(axApp)
    if let mwPre = mwPre, axBool(mwPre, kAXMinimizedAttribute) == true {
        emitAndExit(JSONResult(
            ok: false,
            code: 14,
            error: "Gemini.app 当前处于最小化或隐藏状态，跳过重命名以避免 macOS 滞后弹出 AXSheet（保持普通后台窗口即可正常静默重命名）",
            conv_id: convId,
            renamed: false
        ))
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法重命名会话", conv_id: convId, renamed: false))
    }
    dismissStaleDialogs(axApp)
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    func finishRename(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        emitAndExit(out)
    }
    guard let foundItem = search.item else {
        finishRename(JSONResult(
            ok: false,
            code: 13,
            error: "侧边栏未找到会话 \(convId)，无法重命名",
            conv_id: convId,
            conv_found: false,
            renamed: false
        ))
    }
    let btnNow = foundItem.element

    func findRenameMenuItem(_ menu: AXUIElement) -> AXUIElement? {
        var items: [AXUIElement] = []
        axFindAll(menu, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &items)
        for it in items {
            let t = axString(it, kAXTitleAttribute)
            let d = axString(it, kAXDescriptionAttribute)
            if isRenameMenuItem(title: t, desc: d) {
                return it
            }
        }
        return nil
    }

    func findOpenContextMenu() -> AXUIElement? {
        // 实测(v1.153): Gemini 侧栏每个会话 AXCell 内自带与按钮同级的 AXMenu（id=sidebar.conversation.<cid>），
        // 优先在 btnNow 同级/父节点内按 convId 精确匹配，避免误命中其他会话的隐藏 AXMenu。
        if let parent = axParent(btnNow) {
            for child in axChildren(parent) {
                if axString(child, kAXRoleAttribute) == "AXMenu" {
                    let mid = axString(child, "AXIdentifier")
                    let hasRename = findRenameMenuItem(child) != nil
                    let fw = Double(axFrame(child)?.size.width ?? 0)
                    if isMatchingConversationContextMenu(
                        menuId: mid,
                        hasRenameItem: hasRename,
                        frameWidth: fw,
                        targetConvId: convId,
                        inTargetCell: true
                    ) {
                        return child
                    }
                }
            }
        }
        if let mw = getMainWindow(axApp) {
            var menus: [AXUIElement] = []
            axFindAll(mw, maxDepth: kRenameMenuScanDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
            for m in menus {
                let mid = axString(m, "AXIdentifier")
                let hasRename = findRenameMenuItem(m) != nil
                let fw = Double(axFrame(m)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasRename,
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: false
                ) {
                    return m
                }
            }
        }
        for child in axChildren(axApp) {
            if axString(child, kAXRoleAttribute) == "AXMenu" {
                let mid = axString(child, "AXIdentifier")
                let hasRename = findRenameMenuItem(child) != nil
                let fw = Double(axFrame(child)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasRename,
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: false
                ) {
                    return child
                }
            }
            var subMenus: [AXUIElement] = []
            axFindAll(child, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &subMenus)
            for m in subMenus {
                let mid = axString(m, "AXIdentifier")
                let hasRename = findRenameMenuItem(m) != nil
                let fw = Double(axFrame(m)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasRename,
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: false
                ) {
                    return m
                }
            }
        }
        return nil
    }

    func findSidebarMoreButton(_ convBtn: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = convBtn
        for _ in 0..<kRenameParentMaxHops {
            guard let parent = cur.flatMap({ axParent($0) }) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXOutline" || role == "AXScrollArea" { break }
            var candidates: [AXUIElement] = []
            axFindAll(parent, maxDepth: kRenameParentMaxHops, pred: { el in
                if CFEqual(el, convBtn) { return false }
                let r = axString(el, kAXRoleAttribute)
                if r == "AXMenuButton" { return true }
                guard r == "AXButton" else { return false }
                let id = axString(el, "AXIdentifier").lowercased()
                let desc = axString(el, kAXDescriptionAttribute).lowercased()
                let title = axString(el, kAXTitleAttribute).lowercased()
                let help = axString(el, kAXHelpAttribute).lowercased()
                let all = "\(id) \(desc) \(title) \(help)"
                return all.contains("more") || all.contains("menu") || all.contains("options") ||
                       all.contains("ellipsis") || all.contains("更多") || all.contains("选项") || all.contains("菜单")
            }, out: &candidates)
            if let first = candidates.first {
                return first
            }
            cur = parent
        }
        return nil
    }

    var openedMenu: AXUIElement? = nil
    if let moreBtn = findSidebarMoreButton(btnNow) {
        _ = axPress(moreBtn)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenContextMenu()
            return openedMenu != nil
        }
    }
    if openedMenu == nil {
        // 实测(v1.153): 对侧栏按钮调用 AXShowMenu 可能返回 -25204，但同级 AXMenu 仍可被定位与点击。
        _ = AXUIElementPerformAction(btnNow, kAXShowMenuAction as CFString)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenContextMenu()
            return openedMenu != nil
        }
    }
    if openedMenu == nil, let parent = axParent(btnNow) {
        _ = AXUIElementPerformAction(parent, kAXShowMenuAction as CFString)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenContextMenu()
            return openedMenu != nil
        }
    }

    guard let menu = openedMenu else {
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "未能打开侧边栏会话菜单（未找到更多菜单按钮且 AXShowMenu 未弹出菜单）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }
    guard let renameItem = findRenameMenuItem(menu) else {
        _ = axCancel(menu)
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "侧边栏会话菜单未找到「重命名/Rename」菜单项，已取消不盲点",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    let pressRenameErr = axPress(renameItem)
    if pressRenameErr != .success {
        _ = axCancel(menu)
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "点击重命名菜单项失败（AXError \(pressRenameErr.rawValue)）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    func findRenameSheetOrDialog() -> AXUIElement? {
        if let mw = getMainWindow(axApp),
           let sheet = axFind(mw, maxDepth: kRenameMenuScanDepth, pred: {
               let r = axString($0, kAXRoleAttribute)
               return r == "AXSheet" || r == "AXDialog" || r == "AXPopover"
           }) {
            return sheet
        }
        for win in (axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            let sub = axString(win, kAXSubroleAttribute)
            let role = axString(win, kAXRoleAttribute)
            if sub == "AXDialog" || sub == "AXSystemDialog" || role == "AXSheet" || role == "AXDialog" {
                return win
            }
        }
        return nil
    }

    func dismissRenameDialogIfPresent() {
        guard let sheet = findRenameSheetOrDialog() else { return }
        if let cancelBtn = axFind(sheet, maxDepth: kRenameMenuScanDepth, pred: {
            guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
            let id = axString($0, "AXIdentifier").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let t = axString($0, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let d = axString($0, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if id == "tab_stop_取消" || id == "tab_stop_cancel" { return true }
            return t == "取消" || t == "cancel" || d == "取消" || d == "cancel"
        }) {
            _ = axPress(cancelBtn)
            return
        }
        _ = axCancel(sheet)
    }

    var renameContainer: AXUIElement? = nil
    var renameField: AXUIElement? = nil
    _ = waitUntil(timeoutSec: kRenameFieldAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
        if let sheet = findRenameSheetOrDialog(),
           let tf = axFind(sheet, maxDepth: kRenameMenuScanDepth, pred: {
               let r = axString($0, kAXRoleAttribute)
               return r == "AXTextField" || r == "AXTextArea"
           }) {
            renameContainer = sheet
            renameField = tf
            return true
        }
        if let mw = getMainWindow(axApp),
           let area = findSidebarScrollArea(mw),
           let tf = axFind(area, maxDepth: kRenameMenuScanDepth, pred: {
               axString($0, kAXRoleAttribute) == "AXTextField"
           }) {
            renameContainer = area
            renameField = tf
            return true
        }
        return false
    }

    guard let tf = renameField else {
        dismissRenameDialogIfPresent()
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "点击重命名后未找到标题输入框(AXTextField)，已自动尝试关闭残留弹窗",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    let setErr = AXUIElementSetAttributeValue(tf, kAXValueAttribute as CFString, newTitle as CFTypeRef)
    if setErr != .success {
        dismissRenameDialogIfPresent()
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "写入重命名标题失败（AXError \(setErr.rawValue)）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }
    usleep(120_000) // 依据: 等待 SwiftUI AXTextField 绑定同步后再点击确认按钮

    var confirmed = false
    if let container = renameContainer,
       let confirmBtn = axFind(container, maxDepth: kRenameMenuScanDepth, pred: {
           guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
           return isRenameConfirmButton(
               id: axString($0, "AXIdentifier"),
               title: axString($0, kAXTitleAttribute),
               desc: axString($0, kAXDescriptionAttribute),
               enabled: axBool($0, kAXEnabledAttribute)
           )
       }) {
        if axPress(confirmBtn) == .success {
            confirmed = true
        }
    }
    if !confirmed {
        if AXUIElementPerformAction(tf, kAXConfirmAction as CFString) == .success {
            confirmed = true
        }
    }
    guard confirmed else {
        dismissRenameDialogIfPresent()
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "未能确认提交重命名标题（未找到确认按钮且 AXConfirm 失败）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    _ = waitUntil(timeoutSec: kRenameConfirmWaitSec, intervalMs: kRenamePollIntervalMs) {
        guard let mw = getMainWindow(axApp) else { return false }
        if let current = listSidebarConversations(mw).first(where: { $0.id == convId }) {
            if current.desc.contains(newTitle) || axString(current.element, kAXTitleAttribute).contains(newTitle) {
                return true
            }
        }
        let stillSheet = axFind(mw, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) != nil
        return !stillSheet
    }

    let descAfter: String
    if let mw = getMainWindow(axApp), let current = listSidebarConversations(mw).first(where: { $0.id == convId }) {
        descAfter = current.desc
    } else {
        descAfter = axString(btnNow, kAXDescriptionAttribute)
    }
    finishRename(JSONResult(
        ok: true,
        code: 0,
        message: "已重命名会话",
        conv_id: convId,
        conv_found: true,
        sidebar_desc: descAfter,
        renamed: true,
        conv_title: newTitle
    ))
}

if cmd == "read-model" {
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法读取模型档位", model_readable: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard getMainWindowWithSafeWake(axApp) != nil else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口，无法读取模型档位", model_readable: false))
    }
    if let name = readCurrentModelName(axApp) {
        emitAndExit(JSONResult(ok: true, code: 0, message: "读取到模型档位控件", model_tier: name, model_readable: true))
    }
    emitAndExit(JSONResult(ok: true, code: 0, message: "AX 树未暴露模型/思考档位控件，读不到", model_readable: false))
}

emitAndExit(JSONResult(ok: false, code: 2, error: "未知子命令：\(cmd)"))
