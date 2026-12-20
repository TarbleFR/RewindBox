import UIKit
import Combine

/// Display-only in-game RetroAchievements browser shared across all native
/// RewindBox pause menus. Reads immutable item snapshots from the host engine
/// and resolves live localized titles/descriptions via `AchievementTextProvider`.
@objc(RBAchievementListViewController)
@MainActor
public final class AchievementListViewController: UITableViewController {
    private enum Filter: Int, CaseIterable {
        case all = 0
        case locked = 1
        case unlocked = 2
    }

    private struct Section {
        let title: String
        let items: [Item]
    }

    private struct Item {
        let id: Int
        let source: AchievementSource
        let points: Int
        let unlocked: Bool
        let activeChallenge: Bool
        let progress: String
        let progressPercent: Float
        let unofficial: Bool
    }

    private static let cellReuseID = "RBAchievementListCell"

    private let gameTitle: String
    private let summaryText: String
    private let localeCode: String
    private let allItems: [Item]
    private let onCloseAndResume: (() -> Void)?

    private var filter: Filter = .all
    private var sections: [Section] = []
    private var revisionObserver: AnyCancellable?
    private var emptyLabel: UILabel?

    @objc(menuTitleForLocale:)
    public nonisolated static func menuTitle(forLocale locale: String?) -> String {
        localized("title", locale: locale)
    }

    @objc(initWithGameTitle:summary:items:locale:onCloseAndResume:)
    public init(gameTitle: String, summary: String?, items: [NSDictionary],
                locale: String?, onCloseAndResume: (() -> Void)?) {
        self.gameTitle = gameTitle
        self.summaryText = summary ?? ""
        self.localeCode = Self.canonicalLocaleKey(locale)
        self.onCloseAndResume = onCloseAndResume
        self.allItems = items.compactMap { Self.parseItem($0) }
        super.init(style: .insetGrouped)
        self.title = Self.localized("title", locale: locale)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .systemGroupedBackground
        tableView.backgroundColor = .systemGroupedBackground
        tableView.separatorColor = UIColor.separator.withAlphaComponent(0.35)
        tableView.allowsSelection = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 76
        tableView.accessibilityIdentifier = "rb.achievements.list.table"
        tableView.register(AchievementListCell.self, forCellReuseIdentifier: Self.cellReuseID)

        if onCloseAndResume != nil {
            navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: text("resume"),
                style: .done,
                target: self,
                action: #selector(resumeTapped)
            )
        }

        let sources = allItems.filter { $0.id > 0 }.map(\.source)
        if !sources.isEmpty {
            AchievementTextProvider.shared.prefetch(sources)
        }

        configureHeader()
        rebuildSections()

        revisionObserver = AchievementTextProvider.shared.$revision.dropFirst().sink { [weak self] _ in
            self?.tableView.reloadData()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        resizeTableHeaderIfNeeded()
    }

    @objc private func resumeTapped() {
        onCloseAndResume?()
    }

    @objc private func filterChanged(_ sender: UISegmentedControl) {
        guard let next = Filter(rawValue: sender.selectedSegmentIndex), next != filter else { return }
        filter = next
        rebuildSections()
        tableView.reloadData()
    }

