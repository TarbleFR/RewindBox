// SPDX-License-Identifier: GPL-3.0-or-later
// Unified dark InsetGrouped in-game pause menu for MeloNX (Nintendo Switch),
// harmonized with DolphinSessionMenu, Rpcs3SessionMenu and Armsx2SessionMenu.
import UIKit
#if canImport(rewind_translation)
import rewind_translation
#endif

struct MeloNXSkinChoice {
    let id: String
    let title: String
    let subtitle: String
    let selected: Bool
    let hasPortrait: Bool
    let hasLandscape: Bool
}

struct MeloNXSessionMenuContext {
    let gameTitle: String
    let titleID: String?
    let gamePath: String
    let isHogwarts: Bool
    let isReady: Bool
    let screenMaxFps: Int
    let locale: String
    let hasValidTitleID: Bool

    let readSettings: () -> [String: Any]
    let saveOption: (_ key: String, _ value: Any, _ completion: @escaping (Bool) -> Void) -> Void
    let saveOptions: (_ updates: [String: Any], _ completion: @escaping (Bool) -> Void) -> Void
    let readMemoryStatusLines: () -> [(title: String, value: String)]
    let readEmulationPriority: () -> (preferred: Int32, applied: Int32)
    let setEmulationPriority: (_ choice: Int32) -> Bool
    let readLiveCaptureTarget: () -> String
    let openLiveCapture: (_ presenter: UIViewController, _ onUpdated: @escaping () -> Void) -> Void
    let hasRouter: () -> Bool
    let connectedControllerNames: () -> [String]
    let readHideTouchWithController: () -> Bool
    let setHideTouchWithController: (_ hide: Bool) -> Void
    let readStickButtons: () -> Bool
    let setStickButtons: (_ enabled: Bool) -> Void
    let openTouchEditor: () -> Void
    let openControllerMapping: () -> Void
    let readSkinChoices: () -> [MeloNXSkinChoice]
    let applySkinChoice: (_ id: String) -> Bool
    let translationTitle: String?
    let readTranslationSummary: (() -> String?)?
    let makeTranslationSettings: (@MainActor () -> UIViewController?)?
    let invokeBridge: ((_ method: String, _ args: [String: Any], _ completion: @escaping (Any?) -> Void) -> Void)?
    let resumeGame: () -> Void
    let quitGame: () -> Void
}

private enum MeloNXMenuStyle {
    static let accent: UIColor = .systemIndigo
    static let destructive: UIColor = .systemRed

    static func configure(_ controller: UITableViewController, title: String, onResume: @escaping () -> Void) {
        controller.title = title
        controller.overrideUserInterfaceStyle = .dark
        controller.navigationController?.overrideUserInterfaceStyle = .dark
        controller.view.backgroundColor = .systemGroupedBackground
        controller.tableView.backgroundColor = .systemGroupedBackground
        controller.tableView.isOpaque = true
        controller.tableView.separatorStyle = .singleLine
        controller.tableView.separatorColor = UIColor.separator.withAlphaComponent(0.35)
        controller.tableView.sectionHeaderTopPadding = 12
        controller.tableView.rowHeight = UITableView.automaticDimension
        controller.tableView.estimatedRowHeight = 56
        controller.tableView.sectionFooterHeight = UITableView.automaticDimension
        controller.tableView.estimatedSectionFooterHeight = 80
        if let navBar = controller.navigationController?.navigationBar {
            navBar.prefersLargeTitles = false
            navBar.tintColor = accent
            let appearance = UINavigationBarAppearance()
            appearance.configureWithOpaqueBackground()
            appearance.backgroundColor = .systemGroupedBackground
            appearance.shadowColor = UIColor.separator.withAlphaComponent(0.25)
            appearance.titleTextAttributes = [
                .foregroundColor: UIColor.label,
                .font: UIFont.systemFont(ofSize: 17, weight: .semibold),
            ]
            navBar.standardAppearance = appearance
            navBar.scrollEdgeAppearance = appearance
        }
        controller.navigationItem.backButtonTitle = MeloNXText("Back")
        controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
            primaryAction: UIAction(title: MeloNXText("Resume")) { _ in onResume() }
        )
        controller.navigationItem.rightBarButtonItem?.style = .done
    }

    static func cell(style: UITableViewCell.CellStyle = .subtitle) -> UITableViewCell {
        let cell = UITableViewCell(style: style, reuseIdentifier: nil)
        cell.backgroundColor = .secondarySystemGroupedBackground
        cell.tintColor = accent
        cell.textLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        cell.textLabel?.textColor = .label
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.detailTextLabel?.numberOfLines = 0
        return cell
    }

    static func icon(_ name: String, tint: UIColor = accent) -> UIImage? {
        UIImage(systemName: name)?.withTintColor(tint, renderingMode: .alwaysOriginal)
    }

    static func styleFooter(_ view: UIView) {
        guard let footer = view as? UITableViewHeaderFooterView else { return }
        footer.contentView.backgroundColor = .systemGroupedBackground
        footer.textLabel?.textColor = .secondaryLabel
        footer.textLabel?.font = .preferredFont(forTextStyle: .footnote)
        footer.textLabel?.adjustsFontForContentSizeCategory = true
        footer.textLabel?.numberOfLines = 0
    }

    static func aspectLabel(_ value: Int) -> String {
        switch value {
        case 0: return MeloNXText("4:3")
        case 2: return MeloNXText("16:10")
        case 3: return MeloNXText("21:9")
        case 4: return MeloNXText("32:9")
        case 5: return MeloNXText("Stretch")
        default: return MeloNXText("Original (16:9)")
        }
    }

    static func fpsOptions(maxHz: Int) -> [(value: Int, label: String)] {
        var list: [(Int, String)] = [
            (0, "\(MeloNXText("Auto")) · \(maxHz) Hz"),
            (30, "30 FPS"),
            (40, "40 FPS"),
            (45, "45 FPS"),
            (60, "60 FPS"),
        ]
        if maxHz >= 90 { list.append((90, "90 FPS")) }
        if maxHz >= 120 { list.append((120, "120 FPS")) }
        return list
    }

    static func targetFpsLabel(_ value: Int, maxHz: Int) -> String {
        if value <= 0 { return "\(MeloNXText("Auto")) · \(maxHz) Hz" }
        return "\(value) FPS"
    }

    static func resolutionLabel(_ value: Double) -> String {
        if abs(value.rounded() - value) < 0.01 { return "\(Int(value.rounded()))×" }
        return String(format: "%.2g×", value)
    }

    static func showAlert(on presenter: UIViewController, title: String, message: String? = nil) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.overrideUserInterfaceStyle = .dark
        alert.addAction(UIAlertAction(title: MeloNXText("Done"), style: .default))
        presenter.present(alert, animated: true)
    }
}

