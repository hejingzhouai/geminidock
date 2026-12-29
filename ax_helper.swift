import Cocoa
import ApplicationServices
import Darwin
import Foundation
import IOKit.pwr_mgt

@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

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
let kConnectedFoldersLastUsedKeySuffix = "_connected_folders_last_used" // 依据: 与 connected_folders_bookmarks 配对的最近使用时间戳映射 (<user_alias>_connected_folders_last_used)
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
let kDeleteDialogAppearTimeoutSec: Double = 3.0 // 依据: 点击删除菜单项后等待确认 AXSheet/AXDialog 出现上限 3s
let kDeleteVerifyTimeoutSec: Double = 4.0 // 依据: 点击确认删除按钮后轮询等待弹窗消失与侧边栏会话移除上限 4s
let kDeleteVerifyPollIntervalMs: UInt32 = 150 // 依据: 删后校验轮询间隔 150ms

struct SidebarConvSummary: Codable {
    var conv_id: String
    var title: String
    var in_progress: Bool
    var needs_attention: Bool
}

struct JSONResult: Codable {
    var ok: Bool
    var code: Int
    var message: String?
    var error: String?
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
    var approved_card_title: String?
    var approved_card_body: String?
    var approved_button: String?
    var approved_priority: Int?
    var automated_session: Bool?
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
    var window_unavailable_reason: String?
    var deleted: Bool? = nil
    var still_present: Bool? = nil
    var conversations: [SidebarConvSummary]? = nil
}

func emitAndExit(_ res: JSONResult) -> Never {
    releaseDisplaySleepAssertion()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    if let data = try? encoder.encode(res), let s = String(data: data, encoding: .utf8) {
        print(s)
    } else {
        print("{\"ok\":\(res.ok),\"code\":\(res.code)}")
    }
    fflush(stdout)
    exit(Int32(res.code))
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

func resolveBookmarkKeys(in dict: NSDictionary?, activeUserAlias: String?) -> (bmKey: String, luKey: String) {
    if let alias = activeUserAlias, !alias.isEmpty {
        return (alias + kConnectedFoldersPlistKeySuffix, alias + kConnectedFoldersLastUsedKeySuffix)
    }
    if let dict = dict {
        let keys = (dict.allKeys as? [String] ?? []).sorted()
        for key in keys {
            if key.count > kConnectedFoldersPlistKeySuffix.count && key.hasSuffix(kConnectedFoldersPlistKeySuffix) {
                let prefix = String(key.dropLast(kConnectedFoldersPlistKeySuffix.count))
                return (key, prefix + kConnectedFoldersLastUsedKeySuffix)
            }
        }
    }
    return ("connected_folders_bookmarks", "connected_folders_last_used")
}

func bookmarkContainsPath(_ bms: [String: Data], canonicalTarget: String) -> Bool {
    for (_, data) in bms {
        if let vals = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
           let rawPath = vals.path, !rawPath.isEmpty,
           canonicalPath(rawPath) == canonicalTarget {
            return true
        }
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ), !isStale, canonicalPath(url.path) == canonicalTarget {
            return true
        }
    }
    return false
}

func addAuthorizedConnectedFolder(absDir: String, activeUserAlias: String?) -> (ok: Bool, alreadyPresent: Bool, error: String?) {
    guard isAllowedMountRoot(absDir) else {
        return (false, false, "目录 \(absDir) 为系统根或用户主目录，禁止作为 Gemini 挂载根")
    }
    let url = URL(fileURLWithPath: absDir, isDirectory: true)
    let bmData: Data
    do {
        bmData = try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    } catch {
        do {
            bmData = try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            return (false, false, "生成目录书签失败：\(error.localizedDescription)")
        }
    }

    let nowTs = Date().timeIntervalSince1970
    let customPlist = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"]
    if let customPath = customPlist, !customPath.isEmpty {
        let existing = NSDictionary(contentsOfFile: customPath)
        let mutable = (existing?.mutableCopy() as? NSMutableDictionary) ?? NSMutableDictionary()
        let (bmKey, luKey) = resolveBookmarkKeys(in: existing, activeUserAlias: activeUserAlias)
        var bms = (mutable[bmKey] as? [String: Data]) ?? [:]
        var lus = (mutable[luKey] as? [String: Double]) ?? [:]
        if bookmarkContainsPath(bms, canonicalTarget: absDir) {
            return (true, true, nil)
        }
        let uuid = UUID().uuidString
        bms[uuid] = bmData
        lus[uuid] = nowTs
        mutable[bmKey] = bms
        mutable[luKey] = lus
        do {
            let serialized = try PropertyListSerialization.data(
                fromPropertyList: mutable,
                format: .binary,
                options: 0
            )
            try serialized.write(to: URL(fileURLWithPath: customPath), options: .atomic)
            return (true, false, nil)
        } catch {
            return (false, false, "写入测试 plist 失败：\(error.localizedDescription)")
        }
    }

    let domain = kGeminiBundleID as CFString
    let diskDict = NSDictionary(contentsOfFile: plistPath())
    let (bmKey, luKey) = resolveBookmarkKeys(in: diskDict, activeUserAlias: activeUserAlias)
    var bms = (CFPreferencesCopyAppValue(bmKey as CFString, domain) as? [String: Data])
        ?? (diskDict?[bmKey] as? [String: Data])
        ?? [:]
    var lus = (CFPreferencesCopyAppValue(luKey as CFString, domain) as? [String: Double])
        ?? (diskDict?[luKey] as? [String: Double])
        ?? [:]
    if bookmarkContainsPath(bms, canonicalTarget: absDir) {
        return (true, true, nil)
    }
    let uuid = UUID().uuidString
    bms[uuid] = bmData
    lus[uuid] = nowTs
    CFPreferencesSetAppValue(bmKey as CFString, bms as CFDictionary, domain)
    CFPreferencesSetAppValue(luKey as CFString, lus as CFDictionary, domain)
    let synced = CFPreferencesAppSynchronize(domain)
    if !synced {
        return (false, false, "CFPreferencesAppSynchronize 同步 com.google.GeminiMacOS 失败")
    }
    // 等待 cfprefsd 将变更落盘至 ~/Library/Preferences/com.google.GeminiMacOS.plist（最长 2s）
    let deadline = Date().addingTimeInterval(2.0)
    while Date() < deadline {
        if readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias).contains(absDir) {
            return (true, false, nil)
        }
        usleep(50_000)
    }
    return (true, false, nil)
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

private var cachedCrossSpaceMainWindow: AXUIElement? = nil
private var cachedCrossSpacePID: pid_t = 0
private var crossSpaceLookupAttempted: Bool = false

/// 当目标窗口位于其他 macOS Space（例如用户处于全屏 Paseo / macOS VM）导致 kAXWindowsAttribute 返回空时，
/// 借鉴 alt-tab-macos 通过私有接口 _AXUIElementCreateWithRemoteToken 按 CGWindowID 精确查找窗口 AXUIElement，
/// 全程不切 Space、不激活 Gemini、不抢焦点。
func findMainWindowViaRemoteToken(_ axApp: AXUIElement) -> AXUIElement? {
    var pid: pid_t = 0
    guard AXUIElementGetPid(axApp, &pid) == .success, pid > 0 else { return nil }
    if crossSpaceLookupAttempted && cachedCrossSpacePID == pid {
        if let cached = cachedCrossSpaceMainWindow,
           axString(cached, kAXSubroleAttribute) == "AXStandardWindow" {
            return cached
        }
        return nil
    }
    cachedCrossSpacePID = pid
    crossSpaceLookupAttempted = true
    cachedCrossSpaceMainWindow = nil

    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    var targetWids: Set<CGWindowID> = []
    for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let h = bounds["Height"] as? Double ?? 0
        if layer == 0 && h >= Double(kMainWindowMinHeight),
           let wid = w[kCGWindowNumber as String] as? UInt32 {
            targetWids.insert(wid)
        }
    }
    guard !targetWids.isEmpty else { return nil }

    var buf = Data(count: 20)
    var pidLE = pid
    buf.replaceSubrange(0..<4, with: Data(bytes: &pidLE, count: 4))
    var magic: Int32 = 0x636f636f
    buf.replaceSubrange(8..<12, with: Data(bytes: &magic, count: 4))

    var fallbackMatch: AXUIElement? = nil
    for elemId: UInt64 in 0..<5000 {
        var eid = elemId
        buf.replaceSubrange(12..<20, with: Data(bytes: &eid, count: 8))
        guard let unm = _AXUIElementCreateWithRemoteToken(buf as CFData) else { continue }
        let el = unm.takeRetainedValue()
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(el, &wid) == .success, targetWids.contains(wid) else { continue }
        if axString(el, kAXSubroleAttribute) != "AXStandardWindow" { continue }
        if axString(el, "AXIdentifier") == "open-panel" { continue }
        let title = axString(el, kAXTitleAttribute)
        if title == "Gemini" || title.hasPrefix("Gemini -") || title.hasPrefix("Gemini –") {
            cachedCrossSpaceMainWindow = el
            return el
        }
        if fallbackMatch == nil { fallbackMatch = el }
    }
    cachedCrossSpaceMainWindow = fallbackMatch
    return fallbackMatch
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
    if let first = candidates.first {
        return first
    }
    return findMainWindowViaRemoteToken(axApp)
}

func getOpenPanel(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return windows.first { axString($0, "AXIdentifier") == "open-panel" }
}

let kGracePasswordSafetyMarginSec: Double = 5.0 // 依据: 宽限期安全裕量 5s，涵盖立即锁屏(⌘⌃Q)、“需要密码=立即”及宽限期临界到期
let kWakeCaffeinateDurationSec: Int = 8 // 依据: 覆盖 6s 唤醒轮询窗口且自动退出，不阻止后续系统自动熄屏
let kWakePollTimeoutSec: Double = 6.0 // 依据: 兼容双屏/外接显示器从息屏握手恢复并重新暴露 AX 窗口的过渡耗时
let kWakeFallbackStopSaverDelaySec: Double = 0.6 // 依据: 唤醒 0.6s 后仍处于免密锁盾态则兜底调用 SACScreenSaverStopNow
let kWakeStopSaverRetryIntervalSec: Double = 0.8 // 依据: 屏幕点亮后若免密屏保护盾尚未解除，按 0.8s 节流重试 SACScreenSaverStopNow，避免黑屏首帧失效后干等超时
let kWakeMaxStopSaverAttempts: Int = 3 // 依据: 单次安全唤醒最多尝试 3 次 SACScreenSaverStopNow，避免高频重复调用私有框架接口
let kWakePollIntervalMs: UInt32 = 150 // 依据: 唤醒过渡期每 150ms 采样一次，兼顾响应速度与系统查询开销
let kWakeTransientIndeterminateMaxSec: Double = 1.2 // 依据: 唤醒解盾过渡期允许瞬态 nil 最多防抖 1.2s，超时仍无法确认宽限状态则严格按 fail-safe 中止

struct ScreenLockSleepSnapshot {
    let screenLocked: Bool
    let displayAsleep: Bool
    let lockUIShowing: Bool?
    let keybagLockState: Int32?
    let screenLockedTime: Double?
    let screenSaverRunning: Bool
    let timestamp: Double

    /// 返回免密宽限期剩余秒数（仅在锁屏态且存在有效正时间戳时有值）。
    var graceRemainingSec: Int? {
        guard screenLocked, let lockedTime = screenLockedTime, lockedTime > 0 else { return nil }
        return max(0, Int(floor(lockedTime - timestamp)))
    }

    /// 明确的真密码锁屏信号（不含瞬态 nil 缺失）：命中任一项即确认需要密码解锁，须零延迟拦截或中止唤醒。
    var definitivePasswordLockDetail: String? {
        guard screenLocked else { return nil }
        if lockUIShowing == true {
            return "锁屏密码界面已显示"
        }
        if let state = keybagLockState, !(state == 0 || state == 2 || state == 3) {
            return "Keybag 处于需密码状态"
        }
        if let lockedTime = screenLockedTime {
            if lockedTime <= 0 {
                return "宽限时间无效"
            }
            if timestamp + kGracePasswordSafetyMarginSec >= lockedTime {
                return "宽限期已到期或为立即锁屏"
            }
        }
        return nil
    }

    /// 锁屏态下关键诊断信号缺失（解盾过渡期瞬态 nil 或私有框架查询失败）。
    var indeterminateDetail: String? {
        guard screenLocked else { return nil }
        if lockUIShowing == nil { return "无法读取锁屏界面状态" }
        if keybagLockState == nil { return "无法读取 Keybag 状态" }
        if screenLockedTime == nil { return "宽限时间缺失" }
        return nil
    }

    /// 严格 fail-safe 判定是否需要密码解锁：明确真锁屏或任何关键信号缺失一律返回 true，宁可不唤醒也不误亮屏。
    var isPasswordRequiredFailSafe: Bool {
        guard screenLocked else { return false }
        return definitivePasswordLockDetail != nil || indeterminateDetail != nil
    }
}

