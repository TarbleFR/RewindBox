import UIKit

/// Native RewindBox in-game "Traduction automatique" menu controller.
/// Shared across every emulation engine (S2Arm, MeloNX, RPCS3, ARMSX2, DolphiniOS, Libretro, XeniOS).
@MainActor
public final class RBTranslationMenuViewController: UITableViewController {
    private enum Section: Int, CaseIterable {
        case general
        case languages
        case mode
        case display
        case models
        case scope
    }

    private let gameId: String?
    private let gameTitle: String?
    private let uiLocale: String
    private let store: RBTranslationSettingsStore
    private let translator: any RBTextTranslating
    private let metricsProvider: (() -> RBTranslationMetricsSnapshot)?
    private let onSettingsChanged: (RBTranslationSettings) -> Void
    private let onManualTranslateRequested: () -> Void
    private let onClearCacheRequested: () -> Void
    private let onDismiss: (() -> Void)?

    private var settings: RBTranslationSettings
    private var saveForThisGameOnly: Bool
    private var supportedLanguages: [String] = RBTranslationLocale.preferredLanguageCodes
    private var modelStatus: RBTranslationAvailabilityState = .unknown
    private var isCheckingModel: Bool = false
    private var isPreparingModel: Bool = false
    private var statusBanner: String?

