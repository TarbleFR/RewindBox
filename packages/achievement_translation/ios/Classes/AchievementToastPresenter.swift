import UIKit
import Combine

/// Independent of award state. Each owner gets an ordered unlock display queue;
/// each translation lookup and displayed toast has a bounded lifetime.
@objc(RBAchievementToast)
@MainActor
public final class AchievementToastPresenter: NSObject {
    private final class Queue {
        weak var owner: UIViewController?
        var tail: Task<Void, Never>?
        var count = 0
        var progressID: UUID?
        var progress: Task<Void, Never>?
        init(owner: UIViewController) { self.owner = owner }
    }
    @MainActor
    private final class ChallengeHost {
        weak var owner: UIViewController?
        var challenges: [AchievementSource] = []
        var surface: () -> UIView?
        var valid: () -> Bool
        var panel: UIVisualEffectView?
        var titleLabel: UILabel?
        var descriptionLabel: UILabel?
        var attachedSurface: UIView?
        var surfaceConstraints: [NSLayoutConstraint] = []
        var observer: AnyCancellable?
        var watcher: Task<Void, Never>?

        init(owner: UIViewController, surface: @escaping () -> UIView?, valid: @escaping () -> Bool) {
            self.owner = owner
            self.surface = surface
            self.valid = valid
        }

        func tearDown() {
            watcher?.cancel()
            watcher = nil
            observer?.cancel()
            observer = nil
            NSLayoutConstraint.deactivate(surfaceConstraints)
            surfaceConstraints = []
            panel?.removeFromSuperview()
            panel = nil
            titleLabel = nil
            descriptionLabel = nil
            attachedSurface = nil
            challenges.removeAll()
        }
    }

    private static var queues: [ObjectIdentifier: Queue] = [:]
    private static var challengeHosts: [ObjectIdentifier: ChallengeHost] = [:]