enum MainWindowUnavailableReason: String {
    case passwordLocked = "password_locked"
    case wakeAbortedPasswordLocked = "wake_aborted_password_locked"
    case wakeAbortedIndeterminate = "wake_aborted_indeterminate"
    case wakeTimeoutScreenLocked = "wake_timeout_screen_locked"
    case wakeTimeoutDisplayAsleep = "wake_timeout_display_asleep"
    case wakeTimeoutNoWindow = "wake_timeout_no_window"
    case noMainWindow = "no_main_window"
}

struct MainWindowFailureContext {
    let reason: MainWindowUnavailableReason
    let snapshot: ScreenLockSleepSnapshot
    let detail: String?
}

enum WakeLoopOutcome<Window> {
    case window(Window)
    case failed(MainWindowFailureContext)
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
    return readScreenLockSleepSnapshot().graceRemainingSec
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

/// 原子读取一次锁屏/休眠快照：单次调用 CGSessionCopyCurrentDictionary，避免 CGSSessionScreenIsLocked 与 CGSSessionScreenLockedTime 跨调用撕裂。
func readScreenLockSleepSnapshot(now: Double = Date().timeIntervalSince1970) -> ScreenLockSleepSnapshot {
    let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
    let locked: Bool = {
        guard let dict = dict else { return false }
        if let b = dict["CGSSessionScreenIsLocked"] as? Bool { return b }
        if let n = dict["CGSSessionScreenIsLocked"] as? NSNumber { return n.boolValue }
        return false
    }()
    let lockedTime: Double? = {
        guard let dict = dict, let raw = dict["CGSSessionScreenLockedTime"] else { return nil }
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        return nil
    }()
    return ScreenLockSleepSnapshot(
        screenLocked: locked,
        displayAsleep: isDisplayAsleep(),
        lockUIShowing: isScreenLockUIShowing(),
        keybagLockState: getKeybagLockState(),
        screenLockedTime: lockedTime,
        screenSaverRunning: isScreenSaverRunning(),
        timestamp: now
    )
}

/// 严格 fail-safe 判定是否需要密码解锁：未知/缺失/负值/宽限期已到期或余量 <=5s 一律按需要密码处理，宁可不唤醒也不误亮屏。
func isPasswordRequired() -> Bool {
    return readScreenLockSleepSnapshot().isPasswordRequiredFailSafe
}

/// 仅在已二次确认非真密码锁屏态后调用 SACScreenSaverStopNow 解除免密屏保护盾。
func stopScreenSaverIfSafe() {
    let snap = readScreenLockSleepSnapshot()
    guard !snap.isPasswordRequiredFailSafe, let fn = LockStateBridge.sacScreenSaverStopNow else { return }
    fn()
}

private let kDisplaySleepAssertionName = "com.geminidock.ax-helper.prevent-idle-display-sleep"
private let displaySleepAssertionLock = NSLock()
private var displaySleepAssertionID: IOPMAssertionID = 0
private var hasDisplaySleepAssertion = false

/// 幂等创建进程级防显示器空闲息屏断言（PreventUserIdleDisplaySleep），防止长 AX 操作中途再次熄屏。
/// 仅在已通过 fail-safe 安全校验的路径调用；进程退出时系统自动释放，不影响命令结束后按策略自动息屏。
@discardableResult
func acquireDisplaySleepAssertionIfNeeded() -> Bool {
    displaySleepAssertionLock.lock()
    defer { displaySleepAssertionLock.unlock() }
    if hasDisplaySleepAssertion {
        return true
    }
    var assertionID: IOPMAssertionID = 0
    let ret = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        kDisplaySleepAssertionName as CFString,
        &assertionID
    )
    if ret == kIOReturnSuccess {
        displaySleepAssertionID = assertionID
        hasDisplaySleepAssertion = true
        return true
    }
    return false
}

/// 立即释放当前进程持有的防显示器空闲息屏断言（真密码锁屏/indeterminate 中止及进程退出前调用）。
func releaseDisplaySleepAssertion() {
    displaySleepAssertionLock.lock()
    defer { displaySleepAssertionLock.unlock() }
    guard hasDisplaySleepAssertion else { return }
    _ = IOPMAssertionRelease(displaySleepAssertionID)
    displaySleepAssertionID = 0
    hasDisplaySleepAssertion = false
}

/// 异步拉起 caffeinate -u -t <seconds>，重定向标准流避免阻塞调用方读取 stdout 管道或拖慢轮询首帧。
private func spawnCaffeinateWake(seconds: Int = kWakeCaffeinateDurationSec) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    p.arguments = ["-u", "-t", String(seconds)]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

/// 纯逻辑安全唤醒状态机：
/// - 入口严格 fail-safe（任何真锁屏或信号缺失均不触发唤醒与保活）；
/// - 仅在同时满足 !screenLocked && !displayAsleep 时才允许返回主窗口，防止息屏残留 AX 句柄绕过；
/// - 轮询中遇明确真密码锁屏信号（lockUIShowing==true / keybag!=0,2,3 / 宽限到期）零延迟中止并回调 onAbort；
/// - 仅对唤醒解盾过渡期的瞬态 nil 缺失做有界防抖（防抖期绝不调 stopSaver），超时仍按 fail-safe 中止并回调 onAbort；
/// - 黑屏态不于第 0 微秒耗尽 stopSaver，待亮屏或初始等待后在安全帧按节流间隔最多重试 maxStopSaverAttempts 次。
func runSafeWakeLoop<Window>(
    timeoutSec: Double = kWakePollTimeoutSec,
    fallbackStopSaverDelaySec: Double = kWakeFallbackStopSaverDelaySec,
    indeterminateDebounceSec: Double = kWakeTransientIndeterminateMaxSec,
    pollIntervalSec: Double = Double(kWakePollIntervalMs) / 1000.0,
    stopSaverRetryIntervalSec: Double = kWakeStopSaverRetryIntervalSec,
    maxStopSaverAttempts: Int = kWakeMaxStopSaverAttempts,
    maxPollIterations: Int? = nil,
    readSnapshot: () -> ScreenLockSleepSnapshot,
    getWindow: () -> Window?,
    spawnWake: () -> Void,
    stopSaver: () -> Void,
    sleepStep: (Double) -> Void,
    onAbort: () -> Void = {}
) -> WakeLoopOutcome<Window> {
    let initialSnap = readSnapshot()
    if initialSnap.isPasswordRequiredFailSafe {
        return .failed(MainWindowFailureContext(
            reason: .passwordLocked,
            snapshot: initialSnap,
            detail: initialSnap.definitivePasswordLockDetail ?? initialSnap.indeterminateDetail
        ))
    }
    if !initialSnap.screenLocked && !initialSnap.displayAsleep {
        if let mw = getWindow() {
            return .window(mw)
        }
        return .failed(MainWindowFailureContext(
            reason: .noMainWindow,
            snapshot: initialSnap,
            detail: nil
        ))
    }

    spawnWake()
    var stopSaverAttempts = 0
    var lastStopSaverTs: Double? = nil
    var triedFallbackStopSaver = false
    // 黑屏态不在屏幕尚未点亮的第 0 微秒耗尽 stopSaver；仅当屏幕已亮且处于免密屏保时立即尝试一次。
    if initialSnap.screenLocked && !initialSnap.isPasswordRequiredFailSafe && initialSnap.screenSaverRunning && !initialSnap.displayAsleep {
        stopSaver()
        stopSaverAttempts = 1
        lastStopSaverTs = initialSnap.timestamp
    }

    let safeTimeoutSec = (timeoutSec.isFinite && timeoutSec >= 0) ? timeoutSec : kWakePollTimeoutSec
    let safeFallbackSec = (fallbackStopSaverDelaySec.isFinite && fallbackStopSaverDelaySec >= 0) ? fallbackStopSaverDelaySec : kWakeFallbackStopSaverDelaySec
    let safeDebounceSec = (indeterminateDebounceSec.isFinite && indeterminateDebounceSec >= 0) ? indeterminateDebounceSec : kWakeTransientIndeterminateMaxSec
    let safeRetryIntervalSec = (stopSaverRetryIntervalSec.isFinite && stopSaverRetryIntervalSec >= 0) ? stopSaverRetryIntervalSec : kWakeStopSaverRetryIntervalSec
    let safeMaxStopAttempts = max(0, maxStopSaverAttempts)

    let startTs = initialSnap.timestamp
    let fallbackStopAt = startTs + safeFallbackSec
    let deadline = startTs + safeTimeoutSec
    var indeterminateSince: Double? = nil
    var iterations = 0

    while true {
        let snap = readSnapshot()
        if !snap.screenLocked && !snap.displayAsleep {
            indeterminateSince = nil
            if let mw = getWindow() {
                return .window(mw)
            }
        } else if !snap.screenLocked {
            // 屏幕未锁但显示器仍处于息屏状态：清零防抖计时并继续等待点亮，绝不凭残留 AX 句柄提前返回。
            indeterminateSince = nil
        } else {
            if let definitiveDetail = snap.definitivePasswordLockDetail {
                onAbort()
                return .failed(MainWindowFailureContext(
                    reason: .wakeAbortedPasswordLocked,
                    snapshot: snap,
                    detail: definitiveDetail
                ))
            }
            if let indetDetail = snap.indeterminateDetail {
                // 过渡期瞬态 nil（如 loginwindow 先清除 CGSSessionScreenLockedTime 再翻转 CGSSessionScreenIsLocked）做有界防抖，防抖期绝不调 stopSaver。
                if let since = indeterminateSince {
                    if snap.timestamp < since {
                        indeterminateSince = snap.timestamp
                    } else if snap.timestamp - since >= safeDebounceSec {
                        onAbort()
                        return .failed(MainWindowFailureContext(
                            reason: .wakeAbortedIndeterminate,
                            snapshot: snap,
                            detail: indetDetail
                        ))
                    }
                } else {
                    indeterminateSince = snap.timestamp
                }
            } else {
                indeterminateSince = nil
                if stopSaverAttempts < safeMaxStopAttempts {
                    if snap.screenSaverRunning {
                        let readyToStop = !snap.displayAsleep || snap.timestamp >= fallbackStopAt
                        let throttlePassed = lastStopSaverTs.map {
                            snap.timestamp >= $0 && (snap.timestamp - $0) >= safeRetryIntervalSec
                        } ?? true
                        if readyToStop && throttlePassed {
                            stopSaver()
                            stopSaverAttempts += 1
                            lastStopSaverTs = snap.timestamp
                        }
                    } else if !triedFallbackStopSaver && stopSaverAttempts == 0 && snap.timestamp >= fallbackStopAt {
                        stopSaver()
                        stopSaverAttempts += 1
                        triedFallbackStopSaver = true
                        lastStopSaverTs = snap.timestamp
                    }
                }
            }
        }
        iterations += 1
        if snap.timestamp >= deadline {
            break
        }
        if let maxIter = maxPollIterations, iterations >= maxIter {
            break
        }
        sleepStep(pollIntervalSec)
    }

    let finalSnap = readSnapshot()
    if !finalSnap.screenLocked && !finalSnap.displayAsleep, let mw = getWindow() {
        return .window(mw)
    }
    if let definitiveDetail = finalSnap.definitivePasswordLockDetail {
        onAbort()
        return .failed(MainWindowFailureContext(
            reason: .wakeAbortedPasswordLocked,
            snapshot: finalSnap,
            detail: definitiveDetail
        ))
    }
    if let indetDetail = finalSnap.indeterminateDetail {
        onAbort()
        return .failed(MainWindowFailureContext(
            reason: .wakeAbortedIndeterminate,
            snapshot: finalSnap,
            detail: indetDetail
        ))
    }
    if finalSnap.screenLocked {
        return .failed(MainWindowFailureContext(
            reason: .wakeTimeoutScreenLocked,
            snapshot: finalSnap,
            detail: nil
        ))
    }
    if finalSnap.displayAsleep {
        return .failed(MainWindowFailureContext(
            reason: .wakeTimeoutDisplayAsleep,
            snapshot: finalSnap,
            detail: nil
        ))
    }
    return .failed(MainWindowFailureContext(
        reason: .wakeTimeoutNoWindow,
        snapshot: finalSnap,
        detail: nil
    ))
}

func wakeDisplayAndDismissGraceLockDetailed(_ axApp: AXUIElement) -> WakeLoopOutcome<AXUIElement> {
    let outcome = runSafeWakeLoop(
        readSnapshot: { readScreenLockSleepSnapshot() },
        getWindow: { getMainWindow(axApp) },
        spawnWake: {
            // 通过入口 fail-safe 校验后，组合进程级防空闲息屏断言（PreventUserIdleDisplaySleep）与短命 caffeinate -u：
            // caffeinate -u 负责点亮已灭屏幕，IOPMAssertion 负责覆盖整个长 AX 进程生命周期防止中途二次息屏。
            _ = acquireDisplaySleepAssertionIfNeeded()
            spawnCaffeinateWake(seconds: kWakeCaffeinateDurationSec)
        },
        stopSaver: { stopScreenSaverIfSafe() },
        sleepStep: { sec in usleep(useconds_t(max(0.0, sec) * 1_000_000.0)) },
        onAbort: { releaseDisplaySleepAssertion() }
    )
    if case .failed(let failure) = outcome, failure.reason != .wakeTimeoutNoWindow {
        releaseDisplaySleepAssertion()
    }
    return outcome
}