    private static let accentColor = UIColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 1.0)
    private static let quickPreloadSources = ["ja", "en", "zh-Hans", "ko"]

    public init(
        gameId: String?,
        gameTitle: String?,
        locale: String?,
        store: RBTranslationSettingsStore = .shared,
        translator: any RBTextTranslating = RBTranslationAppleEngine.shared,
        metricsProvider: (() -> RBTranslationMetricsSnapshot)? = nil,
        onSettingsChanged: @escaping (RBTranslationSettings) -> Void,
        onManualTranslateRequested: @escaping () -> Void,
        onClearCacheRequested: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.gameId = RBTranslationSettingsStore.canonicalGameKey(gameId)
        self.gameTitle = gameTitle
        self.uiLocale = RBTranslationLocale.normalizedAppLocale(locale)
        self.store = store
        self.translator = translator
        self.metricsProvider = metricsProvider
        self.onSettingsChanged = onSettingsChanged
        self.onManualTranslateRequested = onManualTranslateRequested
        self.onClearCacheRequested = onClearCacheRequested
        self.onDismiss = onDismiss
        self.settings = store.settings(forGameId: gameId)
        self.saveForThisGameOnly = store.hasOverride(forGameId: gameId) || (self.gameId != nil)
        super.init(style: .insetGrouped)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.tintColor = Self.accentColor
        navigationController?.overrideUserInterfaceStyle = .dark
        navigationController?.navigationBar.tintColor = Self.accentColor
        tableView.backgroundColor = UIColor(red: 0.06, green: 0.06, blue: 0.08, alpha: 1.0)
        tableView.separatorColor = UIColor(white: 1.0, alpha: 0.12)

        title = t("menu_title")
        if navigationController?.viewControllers.first === self {
            navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: t("done"),
                style: .done,
                target: self,
                action: #selector(handleDone)
            )
        }

        refreshLanguageCatalogAndStatus()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            onDismiss?()
        }
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }

    private func t(_ key: String) -> String {
        RBTranslationLocale.string(key, locale: uiLocale)
    }

    private func persistAndNotify() {
        let clamped = settings.clamped()
        settings = clamped
        if saveForThisGameOnly, let gameId {
            store.saveSettings(clamped, forGameId: gameId)
        } else {
            store.saveGlobalDefaults(clamped)
            if let gameId {
                store.clearOverride(forGameId: gameId)
            }
        }
        onSettingsChanged(clamped)
    }

    private func refreshLanguageCatalogAndStatus() {
        isCheckingModel = true
        tableView.reloadSections(IndexSet(integer: Section.models.rawValue), with: .none)

        let source = settings.sourceLanguage
        let target = settings.targetLanguage
        Task { [weak self] in
            guard let self else { return }
            let languages = await self.translator.supportedLanguageCodes()
            let availability = await self.translator.checkAvailability(
                sourceLanguage: source,
                targetLanguage: target
            )
            self.supportedLanguages = languages.isEmpty ? RBTranslationLocale.preferredLanguageCodes : languages
            self.modelStatus = availability
            self.isCheckingModel = false
            self.tableView.reloadSections(IndexSet(integer: Section.models.rawValue), with: .none)
        }
    }

    private func preparePair(source: String, target: String) {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        statusBanner = nil
        tableView.reloadSections(IndexSet(integer: Section.models.rawValue), with: .none)

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.translator.prepareLanguagePair(sourceLanguage: source, targetLanguage: target)
            } catch {
                self.statusBanner = error.localizedDescription
            }
            self.isPreparingModel = false
            self.refreshLanguageCatalogAndStatus()
        }
    }

    // MARK: - UITableViewDataSource

    public override func numberOfSections(in tableView: UITableView) -> Int {
        Section.allCases.count
    }

    public override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard let sec = Section(rawValue: section) else { return nil }
        switch sec {
        case .general: return t("section_general")
        case .languages: return t("section_languages")
        case .mode: return t("section_mode")
        case .display: return t("section_display")
        case .models: return t("section_models")
        case .scope: return t("section_scope")
        }
    }

    public override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard let sec = Section(rawValue: section) else { return nil }
        switch sec {
        case .models:
            return statusBanner
        case .scope:
            var lines: [String] = []
            if let gameTitle, !gameTitle.isEmpty {
                lines.append("\(gameTitle) — \(saveForThisGameOnly ? t("scope_game_hint") : t("scope_global_hint"))")
            } else {
                lines.append(saveForThisGameOnly ? t("scope_game_hint") : t("scope_global_hint"))
            }
            lines.append(t("footer_privacy"))
            if let snap = metricsProvider?(), snap.framesEvaluated > 0 {
                let metricsLine = String(
                    format: "%@: OCR %.0f ms • TR %.0f ms • Cache %.0f%% • %@",
                    t("footer_metrics_prefix"),
                    snap.ocrP50Ms,
                    snap.translationP50Ms,
                    snap.cacheHitRatePercent,
                    snap.thermalState
                )
                lines.append(metricsLine)
            }
            return lines.joined(separator: "\n")
        default:
            return nil
        }
    }

    public override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard let sec = Section(rawValue: section) else { return 0 }
        switch sec {
        case .general:
            return 1
        case .languages:
            return 2
        case .mode:
            return settings.continuousMode ? 3 : 4
        case .display:
            return 4
        case .models:
            return settings.sourceLanguage == "auto" ? 1 + Self.quickPreloadSources.count : 2
        case .scope:
            let hasGame = gameId != nil
            return hasGame ? 3 : 1
        }
    }

    public override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let sec = Section(rawValue: indexPath.section) else {
            return UITableViewCell()
        }

        switch sec {
        case .general:
            return makeSwitchCell(
                title: t("enable_translation"),
                isOn: settings.enabled
            ) { [weak self] isOn in
                guard let self else { return }
                self.settings.enabled = isOn
                self.persistAndNotify()
            }

        case .languages:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            styleCell(cell)
            cell.accessoryType = .disclosureIndicator
            if indexPath.row == 0 {
                cell.textLabel?.text = t("source_language")
                cell.detailTextLabel?.text = RBTranslationLocale.localizedLanguageName(
                    for: settings.sourceLanguage,
                    uiLocale: uiLocale
                )
            } else {
                cell.textLabel?.text = t("target_language")
                cell.detailTextLabel?.text = RBTranslationLocale.localizedLanguageName(
                    for: settings.targetLanguage,
                    uiLocale: uiLocale
                )
            }
            return cell

        case .mode:
            if indexPath.row == 0 {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                cell.textLabel?.text = t("mode_continuous")
                cell.accessoryType = settings.continuousMode ? .checkmark : .none
                return cell
            } else if indexPath.row == 1 {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                cell.textLabel?.text = t("mode_manual")
                cell.accessoryType = settings.continuousMode ? .none : .checkmark
                return cell
            } else if indexPath.row == 2 {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                cell.textLabel?.text = t("translate_now")
                cell.textLabel?.textColor = Self.accentColor
                cell.textLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
                cell.imageView?.image = UIImage(systemName: "sparkles")
                cell.imageView?.tintColor = Self.accentColor
                return cell
            } else {
                return makeSwitchCell(
                    title: t("quick_button"),
                    isOn: settings.showQuickTranslateButton
                ) { [weak self] isOn in
                    guard let self else { return }
                    self.settings.showQuickTranslateButton = isOn
                    self.persistAndNotify()
                }
            }

        case .display:
            if indexPath.row == 0 {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                cell.textLabel?.text = t("style_overlay")
                cell.accessoryType = settings.displayStyle == .overlay ? .checkmark : .none
                return cell
            } else if indexPath.row == 1 {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                cell.textLabel?.text = t("style_subtitles")
                cell.accessoryType = settings.displayStyle == .subtitles ? .checkmark : .none
                return cell
            } else if indexPath.row == 2 {
                return makeSliderCell(
                    title: t("backdrop_opacity"),
                    value: Float(settings.backdropOpacity),
                    minValue: 0.25,
                    maxValue: 1.0,
                    valueFormatter: { "\(Int(($0 * 100).rounded()))%" }
                ) { [weak self] value in
                    guard let self else { return }
                    self.settings.backdropOpacity = Double(value)
                    self.persistAndNotify()
                }
            } else {
                return makeSliderCell(
                    title: t("text_size"),
                    value: Float(settings.textScale),
                    minValue: 0.75,
                    maxValue: 1.50,
                    valueFormatter: { "\(Int(($0 * 100).rounded()))%" }
                ) { [weak self] value in
                    guard let self else { return }
                    self.settings.textScale = Double(value)
                    self.persistAndNotify()
                }
            }

        case .models:
            if indexPath.row == 0 {
                let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
                styleCell(cell)
                cell.selectionStyle = .none
                cell.textLabel?.text = t("model_status")
                if isCheckingModel {
                    cell.detailTextLabel?.text = t("model_checking")
                    cell.detailTextLabel?.textColor = .secondaryLabel
                } else if settings.sourceLanguage == "auto" {
                    cell.detailTextLabel?.text = t("model_auto_hint")
                    cell.detailTextLabel?.textColor = .secondaryLabel
                } else {
                    switch modelStatus {
                    case .installed:
                        cell.detailTextLabel?.text = t("model_installed")
                        cell.detailTextLabel?.textColor = .systemGreen
                    case .supported:
                        cell.detailTextLabel?.text = t("model_downloadable")
                        cell.detailTextLabel?.textColor = .systemOrange
                    case .unsupported:
                        cell.detailTextLabel?.text = t("model_unsupported")
                        cell.detailTextLabel?.textColor = .systemRed
                    case .unknown:
                        cell.detailTextLabel?.text = t("model_checking")
                        cell.detailTextLabel?.textColor = .secondaryLabel
                    }
                }
                return cell
            } else if settings.sourceLanguage == "auto" {
                let srcCode = Self.quickPreloadSources[indexPath.row - 1]
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                let srcName = RBTranslationLocale.localizedLanguageName(for: srcCode, uiLocale: uiLocale)
                let dstName = RBTranslationLocale.localizedLanguageName(for: settings.targetLanguage, uiLocale: uiLocale)
                cell.textLabel?.text = isPreparingModel
                    ? t("model_preparing")
                    : "\(t("model_prepare_pair_prefix")) \(srcName) → \(dstName)"
                cell.textLabel?.textColor = isPreparingModel ? .secondaryLabel : Self.accentColor
                cell.imageView?.image = UIImage(systemName: "arrow.down.circle")
                cell.imageView?.tintColor = Self.accentColor
                return cell
            } else {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                cell.textLabel?.text = isPreparingModel ? t("model_preparing") : t("model_prepare")
                let enabled = !isPreparingModel && modelStatus != .unsupported
                cell.textLabel?.textColor = enabled ? Self.accentColor : .secondaryLabel
                cell.imageView?.image = UIImage(systemName: "arrow.down.circle")
                cell.imageView?.tintColor = enabled ? Self.accentColor : .secondaryLabel
                cell.selectionStyle = enabled ? .default : .none
                return cell
            }

        case .scope:
            if gameId != nil {
                if indexPath.row == 0 {
                    return makeSwitchCell(
                        title: t("scope_this_game"),
                        isOn: saveForThisGameOnly
                    ) { [weak self] isOn in
                        guard let self else { return }
                        self.saveForThisGameOnly = isOn
                        self.persistAndNotify()
                        self.tableView.reloadSections(IndexSet(integer: Section.scope.rawValue), with: .none)
                    }
                } else if indexPath.row == 1 {
                    let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                    styleCell(cell)
                    cell.textLabel?.text = t("reset_game_settings")
                    cell.textLabel?.textColor = .systemOrange
                    return cell
                }
            }
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            styleCell(cell)
            cell.textLabel?.text = t("clear_cache")
            cell.textLabel?.textColor = .systemRed
            return cell
        }
    }

    // MARK: - UITableViewDelegate

    public override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let sec = Section(rawValue: indexPath.section) else { return }

        switch sec {
        case .general:
            break

        case .languages:
            let isSource = indexPath.row == 0
            var options = supportedLanguages
            if isSource {
                options.insert("auto", at: 0)
            }
            let picker = RBTranslationLanguagePickerViewController(
                title: isSource ? t("source_language") : t("target_language"),
                languageCodes: options,
                selectedCode: isSource ? settings.sourceLanguage : settings.targetLanguage,
                uiLocale: uiLocale
            ) { [weak self] selected in
                guard let self else { return }
                if isSource {
                    self.settings.sourceLanguage = selected
                } else {
                    self.settings.targetLanguage = selected
                }
                self.persistAndNotify()
                self.tableView.reloadSections(IndexSet([Section.languages.rawValue, Section.models.rawValue]), with: .none)
                self.refreshLanguageCatalogAndStatus()
            }
            navigationController?.pushViewController(picker, animated: true)

        case .mode:
            if indexPath.row == 0 {
                settings.continuousMode = true
                persistAndNotify()
                tableView.reloadSections(IndexSet(integer: Section.mode.rawValue), with: .automatic)
            } else if indexPath.row == 1 {
                settings.continuousMode = false
                persistAndNotify()
                tableView.reloadSections(IndexSet(integer: Section.mode.rawValue), with: .automatic)
            } else if indexPath.row == 2 {
                if !settings.enabled {
                    settings.enabled = true
                    persistAndNotify()
                }
                dismiss(animated: true) { [onManualTranslateRequested] in
                    onManualTranslateRequested()
                }
            }

        case .display:
            if indexPath.row == 0 {
                settings.displayStyle = .overlay
                persistAndNotify()
                tableView.reloadSections(IndexSet(integer: Section.display.rawValue), with: .none)
            } else if indexPath.row == 1 {
                settings.displayStyle = .subtitles
                persistAndNotify()
                tableView.reloadSections(IndexSet(integer: Section.display.rawValue), with: .none)
            }

        case .models:
            guard indexPath.row >= 1, !isPreparingModel else { return }
            if settings.sourceLanguage == "auto" {
                let srcCode = Self.quickPreloadSources[indexPath.row - 1]
                preparePair(source: srcCode, target: settings.targetLanguage)
            } else if modelStatus != .unsupported {
                preparePair(source: settings.sourceLanguage, target: settings.targetLanguage)
            }

        case .scope:
            if let gameId, indexPath.row == 1 {
                store.clearOverride(forGameId: gameId)
                settings = store.globalDefaults()
                saveForThisGameOnly = false
                onSettingsChanged(settings)
                tableView.reloadData()
                refreshLanguageCatalogAndStatus()
                return
            }
            let clearRow = (gameId != nil) ? 2 : 0
            if indexPath.row == clearRow {
                onClearCacheRequested()
                statusBanner = t("cache_cleared")
                tableView.reloadSections(IndexSet(integer: Section.models.rawValue), with: .none)
            }
        }
    }

    // MARK: - Cell builders

    private func styleCell(_ cell: UITableViewCell) {
        cell.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.14, alpha: 1.0)
        cell.textLabel?.textColor = .white
        cell.detailTextLabel?.textColor = UIColor(white: 0.72, alpha: 1.0)
        cell.tintColor = Self.accentColor
    }

    private func makeSwitchCell(
        title: String,
        isOn: Bool,
        onChange: @escaping (Bool) -> Void
    ) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        styleCell(cell)
        cell.selectionStyle = .none
        cell.textLabel?.text = title
        let toggle = UISwitch()
        toggle.isOn = isOn
        toggle.onTintColor = Self.accentColor
        toggle.addAction(UIAction { action in
            guard let control = action.sender as? UISwitch else { return }
            onChange(control.isOn)
        }, for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    private func makeSliderCell(
        title: String,
        value: Float,
        minValue: Float,
        maxValue: Float,
        valueFormatter: @escaping (Float) -> String,
        onChange: @escaping (Float) -> Void
    ) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        styleCell(cell)
        cell.selectionStyle = .none

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.textColor = .white
        titleLabel.font = UIFont.systemFont(ofSize: 16)

        let valueLabel = UILabel()
        valueLabel.text = valueFormatter(value)
        valueLabel.textColor = UIColor(white: 0.75, alpha: 1.0)
        valueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        valueLabel.textAlignment = .right

        let headerRow = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
        headerRow.axis = .horizontal
        headerRow.alignment = .center

        let slider = UISlider()
        slider.minimumValue = minValue
        slider.maximumValue = maxValue
        slider.value = value
        slider.minimumTrackTintColor = Self.accentColor
        slider.addAction(UIAction { action in
            guard let control = action.sender as? UISlider else { return }
            valueLabel.text = valueFormatter(control.value)
            onChange(control.value)
        }, for: .valueChanged)

        let stack = UIStackView(arrangedSubviews: [headerRow, slider])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16),
        ])
        return cell
    }
}

