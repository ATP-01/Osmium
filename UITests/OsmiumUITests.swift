import XCTest

final class OsmiumUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testWalletWithoutAuthorizedRoot() {
        let app = XCUIApplication()
        app.launch()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10))
        tabs.buttons.element(boundBy: 1).tap()
        let elements = app.descendants(matching: .any)
        let row = elements["module.row.wallet"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let unavailable = elements["wallet.unavailable"].firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        let scan = elements["wallet.scanButton"].firstMatch
        XCTAssertTrue(scan.waitForExistence(timeout: 5))
        scan.tap()
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertFalse(elements["wallet.apply"].firstMatch.exists)
        XCTAssertFalse(elements["wallet.import"].firstMatch.exists)
    }

    @MainActor
    func testFourTabsHomeFilesCreationAndModuleDetails() throws {
        let app = XCUIApplication()
        app.launch()

        // 1. Verify 4-tab bar （首页/个性化/工具箱/设置）: Home is only the
        // access banner plus the former Files content, no Files tab.
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 10), "Tab bar should exist on launch")
        XCTAssertEqual(tabBar.buttons.count, 4, "Osmium should display 4 primary tabs")

        let homeBanner = app.descendants(matching: .any)["home.accessBanner"].firstMatch
        XCTAssertTrue(homeBanner.waitForExistence(timeout: 5), "Home access banner should be visible")
        let locationsList = app.descendants(matching: .any)["files.locations.list"].firstMatch
        XCTAssertTrue(locationsList.waitForExistence(timeout: 5), "Files locations should live on Home")
        XCTAssertFalse(app.buttons["home.toolbar.tasks"].exists, "Home keeps only banner + Files")

        XCTAssertFalse(
            app.staticTexts["Safe Write Validation"].exists || app.staticTexts["安全写入验证"].exists,
            "Home screen must not display Safe Write Validation as a primary entry"
        )
        attachScreenshot(named: "01-Home")

        // 2. From Home's locations list, create a real text file in
        // Documents, verify it appears and opens in editor.
        let documentsLocation = scrollToElement(
            identifier: "files.location.documents", in: app, list: locationsList
        )
        XCTAssertTrue(documentsLocation.waitForExistence(timeout: 5), "Locations list should be visible")
        documentsLocation.tap()
        let filesList = app.descendants(matching: .any)["files.list"].firstMatch
        XCTAssertTrue(filesList.waitForExistence(timeout: 5), "Files list should be visible")
        attachScreenshot(named: "02-Files-Root")

        let fileName = "uitest-\(Int(Date().timeIntervalSince1970) % 100000).txt"
        let emptyNewFileButton = app.buttons["files.empty.newTextFile"].firstMatch
        if emptyNewFileButton.waitForExistence(timeout: 2) && emptyNewFileButton.isHittable {
            emptyNewFileButton.tap()
        } else {
            let addButton = app.buttons["files.toolbar.add"].firstMatch
            XCTAssertTrue(addButton.waitForExistence(timeout: 5), "Files add toolbar menu should exist")
            addButton.tap()

            let byID = app.buttons["files.action.newTextFile"].firstMatch
            let byEN = app.buttons["New Text File"].firstMatch
            let byZH = app.buttons["新建文本文件"].firstMatch
            if byID.waitForExistence(timeout: 3) {
                byID.tap()
            } else if byEN.waitForExistence(timeout: 2) {
                byEN.tap()
            } else if byZH.waitForExistence(timeout: 2) {
                byZH.tap()
            } else {
                XCTFail("New Text File action should appear from Files add menu")
            }
        }

        let nameField = app.textFields["files.createFile.nameField"].firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 5), "File name field should appear")
        nameField.tap()
        nameField.typeText(fileName)

        let contentField = app.textViews["files.createFile.contentField"].firstMatch
        if contentField.waitForExistence(timeout: 2) {
            contentField.tap()
            contentField.typeText("Osmium UI verification note")
        }

        let confirmCreateButton = app.buttons["files.createFile.confirmButton"].firstMatch
        XCTAssertTrue(confirmCreateButton.waitForExistence(timeout: 5), "Create confirm button should exist")
        confirmCreateButton.tap()

        let createdRow = app.descendants(matching: .any)["files.row.\(fileName)"].firstMatch
        XCTAssertTrue(createdRow.waitForExistence(timeout: 8), "Newly created text file should be visible in Files list")
        attachScreenshot(named: "03-Files-Created-TextFile")

        createdRow.tap()
        let editorTextView = app.textViews["files.editor.textView"].firstMatch
        XCTAssertTrue(editorTextView.waitForExistence(timeout: 5), "Text editor should open for created file")
        attachScreenshot(named: "04-Files-TextEditor")

        editorTextView.tap()
        editorTextView.typeText("\nApplied through UI")
        let applyEditor = app.buttons["files.editor.saveButton"].firstMatch
        XCTAssertTrue(applyEditor.waitForExistence(timeout: 5), "Editing must reveal Apply")
        applyEditor.tap()
        let appliedEditor = app.descendants(matching: .any)["files.editor.applySuccess"].firstMatch
        XCTAssertTrue(appliedEditor.waitForExistence(timeout: 10), "Apply must verify the reread text")
        attachScreenshot(named: "04b-Files-TextApplied")

        navigateBack(in: app)

        // 3. Switch to Personalization tab and verify all modules open structured non-empty detail pages.
        tabBar.buttons.element(boundBy: 1).tap()
        let personalizationList = app.descendants(matching: .any)["personalization.list"].firstMatch
        XCTAssertTrue(personalizationList.waitForExistence(timeout: 5), "Personalization list should be visible")
        attachScreenshot(named: "05-Personalization")

        verifyModuleDetail(
            rowID: "module.row.wallet",
            detailID: "module.detail.wallet",
            screenshotName: "06-Personalization-Wallet",
            in: app,
            list: personalizationList
        )
        verifyModuleDetail(
            rowID: "module.row.statusAppearance",
            detailID: "module.detail.statusAppearance",
            screenshotName: "07-Personalization-StatusAppearance",
            in: app,
            list: personalizationList
        )
        verifyModuleDetail(
            rowID: "module.row.homeIcons",
            detailID: "module.detail.homeIcons",
            screenshotName: nil,
            in: app,
            list: personalizationList
        )
        verifyModuleDetail(
            rowID: "module.row.wallpapersCarPlay",
            detailID: "module.detail.wallpapersCarPlay",
            screenshotName: nil,
            in: app,
            list: personalizationList
        )
        verifyModuleDetail(
            rowID: "module.row.audioCapture",
            detailID: "module.detail.audioCapture",
            screenshotName: nil,
            in: app,
            list: personalizationList
        )
        verifyModuleDetail(
            rowID: "module.row.launchKeypads",
            detailID: "module.detail.launchKeypads",
            screenshotName: nil,
            in: app,
            list: personalizationList
        )

        // 4. Switch to Toolbox tab and verify all modules open structured non-empty detail pages.
        tabBar.buttons.element(boundBy: 2).tap()
        let toolboxList = app.descendants(matching: .any)["toolbox.list"].firstMatch
        XCTAssertTrue(toolboxList.waitForExistence(timeout: 5), "Toolbox list should be visible")
        attachScreenshot(named: "08-Toolbox")

        verifyModuleDetail(
            rowID: "module.row.cleaner",
            detailID: "module.detail.cleaner",
            screenshotName: nil,
            in: app,
            list: toolboxList
        )
        verifyModuleDetail(
            rowID: "module.row.mobileGestalt",
            detailID: "module.detail.mobileGestalt",
            screenshotName: "10-Toolbox-MobileGestalt",
            in: app,
            list: toolboxList
        )
        verifyModuleDetail(
            rowID: "module.row.systemTweaks",
            detailID: "module.detail.systemTweaks",
            screenshotName: nil,
            in: app,
            list: toolboxList
        )
        verifyModuleDetail(
            rowID: "module.row.camera",
            detailID: "module.detail.camera",
            screenshotName: nil,
            in: app,
            list: toolboxList
        )

        // 5. Switch to Settings tab and verify modules + Advanced/Diagnostics links exist.
        tabBar.buttons.element(boundBy: 3).tap()
        let settingsList = app.descendants(matching: .any)["settings.list"].firstMatch
        XCTAssertTrue(settingsList.waitForExistence(timeout: 5), "Settings list should be visible")
        attachScreenshot(named: "11-Settings")

        verifyModuleDetail(
            rowID: "module.row.systemAccess",
            detailID: "module.detail.systemAccess",
            screenshotName: "12-Settings-SystemAccess",
            in: app,
            list: settingsList
        )

        // 0.3.5: internal ledger pages are gone; the log stays.
        let logRow = scrollToElement(identifier: "settings.row.systemLog", in: app, list: settingsList)
        XCTAssertTrue(logRow.exists, "Log should live under Settings -> Advanced & Diagnostics")
        XCTAssertFalse(app.descendants(matching: .any)["settings.row.writeValidation"].exists)
    }

    // MARK: - Settings preferences draft + Apply contract

    @MainActor
    func testSettingsPreferencesAreDraftOnlyUntilApply() throws {
        let app = XCUIApplication()
        app.launch()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 10))
        tabBar.buttons.element(boundBy: 3).tap()

        let settingsList = app.descendants(matching: .any)["settings.list"].firstMatch
        XCTAssertTrue(settingsList.waitForExistence(timeout: 5))
        XCTAssertFalse(
            app.buttons["settings.preferences.apply"].exists,
            "Apply must only appear once a draft is modified"
        )

        // Appearance picker is the remaining draft preference
        // (file sort/folders/confirm rows removed in 0.3.10).
        let appearance = app.descendants(matching: .any)["settings.appearance"].firstMatch
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        let optionLabels: Set<String> = [
            "System", "Light", "Dark", "Sistema", "Claro", "Oscuro",
            "システム", "ライト", "ダーク", "시스템", "라이트", "다크",
            "跟随系统", "浅色", "深色", "跟隨系統", "淺色",
        ]
        func chooseDifferentAppearance() throws {
            let current = appearance.label + " " + ((appearance.value as? String) ?? "")
            appearance.tap()
            let otherLabels = optionLabels.filter { !current.contains($0) }
            let menuButton = app.buttons.matching(
                NSPredicate(format: "label IN %@", Array(otherLabels))
            ).firstMatch
            XCTAssertTrue(menuButton.waitForExistence(timeout: 5),
                          "Appearance menu must present")
            let options = app.buttons.allElementsBoundByIndex.filter {
                optionLabels.contains($0.label)
            }
            try XCTUnwrap(options.first { !current.contains($0.label) }).tap()
        }
        try chooseDifferentAppearance()

        let apply = app.buttons["settings.preferences.apply"].firstMatch
        XCTAssertTrue(apply.waitForExistence(timeout: 5), "Modifying a preference must reveal Apply")

        let revert = app.buttons["settings.preferences.revert"].firstMatch
        XCTAssertTrue(revert.waitForExistence(timeout: 2))
        revert.tap()
        XCTAssertFalse(
            app.buttons["settings.preferences.apply"].waitForExistence(timeout: 2),
            "Discarding the draft must remove Apply"
        )

        try chooseDifferentAppearance()
        let applyAgain = app.buttons["settings.preferences.apply"].firstMatch
        XCTAssertTrue(applyAgain.waitForExistence(timeout: 5))
        applyAgain.tap()

        let verified = app.descendants(matching: .any)["settings.preferences.verified"].firstMatch
        XCTAssertTrue(
            verified.waitForExistence(timeout: 8),
            "Apply must report success only after rereading the stored value"
        )
        attachScreenshot(named: "13-Settings-Preferences-Verified")
    }

    // MARK: - Removed settings sections (0.3.5)

    @MainActor
    func testSettingsHidesThemeAndConfigTransferRows() throws {
        let app = XCUIApplication()
        app.launch()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 10))
        tabBar.buttons.element(boundBy: 3).tap()

        let settingsList = app.descendants(matching: .any)["settings.list"].firstMatch
        XCTAssertTrue(settingsList.waitForExistence(timeout: 5))

        // Language row stays and shows the current language.
        let language = scrollToElement(
            identifier: "settings.row.language", in: app, list: settingsList)
        XCTAssertTrue(language.exists, "Language row must remain")

        // Local theme / config transfer sections were removed.
        XCTAssertFalse(app.descendants(matching: .any)["module.row.themeLibrary"].exists,
            "Theme library row must be gone from Settings"
        )
        XCTAssertFalse(app.descendants(matching: .any)["module.row.configTransfer"].exists,
            "Config transfer row must be gone from Settings"
        )
        attachScreenshot(named: "14-Settings-NoThemeTransfer")
    }

    // MARK: - Toolbox Real-Engine Paths (simulator-safe)

    /// The three Toolbox pages must expose real engine entry points and must never claim private
    /// device access that this build has not been granted.
    @MainActor
    func testToolboxPagesExposeRealActionsWithoutFakeDeviceSuccess() {
        let app = XCUIApplication()
        app.launch()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 10))
        tabBar.buttons.element(boundBy: 2).tap()

        let toolboxList = app.descendants(matching: .any)["toolbox.list"].firstMatch
        XCTAssertTrue(toolboxList.waitForExistence(timeout: 5))

        // Cleaner
        let cleanerRow = scrollToElement(identifier: "module.row.cleaner", in: app, list: toolboxList)
        XCTAssertTrue(cleanerRow.exists)
        cleanerRow.tap()

        let cleanerDetail = app.descendants(matching: .any)["module.detail.cleaner"].firstMatch
        XCTAssertTrue(cleanerDetail.waitForExistence(timeout: 5))
        // Provider presence is not authorization: before any successful
        // authorized operation the page must say access is required (no
        // provider) or not yet verified (per-root grants pending a scan).
        XCTAssertTrue(
            app.descendants(matching: .any)["cleaner.authorizationRequired"].firstMatch.exists
                || app.buttons["cleaner.scan"].firstMatch.exists,
            "Cleaner must offer scan or report required authorization"
        )
        XCTAssertFalse(
            app.buttons["cleaner.apply"].firstMatch.exists,
            "Apply must not be offered before a real scan produced candidates"
        )
        attachScreenshot(named: "15-Toolbox-Cleaner")
        navigateBack(in: app)
    }

    // MARK: - Helpers

    @MainActor
    private func verifyModuleDetail(
        rowID: String,
        detailID: String,
        screenshotName: String?,
        in app: XCUIApplication,
        list: XCUIElement
    ) {
        let row = scrollToElement(identifier: rowID, in: app, list: list)
        XCTAssertTrue(row.exists, "Row \(rowID) should exist")
        row.tap()

        let detail = app.descendants(matching: .any)[detailID].firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 5), "Detail view \(detailID) should load")
        let detailKey = String(detailID.split(separator: ".").last ?? "")
        if detailKey == "statusAppearance" {
            let destinations = [
                ("status.config", "Status Bar", "状态栏"),
                ("status.glass", "Liquid Glass", "液态玻璃"),
                ("status.badges", "App Badge Counts", "应用角标数量修改")
            ]
            for (identifier, english, chinese) in destinations {
                let link = app.buttons[identifier].firstMatch
                XCTAssertTrue(link.waitForExistence(timeout: 5), "Missing \(identifier)")
                let hittable = XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "isHittable == true"),
                    object: link
                )
                XCTAssertEqual(XCTWaiter.wait(for: [hittable], timeout: 5), .completed,
                               "\(identifier) should become hittable")
                XCTAssertFalse(app.buttons["tweaks.apply"].exists)
                link.tap()
                let title = NSPredicate(format: "identifier IN %@", [english, chinese])
                XCTAssertTrue(app.navigationBars.matching(title).firstMatch.waitForExistence(timeout: 5),
                              "Wrong destination for \(identifier)")
                navigateBack(in: app)
                // Same swallowed-pop hazard as the final pop below:
                // detail exists in the hierarchy even while covered by
                // the sub-page, so existence proves nothing. The link
                // becoming hittable again is the real signal; retry
                // the pop once if it never does.
                let linkHittable = XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "isHittable == true"),
                    object: link
                )
                if XCTWaiter.wait(for: [linkHittable], timeout: 5) != .completed {
                    navigateBack(in: app)
                    let retryHittable = XCTNSPredicateExpectation(
                        predicate: NSPredicate(format: "isHittable == true"),
                        object: link
                    )
                    XCTAssertEqual(XCTWaiter.wait(for: [retryHittable], timeout: 5), .completed,
                                   "\(identifier) should be hittable again after back")
                }
            }
        } else if ["mobileGestalt", "systemTweaks", "camera"].contains(detailKey) {
            #if targetEnvironment(simulator)
            let failure = NSPredicate(
                format: "label MATCHES %@",
                #"(?s).+ could not acquire the target \(code -[0-9]+\): \S.*"#
            )
            let feedback = app.staticTexts.matching(failure).firstMatch
            XCTAssertTrue(feedback.waitForExistence(timeout: 10),
                          "Missing access failure on \(detailKey): \(app.staticTexts.debugDescription)")
            #endif
            let retry = app.buttons["tweaks.retry"].firstMatch
          let reload = app.buttons["tweaks.reload"].firstMatch
          XCTAssertTrue(retry.waitForExistence(timeout: 15) || reload.waitForExistence(timeout: 15))
          if retry.exists {
            let tweaksFeedback = app.staticTexts["tweaks.feedback"].firstMatch
            XCTAssertTrue(tweaksFeedback.exists)
            XCTAssertFalse(tweaksFeedback.label.isEmpty)
          }
          
          XCTAssertFalse(app.buttons["tweaks.apply"].exists)
        } else if detailKey == "wallpapersCarPlay" {
            // Authorized: the real pack controls render. Without privileged
            // access (simulator / partial grant) the module must still show
            // its summary plus an explicit unavailable state, never a blank
            // or single-row page.
            let importPack = app.buttons["wallpapers.importPack"].firstMatch
            if !importPack.waitForExistence(timeout: 3) {
                let unavailable = app.descendants(matching: .any)["wallpapers.unavailable"].firstMatch
                XCTAssertTrue(
                    unavailable.waitForExistence(timeout: 5),
                    "Wallpapers must report unavailable without privileged access"
                )
                XCTAssertFalse(app.buttons["appearance.apply"].exists)
            }
            XCTAssertTrue(detail.cells.count >= 2 || app.cells.count >= 2)
        } else {
            XCTAssertTrue(detail.cells.count >= 2 || app.cells.count >= 2 || app.switches.count > 0)
        }

        if ["statusAppearance", "mobileGestalt", "systemTweaks", "camera"].contains(detailKey) {
            let inspect = app.buttons["gestalt.inspect"].firstMatch
            if detailKey == "mobileGestalt" {
                XCTAssertTrue(inspect.waitForExistence(timeout: 10),
                              "gestalt.inspect should exist; buttons: \(app.buttons.debugDescription)")
                // Simulator load fails by design and the failure
                // alert covers the page + disables cover-opening
                // toolbar actions until dismissed (CI run3: the
                // button existed but was never enabled/hittable
                // behind the alert). Dismiss like a user, then
                // wait for enabled+hittable on a fresh query.
                let deadline = Date().addingTimeInterval(15)
                var ready = false
                while Date() < deadline {
                    let alert = app.alerts.firstMatch
                    if alert.exists {
                        let ok = alert.buttons.allElementsBoundByIndex
                            .first { $0.exists && $0.isHittable }
                        ok?.tap()
                        continue
                    }
                    let fresh = app.buttons["gestalt.inspect"].firstMatch
                    if fresh.exists && fresh.isEnabled && fresh.isHittable {
                        ready = true
                        break
                    }
                    let probe = app.buttons["gestalt.inspect"].firstMatch
                    let wait = XCTNSPredicateExpectation(
                        predicate: NSPredicate(format: "isHittable == true"),
                        object: probe)
                    _ = XCTWaiter.wait(for: [wait], timeout: 1)
                }
                XCTAssertTrue(ready, "gestalt.inspect should become enabled and hittable after dismissing the failure alert")
            } else {
                XCTAssertFalse(inspect.exists)
            }
        }

        if let screenshotName {
            attachScreenshot(named: screenshotName)
        }

        // A back tap issued while the previous pop transition is still
        // running can be swallowed (detail already exists in the hierarchy
        // mid-transition), most visibly after statusAppearance's three
        // sub-page round trips. Retry the tap once if we are still on the
        // detail page; the final assertion is unchanged.
        navigateBack(in: app)
        // The parent list exists in the hierarchy while covered, so
        // existence proves nothing; hittability is the real signal
        // that the pop landed. Retry once if it never becomes hittable.
        let listHittable = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true"), object: list)
        if XCTWaiter.wait(for: [listHittable], timeout: 5) != .completed {
            navigateBack(in: app)
            let retryHittable = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isHittable == true"), object: list)
            XCTAssertEqual(XCTWaiter.wait(for: [retryHittable], timeout: 5), .completed,
                           "Should return to parent list after \(detailID)")
        }
    }

    @MainActor
    private func scrollToElement(
        identifier: String,
        in app: XCUIApplication,
        list: XCUIElement
    ) -> XCUIElement {
        let element = app.descendants(matching: .any)[identifier].firstMatch
        // Lazy lists only render near-visible rows, and a full-page swipe
        // can overshoot a row that was below the fold. Scroll toward the
        // element's actual position (down if it ended up above the list)
        // instead of blindly swiping up a fixed number of times.
        for _ in 0..<10 {
            if element.exists && element.isHittable {
                return element
            }
            if element.exists, element.frame.height > 0,
               element.frame.maxY < list.frame.minY + 44 {
                list.swipeDown()
            } else {
                list.swipeUp()
            }
        }
        return element
    }

    @MainActor
    private func navigateBack(in app: XCUIApplication) {
        // During a push/pop transition the outgoing page's back button
        // still exists but is not hittable and swallows taps; a stale
        // element snapshot can also pin the predicate to the outgoing
        // button forever. Poll a FRESH query until the current back
        // button is hittable, then tap a fresh query. No fixed sleeps:
        // the wait ends as soon as the transition settles.
        // Fresh query per poll; no NSPredicate block capturing the
        // @MainActor app (Swift 6 isolation risk, stage 11).
        // CI run2: the back button stayed non-hittable for the
        // full 15s. Two real causes beyond transitions: (1) a
        // failure alert (0.3.2/0.3.3 popups fire on simulator
        // access failures) covers the page and makes everything
        // under it non-hittable; (2) boundBy:0 is not guaranteed
        // to be the back button when a page adds leading toolbar
        // items. So: dismiss any alert first (a user would),
        // pick the leading hittable nav button by position/label
        // from a fresh query, and fall back to the interactive
        // pop edge-swipe + a coordinate tap on the leading nav
        // area before giving up. Callers still assert the parent
        // list becomes hittable, so this does not weaken checks.
        func freshBackButton() -> XCUIElement? {
            let buttons = app.navigationBars.buttons.allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
            if let labelled = buttons.first(where: {
                $0.label.contains("Back") || $0.label.contains("返回")
            }) {
                return labelled
            }
            return buttons
                .filter { $0.frame.minX < 120 }
                .min { $0.frame.minX < $1.frame.minX }
        }
        func dismissAlertIfPresent() -> Bool {
            let alert = app.alerts.firstMatch
            guard alert.exists else { return false }
            let buttons = alert.buttons.allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
            guard let ok = buttons.first(where: {
                ["OK", "确定", "好", "Close", "关闭"].contains($0.label)
            }) ?? buttons.first else { return false }
            ok.tap()
            return true
        }

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if dismissAlertIfPresent() {
                continue
            }
            if let button = freshBackButton() {
                button.tap()
                return
            }
            // Predicate completion only wakes the loop; the exact
            // element tapped is re-queried and re-verified, never
            // trusted from a stale/outgoing snapshot (stage 13).
            let probe = app.navigationBars.buttons.element(boundBy: 0)
            let wait = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isHittable == true"),
                object: probe)
            _ = XCTWaiter.wait(for: [wait], timeout: 1)
        }

        // Fallbacks: interactive-pop edge swipe, then a
        // coordinate tap where the back button lives. After each,
        // success = a fresh back button for THIS page is gone or
        // the parent became reachable (caller asserts the rest).
        // A parent page can have its own back button, so "a back
        // button exists" does not prove the pop failed; compare
        // the nav-bar signature instead, or the fallback would
        // pop a second level.
        func pageSignature() -> String {
            let bar = app.navigationBars.firstMatch
            let back = app.navigationBars.buttons.element(boundBy: 0)
            return "\(bar.identifier)|\(bar.label)|\(back.label)"
        }
        func waitForSignatureChange(from initial: String) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if pageSignature() != initial {
                    return true
                }
                let probe = app.navigationBars.firstMatch
                let wait = XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "exists == true"),
                    object: probe)
                _ = XCTWaiter.wait(for: [wait], timeout: 0.5)
            }
            return pageSignature() != initial
        }
        let initialSignature = pageSignature()
        let window = app.windows.firstMatch
        if window.exists {
            let start = window.coordinate(
                withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            let end = window.coordinate(
                withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: end)
            if waitForSignatureChange(from: initialSignature) {
                return
            }
            if dismissAlertIfPresent(), let button = freshBackButton() {
                button.tap()
                return
            }
        }
        let navBar = app.navigationBars.firstMatch
        if navBar.exists {
            navBar.coordinate(
                withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
            if waitForSignatureChange(from: initialSignature) {
                return
            }
        }
        if let button = freshBackButton() {
            button.tap()
            return
        }
        XCTFail(
            "Back button should become hittable; nav buttons: "
                + app.navigationBars.buttons.debugDescription)
    }

    @MainActor
    private func tapSwitch(_ element: XCUIElement) {
        // The accessibility identifier covers the whole row; the real UISwitch is at its trailing edge.
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }

    @MainActor
    private func waitForSwitchValue(_ element: XCUIElement, toDifferFrom originalValue: String) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != %@", originalValue),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 3),
            .completed,
            "The switch must reflect its modified draft value"
        )
    }

    @MainActor
    private func attachScreenshot(named name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