/// 统一安全唤醒：真密码锁屏绝不执行 caffeinate 或 SACScreenSaverStopNow；免密宽限期先唤醒显示器并按需停止屏保。
func wakeDisplayAndDismissGraceLockIfSafe(_ axApp: AXUIElement) -> AXUIElement? {
    if case .window(let mw) = wakeDisplayAndDismissGraceLockDetailed(axApp) {
        return mw
    }
    return nil
}

func snapshotFailureContext(_ snap: ScreenLockSleepSnapshot = readScreenLockSleepSnapshot()) -> MainWindowFailureContext {
    if snap.isPasswordRequiredFailSafe {
        return MainWindowFailureContext(
            reason: .passwordLocked,
            snapshot: snap,
            detail: snap.definitivePasswordLockDetail ?? snap.indeterminateDetail
        )
    }
    if snap.screenLocked {
        return MainWindowFailureContext(reason: .wakeTimeoutScreenLocked, snapshot: snap, detail: nil)
    }
    if snap.displayAsleep {
        return MainWindowFailureContext(reason: .wakeTimeoutDisplayAsleep, snapshot: snap, detail: nil)
    }
    return MainWindowFailureContext(reason: .noMainWindow, snapshot: snap, detail: nil)
}

func getMainWindowWithSafeWakeDetailed(_ axApp: AXUIElement) -> WakeLoopOutcome<AXUIElement> {
    // 入口先读原子锁屏/休眠快照：仅确认未锁屏且显示器已亮时才直接复用已有主窗口并挂上进程级防息屏保活，
    // 禁止在锁屏或显示器息屏时凭残留 AX 句柄绕过安全校验与唤醒流程。
    let entrySnap = readScreenLockSleepSnapshot()
    if entrySnap.isPasswordRequiredFailSafe {
        return .failed(MainWindowFailureContext(
            reason: .passwordLocked,
            snapshot: entrySnap,
            detail: entrySnap.definitivePasswordLockDetail ?? entrySnap.indeterminateDetail
        ))
    }
    if !entrySnap.screenLocked && !entrySnap.displayAsleep {
        if let mw = getMainWindow(axApp) {
            _ = acquireDisplaySleepAssertionIfNeeded()
            return .window(mw)
        }
        return .failed(MainWindowFailureContext(reason: .noMainWindow, snapshot: entrySnap, detail: nil))
    }
    switch wakeDisplayAndDismissGraceLockDetailed(axApp) {
    case .window(let mw):
        _ = acquireDisplaySleepAssertionIfNeeded()
        return .window(mw)
    case .failed(let failure):
        // 真密码锁屏拦截/中止严禁再兜底拿窗；仅对非真密码锁屏的超时/过渡中止复查一次尾帧是否已解盾亮屏。
        if failure.reason != .passwordLocked && failure.reason != .wakeAbortedPasswordLocked {
            let afterSnap = readScreenLockSleepSnapshot()
            if !afterSnap.screenLocked && !afterSnap.displayAsleep, let mw = getMainWindow(axApp) {
                _ = acquireDisplaySleepAssertionIfNeeded()
                return .window(mw)
            }
        }
        releaseDisplaySleepAssertion()
        return .failed(failure)
    }
}

/// 便捷封装：优先直接取主窗口；拿不到且处于免密护盾或显示器休眠时走安全唤醒。
func getMainWindowWithSafeWake(_ axApp: AXUIElement) -> AXUIElement? {
    if case .window(let mw) = getMainWindowWithSafeWakeDetailed(axApp) {
        return mw
    }
    return nil
}

func mainWindowUnavailableError(_ fallback: String, context: MainWindowFailureContext? = nil) -> String {
    let ctx = context ?? snapshotFailureContext()
    let snap = ctx.snapshot
    let stateText = snap.keybagLockState.map { String($0) } ?? "nil"
    switch ctx.reason {
    case .passwordLocked:
        let detail = ctx.detail ?? snap.definitivePasswordLockDetail ?? snap.indeterminateDetail ?? "Keybag 处于需密码状态"
        return "\(fallback)（macOS 当前处于真密码锁屏状态，keybag_lock_state=\(stateText)，\(detail)，已跳过自动唤醒；请解锁屏幕后重试）"
    case .wakeAbortedPasswordLocked:
        let detail = ctx.detail ?? snap.definitivePasswordLockDetail ?? "Keybag 处于需密码状态"
        return "\(fallback)（macOS 安全唤醒中途检测到真密码锁屏，keybag_lock_state=\(stateText)，\(detail)，已立即中止唤醒；请解锁屏幕后重试）"
    case .wakeAbortedIndeterminate:
        let detail = ctx.detail ?? snap.indeterminateDetail ?? "无法确认宽限状态"
        return "\(fallback)（macOS 免密唤醒过渡期连续无法确认锁屏宽限状态，keybag_lock_state=\(stateText)，\(detail)，已按 fail-safe 中止唤醒；请轻触屏幕或解锁后重试）"
    case .wakeTimeoutScreenLocked:
        return "\(fallback)（macOS 当前处于免密屏保/熄屏护盾态，尝试安全唤醒后仍未恢复；请轻触屏幕或解锁后重试）"
    case .wakeTimeoutDisplayAsleep:
        return "\(fallback)（macOS 显示器当前处于休眠/息屏状态，尝试安全唤醒后仍未亮起；请唤醒屏幕或运行 caffeinate -dimsu 后重试）"
    case .wakeTimeoutNoWindow:
        return "\(fallback)（macOS 屏幕已从息屏/护盾恢复，但 WindowServer 尚未暴露 Gemini 主窗口；请稍后重试或确认 Gemini 主窗口未被关闭）"
    case .noMainWindow:
        if snap.isPasswordRequiredFailSafe {
            let detail = snap.definitivePasswordLockDetail ?? snap.indeterminateDetail ?? "Keybag 处于需密码状态"
            return "\(fallback)（macOS 当前处于真密码锁屏状态，keybag_lock_state=\(stateText)，\(detail)，已跳过自动唤醒；请解锁屏幕后重试）"
        }
        if snap.screenLocked {
            return "\(fallback)（macOS 当前处于免密屏保/熄屏护盾态，尝试安全唤醒后仍未恢复；请轻触屏幕或解锁后重试）"
        }
        if snap.displayAsleep {
            return "\(fallback)（macOS 显示器当前处于休眠/息屏状态，请唤醒屏幕或运行 caffeinate -dimsu 后重试）"
        }
        return fallback
    }
}