    @objc(presentOn:achievementID:title:description:suffix:duration:kind:surface:valid:)
    public static func present(on owner: UIViewController, achievementID: Int, title: String,
                               description: String, suffix: String, duration: Double,
                               kind: Int, surface: @escaping () -> UIView?, valid: @escaping () -> Bool) {
        if kind == 1 && achievementID > 0 {
            removeChallenge(achievementID: achievementID, on: owner)
        }
        queues = queues.filter { $0.value.owner != nil || $0.value.count > 0 }
        let identity = ObjectIdentifier(owner)
        let queue = queues[identity] ?? Queue(owner: owner)
        queues[identity] = queue
        let isProgress = kind == 2
        // Kind 3: RetroAchievements launch status. Its text is already
        // localized by the app catalogs; it shares the unlock FIFO so a status
        // and an unlock never overlap, but has no trophy or translation note.
        let isStatus = kind == 3
        // Progress is coalesced and never occupies/delays the unlock FIFO.
        if isProgress && queue.count > 0 { return }
        let token = UUID()
        queue.progress?.cancel()
        if isProgress { queue.progressID = token }
        else { queue.progress = nil; queue.progressID = nil; queue.count += 1 }
        let previous = isProgress ? nil : queue.tail
        let task = Task { @MainActor [weak owner] in
            await previous?.value
            defer {
                if isProgress {
                    if queue.progressID == token { queue.progress = nil; queue.progressID = nil }
                } else {
                    queue.count -= 1
                    if queue.count == 0 { queue.tail = nil }
                }
                if queue.count == 0 && queue.progressID == nil { queues.removeValue(forKey: identity) }
            }
            guard let owner, owner.viewIfLoaded?.window != nil, valid(), !Task.isCancelled else { return }
            let source = AchievementSource(id: achievementID, title: title, description: description)
            let text: LocalizedAchievementText
            if isStatus {
                text = LocalizedAchievementText(title: title, description: description, provenance: .original)
            } else if achievementID > 0 {
                // Frequent progress replaces its predecessor. Waiting here can
                // starve every display while Apple downloads a model; present
                // the current text immediately and let revision refresh it.
                if isProgress {
                    text = AchievementTextProvider.shared.text(for: source)
                } else {
                    text = await AchievementTextProvider.shared.resolve(source, timeout: 0.25)
                }
            } else {
                text = LocalizedAchievementText(title: title, description: description,
                    provenance: .original, fallback: .unavailable)
            }
            guard let initialSurface = surface(), initialSurface.window != nil, valid(), !Task.isCancelled else { return }
            let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
            panel.translatesAutoresizingMaskIntoConstraints = false
            panel.layer.cornerRadius = 12
            panel.clipsToBounds = true
            panel.isUserInteractionEnabled = false
            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = 3
            stack.translatesAutoresizingMaskIntoConstraints = false
            panel.contentView.addSubview(stack)
            @MainActor func add(_ value: String, size: CGFloat, lines: Int) -> UILabel {
                let label = UILabel()
                label.text = value
                label.textColor = .white
                label.textAlignment = .natural
                label.font = .systemFont(ofSize: size)
                label.numberOfLines = lines
                label.accessibilityLabel = value
                label.isHidden = value.isEmpty
                stack.addArrangedSubview(label)
                return label
            }
            let prefix = isStatus ? "" : "🏆 "
            let titleLabel = add(prefix + text.title, size: 15, lines: 2)
            let descriptionLabel = add(text.description, size: 13, lines: 3)
            _ = add(suffix, size: 12, lines: 1) // Points/progress copied verbatim from the core.
            let noticeLabel = add(isStatus ? "" : (AchievementTranslationNotice.text(for: text,
                language: AchievementTextProvider.shared.language) ?? ""), size: 11, lines: 2)
            let observer = AchievementTextProvider.shared.$revision.dropFirst().sink { _ in
                // A status line has no machine translation to refresh.
                guard !isStatus else { return }
                let updated = achievementID > 0 ? AchievementTextProvider.shared.text(for: source) : text
                titleLabel.text = prefix + updated.title
                titleLabel.accessibilityLabel = updated.title
                descriptionLabel.text = updated.description
                descriptionLabel.accessibilityLabel = updated.description
                descriptionLabel.isHidden = updated.description.isEmpty
                let note = AchievementTranslationNotice.text(for: updated, language: AchievementTextProvider.shared.language)
                noticeLabel.text = note
                noticeLabel.isHidden = note == nil
            }
            defer { observer.cancel() }
            var attachedSurface: UIView?
            var surfaceConstraints: [NSLayoutConstraint] = []
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -12),
                stack.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 8),
                stack.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -8)
            ])
            @MainActor func attach(to target: UIView) {
                guard attachedSurface !== target else { return }
                NSLayoutConstraint.deactivate(surfaceConstraints)
                panel.removeFromSuperview()
                target.addSubview(panel)
                attachedSurface = target
                surfaceConstraints = [
                    panel.topAnchor.constraint(equalTo: target.safeAreaLayoutGuide.topAnchor, constant: 8),
                    panel.centerXAnchor.constraint(equalTo: target.centerXAnchor),
                    panel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
                    panel.leadingAnchor.constraint(greaterThanOrEqualTo: target.safeAreaLayoutGuide.leadingAnchor, constant: 12),
                    panel.trailingAnchor.constraint(lessThanOrEqualTo: target.safeAreaLayoutGuide.trailingAnchor, constant: -12)
                ]
                NSLayoutConstraint.activate(surfaceConstraints)
            }
            attach(to: initialSurface)
            // Re-check session ownership while displayed; no toast survives a game switch.
            let deadline = ContinuousClock.now.advanced(by: .seconds(min(8, max(1, duration))))
            while ContinuousClock.now < deadline, valid(), owner.view.window != nil, !Task.isCancelled {
                if let target = surface(), target.window != nil { attach(to: target) }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
            panel.removeFromSuperview()
        }
        if isProgress { queue.progress = task } else { queue.tail = task }
    }

    @objc(updateChallengeOn:achievementID:active:title:description:surface:valid:)
    public static func updateChallenge(on owner: UIViewController, achievementID: Int, active: Bool,
                                       title: String, description: String,
                                       surface: @escaping () -> UIView?, valid: @escaping () -> Bool) {
        pruneChallengeHosts()
        guard achievementID > 0 else { return }
        if !active {
            removeChallenge(achievementID: achievementID, on: owner)
            return
        }
        guard owner.viewIfLoaded?.window != nil, valid(), let initialSurface = surface(),
              initialSurface.window != nil else { return }

        let identity = ObjectIdentifier(owner)
        let host: ChallengeHost
        if let existing = challengeHosts[identity] {
            host = existing
            host.surface = surface
            host.valid = valid
        } else {
            host = ChallengeHost(owner: owner, surface: surface, valid: valid)
            challengeHosts[identity] = host
        }

        let source = AchievementSource(id: achievementID, title: title, description: description)
        host.challenges.removeAll { $0.id == achievementID }
        host.challenges.append(source)

        ensureChallengeOverlay(host: host, identity: identity, owner: owner, target: initialSurface)
        refreshChallengeLabels(host)
    }

    @objc(clearChallengesOn:)
    public static func clearChallenges(on owner: UIViewController) {
        let identity = ObjectIdentifier(owner)
        challengeHosts.removeValue(forKey: identity)?.tearDown()
    }

    private static func pruneChallengeHosts() {
        var stale: [ObjectIdentifier] = []
        for (identity, host) in challengeHosts where host.owner == nil {
            host.tearDown()
            stale.append(identity)
        }
        for identity in stale { challengeHosts.removeValue(forKey: identity) }
    }

    private static func removeChallenge(achievementID: Int, on owner: UIViewController) {
        let identity = ObjectIdentifier(owner)
        guard let host = challengeHosts[identity] else { return }
        host.challenges.removeAll { $0.id == achievementID }
        if host.challenges.isEmpty {
            host.tearDown()
            challengeHosts.removeValue(forKey: identity)
        } else {
            refreshChallengeLabels(host)
        }
    }

    private static func ensureChallengeOverlay(host: ChallengeHost, identity: ObjectIdentifier,
                                               owner: UIViewController, target: UIView) {
        if host.panel == nil {
            let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
            panel.translatesAutoresizingMaskIntoConstraints = false
            panel.layer.cornerRadius = 10
            panel.layer.borderWidth = 1
            panel.layer.borderColor = UIColor.systemYellow.withAlphaComponent(0.45).cgColor
            panel.clipsToBounds = true
            panel.isUserInteractionEnabled = false
            panel.accessibilityIdentifier = "rb.achievement.challenge.overlay"

            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false
            panel.contentView.addSubview(stack)

            let titleLabel = UILabel()
            titleLabel.textColor = .white
            titleLabel.textAlignment = .natural
            titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
            titleLabel.numberOfLines = 1
            titleLabel.lineBreakMode = .byTruncatingTail
            stack.addArrangedSubview(titleLabel)

            let descriptionLabel = UILabel()
            descriptionLabel.textColor = UIColor.white.withAlphaComponent(0.85)
            descriptionLabel.textAlignment = .natural
            descriptionLabel.font = .systemFont(ofSize: 11)
            descriptionLabel.numberOfLines = 2
            descriptionLabel.lineBreakMode = .byTruncatingTail
            stack.addArrangedSubview(descriptionLabel)

            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 10),
                stack.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -10),
                stack.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 6),
                stack.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -6)
            ])

            host.panel = panel
            host.titleLabel = titleLabel
            host.descriptionLabel = descriptionLabel
        }

        attachChallengePanel(host, to: target)

        if host.observer == nil {
            host.observer = AchievementTextProvider.shared.$revision.dropFirst().sink { [weak owner] _ in
                guard owner != nil, let activeHost = challengeHosts[identity] else { return }
                refreshChallengeLabels(activeHost)
            }
        }

        if host.watcher == nil {
            host.watcher = Task { @MainActor [weak owner] in
                while !Task.isCancelled {
                    guard let owner, let activeHost = challengeHosts[identity],
                          activeHost.valid(), owner.viewIfLoaded?.window != nil else {
                        challengeHosts.removeValue(forKey: identity)?.tearDown()
                        return
                    }
                    if let nextSurface = activeHost.surface(), nextSurface.window != nil {
                        attachChallengePanel(activeHost, to: nextSurface)
                    }
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
                }
            }
        }
    }

    private static func attachChallengePanel(_ host: ChallengeHost, to target: UIView) {
        guard let panel = host.panel, host.attachedSurface !== target else { return }
        NSLayoutConstraint.deactivate(host.surfaceConstraints)
        panel.removeFromSuperview()
        target.addSubview(panel)
        host.attachedSurface = target
        host.surfaceConstraints = [
            panel.bottomAnchor.constraint(equalTo: target.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            panel.centerXAnchor.constraint(equalTo: target.centerXAnchor),
            panel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            panel.leadingAnchor.constraint(greaterThanOrEqualTo: target.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            panel.trailingAnchor.constraint(lessThanOrEqualTo: target.safeAreaLayoutGuide.trailingAnchor, constant: -12)
        ]
        NSLayoutConstraint.activate(host.surfaceConstraints)
    }

    private static func refreshChallengeLabels(_ host: ChallengeHost) {
        guard let current = host.challenges.last,
              let titleLabel = host.titleLabel,
              let descriptionLabel = host.descriptionLabel else { return }
        let text = AchievementTextProvider.shared.text(for: current)
        let extra = host.challenges.count - 1
        let countSuffix = extra > 0 ? " (+\(extra))" : ""
        let renderedTitle = "🎯 " + text.title + countSuffix
        titleLabel.text = renderedTitle
        titleLabel.accessibilityLabel = renderedTitle
        descriptionLabel.text = text.description
        descriptionLabel.accessibilityLabel = text.description
        descriptionLabel.isHidden = text.description.isEmpty
    }
}
