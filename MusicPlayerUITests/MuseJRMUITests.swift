import XCTest

final class MuseJRMUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testUserExploresAllTabsAndKeyScreensWithoutCrash() throws {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "MuseJRM should launch into foreground")

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 15), "Main tab bar must appear on launch")

        // Walk through every tab just like a real user exploring the app.
        let tabNames = ["Discovery", "Playlists", "Lookup", "Files", "Settings"]
        for name in tabNames {
            let tabButton = tabBar.buttons[name]
            XCTAssertTrue(tabButton.waitForExistence(timeout: 5), "Tab '\(name)' must exist")
            if !tabButton.isSelected {
                if tabButton.isHittable {
                    tabButton.tap()
                } else {
                    tabButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                }
            }
            // Brief settle pause to let SwiftUI views, async loads, and animations run.
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            XCTAssertEqual(app.state, .runningForeground, "App must stay alive after opening '\(name)' tab")
        }

        // Open Equalizer from Settings if visible and navigate back.
        let eqCell = app.staticTexts["Equalizer & Audio Effects"]
        if eqCell.waitForExistence(timeout: 2) {
            eqCell.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            XCTAssertEqual(app.state, .runningForeground)
            let backBtn = app.navigationBars.buttons.element(boundBy: 0)
            if backBtn.exists && backBtn.isHittable {
                backBtn.tap()
            }
        }

        // Return to Discovery tab cleanly.
        let discoveryTab = tabBar.buttons["Discovery"]
        if discoveryTab.isHittable {
            discoveryTab.tap()
        } else {
            discoveryTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// The app crashed on every open when the last song wasn't identified yet and a playlist had been imported before.
    @MainActor
    func testUserReopensAppOnASongItHasNotIdentified() throws {
        let songName = "qzv take \(Int.random(in: 100_000 ... 999_999))"
        let app = XCUIApplication()
        app.launchArguments = ["-UITestUnidentifiedLastSong", songName]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20), "The app must open")
        XCTAssertTrue(app.staticTexts[songName].firstMatch.waitForExistence(timeout: 15), "The last song must be back in the player")

        // Opening it again, without preparing anything, has to work too.
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20), "The app must open a second time")
        XCTAssertTrue(app.staticTexts[songName].firstMatch.waitForExistence(timeout: 15), "The song must still be there")
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(app.state, .runningForeground)
    }
}