func ensureMainWindowDetailed(_ axApp: AXUIElement, app: NSRunningApplication) -> WakeLoopOutcome<AXUIElement> {
    // 入口先读原子锁屏/休眠快照：严禁在锁屏或显示器息屏时凭残留 AX 窗口句柄绕过安全校验与唤醒。
    let entrySnap = readScreenLockSleepSnapshot()
    // 真密码锁屏绝不唤醒、不保活、不 open googlegemini://newchat，快速失败避免误亮屏或产生空草稿。
    if entrySnap.isPasswordRequiredFailSafe {
        return .failed(MainWindowFailureContext(
            reason: .passwordLocked,
            snapshot: entrySnap,
            detail: entrySnap.definitivePasswordLockDetail ?? entrySnap.indeterminateDetail
        ))
    }

    // 最小化、隐藏(⌘H)、压在别的窗口下、桌面最上但非前台四种状态在未锁屏且亮屏时均可直接拿到主窗口（严禁恢复/抬升），并挂上防息屏保活。
    if !entrySnap.screenLocked && !entrySnap.displayAsleep {
        if let mw = getMainWindow(axApp) {
            _ = acquireDisplaySleepAssertionIfNeeded()
            return .window(mw)
        }
    }

    // 免密屏保护盾或显示器休眠时先尝试安全唤醒；若唤醒后仍锁屏、仍休眠或中止，直接返回失败上下文防止盲目建空草稿。
    var wakeFailure: MainWindowFailureContext? = nil
    if entrySnap.screenLocked || entrySnap.displayAsleep {
        switch wakeDisplayAndDismissGraceLockDetailed(axApp) {
        case .window(let mw):
            _ = acquireDisplaySleepAssertionIfNeeded()
            return .window(mw)
        case .failed(let failure):
            if failure.reason != .wakeTimeoutNoWindow {
                if failure.reason != .passwordLocked && failure.reason != .wakeAbortedPasswordLocked {
                    let afterSnap = readScreenLockSleepSnapshot()
                    if !afterSnap.screenLocked && !afterSnap.displayAsleep, let mw = getMainWindow(axApp) {
                        _ = acquireDisplaySleepAssertionIfNeeded()
                        return .window(mw)
                    }
                }
                releaseDisplaySleepAssertion()
                return .failed(failure)
            }
            wakeFailure = failure
        }
    }

    // 建窗前二次守卫：确保不是在锁屏或息屏状态下盲目执行 open googlegemini://newchat，且绝不让旧 wakeFailure 覆盖最新锁屏/息屏状态。
    let preCreateSnap = readScreenLockSleepSnapshot()
    if preCreateSnap.isPasswordRequiredFailSafe {
        releaseDisplaySleepAssertion()
        return .failed(MainWindowFailureContext(
            reason: .passwordLocked,
            snapshot: preCreateSnap,
            detail: preCreateSnap.definitivePasswordLockDetail ?? preCreateSnap.indeterminateDetail
        ))
    }
    if preCreateSnap.screenLocked || preCreateSnap.displayAsleep {
        releaseDisplaySleepAssertion()
        return .failed(MainWindowFailureContext(
            reason: preCreateSnap.screenLocked ? .wakeTimeoutScreenLocked : .wakeTimeoutDisplayAsleep,
            snapshot: preCreateSnap,
            detail: nil
        ))
    }
    _ = acquireDisplaySleepAssertionIfNeeded()

    // 仅在真正完全没有主窗口（如用户 ⌘W 关窗或冷启动未建窗、或被最小化在 Dock）时后台建窗/恢复，并立即把焦点还给原非 Gemini 应用，让 Gemini 留作普通后台窗口（不再最小化）。
    let prevFront = NSWorkspace.shared.frontmostApplication
    var prevNonGemini: NSRunningApplication? = nil
    var prevFocusedEl: AXUIElement? = nil
    if let fm = prevFront,
       fm.bundleIdentifier != kGeminiBundleID,
       fm.processIdentifier != app.processIdentifier,
       !fm.isTerminated {
        prevNonGemini = fm
        let prevAXApp = AXUIElementCreateApplication(fm.processIdentifier)
        if let focusedObj = axAttr(prevAXApp, kAXFocusedUIElementAttribute) {
            prevFocusedEl = (focusedObj as! AXUIElement)
        }
    }
    if app.isHidden {
        _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanFalse)
        usleep(120_000)
    }
    var created = getMainWindow(axApp) != nil
    if !created, let mb = axAttr(axApp, kAXMenuBarAttribute) {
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
    guard let mw = getMainWindow(axApp) else {
        releaseDisplaySleepAssertion()
        let failSnap = readScreenLockSleepSnapshot()
        if let wf = wakeFailure, !failSnap.screenLocked && !failSnap.displayAsleep {
            return .failed(wf)
        }
        return .failed(snapshotFailureContext(failSnap))
    }
    if axBool(mw, kAXMinimizedAttribute) == true {
        _ = AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        _ = waitUntil(timeoutSec: 1.5, intervalMs: 60) { axBool(mw, kAXMinimizedAttribute) != true }
    }
    if let prev = prevNonGemini {
        _ = restorePreviousNonGeminiApp(prev, geminiPID: app.processIdentifier)
        if let foc = prevFocusedEl {
            _ = AXUIElementSetAttributeValue(foc, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
    }
    return .window(getMainWindow(axApp) ?? mw)
}

func ensureMainWindow(_ axApp: AXUIElement, app: NSRunningApplication) -> AXUIElement? {
    if case .window(let mw) = ensureMainWindowDetailed(axApp, app: app) {
        return mw
    }
    return nil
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
    return desc.contains("需要注意")
        || desc.contains("等待确认")
        || desc.contains("需要确认")
        || desc.contains("等待批准")
        || lower.contains("needs attention")
        || lower.contains("action required")
        || lower.contains("waiting for confirmation")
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
    if !isAutomatedTaskConversationTexts(texts) {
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

    // 1. 优先尝试池中已登记、空闲且轮数最少的会话；可视区外则滚动查找并复原滚动位置
    for cid in preferredConvIds {
        if excludedConvIds.contains(cid) {
            continue
        }
        let resolvedItem: SidebarConvItem?
        if let it = byId[cid] {
            resolvedItem = it
        } else {
            let scrolled = findSidebarConversationWithScroll(axApp, convId: cid)
            _ = restoreSidebarScrollPosition(axApp, scrollBefore: scrolled.scrollBefore, didScroll: scrolled.scrolled)
            resolvedItem = scrolled.item
        }
        guard let it = resolvedItem else {
            if !allItems.isEmpty && getMainWindow(axApp) != nil {
                invalidRegistered.append(cid)
            }
            continue
        }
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
        // 每次点击前重新定位该按钮，防止列表重排导致句柄失效；若已登记槽位在可视区外则滚动定位并在本轮结束后复原
        var didScrollForCand = false
        var scrollBeforeForCand: Double? = nil
        defer {
            if didScrollForCand {
                _ = restoreSidebarScrollPosition(axApp, scrollBefore: scrollBeforeForCand, didScroll: true)
            }
        }
        guard var wNow = getMainWindow(axApp) else { continue }
        var foundBtn = axFind(wNow, maxDepth: 16, pred: {
            axString($0, kAXRoleAttribute) == "AXButton" &&
            axString($0, "AXIdentifier") == cand.item.id
        })
        if foundBtn == nil && cand.registered {
            let sr = findSidebarConversationWithScroll(axApp, convId: cand.item.id)
            didScrollForCand = sr.scrolled
            scrollBeforeForCand = sr.scrollBefore
            if let found = sr.item, let wRefreshed = getMainWindow(axApp) {
                wNow = wRefreshed
                foundBtn = found.element
            }
        }
        guard let btnNow = foundBtn else { continue }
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

func startNewTask(_ axApp: AXUIElement, _ mw: AXUIElement) -> Bool {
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
    if !triggered { return false }

    let ready = waitUntil(timeoutSec: kWindowAppearTimeoutSec, intervalMs: 80) {
        guard let curWin = getMainWindow(axApp) else { return false }
        return isInTaskMode(curWin) ||
               axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) != nil
    }
    if !ready { return false }

    guard let curWin = getMainWindow(axApp) else { return false }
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
        if !switched { return false }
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

    return true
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

func selectModelIfNeeded(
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

func withBackgroundFolderMenu<T>(
    _ axApp: AXUIElement,
    _ handler: (AXUIElement, [AXUIElement]) -> (result: T, keepOpenForOpenPanel: Bool)
) -> (ok: Bool, value: T?, error: String?) {
    guard getMainWindow(axApp) != nil else {
        return (false, nil, "未找到 Gemini 主窗口")
    }

    var foundMenu: AXUIElement? = nil
    var items: [AXUIElement] = []
    var activeSem: DispatchSemaphore? = nil
    var sawFolderBtn = false

    for attempt in 0..<2 {
        if attempt > 0 {
            usleep(400_000)
        }
        guard let mw = getMainWindow(axApp) else {
            return (false, nil, "未找到 Gemini 主窗口")
        }
        guard let folderBtn = findFolderButton(mw) else {
            continue
        }
        sawFolderBtn = true

        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            AXUIElementSetMessagingTimeout(folderBtn, kFolderMenuPressTimeoutSec)
            _ = AXUIElementPerformAction(folderBtn, kAXPressAction as CFString)
            sem.signal()
        }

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

        if appeared, foundMenu != nil {
            activeSem = sem
            break
        }
        if let w = getMainWindow(axApp),
           let staleMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            axCancel(staleMenu)
        }
        _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
    }

    if !sawFolderBtn {
        return (false, nil, "未在任务模式界面找到「文件夹」按钮")
    }
    guard let menu = foundMenu, let sem = activeSem else {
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

/// 纯函数：根据原桌面快照计算需要执行的恢复步骤。
/// 派发与删除后 Gemini 窗口留作普通后台窗口（压在其他窗口后面），不再重新最小化或隐藏，只恢复原非 Gemini 前台应用及其键盘焦点。
func computeDesktopRestoreSteps(geminiPrevState: String, hasPrevNonGeminiApp: Bool, hasPrevFocus: Bool) -> [String] {
    var steps: [String] = []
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

func inputAndSendPromptBackground(_ axApp: AXUIElement, prompt: String, skipPostWait: Bool = false) -> (ok: Bool, backupSkipped: Bool, error: String?) {
    guard let mw = getMainWindow(axApp), let ta = findComposerTextArea(mw) else {
        return (false, false, "未找到任务输入框(AXTextArea)")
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
        return (false, false, "后台通过 AXValue 向 Gemini 任务输入框写入提示词失败")
    }

    let hasSend = waitUntil(timeoutSec: kSendEnableTimeoutSec, intervalMs: 60) {
        guard let w = getMainWindow(axApp),
              let sb = findSendButton(w) else {
            return false
        }
        return axBool(sb, kAXEnabledAttribute) ?? false
    }

    guard hasSend,
          let w = getMainWindow(axApp),
          let sendBtn = findSendButton(w) else {
        return (false, false, "未找到可用的发送按钮(send_button)")
    }

    func verifySubmitted(timeout: Double) -> Bool {
        return waitUntil(timeoutSec: timeout, intervalMs: 100) {
            guard let w2 = getMainWindow(axApp) else { return false }
            if findStopButton(w2) != nil {
                return true
            }
            if let ta2 = findComposerTextArea(w2) {
                let v = axString(ta2, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if v.isEmpty { return true }
            } else {
                return true
            }
            return false
        }
    }

    axPress(sendBtn)

    var backupSkipped = false
    if skipPostWait {
        usleep(kSkipPostWaitSettleUs)
        if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
            backupSkipped = true
        }
        _ = verifySubmitted(timeout: kSkipPostWaitQuickVerifySec)
        return (true, backupSkipped, nil)
    }

    usleep(400_000) // 依据: 等待可能出现的备份提示卡片或一次性引导页渲染; 实测: 无弹窗时直接跳过
    if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
        backupSkipped = true
    } else if let wOnb = getMainWindow(axApp),
              let contBtn = axFind(wOnb, maxDepth: 15, pred: { el in
                  guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
                  let id = axString(el, "AXIdentifier")
                  let d = axString(el, kAXDescriptionAttribute)
                  return id == "tab_stop_继续" || id == "tab_stop_Continue" || d == "继续" || d == "Continue"
              }) {
        axPress(contBtn)
        usleep(450_000)
    }

    // 不再二次点击发送：首次点击可能已经发出、只是输入框还没刷新，
    // 再点一次会把同一任务发两遍（实测出现过同一任务进两个对话、输入框残留任务文字）。
    // 这里只把确认等待延长到原来两次的总和；仍未确认时带 MAYBE_SENT 标记报失败，交给上层决定。
    let submitted = verifySubmitted(timeout: kSubmitVerifyHalfTimeoutSec * 2)

    if !submitted {
        return (false, backupSkipped, "后台点击发送按钮后输入框未清空，任务可能已发出（MAYBE_SENT），为避免重复发送不再重试")
    }

    if !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
        backupSkipped = true
    }
    return (true, backupSkipped, nil)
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
        error: "用法: gemini-ax-helper <check|dump|resolve-mount|plan-desktop-restore|connect-folder|prepare-pool-slot|dispatch|dismiss-backup-prompt|conv-status|continue-conv|stop-conv|rename-conv|delete-conv|list-convs> [--dir <路径>] [--mount-dir <路径>] [--conv-id <会话ID>] [--title <标题>] [--prompt <内容>] [--wait-sec <秒>]"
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
    let prio = confirmationButtonPriority(id: btnId, title: btnTitle, desc: btnDesc)
    let matched = prio > 0
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: matched ? "matched" : "not_matched",
        tool_allowed: matched ? "matched" : nil,
        approved_priority: prio
    ))
}

if cmd == "self-test-auto-approve-card" {
    var payloadStr = ""
    var i = 1
    while i < args.count {
        if args[i] == "--payload", i + 1 < args.count {
            payloadStr = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    guard let data = payloadStr.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "self-test-auto-approve-card 需要合法的 --payload JSON"))
    }
    let cardTitle = (obj["card_title"] as? String) ?? ""
    let cardTexts = (obj["card_texts"] as? [String]) ?? []
    let convTexts = (obj["conv_texts"] as? [String]) ?? []
    let rawBtns = (obj["buttons"] as? [[String: Any]]) ?? []
    let buttons = rawBtns.map { b in
        ConfirmationButtonSpec(
            id: (b["id"] as? String) ?? "",
            title: (b["title"] as? String) ?? "",
            desc: (b["desc"] as? String) ?? "",
            enabled: (b["enabled"] as? Bool) ?? true
        )
    }
    let isAuto = isAutomatedTaskConversationTexts(convTexts)
    if let decision = selectBestConfirmationButton(
        cardTitle: cardTitle,
        cardTexts: cardTexts,
        buttons: buttons,
        convTexts: convTexts
    ) {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "approved",
            tool_allowed: decision.toolAllowed,
            approved_card_title: decision.cardTitle,
            approved_card_body: decision.cardBody,
            approved_button: decision.buttonLabel,
            approved_priority: decision.priority,
            automated_session: isAuto
        ))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: isAuto ? "no_matching_button" : "not_automated_session",
        automated_session: isAuto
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

func isDeleteMenuItem(title: String, desc: String) -> Bool {
    func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("…") || s.hasSuffix(".") {
            s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }
    let t = normalize(title)
    let d = normalize(desc)
    let tl = t.lowercased()
    let dl = d.lowercased()
    let exactZh: Set<String> = ["删除", "删除对话", "删除此对话"]
    let exactEn: Set<String> = ["delete", "delete chat", "delete conversation", "delete this conversation"]
    return exactZh.contains(t) || exactZh.contains(d) || exactEn.contains(tl) || exactEn.contains(dl)
}

func isDeleteDialog(texts: [String]) -> Bool {
    for raw in texts {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { continue }
        let lower = s.lowercased()
        if s.contains("删除") || lower.contains("delete") {
            return true
        }
    }
    return false
}

func isDeleteConfirmButton(id: String, title: String, desc: String, enabled: Bool?) -> Bool {
    if enabled == false { return false }
    let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines)
    let idLower = idTrim.lowercased()
    if idLower == "action-button-2" || idLower == "cancelbutton" ||
       idTrim == "tab_stop_取消" || idLower == "tab_stop_cancel" {
        return false
    }
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let tl = t.lowercased()
    let dl = d.lowercased()
    let cancelLabels: Set<String> = ["取消", "关闭", "否", "不删除", "cancel", "close", "no", "dismiss", "keep"]
    if cancelLabels.contains(t) || cancelLabels.contains(d) || cancelLabels.contains(tl) || cancelLabels.contains(dl) {
        return false
    }
    if idTrim == "tab_stop_删除" || idLower == "tab_stop_delete" {
        return true
    }
    let exactZh: Set<String> = ["删除", "确认删除", "删除对话"]
    let exactEn: Set<String> = ["delete", "confirm delete", "delete chat", "delete conversation"]
    return exactZh.contains(t) || exactZh.contains(d) || exactEn.contains(tl) || exactEn.contains(dl)
}

func isMatchingDeleteContextMenu(
    menuId: String,
    hasDeleteItem: Bool,
    frameWidth: Double,
    targetConvId: String,
    inTargetCell: Bool
) -> Bool {
    guard hasDeleteItem else { return false }
    if inTargetCell {
        if !menuId.isEmpty && menuId != targetConvId { return false }
        return true
    }
    if menuId == targetConvId { return true }
    return frameWidth > 0
}

if cmd == "self-test-delete-fixture" {
    var mode = ""
    var btnId = ""
    var btnTitle = ""
    var btnDesc = ""
    var btnEnabled: Bool? = nil
    var dialogTexts: [String] = []
    var i = 1
    while i < args.count {
        if args[i] == "--mode", i + 1 < args.count {
            mode = args[i + 1]; i += 2
        } else if args[i] == "--id", i + 1 < args.count {
            btnId = args[i + 1]; i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            btnTitle = args[i + 1]; i += 2
        } else if args[i] == "--desc", i + 1 < args.count {
            btnDesc = args[i + 1]; i += 2
        } else if args[i] == "--enabled", i + 1 < args.count {
            btnEnabled = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else if args[i] == "--text", i + 1 < args.count {
            dialogTexts.append(args[i + 1]); i += 2
        } else {
            i += 1
        }
    }
    if mode.isEmpty {
        var failures: [String] = []
        func expect(_ name: String, _ actual: Bool, _ expected: Bool) {
            if actual != expected {
                failures.append("\(name): expected \(expected), got \(actual)")
            }
        }
        // 菜单项匹配（中英文正例与反例）
        expect("menu_zh_delete", isDeleteMenuItem(title: "删除", desc: ""), true)
        expect("menu_zh_delete_desc", isDeleteMenuItem(title: "", desc: "删除"), true)
        expect("menu_en_delete", isDeleteMenuItem(title: "Delete", desc: ""), true)
        expect("menu_en_delete_chat", isDeleteMenuItem(title: "Delete chat", desc: ""), true)
        expect("menu_reject_rename", isDeleteMenuItem(title: "重命名", desc: "Rename"), false)
        expect("menu_reject_pin", isDeleteMenuItem(title: "固定", desc: "Pin"), false)
        expect("menu_reject_share", isDeleteMenuItem(title: "分享对话", desc: "Share"), false)
        expect("menu_reject_cancel", isDeleteMenuItem(title: "取消", desc: "Cancel"), false)

        // 确认删除按钮匹配（中英文正例与绝不误点取消反例）
        expect("confirm_zh_action1", isDeleteConfirmButton(id: "action-button-1", title: "", desc: "删除", enabled: true), true)
        expect("confirm_en_action1", isDeleteConfirmButton(id: "action-button-1", title: "", desc: "Delete", enabled: true), true)
        expect("confirm_tab_stop_zh", isDeleteConfirmButton(id: "tab_stop_删除", title: "", desc: "", enabled: true), true)
        expect("confirm_tab_stop_en", isDeleteConfirmButton(id: "tab_stop_delete", title: "", desc: "", enabled: true), true)
        expect("confirm_reject_cancel_zh", isDeleteConfirmButton(id: "action-button-2", title: "", desc: "取消", enabled: true), false)
        expect("confirm_reject_cancel_en", isDeleteConfirmButton(id: "action-button-2", title: "", desc: "Cancel", enabled: true), false)
        expect("confirm_reject_action2_even_delete_label", isDeleteConfirmButton(id: "action-button-2", title: "删除", desc: "删除", enabled: true), false)
        expect("confirm_reject_action1_cancel", isDeleteConfirmButton(id: "action-button-1", title: "", desc: "取消", enabled: true), false)
        expect("confirm_reject_action1_allow", isDeleteConfirmButton(id: "action-button-1", title: "", desc: "允许", enabled: true), false)
        expect("confirm_reject_disabled", isDeleteConfirmButton(id: "action-button-1", title: "", desc: "删除", enabled: false), false)

        // 删除确认弹窗文案匹配
        expect("dialog_zh", isDeleteDialog(texts: ["要删除此对话吗？"]), true)
        expect("dialog_en", isDeleteDialog(texts: ["Delete this conversation?"]), true)
        expect("dialog_reject_rename", isDeleteDialog(texts: ["重命名对话"]), false)
        expect("dialog_reject_empty", isDeleteDialog(texts: ["", "   "]), false)

        if failures.isEmpty {
            emitAndExit(JSONResult(
                ok: true,
                code: 0,
                message: "self-test-delete-fixture: 22/22 passed",
                deleted: true
            ))
        } else {
            emitAndExit(JSONResult(
                ok: false,
                code: 14,
                error: "self-test-delete-fixture failed: " + failures.joined(separator: "; "),
                deleted: false
            ))
        }
    }
    let matched: Bool
    if mode == "menu" {
        matched = isDeleteMenuItem(title: btnTitle, desc: btnDesc)
    } else if mode == "confirm" {
        matched = isDeleteConfirmButton(id: btnId, title: btnTitle, desc: btnDesc, enabled: btnEnabled)
    } else if mode == "dialog" {
        matched = isDeleteDialog(texts: dialogTexts)
    } else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "未知 self-test-delete-fixture mode: \(mode)", deleted: false))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: matched ? "matched" : "not_matched",
        deleted: matched
    ))
}