final class MeloNXSessionNavigationController: UINavigationController, UIAdaptivePresentationControllerDelegate {
    var onInteractiveDismiss: (() -> Void)?
    private var intentionalDismiss = false

    func markIntentionalDismiss() {
        intentionalDismiss = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        presentationController?.delegate = self
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        let mask = MeloNXOrientationGameMask()
        return mask.rawValue != 0 ? mask : .landscape
    }

    override var shouldAutorotate: Bool { true }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !intentionalDismiss else { return }
        #if canImport(rewind_translation)
        RBMenuGamepadNavigator.detach(fromMenuRoot: self)
        #endif
        onInteractiveDismiss?()
    }
}

// MARK: - Root menu

final class MeloNXSessionMenuController: UITableViewController {
    private enum RootRow {
        case enhancements, mods, graphics, translation, recording
        case touchAndSkins, mapping
        case system
        case resume, quit
    }

    private let context: MeloNXSessionMenuContext
    private var sections: [(header: String?, rows: [RootRow])] = []

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: context.gameTitle, onResume: context.resumeGame)
        rebuildSections()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        rebuildSections()
        tableView.reloadData()
    }

    private func rebuildSections() {
        var gameRows: [RootRow] = []
        if context.invokeBridge != nil {
            gameRows.append(.enhancements)
            if context.hasValidTitleID { gameRows.append(.mods) }
        }
        gameRows.append(.graphics)
        if context.makeTranslationSettings != nil {
            gameRows.append(.translation)
        }
        #if canImport(rewind_translation)
        gameRows.append(.recording)
        #endif
        var result: [(String?, [RootRow])] = [(MeloNXText("Game & Catalogs"), gameRows)]
        if context.isReady && context.hasRouter() {
            result.append((MeloNXText("Controls & Skins"), [.touchAndSkins, .mapping]))
        }
        result.append((MeloNXText("System & Diagnostics"), [.system]))
        result.append((MeloNXText("Session"), [.resume, .quit]))
        sections = result
    }

    private func graphicsSummary() -> String {
        let s = context.readSettings()
        let backend = (s["graphicsBackend"] as? String)?.lowercased() == "metal" ? "Metal 4" : "MoltenVK"
        let res = (s["resolution"] as? NSNumber)?.doubleValue ?? 1.0
        let targetFps = (s["targetFps"] as? NSNumber)?.intValue ?? 0
        let aspect = (s["aspectRatio"] as? NSNumber)?.intValue ?? 1
        let fpsText = targetFps > 0 ? "\(targetFps) FPS" : "\(context.screenMaxFps) Hz"
        return "\(backend) · \(MeloNXMenuStyle.resolutionLabel(res)) · \(fpsText) · \(MeloNXMenuStyle.aspectLabel(aspect))"
    }

    private func activeSkinSummary() -> String {
        let choices = context.readSkinChoices()
        if choices.count <= 1 { return MeloNXText("Default touch pad") }
        return choices.first(where: { $0.selected })?.title ?? MeloNXText("Default touch pad")
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].header }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = sections[indexPath.section].rows[indexPath.row]
        let cell = MeloNXMenuStyle.cell()
        cell.accessoryType = .disclosureIndicator
        switch row {
        case .enhancements:
            cell.textLabel?.text = MeloNXText("Cheats & Enhancements")
            cell.detailTextLabel?.text = "\(MeloNXText("Cheats")) · \(MeloNXText("FPS")) · \(MeloNXText("Graphics"))"
            cell.imageView?.image = MeloNXMenuStyle.icon("bolt.shield")
            cell.accessibilityIdentifier = "melonx.menu.enhancements"
        case .mods:
            cell.textLabel?.text = MeloNXText("Installed mods")
            cell.detailTextLabel?.text = "RomFS · ExeFS"
            cell.imageView?.image = MeloNXMenuStyle.icon("puzzlepiece.extension")
            cell.accessibilityIdentifier = "melonx.menu.mods"
        case .graphics:
            cell.textLabel?.text = MeloNXText("Game graphics")
            cell.detailTextLabel?.text = graphicsSummary()
            cell.imageView?.image = MeloNXMenuStyle.icon("display")
            cell.accessibilityIdentifier = "melonx.menu.graphics"
        case .translation:
            cell.textLabel?.text = context.translationTitle ?? "Translation"
            cell.detailTextLabel?.text = context.readTranslationSummary?()
            cell.imageView?.image = MeloNXMenuStyle.icon("translate")
            cell.accessibilityIdentifier = "melonx.menu.autoTranslation"
        case .recording:
            #if canImport(rewind_translation)
            cell.textLabel?.text = RBRecordingMenuTitle(MeloNXStrings.locale)
            cell.detailTextLabel?.text = RBRecordingMenuSummary(MeloNXStrings.locale)
            #endif
            cell.imageView?.image = MeloNXMenuStyle.icon("record.circle")
            cell.accessibilityIdentifier = "melonx.menu.recording"
        case .touchAndSkins:
            cell.textLabel?.text = MeloNXText("Touch controls & skins")
            cell.detailTextLabel?.text = activeSkinSummary()
            cell.imageView?.image = MeloNXMenuStyle.icon("hand.tap")
            cell.accessibilityIdentifier = "melonx.menu.touchControls"
        case .mapping:
            let names = context.connectedControllerNames()
            cell.textLabel?.text = MeloNXText("Controller mapping")
            cell.detailTextLabel?.text = names.isEmpty ? MeloNXText("Connect a controller") : names.joined(separator: " · ")
            cell.imageView?.image = MeloNXMenuStyle.icon("gamecontroller")
            cell.accessibilityIdentifier = "melonx.menu.controllerMapping"
        case .system:
            let priority = context.readEmulationPriority()
            let priorityName = priority.applied == 1 ? MeloNXText("Default (MeloNX app)") : MeloNXText("High (RewindBox)")
            let live = context.readLiveCaptureTarget()
            cell.textLabel?.text = MeloNXText("System & diagnostics")
            cell.detailTextLabel?.text = live.isEmpty ? priorityName : "\(priorityName) · \(MeloNXText("Live capture"))"
            cell.imageView?.image = MeloNXMenuStyle.icon("gearshape.2")
            cell.accessibilityIdentifier = "melonx.menu.system"
        case .resume:
            cell.textLabel?.text = MeloNXText("Resume")
            cell.imageView?.image = MeloNXMenuStyle.icon("play.fill")
            cell.accessoryType = .none
            cell.accessibilityIdentifier = "melonx.menu.resume"
        case .quit:
            cell.textLabel?.text = MeloNXText("Close game")
            cell.textLabel?.textColor = MeloNXMenuStyle.destructive
            cell.imageView?.image = MeloNXMenuStyle.icon("xmark.circle", tint: MeloNXMenuStyle.destructive)
            cell.accessoryType = .none
            cell.accessibilityIdentifier = "melonx.menu.quit"
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section].rows[indexPath.row] {
        case .enhancements:
            navigationController?.pushViewController(MeloNXEnhancementsMenuController(context: context), animated: true)
        case .mods:
            navigationController?.pushViewController(MeloNXModsMenuController(context: context), animated: true)
        case .graphics:
            navigationController?.pushViewController(MeloNXGraphicsMenuController(context: context), animated: true)
        case .translation:
            if let vc = context.makeTranslationSettings?() {
                navigationController?.pushViewController(vc, animated: true)
            }
        case .recording:
            #if canImport(rewind_translation)
            let vc = RBRecordingMenuViewController(forEngine: "MeloNX", locale: MeloNXStrings.locale, onCloseAndResume: context.resumeGame)
            navigationController?.pushViewController(vc, animated: true)
            #endif
        case .touchAndSkins:
            navigationController?.pushViewController(MeloNXTouchControlsMenuController(context: context), animated: true)
        case .mapping:
            context.openControllerMapping()
        case .system:
            navigationController?.pushViewController(MeloNXSystemMenuController(context: context), animated: true)
        case .resume:
            context.resumeGame()
        case .quit:
            let alert = UIAlertController(
                title: MeloNXText("Close game"),
                message: MeloNXText("Close game confirm"),
                preferredStyle: .alert
            )
            alert.overrideUserInterfaceStyle = .dark
            alert.addAction(UIAlertAction(title: MeloNXText("Cancel"), style: .cancel))
            alert.addAction(UIAlertAction(title: MeloNXText("Quit"), style: .destructive) { [context] _ in
                context.quitGame()
            })
            present(alert, animated: true)
        }
    }
}

