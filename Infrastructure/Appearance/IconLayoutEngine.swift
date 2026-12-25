// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (Sources/Core/IconLayout.swift & Sources/Core/HomeOrganizerStore.swift).
// Edit only icon slots (buttonBar, iconLists, and folder pages). Never rewrite unrelated plist metadata.
import Foundation

public enum IconLayoutEngine {
    public typealias Layout = [String: Any]
    public static let folderNameLimit = 12
    public static let cellsPerPage = 24
    public static let iconsPerFolderPage = 9

    // MARK: - Bundle ID & Icon Slot Manipulation (from Facet IconLayout)

    public static func validBundleID(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
            }
        }
    }

    /// Only record positions where the original was actually displaced. An app
    /// launched from the App Library alone has no Home Screen slot to restore.
    /// Passing `hideOriginal == nil` removes only the managed clip and restores
    /// the original bundle ID in place if it had been displaced.
    @discardableResult
    public static func update(
        _ layout: inout Layout,
        bundle: String,
        clip: String,
        wasReplaced: Bool,
        hideOriginal: Bool?
    ) -> Bool {
        let hasOriginal = contains(bundle, in: layout)
        var restored = false
        var keptClip = false
        let keepPosition = hideOriginal == true && !hasOriginal
        edit(&layout) { id in
            guard id == clip else {
                return id
            }
            if keepPosition && !keptClip {
                keptClip = true
                return clip
            }
            if wasReplaced && !hasOriginal && !restored && !keepPosition {
                restored = true
                return bundle
            }
            return nil
        }

        guard let hideOriginal else {
            // Restore: the original may appear again.
            removeIgnored(bundle, in: &layout)
            return false
        }
        if hideOriginal {
            // Samae: without `ignored`, SpringBoard re-adds the
            // original app beside its WebClip.
            addIgnored(bundle, in: &layout)
        } else {
            // Showing the original again must un-hide it; leaving a
            // stale `ignored` entry hides it while Apply reports
            // verified.
            removeIgnored(bundle, in: &layout)
        }
        if hideOriginal && hasOriginal {
            edit(&layout) { $0 == bundle ? clip : $0 }
            return true
        }
        if !keptClip {
            var pages = layout["iconLists"] as? [Any] ?? []
            if var last = pages.last as? [Any] {
                last.append(clip)
                pages[pages.count - 1] = last
            } else {
                pages.append([clip])
            }
            layout["iconLists"] = pages
        }
        return hideOriginal && keptClip && wasReplaced
    }

    private static func addIgnored(_ bundle: String, in layout: inout Layout) {
        // Preserve non-string entries: replacing a mixed array would
        // silently un-hide other apps.
        var ignored: [Any]
        if let existing = layout["ignored"] {
            // Non-array existing value: wrap instead of discarding,
            // so other apps are not silently un-hidden.
            ignored = (existing as? [Any]) ?? [existing]
        } else {
            ignored = []
        }
        if !ignored.contains(where: { ($0 as? String) == bundle }) {
            ignored.append(bundle)
            layout["ignored"] = ignored
        }
    }

    private static func removeIgnored(_ bundle: String, in layout: inout Layout) {
        guard var ignored = layout["ignored"] as? [Any] else { return }
        ignored.removeAll { ($0 as? String) == bundle }
        if ignored.isEmpty {
            layout.removeValue(forKey: "ignored")
        } else {
            layout["ignored"] = ignored
        }
    }

    public static func contains(_ id: String, in layout: Layout) -> Bool {
        var copy = layout
        var found = false
        edit(&copy) { value in
            if value == id {
                found = true
            }
            return value
        }
        return found
    }

    private static func edit(_ layout: inout Layout, transform: (String) -> String?) {
        for key in ["buttonBar", "iconLists"] {
            if let slots = layout[key] as? [Any] {
                layout[key] = editSlots(slots, transform: transform)
            }
        }
    }

    private static func editSlots(_ slots: [Any], transform: (String) -> String?) -> [Any] {
        slots.compactMap { slot -> Any? in
            if let id = slot as? String {
                return transform(id)
            }
            if let page = slot as? [Any] {
                return editSlots(page, transform: transform)
            }
            if var folder = slot as? Layout, let pages = folder["iconLists"] as? [Any] {
                folder["iconLists"] = editSlots(pages, transform: transform)
                return folder
            }
            return slot
        }
    }

    // MARK: - Classification, Packing, and Conservation Checks (from Facet HomeOrganizerStore)

    /// Only genuine folders carry `listType == "folder"`. Widget Smart Stacks also carry
    /// `displayName` + inner `iconLists` and must remain atomic widgets.
    public static func isFolder(_ item: Any) -> Bool {
        guard let d = item as? [String: Any] else { return false }
        return (d["listType"] as? String) == "folder"
    }

    public static func isWidget(_ item: Any) -> Bool {
        guard let d = item as? [String: Any] else { return false }
        return !isFolder(d)
    }

    public static func cellSpan(_ item: Any) -> Int {
        guard isWidget(item) else { return 1 }
        let grid = ((item as? [String: Any])?["gridSize"] as? String)?.lowercased() ?? "small"
        if grid.contains("large") { return 16 }
        if grid.contains("medium") { return 8 }
        return 4
    }

    public static func packIntoPages(_ items: [Any], cellsPerPage: Int = cellsPerPage) -> [[Any]] {
        var pages: [[Any]] = []
        var current: [Any] = []
        var used = 0
        for item in items {
            let span = min(cellSpan(item), cellsPerPage)
            if used + span > cellsPerPage && !current.isEmpty {
                pages.append(current)
                current = []
                used = 0
            }
            current.append(item)
            used += span
        }
        if !current.isEmpty {
            pages.append(current)
        }
        return pages
    }

    public static func extractApps(from item: Any) -> [String] {
        if let s = item as? String {
            return [s]
        }
        if let d = item as? [String: Any], isFolder(d), let pages = d["iconLists"] as? [[Any]] {
            return pages.flatMap { page in page.flatMap { extractApps(from: $0) } }
        }
        return []
    }

    public static func widgetCount(in iconLists: [[Any]]) -> Int {
        iconLists.reduce(0) { acc, page in
            acc + page.reduce(0) { $0 + (isWidget($1) ? 1 : 0) }
        }
    }

    public static func allAppMultiset(in dict: [String: Any]) -> [String: Int] {
        var counts: [String: Int] = [:]
        func walk(_ value: Any?) {
            if let s = value as? String {
                counts[s, default: 0] += 1
            } else if let arr = value as? [Any] {
                for item in arr { walk(item) }
            } else if let d = value as? [String: Any] {
                if let sub = d["iconLists"] {
                    walk(sub)
                }
            }
        }
        walk(dict["buttonBar"])
        walk(dict["iconLists"])
        return counts
    }

    public static func multisetDiff(
        before: [String: Int],
        after: [String: Int]
    ) -> (missing: [String: Int], extra: [String: Int]) {
        var missing: [String: Int] = [:]
        var extra: [String: Int] = [:]
        let allKeys = Set(before.keys).union(after.keys)
        for key in allKeys {
            let b = before[key, default: 0]
            let a = after[key, default: 0]
            if b > a {
                missing[key] = b - a
            } else if a > b {
                extra[key] = a - b
            }
        }
        return (missing, extra)
    }

    public static func structureProblem(in iconLists: [[Any]]) -> String? {
        guard !iconLists.isEmpty else { return "empty iconLists" }
        for (pageIndex, page) in iconLists.enumerated() {
            if page.isEmpty {
                return "page \(pageIndex) is empty"
            }
            for item in page {
                if item is String { continue }
                guard let dict = item as? [String: Any] else {
                    return "page \(pageIndex): non-string, non-dict item"
                }
                if isFolder(dict) {
                    guard let innerPages = dict["iconLists"] as? [[Any]], !innerPages.isEmpty else {
                        return "page \(pageIndex): folder without non-empty inner iconLists"
                    }
                    for (innerIndex, innerPage) in innerPages.enumerated() where innerPage.isEmpty {
                        return "page \(pageIndex): folder inner page \(innerIndex) is empty"
                    }
                }
            }
        }
        return nil
    }

    /// Validates that a candidate layout preserves the exact bundle-ID multiset (across Dock + all pages + folders),
    /// preserves exact widget count, and passes structural integrity checks.
    public static func validateConservation(original: [String: Any], candidate: [String: Any]) throws {
        guard let origLists = original["iconLists"] as? [[Any]] else {
            throw AppearanceError.invalidLayoutStructure("original IconState.plist has no iconLists")
        }
        guard let nextLists = candidate["iconLists"] as? [[Any]] else {
            throw AppearanceError.invalidLayoutStructure("candidate IconState.plist has no iconLists")
        }

        let beforeMultiset = allAppMultiset(in: original)
        let afterMultiset = allAppMultiset(in: candidate)
        if beforeMultiset != afterMultiset {
            let diff = multisetDiff(before: beforeMultiset, after: afterMultiset)
            throw AppearanceError.iconMultisetMismatch(missing: diff.missing, extra: diff.extra)
        }

        let beforeWidgets = widgetCount(in: origLists)
        let afterWidgets = widgetCount(in: nextLists)
        guard beforeWidgets == afterWidgets else {
            throw AppearanceError.widgetCountMismatch(expected: beforeWidgets, actual: afterWidgets)
        }

        if let problem = structureProblem(in: nextLists) {
            throw AppearanceError.invalidLayoutStructure(problem)
        }
    }

    public static func makeFolderDict(name: String, bundleIDs: [String]) -> [String: Any] {
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(folderNameLimit))
        var innerPages: [[String]] = []
        var cursor = 0
        while cursor < bundleIDs.count {
            let end = min(cursor + iconsPerFolderPage, bundleIDs.count)
            innerPages.append(Array(bundleIDs[cursor..<end]))
            cursor = end
        }
        return [
            "displayName": cleanName.isEmpty ? "Folder" : cleanName,
            "iconLists": innerPages,
            "listType": "folder"
        ]
    }

    public static func sortFoldersByNameLength(_ folders: [LayoutFolderPlan]) -> [LayoutFolderPlan] {
        folders.enumerated().sorted { lhs, rhs in
            let lc = lhs.element.name.count
            let rc = rhs.element.name.count
            if lc != rc { return lc < rc }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Simulates packed pages for preview without writing to disk.
    public static func simulatePreviewPages(
        plan: LayoutPlan,
        currentPages: [HomePageSummary]
    ) -> [HomePageSummary] {
        let pageMap = Dictionary(uniqueKeysWithValues: currentPages.map { ($0.index, $0) })
        let sortedSelected = plan.selectedPages.sorted().filter { pageMap[$0] != nil }
        guard !sortedSelected.isEmpty else { return [] }

        let dissolving = plan.action == .dissolve || plan.dissolveFolders
        var widgetSlots: [HomePageSlot] = []
        var existingFolderSlots: [HomePageSlot] = []
        for idx in sortedSelected {
            guard let page = pageMap[idx] else { continue }
            for slot in page.slots {
                switch slot {
                case .widget:
                    widgetSlots.append(slot)
                case .folder:
                    if !dissolving {
                        existingFolderSlots.append(slot)
                    }
                case .app:
                    break
                }
            }
        }

        var newFolderSlots: [HomePageSlot] = []
        if plan.action == .group {
            for folder in sortFoldersByNameLength(plan.folders) where !folder.apps.isEmpty {
                newFolderSlots.append(.folder(max(1, min(iconsPerFolderPage, folder.apps.count))))
            }
        }
        let looseSlots = Array(repeating: HomePageSlot.app, count: plan.remainingLoose.count)

        let stream: [HomePageSlot]
        switch plan.action {
        case .group:
            stream = widgetSlots + newFolderSlots + existingFolderSlots + looseSlots
        case .sort, .dissolve:
            stream = widgetSlots + existingFolderSlots + looseSlots
        case .none:
            stream = []
        }

        func span(_ slot: HomePageSlot) -> Int {
            if case .widget(let n) = slot {
                return min(max(n, 1), cellsPerPage)
            }
            return 1
        }

        var pageChunks: [[HomePageSlot]] = []
        var current: [HomePageSlot] = []
        var used = 0
        for slot in stream {
            let s = span(slot)
            if used + s > cellsPerPage && !current.isEmpty {
                pageChunks.append(current)
                current = []
                used = 0
            }
            current.append(slot)
            used += s
        }
        if !current.isEmpty {
            pageChunks.append(current)
        }

        var out: [HomePageSummary] = []
        var pageIdxQueue = sortedSelected
        var extraIdx = (currentPages.map(\.index).max() ?? 0) + 1
        for chunk in pageChunks {
            let idx: Int
            if !pageIdxQueue.isEmpty {
                idx = pageIdxQueue.removeFirst()
            } else {
                idx = extraIdx
                extraIdx += 1
            }
            let appSlots = chunk.reduce(0) { if case .app = $1 { return $0 + 1 }; return $0 }
            let fCount = chunk.reduce(0) { if case .folder = $1 { return $0 + 1 }; return $0 }
            let fApps = chunk.reduce(0) { if case .folder(let n) = $1 { return $0 + n }; return $0 }
            let wCount = chunk.reduce(0) { if case .widget = $1 { return $0 + 1 }; return $0 }
            out.append(
                HomePageSummary(
                    index: idx,
                    looseApps: Array(repeating: HomeScreenApp(bundleID: "app", displayName: ""), count: appSlots),
                    folderCount: fCount,
                    folderAppCount: fApps,
                    widgetCount: wCount,
                    slots: chunk
                )
            )
        }
        return out
    }

    public static func friendlyName(for bundleID: String) -> String {
        let known: [String: String] = [
            "com.tencent.xin": "WeChat · 微信",
            "com.tencent.mqq": "QQ",
            "com.alipay.iphoneclient": "Alipay · 支付宝",
            "com.ss.iphone.ugc.Aweme": "Douyin · 抖音",
            "com.zhiliaoapp.musically": "TikTok",
            "com.xingin.discover": "Xiaohongshu · 小红书",
            "tv.danmaku.bilianime": "Bilibili · 哔哩哔哩",
            "com.taobao.taobao4iphone": "Taobao · 淘宝",
            "com.360buy.jdmobile": "JD · 京东",
            "com.sina.weibo": "Weibo · 微博",
            "com.netease.cloudmusic": "NetEase Music · 网易云音乐",
            "com.tencent.QQMusic": "QQ Music · QQ音乐",
            "com.autonavi.amap": "Amap · 高德地图",
            "com.baidu.map": "Baidu Maps · 百度地图",
            "ph.telegra.Telegraph": "Telegram",
            "com.atebits.Tweetie2": "X",
            "com.burbn.instagram": "Instagram",
            "com.google.ios.youtube": "YouTube",
            "com.apple.Preferences": "Settings · 设置",
            "com.apple.mobilephone": "Phone · 电话",
            "com.apple.MobileSMS": "Messages · 信息",
            "com.apple.mobilesafari": "Safari",
            "com.apple.mobileslideshow": "Photos · 照片",
            "com.apple.camera": "Camera · 相机",
            "com.apple.Music": "Music · 音乐",
            "com.apple.AppStore": "App Store",
            "com.apple.Passbook": "Wallet · 钱包",
            "com.apple.mobilemail": "Mail · 邮件",
            "com.apple.mobilenotes": "Notes · 备忘录",
            "com.apple.mobilecal": "Calendar · 日历",
            "com.apple.mobiletimer": "Clock · 时钟",
            "com.apple.weather": "Weather · 天气",
            "com.apple.Maps": "Maps · 地图",
            "com.apple.DocumentsApp": "Files · 文件",
            "com.apple.shortcuts": "Shortcuts · 快捷指令",
            "com.apple.calculator": "Calculator · 计算器",
            "com.apple.Health": "Health · 健康",
            "com.apple.facetime": "FaceTime"
        ]
        if let name = known[bundleID] {
            return name
        }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }
}