if cmd == "self-test-wake-transition" {
    struct WakeTestFrame: Decodable {
        let screen_locked: Bool
        let display_asleep: Bool
        let lock_ui_showing: Bool?
        let keybag_lock_state: Int32?
        let screen_locked_time: Double?
        let screen_saver_running: Bool
        let has_window: Bool
        let timestamp: Double
    }
    var framesRaw = ""
    var timeoutSec = kWakePollTimeoutSec
    var debounceSec = kWakeTransientIndeterminateMaxSec
    var fallbackStopSec = kWakeFallbackStopSaverDelaySec
    var i = 1
    while i < args.count {
        if args[i] == "--frames-json", i + 1 < args.count {
            framesRaw = args[i + 1]; i += 2
        } else if args[i] == "--timeout-sec", i + 1 < args.count {
            timeoutSec = Double(args[i + 1]) ?? timeoutSec; i += 2
        } else if args[i] == "--debounce-sec", i + 1 < args.count {
            debounceSec = Double(args[i + 1]) ?? debounceSec; i += 2
        } else if args[i] == "--fallback-stop-sec", i + 1 < args.count {
            fallbackStopSec = Double(args[i + 1]) ?? fallbackStopSec; i += 2
        } else {
            i += 1
        }
    }
    guard let data = framesRaw.data(using: .utf8),
          let frames = try? JSONDecoder().decode([WakeTestFrame].self, from: data),
          !frames.isEmpty else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "self-test-wake-transition 需要非空合法 --frames-json"))
    }
    var idx = 0
    var currentFrame = frames[0]
    var spawnCount = 0
    var stopSaverCount = 0
    var pollSteps = 0
    var abortReleaseCount = 0
    let pollIntervalSec = Double(kWakePollIntervalMs) / 1000.0
    let maxPollSteps = max(frames.count * 4, 256)
    var virtualTs = frames[0].timestamp.isFinite ? frames[0].timestamp : 0.0
    let outcome: WakeLoopOutcome<Bool> = runSafeWakeLoop(
        timeoutSec: timeoutSec,
        fallbackStopSaverDelaySec: fallbackStopSec,
        indeterminateDebounceSec: debounceSec,
        pollIntervalSec: pollIntervalSec,
        maxPollIterations: maxPollSteps,
        readSnapshot: {
            let f: WakeTestFrame
            let ts: Double
            if idx < frames.count {
                f = frames[idx]
                idx += 1
                ts = f.timestamp.isFinite ? f.timestamp : (virtualTs + pollIntervalSec)
                virtualTs = ts
            } else {
                // 帧耗尽后按 pollIntervalSec 单调推进虚拟时钟，确保畸形/未达截止时间输入也能有限步收束而非死循环。
                f = frames[frames.count - 1]
                virtualTs += pollIntervalSec
                ts = virtualTs
            }
            currentFrame = f
            return ScreenLockSleepSnapshot(
                screenLocked: f.screen_locked,
                displayAsleep: f.display_asleep,
                lockUIShowing: f.lock_ui_showing,
                keybagLockState: f.keybag_lock_state,
                screenLockedTime: f.screen_locked_time,
                screenSaverRunning: f.screen_saver_running,
                timestamp: ts
            )
        },
        getWindow: { currentFrame.has_window ? true : nil },
        spawnWake: { spawnCount += 1 },
        stopSaver: { stopSaverCount += 1 },
        sleepStep: { _ in pollSteps += 1 },
        onAbort: { abortReleaseCount += 1 }
    )
    let counters: [String: Double] = [
        "spawn_wake_count": Double(spawnCount),
        "stop_saver_count": Double(stopSaverCount),
        "poll_steps": Double(pollSteps),
        "abort_release_count": Double(abortReleaseCount),
    ]
    switch outcome {
    case .window:
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "wake_ok",
            step_timings_ms: counters,
            screen_locked: currentFrame.screen_locked,
            display_asleep: currentFrame.display_asleep,
            password_required: false,
            keybag_lock_state: currentFrame.keybag_lock_state.map { Int($0) } ?? -1,
            screen_saver_running: currentFrame.screen_saver_running
        ))
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口", context: failure),
            step_timings_ms: counters,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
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
    let snap = readScreenLockSleepSnapshot()
    let locked = snap.screenLocked
    let asleep = snap.displayAsleep
    let passwordRequired = snap.isPasswordRequiredFailSafe
    let keybagLockState = snap.keybagLockState.map { Int($0) } ?? -1
    let graceRemainingSec = snap.graceRemainingSec
    let screenSaverRunning = snap.screenSaverRunning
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
    let mw: AXUIElement
    switch getMainWindowWithSafeWakeDetailed(axApp) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未找到 Gemini 主窗口", context: failure),
            gemini_running: true,
            composer_ready: false,
            composer_has_draft: false,
            composer_draft_len: 0,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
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
    let mw: AXUIElement
    switch ensureMainWindowDetailed(axApp, app: app) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        let errMsg = mainWindowUnavailableError("未找到 Gemini 主窗口", context: failure)
        let kbState = failure.snapshot.keybagLockState.map { Int($0) } ?? -1
        fputs("\(errMsg) [window_unavailable_reason=\(failure.reason.rawValue), screen_locked=\(failure.snapshot.screenLocked), display_asleep=\(failure.snapshot.displayAsleep), password_required=\(failure.snapshot.isPasswordRequiredFailSafe), keybag_lock_state=\(kbState)]\n", stderr)
        releaseDisplaySleepAssertion()
        exit(11)
    }
    dumpAXTree(mw, depth: 0, maxDepth: 18)
    releaseDisplaySleepAssertion()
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

    // 零弹窗后台写入 Gemini Connected folders 书签（不弹 NSOpenPanel，不抢前台）
    let addRes = addAuthorizedConnectedFolder(absDir: absDir, activeUserAlias: activeUserAlias)
    if addRes.ok {
        let updatedConnected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
        let mode = addRes.alreadyPresent ? "already_connected" : "connected"
        let msg = addRes.alreadyPresent
            ? "目录已在 Gemini Connected folders 中，无需重复连接"
            : "已自动写入 Gemini Connected folders 书签（零弹窗）；如 Gemini.app 当前在跑，空闲重载后菜单即可生效"
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: msg,
            folder_mode: mode,
            mount_dir: absDir,
            target_dir: absDir,
            foreground_sec: 0.0,
            connected_folders: updatedConnected,
            active_user_alias: activeUserAlias
        ))
    }

    emitAndExit(JSONResult(
        ok: false,
        code: 13,
        error: addRes.error ?? "自动写入 Gemini Connected folders 失败：\(absDir)",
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
    let mw: AXUIElement
    switch ensureMainWindowDetailed(axApp, app: app) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口", context: failure),
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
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
    var forceNew = false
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
        } else if args[i] == "--fresh" || args[i] == "--force-new" {
            forceNew = true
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
    let mw: AXUIElement
    switch ensureMainWindowDetailed(axApp, app: app) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口", context: failure),
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }

    dismissStaleDialogs(axApp)

    var selectedConvId: String? = nil
    var dispatchMode = "reuse"
    var folderMode = (resolvedMount == absDir) ? "exact" : "parent"

    // 默认走纯零弹窗复用已挂载目录的空闲会话，不触发 ConnectedFolderNSMenu；显式 --fresh/--force-new 时跳过复用扫描，强制新开对话
    let reuse: ReuseSelectionOutcome = forceNew
        ? ReuseSelectionOutcome(ok: false, convId: nil, skippedBusyCount: 0, preferredBusyCount: 0, invalidRegisteredConvIds: [], error: nil)
        : selectReusableMountedConversation(
            axApp,
            mountCanonical: resolvedMount,
            preferredConvIds: preferredConvIds,
            excludedConvIds: excludedConvIds
        )
    if !forceNew, reuse.ok, let cid = reuse.convId {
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
        var finalModel = readCurrentModelName(axApp) ?? ""
        var modelChanged = false
        if !targetModel.isEmpty {
            let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
            finalModel = mRes.currentModel
            modelChanged = mRes.changed
            if !mRes.ok {
                emitAndExit(JSONResult(
                    ok: false,
                    code: 14,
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
                    model_tier: finalModel,
                    model_readable: !finalModel.isEmpty,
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
                restore_sec: r.elapsedSec,
                model_tier: finalModel,
                model_readable: !finalModel.isEmpty,
                model_changed: modelChanged
            ))
        }
        var newCid = ""
        _ = waitUntil(timeoutSec: 5.0, intervalMs: 120) {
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
            invalid_convs: reuse.invalidRegisteredConvIds.isEmpty ? nil : reuse.invalidRegisteredConvIds,
            desktop_restored: r.restored,
            gemini_prev_state: snapshot.geminiPrevState,
            restore_steps: r.steps,
            restore_sec: r.elapsedSec,
            model_tier: finalModel,
            model_readable: !finalModel.isEmpty,
            model_changed: modelChanged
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
                code: 14,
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

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: skipPostWait)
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
        invalid_convs: reuse.invalidRegisteredConvIds.isEmpty ? nil : reuse.invalidRegisteredConvIds,
        model_tier: finalModel,
        model_readable: !finalModel.isEmpty,
        model_changed: modelChanged
    ))
}

// 严格限定仅 gemini-app-run 特征会话才可复用或自动放行确认卡，绝不触碰用户普通聊天。
func isAutomatedTaskConversationTexts(_ texts: [String]) -> Bool {
    let joined = texts.joined(separator: "\n")
    return joined.contains(".gemini-task/") ||
        joined.contains("项目工作目录是 ") ||
        joined.contains("[gapp-pool]") ||
        joined.contains("绝对路径 ")
}

// 匹配工具运行确认的完整标题，用于优先提取工具名作为 tool_allowed 展示。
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

struct ConfirmationButtonSpec {
    let id: String
    let title: String
    let desc: String
    let enabled: Bool
}

struct AutoApproveDecision {
    let toolAllowed: String
    let cardTitle: String
    let cardBody: String
    let buttonLabel: String
    let priority: Int
    let buttonIndex: Int
}