// MARK: - Graphics & Frame Rate

final class MeloNXGraphicsMenuController: UITableViewController {
    private let context: MeloNXSessionMenuContext
    private var saving = false

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: MeloNXText("Game graphics"), onResume: context.resumeGame)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()
    }

    private func setBool(_ key: String, _ value: Bool, extra: [String: Any] = [:]) {
        guard !saving else { return }
        saving = true
        tableView.isUserInteractionEnabled = false
        var updates = extra
        updates[key] = value
        context.saveOptions(updates) { [weak self] ok in
            guard let self else { return }
            self.saving = false
            self.tableView.isUserInteractionEnabled = true
            self.tableView.reloadData()
            if !ok {
                MeloNXMenuStyle.showAlert(on: self, title: MeloNXText("Settings could not be saved."))
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { context.isHogwarts ? 4 : 3 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 3
        case 1: return 7
        case 2: return 3
        default: return 2
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return MeloNXText("Display & Frame Rate")
        case 1: return MeloNXText("Rendering & Quality")
        case 2: return MeloNXText("Memory & Optimizations")
        default: return MeloNXText("Hogwarts GPU Options")
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return MeloNXText("Frame rate target, screen format and performance overlay apply live. Higher VSync targets and rendering options apply on the next launch.")
        case 1:
            return MeloNXText("MoltenVK remains the default and automatic fallback if Metal is unavailable.")
        case 2:
            return MeloNXText("Memory settings apply on the next launch.") + "\n\n" +
                MeloNXText("RamDonor lends memory through the bundled extension. If unavailable, RSwitch uses normal memory.")
        default:
            return MeloNXText("Applies when the next game starts.")
        }
    }

    override func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        MeloNXMenuStyle.styleFooter(view)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let s = context.readSettings()
        let cell = MeloNXMenuStyle.cell()
        let onOff: (Bool) -> String = { MeloNXText($0 ? "On" : "Off") }

        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            let current = (s["targetFps"] as? NSNumber)?.intValue ?? 0
            cell.textLabel?.text = MeloNXText("Target frame rate")
            cell.detailTextLabel?.text = MeloNXMenuStyle.targetFpsLabel(current, maxHz: context.screenMaxFps)
            cell.imageView?.image = MeloNXMenuStyle.icon("speedometer")
            cell.accessoryType = .disclosureIndicator
        case (0, 1):
            let current = (s["aspectRatio"] as? NSNumber)?.intValue ?? 1
            cell.textLabel?.text = MeloNXText("Screen format")
            cell.detailTextLabel?.text = MeloNXMenuStyle.aspectLabel(current)
            cell.imageView?.image = MeloNXMenuStyle.icon("aspectratio")
            cell.accessoryType = .disclosureIndicator
        case (0, 2):
            let enabled = s["showRamGraph"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Performance overlay")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.imageView?.image = MeloNXMenuStyle.icon("chart.xyaxis.line")
            cell.accessoryType = enabled ? .checkmark : .none
        case (1, 0):
            let isMetal = (s["graphicsBackend"] as? String)?.lowercased() == "metal"
            cell.textLabel?.text = MeloNXText("Graphics engine")
            cell.detailTextLabel?.text = MeloNXText(isMetal ? "Metal 4 (experimental)" : "MoltenVK (default)")
            cell.imageView?.image = MeloNXMenuStyle.icon("cpu")
            cell.accessoryType = .disclosureIndicator
        case (1, 1):
            let scale = (s["resolution"] as? NSNumber)?.doubleValue ?? 1.0
            cell.textLabel?.text = MeloNXText("Resolution")
            cell.detailTextLabel?.text = MeloNXMenuStyle.resolutionLabel(scale)
            cell.imageView?.image = MeloNXMenuStyle.icon("viewfinder")
            cell.accessoryType = .disclosureIndicator
        case (1, 2):
            let filter = (s["filter"] as? String) ?? "bilinear"
            cell.textLabel?.text = MeloNXText("Scaling filter")
            cell.detailTextLabel?.text = filter
            cell.imageView?.image = MeloNXMenuStyle.icon("wand.and.stars")
            cell.accessoryType = .disclosureIndicator
        case (1, 3):
            let enabled = s["vsync"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("VSync")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (1, 4):
            let enabled = s["shaderCache"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Shader cache")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (1, 5):
            let enabled = s["asyncShaders"] as? Bool ?? false
            cell.textLabel?.text = MeloNXText("Async shaders")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (1, 6):
            let enabled = s["backendThreading"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Backend threading")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (2, 0):
            let enabled = s["textureRecompression"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Texture recompression")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (2, 1):
            let enabled = s["hostMemoryBudget"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Track available memory")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (2, 2):
            let enabled = s["donateMemory"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Use RamDonor")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        case (3, 0):
            let enabled = s["occlusionQuerySync"] as? Bool ?? true
            cell.textLabel?.text = MeloNXText("Synchronize occlusion results")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
        default:
            let syncOn = s["occlusionQuerySync"] as? Bool ?? true
            let enabled = syncOn && (s["relaxQueryFlushing"] as? Bool ?? true)
            cell.textLabel?.text = MeloNXText("Group GPU query submissions")
            cell.detailTextLabel?.text = onOff(enabled)
            cell.accessoryType = enabled ? .checkmark : .none
            if !syncOn {
                cell.textLabel?.textColor = .secondaryLabel
                cell.selectionStyle = .none
                cell.accessibilityTraits.insert(.notEnabled)
            }
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !saving else { return }
        let s = context.readSettings()

        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            let current = (s["targetFps"] as? NSNumber)?.intValue ?? 0
            let items = MeloNXMenuStyle.fpsOptions(maxHz: context.screenMaxFps).map {
                MeloNXChoiceItem(title: $0.label, subtitle: nil, selected: $0.value == current, value: $0.value)
            }
            pushChoice(title: MeloNXText("Target frame rate"), key: "targetFps", items: items)
        case (0, 1):
            let current = (s["aspectRatio"] as? NSNumber)?.intValue ?? 1
            let values = [1, 0, 2, 3, 4, 5]
            let items = values.map {
                MeloNXChoiceItem(title: MeloNXMenuStyle.aspectLabel($0), subtitle: nil, selected: $0 == current, value: $0)
            }
            pushChoice(title: MeloNXText("Screen format"), key: "aspectRatio", items: items)
        case (0, 2):
            setBool("showRamGraph", !(s["showRamGraph"] as? Bool ?? true))
        case (1, 0):
            let current = (s["graphicsBackend"] as? String)?.lowercased() == "metal" ? "metal" : "vulkan"
            let items = [
                MeloNXChoiceItem(title: MeloNXText("MoltenVK (default)"), subtitle: "Vulkan", selected: current == "vulkan", value: "vulkan"),
                MeloNXChoiceItem(title: MeloNXText("Metal 4 (experimental)"), subtitle: "Metal", selected: current == "metal", value: "metal"),
            ]
            pushChoice(title: MeloNXText("Graphics engine"), key: "graphicsBackend", items: items)
        case (1, 1):
            let current = (s["resolution"] as? NSNumber)?.doubleValue ?? 1.0
            let scales = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
            let items = scales.map {
                MeloNXChoiceItem(title: MeloNXMenuStyle.resolutionLabel($0), subtitle: nil, selected: abs($0 - current) < 0.01, value: $0)
            }
            pushChoice(title: MeloNXText("Resolution"), key: "resolution", items: items)
        case (1, 2):
            let current = (s["filter"] as? String) ?? "bilinear"
            let filters = ["bilinear", "nearest", "fsr", "area"]
            let items = filters.map {
                MeloNXChoiceItem(title: $0, subtitle: nil, selected: $0 == current, value: $0)
            }
            pushChoice(title: MeloNXText("Scaling filter"), key: "filter", items: items)
        case (1, 3):
            setBool("vsync", !(s["vsync"] as? Bool ?? true))
        case (1, 4):
            setBool("shaderCache", !(s["shaderCache"] as? Bool ?? true))
        case (1, 5):
            setBool("asyncShaders", !(s["asyncShaders"] as? Bool ?? false))
        case (1, 6):
            setBool("backendThreading", !(s["backendThreading"] as? Bool ?? true))
        case (2, 0):
            setBool("textureRecompression", !(s["textureRecompression"] as? Bool ?? true))
        case (2, 1):
            setBool("hostMemoryBudget", !(s["hostMemoryBudget"] as? Bool ?? true))
        case (2, 2):
            setBool("donateMemory", !(s["donateMemory"] as? Bool ?? true))
        case (3, 0):
            let next = !(s["occlusionQuerySync"] as? Bool ?? true)
            setBool("occlusionQuerySync", next, extra: next ? [:] : ["relaxQueryFlushing": false])
        case (3, 1):
            guard s["occlusionQuerySync"] as? Bool ?? true else { return }
            setBool("relaxQueryFlushing", !(s["relaxQueryFlushing"] as? Bool ?? true))
        default:
            break
        }
    }

    private func pushChoice(title: String, key: String, items: [MeloNXChoiceItem]) {
        let picker = MeloNXChoiceMenuController(
            title: title,
            items: items,
            onResume: context.resumeGame
        ) { [weak self] selected, done in
            guard let self else { done(false); return }
            self.context.saveOption(key, selected.value) { ok in
                done(ok)
                if !ok {
                    MeloNXMenuStyle.showAlert(on: self, title: MeloNXText("Settings could not be saved."))
                }
            }
        }
        navigationController?.pushViewController(picker, animated: true)
    }
}

// MARK: - Unified Cheats & Enhancements catalog (live Dart bridge)

final class MeloNXEnhancementsMenuController: UITableViewController, UISearchResultsUpdating {
    private let context: MeloNXSessionMenuContext
    private var payload: [String: Any]?
    private var allItems: [[String: Any]] = []
    private var filteredItems: [[String: Any]] = []
    private var categories: [String] = ["all"]
    private var selectedCategory = "all"
    private var searchQuery = ""
    private var loading = false
    private var errorText: String?
    private let segment = UISegmentedControl()
    private let searchController = UISearchController(searchResultsController: nil)
    private let spinner = UIActivityIndicatorView(style: .medium)

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: MeloNXText("Cheats & Enhancements"), onResume: context.resumeGame)
        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = MeloNXText("Search cheats & enhancements")
        searchController.searchBar.overrideUserInterfaceStyle = .dark
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true

        segment.overrideUserInterfaceStyle = .dark
        segment.selectedSegmentTintColor = MeloNXMenuStyle.accent
        segment.addTarget(self, action: #selector(categoryChanged), for: .valueChanged)
        let header = UIView(frame: CGRect(x: 0, y: 0, width: max(300, view.bounds.width), height: 48))
        header.backgroundColor = .clear
        segment.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(segment)
        NSLayoutConstraint.activate([
            segment.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            segment.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            segment.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        tableView.tableHeaderView = header
        loadCatalog(download: true)
    }

    private func categoryLabel(_ code: String) -> String {
        switch code {
        case "all": return MeloNXText("All")
        case "cheat": return MeloNXText("Cheats")
        case "fps": return MeloNXText("FPS")
        case "ultrawide": return MeloNXText("Ultrawide")
        case "graphics": return MeloNXText("Graphics")
        case "performance": return MeloNXText("Performance")
        default: return code
        }
    }

    private func setLoading(_ active: Bool) {
        loading = active
        tableView.isUserInteractionEnabled = !active
        if active {
            spinner.startAnimating()
            navigationItem.titleView = spinner
        } else {
            spinner.stopAnimating()
            navigationItem.titleView = nil
        }
    }

    private func loadCatalog(download: Bool) {
        guard !loading, let invoke = context.invokeBridge else { return }
        setLoading(true)
        errorText = nil
        let args: [String: Any] = [
            "gamePath": context.gamePath,
            "titleId": context.titleID ?? "",
            "gameName": context.gameTitle,
            "download": download,
        ]
        invoke("inGameEnhancementsLoad", args) { [weak self] reply in
            DispatchQueue.main.async {
                guard let self else { return }
                self.setLoading(false)
                self.applyReply(reply)
            }
        }
    }

    private func applyReply(_ reply: Any?) {
        guard let dict = reply as? [String: Any], (dict["ok"] as? Bool) == true else {
            let err = (reply as? [String: Any])?["error"] as? String
            errorText = err?.isEmpty == false ? err : MeloNXText("Catalog refresh failed")
            payload = nil
            allItems = []
            filteredItems = []
            tableView.reloadData()
            return
        }
        errorText = nil
        payload = dict
        allItems = (dict["items"] as? [[String: Any]]) ?? []
        rebuildSegments()
        applyFilter()
        tableView.reloadData()
    }

    private func rebuildSegments() {
        let ordered = ["cheat", "fps", "ultrawide", "graphics", "performance"]
        var counts: [String: Int] = [:]
        for item in allItems {
            let cat = (item["category"] as? String) ?? ""
            if !cat.isEmpty { counts[cat, default: 0] += 1 }
        }
        categories = ["all"] + ordered.filter { (counts[$0] ?? 0) > 0 }
        if !categories.contains(selectedCategory) { selectedCategory = "all" }
        segment.removeAllSegments()
        for (idx, code) in categories.enumerated() {
            let label = code == "all"
                ? "\(categoryLabel(code)) (\(allItems.count))"
                : "\(categoryLabel(code)) (\(counts[code] ?? 0))"
            segment.insertSegment(withTitle: label, at: idx, animated: false)
        }
        segment.selectedSegmentIndex = categories.firstIndex(of: selectedCategory) ?? 0
        segment.isHidden = allItems.isEmpty
    }

    private func applyFilter() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        filteredItems = allItems.filter { item in
            if selectedCategory != "all", (item["category"] as? String) != selectedCategory {
                return false
            }
            if q.isEmpty { return true }
            let name = (item["name"] as? String ?? "").lowercased()
            let author = (item["author"] as? String ?? "").lowercased()
            let desc = (item["description"] as? String ?? "").lowercased()
            return name.contains(q) || author.contains(q) || desc.contains(q)
        }
    }

    @objc private func categoryChanged() {
        let idx = segment.selectedSegmentIndex
        guard idx >= 0, idx < categories.count else { return }
        selectedCategory = categories[idx]
        applyFilter()
        tableView.reloadData()
    }

    func updateSearchResults(for searchController: UISearchController) {
        searchQuery = searchController.searchBar.text ?? ""
        applyFilter()
        tableView.reloadData()
    }

    private var hasActionsSection: Bool {
        guard let payload else { return errorText != nil }
        let known = payload["known"] as? Bool ?? false
        let downloaded = payload["downloaded"] as? Bool ?? false
        let installed = payload["installed"] as? Bool ?? false
        let activeCount = (payload["activeCount"] as? NSNumber)?.intValue ?? 0
        return (known && !downloaded) || installed || activeCount > 0 || errorText != nil
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        hasActionsSection ? 2 : 1
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if section == 1 {
            if errorText != nil { return 1 }
            guard let payload else { return 0 }
            var count = 0
            if (payload["known"] as? Bool ?? false) && !(payload["downloaded"] as? Bool ?? false) { count += 1 }
            if (payload["installed"] as? Bool ?? false) || ((payload["activeCount"] as? NSNumber)?.intValue ?? 0) > 0 { count += 1 }
            return count
        }
        return max(1, filteredItems.count)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 0 else { return nil }
        var lines: [String] = [MeloNXText("Cheats, enhancements and mods apply on the next launch of the game.")]
        if let payload {
            if (payload["buildUnknown"] as? Bool) == true {
                lines.append(MeloNXText("Build ID unknown"))
            }
            if let hz = (payload["engineRefreshHz"] as? NSNumber)?.intValue, hz > 0 {
                lines.append("VSync: \(hz) Hz")
            }
            if let credits = payload["credits"] as? [String], !credits.isEmpty {
                lines.append(credits.prefix(4).joined(separator: "\n"))
            }
        }
        return lines.joined(separator: "\n\n")
    }

    override func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        MeloNXMenuStyle.styleFooter(view)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = MeloNXMenuStyle.cell()
        if indexPath.section == 1 {
            if errorText != nil {
                cell.textLabel?.text = MeloNXText("Download catalog")
                cell.imageView?.image = MeloNXMenuStyle.icon("arrow.down.circle")
                return cell
            }
            let canDownload = (payload?["known"] as? Bool ?? false) && !(payload?["downloaded"] as? Bool ?? false)
            if canDownload && indexPath.row == 0 {
                cell.textLabel?.text = MeloNXText("Download catalog")
                cell.imageView?.image = MeloNXMenuStyle.icon("arrow.down.circle")
            } else {
                cell.textLabel?.text = MeloNXText("Reset enhancements")
                cell.textLabel?.textColor = MeloNXMenuStyle.destructive
                cell.imageView?.image = MeloNXMenuStyle.icon("trash", tint: MeloNXMenuStyle.destructive)
            }
            return cell
        }

        if filteredItems.isEmpty {
            cell.selectionStyle = .none
            cell.accessoryType = .none
            cell.textLabel?.textColor = .secondaryLabel
            if loading {
                cell.textLabel?.text = MeloNXText("Loading…")
            } else if let errorText {
                cell.textLabel?.text = errorText
            } else if (payload?["problem"] as? String) == "notInCatalogue" {
                cell.textLabel?.text = MeloNXText("Not in catalog")
            } else {
                cell.textLabel?.text = MeloNXText("No entries in this category")
            }
            return cell
        }

        let item = filteredItems[indexPath.row]
        let status = (item["status"] as? String) ?? "available"
        let isActive = status == "active"
        let canActivate = (item["canActivate"] as? Bool) ?? (status != "incompatible")
        let cat = categoryLabel((item["category"] as? String) ?? "")
        let author = (item["author"] as? String) ?? ""
        let flags = (item["flags"] as? [String]) ?? []

        var details: [String] = [cat]
        switch status {
        case "active": details.append(MeloNXText("Active"))
        case "installed": details.append(MeloNXText("Installed"))
        case "incompatible": details.append(MeloNXText("Incompatible"))
        default: break
        }
        if let hz = (item["refreshHz"] as? NSNumber)?.intValue, hz > 0 {
            details.append("\(hz) Hz")
        }
        for flag in flags {
            switch flag {
            case "crashRisk": details.append(MeloNXText("Crash risk"))
            case "experimental": details.append(MeloNXText("Experimental"))
            case "heavy": details.append(MeloNXText("Heavy"))
            case "dram8gb": details.append(MeloNXText("Requires 8 GB DRAM (unsupported)"))
            default: break
            }
        }
        if !author.isEmpty { details.append(author) }

        cell.textLabel?.text = (item["name"] as? String) ?? ""
        cell.detailTextLabel?.text = details.joined(separator: " · ")
        cell.accessoryType = isActive ? .checkmark : .none
        if !canActivate && !isActive {
            cell.textLabel?.textColor = .secondaryLabel
            cell.selectionStyle = .none
            cell.accessibilityTraits.insert(.notEnabled)
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !loading else { return }

        if indexPath.section == 1 {
            if errorText != nil {
                loadCatalog(download: true)
                return
            }
            let canDownload = (payload?["known"] as? Bool ?? false) && !(payload?["downloaded"] as? Bool ?? false)
            if canDownload && indexPath.row == 0 {
                loadCatalog(download: true)
            } else {
                confirmRestore()
            }
            return
        }

        guard indexPath.row < filteredItems.count, let invoke = context.invokeBridge else { return }
        let item = filteredItems[indexPath.row]
        let status = (item["status"] as? String) ?? "available"
        let isActive = status == "active"
        let canActivate = (item["canActivate"] as? Bool) ?? (status != "incompatible")
        guard canActivate || isActive, let itemId = item["id"] as? String else { return }

        setLoading(true)
        let args: [String: Any] = [
            "gamePath": context.gamePath,
            "titleId": context.titleID ?? "",
            "gameName": context.gameTitle,
            "itemId": itemId,
            "enabled": !isActive,
        ]
        invoke("inGameEnhancementsToggle", args) { [weak self] reply in
            DispatchQueue.main.async {
                guard let self else { return }
                self.setLoading(false)
                if let dict = reply as? [String: Any], (dict["ok"] as? Bool) == true {
                    self.applyReply(dict)
                } else {
                    MeloNXMenuStyle.showAlert(
                        on: self,
                        title: MeloNXText("Unable to update setting"),
                        message: (reply as? [String: Any])?["error"] as? String
                    )
                }
            }
        }
    }

    private func confirmRestore() {
        let alert = UIAlertController(
            title: MeloNXText("Reset enhancements"),
            message: MeloNXText("Reset enhancements confirm"),
            preferredStyle: .alert
        )
        alert.overrideUserInterfaceStyle = .dark
        alert.addAction(UIAlertAction(title: MeloNXText("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: MeloNXText("Reset enhancements"), style: .destructive) { [weak self] _ in
            guard let self, let invoke = self.context.invokeBridge else { return }
            self.setLoading(true)
            let args: [String: Any] = [
                "gamePath": self.context.gamePath,
                "titleId": self.context.titleID ?? "",
                "gameName": self.context.gameTitle,
            ]
            invoke("inGameEnhancementsRestore", args) { [weak self] reply in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.setLoading(false)
                    self.applyReply(reply)
                }
            }
        })
        present(alert, animated: true)
    }
}

// MARK: - Local mods (RomFS / ExeFS)

final class MeloNXModsMenuController: UITableViewController {
    private let context: MeloNXSessionMenuContext
    private var mods: [[String: Any]] = []
    private var loading = false
    private var errorText: String?

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: MeloNXText("Installed mods"), onResume: context.resumeGame)
        reloadMods()
    }

    private func reloadMods() {
        guard !loading, let invoke = context.invokeBridge, let titleID = context.titleID else { return }
        loading = true
        tableView.isUserInteractionEnabled = false
        invoke("inGameModsList", ["titleId": titleID]) { [weak self] reply in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                self.tableView.isUserInteractionEnabled = true
                if let dict = reply as? [String: Any], (dict["ok"] as? Bool) == true {
                    self.mods = (dict["mods"] as? [[String: Any]]) ?? []
                    self.errorText = nil
                } else {
                    self.errorText = (reply as? [String: Any])?["error"] as? String ?? MeloNXText("Unable to update setting")
                }
                self.tableView.reloadData()
            }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(1, mods.count)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        MeloNXText("Cheats, enhancements and mods apply on the next launch of the game.")
    }

    override func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        MeloNXMenuStyle.styleFooter(view)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = MeloNXMenuStyle.cell()
        if mods.isEmpty {
            cell.selectionStyle = .none
            cell.textLabel?.textColor = .secondaryLabel
            cell.textLabel?.text = loading ? MeloNXText("Loading…") : (errorText ?? MeloNXText("No installed mods"))
            return cell
        }
        let mod = mods[indexPath.row]
        let enabled = mod["enabled"] as? Bool ?? false
        var tags: [String] = []
        if mod["romfs"] as? Bool == true { tags.append("RomFS") }
        if mod["exefs"] as? Bool == true { tags.append("ExeFS") }
        if mod["cheats"] as? Bool == true { tags.append(MeloNXText("Cheats")) }
        cell.textLabel?.text = mod["name"] as? String ?? ""
        cell.detailTextLabel?.text = tags.joined(separator: " · ")
        cell.imageView?.image = MeloNXMenuStyle.icon("puzzlepiece.extension")
        cell.accessoryType = enabled ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !loading, indexPath.row < mods.count,
              let invoke = context.invokeBridge,
              let titleID = context.titleID,
              let name = mods[indexPath.row]["name"] as? String else { return }
        let next = !(mods[indexPath.row]["enabled"] as? Bool ?? false)
        loading = true
        tableView.isUserInteractionEnabled = false
        invoke("inGameModsToggle", ["titleId": titleID, "name": name, "enabled": next]) { [weak self] reply in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                self.tableView.isUserInteractionEnabled = true
                if let dict = reply as? [String: Any], (dict["ok"] as? Bool) == true {
                    self.mods = (dict["mods"] as? [[String: Any]]) ?? []
                    self.tableView.reloadData()
                } else {
                    MeloNXMenuStyle.showAlert(
                        on: self,
                        title: MeloNXText("Unable to update setting"),
                        message: (reply as? [String: Any])?["error"] as? String
                    )
                }
            }
        }
    }
}

// MARK: - Touch controls & live Switch skins

final class MeloNXTouchControlsMenuController: UITableViewController {
    private let context: MeloNXSessionMenuContext

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: MeloNXText("Touch controls & skins"), onResume: context.resumeGame)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 4 }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        MeloNXText("Switch skins apply live during the session without restarting the game.")
    }

    override func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        MeloNXMenuStyle.styleFooter(view)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = MeloNXMenuStyle.cell()
        switch indexPath.row {
        case 0:
            let choices = context.readSkinChoices()
            let active = choices.first(where: { $0.selected })?.title ?? MeloNXText("Default touch pad")
            cell.textLabel?.text = MeloNXText("Controller skin")
            cell.detailTextLabel?.text = choices.count > 1 ? active : MeloNXText("No Switch skins installed")
            cell.imageView?.image = MeloNXMenuStyle.icon("paintpalette")
            cell.accessoryType = .disclosureIndicator
        case 1:
            cell.textLabel?.text = MeloNXText("Edit touch controls")
            cell.imageView?.image = MeloNXMenuStyle.icon("slider.horizontal.3")
            cell.accessoryType = .disclosureIndicator
        case 2:
            let hide = context.readHideTouchWithController()
            cell.textLabel?.text = MeloNXText("Hide touch controls when a controller is connected")
            cell.detailTextLabel?.text = MeloNXText(hide ? "On" : "Off")
            cell.imageView?.image = MeloNXMenuStyle.icon("eye.slash")
            cell.accessoryType = hide ? .checkmark : .none
        default:
            let sticks = context.readStickButtons()
            cell.textLabel?.text = MeloNXText("Stick buttons (L3/R3)")
            cell.detailTextLabel?.text = MeloNXText(sticks ? "On" : "Off")
            cell.imageView?.image = MeloNXMenuStyle.icon("circle.grid.cross")
            cell.accessoryType = sticks ? .checkmark : .none
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch indexPath.row {
        case 0:
            navigationController?.pushViewController(MeloNXSkinsMenuController(context: context), animated: true)
        case 1:
            context.openTouchEditor()
        case 2:
            context.setHideTouchWithController(!context.readHideTouchWithController())
            tableView.reloadData()
        default:
            context.setStickButtons(!context.readStickButtons())
            tableView.reloadData()
        }
    }
}