    private func configureHeader() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: max(320, view.bounds.width), height: 100))
        container.backgroundColor = .clear

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        if !gameTitle.isEmpty {
            let gameLabel = UILabel()
            gameLabel.text = gameTitle
            gameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
            gameLabel.textColor = .white
            gameLabel.numberOfLines = 2
            stack.addArrangedSubview(gameLabel)
        }

        let subtitle = computedSummary()
        if !subtitle.isEmpty {
            let summaryLabel = UILabel()
            summaryLabel.text = subtitle
            summaryLabel.font = .systemFont(ofSize: 13)
            summaryLabel.textColor = .secondaryLabel
            summaryLabel.numberOfLines = 2
            summaryLabel.accessibilityIdentifier = "rb.achievements.list.summary"
            stack.addArrangedSubview(summaryLabel)
        }

        if !allItems.isEmpty {
            let lockedCount = allItems.filter { !$0.unlocked }.count
            let unlockedCount = allItems.count - lockedCount
            let segmented = UISegmentedControl(items: [
                "\(text("filterAll")) (\(allItems.count))",
                "\(text("filterLocked")) (\(lockedCount))",
                "\(text("filterUnlocked")) (\(unlockedCount))"
            ])
            segmented.selectedSegmentIndex = filter.rawValue
            segmented.accessibilityIdentifier = "rb.achievements.list.filter"
            segmented.addTarget(self, action: #selector(filterChanged(_:)), for: .valueChanged)
            stack.addArrangedSubview(segmented)
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])

        tableView.tableHeaderView = container
        resizeTableHeaderIfNeeded()
    }

    private func resizeTableHeaderIfNeeded() {
        guard let header = tableView.tableHeaderView else { return }
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let targetSize = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let fitted = header.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        if abs(header.frame.height - fitted.height) > 0.5 || abs(header.frame.width - width) > 0.5 {
            header.frame = CGRect(x: 0, y: 0, width: width, height: fitted.height)
            tableView.tableHeaderView = header
        }
    }

    private func computedSummary() -> String {
        if !summaryText.isEmpty { return summaryText }
        guard !allItems.isEmpty else { return "" }
        let unlocked = allItems.filter(\.unlocked)
        let earnedPoints = unlocked.reduce(0) { $0 + $1.points }
        let totalPoints = allItems.reduce(0) { $0 + $1.points }
        if totalPoints > 0 {
            return "\(unlocked.count)/\(allItems.count) \(text("unlockedSuffix")) · \(earnedPoints)/\(totalPoints) \(text("pointsUnit"))"
        }
        return "\(unlocked.count)/\(allItems.count) \(text("unlockedSuffix"))"
    }

    private func rebuildSections() {
        var built: [Section] = []
        let filtered: [Item]
        switch filter {
        case .all:
            filtered = allItems
        case .locked:
            filtered = allItems.filter { !$0.unlocked }
        case .unlocked:
            filtered = allItems.filter(\.unlocked)
        }

        let challenges = filtered.filter { !$0.unlocked && $0.activeChallenge }
        let inProgress = filtered.filter { !$0.unlocked && !$0.activeChallenge && !$0.progress.isEmpty }
        let locked = filtered.filter { !$0.unlocked && !$0.activeChallenge && $0.progress.isEmpty }
        let unlocked = filtered.filter(\.unlocked)

        if !challenges.isEmpty {
            built.append(Section(title: text("sectionChallenges"), items: challenges))
        }
        if !inProgress.isEmpty {
            built.append(Section(title: text("sectionInProgress"), items: inProgress))
        }
        if !locked.isEmpty {
            built.append(Section(title: text("sectionLocked"), items: locked))
        }
        if !unlocked.isEmpty {
            built.append(Section(title: text("sectionUnlocked"), items: unlocked))
        }

        sections = built
        updateEmptyBackground()
    }

    private func updateEmptyBackground() {
        if !sections.isEmpty {
            tableView.backgroundView = nil
            return
        }
        let label = emptyLabel ?? {
            let l = UILabel()
            l.textAlignment = .center
            l.numberOfLines = 0
            l.font = .systemFont(ofSize: 15)
            l.textColor = .secondaryLabel
            l.accessibilityIdentifier = "rb.achievements.list.empty"
            emptyLabel = l
            return l
        }()
        if allItems.isEmpty {
            label.text = summaryText.isEmpty ? text("emptyNoSet") : summaryText
        } else if filter == .unlocked {
            label.text = text("emptyNoneUnlocked")
        } else {
            label.text = text("emptyAllUnlocked")
        }
        let wrapper = UIView()
        label.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 28),
            label.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -28)
        ])
        tableView.backgroundView = wrapper
    }

    // MARK: - UITableViewDataSource

    public override func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    public override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].items.count
    }

    public override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let s = sections[section]
        return "\(s.title) (\(s.items.count))"
    }

    public override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: Self.cellReuseID, for: indexPath) as? AchievementListCell else {
            return UITableViewCell()
        }
        let item = sections[indexPath.section].items[indexPath.row]
        let localizedText = item.id > 0
            ? AchievementTextProvider.shared.text(for: item.source)
            : LocalizedAchievementText(title: item.source.title, description: item.source.description, provenance: .original)
        let pointsLabel = item.points > 0 ? "\(item.points) \(text("pointsUnit"))" : ""
        let badgeSymbol: String
        let badgeTint: UIColor
        if item.unlocked {
            badgeSymbol = "🏆"
            badgeTint = .systemGreen
        } else if item.activeChallenge {
            badgeSymbol = "🎯"
            badgeTint = .systemYellow
        } else if !item.progress.isEmpty {
            badgeSymbol = "⏳"
            badgeTint = .systemCyan
        } else {
            badgeSymbol = "🔒"
            badgeTint = .secondaryLabel
        }
        cell.configure(
            badge: badgeSymbol,
            badgeTint: badgeTint,
            title: localizedText.title,
            description: localizedText.description,
            points: pointsLabel,
            progress: item.unlocked ? "" : item.progress,
            progressFraction: item.unlocked ? nil : (item.progressPercent > 0 ? min(1, max(0, item.progressPercent / 100)) : nil),
            unlocked: item.unlocked,
            unofficialBadge: item.unofficial ? text("unofficial") : nil
        )
        return cell
    }

    // MARK: - Parsing & Localization

    private static func parseItem(_ dict: NSDictionary) -> Item? {
        let title = (dict["title"] as? String) ?? ""
        let description = (dict["description"] as? String) ?? ""
        if title.isEmpty && description.isEmpty { return nil }
        let id = (dict["id"] as? NSNumber)?.intValue ?? 0
        let points = (dict["points"] as? NSNumber)?.intValue ?? 0
        let unlocked = (dict["unlocked"] as? NSNumber)?.boolValue ?? false
        let activeChallenge = (dict["activeChallenge"] as? NSNumber)?.boolValue ?? false
        let progress = (dict["progress"] as? String) ?? ""
        let progressPercent = (dict["progressPercent"] as? NSNumber)?.floatValue ?? 0
        let unofficial = (dict["unofficial"] as? NSNumber)?.boolValue ?? false
        return Item(
            id: id,
            source: AchievementSource(id: id, title: title, description: description),
            points: points,
            unlocked: unlocked,
            activeChallenge: activeChallenge,
            progress: progress,
            progressPercent: progressPercent,
            unofficial: unofficial
        )
    }

    private func text(_ key: String) -> String {
        Self.catalog[localeCode]?[key] ?? Self.catalog["en"]?[key] ?? key
    }

    private nonisolated static func localized(_ key: String, locale: String?) -> String {
        let code = canonicalLocaleKey(locale)
        return catalog[code]?[key] ?? catalog["en"]?[key] ?? key
    }

    private nonisolated static func canonicalLocaleKey(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "en" }
        let normalized = raw.replacingOccurrences(of: "-", with: "_")
        if catalog[normalized] != nil { return normalized }
        let lower = normalized.lowercased()
        if lower.hasPrefix("zh_hant") || lower.hasPrefix("zh_tw") || lower.hasPrefix("zh_hk") {
            return "zh_Hant"
        }
        let base = lower.split(separator: "_").first.map(String.init) ?? "en"
        return catalog[base] != nil ? base : "en"
    }

    private nonisolated static let catalog: [String: [String: String]] = [
        "en": [
            "title": "Achievements",
            "resume": "Resume",
            "filterAll": "All",
            "filterLocked": "To do",
            "filterUnlocked": "Unlocked",
            "sectionChallenges": "Active Challenges",
            "sectionInProgress": "In Progress",
            "sectionLocked": "Locked",
            "sectionUnlocked": "Unlocked",
            "unlockedSuffix": "unlocked",
            "pointsUnit": "pts",
            "unofficial": "Unofficial",
            "emptyNoSet": "No RetroAchievements available for this game.",
            "emptyNoneUnlocked": "No achievements unlocked yet.",
            "emptyAllUnlocked": "All achievements unlocked!"
        ],
        "fr": [
            "title": "Succès",
            "resume": "Reprendre",
            "filterAll": "Tous",
            "filterLocked": "À faire",
            "filterUnlocked": "Débloqués",
            "sectionChallenges": "Défis actifs",
            "sectionInProgress": "En cours",
            "sectionLocked": "À débloquer",
            "sectionUnlocked": "Débloqués",
            "unlockedSuffix": "débloqués",
            "pointsUnit": "pts",
            "unofficial": "Non officiel",
            "emptyNoSet": "Aucun succès RetroAchievements disponible pour ce jeu.",
            "emptyNoneUnlocked": "Aucun succès débloqué pour le moment.",
            "emptyAllUnlocked": "Tous les succès sont débloqués !"
        ],
        "es": [
            "title": "Logros",
            "resume": "Reanudar",
            "filterAll": "Todos",
            "filterLocked": "Pendientes",
            "filterUnlocked": "Desbloqueados",
            "sectionChallenges": "Desafíos activos",
            "sectionInProgress": "En curso",
            "sectionLocked": "Bloqueados",
            "sectionUnlocked": "Desbloqueados",
            "unlockedSuffix": "desbloqueados",
            "pointsUnit": "pts",
            "unofficial": "No oficial",
            "emptyNoSet": "No hay logros de RetroAchievements para este juego.",
            "emptyNoneUnlocked": "Aún no has desbloqueado ningún logro.",
            "emptyAllUnlocked": "¡Todos los logros desbloqueados!"
        ],
        "de": [
            "title": "Erfolge",
            "resume": "Fortsetzen",
            "filterAll": "Alle",
            "filterLocked": "Offen",
            "filterUnlocked": "Freigeschaltet",
            "sectionChallenges": "Aktive Herausforderungen",
            "sectionInProgress": "In Arbeit",
            "sectionLocked": "Gesperrt",
            "sectionUnlocked": "Freigeschaltet",
            "unlockedSuffix": "freigeschaltet",
            "pointsUnit": "Pkt.",
            "unofficial": "Inoffiziell",
            "emptyNoSet": "Keine RetroAchievements für dieses Spiel verfügbar.",
            "emptyNoneUnlocked": "Noch keine Erfolge freigeschaltet.",
            "emptyAllUnlocked": "Alle Erfolge freigeschaltet!"
        ],
        "it": [
            "title": "Obiettivi",
            "resume": "Riprendi",
            "filterAll": "Tutti",
            "filterLocked": "Da fare",
            "filterUnlocked": "Sbloccati",
            "sectionChallenges": "Sfide attive",
            "sectionInProgress": "In corso",
            "sectionLocked": "Bloccati",
            "sectionUnlocked": "Sbloccati",
            "unlockedSuffix": "sbloccati",
            "pointsUnit": "pt",
            "unofficial": "Non ufficiale",
            "emptyNoSet": "Nessun obiettivo RetroAchievements disponibile per questo gioco.",
            "emptyNoneUnlocked": "Nessun obiettivo sbloccato finora.",
            "emptyAllUnlocked": "Tutti gli obiettivi sbloccati!"
        ],
        "pt": [
            "title": "Conquistas",
            "resume": "Continuar",
            "filterAll": "Todas",
            "filterLocked": "Pendentes",
            "filterUnlocked": "Desbloqueadas",
            "sectionChallenges": "Desafios ativos",
            "sectionInProgress": "Em andamento",
            "sectionLocked": "Bloqueadas",
            "sectionUnlocked": "Desbloqueadas",
            "unlockedSuffix": "desbloqueadas",
            "pointsUnit": "pts",
            "unofficial": "Não oficial",
            "emptyNoSet": "Nenhuma conquista RetroAchievements disponível para este jogo.",
            "emptyNoneUnlocked": "Nenhuma conquista desbloqueada ainda.",
            "emptyAllUnlocked": "Todas as conquistas desbloqueadas!"
        ],
        "ru": [
            "title": "Достижения",
            "resume": "Продолжить",
            "filterAll": "Все",
            "filterLocked": "Осталось",
            "filterUnlocked": "Открытые",
            "sectionChallenges": "Активные испытания",
            "sectionInProgress": "В процессе",
            "sectionLocked": "Закрытые",
            "sectionUnlocked": "Открытые",
            "unlockedSuffix": "открыто",
            "pointsUnit": "очк.",
            "unofficial": "Неофиц.",
            "emptyNoSet": "Для этой игры нет достижений RetroAchievements.",
            "emptyNoneUnlocked": "Пока нет открытых достижений.",
            "emptyAllUnlocked": "Все достижения открыты!"
        ],
        "zh": [
            "title": "成就",
            "resume": "继续游戏",
            "filterAll": "全部",
            "filterLocked": "未解锁",
            "filterUnlocked": "已解锁",
            "sectionChallenges": "进行中的挑战",
            "sectionInProgress": "进行中",
            "sectionLocked": "未解锁",
            "sectionUnlocked": "已解锁",
            "unlockedSuffix": "已解锁",
            "pointsUnit": "分",
            "unofficial": "非官方",
            "emptyNoSet": "此游戏暂无 RetroAchievements 成就。",
            "emptyNoneUnlocked": "尚未解锁任何成就。",
            "emptyAllUnlocked": "所有成就均已解锁！"
        ],
        "zh_Hant": [
            "title": "成就",
            "resume": "繼續遊戲",
            "filterAll": "全部",
            "filterLocked": "未解鎖",
            "filterUnlocked": "已解鎖",
            "sectionChallenges": "進行中的挑戰",
            "sectionInProgress": "進行中",
            "sectionLocked": "未解鎖",
            "sectionUnlocked": "已解鎖",
            "unlockedSuffix": "已解鎖",
            "pointsUnit": "分",
            "unofficial": "非官方",
            "emptyNoSet": "此遊戲暫無 RetroAchievements 成就。",
            "emptyNoneUnlocked": "尚未解鎖任何成就。",
            "emptyAllUnlocked": "所有成就均已解鎖！"
        ],
        "ja": [
            "title": "実績",
            "resume": "再開",
            "filterAll": "すべて",
            "filterLocked": "未解除",
            "filterUnlocked": "解除済み",
            "sectionChallenges": "進行中のチャレンジ",
            "sectionInProgress": "進行中",
            "sectionLocked": "未解除",
            "sectionUnlocked": "解除済み",
            "unlockedSuffix": "解除",
            "pointsUnit": "pts",
            "unofficial": "非公式",
            "emptyNoSet": "このゲームで利用できる RetroAchievements はありません。",
            "emptyNoneUnlocked": "まだ解除された実績はありません。",
            "emptyAllUnlocked": "すべての実績を解除しました！"
        ],
        "ko": [
            "title": "도전 과제",
            "resume": "계속하기",
            "filterAll": "전체",
            "filterLocked": "미달성",
            "filterUnlocked": "달성",
            "sectionChallenges": "진행 중인 챌린지",
            "sectionInProgress": "진행 중",
            "sectionLocked": "미달성",
            "sectionUnlocked": "달성",
            "unlockedSuffix": "달성",
            "pointsUnit": "점",
            "unofficial": "비공식",
            "emptyNoSet": "이 게임에는 RetroAchievements 도전 과제가 없습니다.",
            "emptyNoneUnlocked": "아직 달성한 도전 과제가 없습니다.",
            "emptyAllUnlocked": "모든 도전 과제를 달성했습니다!"
        ],
        "id": [
            "title": "Pencapaian",
            "resume": "Lanjutkan",
            "filterAll": "Semua",
            "filterLocked": "Tersisa",
            "filterUnlocked": "Terbuka",
            "sectionChallenges": "Tantangan Aktif",
            "sectionInProgress": "Berlangsung",
            "sectionLocked": "Terkunci",
            "sectionUnlocked": "Terbuka",
            "unlockedSuffix": "terbuka",
            "pointsUnit": "poin",
            "unofficial": "Tidak resmi",
            "emptyNoSet": "Tidak ada RetroAchievements untuk game ini.",
            "emptyNoneUnlocked": "Belum ada pencapaian yang terbuka.",
            "emptyAllUnlocked": "Semua pencapaian telah terbuka!"
        ]
    ]
}