@MainActor
private final class RBTranslationLanguagePickerViewController: UITableViewController {
    private let languageCodes: [String]
    private var selectedCode: String
    private let uiLocale: String
    private let onSelect: (String) -> Void

    init(
        title: String,
        languageCodes: [String],
        selectedCode: String,
        uiLocale: String,
        onSelect: @escaping (String) -> Void
    ) {
        self.languageCodes = languageCodes
        self.selectedCode = selectedCode
        self.uiLocale = uiLocale
        self.onSelect = onSelect
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        tableView.backgroundColor = UIColor(red: 0.06, green: 0.06, blue: 0.08, alpha: 1.0)
        tableView.separatorColor = UIColor(white: 1.0, alpha: 0.12)
        view.tintColor = UIColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 1.0)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        languageCodes.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let code = languageCodes[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.14, alpha: 1.0)
        cell.textLabel?.textColor = .white
        cell.detailTextLabel?.textColor = UIColor(white: 0.65, alpha: 1.0)
        cell.textLabel?.text = RBTranslationLocale.localizedLanguageName(for: code, uiLocale: uiLocale)
        cell.detailTextLabel?.text = code == "auto" ? nil : code
        cell.accessoryType = (code.caseInsensitiveCompare(selectedCode) == .orderedSame) ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        selectedCode = languageCodes[indexPath.row]
        onSelect(selectedCode)
        navigationController?.popViewController(animated: true)
    }
}
