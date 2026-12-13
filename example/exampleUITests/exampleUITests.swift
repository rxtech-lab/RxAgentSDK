import XCTest

/// Chat tests use PreviewAgentClient. The client settings test checks local
/// installation discovery without starting a chat or changing accounts.
@MainActor
final class ExampleUITests: XCTestCase {

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-RXAgentPreviewClient", "YES", "-AppleInterfaceStyle", "Dark"]
        let root = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        app.launchEnvironment["RXAGENT_PREVIEW_DIRECTORY"] = root.path
        app.launch()
        app.activate()
        return app
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Open and cancel the real settings sheets without installing a client
    /// or changing any account. Local CLI discovery runs asynchronously.
    func testClientSettings() throws {
        let app = XCUIApplication()
        app.launch()
        let manage = app.buttons["manageAgentClients"]
        XCTAssertTrue(manage.waitForExistence(timeout: 10))
        let enabled = NSPredicate(format: "enabled == true")
        let ready = XCTNSPredicateExpectation(predicate: enabled, object: manage)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 45), .completed)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        manage.click()
        XCTAssertTrue(app.staticTexts["Agent Clients"].waitForExistence(timeout: 10))
        // Installed clients depend on the machine running the test.
        let accounts = app.descendants(matching: .any)["manage-client-codex"].firstMatch
        if accounts.waitForExistence(timeout: 3) {
            accounts.click()
            let manageAccounts = app.menuItems["Manage Accounts…"]
            XCTAssertTrue(manageAccounts.waitForExistence(timeout: 5))
            manageAccounts.click()
            XCTAssertTrue(app.staticTexts["Codex Accounts"].waitForExistence(timeout: 5))
            app.buttons["Add Account"].firstMatch.click()
            let name = app.textFields["Account name"]
            XCTAssertTrue(name.waitForExistence(timeout: 5))
            let signIn = app.buttons["Sign In"].firstMatch
            XCTAssertFalse(signIn.isEnabled)
            name.click()
            name.typeText("Work")
            XCTAssertTrue(signIn.isEnabled)
            app.buttons["Cancel"].firstMatch.click()
            XCTAssertTrue(name.waitForNonExistence(timeout: 5))
            app.typeKey(.return, modifierFlags: [])
            XCTAssertTrue(app.staticTexts["Codex Accounts"].waitForNonExistence(timeout: 5))
        }
        let custom = app.buttons["Add Custom Client"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.click()
        let add = app.buttons["Add Client"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertFalse(add.isEnabled)
        app.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(add.waitForNonExistence(timeout: 5))
        app.buttons["Done"].firstMatch.click()
        XCTAssertTrue(custom.waitForNonExistence(timeout: 5))
    }

    func testComposerOptions() throws {
        let app = launchApp()
        let permission = app.descendants(matching: .any)["permission-mode-menu"].firstMatch
        XCTAssertTrue(permission.waitForExistence(timeout: 10))
        permission.click()
        app.menuItems["Auto"].click()
        XCTAssertEqual(permission.value as? String, "Auto")
        let model = app.descendants(matching: .any)["agent-client-picker"].firstMatch
        model.click()
        app.menuItems["Preview Deep"].click()
        XCTAssertEqual(model.value as? String, "Preview Deep")
        let field = app.textViews.firstMatch
        field.click()
        field.typeText("Group tool calls and show the changes in each file.")
        let effort = app.descendants(matching: .any)["agent-reasoning-picker"].firstMatch
        effort.click()
        app.menuItems["High"].click()
        XCTAssertEqual(effort.value as? String, "High")
        XCTAssertEqual(field.value as? String, "Group tool calls and show the changes in each file.")
    }

    func testComposerSendsAndAssistantReplies() throws {
        let app = launchApp()

        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "composer should be present")

        field.click()
        field.typeText("How does the message list work?")

        let send = app.buttons["agent-composer-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.click()

        // The scripted reply streams in a few hundred milliseconds.
        let reply = app.staticTexts.containing(
            NSPredicate(format: "value CONTAINS[c] %@", "pins your prompt")
        ).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 20), "the assistant reply should render")

        // And the prompt itself is still on screen.
        let prompt = app.staticTexts.containing(
            NSPredicate(format: "value CONTAINS[c] %@", "How does the message list work?")
        ).firstMatch
        XCTAssertTrue(prompt.exists, "the user message should remain in the transcript")
    }

    func testToolGroupExpandsToCommandAndDiff() throws {
        let app = launchApp()

        // The second preview client is scripted to make tool calls.
        let picker = app.descendants(matching: .any)["agent-client-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.click()
        app.menuItems["Preview (tools)"].click()

        let field = app.textViews.firstMatch
        field.click()
        field.typeText("Clean up the greeting")
        app.buttons["agent-composer-send"].click()

        let group = app.buttons["tool-calls-toggle"]
        XCTAssertTrue(group.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["agent-composer-send"].waitForExistence(timeout: 10))
        let bashCard = app.buttons["tool-call-Bash"]
        XCTAssertFalse(bashCard.exists)
        group.click()
        XCTAssertTrue(bashCard.waitForExistence(timeout: 20), "a Bash tool card should appear")

        // Expanding shows the command and its output.
        bashCard.click()
        let command = app.staticTexts.containing(
            NSPredicate(format: "value CONTAINS[c] %@", "git status")
        ).firstMatch
        XCTAssertTrue(command.waitForExistence(timeout: 5))

        XCTAssertTrue(app.buttons["tool-call-Edit"].exists)
        let inserted = app.staticTexts.containing(
            NSPredicate(format: "value CONTAINS[c] %@", "hello, world")
        ).firstMatch
        XCTAssertTrue(inserted.waitForExistence(timeout: 5))
        group.click()
        XCTAssertTrue(bashCard.waitForNonExistence(timeout: 5))
    }

    func testEventInspectorRecordsTheStream() throws {
        let app = launchApp()

        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText("Hello")
        app.buttons["agent-composer-send"].click()

        // Switch the sidebar to the event log.
        app.radioButtons["Events"].firstMatch.click()

        let sessionStarted = app.staticTexts.containing(
            NSPredicate(format: "value CONTAINS[c] %@", "sessionStarted")
        ).firstMatch
        XCTAssertTrue(
            sessionStarted.waitForExistence(timeout: 20),
            "the normalized event stream should be visible in the inspector"
        )
    }
}