@MainActor
private final class AchievementListCell: UITableViewCell {
    private let badgeLabel = UILabel()
    private let titleLabel = UILabel()
    private let metaLabel = UILabel()
    private let descriptionLabel = UILabel()
    private let progressBar = UIProgressView(progressViewStyle: .default)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .secondarySystemGroupedBackground

        badgeLabel.font = .systemFont(ofSize: 20)
        badgeLabel.textAlignment = .center
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.numberOfLines = 2

        metaLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        metaLabel.textAlignment = .right
        metaLabel.setContentHuggingPriority(.required, for: .horizontal)
        metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        descriptionLabel.font = .systemFont(ofSize: 13)
        descriptionLabel.textColor = .secondaryLabel
        descriptionLabel.numberOfLines = 4

        progressBar.trackTintColor = UIColor.white.withAlphaComponent(0.14)
        progressBar.progressTintColor = .systemCyan
        progressBar.isHidden = true

        let headerRow = UIStackView(arrangedSubviews: [titleLabel, metaLabel])
        headerRow.axis = .horizontal
        headerRow.alignment = .firstBaseline
        headerRow.spacing = 8

        let textStack = UIStackView(arrangedSubviews: [headerRow, descriptionLabel, progressBar])
        textStack.axis = .vertical
        textStack.spacing = 4

        let root = UIStackView(arrangedSubviews: [badgeLabel, textStack])
        root.axis = .horizontal
        root.alignment = .top
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            badgeLabel.widthAnchor.constraint(equalToConstant: 26),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(badge: String, badgeTint: UIColor, title: String, description: String,
                   points: String, progress: String, progressFraction: Float?,
                   unlocked: Bool, unofficialBadge: String?) {
        badgeLabel.text = badge
        titleLabel.text = title
        titleLabel.textColor = unlocked ? .white : UIColor.white.withAlphaComponent(0.92)
        descriptionLabel.text = description
        descriptionLabel.isHidden = description.isEmpty

        var metaParts: [String] = []
        if !progress.isEmpty { metaParts.append(progress) }
        if !points.isEmpty { metaParts.append(points) }
        if let unofficialBadge, !unofficialBadge.isEmpty { metaParts.append(unofficialBadge) }
        metaLabel.text = metaParts.joined(separator: " · ")
        metaLabel.textColor = !progress.isEmpty ? .systemCyan : badgeTint
        metaLabel.isHidden = metaParts.isEmpty

        if let fraction = progressFraction {
            progressBar.progress = fraction
            progressBar.isHidden = false
        } else {
            progressBar.isHidden = true
        }
    }
}