final class MeloNXSkinsMenuController: UITableViewController {
    private let context: MeloNXSessionMenuContext
    private var choices: [MeloNXSkinChoice] = []

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: MeloNXText("Controller skin"), onResume: context.resumeGame)
        choices = context.readSkinChoices()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { choices.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        MeloNXText("Switch skins apply live during the session without restarting the game.")
    }

    override func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        MeloNXMenuStyle.styleFooter(view)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let choice = choices[indexPath.row]
        let cell = MeloNXMenuStyle.cell()
        cell.textLabel?.text = choice.title
        cell.detailTextLabel?.text = choice.subtitle
        cell.accessoryType = choice.selected ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let choice = choices[indexPath.row]
        if context.applySkinChoice(choice.id) {
            choices = context.readSkinChoices()
            tableView.reloadData()
        } else {
            MeloNXMenuStyle.showAlert(on: self, title: MeloNXText("Unable to update setting"))
        }
    }
}

// MARK: - System & Diagnostics

final class MeloNXSystemMenuController: UITableViewController {
    private let context: MeloNXSessionMenuContext
    private var statusLines: [(title: String, value: String)] = []

    init(context: MeloNXSessionMenuContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: MeloNXText("System & diagnostics"), onResume: context.resumeGame)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        rebuildStatus()
        tableView.reloadData()
    }

    private func rebuildStatus() {
        let settings = context.readSettings()
        let backend = (settings["graphicsBackend"] as? String)?.lowercased() == "metal"
            ? MeloNXText("Metal 4 (experimental)")
            : MeloNXText("MoltenVK (default)")
        var rows: [(String, String)] = [
            (MeloNXText("Graphics engine"), backend),
        ]
        if let titleID = context.titleID, !titleID.isEmpty {
            rows.append((MeloNXText("Title ID"), titleID.uppercased()))
        }
        rows.append(contentsOf: context.readMemoryStatusLines())
        statusLines = rows
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? statusLines.count : 2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? MeloNXText("Active Engine Status") : MeloNXText("System & Diagnostics")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = MeloNXMenuStyle.cell()
        if indexPath.section == 0 {
            let line = statusLines[indexPath.row]
            cell.textLabel?.text = line.title
            cell.detailTextLabel?.text = line.value
            cell.selectionStyle = .none
            cell.accessoryType = .none
            return cell
        }
        if indexPath.row == 0 {
            let priority = context.readEmulationPriority()
            let applied = priority.applied == 1 ? MeloNXText("Default (MeloNX app)") : MeloNXText("High (RewindBox)")
            cell.textLabel?.text = MeloNXText("Emulation priority")
            cell.detailTextLabel?.text = "\(MeloNXText("In use")): \(applied)"
            cell.imageView?.image = MeloNXMenuStyle.icon("cpu")
            cell.accessoryType = .disclosureIndicator
        } else {
            let live = context.readLiveCaptureTarget()
            cell.textLabel?.text = MeloNXText("Live capture")
            cell.detailTextLabel?.text = live.isEmpty ? MeloNXText("Off") : live
            cell.imageView?.image = MeloNXMenuStyle.icon("waveform.path.ecg")
            cell.accessoryType = .disclosureIndicator
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        if indexPath.row == 0 {
            let priority = context.readEmulationPriority()
            let items = [
                MeloNXChoiceItem(
                    title: MeloNXText("High (RewindBox)"),
                    subtitle: priority.applied == 0 ? MeloNXText("In use") : nil,
                    selected: priority.preferred == 0,
                    value: Int32(0)
                ),
                MeloNXChoiceItem(
                    title: MeloNXText("Default (MeloNX app)"),
                    subtitle: priority.applied == 1 ? MeloNXText("In use") : nil,
                    selected: priority.preferred == 1,
                    value: Int32(1)
                ),
            ]
            let picker = MeloNXChoiceMenuController(
                title: MeloNXText("Emulation priority"),
                items: items,
                onResume: context.resumeGame
            ) { [weak self] selected, done in
                guard let self, let choice = selected.value as? Int32 else { done(false); return }
                let needsRestart = self.context.setEmulationPriority(choice)
                done(true)
                if needsRestart {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        MeloNXMenuStyle.showAlert(on: self, title: MeloNXText("Applies when the next game starts."))
                    }
                }
            }
            navigationController?.pushViewController(picker, animated: true)
        } else {
            context.openLiveCapture(self) { [weak self] in
                self?.tableView.reloadData()
            }
        }
    }
}

