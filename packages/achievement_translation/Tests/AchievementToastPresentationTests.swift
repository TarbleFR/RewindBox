import XCTest
import UIKit
@testable import AchievementTranslation

/// Real UIKit presentation with deterministic translators. This exercises the
/// host queue and labels, not Apple's device-only model or a game's award logic.
@MainActor
final class AchievementToastPresentationTests: XCTestCase {
    private func makeSurface() -> (UIWindow, UIViewController) {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication }
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        let owner = UIViewController()
        window.rootViewController = owner
        window.isHidden = false
        owner.loadViewIfNeeded()
        return (window, owner)
    }

    private func labels(in view: UIView) -> [String] {
        let own = (view as? UILabel).flatMap { $0.text }.map { [$0] } ?? []
        return own + view.subviews.flatMap { labels(in: $0) }
    }

    private func waitFor(_ predicate: @MainActor () -> Bool,
                         timeout: Duration = .seconds(2)) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate() {
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func testRapidProgressDisplaysOriginalThenRefreshesLanguage() async throws {
        let provider = AchievementTextProvider.shared
        provider.configure(translator: SlowTranslator())
        provider.setLanguage("fr")
        let (window, owner) = makeSurface()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            provider.setLanguage("en")
        }
        XCTAssertTrue(owner.view.window === window)
        let id = Int.random(in: 1_000_000_000...1_999_999_999)
        let title = "Progrès Éclair 勇者"
        let description = "إنجاز البداية 🎮"
        let source = AchievementSource(id: id, title: title, description: description)
        var active = true
        var displayedDuringBurst = false
        // A cold translator takes 60 seconds. Every event replaces the prior
        // progress well before the 250 ms unlock lookup timeout.
        for progress in 1...12 {
            AchievementToastPresenter.present(on: owner, achievementID: id, title: title,
                description: description, suffix: "\(progress)/12", duration: 4, kind: 2,
                surface: { [weak owner] in owner?.view }, valid: { active })
            try await Task.sleep(for: .milliseconds(20))
            displayedDuringBurst = displayedDuringBurst || labels(in: owner.view).contains("🏆 " + title)
        }
        XCTAssertTrue(displayedDuringBurst, "Progress must remain visible while translation is pending")
        XCTAssertEqual(provider.text(for: source).provenance, .original)
        XCTAssertTrue(labels(in: owner.view).contains(description))
        XCTAssertTrue(labels(in: owner.view).contains("12/12"))
        XCTAssertEqual(owner.view.subviews.filter { $0 is UIVisualEffectView }.count, 1)

        provider.setLanguage("ja") // Same visible panel, no new presentation request.
        let refreshed = try await waitFor { self.labels(in: owner.view).contains("🏆 [ja-JP] " + title) }
        XCTAssertTrue(refreshed)
        XCTAssertTrue(labels(in: owner.view).contains("[ja-JP] " + description))
        XCTAssertTrue(labels(in: owner.view).contains("12/12"))
        active = false
        let dismissed = try await waitFor { owner.view.subviews.allSatisfy { !($0 is UIVisualEffectView) } }
        XCTAssertTrue(dismissed, "A stopped game must remove its overlay")
    }

    func testUnlocksKeepOrderAndProgressCannotReplaceThem() async throws {
        let provider = AchievementTextProvider.shared
        provider.setLanguage("en")
        let (window, owner) = makeSurface()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        XCTAssertTrue(owner.view.window === window)
        var active = true
        for (id, title, suffix) in [(900001, "First unlock", "25"), (900002, "Second unlock", "50")] {
            AchievementToastPresenter.present(on: owner, achievementID: id, title: title,
                description: "Original requirements", suffix: suffix, duration: 1, kind: 1,
                surface: { [weak owner] in owner?.view }, valid: { active })
        }
        AchievementToastPresenter.present(on: owner, achievementID: 900003, title: "Progress must wait",
            description: "", suffix: "3/5", duration: 1, kind: 2,
            surface: { [weak owner] in owner?.view }, valid: { active })
        let first = try await waitFor { self.labels(in: owner.view).contains("🏆 First unlock") }
        XCTAssertTrue(first)
        XCTAssertTrue(labels(in: owner.view).contains("25"))
        XCTAssertFalse(labels(in: owner.view).contains("🏆 Second unlock"))
        XCTAssertFalse(labels(in: owner.view).contains("🏆 Progress must wait"))
        let second = try await waitFor { self.labels(in: owner.view).contains("🏆 Second unlock") }
        XCTAssertTrue(second)
        XCTAssertTrue(labels(in: owner.view).contains("50"))
        XCTAssertFalse(labels(in: owner.view).contains("🏆 First unlock"))
        active = false
        let dismissed = try await waitFor { owner.view.subviews.allSatisfy { !($0 is UIVisualEffectView) } }
        XCTAssertTrue(dismissed)
    }

    func testLaunchStatusUsesItsLocalizedTextAndQueuesBeforeUnlocks() async throws {
        let provider = AchievementTextProvider.shared
        provider.setLanguage("fr")
        let (window, owner) = makeSurface()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            provider.setLanguage("en")
        }
        XCTAssertTrue(owner.view.window === window)
        var active = true
        let status = "Succès actifs · player · 3/10 débloqués · Hardcore activé"
        AchievementToastPresenter.present(on: owner, achievementID: 0, title: "RetroAchievements",
            description: status, suffix: "", duration: 1, kind: 3,
            surface: { [weak owner] in owner?.view }, valid: { active })
        AchievementToastPresenter.present(on: owner, achievementID: 900010, title: "After status",
            description: "Unlock requirements", suffix: "10", duration: 1, kind: 1,
            surface: { [weak owner] in owner?.view }, valid: { active })
        let shown = try await waitFor { self.labels(in: owner.view).contains("RetroAchievements") }
        XCTAssertTrue(shown)
        XCTAssertTrue(labels(in: owner.view).contains(status))
        // Already localized by the app: no trophy and no machine-translation note.
        XCTAssertFalse(labels(in: owner.view).contains("🏆 RetroAchievements"))
        XCTAssertFalse(labels(in: owner.view).contains { $0.hasPrefix("Texte original") })
        // The unlock waits behind the status (its title may be translated).
        XCTAssertFalse(labels(in: owner.view).contains { $0.hasPrefix("🏆") && $0.hasSuffix("After status") })
        let unlock = try await waitFor {
            self.labels(in: owner.view).contains { $0.hasPrefix("🏆") && $0.hasSuffix("After status") }
        }
        XCTAssertTrue(unlock)
        XCTAssertFalse(labels(in: owner.view).contains(status))
        active = false
        let dismissed = try await waitFor { owner.view.subviews.allSatisfy { !($0 is UIVisualEffectView) } }
        XCTAssertTrue(dismissed)
    }

    func testChallengeIndicatorDisplaysTracksMultipleRefreshesLanguageAndDismissesOnUnlock() async throws {
        let provider = AchievementTextProvider.shared
        provider.configure(translator: SlowTranslator())
        provider.setLanguage("en")
        let (window, owner) = makeSurface()
        defer {
            AchievementToastPresenter.clearChallenges(on: owner)
            window.isHidden = true
            window.rootViewController = nil
            provider.setLanguage("en")
        }
        XCTAssertTrue(owner.view.window === window)
        var valid = true
        let id1 = Int.random(in: 1_000_000_000...1_499_999_999)
        let id2 = Int.random(in: 1_500_000_000...1_999_999_999)

        AchievementToastPresenter.updateChallenge(
            on: owner, achievementID: id1, active: true,
            title: "No Damage Boss", description: "Defeat the boss without taking damage",
            surface: { [weak owner] in owner?.view }, valid: { valid }
        )
        XCTAssertTrue(labels(in: owner.view).contains("🎯 No Damage Boss"))
        XCTAssertTrue(labels(in: owner.view).contains("Defeat the boss without taking damage"))
        XCTAssertEqual(owner.view.subviews.filter { $0.accessibilityIdentifier == "rb.achievement.challenge.overlay" }.count, 1)

        AchievementToastPresenter.updateChallenge(
            on: owner, achievementID: id2, active: true,
            title: "Speed Runner", description: "Finish stage under 60 seconds",
            surface: { [weak owner] in owner?.view }, valid: { valid }
        )
        XCTAssertTrue(labels(in: owner.view).contains("🎯 Speed Runner (+1)"))
        XCTAssertTrue(labels(in: owner.view).contains("Finish stage under 60 seconds"))
        XCTAssertEqual(owner.view.subviews.filter { $0.accessibilityIdentifier == "rb.achievement.challenge.overlay" }.count, 1)

        provider.setLanguage("ja")
        let refreshed = try await waitFor { self.labels(in: owner.view).contains("🎯 [ja-JP] Speed Runner (+1)") }
        XCTAssertTrue(refreshed)

        // Unlocking challenge #2 removes it from the challenge pill and reveals #1.
        provider.setLanguage("en")
        AchievementToastPresenter.present(
            on: owner, achievementID: id2, title: "Speed Runner",
            description: "Finish stage under 60 seconds", suffix: "10", duration: 1, kind: 1,
            surface: { [weak owner] in owner?.view }, valid: { valid }
        )
        let fellBack = try await waitFor { self.labels(in: owner.view).contains("🎯 No Damage Boss") }
        XCTAssertTrue(fellBack)
        XCTAssertFalse(labels(in: owner.view).contains("🎯 Speed Runner (+1)"))

        // Hiding the last challenge removes the challenge overlay cleanly.
        AchievementToastPresenter.updateChallenge(
            on: owner, achievementID: id1, active: false,
            title: "", description: "",
            surface: { [weak owner] in owner?.view }, valid: { valid }
        )
        XCTAssertEqual(owner.view.subviews.filter { $0.accessibilityIdentifier == "rb.achievement.challenge.overlay" }.count, 0)

        valid = false
        let allDismissed = try await waitFor { owner.view.subviews.allSatisfy { !($0 is UIVisualEffectView) } }
        XCTAssertTrue(allDismissed)
    }

    func testChallengeIndicatorClearsExplicitlyAndWhenSessionInvalidates() async throws {
        let provider = AchievementTextProvider.shared
        provider.setLanguage("en")
        let (window, owner) = makeSurface()
        defer {
            AchievementToastPresenter.clearChallenges(on: owner)
            window.isHidden = true
            window.rootViewController = nil
        }
        XCTAssertTrue(owner.view.window === window)
        var valid = true

        AchievementToastPresenter.updateChallenge(
            on: owner, achievementID: 910010, active: true,
            title: "Stealth Clear", description: "Complete the mission unseen",
            surface: { [weak owner] in owner?.view }, valid: { valid }
        )
        XCTAssertEqual(owner.view.subviews.filter { $0.accessibilityIdentifier == "rb.achievement.challenge.overlay" }.count, 1)

        AchievementToastPresenter.clearChallenges(on: owner)
        XCTAssertEqual(owner.view.subviews.filter { $0.accessibilityIdentifier == "rb.achievement.challenge.overlay" }.count, 0)

        AchievementToastPresenter.updateChallenge(
            on: owner, achievementID: 910011, active: true,
            title: "Pacifist", description: "Reach the exit without attacking",
            surface: { [weak owner] in owner?.view }, valid: { valid }
        )
        XCTAssertEqual(owner.view.subviews.filter { $0.accessibilityIdentifier == "rb.achievement.challenge.overlay" }.count, 1)

        valid = false
        let dismissed = try await waitFor {
            owner.view.subviews.allSatisfy { $0.accessibilityIdentifier != "rb.achievement.challenge.overlay" }
        }
        XCTAssertTrue(dismissed, "Challenge overlay must vanish when session validity ends")
    }

    func testAchievementListGroupsActiveChallengesFiltersAndTranslatesLive() async throws {
        let provider = AchievementTextProvider.shared
        provider.configure(translator: SlowTranslator())
        provider.setLanguage("en")
        let (window, _) = makeSurface()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            provider.setLanguage("en")
        }

        XCTAssertEqual(AchievementListViewController.menuTitle(forLocale: "fr"), "Succès")
        XCTAssertEqual(AchievementListViewController.menuTitle(forLocale: "en"), "Achievements")
        XCTAssertEqual(AchievementListViewController.menuTitle(forLocale: "ja"), "実績")
        XCTAssertEqual(AchievementListViewController.menuTitle(forLocale: "zh-Hant"), "成就")

        let idChallenge = Int.random(in: 1_000_000_000...1_249_999_999)
        let idProgress = Int.random(in: 1_250_000_000...1_499_999_999)
        let idLocked = Int.random(in: 1_500_000_000...1_749_999_999)
        let idUnlocked = Int.random(in: 1_750_000_000...1_999_999_999)

        let items: [NSDictionary] = [
            ["id": idLocked, "title": "Secret Room", "description": "Find the hidden warp", "points": 10, "unlocked": false],
            ["id": idUnlocked, "title": "First Step", "description": "Clear Stage 1", "points": 5, "unlocked": true],
            ["id": idProgress, "title": "Coin Collector", "description": "Collect 10 coins", "points": 15, "unlocked": false, "progress": "3/10", "progressPercent": 30.0],
            ["id": idChallenge, "title": "Untouchable", "description": "Beat boss without taking damage", "points": 25, "unlocked": false, "activeChallenge": true]
        ]

        var resumed = false
        let listVC = AchievementListViewController(
            gameTitle: "Super Test World",
            summary: nil,
            items: items,
            locale: "fr",
            onCloseAndResume: { resumed = true }
        )
        let nav = UINavigationController(rootViewController: listVC)
        window.rootViewController = nav
        nav.loadViewIfNeeded()
        listVC.loadViewIfNeeded()
        listVC.view.layoutIfNeeded()

        XCTAssertEqual(listVC.title, "Succès")
        XCTAssertEqual(listVC.numberOfSections(in: listVC.tableView), 4)
        XCTAssertEqual(listVC.tableView(listVC.tableView, titleForHeaderInSection: 0), "Défis actifs (1)")
        XCTAssertEqual(listVC.tableView(listVC.tableView, titleForHeaderInSection: 1), "En cours (1)")
        XCTAssertEqual(listVC.tableView(listVC.tableView, titleForHeaderInSection: 2), "À débloquer (1)")
        XCTAssertEqual(listVC.tableView(listVC.tableView, titleForHeaderInSection: 3), "Débloqués (1)")

        // Trigger filter switch to "Débloqués" (index 2) and "À faire" (index 1).
        func findSegmented(in view: UIView) -> UISegmentedControl? {
            if let s = view as? UISegmentedControl { return s }
            for sub in view.subviews { if let found = findSegmented(in: sub) { return found } }
            return nil
        }
        let filter = try XCTUnwrap(findSegmented(in: listVC.tableView))
        filter.selectedSegmentIndex = 2
        filter.sendActions(for: .valueChanged)
        XCTAssertEqual(listVC.numberOfSections(in: listVC.tableView), 1)
        XCTAssertEqual(listVC.tableView(listVC.tableView, titleForHeaderInSection: 0), "Débloqués (1)")

        filter.selectedSegmentIndex = 1
        filter.sendActions(for: .valueChanged)
        XCTAssertEqual(listVC.numberOfSections(in: listVC.tableView), 3)
        XCTAssertEqual(listVC.tableView(listVC.tableView, titleForHeaderInSection: 0), "Défis actifs (1)")

        // Live translation update refreshes visible rows.
        provider.setLanguage("ja")
        let translated = try await waitFor {
            let cell = listVC.tableView(listVC.tableView, cellForRowAt: IndexPath(row: 0, section: 0))
            return self.labels(in: cell).contains("[ja-JP] Untouchable")
        }
        XCTAssertTrue(translated)

        // Empty list renders cleanly with fallback background view.
        let emptyVC = AchievementListViewController(
            gameTitle: "No Set Game", summary: nil, items: [], locale: "en", onCloseAndResume: nil
        )
        emptyVC.loadViewIfNeeded()
        XCTAssertEqual(emptyVC.numberOfSections(in: emptyVC.tableView), 0)
        XCTAssertNotNil(emptyVC.tableView.backgroundView)
        XCTAssertFalse(resumed)
    }
}
