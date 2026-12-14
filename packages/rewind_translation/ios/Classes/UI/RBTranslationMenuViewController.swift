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
    private let detectedSourceProvider: (() -> String?)?
    private let missingModelPairProvider: (() -> (source: String, target: String)?)?
    private let onSettingsChanged: (RBTranslationSettings) -> Void
    private let onManualTranslateRequested: () -> Void
    private let onClearCacheRequested: () -> Void
    private let onDismiss: (() -> Void)?
    private let onCloseAndResume: (() -> Void)?

    private var settings: RBTranslationSettings
    private var saveForThisGameOnly: Bool
    private var supportedLanguages: [String] = RBTranslationLocale.preferredLanguageCodes
    private var modelStatus: RBTranslationAvailabilityState = .unknown
    private var quickPairStatuses: [String: RBTranslationAvailabilityState] = [:]
    private var isCheckingModel: Bool = false
    private var isPreparingModel: Bool = false
    private var preparingSourceCode: String?
    private var statusBanner: String?
    private var didInvokeCloseAndResume: Bool = false

    private static let accentColor = UIColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 1.0)
    private static let quickPreloadSources = ["en", "ja", "zh-Hans", "ko"]

    public init(
        gameId: String?,
        gameTitle: String?,
        locale: String?,
        store: RBTranslationSettingsStore = .shared,
        translator: any RBTextTranslating = RBTranslationAppleEngine.shared,
        metricsProvider: (() -> RBTranslationMetricsSnapshot)? = nil,
        detectedSourceProvider: (() -> String?)? = nil,
        missingModelPairProvider: (() -> (source: String, target: String)?)? = nil,
        onSettingsChanged: @escaping (RBTranslationSettings) -> Void,
        onManualTranslateRequested: @escaping () -> Void,
        onClearCacheRequested: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil,
        onCloseAndResume: (() -> Void)? = nil
    ) {
        self.gameId = RBTranslationSettingsStore.canonicalGameKey(gameId)
        self.gameTitle = gameTitle
        self.uiLocale = RBTranslationLocale.normalizedAppLocale(locale)
        self.store = store
        self.translator = translator
        self.metricsProvider = metricsProvider
        self.detectedSourceProvider = detectedSourceProvider
        self.missingModelPairProvider = missingModelPairProvider
        self.onSettingsChanged = onSettingsChanged
        self.onManualTranslateRequested = onManualTranslateRequested
        self.onClearCacheRequested = onClearCacheRequested
        self.onDismiss = onDismiss
        self.onCloseAndResume = onCloseAndResume
        self.settings = store.settings(forGameId: gameId)
        self.saveForThisGameOnly = store.hasOverride(forGameId: gameId)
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
        if !didInvokeCloseAndResume && (isBeingDismissed || navigationController?.isBeingDismissed == true) {
            onDismiss?()
        }
    }

    @objc private func handleDone() {
        if let onCloseAndResume {
            didInvokeCloseAndResume = true
            onCloseAndResume()
        } else {
            dismiss(animated: true)
        }
    }

    /// Triggers immediate on-demand translation while cleanly closing the parent engine menu
    /// via `onCloseAndResume` so emulation, touch controls, and the translation session all resume.
    public func triggerImmediateTranslationAndClose() {
        if !settings.enabled {
            settings.enabled = true
            persistAndNotify()
        }
        if let onCloseAndResume {
            didInvokeCloseAndResume = true
            onCloseAndResume()
            // Schedule immediately after the engine close-menu callback so unpause + capture are guaranteed.
            DispatchQueue.main.async { [onManualTranslateRequested] in
                onManualTranslateRequested()
            }
        } else {
            didInvokeCloseAndResume = true
            dismiss(animated: true) { [onDismiss, onManualTranslateRequested] in
                onDismiss?()
                onManualTranslateRequested()
            }
        }
    }

    private func t(_ key: String) -> String {
        RBTranslationLocale.string(key, locale: uiLocale)
    }

    private func resolvedDetectedSourceCode() -> String? {
        if let missing = missingModelPairProvider?()?.source, !missing.isEmpty, missing.lowercased() != "auto" {
            return RBTranslationSettings.normalizeLanguageCode(missing, allowAuto: false)
        }
        if let detected = detectedSourceProvider?(), !detected.isEmpty, detected.lowercased() != "auto" {
            return RBTranslationSettings.normalizeLanguageCode(detected, allowAuto: false)
        }
        return nil
    }

    private func activeQuickPreloadSources() -> [String] {
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(settings.targetLanguage, allowAuto: false)
        var ordered: [String] = []
        if let detected = resolvedDetectedSourceCode(), detected != targetNorm {
            ordered.append(detected)
        }
        for code in Self.quickPreloadSources where code != targetNorm && !ordered.contains(code) {
            ordered.append(code)
        }
        return ordered
    }

    private func recommendedQuickDownloadPair() -> (source: String, target: String)? {
        guard settings.enabled, !isCheckingModel else { return nil }
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(settings.targetLanguage, allowAuto: false)
        if settings.sourceLanguage != "auto" {
            let srcNorm = RBTranslationSettings.normalizeLanguageCode(settings.sourceLanguage, allowAuto: false)
            guard srcNorm != targetNorm else { return nil }
            if modelStatus == .supported || (isPreparingModel && preparingSourceCode == srcNorm) {
                return (source: srcNorm, target: targetNorm)
            }
            return nil
        }

        if let detected = resolvedDetectedSourceCode(), detected != targetNorm {
            let status = quickPairStatuses[detected] ?? .unknown
            if status == .supported || (isPreparingModel && preparingSourceCode == detected) {
                return (source: detected, target: targetNorm)
            }
        }
        let installedCount = quickPairStatuses.values.filter { $0 == .installed }.count
        if installedCount == 0 {
            let fallbackSource = (targetNorm == "en") ? "ja" : "en"
            if quickPairStatuses[fallbackSource] == .supported
                || (isPreparingModel && preparingSourceCode == fallbackSource)
            {
                return (source: fallbackSource, target: targetNorm)
            }
        }
        return nil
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
        tableView.reloadSections(
            IndexSet([Section.general.rawValue, Section.languages.rawValue, Section.models.rawValue]),
            with: .none
        )

        let source = settings.sourceLanguage
        let target = settings.targetLanguage
        let quickSources = activeQuickPreloadSources()

        Task { [weak self] in
            guard let self else { return }
            let languages = await self.translator.supportedLanguageCodes()
            let availability = await self.translator.checkAvailability(
                sourceLanguage: source,
                targetLanguage: target
            )
            var statuses: [String: RBTranslationAvailabilityState] = [:]
            if source == "auto" {
                for code in quickSources {
                    statuses[code] = await self.translator.checkAvailability(
                        sourceLanguage: code,
                        targetLanguage: target
                    )
                }
            }
            self.supportedLanguages = languages.isEmpty ? RBTranslationLocale.preferredLanguageCodes : languages
            self.modelStatus = availability
            self.quickPairStatuses = statuses
            self.isCheckingModel = false
            self.tableView.reloadSections(
                IndexSet([Section.general.rawValue, Section.languages.rawValue, Section.models.rawValue]),
                with: .none
            )
        }
    }

    private func preparePair(source: String, target: String) {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        preparingSourceCode = source
        statusBanner = nil
        tableView.reloadSections(IndexSet([Section.general.rawValue, Section.models.rawValue]), with: .none)

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.translator.prepareLanguagePair(sourceLanguage: source, targetLanguage: target)
                self.statusBanner = nil
            } catch {
                self.statusBanner = error.localizedDescription
            }
            self.isPreparingModel = false
            self.preparingSourceCode = nil
            self.refreshLanguageCatalogAndStatus()
            // Re-notify the active session so its installed-language cache updates immediately.
            self.onSettingsChanged(self.settings)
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
            return statusBanner ?? t("model_offline_hint")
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
            return recommendedQuickDownloadPair() != nil ? 2 : 1
        case .languages:
            return 2
        case .mode:
            return settings.continuousMode ? 3 : 4
        case .display:
            return 4
        case .models:
            return settings.sourceLanguage == "auto" ? 1 + activeQuickPreloadSources().count : 2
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
            if indexPath.row == 0 {
                return makeSwitchCell(
                    title: t("enable_translation"),
                    isOn: settings.enabled
                ) { [weak self] isOn in
                    guard let self else { return }
                    self.settings.enabled = isOn
                    self.persistAndNotify()
                    self.tableView.reloadSections(IndexSet(integer: Section.general.rawValue), with: .automatic)
                }
            }
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            styleCell(cell)
            if let pair = recommendedQuickDownloadPair() {
                let srcName = RBTranslationLocale.localizedLanguageName(for: pair.source, uiLocale: uiLocale)
                let dstName = RBTranslationLocale.localizedLanguageName(for: pair.target, uiLocale: uiLocale)
                let isThisPreparing = isPreparingModel && preparingSourceCode == pair.source
                cell.textLabel?.text = "\(t("model_quick_setup_row")) \(srcName) → \(dstName)"
                cell.textLabel?.textColor = isPreparingModel ? .secondaryLabel : Self.accentColor
                cell.textLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
                cell.detailTextLabel?.text = isThisPreparing ? t("model_preparing") : nil
                cell.imageView?.image = UIImage(systemName: "arrow.down.circle.fill")
                cell.imageView?.tintColor = isPreparingModel ? .secondaryLabel : Self.accentColor
                cell.selectionStyle = isPreparingModel ? .none : .default
            }
            return cell

        case .languages:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            styleCell(cell)
            cell.accessoryType = .disclosureIndicator
            if indexPath.row == 0 {
                cell.textLabel?.text = t("source_language")
                if settings.sourceLanguage == "auto", let detected = resolvedDetectedSourceCode() {
                    let detectedName = RBTranslationLocale.localizedLanguageName(for: detected, uiLocale: uiLocale)
                    cell.detailTextLabel?.text = String(format: t("auto_detected_format"), detectedName)
                } else {
                    cell.detailTextLabel?.text = RBTranslationLocale.localizedLanguageName(
                        for: settings.sourceLanguage,
                        uiLocale: uiLocale
                    )
                }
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
                    let installedCount = quickPairStatuses.values.filter { $0 == .installed }.count
                    if installedCount > 0 {
                        cell.detailTextLabel?.text = "\(installedCount) \(t("model_installed_short"))"
                        cell.detailTextLabel?.textColor = .systemGreen
                    } else {
                        cell.detailTextLabel?.text = t("model_downloadable")
                        cell.detailTextLabel?.textColor = .systemOrange
                    }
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
                let sources = activeQuickPreloadSources()
                let srcCode = sources[indexPath.row - 1]
                let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
                styleCell(cell)
                let srcName = RBTranslationLocale.localizedLanguageName(for: srcCode, uiLocale: uiLocale)
                let dstName = RBTranslationLocale.localizedLanguageName(for: settings.targetLanguage, uiLocale: uiLocale)
                let pairState = quickPairStatuses[srcCode] ?? .unknown
                let isThisPreparing = isPreparingModel && preparingSourceCode == srcCode

                cell.textLabel?.text = "\(srcName) → \(dstName)"
                if isThisPreparing {
                    cell.detailTextLabel?.text = t("model_preparing")
                    cell.detailTextLabel?.textColor = .secondaryLabel
                    cell.imageView?.image = UIImage(systemName: "arrow.down.circle")
                    cell.imageView?.tintColor = .secondaryLabel
                    cell.selectionStyle = .none
                } else if pairState == .installed {
                    cell.detailTextLabel?.text = t("model_installed_short")
                    cell.detailTextLabel?.textColor = .systemGreen
                    cell.imageView?.image = UIImage(systemName: "checkmark.circle.fill")
                    cell.imageView?.tintColor = .systemGreen
                    cell.selectionStyle = .none
                } else if pairState == .unsupported {
                    cell.detailTextLabel?.text = t("model_unsupported")
                    cell.detailTextLabel?.textColor = .systemRed
                    cell.imageView?.image = UIImage(systemName: "xmark.circle")
                    cell.imageView?.tintColor = .systemRed
                    cell.selectionStyle = .none
                } else {
                    cell.detailTextLabel?.text = isCheckingModel ? t("model_checking") : t("model_download_action")
                    cell.detailTextLabel?.textColor = isCheckingModel ? .secondaryLabel : Self.accentColor
                    cell.textLabel?.textColor = isPreparingModel ? .secondaryLabel : .white
                    cell.imageView?.image = UIImage(systemName: "arrow.down.circle")
                    cell.imageView?.tintColor = isPreparingModel ? .secondaryLabel : Self.accentColor
                    cell.selectionStyle = isPreparingModel ? .none : .default
                }
                return cell
            } else {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                styleCell(cell)
                let installed = (modelStatus == .installed)
                let enabled = !isPreparingModel && !installed && modelStatus != .unsupported
                cell.textLabel?.text = isPreparingModel
                    ? t("model_preparing")
                    : (installed ? t("model_installed") : t("model_prepare"))
                cell.textLabel?.textColor = installed ? .systemGreen : (enabled ? Self.accentColor : .secondaryLabel)
                cell.imageView?.image = UIImage(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle")
                cell.imageView?.tintColor = installed ? .systemGreen : (enabled ? Self.accentColor : .secondaryLabel)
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
            if indexPath.row == 1, !isPreparingModel, let pair = recommendedQuickDownloadPair() {
                preparePair(source: pair.source, target: pair.target)
            }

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
                triggerImmediateTranslationAndClose()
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
                let sources = activeQuickPreloadSources()
                guard indexPath.row - 1 < sources.count else { return }
                let srcCode = sources[indexPath.row - 1]
                let pairState = quickPairStatuses[srcCode] ?? .unknown
                guard pairState != .installed && pairState != .unsupported else { return }
                preparePair(source: srcCode, target: settings.targetLanguage)
            } else if modelStatus != .installed && modelStatus != .unsupported {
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