func stripConfirmationShortcutSuffix(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let seps: [Character] = ["，", ",", "(", "（"]
    if let idx = trimmed.firstIndex(where: { seps.contains($0) }) {
        return String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return trimmed
}

func isNegativeConfirmationLabel(_ text: String) -> Bool {
    let base = stripConfirmationShortcutSuffix(text).lowercased()
    if base.isEmpty { return false }
    let exactNegatives: Set<String> = [
        "拒绝", "不允许", "不批准", "不运行", "不继续", "不同意", "取消", "否", "跳过", "关闭",
        "deny", "reject", "cancel", "disallow", "decline", "dismiss", "no", "never", "skip", "close", "block", "stop", "abort",
    ]
    if exactNegatives.contains(base) { return true }
    let prefixNegatives = [
        "拒绝", "不允许", "不批准", "不同意", "取消", "don't ", "do not ", "deny ", "reject ", "cancel ", "disallow ",
    ]
    for p in prefixNegatives {
        if base.hasPrefix(p) { return true }
    }
    return false
}

// 按钮优先级：始终允许/Always allow/允许本对话 等「长期允许」类 (200) > 允许/Allow/批准/Approve (120) > 继续/Continue/确认/Confirm/运行/Run/是/Yes (100)
func confirmationButtonPriority(id: String, title: String, desc: String) -> Int {
    var candidates: [String] = []
    for raw in [title, desc] {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { candidates.append(t) }
    }
    let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines)
    if idTrim.hasPrefix("tab_stop_") {
        let stripped = String(idTrim.dropFirst("tab_stop_".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty { candidates.append(stripped) }
    }
    if candidates.isEmpty { return 0 }
    for c in candidates {
        if isNegativeConfirmationLabel(c) { return 0 }
    }

    let persistentZh = [
        "始终允许", "总是允许", "永久允许", "一律允许",
        "允许本对话", "本对话允许", "此对话允许", "允许此对话",
        "在此对话中允许", "本对话中始终允许", "此对话中始终允许",
        "本次对话始终允许", "在此会话中始终允许", "会话期间始终允许",
        "始终批准", "总是批准", "始终信任", "全部允许", "允许全部", "始终授予", "总是授予",
    ]
    let persistentEn = [
        "always allow", "allow always",
        "allow for this conversation", "allow in this conversation",
        "allow for this chat", "allow in this chat",
        "allow for this session", "allow in this session",
        "always approve", "allow all", "always trust", "always run", "always grant",
    ]

    let allowDirectZh: Set<String> = ["允许", "允许访问", "允许一次", "允许本次", "仅此次允许", "本次允许", "批准", "同意", "授予", "授权", "接受"]
    let allowDirectEn: Set<String> = ["allow", "allow access", "allow once", "approve", "grant", "accept"]

    let confirmActionZh: Set<String> = ["继续", "确认", "确定", "运行", "执行", "是"]
    let confirmActionEn: Set<String> = ["continue", "confirm", "run", "yes", "ok", "proceed"]

    var best = 0
    for c in candidates {
        let base = stripConfirmationShortcutSuffix(c)
        let lower = base.lowercased()
        let fullLower = c.lowercased()

        if persistentZh.contains(where: { base.contains($0) || c.contains($0) }) ||
           persistentEn.contains(where: { lower.contains($0) || fullLower.contains($0) }) {
            best = max(best, 200)
            continue
        }
        if allowDirectZh.contains(base) || allowDirectEn.contains(lower) {
            best = max(best, 120)
            continue
        }
        if confirmActionZh.contains(base) || confirmActionEn.contains(lower) {
            best = max(best, 100)
            continue
        }
    }
    return best
}

func isAllowConfirmationButtonLabel(_ text: String) -> Bool {
    return confirmationButtonPriority(id: "", title: text, desc: "") > 0
}

func isAllowConfirmationButton(id: String, title: String, desc: String) -> Bool {
    return confirmationButtonPriority(id: id, title: title, desc: desc) > 0
}

func formatAutoApproveCardBody(title: String, bodyTexts: [String], maxChars: Int = 300) -> String {
    var seen = Set<String>()
    var parts: [String] = []
    let allRaw = [title] + bodyTexts
    for raw in allRaw {
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { continue }
        if seen.insert(cleaned).inserted {
            parts.append(cleaned)
        }
    }
    let joined = parts.joined(separator: " | ")
    if joined.count <= maxChars { return joined }
    return String(joined.prefix(maxChars))
}

func selectBestConfirmationButton(
    cardTitle: String,
    cardTexts: [String],
    buttons: [ConfirmationButtonSpec],
    convTexts: [String]
) -> AutoApproveDecision? {
    // 铁律：仅在 gemini-app-run 特征的自动化任务会话内自动放行，绝不碰用户普通聊天
    guard isAutomatedTaskConversationTexts(convTexts) else { return nil }

    var bestIdx = -1
    var bestPrio = 0
    for (idx, btn) in buttons.enumerated() {
        guard btn.enabled else { continue }
        let prio = confirmationButtonPriority(id: btn.id, title: btn.title, desc: btn.desc)
        if prio > bestPrio {
            bestPrio = prio
            bestIdx = idx
        }
    }
    guard bestIdx >= 0 else { return nil }
    let chosen = buttons[bestIdx]
    let btnLabel: String = {
        let d = chosen.desc.trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty { return d }
        let t = chosen.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if chosen.id.hasPrefix("tab_stop_") {
            return String(chosen.id.dropFirst("tab_stop_".count))
        }
        return chosen.id
    }()
    let resolvedTitle: String = {
        let t = cardTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if let firstTxt = cardTexts.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return firstTxt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "确认卡"
    }()
    let toolName = toolConfirmationName(resolvedTitle) ?? resolvedTitle
    let bodyPreview = formatAutoApproveCardBody(title: resolvedTitle, bodyTexts: cardTexts, maxChars: 300)
    return AutoApproveDecision(
        toolAllowed: toolName,
        cardTitle: resolvedTitle,
        cardBody: bodyPreview,
        buttonLabel: btnLabel,
        priority: bestPrio,
        buttonIndex: bestIdx
    )
}

func isIgnoredChromeButton(_ el: AXUIElement) -> Bool {
    let id = axString(el, kAXIdentifierAttribute)
    let sub = axString(el, kAXSubroleAttribute)
    if sub == "AXCloseButton" || sub == "AXFullScreenButton" || sub == "AXMinimizeButton" {
        return true
    }
    let ignoredPrefixes = [
        "sidebar.", "sidebar_", "chat-input-", "cua_artifact_", "thumb-",
    ]
    if ignoredPrefixes.contains(where: { id.hasPrefix($0) }) {
        return true
    }
    let ignoredExact: Set<String> = [
        "mic_button", "tab_stop_model_selector", "collapse_button", "codeModeSwitcherButton",
        "more_button", "omnichatOverviewButton", "copy-button", "newNotebookButton", "stop_button",
    ]
    return ignoredExact.contains(id)
}

func collectCardTexts(_ card: AXUIElement, maxDepth: Int = 5, depth: Int = 0, out: inout [String]) {
    if depth > maxDepth { return }
    let role = axString(card, kAXRoleAttribute)
    if role == "AXOutline" { return }
    if role == "AXHeading" || role == "AXStaticText" {
        let t = axString(card, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let d = axString(card, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let v = axString(card, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        for s in [t, d, v] where !s.isEmpty { out.append(s) }
    } else if depth == 0 {
        let d = axString(card, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty { out.append(d) }
    }
    for c in axChildren(card) {
        collectCardTexts(c, maxDepth: maxDepth, depth: depth + 1, out: &out)
    }
}

func allowToolConfirmation(_ window: AXUIElement) -> AutoApproveDecision? {
    // 1) 仅限 gemini-app-run 特征的自动化任务会话，绝不触碰用户普通聊天
    var convTexts: [String] = []
    collectNonSidebarTexts(window, maxDepth: 20, out: &convTexts)
    guard isAutomatedTaskConversationTexts(convTexts) else { return nil }

    // 2) 在会话正文容器内扫描任意确认卡（不再限制标题必须匹配「要运行“X”吗？」）
    let contentRoot = findContentContainer(window) ?? window
    let scanDepth = (contentRoot === window) ? 20 : 18
    var candidateButtons: [AXUIElement] = []
    axFindAll(contentRoot, maxDepth: scanDepth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton",
              axBool(el, kAXEnabledAttribute) == true,
              !isIgnoredChromeButton(el) else { return false }
        return confirmationButtonPriority(
            id: axString(el, kAXIdentifierAttribute),
            title: axString(el, kAXTitleAttribute),
            desc: axString(el, kAXDescriptionAttribute)
        ) > 0
    }, out: &candidateButtons)
    guard !candidateButtons.isEmpty else { return nil }

    // 3) 为每个候选放行按钮向上寻找紧邻的确认卡容器（AXGroup / AXSheet）
    var cards: [AXUIElement] = []
    for btn in candidateButtons {
        var cur = axParent(btn)
        for _ in 0..<3 {
            guard let grp = cur, !CFEqual(grp, window), !CFEqual(grp, contentRoot) else { break }
            let role = axString(grp, kAXRoleAttribute)
            if role != "AXGroup" && role != "AXSheet" {
                cur = axParent(grp)
                continue
            }
            var allBtnsInGrp: [AXUIElement] = []
            axFindAll(grp, maxDepth: 4, pred: { el in
                axString(el, kAXRoleAttribute) == "AXButton" && !isIgnoredChromeButton(el)
            }, out: &allBtnsInGrp)
            let hasNegBtn = allBtnsInGrp.contains { el in
                isNegativeConfirmationLabel(axString(el, kAXTitleAttribute)) ||
                isNegativeConfirmationLabel(axString(el, kAXDescriptionAttribute)) ||
                isNegativeConfirmationLabel(axString(el, kAXIdentifierAttribute).replacingOccurrences(of: "tab_stop_", with: ""))
            }
            var textsInGrp: [String] = []
            collectCardTexts(grp, maxDepth: 4, out: &textsInGrp)
            let isCard = (role == "AXSheet") ||
                         (hasNegBtn && allBtnsInGrp.count <= 8) ||
                         (!textsInGrp.isEmpty && allBtnsInGrp.count <= 6)
            if isCard {
                if !cards.contains(where: { CFEqual($0, grp) }) {
                    cards.append(grp)
                }
                break
            }
            cur = axParent(grp)
        }
    }
    guard let activeCard = cards.last else { return nil }

    // 4) 提取卡片标题、正文与全部可用按钮，按优先级选中最优放行按钮并点击
    var cardBtns: [AXUIElement] = []
    axFindAll(activeCard, maxDepth: 4, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" && !isIgnoredChromeButton(el)
    }, out: &cardBtns)
    let btnSpecs = cardBtns.map { el in
        ConfirmationButtonSpec(
            id: axString(el, kAXIdentifierAttribute),
            title: axString(el, kAXTitleAttribute),
            desc: axString(el, kAXDescriptionAttribute),
            enabled: axBool(el, kAXEnabledAttribute) ?? false
        )
    }

    var headingEl: AXUIElement? = nil
    headingEl = axFind(activeCard, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXHeading" })
    let cardTitle: String = {
        if let h = headingEl {
            for attr in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
                let s = axString(h, attr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return s }
            }
        }
        for attr in [kAXDescriptionAttribute, kAXTitleAttribute] {
            let s = axString(activeCard, attr).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { return s }
        }
        return ""
    }()

    var cardTexts: [String] = []
    if let parentGrp = axParent(activeCard),
       !CFEqual(parentGrp, window),
       !CFEqual(parentGrp, contentRoot),
       axString(parentGrp, kAXRoleAttribute) == "AXGroup" {
        let pDesc = axString(parentGrp, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if !pDesc.isEmpty && pDesc != cardTitle && pDesc.count <= 400 {
            cardTexts.append(pDesc)
        }
    }
    collectCardTexts(activeCard, maxDepth: 4, out: &cardTexts)

    guard let decision = selectBestConfirmationButton(
        cardTitle: cardTitle,
        cardTexts: cardTexts,
        buttons: btnSpecs,
        convTexts: convTexts
    ) else { return nil }

    let targetBtn = cardBtns[decision.buttonIndex]
    return axPress(targetBtn) == .success ? decision : nil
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
    // 真密码锁屏/入口状态未知时禁止触碰侧边栏，同时保持 conv-status 原 ok=true/code=0 契约并附带锁屏/息屏诊断字段。
    let entrySnap = readScreenLockSleepSnapshot()
    if entrySnap.isPasswordRequiredFailSafe {
        let failure = snapshotFailureContext(entrySnap)
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "未能读取 Gemini 主窗口或侧边栏",
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            needs_attention: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    let tSidebar0 = CFAbsoluteTimeGetCurrent()
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "未能读取 Gemini 主窗口或侧边栏",
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            needs_attention: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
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
    var approvalDecision: AutoApproveDecision?
    if needsAttention && allowTool {
        if isSelected {
            if let window = getMainWindow(axApp) {
                approvalDecision = allowToolConfirmation(window)
            }
        } else {
            axPress(item.element)
            let selected = waitUntil(timeoutSec: kConvSwitchTimeoutSec) {
                guard let window = getMainWindow(axApp),
                      let current = findSidebarConversationById(window, convId: convId) else { return false }
                let state = isElementOrRowSelected(current.element)
                return state.btnSelected || state.btnValueSelected || state.parentRowSelected
            }
            if selected {
                usleep(150_000)
                _ = waitUntil(timeoutSec: 0.6, intervalMs: 120) {
                    guard let window = getMainWindow(axApp) else { return false }
                    approvalDecision = allowToolConfirmation(window)
                    return approvalDecision != nil
                }
            }
        }
        if approvalDecision != nil {
            needsAttention = false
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
        message: approvalDecision != nil ? "已自动允许工具确认(会话进行中)" : (needsAttention ? "会话需要注意(等待确认)" : (inProgress ? "会话进行中" : "会话已停止")),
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
        tool_allowed: approvalDecision?.toolAllowed,
        approved_card_title: approvalDecision?.cardTitle,
        approved_card_body: approvalDecision?.cardBody,
        approved_button: approvalDecision?.buttonLabel,
        approved_priority: approvalDecision?.priority,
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
    // 先走统一安全窗口获取与 fail-safe 校验：真密码锁屏或唤醒失败时立刻 code=11 早退，严禁继续操作侧边栏。
    switch getMainWindowWithSafeWakeDetailed(axApp) {
    case .window:
        break
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法续跑", context: failure),
            conv_id: convId,
            continued: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法续跑", context: failure),
            conv_id: convId,
            continued: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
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
        let failure = snapshotFailureContext()
        finishContinue(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("切换会话后主窗口句柄失效", context: failure),
            conv_id: convId,
            continued: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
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
                code: 14,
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

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt)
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
    // 先走统一安全窗口获取与 fail-safe 校验：真密码锁屏或唤醒失败时立刻 code=11 早退，严禁继续操作侧边栏。
    switch getMainWindowWithSafeWakeDetailed(axApp) {
    case .window:
        break
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法停止会话", context: failure),
            conv_id: convId,
            stopped: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法停止会话", context: failure),
            conv_id: convId,
            stopped: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    func finishStop(_ res: JSONResult) -> Never {
        var out = res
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
        let failure = snapshotFailureContext()
        finishStop(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("切换会话后主窗口句柄失效", context: failure),
            conv_id: convId,
            conv_found: true,
            stopped: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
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
    // 先尝试安全唤醒与 fail-safe 校验：真密码锁屏或唤醒失败时立刻 code=11 早退，严禁继续操作侧边栏；
    // 拿到主窗口后再校验最小化，防止免密护盾解除后暴露出的最小化窗口绕过 AXSheet 保护直接触发重命名。
    let mwPre: AXUIElement
    switch getMainWindowWithSafeWakeDetailed(axApp) {
    case .window(let win):
        mwPre = win
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法重命名会话", context: failure),
            conv_id: convId,
            renamed: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    if axBool(mwPre, kAXMinimizedAttribute) == true {
        emitAndExit(JSONResult(
            ok: false,
            code: 14,
            error: "Gemini.app 当前处于最小化或隐藏状态，跳过重命名以避免 macOS 滞后弹出 AXSheet（保持普通后台窗口即可正常静默重命名）",
            conv_id: convId,
            renamed: false
        ))
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法重命名会话", context: failure),
            conv_id: convId,
            renamed: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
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
    if case .failed(let failure) = getMainWindowWithSafeWakeDetailed(axApp) {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口，无法读取模型档位", context: failure),
            model_readable: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    if let name = readCurrentModelName(axApp) {
        emitAndExit(JSONResult(ok: true, code: 0, message: "读取到模型档位控件", model_tier: name, model_readable: true))
    }
    emitAndExit(JSONResult(ok: true, code: 0, message: "AX 树未暴露模型/思考档位控件，读不到", model_readable: false))
}

if cmd == "find-task-conv" {
    var taskId = ""
    var maxScan = 6
    var i = 1
    while i < args.count {
        if args[i] == "--task-id", i + 1 < args.count {
            taskId = args[i + 1]
            i += 2
        } else if args[i] == "--max-scan", i + 1 < args.count {
            if let v = Int(args[i + 1]), v > 0 { maxScan = min(v, 20) }
            i += 2
        } else if args[i] == "--mount-dir", i + 1 < args.count {
            i += 2
        } else {
            i += 1
        }
    }
    if taskId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "find-task-conv 需要 --task-id 参数"))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "Gemini.app 未运行",
            gemini_running: false,
            conv_found: false,
            in_progress: false,
            needs_attention: false
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let entrySnap = readScreenLockSleepSnapshot()
    if entrySnap.isPasswordRequiredFailSafe {
        let failure = snapshotFailureContext(entrySnap)
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "未能读取 Gemini 主窗口或侧边栏",
            gemini_running: true,
            conv_found: false,
            in_progress: false,
            needs_attention: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }
    guard ensureSidebarVisible(axApp), let mw = getMainWindow(axApp) else {
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "未能读取 Gemini 主窗口或侧边栏",
            gemini_running: true,
            conv_found: false,
            in_progress: false,
            needs_attention: false,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue
        ))
    }

    let items = listSidebarConversations(mw)
    var selectedItem: SidebarConvItem? = nil
    for it in items {
        let sel = isElementOrRowSelected(it.element)
        if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
            selectedItem = it
            break
        }
    }

    let taskPathMarker = ".gemini-task/\(taskId)/"
    func bodyMatchesTaskId(_ text: String) -> Bool {
        if text.contains(taskPathMarker) { return true }
        var searchStart = text.startIndex
        while let range = text.range(of: taskId, range: searchStart..<text.endIndex) {
            let afterOk: Bool = {
                if range.upperBound == text.endIndex { return true }
                let ch = text[range.upperBound]
                return !(ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
            }()
            if afterOk { return true }
            searchStart = range.upperBound
        }
        return false
    }

    // 1) 零点击优先检查当前已打开会话正文
    var curTexts: [String] = []
    collectNonSidebarTexts(mw, maxDepth: 20, out: &curTexts)
    if bodyMatchesTaskId(curTexts.joined(separator: "\n")) {
        if let hit = selectedItem ?? items.first {
            let busyNow = isSidebarItemBusy(hit.desc) || (findStopButton(mw) != nil)
            emitAndExit(JSONResult(
                ok: true,
                code: 0,
                message: "在当前会话正文命中 task_id",
                gemini_running: true,
                conv_id: hit.id,
                conv_found: true,
                in_progress: busyNow,
                needs_attention: isSidebarItemNeedsAttention(hit.desc),
                sidebar_desc: hit.desc
            ))
        }
    }

    // 2) 零点击检查侧栏标题/描述是否直接含 task_id
    for it in items.prefix(maxScan) {
        if bodyMatchesTaskId(it.desc) {
            emitAndExit(JSONResult(
                ok: true,
                code: 0,
                message: "在侧边栏标题命中 task_id",
                gemini_running: true,
                conv_id: it.id,
                conv_found: true,
                in_progress: isSidebarItemBusy(it.desc),
                needs_attention: isSidebarItemNeedsAttention(it.desc),
                sidebar_desc: it.desc
            ))
        }
    }

    // 3) 优先扫描正在运行及最新前 maxScan 条会话正文
    var ordered: [SidebarConvItem] = []
    var seenIds: Set<String> = []
    if let sel = selectedItem { seenIds.insert(sel.id) }
    for it in items where isSidebarItemBusy(it.desc) {
        if ordered.count >= maxScan { break }
        if seenIds.insert(it.id).inserted { ordered.append(it) }
    }
    for it in items {
        if ordered.count >= maxScan { break }
        if seenIds.insert(it.id).inserted { ordered.append(it) }
    }

    for cand in ordered {
        _ = axPress(cand.element)
        _ = waitUntil(timeoutSec: 0.6, intervalMs: 80) {
            guard let w2 = getMainWindow(axApp),
                  let fresh = findSidebarConversationById(w2, convId: cand.id) else { return false }
            let sel = isElementOrRowSelected(fresh.element)
            return sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
        }
        if let w2 = getMainWindow(axApp) {
            var bodyTexts: [String] = []
            collectNonSidebarTexts(w2, maxDepth: 20, out: &bodyTexts)
            if bodyMatchesTaskId(bodyTexts.joined(separator: "\n")) {
                let busyNow = isSidebarItemBusy(cand.desc) || (findStopButton(w2) != nil)
                emitAndExit(JSONResult(
                    ok: true,
                    code: 0,
                    message: "在侧边栏会话正文命中 task_id",
                    gemini_running: true,
                    conv_id: cand.id,
                    conv_found: true,
                    in_progress: busyNow,
                    needs_attention: isSidebarItemNeedsAttention(cand.desc),
                    sidebar_desc: cand.desc
                ))
            }
        }
    }

    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "侧边栏近期会话未发现该 task_id",
        gemini_running: true,
        conv_found: false,
        in_progress: false,
        needs_attention: false
    ))
}

func captureDesktopSnapshotWithoutWindow(app: NSRunningApplication) -> DesktopSnapshot {
    let frontmost = NSWorkspace.shared.frontmostApplication
    let geminiState: String
    if app.isHidden {
        geminiState = "hidden"
    } else if frontmost?.bundleIdentifier == kGeminiBundleID || frontmost?.processIdentifier == app.processIdentifier {
        geminiState = "front"
    } else {
        geminiState = "minimized"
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

/// 确保当前 Space 上的 Gemini 主窗口处于普通后台可见状态（非隐藏、非最小化）。
/// 严禁在找不到当前 Space 窗口时点击「打开应用」或 `open`（那会触发 macOS 跨全屏 Space 左右来回切换画面）。
func ensureBackgroundWindowForSilentAction(
    _ axApp: AXUIElement,
    app: NSRunningApplication
) -> (outcome: WakeLoopOutcome<AXUIElement>, snapshot: DesktopSnapshot) {
    let snap: DesktopSnapshot
    if let existing = getMainWindow(axApp) {
        snap = captureDesktopSnapshot(app: app, axApp: axApp, mw: existing)
    } else {
        snap = captureDesktopSnapshotWithoutWindow(app: app)
    }

    var changedWindowState = false
    if app.isHidden {
        _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanFalse)
        changedWindowState = true
        usleep(120_000)
    }

    let winOutcome: WakeLoopOutcome<AXUIElement>
    switch getMainWindowWithSafeWakeDetailed(axApp) {
    case .window(let win):
        if axBool(win, kAXMinimizedAttribute) == true {
            _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            changedWindowState = true
            _ = waitUntil(timeoutSec: 1.5, intervalMs: 60) { axBool(win, kAXMinimizedAttribute) != true }
        }
        winOutcome = .window(win)
    case .failed(let failure):
        // 不再调用 ensureMainWindowDetailed / 打开应用，避免跨 Space 来回切换画面
        winOutcome = .failed(failure)
    }

    if changedWindowState {
        _ = restoreDesktopAfterFolderMenu(snapshot: snap, app: app, axApp: axApp)
    }
    return (winOutcome, snap)
}

if cmd == "delete-conv" {
    var convId = ""
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    convId = convId.trimmingCharacters(in: .whitespacesAndNewlines)
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "delete-conv 需要 --conv-id 参数", deleted: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法删除会话", conv_id: convId, deleted: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let bgPrep = ensureBackgroundWindowForSilentAction(axApp, app: app)
    let deleteSnap = bgPrep.snapshot
    switch bgPrep.outcome {
    case .window(_):
        break
    case .failed(let failure):
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法删除会话", context: failure),
            prev_app: deleteSnap.prevAppName,
            conv_id: convId,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue,
            deleted: false
        ))
    }
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let r = restoreDesktopAfterFolderMenu(snapshot: deleteSnap, app: app, axApp: axApp)
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法删除会话", context: failure),
            prev_app: deleteSnap.prevAppName,
            conv_id: convId,
            desktop_restored: r.restored,
            gemini_prev_state: deleteSnap.geminiPrevState,
            restore_steps: r.steps,
            restore_sec: r.elapsedSec,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue,
            deleted: false
        ))
    }
    dismissStaleDialogs(axApp)
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    var postVerifyScrolled = false
    func finishDelete(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled || postVerifyScrolled)
        let currentFrontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let needRestore = (deleteSnap.prevNonGeminiApp != nil && currentFrontPID != deleteSnap.prevNonGeminiApp?.processIdentifier)
        let r: (restored: Bool, steps: [String], elapsedSec: Double) = needRestore
            ? restoreDesktopAfterFolderMenu(snapshot: deleteSnap, app: app, axApp: axApp)
            : (true, [], 0.0)
        out.sidebar_scrolled = search.scrolled || postVerifyScrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        out.prev_app = deleteSnap.prevAppName
        out.desktop_restored = r.restored
        out.gemini_prev_state = deleteSnap.geminiPrevState
        out.restore_steps = r.steps
        out.restore_sec = r.elapsedSec
        emitAndExit(out)
    }
    guard let foundItem = search.item else {
        finishDelete(JSONResult(
            ok: false,
            code: 13,
            error: "侧边栏未找到会话 \(convId)，已不存在或无法定位",
            conv_id: convId,
            conv_found: false,
            deleted: false
        ))
    }
    let btnNow = foundItem.element
    let descNow = axString(btnNow, kAXDescriptionAttribute)
    let needsAttention = isSidebarItemNeedsAttention(descNow)
    let sidebarBusy = isSidebarItemBusy(descNow)
    let sel = isElementOrRowSelected(btnNow)
    let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
    let mwNow = getMainWindow(axApp)
    let stopRoot = mwNow.flatMap { findContentContainer($0) } ?? mwNow
    let stopDepth = (mwNow != nil && stopRoot === mwNow!) ? 18 : 14
    let hasStop = (isSelected && stopRoot != nil) ? (axFind(stopRoot!, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil) : false
    let inProgress = sidebarBusy || hasStop
    if inProgress || needsAttention {
        finishDelete(JSONResult(
            ok: false,
            code: 14,
            error: "会话正在进行中或需要注意，拒绝删除",
            conv_id: convId,
            conv_found: true,
            in_progress: inProgress,
            needs_attention: needsAttention,
            sidebar_busy: sidebarBusy,
            has_stop_button: hasStop,
            sidebar_desc: descNow,
            deleted: false
        ))
    }

    func findDeleteMenuItem(_ menu: AXUIElement) -> AXUIElement? {
        var items: [AXUIElement] = []
        axFindAll(menu, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &items)
        for it in items {
            let t = axString(it, kAXTitleAttribute)
            let d = axString(it, kAXDescriptionAttribute)
            if isDeleteMenuItem(title: t, desc: d) {
                return it
            }
        }
        return nil
    }

    func findOpenDeleteContextMenu() -> AXUIElement? {
        if let parent = axParent(btnNow) {
            for child in axChildren(parent) {
                if axString(child, kAXRoleAttribute) == "AXMenu" {
                    let mid = axString(child, "AXIdentifier")
                    let hasDel = findDeleteMenuItem(child) != nil
                    let fw = Double(axFrame(child)?.size.width ?? 0)
                    if isMatchingDeleteContextMenu(
                        menuId: mid,
                        hasDeleteItem: hasDel,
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
                let hasDel = findDeleteMenuItem(m) != nil
                let fw = Double(axFrame(m)?.size.width ?? 0)
                if isMatchingDeleteContextMenu(
                    menuId: mid,
                    hasDeleteItem: hasDel,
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
                let hasDel = findDeleteMenuItem(child) != nil
                let fw = Double(axFrame(child)?.size.width ?? 0)
                if isMatchingDeleteContextMenu(
                    menuId: mid,
                    hasDeleteItem: hasDel,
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
                let hasDel = findDeleteMenuItem(m) != nil
                let fw = Double(axFrame(m)?.size.width ?? 0)
                if isMatchingDeleteContextMenu(
                    menuId: mid,
                    hasDeleteItem: hasDel,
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

    func findSidebarMoreButtonForDelete(_ convBtn: AXUIElement) -> AXUIElement? {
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

    func triggerShowMenuAsync(_ target: AXUIElement) -> DispatchSemaphore {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            AXUIElementSetMessagingTimeout(target, 3.0)
            _ = AXUIElementPerformAction(target, kAXShowMenuAction as CFString)
            sem.signal()
        }
        return sem
    }

    var openedMenu: AXUIElement? = nil
    var showMenuSem: DispatchSemaphore? = nil
    if let moreBtn = findSidebarMoreButtonForDelete(btnNow) {
        _ = axPress(moreBtn)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenDeleteContextMenu()
            return openedMenu != nil
        }
    }
    if openedMenu == nil {
        let sem = triggerShowMenuAsync(btnNow)
        showMenuSem = sem
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenDeleteContextMenu()
            return openedMenu != nil
        }
        if openedMenu == nil {
            _ = sem.wait(timeout: .now() + 0.5)
        }
    }
    if openedMenu == nil, let parent = axParent(btnNow) {
        let sem = triggerShowMenuAsync(parent)
        showMenuSem = sem
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenDeleteContextMenu()
            return openedMenu != nil
        }
        if openedMenu == nil {
            _ = sem.wait(timeout: .now() + 0.5)
        }
    }

    guard let menu = openedMenu else {
        finishDelete(JSONResult(
            ok: false,
            code: 14,
            error: "未能打开侧边栏会话菜单（未找到更多菜单按钮且 AXShowMenu 未弹出包含删除项的菜单）",
            conv_id: convId,
            conv_found: true,
            deleted: false
        ))
    }
    guard let deleteItem = findDeleteMenuItem(menu) else {
        _ = axCancel(menu)
        finishDelete(JSONResult(
            ok: false,
            code: 14,
            error: "侧边栏会话菜单未找到「删除/Delete」菜单项，已取消不盲点",
            conv_id: convId,
            conv_found: true,
            deleted: false
        ))
    }

    let pressDeleteErr = axPress(deleteItem)
    if let sem = showMenuSem {
        _ = sem.wait(timeout: .now() + 0.5)
    }
    if pressDeleteErr != .success && pressDeleteErr != .cannotComplete && pressDeleteErr != .notImplemented {
        _ = axCancel(menu)
        finishDelete(JSONResult(
            ok: false,
            code: 14,
            error: "点击删除菜单项失败（AXError \(pressDeleteErr.rawValue)）",
            conv_id: convId,
            conv_found: true,
            deleted: false
        ))
    }

    func findDeleteSheetOrDialog() -> AXUIElement? {
        if let mw = getMainWindow(axApp),
           let sheet = axFind(mw, maxDepth: kRenameMenuScanDepth, pred: {
               let r = axString($0, kAXRoleAttribute)
               return r == "AXSheet" || r == "AXDialog"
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

    func collectDeleteDialogTexts(_ dialog: AXUIElement) -> [String] {
        var texts: [String] = []
        let dTitle = axString(dialog, kAXTitleAttribute)
        let dDesc = axString(dialog, kAXDescriptionAttribute)
        if !dTitle.isEmpty { texts.append(dTitle) }
        if !dDesc.isEmpty { texts.append(dDesc) }
        var nodes: [AXUIElement] = []
        axFindAll(dialog, maxDepth: kRenameMenuScanDepth, pred: {
            let r = axString($0, kAXRoleAttribute)
            return r == "AXStaticText" || r == "AXHeading"
        }, out: &nodes)
        for n in nodes {
            let v = axString(n, kAXValueAttribute)
            let t = axString(n, kAXTitleAttribute)
            let d = axString(n, kAXDescriptionAttribute)
            if !v.isEmpty { texts.append(v) }
            if !t.isEmpty { texts.append(t) }
            if !d.isEmpty { texts.append(d) }
        }
        return texts
    }

    func findDeleteConfirmButtonInDialog(_ dialog: AXUIElement) -> AXUIElement? {
        var btns: [AXUIElement] = []
        axFindAll(dialog, maxDepth: kRenameMenuScanDepth, pred: {
            axString($0, kAXRoleAttribute) == "AXButton"
        }, out: &btns)
        let matched = btns.filter {
            isDeleteConfirmButton(
                id: axString($0, "AXIdentifier"),
                title: axString($0, kAXTitleAttribute),
                desc: axString($0, kAXDescriptionAttribute),
                enabled: axBool($0, kAXEnabledAttribute)
            )
        }
        if let preferred = matched.first(where: { axString($0, "AXIdentifier") == "action-button-1" }) {
            return preferred
        }
        return matched.first
    }

    func dismissDeleteDialogIfPresent() {
        guard let sheet = findDeleteSheetOrDialog() else { return }
        if let cancelBtn = axFind(sheet, maxDepth: kRenameMenuScanDepth, pred: {
            guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
            let id = axString($0, "AXIdentifier").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let t = axString($0, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let d = axString($0, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if id == "action-button-2" || id == "tab_stop_取消" || id == "tab_stop_cancel" { return true }
            return t == "取消" || t == "cancel" || d == "取消" || d == "cancel"
        }) {
            _ = axPress(cancelBtn)
            return
        }
        _ = axCancel(sheet)
    }

    var confirmBtn: AXUIElement? = nil
    _ = waitUntil(timeoutSec: kDeleteDialogAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
        guard let sheet = findDeleteSheetOrDialog() else { return false }
        let texts = collectDeleteDialogTexts(sheet)
        guard isDeleteDialog(texts: texts) else { return false }
        if let btn = findDeleteConfirmButtonInDialog(sheet) {
            confirmBtn = btn
            return true
        }
        return false
    }

    guard let delConfirmBtn = confirmBtn else {
        dismissDeleteDialogIfPresent()
        finishDelete(JSONResult(
            ok: false,
            code: 14,
            error: "点击删除后未找到有效的删除确认弹窗或确认删除按钮，已取消关闭弹窗",
            conv_id: convId,
            conv_found: true,
            deleted: false
        ))
    }

    let confirmErr = axPress(delConfirmBtn)
    let acceptableConfirmErrors: Set<Int32> = [
        AXError.success.rawValue,
        AXError.cannotComplete.rawValue,
        AXError.invalidUIElement.rawValue,
        AXError.attributeUnsupported.rawValue,
        AXError.actionUnsupported.rawValue,
        AXError.notImplemented.rawValue,
    ]
    if !acceptableConfirmErrors.contains(confirmErr.rawValue) {
        dismissDeleteDialogIfPresent()
        finishDelete(JSONResult(
            ok: false,
            code: 14,
            error: "点击确认删除按钮失败（AXError \(confirmErr.rawValue)）",
            conv_id: convId,
            conv_found: true,
            deleted: false
        ))
    }

    let dialogGoneAndNotVisible = waitUntil(timeoutSec: kDeleteVerifyTimeoutSec, intervalMs: kDeleteVerifyPollIntervalMs) {
        if findDeleteSheetOrDialog() != nil { return false }
        guard let mw = getMainWindow(axApp) else { return false }
        return findSidebarConversationById(mw, convId: convId) == nil
    }
    var stillPresent = true
    if dialogGoneAndNotVisible {
        let verifyScan = findSidebarConversationWithScroll(axApp, convId: convId)
        if verifyScan.scrolled { postVerifyScrolled = true }
        stillPresent = (verifyScan.item != nil)
    } else {
        if let mw = getMainWindow(axApp) {
            stillPresent = (findSidebarConversationById(mw, convId: convId) != nil)
        }
    }

    if dialogGoneAndNotVisible && !stillPresent {
        finishDelete(JSONResult(
            ok: true,
            code: 0,
            message: "已删除会话并确认侧边栏中不再存在",
            conv_id: convId,
            conv_found: true,
            deleted: true,
            still_present: false
        ))
    }
    finishDelete(JSONResult(
        ok: false,
        code: 14,
        error: "点击确认删除后校验未通过（会话仍存在于侧边栏或确认弹窗未关闭）",
        conv_id: convId,
        conv_found: true,
        deleted: false,
        still_present: stillPresent
    ))
}

if cmd == "list-convs" {
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "Gemini.app 未运行",
            gemini_running: false,
            conversations: []
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let entrySnap = readScreenLockSleepSnapshot()
    if entrySnap.isPasswordRequiredFailSafe {
        let failure = snapshotFailureContext(entrySnap)
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "未能读取 Gemini 主窗口或侧边栏",
            gemini_running: true,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue,
            conversations: []
        ))
    }
    guard ensureSidebarVisible(axApp), let mw = getMainWindow(axApp) else {
        let failure = snapshotFailureContext()
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "未能读取 Gemini 主窗口或侧边栏",
            gemini_running: true,
            screen_locked: failure.snapshot.screenLocked,
            display_asleep: failure.snapshot.displayAsleep,
            password_required: failure.snapshot.isPasswordRequiredFailSafe,
            keybag_lock_state: failure.snapshot.keybagLockState.map { Int($0) } ?? -1,
            grace_remaining_sec: failure.snapshot.graceRemainingSec,
            screen_saver_running: failure.snapshot.screenSaverRunning,
            window_unavailable_reason: failure.reason.rawValue,
            conversations: []
        ))
    }
    let scrollBefore = readSidebarScrollPos(mw)
    var seenIds: Set<String> = []
    var summaries: [SidebarConvSummary] = []
    func collectVisible(_ w: AXUIElement) {
        let stopRoot = findContentContainer(w) ?? w
        let stopDepth = (stopRoot === w) ? 18 : 14
        let hasStopOnSelected = axFind(stopRoot, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil
        for item in listSidebarConversations(w) {
            guard item.id.hasPrefix("sidebar.conversation."), seenIds.insert(item.id).inserted else { continue }
            let rawTitle = !item.desc.isEmpty ? item.desc : axString(item.element, kAXTitleAttribute)
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let needsAtt = isSidebarItemNeedsAttention(item.desc)
            let busySidebar = isSidebarItemBusy(item.desc)
            let sel = isElementOrRowSelected(item.element)
            let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
            let inProg = busySidebar || (isSelected && hasStopOnSelected)
            summaries.append(SidebarConvSummary(
                conv_id: item.id,
                title: title,
                in_progress: inProg,
                needs_attention: needsAtt
            ))
        }
    }
    collectVisible(mw)
    var didScroll = false
    if scrollBefore != nil {
        var targets: [Double] = []
        var pos = 0.0
        while pos < 1.0 && targets.count < kSidebarMaxScrollSteps {
            targets.append(pos)
            pos += kSidebarScrollStep
        }
        if targets.count < kSidebarMaxScrollSteps {
            targets.append(1.0)
        }
        for target in targets {
            guard let wNow = getMainWindow(axApp) else { break }
            if !setSidebarScrollPos(wNow, value: target) { break }
            didScroll = true
            usleep(kSidebarScrollSettleUs)
            guard let wAfter = getMainWindow(axApp) else { break }
            collectVisible(wAfter)
        }
    }
    let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: scrollBefore, didScroll: didScroll)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "已扫描侧边栏会话列表（共 \(summaries.count) 条）",
        gemini_running: true,
        sidebar_scrolled: didScroll,
        sidebar_scroll_before: scrollBefore,
        sidebar_scroll_after: scrollAfter,
        conversations: summaries
    ))
}

emitAndExit(JSONResult(ok: false, code: 2, error: "未知子命令：\(cmd)"))