// MARK: - Generic picker

struct MeloNXChoiceItem {
    let title: String
    let subtitle: String?
    let selected: Bool
    let value: Any
}

final class MeloNXChoiceMenuController: UITableViewController {
    private let items: [MeloNXChoiceItem]
    private let onResume: () -> Void
    private let onSelect: (MeloNXChoiceItem, @escaping (Bool) -> Void) -> Void
    private var busy = false

    init(title: String, items: [MeloNXChoiceItem], onResume: @escaping () -> Void,
         onSelect: @escaping (MeloNXChoiceItem, @escaping (Bool) -> Void) -> Void) {
        self.items = items
        self.onResume = onResume
        self.onSelect = onSelect
        super.init(style: .insetGrouped)
        self.title = title
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        MeloNXMenuStyle.configure(self, title: title ?? "", onResume: onResume)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = items[indexPath.row]
        let cell = MeloNXMenuStyle.cell()
        cell.textLabel?.text = item.title
        cell.detailTextLabel?.text = item.subtitle
        cell.accessoryType = item.selected ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !busy else { return }
        busy = true
        tableView.isUserInteractionEnabled = false
        onSelect(items[indexPath.row]) { [weak self] ok in
            guard let self else { return }
            self.busy = false
            self.tableView.isUserInteractionEnabled = true
            if ok {
                self.navigationController?.popViewController(animated: true)
            }
        }
    }
}
